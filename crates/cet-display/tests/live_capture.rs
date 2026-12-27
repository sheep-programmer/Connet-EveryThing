//! Captures a real frame when the host has a display session. Most CI and
//! container environments do not, so the default is to skip; set
//! `CET_REQUIRE_DISPLAY_TESTS=1` where a display is guaranteed (for example under
//! Xvfb) so a missing driver fails loudly instead of passing silently.
use cet_display::{capture_frame, support};

const LIMIT: usize = 4 * 1024 * 1024;

fn display_or_skip() -> bool {
    let support = support();
    if support.available {
        return true;
    }
    assert!(
        std::env::var_os("CET_REQUIRE_DISPLAY_TESTS").is_none(),
        "a display driver is required here but unavailable: {}",
        support.reason
    );
    eprintln!("skipped: no display driver ({})", support.reason);
    false
}

#[test]
fn captures_a_real_bounded_frame() {
    if !display_or_skip() {
        return;
    }
    let frame = capture_frame(LIMIT).expect("real capture");
    assert!(frame.width > 0 && frame.height > 0 && frame.width <= 1280);
    assert!(!frame.image.is_empty() && frame.image.len() <= LIMIT);
    // The declared type must match the bytes actually returned.
    match frame.mime_type.as_str() {
        "image/png" => assert!(frame.image.starts_with(b"\x89PNG\r\n\x1a\n")),
        "image/jpeg" => assert!(frame.image.starts_with(&[0xff, 0xd8, 0xff])),
        other => panic!("unexpected mime type {other}"),
    }
    // Lets an environment with a known screen verify the resize pipeline too.
    if let Ok(expected) = std::env::var("CET_EXPECT_FRAME_SIZE") {
        assert_eq!(format!("{}x{}", frame.width, frame.height), expected);
    }
}

#[test]
fn an_oversized_frame_is_refused_not_truncated() {
    if !display_or_skip() {
        return;
    }
    // Prove the display works first; otherwise a broken driver would pass this
    // test for the wrong reason.
    capture_frame(LIMIT).expect("capture must work before testing the limit");
    assert!(
        capture_frame(64).is_err(),
        "a frame larger than the limit must fail closed"
    );
}
