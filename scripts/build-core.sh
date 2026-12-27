#!/usr/bin/env bash
# 编译 Rust 核心（crates/cet-ffi）并放到 Flutter 能找到的位置。
#
#   scripts/build-core.sh host [--release]   本机动态库，放在 target/{debug,release}/，开发与测试用
#   scripts/build-core.sh android            Android 三个 ABI，输出到 app/android/app/src/main/jniLibs/
#   scripts/build-core.sh ios                iOS 静态库 → app/native/ios/（需要 Xcode 与对应 rust target）
#   scripts/build-core.sh macos              macOS 通用动态库 → app/native/macos/
#   scripts/build-core.sh check              cargo fmt / clippy / test，然后 flutter analyze / test
#
# 各平台怎么把产物打进应用，见 docs/15-前端与Rust核心接口.md。
set -euo pipefail

cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

cmd="${1:-host}"
shift || true

need() { command -v "$1" >/dev/null 2>&1 || { echo "缺少 $1：$2" >&2; exit 1; }; }
need cargo "安装 Rust：https://rustup.rs"

find_flutter() {
  if command -v flutter >/dev/null 2>&1; then
    command -v flutter
    return 0
  fi
  local candidate="$HOME/.local/flutter/bin/flutter"
  if [[ -x "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

case "$cmd" in
  host)
    profile="debug"
    flags=()
    if [[ "${1:-}" == "--release" ]]; then profile="release"; flags+=(--release); fi
    cargo build --locked -p cet-ffi ${flags[@]+"${flags[@]}"}
    if [[ "$(uname -s)" == "Darwin" ]]; then
      cargo build --locked -p cet-sandbox --bin cet-native-helper ${flags[@]+"${flags[@]}"}
    fi
    case "$(uname -s)" in
      Darwin) lib="libcet_ffi.dylib" ;;
      MINGW*|MSYS*|CYGWIN*) lib="cet_ffi.dll" ;;
      *) lib="libcet_ffi.so" ;;
    esac
    echo "→ target/$profile/$lib"
    ;;

  android)
    need cargo-ndk "cargo install cargo-ndk"
    if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
      for base in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
        if [[ -n "$base" && -d "$base/ndk" ]]; then
          for candidate in $(ls "$base/ndk" | sort -Vr); do
            if [[ -f "$base/ndk/$candidate/source.properties" ]]; then
              ANDROID_NDK_HOME="$base/ndk/$candidate"
              break
            fi
          done
          [[ -n "${ANDROID_NDK_HOME:-}" ]] && break
        fi
      done
    fi
    [[ -n "${ANDROID_NDK_HOME:-}" ]] || { echo "找不到 Android NDK，请设置 ANDROID_NDK_HOME" >&2; exit 1; }
    export ANDROID_NDK_HOME
    rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android >/dev/null
    out="app/android/app/src/main/jniLibs"
    cargo ndk -t arm64-v8a -t armeabi-v7a -t x86_64 -o "$out" build --locked -p cet-ffi --release
    # cargo-ndk also copies iroh's own cdylib outputs. libcet_ffi.so links iroh
    # statically (it NEEDs only libc/libm/libdl), so they are dead weight in the APK.
    find "$out" -name 'libiroh*.so' -delete
    echo "→ $out/{arm64-v8a,armeabi-v7a,x86_64}/libcet_ffi.so"
    ;;

  ios)
    need xcodebuild "需要完整安装 Xcode"
    rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios >/dev/null
    for t in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios; do
      cargo build --locked -p cet-ffi --release --target "$t"
    done
    mkdir -p app/native/ios
    lipo -create target/aarch64-apple-ios-sim/release/libcet_ffi.a target/x86_64-apple-ios/release/libcet_ffi.a \
      -output app/native/ios/libcet_ffi_sim.a
    cp target/aarch64-apple-ios/release/libcet_ffi.a app/native/ios/libcet_ffi_device.a
    echo "→ app/native/ios/（静态链接进应用，Dart 端用 DynamicLibrary.process() 查找符号）"
    ;;

  macos)
    rustup target add aarch64-apple-darwin x86_64-apple-darwin >/dev/null
    cargo build --locked -p cet-ffi --release --target aarch64-apple-darwin
    cargo build --locked -p cet-ffi --release --target x86_64-apple-darwin
    cargo build --locked -p cet-sandbox --bin cet-native-helper --release --target aarch64-apple-darwin
    cargo build --locked -p cet-sandbox --bin cet-native-helper --release --target x86_64-apple-darwin
    mkdir -p app/native/macos
    lipo -create target/aarch64-apple-darwin/release/libcet_ffi.dylib target/x86_64-apple-darwin/release/libcet_ffi.dylib \
      -output app/native/macos/libcet_ffi.dylib
    lipo -create target/aarch64-apple-darwin/release/cet-native-helper target/x86_64-apple-darwin/release/cet-native-helper \
      -output app/native/macos/cet-native-helper
    echo "→ app/native/macos/libcet_ffi.dylib（放进应用的 Contents/Frameworks/）"
    echo "→ app/native/macos/cet-native-helper（放进应用的 Contents/MacOS/ 并签名）"
    ;;

  check)
    flutter_bin="$(find_flutter)" || { echo "缺少 flutter：安装 Flutter SDK 或将 flutter 加入 PATH" >&2; exit 1; }
    cargo fmt --all -- --check
    cargo clippy --locked --workspace --all-targets -- -D warnings
    cargo build --locked -p cet -p cetd -p cet-ffi -p cet-sandbox
    # Platform-gated code (Windows) is invisible to the host build; a type-only
    # cross check keeps it from rotting. Skipped when the target is not installed.
    if rustup target list --installed 2>/dev/null | grep -qx x86_64-pc-windows-gnu; then
      cargo check --locked --workspace --target x86_64-pc-windows-gnu
    else
      echo "跳过 Windows 交叉检查：rustup target add x86_64-pc-windows-gnu" >&2
    fi
    cargo test --locked --workspace
    python3 scripts/smoke-backend.py
    python3 scripts/smoke-pairing.py
    python3 scripts/smoke-transfers.py
    python3 scripts/smoke-native-crash.py
    (cd app && "$flutter_bin" analyze && "$flutter_bin" test --no-pub)
    ;;

  *)
    sed -n '2,10p' "$0"
    exit 2
    ;;
esac
