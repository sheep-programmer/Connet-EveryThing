#!/usr/bin/env bash
# 构建可直接双击运行的 macOS 应用：本机 Rust 核心、native helper 一起打进 .app，
# 并用本地 ad-hoc 签名，避免再从终端拼环境变量启动。
#
#   scripts/build-macos-app.sh [debug|release]   默认 debug
#
# 产物：app/build/macos/Build/Products/<Debug|Release>/cet_app.app
# 运行目录缺省为 ~/Library/Application Support/cet/core，不需要 CET_DATA_DIR。
set -euo pipefail

cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

mode="${1:-debug}"
case "$mode" in
  debug) profile="debug"; product="Debug" ;;
  release) profile="release"; product="Release" ;;
  *) echo "用法：$0 [debug|release]" >&2; exit 1 ;;
esac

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
flutter_bin="$(find_flutter)" || { echo "缺少 flutter：安装 Flutter SDK 或将 flutter 加入 PATH" >&2; exit 1; }

command -v xcodebuild >/dev/null 2>&1 || { echo "缺少 Xcode：无法构建 macOS 应用" >&2; exit 1; }

echo "→ 构建本机 Rust 核心（${mode}，$(uname -m)）"
profile_flag=()
if [[ "$profile" == "release" ]]; then profile_flag=(--release); fi
cargo build --locked -p cet-ffi ${profile_flag[@]+"${profile_flag[@]}"}
cargo build --locked -p cet-sandbox --bin cet-native-helper ${profile_flag[@]+"${profile_flag[@]}"}
cargo build --locked -p cet --bin cet ${profile_flag[@]+"${profile_flag[@]}"}
lib="target/$profile/libcet_ffi.dylib"
helper="target/$profile/cet-native-helper"
cli="target/$profile/cet"
for f in "$lib" "$helper" "$cli"; do
  [[ -f "$f" ]] || { echo "缺少 ${f}：先运行 scripts/build-core.sh host" >&2; exit 1; }
done

echo "→ 构建 Flutter macOS 应用（${mode}）"
(cd app && "$flutter_bin" build macos "--$profile" --dart-define=CET_CORE=rust)

app="app/build/macos/Build/Products/$product/cet_app.app"
[[ -d "$app" ]] || { echo "没有找到 $app" >&2; exit 1; }

# Flutter 有时会在资源拷贝中断后留下空的 fonts/ 目录：界面图标会全部变成
# 方框问号，终端回退到系统字体。打包前先确认字体齐全，缺了就停下。
assets="$app/Contents/Frameworks/App.framework/Resources/flutter_assets"
for required in \
  "fonts/MaterialIcons-Regular.otf" \
  "assets/fonts/JetBrainsMonoNerdFontMono-Regular.ttf" \
  "assets/fonts/JetBrainsMonoNL-Regular.ttf"; do
  [[ -f "${assets}/${required}" ]] || {
    echo "应用包缺少字体 ${required}：Flutter 资源不完整，请重新构建" >&2
    exit 1
  }
done

echo "→ 把核心、helper 和 cet CLI 放入应用包"
mkdir -p "$app/Contents/Frameworks" "$app/Contents/MacOS"
cp "$lib" "$app/Contents/Frameworks/libcet_ffi.dylib"
cp "$helper" "$app/Contents/MacOS/cet-native-helper"
cp "$cli" "$app/Contents/MacOS/cet"
chmod +x "$app/Contents/MacOS/cet-native-helper" "$app/Contents/MacOS/cet"

echo "→ 本地 ad-hoc 签名（仅用于本机测试）"
codesign --force --sign - "$app/Contents/Frameworks/libcet_ffi.dylib"
codesign --force --sign - "$app/Contents/MacOS/cet-native-helper"
codesign --force --sign - "$app/Contents/MacOS/cet"
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app" >/dev/null
"$app/Contents/MacOS/cet" --help >/dev/null
dart_bin="$(dirname "$flutter_bin")/dart"
if [[ ! -x "$dart_bin" ]]; then dart_bin="$(command -v dart)"; fi
"$dart_bin" app/tool/check_macos_core.dart "$app/Contents/Frameworks/libcet_ffi.dylib"

echo "✓ $app"
echo "  双击打开即可；本机数据目录：$HOME/Library/Application Support/cet/core"
