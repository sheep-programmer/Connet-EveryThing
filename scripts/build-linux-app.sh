#!/usr/bin/env bash
# Native Linux build. With --package, consume a release bundle and Rust outputs
# already built for this architecture (e.g. by a separate CI job).
set -euo pipefail
umask 022
export LC_ALL=C
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${CET_DIST_DIR:-$root/dist/linux}"
case "$(uname -sm)" in
  "Linux x86_64") arch=x64; debarch=amd64; machine="Advanced Micro Devices X86-64" ;;
  "Linux aarch64") arch=arm64; debarch=arm64; machine="AArch64" ;;
  *) echo "Requires Linux x86_64 or aarch64." >&2; exit 2 ;;
esac
if [[ $# == 0 ]]; then
  cd "$root"
  cargo build --release --locked -p cet -p cetd -p cet-ffi
  rust="$(cargo metadata --no-deps --format-version=1 | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')/release"
  (cd app; flutter pub get --enforce-lockfile; flutter build linux --release --no-pub --dart-define=CET_CORE=rust)
  bundle="$root/app/build/linux/$arch/release/bundle"
elif [[ $# == 3 && $1 == --package ]]; then
  bundle="$2"
  rust="$3"
else
  echo "Usage: $0 [--package FLUTTER_BUNDLE RUST_RELEASE_DIR]" >&2
  exit 2
fi

version=$(awk '/^version:/ {print $2; exit}' "$root/app/pubspec.yaml")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([+.-][a-zA-Z0-9.-]+)?$ ]]
name="CET-Linux-$arch"
mkdir -p "$out"
stage="$(mktemp -d)"
trap 'rm -r -- "$stage"' EXIT
pkg="$stage/deb"
app="$pkg/opt/cet"
mkdir -p "$app" "$stage/server" "$pkg/DEBIAN" "$pkg/usr/bin"
cp -R "$bundle/." "$app/"
install -m 755 "$rust"/{cet,cetd} "$app/"
install -m 755 "$rust/libcet_ffi.so" "$app/lib/"
install -m 644 "$root/app/assets/fonts/OFL.txt" "$app/data/"
for f in "$app"/{cet,cetd,cet_app} "$app"/lib/{libflutter_linux_gtk,libdesktop_drop_plugin,libapp,libcet_ffi}.so; do
  got="$(readelf -h "$f" | sed -n 's/^ *Machine: *//p')"
  [[ "$got" == "$machine" ]] || { echo "Wrong architecture: $f ($got)" >&2; exit 1; }
  if [[ "$f" != "$app/lib/libapp.so" ]]; then
    libs="$(LD_LIBRARY_PATH="$app/lib" ldd "$f")"
    if grep -q "not found" <<<"$libs"; then echo "$libs" >&2; exit 1; fi
  fi
done
if ldd "$app/cet_app" | grep -q 'not found'; then
  echo 'The desktop client cannot resolve its bundled libraries.' >&2
  exit 1
fi
for asset in data/icudtl.dat data/flutter_assets/AssetManifest.bin data/flutter_assets/assets/branding/cet-mark.png;do
  test -s "$app/$asset"
done
# A standalone host should never need the desktop runtime.
for bin in cet cetd; do
  "$app/$bin" --help >/dev/null
  cp "$app/$bin" "$stage/server"
  ln -s "/opt/cet/$bin" "$pkg/usr/bin/$bin"
done
chmod -R u=rwX,go=rX "$app"
tar --owner=0 --group=0 -C "$pkg/opt" -czf "$out/$name.tar.gz" cet
tar --owner=0 --group=0 -C "$stage" -czf "$out/$name-server.tar.gz" server

if command -v dpkg-deb >/dev/null; then
  install -Dm644 "$app/data/flutter_assets/assets/branding/cet-mark.png" "$pkg/usr/share/pixmaps/dev.cet.cet_app.png"
  mkdir -p "$pkg/usr/share/applications"
  cat >"$pkg/usr/share/applications/dev.cet.cet_app.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=CET
GenericName=Device workspace
GenericName[zh_CN]=设备工作区
Exec=/opt/cet/cet_app
Icon=dev.cet.cet_app
Terminal=false
Categories=Network;RemoteAccess;
StartupWMClass=cet_app
DESKTOP
  cat >"$pkg/DEBIAN/control" <<CONTROL
Package: cet-desktop
Version: $version
Architecture: $debarch
Maintainer: CET
Section: net
Priority: optional
Depends: libc6 (>= 2.36), libstdc++6, libgcc-s1, libgtk-3-0, libgl1, libegl1, libgles2, libepoxy0, libx11-6, libglib2.0-0, ca-certificates
Recommends: fonts-noto-cjk, libserialport0, libserialport-dev
Suggests: bubblewrap, xdotool, alsa-utils
Description: CET device workspace, client and node daemon
CONTROL
  dpkg-deb -Zgzip -z5 --root-owner-group --build "$pkg" "$out/$name.deb"
fi
(cd "$out"; sha256sum "$name"*.tar.gz > "$name.sha256"
 if [[ -f "$name.deb" ]]; then sha256sum "$name.deb" >> "$name.sha256"; fi
 sha256sum -c "$name.sha256")
