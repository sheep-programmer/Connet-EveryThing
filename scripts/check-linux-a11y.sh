#!/usr/bin/env bash
# Runs the Linux application-access checks against a real AT-SPI session inside a
# Debian/Ubuntu container: a session bus, the accessibility bus, a virtual X server,
# and a GTK 3 probe app that the cet-apps driver lists, launches, reads and drives.
#
#   scripts/check-linux-a11y.sh [arm64|amd64] [image]
#
# Set CET_APT_MIRROR (for example mirrors.aliyun.com) if the image's default apt
# mirror serves a stale index. Toolchains are shared with check-linux-docker.sh.
set -euo pipefail

cd "$(dirname "$0")/.."
arch="${1:-}"
image="${2:-ubuntu:24.04}"
if [[ -z "$arch" ]]; then
  case "$(uname -m)" in
    arm64 | aarch64) arch=arm64 ;;
    *) arch=amd64 ;;
  esac
fi
command -v docker >/dev/null || { echo "需要 Docker" >&2; exit 1; }
slug="$(printf '%s-%s' "$image" "$arch" | tr -c 'A-Za-z0-9\n' '-')"

inner="$(mktemp)"
trap 'rm -f "$inner"' EXIT
cat >"$inner" <<'INNER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if [[ -n "${CET_APT_MIRROR:-}" ]]; then
  sed -i "s|ports.ubuntu.com/ubuntu-ports|${CET_APT_MIRROR}/ubuntu-ports|g; s|archive.ubuntu.com/ubuntu|${CET_APT_MIRROR}/ubuntu|g" \
    /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true
fi
apt-get update -qq
apt-get install -y -qq at-spi2-core dbus-x11 xvfb libglib2.0-bin python3-gi \
  gir1.2-gtk-3.0 build-essential pkg-config ca-certificates curl >/dev/null
# shellcheck disable=SC1091
[[ -f /root/.cargo/env ]] && . /root/.cargo/env

# The probe is installed as a user application, exactly where a real one would be.
mkdir -p /root/.local/share/applications
sed 's|/work/scripts|/build/scripts|' /src/scripts/a11y/cet-probe.desktop \
  > /root/.local/share/applications/cet-probe.desktop

# Build from a copy, as check-linux-docker.sh does, so the read-only mount is never written.
rm -rf /build && mkdir -p /build
(cd /src && tar cf - --exclude=./target --exclude=./app --exclude=./.git .) | (cd /build && tar xf -)
cd /build

dbus-run-session -- bash -c '
  set -euo pipefail
  /usr/libexec/at-spi-bus-launcher --launch-immediately >/tmp/atspi.log 2>&1 &
  Xvfb :97 -screen 0 1280x800x24 -nolisten tcp >/tmp/xvfb.log 2>&1 &
  export DISPLAY=:97 GTK_A11Y=atspi CET_PROBE_OUT=/tmp/cet-probe.out
  for _ in $(seq 100); do [[ -S /tmp/.X11-unix/X97 ]] && break; sleep 0.1; done
  sleep 2
  cargo test --locked -p cet-apps --lib -- --test-threads=1
  cargo test --locked -p cet-apps --test live_linux -- --ignored --test-threads=1 --nocapture
  echo "LINUX A11Y OK"
'
INNER

docker run --rm --platform "linux/$arch" \
  -v "$PWD":/src:ro -v "$inner":/work/inner.sh:ro \
  -v "cet-cargo-$slug":/root/.cargo -v "cet-rustup-$slug":/root/.rustup -v "cet-target-$slug":/target \
  -e CARGO_TARGET_DIR=/target \
  -e CET_APT_MIRROR="${CET_APT_MIRROR:-}" \
  "$image" bash /work/inner.sh
