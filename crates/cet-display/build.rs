use std::{env, path::PathBuf, process::Command};

fn output(command: &mut Command) -> String {
    let result = command.output().expect("run local Xcode tool");
    assert!(
        result.status.success(),
        "{command:?} failed:\n{}",
        String::from_utf8_lossy(&result.stderr)
    );
    String::from_utf8(result.stdout).expect("Xcode output is UTF-8")
}

fn main() {
    println!("cargo:rerun-if-changed=native/macos/Capture.swift");
    println!("cargo:rerun-if-changed=native/macos/capture.h");
    for name in ["DEVELOPER_DIR", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET"] {
        println!("cargo:rerun-if-env-changed={name}");
    }
    // Android/Linux do not invoke Xcode or link Swift.
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let arch = match env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        other => panic!("unsupported macOS architecture: {other}"),
    };
    let minimum = env::var("MACOSX_DEPLOYMENT_TARGET").unwrap_or_else(|_| "10.15".into());
    let target = format!("{arch}-apple-macosx{minimum}");
    let sdk = output(Command::new("xcrun").args(["--sdk", "macosx", "--show-sdk-path"]));
    let swiftc = PathBuf::from(output(Command::new("xcrun").args(["--find", "swiftc"])).trim());
    let swift_lib = swiftc
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("lib/swift/macosx");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let object = out.join("cet_macos_capture.o");
    output(
        Command::new(&swiftc)
            .args([
                "-swift-version",
                "5",
                "-O",
                "-parse-as-library",
                "-emit-object",
                "-module-name",
                "CETMacCapture",
                "-target",
                &target,
                "-sdk",
                sdk.trim(),
                // Link explicitly below; every SCK reference is availability guarded.
                "-Xfrontend",
                "-disable-autolink-framework",
                "-Xfrontend",
                "ScreenCaptureKit",
            ])
            .arg("native/macos/Capture.swift")
            .arg("-o")
            .arg(&object),
    );
    output(
        Command::new("xcrun")
            .arg("ar")
            .arg("crs")
            .arg(out.join("libcet_macos_capture.a"))
            .arg(object),
    );
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-search=native={}", swift_lib.display());
    println!(
        "cargo:rustc-link-search=native={}/usr/lib/swift",
        sdk.trim()
    );
    println!("cargo:rustc-link-lib=static=cet_macos_capture");
    println!("cargo:rustc-link-lib=framework=CoreGraphics");
    println!("cargo:rustc-link-lib=framework=CoreMedia");
    println!("cargo:rustc-link-lib=framework=AudioToolbox");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=ImageIO");
    println!("cargo:rustc-link-lib=framework=CoreVideo");
    println!("cargo:rustc-link-lib=framework=VideoToolbox");
    // ld marks this LC_LOAD_WEAK_DYLIB because the SDK's symbols are all
    // weak imports at our deployment target (SCK starts at macOS 12.3).
    // Rust's stable linker interface has no `+weak` framework modifier.
    println!("cargo:rustc-link-lib=framework=ScreenCaptureKit");
    // Swift objects carry autolink directives for their actual runtime libraries.
    // Resolve those from the SDK/toolchain at link time, and from the OS at runtime.
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
}
