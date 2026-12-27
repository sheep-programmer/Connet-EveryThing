#!/usr/bin/env bash
# Apple Silicon. Requires Flutter with iOS tooling, Xcode, Rust and Python 3.12+.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-simulator}" in
  simulator) target=aarch64-apple-ios-sim; sdk=iphonesimulator; flags=(--simulator --debug) ;;
  device) target=aarch64-apple-ios; sdk=iphoneos; flags=(--release --no-codesign) ;;
  *) echo 'Usage: scripts/build-ios-app.sh [simulator|device]' >&2; exit 2 ;;
esac
export IPHONEOS_DEPLOYMENT_TARGET=15.0
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target/ios}"
export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=12 CARGO_PROFILE_RELEASE_OPT_LEVEL=s
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cargo fetch --locked --target "$target"
python3 scripts/prepare-ios-core.py "$stage"
cargo build --manifest-path "$stage/ios-core/Cargo.toml" -p cet-ffi --locked --release --target "$target" -j "${CARGO_BUILD_JOBS:-3}"
cd app
mkdir -p ios/Flutter/CetLibraries
cp "$CARGO_TARGET_DIR/$target/release/libcet_ffi.a" "ios/Flutter/CetLibraries/$sdk.a"
printf '#include "../CetLink.xcconfig"\n' > ios/Flutter/CetLibraries/Enabled.xcconfig
flutter pub get --enforce-lockfile
flutter build ios "${flags[@]}" --no-pub --dart-define=CET_CORE=rust
app="build/ios/$sdk/Runner.app"
binary="$app/Runner"
if [[ -f "$app/Runner.debug.dylib" ]]; then binary="$app/Runner.debug.dylib"; fi
nm -gU "$binary" > "$stage/symbols"
for symbol in cet_abi_version cet_core_new cet_ios_mesh; do
  grep -q " _${symbol}$" "$stage/symbols"
done
echo "$app"
