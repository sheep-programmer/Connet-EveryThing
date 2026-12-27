//! X11 injection through `xdotool`, always called with an argument vector (never
//! a shell). Wayland sessions are refused: `xdotool` would only reach XWayland
//! clients, which looks like success while most windows ignore it.

use super::{InputSupport, to_pixel, unavailable};
use anyhow::{Context, Result, bail, ensure};
use cet_api::{InputEvent, PointerButton};
use std::{
    path::PathBuf,
    process::{Command, Stdio},
    sync::Mutex,
    thread,
    time::{Duration, Instant},
};

const DEADLINE: Duration = Duration::from_secs(4);
const GEOMETRY_TTL: Duration = Duration::from_secs(2);

static GEOMETRY: Mutex<Option<(Instant, (u32, u32))>> = Mutex::new(None);

fn xdotool() -> Option<PathBuf> {
    std::env::var_os("PATH")?
        .to_str()?
        .split(':')
        .map(|dir| PathBuf::from(dir).join("xdotool"))
        .find(|path| path.is_file())
}

pub fn support() -> InputSupport {
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        return unavailable("Wayland 会话不支持 X11 输入注入（xdotool 只能影响 XWayland 窗口）");
    }
    if std::env::var_os("DISPLAY").is_none() {
        return unavailable("没有 X11 显示会话（DISPLAY 未设置）");
    }
    if xdotool().is_none() {
        return unavailable("缺少 xdotool");
    }
    InputSupport {
        available: true,
        driver: "x11-xdotool".into(),
        reason: "X11 会话权限决定实际注入结果".into(),
    }
}

/// Run xdotool and return its stdout. Bounded in time; stderr is not forwarded
/// because it can contain window titles.
fn run(args: &[String]) -> Result<String> {
    let program = xdotool().context("xdotool is not installed")?;
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .context("start xdotool")?;
    let deadline = Instant::now() + DEADLINE;
    loop {
        if child.try_wait()?.is_some() {
            let output = child.wait_with_output()?;
            ensure!(
                output.status.success(),
                "xdotool exited with {}",
                output.status
            );
            return Ok(String::from_utf8_lossy(&output.stdout).into_owned());
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("xdotool timed out");
        }
        thread::sleep(Duration::from_millis(5));
    }
}

fn geometry() -> Result<(u32, u32)> {
    let mut cached = GEOMETRY.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((at, size)) = *cached
        && at.elapsed() < GEOMETRY_TTL
    {
        return Ok(size);
    }
    let out = run(&["getdisplaygeometry".into()])?;
    let mut parts = out.split_whitespace().map(str::parse::<u32>);
    let (Some(Ok(w)), Some(Ok(h))) = (parts.next(), parts.next()) else {
        bail!("unexpected display geometry");
    };
    ensure!(
        w > 0 && h > 0 && w <= 16384 && h <= 16384,
        "implausible display geometry"
    );
    *cached = Some((Instant::now(), (w, h)));
    Ok((w, h))
}

fn keysym(key: &str) -> Option<String> {
    let mut chars = key.chars();
    if let (Some(c), None) = (chars.next(), chars.next()) {
        return (c.is_ascii_lowercase() || c.is_ascii_digit()).then(|| c.to_string());
    }
    Some(
        match key {
            "Enter" => "Return",
            "Escape" => "Escape",
            "Tab" => "Tab",
            "Backspace" => "BackSpace",
            "Delete" => "Delete",
            "Space" => "space",
            "Up" => "Up",
            "Down" => "Down",
            "Left" => "Left",
            "Right" => "Right",
            "Home" => "Home",
            "End" => "End",
            "PageUp" => "Prior",
            "PageDown" => "Next",
            "Shift" => "Shift_L",
            "Control" => "Control_L",
            "Alt" => "Alt_L",
            "Meta" => "Super_L",
            f if f.starts_with('F')
                && f[1..].parse::<u8>().is_ok_and(|n| (1..=12).contains(&n)) =>
            {
                return Some(f.to_owned());
            }
            _ => return None,
        }
        .to_owned(),
    )
}

fn button_number(button: PointerButton) -> &'static str {
    match button {
        PointerButton::Left => "1",
        PointerButton::Middle => "2",
        PointerButton::Right => "3",
    }
}

/// Translate events into one chained xdotool invocation.
fn build(events: &[InputEvent], size: (u32, u32)) -> Result<Vec<String>> {
    let mut args: Vec<String> = Vec::new();
    for event in events {
        match event {
            InputEvent::MouseMove { x, y } => args.extend([
                "mousemove".into(),
                to_pixel(*x, size.0).to_string(),
                to_pixel(*y, size.1).to_string(),
            ]),
            InputEvent::MouseButton { button, pressed } => args.extend([
                if *pressed { "mousedown" } else { "mouseup" }.into(),
                button_number(*button).into(),
            ]),
            InputEvent::Scroll { dx, dy } => {
                for (amount, negative, positive) in [(*dy, "4", "5"), (*dx, "6", "7")] {
                    if amount != 0 {
                        args.extend([
                            "click".into(),
                            "--repeat".into(),
                            amount.unsigned_abs().to_string(),
                            if amount < 0 { negative } else { positive }.into(),
                        ]);
                    }
                }
            }
            InputEvent::Key { key, pressed } => args.extend([
                if *pressed { "keydown" } else { "keyup" }.into(),
                "--".into(),
                keysym(key).context("key not allowed")?,
            ]),
            InputEvent::Text { text } => args.extend([
                "type".into(),
                "--delay".into(),
                "0".into(),
                "--".into(),
                text.clone(),
            ]),
        }
    }
    Ok(args)
}

pub fn inject(events: &[InputEvent]) -> Result<()> {
    ensure!(support().available, "X11 input injection unavailable");
    let needs_geometry = events
        .iter()
        .any(|e| matches!(e, InputEvent::MouseMove { .. }));
    let size = if needs_geometry { geometry()? } else { (1, 1) };
    let args = build(events, size)?;
    if args.is_empty() {
        return Ok(());
    }
    run(&args).map(|_| ())
}

pub fn release_all() -> Result<()> {
    if !support().available {
        return Ok(());
    }
    run(&[
        "keyup".into(),
        "Shift_L".into(),
        "Control_L".into(),
        "Alt_L".into(),
        "Super_L".into(),
        "mouseup".into(),
        "1".into(),
        "mouseup".into(),
        "2".into(),
        "mouseup".into(),
        "3".into(),
    ])
    .map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn events_become_one_argument_vector_without_a_shell() {
        let args = build(
            &[
                InputEvent::MouseMove { x: 0.5, y: 1.0 },
                InputEvent::MouseButton {
                    button: PointerButton::Right,
                    pressed: true,
                },
                InputEvent::Scroll { dx: -2, dy: 3 },
                InputEvent::Key {
                    key: "PageDown".into(),
                    pressed: true,
                },
                InputEvent::Text {
                    text: "-n; $(reboot)".into(),
                },
            ],
            (1001, 601),
        )
        .unwrap();
        assert_eq!(
            args,
            [
                "mousemove",
                "500",
                "600",
                "mousedown",
                "3",
                "click",
                "--repeat",
                "3",
                "5",
                "click",
                "--repeat",
                "2",
                "6",
                "keydown",
                "--",
                "Next",
                "type",
                "--delay",
                "0",
                "--",
                "-n; $(reboot)"
            ]
        );
    }

    #[test]
    fn keys_outside_the_allowlist_have_no_keysym() {
        assert_eq!(keysym("a").as_deref(), Some("a"));
        assert_eq!(keysym("F12").as_deref(), Some("F12"));
        for bad in ["F13", "F0", "A", "XF86Eject", "", "ab", "ctrl+c"] {
            assert!(keysym(bad).is_none(), "{bad}");
        }
        // Every key the API accepts must be mappable, or users would see "ok" then nothing.
        for key in cet_api::INPUT_NAMED_KEYS {
            assert!(keysym(key).is_some(), "{key}");
        }
    }
}
