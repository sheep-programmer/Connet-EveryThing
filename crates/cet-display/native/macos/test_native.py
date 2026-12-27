#!/usr/bin/env python3
"""No-permission native tests and deployment checks, using only the local Xcode SDK."""
from pathlib import Path
import platform
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent


def run(*args):
    return subprocess.check_output(args, text=True)


def check_loads(path, minimum):
    text = run("xcrun", "otool", "-l", str(path))
    assert f"minos {minimum}" in text, text
    loads = []
    for block in text.split("Load command "):
        if "LC_LOAD_DYLIB" not in block and "LC_LOAD_WEAK_DYLIB" not in block:
            continue
        name = next(line.strip().split(" (offset")[0][5:]
                    for line in block.splitlines() if line.strip().startswith("name "))
        loads.append((name, "LC_LOAD_WEAK_DYLIB" in block))
        assert "Xcode" not in name and "/Toolchains/" not in name, name
        if "libswift" in name:
            assert name.startswith("/usr/lib/swift/"), name
    sck = [weak for name, weak in loads if "ScreenCaptureKit.framework/" in name]
    assert sck == [True], loads
    assert "/Applications/" not in "\n".join(
        line for line in text.splitlines() if "path " in line
    ), "deployment must not carry an Xcode rpath"
    print(f"{path.name}: minimum {minimum}, SCK weak, Swift runtime from system")


with tempfile.TemporaryDirectory(prefix="cet-macos-native-") as tmp:
    out = Path(tmp)
    for arch, minimum in [("arm64", "11.0"), ("x86_64", "10.15")]:
        target = f"{arch}-apple-macosx{minimum}"
        binary = out / f"tests-{arch}"
        run("xcrun", "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
            "-target", target, "-o", str(binary), str(HERE / "Capture.swift"),
            str(HERE / "Tests.swift"))
        check_loads(binary, minimum)
        if arch == platform.machine():
            print(run(str(binary)), end="")

        # Emulate Rust/clang linking the static shim without the Swift linker driver.
        obj = out / f"capture-{arch}.o"
        run("xcrun", "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
            "-emit-object", "-target", target,
            "-Xfrontend", "-disable-autolink-framework", "-Xfrontend", "ScreenCaptureKit",
            str(HERE / "Capture.swift"), "-o", str(obj))
        archive = out / f"libcapture-{arch}.a"
        run("xcrun", "ar", "crs", str(archive), str(obj))
        host = out / "host.c"
        host.write_text('#include "capture.h"\n'
                        'int main(void) {\n'
                        '  size_t written = 99;\n'
                        '  int32_t support = cet_macos_audio_support(UINT32_MAX);\n'
                        '  if (support == 4 || support == 6) return 1;\n'
                        '  if (cet_macos_frame_support() != support) return 2;\n'
                        '  uint32_t w = 99, h = 99;\n'
                        '  if (cet_macos_frame_capture(0, 0, &written, &w, &h, 0) != 7 || written || w || h) return 3;\n'
                        '  return cet_macos_audio_capture(0, 0, 0, &written, 0) != 7 || written != 0;\n'
                        '}\n')
        swiftc = Path(run("xcrun", "--find", "swiftc").strip())
        runtime = swiftc.parent.parent / "lib/swift/macosx"
        sdk = Path(run("xcrun", "--sdk", "macosx", "--show-sdk-path").strip())
        smoke = out / f"clang-{arch}"
        run("xcrun", "clang", "-target", target, "-isysroot", str(sdk),
            "-I", str(HERE), str(host), str(archive),
            "-L", str(runtime), "-L", str(sdk / "usr/lib/swift"),
            "-framework", "ScreenCaptureKit", "-framework", "CoreGraphics",
            "-framework", "CoreMedia", "-framework", "AudioToolbox", "-framework", "Foundation",
            "-framework", "ImageIO", "-framework", "CoreVideo", "-framework", "VideoToolbox",
            "-o", str(smoke))
        check_loads(smoke, minimum)
        if arch == platform.machine():
            run(str(smoke))
