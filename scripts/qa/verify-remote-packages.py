#!/usr/bin/env python3
"""Verify this acceptance run's Mac app and ARM64 Android APK.

Compare runtime sections rather than complete files: codesign and Gradle strip
legitimately change signature/debug metadata. No third-party modules required.
"""
import argparse
import hashlib
import json
import struct
import subprocess
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
FONTS = (
    "fonts/MaterialIcons-Regular.otf",
    "assets/fonts/JetBrainsMonoNerdFontMono-Regular.ttf",
    "assets/fonts/JetBrainsMonoNL-Regular.ttf",
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def macho_sections(data):
    assert data[:4] == b"\xcf\xfa\xed\xfe", "Expected arm64 Mach-O"
    count = struct.unpack_from("<I", data, 16)[0]
    position = 32
    result = {}
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, position)
        if command == 0x19:  # LC_SEGMENT_64
            sections = struct.unpack_from("<I", data, position + 64)[0]
            for index in range(sections):
                section = position + 72 + index * 80
                name = data[section:section + 16].split(b"\0")[0].decode()
                segment = data[section + 16:section + 32].split(b"\0")[0].decode()
                length = struct.unpack_from("<Q", data, section + 40)[0]
                offset = struct.unpack_from("<I", data, section + 48)[0]
                flags = struct.unpack_from("<I", data, section + 64)[0]
                if flags & 0xff not in (1, 12, 18):  # zero-fill sections
                    result[f"{segment},{name}"] = (
                        length, digest(data[offset:offset + length])
                    )
        position += size
    assert result, "No Mach-O sections found"
    return result


def elf_sections(data):
    assert data[:6] == b"\x7fELF\x02\x01", "Expected little-endian ELF64"
    table_offset = struct.unpack_from("<Q", data, 40)[0]
    entry_size, count, names_index = struct.unpack_from("<HHH", data, 58)
    sections = [
        struct.unpack_from("<IIQQQQIIQQ", data, table_offset + index * entry_size)
        for index in range(count)
    ]
    names = sections[names_index]
    table = data[names[4]:names[4] + names[5]]
    result = {}
    for section in sections:
        if section[2] & 2:  # SHF_ALLOC, including zero-fill size
            name = table[section[0]:].split(b"\0")[0].decode()
            result[name] = (
                section[5],
                None if section[1] == 8 else digest(
                    data[section[4]:section[4] + section[5]]
                ),
            )
    assert result, "No allocated ELF sections found"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile', choices=('debug', 'release'), default='debug')
    profile = parser.parse_args().profile
    app = REPO / f"app/build/macos/Build/Products/{profile.title()}/cet_app.app"
    lib = app / "Contents/Frameworks/libcet_ffi.dylib"
    source = macho_sections((REPO / f"target/{profile}/libcet_ffi.dylib").read_bytes())
    assert source == macho_sections(lib.read_bytes()), "Mac core differs"
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)],
                   check=True)
    symbols = subprocess.run(["nm", "-gU", str(lib)], capture_output=True,
                             text=True, check=True).stdout
    for name in ("cet_core_new", "cet_host_start", "cet_host_status",
                 "cet_host_stop", "cet_host_end_sessions"):
        assert f"_{name}" in symbols, f"Missing Mac export: {name}"
    for name in ("cet", "cet-native-helper"):
        assert (app / "Contents/MacOS" / name).stat().st_size > 1000
    assets = app / "Contents/Frameworks/App.framework/Resources/flutter_assets"
    for font in FONTS:
        assert (assets / font).stat().st_size > 1000, f"Missing Mac font: {font}"

    apk = REPO / f"app/build/app/outputs/flutter-apk/app-{profile}.apk"
    core = REPO / "app/android/app/src/main/jniLibs/arm64-v8a/libcet_ffi.so"
    with zipfile.ZipFile(apk) as archive:
        entries = archive.namelist()
        libraries = [name for name in entries if name.startswith("lib/")
                     and name.endswith("/libcet_ffi.so")]
        assert libraries == ["lib/arm64-v8a/libcet_ffi.so"], libraries
        assert all(not name.startswith("lib/") or
                   name.split("/")[1] == "arm64-v8a" for name in entries)
        assert not any("/libiroh" in name for name in entries)
        elf = elf_sections(core.read_bytes())
        assert elf == elf_sections(archive.read(libraries[0])), "Android core differs"
        for font in FONTS:
            assert archive.getinfo(f"assets/flutter_assets/{font}").file_size > 1000
    result = {
        "mac_sections_matched": len(source),
        "mac_signature_verified": True,
        "android_abis": ["arm64-v8a"],
        "android_sections_matched": len(elf),
        "fonts_verified": True,
        "apk_sha256": digest(apk.read_bytes()),
        "apk_bytes": apk.stat().st_size,
    }
    (REPO / "target/qa-final-packages.json").write_text(
        json.dumps(result, indent=2) + "\n"
    )
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
