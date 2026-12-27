#!/usr/bin/env bash
# A Linux container as a second machine for memory lending.
#
#   scripts/memx-linux-lender.sh start <owner-public-key>   build, run the Linux tests, start a lender
#   scripts/memx-linux-lender.sh stop                       remove the container
#
# The container has its own kernel network stack and a virtual NIC, so the owner on the host talks to
# it over a real UDP path, not loopback. It is still one physical machine: bandwidth and latency of a
# real LAN or Wi-Fi are NOT measured. Output goes to $OUT (default /tmp/cet-memx-linux):
#   tests.log           result of the Linux-only test run
#   mesh-address.json   the lender's address (appears when it is ready)
#   ready               created once the lender runs
# Needs Docker. The source tree is mounted read-only; toolchain and build output live in named volumes.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${OUT:-/tmp/cet-memx-linux}"
NAME=cet-memx-lender
image=debian:bookworm
arch=arm64; [[ "$(uname -m)" == x86_64 ]] && arch=amd64

case "${1:-}" in
  stop) docker rm -f "$NAME" >/dev/null 2>&1 || true; echo stopped; exit 0 ;;
  start) owner="${2:?owner public key required}" ;;
  *) echo "usage: $0 start <owner-public-key> | stop" >&2; exit 2 ;;
esac
command -v docker >/dev/null || { echo "需要 Docker" >&2; exit 1; }
docker rm -f "$NAME" >/dev/null 2>&1 || true
rm -rf "$OUT"; mkdir -p "$OUT"

inner="$(mktemp)"
cat >"$inner" <<'INNER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# Package mirrors fail now and then; try a few times before giving up.
for attempt in 1 2 3 4 5; do
  apt-get update -qq && apt-get install -y -qq build-essential pkg-config python3 ca-certificates curl procps util-linux iproute2 >/dev/null && break
  [[ $attempt == 5 ]] && exit 1
  sleep 5
done
if [[ ! -x /root/.cargo/bin/cargo ]]; then curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null; fi
. /root/.cargo/env
mkdir -p /build && (cd /src && tar cf - --exclude=./target --exclude=./app --exclude=./.git .) | (cd /build && tar xf -)
cd /build && ln -sfn /target target
# The build cache outlives the source copy. If the clocks differ (a restarted VM, a skewed host), cargo can
# judge stale artifacts fresh and skip a changed crate, so make every source file newer than the cache.
find /build/crates /build/bins -name '*.rs' -exec touch {} +
export CET_SKIP_LAN_TESTS=1
{
  echo "== $(uname -sr) $(uname -m)"
  cargo test --locked -p cet-storage -p cet-pty -p cet-engine -p cet-memx -p cet-hw 2>&1 | grep -E "^test result|FAILED|panicked|^error" || true
  cargo test --locked -p cet-core --test data_dir_lock --test stage 2>&1 | grep -E "^test result|FAILED|panicked|^error" || true
  cargo test --locked -p cet-apps --lib 2>&1 | grep -E "^test result|FAILED|panicked|^error" || true
  echo "== tests done"
} >/out/tests.log 2>&1
# A fast-to-link release build: the lender only stores ciphertext, it does not need the size-tuned profile.
CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 cargo build --locked --release -p cetd
mkdir -p /data
/target/release/cetd --data-dir /data --listen 127.0.0.1:0 --gateway-listen 127.0.0.1:0 --tick-ms 250 \
  --mesh --allow-peer "$OWNER" --memx-lend-mb 4096 --memx-lend-dir /data/blocks >/out/cetd.log 2>&1 &
for _ in $(seq 120); do [[ -f /data/mesh-address.json ]] && break; sleep 0.5; done
cp /data/mesh-address.json /out/mesh-address.json
ip -4 addr show scope global | grep inet >>/out/tests.log || true
touch /out/ready
# The container's main process must outlive cetd, so the lender can be stopped and started again inside it.
exec sleep infinity
INNER
slug="$(printf '%s-%s' "$image" "$arch" | tr -c 'A-Za-z0-9\n' '-')"
docker run -d --name "$NAME" --platform "linux/$arch" -e OWNER="$owner" \
  -v "$PWD":/src:ro -v "$inner":/work/inner.sh:ro -v "$OUT":/out \
  -v "cet-memx-cargo-$slug":/root/.cargo -v "cet-memx-rustup-$slug":/root/.rustup -v "cet-memx-target-$slug":/target \
  -e CARGO_TARGET_DIR=/target "$image" bash /work/inner.sh
echo "container started; follow with: docker logs -f $NAME"
