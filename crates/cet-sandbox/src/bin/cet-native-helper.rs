//! Internal process-lifetime supervisor. Never invoke it as an end-user shell.
#[cfg(target_os = "macos")]
#[path = "../native/macos_helper.rs"]
mod macos_helper;

fn main() {
    #[cfg(target_os = "macos")]
    match macos_helper::run() {
        Ok(code) => std::process::exit(code),
        Err(error) => {
            eprintln!("native helper: {error:#}");
            std::process::exit(125);
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        eprintln!("cet-native-helper is only used on macOS");
        std::process::exit(125);
    }
}
