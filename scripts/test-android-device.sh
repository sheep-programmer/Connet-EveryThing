#!/usr/bin/env bash
# On-device check for Android: the Rust core loads through dart:ffi and runs a
# real local runtime, and the foreground service starts a real QUIC endpoint.
#
#   scripts/test-android-device.sh [adb-serial]
#
# Needs a running emulator or phone (arm64) and the Android SDK (ANDROID_HOME or
# ~/Library/Android/sdk). It rebuilds libcet_ffi.so first so the test never runs
# against a stale library, then runs integration_test/android_host_test.dart.
#
# The harness grants notification access only to its own temporary package
# before starting the foreground service on Android 13 and newer.
set -euo pipefail

cd "$(dirname "$0")/.."
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
export PATH="$sdk/platform-tools:$HOME/.local/flutter/bin:$HOME/.cargo/bin:$PATH"
serial="${1:-}"
if [[ -z "$serial" ]]; then
  devices="$(adb devices | awk 'NR>1 && $2=="device" {print $1}')"
  if [[ "$(printf '%s\n' "$devices" | grep -c . || true)" -gt 1 ]]; then
    echo "有多台设备，请传入要测试的 adb 序列号" >&2
    exit 1
  fi
  serial="$devices"
fi
[[ -n "$serial" ]] || { echo "没有已连接的 Android 设备/模拟器" >&2; exit 1; }
abi="$(adb -s "$serial" shell getprop ro.product.cpu.abi | tr -d '\r')"
[[ "$abi" == "arm64-v8a" ]] || echo "注意：设备 ABI 是 $abi，测试库按三种 ABI 都会构建" >&2

scripts/build-core.sh android

# Run in a throwaway project. Flutter can cache the package name from a
# previous build, so its automatic uninstall must stay off.
python3 scripts/qa/android-host-check.py "$serial"
