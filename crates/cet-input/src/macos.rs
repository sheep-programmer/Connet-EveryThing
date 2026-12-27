//! macOS injection through Quartz CGEvent. Posting events requires the
//! Accessibility permission; without it the system silently drops them, so the
//! probe asks `AXIsProcessTrusted` and the driver stays unavailable until the
//! user grants it. Nothing here shells out.

use super::{InputSupport, to_pixel, unavailable};
use anyhow::{Result, bail, ensure};
use cet_api::{InputEvent, PointerButton};
use std::{
    ffi::c_void,
    sync::Mutex,
    time::{Duration, Instant},
};

#[repr(C)]
#[derive(Clone, Copy)]
struct CGPoint {
    x: f64,
    y: f64,
}
#[repr(C)]
#[derive(Clone, Copy)]
struct CGSize {
    width: f64,
    height: f64,
}
#[repr(C)]
#[derive(Clone, Copy)]
struct CGRect {
    origin: CGPoint,
    size: CGSize,
}

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXIsProcessTrusted() -> bool;
    fn CGMainDisplayID() -> u32;
    fn CGDisplayBounds(display: u32) -> CGRect;
    fn CGEventCreate(source: *const c_void) -> *mut c_void;
    fn CGEventGetLocation(event: *const c_void) -> CGPoint;
    fn CGEventCreateMouseEvent(
        source: *const c_void,
        kind: u32,
        position: CGPoint,
        button: u32,
    ) -> *mut c_void;
    fn CGEventCreateKeyboardEvent(source: *const c_void, key: u16, down: bool) -> *mut c_void;
    fn CGEventCreateScrollWheelEvent2(
        source: *const c_void,
        units: u32,
        count: u32,
        w1: i32,
        w2: i32,
        w3: i32,
    ) -> *mut c_void;
    fn CGEventKeyboardSetUnicodeString(event: *mut c_void, len: usize, text: *const u16);
    fn CGEventSetFlags(event: *mut c_void, flags: u64);
    fn CGEventSetIntegerValueField(event: *mut c_void, field: u32, value: i64);
    fn CGEventPost(tap: u32, event: *mut c_void);
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(object: *const c_void);
}

const TAP_HID: u32 = 0;
const FIELD_CLICK_STATE: u32 = 1;
const SCROLL_UNIT_LINE: u32 = 1;
const DOUBLE_CLICK: Duration = Duration::from_millis(400);

// Event types.
const LEFT_DOWN: u32 = 1;
const LEFT_UP: u32 = 2;
const RIGHT_DOWN: u32 = 3;
const RIGHT_UP: u32 = 4;
const MOVED: u32 = 5;
const LEFT_DRAG: u32 = 6;
const RIGHT_DRAG: u32 = 7;
const OTHER_DOWN: u32 = 25;
const OTHER_UP: u32 = 26;
const OTHER_DRAG: u32 = 27;

// Modifier flag masks.
const SHIFT: u64 = 0x0002_0000;
const CONTROL: u64 = 0x0004_0000;
const ALT: u64 = 0x0008_0000;
const COMMAND: u64 = 0x0010_0000;

#[derive(Default)]
struct State {
    flags: u64,
    held: [bool; 3],
    last_click: Option<(Instant, PointerButton, (i32, i32))>,
    clicks: i64,
}

static STATE: Mutex<State> = Mutex::new(State {
    flags: 0,
    held: [false; 3],
    last_click: None,
    clicks: 0,
});

pub fn support() -> InputSupport {
    // SAFETY: plain query with no arguments.
    if unsafe { AXIsProcessTrusted() } {
        InputSupport {
            available: true,
            driver: "macos-cgevent".into(),
            reason: "已获得辅助功能权限".into(),
        }
    } else {
        unavailable("需要在 系统设置 › 隐私与安全性 › 辅助功能 中允许本程序")
    }
}

/// US-layout virtual key codes for exactly the keys the API allows.
fn key_code(key: &str) -> Option<u16> {
    let mut chars = key.chars();
    if let (Some(c), None) = (chars.next(), chars.next()) {
        return Some(match c {
            'a' => 0,
            's' => 1,
            'd' => 2,
            'f' => 3,
            'h' => 4,
            'g' => 5,
            'z' => 6,
            'x' => 7,
            'c' => 8,
            'v' => 9,
            'b' => 11,
            'q' => 12,
            'w' => 13,
            'e' => 14,
            'r' => 15,
            'y' => 16,
            't' => 17,
            '1' => 18,
            '2' => 19,
            '3' => 20,
            '4' => 21,
            '6' => 22,
            '5' => 23,
            '9' => 25,
            '7' => 26,
            '8' => 28,
            '0' => 29,
            'o' => 31,
            'u' => 32,
            'i' => 34,
            'p' => 35,
            'l' => 37,
            'j' => 38,
            'k' => 40,
            'n' => 45,
            'm' => 46,
            _ => return None,
        });
    }
    Some(match key {
        "Enter" => 36,
        "Tab" => 48,
        "Space" => 49,
        "Backspace" => 51,
        "Escape" => 53,
        "Meta" => 55,
        "Shift" => 56,
        "Alt" => 58,
        "Control" => 59,
        "Delete" => 117,
        "Home" => 115,
        "End" => 119,
        "PageUp" => 116,
        "PageDown" => 121,
        "Left" => 123,
        "Right" => 124,
        "Down" => 125,
        "Up" => 126,
        "F1" => 122,
        "F2" => 120,
        "F3" => 99,
        "F4" => 118,
        "F5" => 96,
        "F6" => 97,
        "F7" => 98,
        "F8" => 100,
        "F9" => 101,
        "F10" => 109,
        "F11" => 103,
        "F12" => 111,
        _ => return None,
    })
}

fn modifier_flag(key: &str) -> u64 {
    match key {
        "Shift" => SHIFT,
        "Control" => CONTROL,
        "Alt" => ALT,
        "Meta" => COMMAND,
        _ => 0,
    }
}

fn button_index(button: PointerButton) -> usize {
    match button {
        PointerButton::Left => 0,
        PointerButton::Right => 1,
        PointerButton::Middle => 2,
    }
}

fn post(event: *mut c_void, flags: u64) -> Result<()> {
    ensure!(!event.is_null(), "could not create event");
    // SAFETY: `event` is a non-null CF object we own; it is released exactly once.
    unsafe {
        CGEventSetFlags(event, flags);
        CGEventPost(TAP_HID, event);
        CFRelease(event);
    }
    Ok(())
}

fn screen() -> CGRect {
    // SAFETY: plain queries.
    unsafe { CGDisplayBounds(CGMainDisplayID()) }
}

fn pointer_now() -> CGPoint {
    // SAFETY: a NULL-source event reports the current pointer; released below.
    unsafe {
        let event = CGEventCreate(std::ptr::null());
        if event.is_null() {
            return CGPoint { x: 0.0, y: 0.0 };
        }
        let at = CGEventGetLocation(event);
        CFRelease(event);
        at
    }
}

fn mouse_event(
    kind: u32,
    at: CGPoint,
    button: PointerButton,
    flags: u64,
    clicks: i64,
) -> Result<()> {
    // SAFETY: arguments are plain values; the result is checked in `post`.
    let event =
        unsafe { CGEventCreateMouseEvent(std::ptr::null(), kind, at, button_index(button) as u32) };
    if !event.is_null() && clicks > 0 {
        // SAFETY: `event` is non-null.
        unsafe { CGEventSetIntegerValueField(event, FIELD_CLICK_STATE, clicks) };
    }
    post(event, flags)
}

fn apply(state: &mut State, event: &InputEvent) -> Result<()> {
    match event {
        InputEvent::MouseMove { x, y } => {
            let bounds = screen();
            let at = CGPoint {
                x: bounds.origin.x + f64::from(to_pixel(*x, bounds.size.width as u32)),
                y: bounds.origin.y + f64::from(to_pixel(*y, bounds.size.height as u32)),
            };
            // A held button turns motion into a drag, which apps treat differently.
            let (kind, button) = if state.held[0] {
                (LEFT_DRAG, PointerButton::Left)
            } else if state.held[1] {
                (RIGHT_DRAG, PointerButton::Right)
            } else if state.held[2] {
                (OTHER_DRAG, PointerButton::Middle)
            } else {
                (MOVED, PointerButton::Left)
            };
            mouse_event(kind, at, button, state.flags, 0)
        }
        InputEvent::MouseButton { button, pressed } => {
            let at = pointer_now();
            let index = button_index(*button);
            state.held[index] = *pressed;
            let (down, up) = match button {
                PointerButton::Left => (LEFT_DOWN, LEFT_UP),
                PointerButton::Right => (RIGHT_DOWN, RIGHT_UP),
                PointerButton::Middle => (OTHER_DOWN, OTHER_UP),
            };
            let clicks = if *pressed {
                let now = Instant::now();
                let spot = (at.x as i32, at.y as i32);
                let repeat = state.last_click.is_some_and(|(t, b, s)| {
                    b == *button && now.duration_since(t) < DOUBLE_CLICK && s == spot
                });
                state.clicks = if repeat { state.clicks + 1 } else { 1 };
                state.last_click = Some((now, *button, spot));
                state.clicks
            } else {
                state.clicks.max(1)
            };
            mouse_event(
                if *pressed { down } else { up },
                at,
                *button,
                state.flags,
                clicks,
            )
        }
        InputEvent::Scroll { dx, dy } => {
            // Positive dy means "down" for the controller; Quartz scrolls up for positive.
            // SAFETY: plain values; null checked in `post`.
            let event = unsafe {
                CGEventCreateScrollWheelEvent2(
                    std::ptr::null(),
                    SCROLL_UNIT_LINE,
                    2,
                    -i32::from(*dy),
                    -i32::from(*dx),
                    0,
                )
            };
            post(event, state.flags)
        }
        InputEvent::Key { key, pressed } => {
            let code = key_code(key).ok_or_else(|| anyhow::anyhow!("key not allowed"))?;
            let flag = modifier_flag(key);
            if *pressed {
                state.flags |= flag;
            } else {
                state.flags &= !flag;
            }
            // SAFETY: plain values; null checked in `post`.
            let event = unsafe { CGEventCreateKeyboardEvent(std::ptr::null(), code, *pressed) };
            post(event, state.flags)
        }
        InputEvent::Text { text } => {
            for unit in text.encode_utf16().collect::<Vec<_>>().chunks(16) {
                for down in [true, false] {
                    // SAFETY: virtual key 0 is a carrier; the Unicode string overrides it.
                    let event = unsafe { CGEventCreateKeyboardEvent(std::ptr::null(), 0, down) };
                    if event.is_null() {
                        bail!("could not create event");
                    }
                    // SAFETY: `unit` outlives the call and its length is passed.
                    unsafe { CGEventKeyboardSetUnicodeString(event, unit.len(), unit.as_ptr()) };
                    post(event, state.flags)?;
                }
            }
            Ok(())
        }
    }
}

pub fn inject(events: &[InputEvent]) -> Result<()> {
    ensure!(
        support().available,
        "macOS accessibility permission is required"
    );
    let mut state = STATE.lock().unwrap_or_else(|e| e.into_inner());
    for event in events {
        apply(&mut state, event)?;
    }
    Ok(())
}

pub fn release_all() -> Result<()> {
    if !support().available {
        return Ok(());
    }
    let mut state = STATE.lock().unwrap_or_else(|e| e.into_inner());
    let at = pointer_now();
    for (index, (button, up)) in [
        (PointerButton::Left, LEFT_UP),
        (PointerButton::Right, RIGHT_UP),
        (PointerButton::Middle, OTHER_UP),
    ]
    .into_iter()
    .enumerate()
    {
        if state.held[index] {
            state.held[index] = false;
            mouse_event(up, at, button, 0, 1)?;
        }
    }
    for (key, flag) in [
        ("Shift", SHIFT),
        ("Control", CONTROL),
        ("Alt", ALT),
        ("Meta", COMMAND),
    ] {
        if state.flags & flag != 0 {
            state.flags &= !flag;
            // SAFETY: plain values; null checked in `post`.
            let event = unsafe {
                CGEventCreateKeyboardEvent(std::ptr::null(), key_code(key).unwrap_or(0), false)
            };
            post(event, state.flags)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_key_the_api_allows_has_a_code_and_nothing_else_does() {
        for key in cet_api::INPUT_NAMED_KEYS {
            assert!(key_code(key).is_some(), "{key}");
        }
        for c in ('a'..='z').chain('0'..='9') {
            assert!(key_code(&c.to_string()).is_some(), "{c}");
        }
        for bad in ["F13", "A", "", "ctrl", "ab", "-", "XF86Eject"] {
            assert!(key_code(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn key_codes_are_unique() {
        let mut seen = std::collections::BTreeMap::new();
        let all = ('a'..='z')
            .chain('0'..='9')
            .map(|c| c.to_string())
            .chain(cet_api::INPUT_NAMED_KEYS.iter().map(|k| (*k).to_owned()));
        for key in all {
            let code = key_code(&key).unwrap();
            assert!(
                seen.insert(code, key.clone()).is_none(),
                "{key} duplicates {code}"
            );
        }
    }

    #[test]
    fn only_modifier_keys_change_the_flags() {
        for key in cet_api::INPUT_NAMED_KEYS {
            let expected = matches!(*key, "Shift" | "Control" | "Alt" | "Meta");
            assert_eq!(modifier_flag(key) != 0, expected, "{key}");
        }
    }

    #[test]
    fn the_probe_answers_without_touching_input() {
        let support = support();
        assert_eq!(support.available, support.driver == "macos-cgevent");
    }
}
