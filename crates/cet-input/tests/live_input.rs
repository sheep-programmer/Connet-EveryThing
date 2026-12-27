//! Real injection against a real X server. It moves the pointer and types, so it
//! never runs unless `CET_LIVE_INPUT_TEST=1` (the Linux container check sets it
//! under Xvfb). With `CET_REQUIRE_INPUT_TESTS=1` a missing driver is a failure.
#![cfg(target_os = "linux")]

use cet_api::{InputEvent, PointerButton};
use cet_input::{inject, release_all, support};
use std::{
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::{Duration, Instant},
};

fn enabled() -> bool {
    if std::env::var_os("CET_LIVE_INPUT_TEST").is_none() {
        eprintln!("skipped: set CET_LIVE_INPUT_TEST=1 (this moves the pointer)");
        return false;
    }
    let support = support();
    if support.available {
        return true;
    }
    assert!(
        std::env::var_os("CET_REQUIRE_INPUT_TESTS").is_none(),
        "input driver required but unavailable: {}",
        support.reason
    );
    eprintln!("skipped: {}", support.reason);
    false
}

fn pointer() -> (i32, i32) {
    let out = Command::new("xdotool")
        .arg("getmouselocation")
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    let field = |name: &str| -> i32 {
        text.split_whitespace()
            .find_map(|part| part.strip_prefix(name))
            .and_then(|v| v.parse().ok())
            .expect("pointer field")
    };
    (field("x:"), field("y:"))
}

/// A genuine X client that prints every key/button event it receives.
struct Listener {
    child: Child,
    lines: mpsc::Receiver<String>,
}

impl Listener {
    fn start() -> Self {
        let mut child = Command::new("xev")
            .args(["-root", "-event", "keyboard", "-event", "mouse"])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("xev (x11-utils) is required");
        let stdout = child.stdout.take().unwrap();
        let (tx, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let _ = tx.send(line);
            }
        });
        std::thread::sleep(Duration::from_millis(600));
        Self { child, lines }
    }

    fn saw(&self, needle: &str) -> bool {
        let deadline = Instant::now() + Duration::from_secs(4);
        while Instant::now() < deadline {
            if let Ok(line) = self.lines.recv_timeout(Duration::from_millis(100))
                && line.contains(needle)
            {
                return true;
            }
        }
        false
    }
}

impl Drop for Listener {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[test]
fn pointer_lands_on_the_mapped_pixel() {
    if !enabled() {
        return;
    }
    inject(&[InputEvent::MouseMove { x: 0.25, y: 0.5 }]).unwrap();
    let geometry = String::from_utf8(
        Command::new("xdotool")
            .arg("getdisplaygeometry")
            .output()
            .unwrap()
            .stdout,
    )
    .unwrap();
    let mut dims = geometry
        .split_whitespace()
        .map(|v| v.parse::<f32>().unwrap());
    let (w, h) = (dims.next().unwrap(), dims.next().unwrap());
    let expect = (
        (0.25 * (w - 1.0)).round() as i32,
        (0.5 * (h - 1.0)).round() as i32,
    );
    assert_eq!(pointer(), expect);
    // Corners are reachable and never overshoot the screen.
    inject(&[InputEvent::MouseMove { x: 1.0, y: 1.0 }]).unwrap();
    assert_eq!(pointer(), (w as i32 - 1, h as i32 - 1));
    inject(&[InputEvent::MouseMove { x: 0.0, y: 0.0 }]).unwrap();
    assert_eq!(pointer(), (0, 0));
}

#[test]
fn keys_text_buttons_and_scroll_reach_a_real_client() {
    if !enabled() {
        return;
    }
    let listener = Listener::start();
    inject(&[
        InputEvent::Key {
            key: "a".into(),
            pressed: true,
        },
        InputEvent::Key {
            key: "a".into(),
            pressed: false,
        },
    ])
    .unwrap();
    assert!(listener.saw("keysym 0x61"), "key a");
    inject(&[
        InputEvent::Key {
            key: "Enter".into(),
            pressed: true,
        },
        InputEvent::Key {
            key: "Enter".into(),
            pressed: false,
        },
    ])
    .unwrap();
    assert!(listener.saw("keysym 0xff0d"), "Return");
    inject(&[InputEvent::Text { text: "q".into() }]).unwrap();
    assert!(listener.saw("keysym 0x71"), "typed q");
    inject(&[
        InputEvent::MouseButton {
            button: PointerButton::Left,
            pressed: true,
        },
        InputEvent::MouseButton {
            button: PointerButton::Left,
            pressed: false,
        },
    ])
    .unwrap();
    assert!(listener.saw("button 1,"), "left button");
    inject(&[InputEvent::Scroll { dx: 0, dy: 1 }]).unwrap();
    assert!(listener.saw("button 5,"), "scroll down");
    inject(&[InputEvent::Scroll { dx: 0, dy: -1 }]).unwrap();
    assert!(listener.saw("button 4,"), "scroll up");
}

#[test]
fn release_all_frees_a_held_modifier() {
    if !enabled() {
        return;
    }
    let listener = Listener::start();
    inject(&[InputEvent::Key {
        key: "Shift".into(),
        pressed: true,
    }])
    .unwrap();
    assert!(listener.saw("KeyPress"), "shift down");
    release_all().unwrap();
    assert!(
        listener.saw("KeyRelease"),
        "release_all must lift the held key"
    );
}

#[test]
fn shell_metacharacters_are_typed_not_executed() {
    if !enabled() {
        return;
    }
    let marker = std::env::temp_dir().join("cet-input-should-not-exist");
    let _ = std::fs::remove_file(&marker);
    let listener = Listener::start();
    let text = format!(
        "$(touch {}); `touch {}`",
        marker.display(),
        marker.display()
    );
    inject(&[InputEvent::Text { text }]).unwrap();
    assert!(
        listener.saw("keysym 0x24"),
        "the dollar sign is typed as a plain key"
    );
    assert!(!marker.exists(), "text must never reach a shell");
}
