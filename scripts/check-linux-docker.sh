#!/usr/bin/env bash
# Runs the Linux-only paths (bubblewrap T2, PTY, cap-std O_PATH behaviour,
# daemon/CLI/MCP/QUIC smokes) inside a Debian container. The host build cannot
# see any of this: it is gated by cfg(target_os = "linux").
#
#   scripts/check-linux-docker.sh [arm64|amd64] [image]
#
# `image` defaults to debian:bookworm. Try ubuntu:24.04 (glibc, newer bwrap) and
# alpine:3 (musl: forkpty, seccomp syscall numbers and threads differ).
#
# Needs Docker. The source tree is mounted read-only; build output and the
# toolchain live in named volumes (cet-{cargo,rustup,target}-<image>-<arch>), so your
# own target/ directory is never touched. Native arch is the default: emulated
# amd64 makes seccomp results unreliable.
#
# bubblewrap inside Docker needs three relaxations that a real Linux host does
# not: seccomp/apparmor unconfined (user namespaces) and unmasked /proc (to
# mount a fresh /proc). They apply to this throwaway container only.
set -euo pipefail

cd "$(dirname "$0")/.."
arch="${1:-}"
image="${2:-debian:bookworm}"
if [[ -z "$arch" ]]; then
  case "$(uname -m)" in
    arm64 | aarch64) arch=arm64 ;;
    *) arch=amd64 ;;
  esac
fi
command -v docker >/dev/null || { echo "需要 Docker" >&2; exit 1; }

# One cache set per image and arch: toolchains and artifacts differ by libc, so
# sharing them would silently test binaries built on another distribution.
slug="$(printf '%s-%s' "$image" "$arch" | tr -c 'A-Za-z0-9\n' '-')"

inner="$(mktemp)"
trap 'rm -f "$inner"' EXIT
cat >"$inner" <<'INNER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if command -v apk >/dev/null; then
  apk add --no-cache bash bubblewrap build-base pkgconf python3 ca-certificates curl procps util-linux-misc tar su-exec xvfb imagemagick imagemagick-jpeg xdotool xev >/dev/null
else
  apt-get update -qq
  apt-get install -y -qq bubblewrap build-essential pkg-config python3 ca-certificates curl procps util-linux xvfb imagemagick xdotool x11-utils >/dev/null
fi
cat /etc/os-release | head -2; bwrap --version; ldd --version 2>&1 | head -1 || true
if [[ ! -x /root/.cargo/bin/cargo ]]; then
  curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null
fi
. /root/.cargo/env
rustc --version >/dev/null 2>&1 || rustup default stable >/dev/null
rustup component add clippy >/dev/null 2>&1 || true

mkdir -p /build
(cd /src && tar cf - --exclude=./target --exclude=./app --exclude=./.git .) | (cd /build && tar xf -)
cd /build && ln -sfn /target target

# A skipped isolation test must be a failure here, never a silent pass.
export CET_REQUIRE_NATIVE_TESTS=1
# Container networks usually have no multicast.
export CET_SKIP_LAN_TESTS=1

# Linking the iroh/zbus debug binaries takes ~1-1.5 GiB each. Cargo defaults to
# one job per CPU, which OOM-kills the linker on a small Docker VM ("ld
# terminated with signal 9"). Bound the job count by memory; CET_LINUX_JOBS
# overrides it when the daemon has more RAM.
mem_gib=$(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) / 1024 / 1024 ))
if [[ -z "${CET_LINUX_JOBS:-}" ]]; then
  CET_LINUX_JOBS=$(( mem_gib / 3 ))
fi
cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
if (( CET_LINUX_JOBS < 1 )); then CET_LINUX_JOBS=1; fi
if (( CET_LINUX_JOBS > cpus )); then CET_LINUX_JOBS=$cpus; fi
echo "== jobs: $CET_LINUX_JOBS (${mem_gib:-?} GiB RAM, $cpus CPUs)"

echo "== clippy"
cargo clippy --locked --workspace --all-targets --jobs "$CET_LINUX_JOBS" -- -D warnings
echo "== tests"
cargo test --locked --workspace --no-fail-fast --jobs "$CET_LINUX_JOBS" -- --test-threads=1
echo "== three-node cluster smoke (required)"
cargo test --locked -p cetd --test cluster --jobs "$CET_LINUX_JOBS" -- --test-threads=1
echo "== T2 boundary as an unprivileged user"
bin="$(ls -t /target/debug/deps/cet_sandbox-* | grep -v '\.d$' | head -1)"
if command -v su-exec >/dev/null; then
  su-exec 65534:65534 env HOME=/tmp "$bin" native::tests::boundary
else
  setpriv --reuid 65534 --regid 65534 --clear-groups env HOME=/tmp "$bin" native::tests::boundary
fi
echo "== screen capture under Xvfb (1600x900 -> 1280x720 after resize)"
# -noreset: Xvfb otherwise resets (pointer back to centre) whenever the last X
# client exits, which a real desktop never does.
Xvfb :99 -screen 0 1600x900x24 -nolisten tcp -noreset >/tmp/xvfb.log 2>&1 &
xvfb_pid=$!
for _ in $(seq 100); do [[ -S /tmp/.X11-unix/X99 ]] && break; sleep 0.1; done
[[ -S /tmp/.X11-unix/X99 ]] || { cat /tmp/xvfb.log; echo "Xvfb did not start" >&2; exit 1; }
DISPLAY=:99 CET_REQUIRE_DISPLAY_TESTS=1 CET_EXPECT_FRAME_SIZE=1280x720 \
  cargo test --locked -p cet-display --test live_capture
echo "== input injection under Xvfb (pointer readback, xev client, release_all)"
DISPLAY=:99 CET_LIVE_INPUT_TEST=1 CET_REQUIRE_INPUT_TESTS=1 \
  cargo test --locked -p cet-input --test live_input -- --test-threads=1
kill "$xvfb_pid"
echo "== smokes"
cargo build --locked -p cet -p cetd -p cet-sandbox --jobs "$CET_LINUX_JOBS"
# Run the backend smoke under the virtual display too, so the real daemon's
# screen and input paths are exercised (they are opt-in because they move the pointer).
Xvfb :98 -screen 0 1600x900x24 -nolisten tcp -noreset >/tmp/xvfb2.log 2>&1 &
xvfb2_pid=$!
for _ in $(seq 100); do [[ -S /tmp/.X11-unix/X98 ]] && break; sleep 0.1; done
DISPLAY=:98 CET_SCREEN_TEST=1 CET_LIVE_INPUT_TEST=1 python3 -I scripts/smoke-backend.py 2>&1 | tail -8
kill "$xvfb2_pid"
for s in pairing transfers; do
  python3 -I "scripts/smoke-$s.py" 2>&1 | tail -3
done
echo "LINUX CHECK OK"
INNER

docker run --rm --platform "linux/$arch" \
  --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  -v "$PWD":/src:ro -v "$inner":/work/inner.sh:ro \
  -v "cet-cargo-$slug":/root/.cargo -v "cet-rustup-$slug":/root/.rustup -v "cet-target-$slug":/target \
  -e CARGO_TARGET_DIR=/target \
  "$image" sh -c 'command -v bash >/dev/null || apk add --no-cache bash >/dev/null; exec bash /work/inner.sh'
