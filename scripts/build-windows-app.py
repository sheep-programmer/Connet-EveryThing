#!/usr/bin/env python3
"""Build the native Windows x64 release using Flutter, Visual Studio and Rust MSVC."""
import argparse
import os
import platform
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[1]
target = "x86_64-pc-windows-msvc"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial-dll", type=Path, required=True, help="x64 serialport.dll")
    parser.add_argument("--serial-license", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=root / "dist/windows/CET-Windows-x64.zip")
    args = parser.parse_args()
    if sys.platform != "win32" or platform.machine().lower() not in ("amd64", "x86_64"):
        parser.error("Run this native build on Windows x64")
    flutter = shutil.which("flutter")
    if not flutter or not all(p.is_file() for p in (args.serial_dll, args.serial_license)):
        parser.error("Flutter or the serial port runtime files are missing")
    cargo = Path(os.environ.get("CARGO_TARGET_DIR", root / "target"))
    binaries = root / cargo / target / "release"
    subprocess.run(["cargo", "build", "--release", "--locked", "--target", target,
                    "-p", "cet-ffi", "-p", "cet", "-p", "cetd"], cwd=root, check=True)
    subprocess.run([flutter, "pub", "get", "--enforce-lockfile"], cwd=root / "app", check=True)
    subprocess.run([flutter, "build", "windows", "--release", "--no-pub",
                    "--dart-define=CET_CORE=rust"],
                   cwd=root / "app", check=True)
    bundle = root / "app/build/windows/x64/runner/Release"
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as directory:
        out = Path(directory) / "CET"
        shutil.copytree(bundle, out)
        for name in ["cet_ffi.dll", "cet.exe", "cetd.exe"]:
            shutil.copyfile(binaries / name, out / name)
        shutil.copyfile(args.serial_dll, out / "serialport.dll")
        shutil.copyfile(args.serial_license, out / "data/libserialport.LICENSE")
        shutil.copyfile(root / "app/assets/fonts/OFL.txt", out / "data/OFL.txt")
        for name in ["cet_app.exe", "data/app.so", "flutter_windows.dll", "desktop_drop_plugin.dll"]:
            if not (out / name).is_file():
                raise FileNotFoundError(name)
        for command in ["cet.exe", "cetd.exe"]:
            subprocess.run([out / command, "--help"], check=True, capture_output=True, timeout=30)
        archive = Path(directory) / "bundle.zip"
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
            for file in sorted(out.rglob("*")):
                if file.is_file():
                    z.write(file, file.relative_to(out.parent))
        archive.replace(args.output)
    print(args.output)


if __name__ == "__main__":
    main()
