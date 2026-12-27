fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    // Debug builds of the CLI's command parser exceed the default Windows
    // main-thread stack. Reserve space for the CLI only, not for worker threads.
    match std::env::var("CARGO_CFG_TARGET_ENV").as_deref() {
        Ok("msvc") => println!("cargo:rustc-link-arg-bin=cet=/STACK:8388608"),
        Ok("gnu") => println!("cargo:rustc-link-arg-bin=cet=-Wl,--stack,8388608"),
        _ => {}
    }
}
