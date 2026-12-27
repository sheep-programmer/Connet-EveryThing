#!/usr/bin/env bash
# Cross-build the x86_64 Parallels guest used by verify-guest-mesh.py.
set -euo pipefail
cd "$(dirname "$0")/../.."
target=x86_64-pc-windows-gnu
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
export CARGO_PROFILE_DEV_DEBUG=0
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=x86_64-w64-mingw32-gcc
command -v x86_64-w64-mingw32-gcc >/dev/null
command -v x86_64-w64-mingw32-strip >/dev/null
# iroh declares both lib and cdylib. The optional DLL can exceed the
# MinGW export table, while the CLI links only the Rust library.
export RUSTC_WRAPPER="$PWD/scripts/qa/windows-guest-rustc.py"
cargo build --locked -j "${CARGO_BUILD_JOBS:-3}" -p cet --target "$target"
out="$CARGO_TARGET_DIR/$target/debug"
x86_64-w64-mingw32-strip -o "$out/cet-guest.exe" "$out/cet.exe"
echo "$out/cet-guest.exe"
