//! Real CGEvent injection on macOS. It nudges the pointer by 1% of the screen and
//! puts it back, but only with `CET_LIVE_INPUT_TEST=1` AND the Accessibility
//! permission; without the permission the driver reports itself unavailable and
//! this test does nothing.
#![cfg(target_os = "macos")]

use cet_api::InputEvent;
use cet_input::{inject, support};
use std::process::Command;

/// (x, y) of the pointer with a top-left origin, plus the main screen size.
fn pointer_and_screen() -> (f64, f64, f64, f64) {
    let script = r#"ObjC.import("Cocoa");
        const p = $.NSEvent.mouseLocation; const f = $.NSScreen.screens.js[0].frame;
        [p.x, f.size.height - p.y, f.size.width, f.size.height].join(",")"#;
    let out = Command::new("osascript")
        .args(["-l", "JavaScript", "-e", script])
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    let v: Vec<f64> = text
        .trim()
        .split(',')
        .map(|n| n.parse().expect("number"))
        .collect();
    (v[0], v[1], v[2], v[3])
}

#[test]
fn the_pointer_moves_and_comes_back() {
    if std::env::var_os("CET_LIVE_INPUT_TEST").is_none() {
        eprintln!("skipped: set CET_LIVE_INPUT_TEST=1 (this nudges the pointer)");
        return;
    }
    let support = support();
    if !support.available {
        assert!(
            std::env::var_os("CET_REQUIRE_INPUT_TESTS").is_none(),
            "required but unavailable: {}",
            support.reason
        );
        eprintln!("skipped: {}", support.reason);
        return;
    }
    let (x, y, w, h) = pointer_and_screen();
    let (fx, fy) = ((x / w) as f32, (y / h) as f32);
    let target = ((fx + 0.01).min(0.99), fy);
    inject(&[InputEvent::MouseMove {
        x: target.0,
        y: target.1,
    }])
    .unwrap();
    std::thread::sleep(std::time::Duration::from_millis(150));
    let (nx, ny, _, _) = pointer_and_screen();
    let tolerance = w * 0.003;
    assert!(
        (nx - f64::from(target.0) * w).abs() <= tolerance,
        "x {nx} vs {}",
        f64::from(target.0) * w
    );
    assert!((ny - y).abs() <= tolerance, "y {ny} vs {y}");
    inject(&[InputEvent::MouseMove { x: fx, y: fy }]).unwrap();
}
