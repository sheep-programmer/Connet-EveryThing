//! Models an embedding runtime that owns/reaps child exits. The capture driver
//! must not depend on the process's SIGCHLD policy or command-line tools.
#![cfg(target_os = "macos")]

use cet_display::{DEFAULT_MAX_FRAME_BYTES, capture_frame, support};

unsafe extern "C" {
    fn signal(number: i32, handler: usize) -> usize;
}

#[test]
fn native_frame_survives_an_embedding_runtime_that_reaps_child_exits() {
    let support = support();
    if !support.available {
        assert!(
            std::env::var_os("CET_REQUIRE_DISPLAY_TESTS").is_none(),
            "{}",
            support.reason
        );
        eprintln!("skipped: {}", support.reason);
        return;
    }
    // Darwin SIGCHLD=20, SIG_IGN=1. Ignoring SIGCHLD auto-reaps subprocesses:
    // the old Command::try_wait capture path then fails with ECHILD.
    struct RestoreSignal(usize);
    impl Drop for RestoreSignal {
        fn drop(&mut self) {
            unsafe { signal(20, self.0) };
        }
    }
    let previous = unsafe { signal(20, 1) };
    assert_ne!(previous, usize::MAX, "install SIGCHLD regression fixture");
    let _restore = RestoreSignal(previous);
    let frame = capture_frame(DEFAULT_MAX_FRAME_BYTES)
        .expect("native screenshot must work when another runtime owns child exits");
    assert_eq!(frame.mime_type, "image/jpeg");
    assert!(frame.image.starts_with(&[0xff, 0xd8, 0xff]));
    assert!(!frame.image.is_empty() && frame.image.len() <= DEFAULT_MAX_FRAME_BYTES);
    assert!((1..=1280).contains(&frame.width) && (1..=1280).contains(&frame.height));
    eprintln!(
        "native frame with SIGCHLD auto-reaping: {}x{}, {} JPEG bytes",
        frame.width,
        frame.height,
        frame.image.len()
    );
}
