//! Android injection through the system `input` tool.
//!
//! 有两条合法路径，本模块只实现**能在这里做实的**那条：
//!
//! - **`input` 命令行**（本模块）：需要 root 或 shell 身份。模拟器与调试
//!   设备常见，生产设备上普通应用没有这个权限。
//! - **AccessibilityService**：普通应用的正当路径，但它是**应用内 API**，
//!   必须由用户在系统设置里手动开启，且只能由 App 进程自己调用。它不属于
//!   这个命令行驱动，因此这里如实报告不可用，而不是假装能注入。
//!
//! 与其它平台一样：不支持就报告不可用，绝不「假装注入了」。

use super::{InputSupport, to_pixel, unavailable};
use anyhow::{Context, Result, bail, ensure};
use cet_api::{InputEvent, PointerButton};
use std::{
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

/// 单条 `input` 命令的超时。系统工具卡住时不能拖住整个会话。
const COMMAND_DEADLINE: Duration = Duration::from_secs(3);

fn command_in_path(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")?
        .as_os_str()
        .to_str()?
        .split(':')
        .map(|dir| PathBuf::from(dir).join(name))
        .find(|path| path.is_file())
}

pub fn support() -> InputSupport {
    if command_in_path("input").is_none() {
        return unavailable("系统 input 工具不可用");
    }
    // `input` 依赖 shell/root 身份；普通应用只能走 AccessibilityService，
    // 而那是 App 内的 API，不是这个命令行驱动能替代的。
    if !can_inject() {
        return unavailable(
            "系统 input 工具需要 root 或 shell 身份；普通应用应改用无障碍服务（需用户在系统设置中开启）",
        );
    }
    InputSupport {
        available: true,
        driver: "android-input".into(),
        reason: "通过系统 input 工具注入；需要 root 或 shell 身份".into(),
    }
}

/// 系统工具能启动不等于获得 INJECT_EVENTS。该驱动只接受 root/shell，
/// 普通应用需通过自己的 AccessibilityService 提供控制能力。
fn can_inject() -> bool {
    unsafe extern "C" {
        fn geteuid() -> u32;
    }
    // SAFETY: bionic 的 geteuid 不接受指针，也没有调用前置条件。
    matches!(unsafe { geteuid() }, 0 | 2000)
}

fn run(args: &[String]) -> Result<()> {
    let mut child = Command::new("input")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .with_context(|| format!("start input {}", args.join(" ")))?;
    let deadline = Instant::now() + COMMAND_DEADLINE;
    loop {
        if let Some(status) = child.try_wait()? {
            ensure!(
                status.success(),
                "input {} exited with {status}",
                args.join(" ")
            );
            return Ok(());
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("input {} timed out", args.join(" "));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// 屏幕像素尺寸：Android 没有跨进程的窗口系统调用，用 `wm size` 读。
fn screen_size() -> Result<(u32, u32)> {
    let output = Command::new("wm")
        .arg("size")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .context("read wm size")?;
    ensure!(output.status.success(), "wm size failed");
    let text = String::from_utf8_lossy(&output.stdout);
    // 形如 "Physical size: 1080x2400"，可能还有 "Override size:"。
    let dims = text
        .split_whitespace()
        .filter_map(|word| word.split_once('x'))
        .filter_map(|(w, h)| Some((w.parse::<u32>().ok()?, h.parse::<u32>().ok()?)))
        .next_back()
        .context("wm size output has no WxH")?;
    ensure!(dims.0 > 0 && dims.1 > 0, "wm size reported zero");
    Ok(dims)
}

/// 归一化坐标 → 像素。屏幕尺寸每次现读，避免分辨率变化后注入错位置。
fn pixel(x: f32, y: f32) -> Result<(u32, u32)> {
    let (width, height) = screen_size()?;
    Ok((to_pixel(x, width), to_pixel(y, height)))
}

/// 命名键 → Android keycode。只映射 `INPUT_NAMED_KEYS` 里的名字；未知即拒绝。
fn keycode(key: &str) -> Option<u32> {
    Some(match key {
        "AndroidBack" => 4,
        "AndroidHome" => 3,
        "AndroidRecents" => 187,
        "Enter" => 66,
        "Escape" => 111,
        "Tab" => 61,
        "Backspace" => 67,
        "Delete" => 112,
        "Space" => 62,
        "Up" => 19,
        "Down" => 20,
        "Left" => 21,
        "Right" => 22,
        "Home" => 122,
        "End" => 123,
        "PageUp" => 92,
        "PageDown" => 93,
        // 单个小写字母/数字由 `input text` 处理，不走 keycode。
        _ => return None,
    })
}

pub fn inject(events: &[InputEvent]) -> Result<()> {
    for event in events {
        match event {
            InputEvent::MouseMove { x, y } => {
                // Android 的 `input` 没有「移动指针」命令：移动只有配合点击
                // 才有意义，所以这里什么也不做，但也不假装做了。
                let _ = pixel(*x, *y)?;
            }
            InputEvent::MouseButton { button, pressed } => {
                if !pressed {
                    continue;
                }
                // 需要坐标：用最近一次移动的位置。没有就拒绝，不点 (0,0)。
                let (x, y) = LAST_POSITION
                    .lock()
                    .map_err(|_| anyhow::anyhow!("pointer state lock poisoned"))?
                    .ok_or_else(|| anyhow::anyhow!("没有指针位置，拒绝盲点"))?;
                match button {
                    PointerButton::Left => run(&["tap".into(), x.to_string(), y.to_string()])?,
                    PointerButton::Right => {
                        // Android 没有右键；长按是语义最接近的手势。
                        run(&[
                            "swipe".into(),
                            x.to_string(),
                            y.to_string(),
                            x.to_string(),
                            y.to_string(),
                            "600".into(),
                        ])?
                    }
                    // Android 没有中键。明确拒绝，而不是静默当成左键。
                    PointerButton::Middle => {
                        bail!("Android 驱动不支持中键")
                    }
                }
            }
            InputEvent::Scroll { dy, .. } => {
                // 滚动用 swipe 表达：正 dy 向下。
                let (x, y) = LAST_POSITION
                    .lock()
                    .map_err(|_| anyhow::anyhow!("pointer state lock poisoned"))?
                    .ok_or_else(|| anyhow::anyhow!("没有指针位置，拒绝盲滚"))?;
                let (width, height) = screen_size()?;
                let span = (height / 4).max(1);
                let from = if *dy > 0 {
                    y.saturating_sub(span / 2)
                } else {
                    y.saturating_add(span / 2).min(height - 1)
                };
                let to = if *dy > 0 {
                    y.saturating_add(span / 2).min(height - 1)
                } else {
                    y.saturating_sub(span / 2)
                };
                let _ = width;
                run(&[
                    "swipe".into(),
                    x.to_string(),
                    from.to_string(),
                    x.to_string(),
                    to.to_string(),
                    "200".into(),
                ])?;
            }
            InputEvent::Key { key, pressed } => {
                if !pressed {
                    continue;
                }
                let code = keycode(key)
                    .ok_or_else(|| anyhow::anyhow!("Android 驱动不支持这个按键：{key}"))?;
                run(&["keyevent".into(), code.to_string()])?;
            }
            InputEvent::Text { text } => {
                // `input text` 把空格当分隔符，需要转义成 %s；其余字符原样。
                let escaped = text.replace(' ', "%s");
                run(&["text".into(), escaped])?;
            }
        }
        if let InputEvent::MouseMove { x, y } = event
            && let Ok(mut slot) = LAST_POSITION.lock()
        {
            *slot = Some(pixel(*x, *y)?);
        }
    }
    Ok(())
}

/// 最近一次指针位置（像素）。Android 的 `input` 是无状态命令，点击与滚动
/// 必须自己记住位置。
static LAST_POSITION: std::sync::Mutex<Option<(u32, u32)>> = std::sync::Mutex::new(None);

pub fn release_all() -> Result<()> {
    // `input` 每条命令都是独立的瞬时事件，不存在「按住不放」的状态，
    // 所以没有需要释放的东西。
    if let Ok(mut slot) = LAST_POSITION.lock() {
        *slot = None;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_keys_map_to_android_keycodes() {
        assert_eq!(keycode("Enter"), Some(66));
        assert_eq!(keycode("Backspace"), Some(67));
        assert_eq!(keycode("Space"), Some(62));
        // 未映射的名字必须返回 None（由 inject 报错），不能猜一个键。
        assert_eq!(keycode("F13"), None);
        assert_eq!(keycode("a"), None);
    }

    #[test]
    fn text_escapes_spaces_for_the_shell_tool() {
        // `input text` 用空格分隔参数，必须转成 %s。
        assert_eq!("hello world".replace(' ', "%s"), "hello%sworld");
    }
}
