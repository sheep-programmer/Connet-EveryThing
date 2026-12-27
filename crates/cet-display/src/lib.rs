//! 平台原生的屏幕帧与声音采集。
//!
//! 屏幕：只返回有边界的 JPEG/PNG 帧，不建立持续编码器，也不注入输入。
//! macOS 使用原生 ScreenCaptureKit，不启动子进程。缺少授权、平台源不可用或
//! 输出格式不符合预期时明确失败，不回退到模拟画面。
//!
//! 声音：同样只返回有边界的 PCM 片段，见 [`audio`]。

mod audio;
pub mod platform;

pub use audio::{
    AudioClip, AudioSupport, MAX_AUDIO_BYTES, MAX_SECONDS, capture as capture_audio,
    support as audio_support,
};

#[cfg(any(target_os = "linux", target_os = "android"))]
use anyhow::Context;
use anyhow::Result;
#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "android")))]
use anyhow::bail;
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
use anyhow::{bail, ensure};
#[cfg(any(target_os = "linux", target_os = "android"))]
use std::{
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub const DEFAULT_MAX_FRAME_BYTES: usize = 1_200_000;
#[cfg(any(target_os = "linux", target_os = "android"))]
const COMMAND_DEADLINE: Duration = Duration::from_secs(4);
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
const MAX_WIDTH: u32 = 1280;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DisplaySupport {
    pub available: bool,
    pub driver: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenFrame {
    pub width: u32,
    pub height: u32,
    pub mime_type: String,
    pub image: Vec<u8>,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn command_in_path(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")?
        .as_os_str()
        .to_str()?
        .split(if cfg!(windows) { ';' } else { ':' })
        .map(|dir| PathBuf::from(dir).join(name))
        .find(|path| path.is_file())
}

pub fn support() -> DisplaySupport {
    if let Some(driver) = platform::capture_driver() {
        return driver.display_support();
    }
    #[cfg(target_os = "macos")]
    {
        macos_display_support(unsafe { cet_macos_frame_support() })
    }
    #[cfg(target_os = "linux")]
    {
        if std::env::var_os("WAYLAND_DISPLAY").is_some() && command_in_path("grim").is_some() {
            return DisplaySupport {
                available: true,
                driver: "wayland-grim".into(),
                reason: "Wayland compositor 权限决定实际采集结果".into(),
            };
        }
        if std::env::var_os("DISPLAY").is_some() && command_in_path("import").is_some() {
            return DisplaySupport {
                available: true,
                driver: "x11-imagemagick".into(),
                reason: "X11 会话权限决定实际采集结果".into(),
            };
        }
    }
    #[cfg(target_os = "android")]
    {
        // Android 的屏幕采集只有两条合法路径：系统 `screencap`（需要 root 或
        // shell 身份，模拟器/调试设备常见）与 MediaProjection（需要用户在
        // 系统对话框里显式授权，属于应用内 API，不是命令行工具）。
        // 这里只探测前者；后者由 App 侧实现，不在这里假装可用。
        if command_in_path("screencap").is_some() {
            return DisplaySupport {
                available: true,
                driver: "android-screencap".into(),
                reason: "screencap 需要 root 或 shell 身份；普通应用应改用 MediaProjection".into(),
            };
        }
    }
    #[cfg(not(target_os = "macos"))]
    DisplaySupport {
        available: false,
        driver: "unavailable".into(),
        reason: "当前平台没有已验证的屏幕采集驱动".into(),
    }
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn cet_macos_screen_authorized() -> i32;
    fn cet_macos_frame_support() -> i32;
    fn cet_macos_extra_displays(output: *mut u32, capacity: u32) -> u32;
    fn cet_macos_display_capture(
        output: *mut u8,
        capacity: usize,
        written: *mut usize,
        width: *mut u32,
        height: *mut u32,
        timeout_ms: u32,
        display_id: u32,
    ) -> i32;
}

#[cfg(target_os = "macos")]
fn macos_screen_authorized() -> bool {
    // CGPreflightScreenCaptureAccess is read-only and never shows the TCC dialog.
    unsafe { cet_macos_screen_authorized() == 1 }
}

#[cfg(target_os = "macos")]
fn macos_display_support(status: i32) -> DisplaySupport {
    DisplaySupport {
        available: status == 0,
        driver: "macos-screencapturekit".into(),
        reason: macos_frame_status_reason(status).into(),
    }
}

#[cfg(target_os = "macos")]
fn macos_frame_status_reason(status: i32) -> &'static str {
    match status {
        0 => "原生屏幕采集前置检查通过；实际采集时验证 ScreenCaptureKit 显示源",
        1 => "原生屏幕帧采集需要 macOS 13 或更新版本",
        2 => "未获屏幕录制授权或授权已撤销",
        3 => "没有活动显示器或可共享显示源",
        4 => "ScreenCaptureKit 屏幕采集超时，已取消接收并请求停止",
        6 => "ScreenCaptureKit 同步屏幕采集必须在后台线程执行",
        7 => "无效的屏幕帧采集参数",
        9 => "ScreenCaptureKit 返回无效屏幕图像",
        10 => "JPEG 屏幕帧缩放后仍超过字节上限",
        _ => "ScreenCaptureKit 屏幕源不可用",
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn run_tool(program: &str, args: &[std::ffi::OsString]) -> Result<()> {
    // A file, not a pipe: nothing blocks if the tool is chatty while we poll.
    let mut log = tempfile::tempfile()?;
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(log.try_clone()?))
        .spawn()
        .with_context(|| format!("start {program}"))?;
    let deadline = Instant::now() + COMMAND_DEADLINE;
    loop {
        if let Some(status) = child.try_wait()? {
            if !status.success() {
                bail!("{program} exited with {status}{}", tool_hint(&mut log));
            }
            return Ok(());
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("{program} timed out");
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// First line of the tool's own complaint, so a missing codec or X server is
/// diagnosable. Bounded, and absolute paths are redacted because this text can
/// travel to a remote requester.
#[cfg(any(
    target_os = "linux",
    target_os = "android",
    all(test, target_os = "macos")
))]
fn tool_hint(log: &mut std::fs::File) -> String {
    use std::io::{Read, Seek, SeekFrom};
    let mut raw = Vec::new();
    if log.seek(SeekFrom::Start(0)).is_err() || log.take(1024).read_to_end(&mut raw).is_err() {
        return String::new();
    }
    let text = String::from_utf8_lossy(&raw);
    let Some(line) = text.lines().map(str::trim).find(|l| !l.is_empty()) else {
        return String::new();
    };
    let redacted = line
        .split_whitespace()
        .map(|word| {
            if word.trim_start_matches(['\'', '`', '"']).starts_with('/') {
                "<path>"
            } else {
                word
            }
        })
        .collect::<Vec<_>>()
        .join(" ");
    let clipped: String = redacted.chars().take(200).collect();
    format!(": {clipped}")
}

#[cfg(any(
    target_os = "linux",
    target_os = "android",
    all(test, target_os = "macos")
))]
fn png_dimensions(png: &[u8]) -> Result<(u32, u32)> {
    ensure!(
        png.len() >= 33 && png[..8] == [137, 80, 78, 71, 13, 10, 26, 10],
        "capture output is not a PNG"
    );
    ensure!(
        u32::from_be_bytes([png[8], png[9], png[10], png[11]]) == 13 && &png[12..16] == b"IHDR",
        "capture output has an invalid PNG header"
    );
    let width = u32::from_be_bytes([png[16], png[17], png[18], png[19]]);
    let height = u32::from_be_bytes([png[20], png[21], png[22], png[23]]);
    ensure!(
        width > 0 && height > 0,
        "capture output has zero dimensions"
    );
    Ok((width, height))
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
fn jpeg_dimensions(jpeg: &[u8]) -> Result<(u32, u32)> {
    ensure!(
        jpeg.len() >= 4 && jpeg[..2] == [0xff, 0xd8],
        "capture output is not a JPEG"
    );
    let mut offset = 2;
    while offset + 4 <= jpeg.len() {
        if jpeg[offset] != 0xff {
            offset += 1;
            continue;
        }
        while offset < jpeg.len() && jpeg[offset] == 0xff {
            offset += 1;
        }
        ensure!(offset < jpeg.len(), "truncated JPEG marker");
        let marker = jpeg[offset];
        offset += 1;
        if matches!(marker, 0x01 | 0xd8 | 0xd9) {
            continue;
        }
        ensure!(offset + 2 <= jpeg.len(), "truncated JPEG segment");
        let length = u16::from_be_bytes([jpeg[offset], jpeg[offset + 1]]) as usize;
        ensure!(
            length >= 2 && offset + length <= jpeg.len(),
            "invalid JPEG segment"
        );
        if matches!(
            marker,
            0xc0 | 0xc1
                | 0xc2
                | 0xc3
                | 0xc5
                | 0xc6
                | 0xc7
                | 0xc9
                | 0xca
                | 0xcb
                | 0xcd
                | 0xce
                | 0xcf
        ) {
            ensure!(length >= 7, "invalid JPEG frame header");
            let height = u16::from_be_bytes([jpeg[offset + 3], jpeg[offset + 4]]) as u32;
            let width = u16::from_be_bytes([jpeg[offset + 5], jpeg[offset + 6]]) as u32;
            ensure!(
                width > 0 && height > 0,
                "capture output has zero dimensions"
            );
            return Ok((width, height));
        }
        offset += length;
    }
    bail!("JPEG has no frame header")
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn checked_frame(path: &std::path::Path, max_bytes: usize) -> Result<ScreenFrame> {
    let image = std::fs::read(path)?;
    ensure!(
        !image.is_empty() && image.len() <= max_bytes,
        "screen frame is {} bytes, limit is {}",
        image.len(),
        max_bytes
    );
    let (mime_type, (width, height)) = if image.starts_with(&[0xff, 0xd8]) {
        ("image/jpeg", jpeg_dimensions(&image)?)
    } else {
        ("image/png", png_dimensions(&image)?)
    };
    Ok(ScreenFrame {
        width,
        height,
        mime_type: mime_type.into(),
        image,
    })
}

pub fn extra_displays() -> Vec<u32> {
    #[cfg(target_os = "macos")]
    {
        let mut ids = [0u32; 32];
        // The native bridge writes no more than the provided slice length.
        let n = unsafe { cet_macos_extra_displays(ids.as_mut_ptr(), ids.len() as u32) };
        ids.into_iter().take(n as usize).collect()
    }
    #[cfg(not(target_os = "macos"))]
    Vec::new()
}

pub fn capture_display(max_bytes: usize, display: Option<u32>) -> Result<ScreenFrame> {
    match display {
        None => capture_frame(max_bytes),
        #[cfg(target_os = "macos")]
        Some(id) if id != 0 && extra_displays().contains(&id) => capture_mac(max_bytes, id),
        Some(_) => anyhow::bail!("requested display unavailable"),
    }
}

pub fn capture_frame(max_bytes: usize) -> Result<ScreenFrame> {
    if let Some(driver) = platform::capture_driver() {
        let frame = driver.capture_frame(max_bytes)?;
        anyhow::ensure!(
            frame.width > 0
                && frame.height > 0
                && !frame.image.is_empty()
                && frame.image.len() <= max_bytes,
            "invalid platform frame"
        );
        return Ok(frame);
    }
    native_capture_frame(max_bytes)
}

#[cfg(target_os = "macos")]
fn native_capture_frame(max_bytes: usize) -> Result<ScreenFrame> {
    capture_mac(max_bytes, 0)
}

#[cfg(target_os = "macos")]
fn capture_mac(max_bytes: usize, display_id: u32) -> Result<ScreenFrame> {
    ensure!(max_bytes > 0, "screen frame byte limit must be positive");
    ensure!(macos_screen_authorized(), "未获屏幕录制授权或授权已撤销");
    let mut image = vec![0_u8; max_bytes.min(DEFAULT_MAX_FRAME_BYTES)];
    let (mut written, mut width, mut height) = (0_usize, 0_u32, 0_u32);
    // Swift owns all callbacks/pixels and only copies the finished JPEG here
    // synchronously. No subprocess or caller pointer survives this call.
    let status = unsafe {
        cet_macos_display_capture(
            image.as_mut_ptr(),
            image.len(),
            &mut written,
            &mut width,
            &mut height,
            4000,
            display_id,
        )
    };
    ensure!(status == 0, "{}", macos_frame_status_reason(status));
    ensure!(
        written > 0 && written <= image.len(),
        "invalid macOS JPEG length"
    );
    image.truncate(written);
    ensure!(
        jpeg_dimensions(&image)? == (width, height)
            && (1..=MAX_WIDTH).contains(&width)
            && (1..=MAX_WIDTH).contains(&height),
        "invalid macOS JPEG dimensions"
    );
    ensure!(macos_screen_authorized(), "屏幕录制授权已撤销");
    Ok(ScreenFrame {
        width,
        height,
        mime_type: "image/jpeg".into(),
        image,
    })
}

#[cfg(target_os = "linux")]
fn native_capture_frame(max_bytes: usize) -> Result<ScreenFrame> {
    let dir = tempfile::tempdir()?;
    let raw = dir.path().join("capture.png");
    let resized = dir.path().join("frame.jpg");
    if std::env::var_os("WAYLAND_DISPLAY").is_some() && command_in_path("grim").is_some() {
        run_tool("grim", &[raw.clone().into()])?;
        if std::fs::metadata(&raw)?.len() as usize <= max_bytes {
            return checked_frame(&raw, max_bytes);
        }
        let resize_tool =
            command_in_path("magick").context("screen frame resize tool unavailable")?;
        run_tool(
            resize_tool.to_string_lossy().as_ref(),
            &[
                raw.clone().into(),
                "-resize".into(),
                format!("{MAX_WIDTH}x").into(),
                "-quality".into(),
                "72".into(),
                resized.clone().into(),
            ],
        )?;
        return checked_frame(&resized, max_bytes);
    }
    ensure!(
        std::env::var_os("DISPLAY").is_some() && command_in_path("import").is_some(),
        "X11 capture tool unavailable"
    );
    run_tool(
        "import",
        &[
            "-window".into(),
            "root".into(),
            "-resize".into(),
            format!("{MAX_WIDTH}x").into(),
            "-quality".into(),
            "72".into(),
            resized.clone().into(),
        ],
    )?;
    checked_frame(&resized, max_bytes)
}

/// Android：用系统 `screencap` 抓一帧 PNG，超限时用 `screencap -w/-h`
/// 降采样重抓（系统工具没有 JPEG 编码，所以只能改分辨率而不是质量）。
#[cfg(target_os = "android")]
fn native_capture_frame(max_bytes: usize) -> Result<ScreenFrame> {
    let dir = tempfile::tempdir()?;
    let raw = dir.path().join("capture.png");
    run_tool("screencap", &["-p".into(), raw.clone().into()])?;
    if std::fs::metadata(&raw)?.len() as usize <= max_bytes {
        return checked_frame(&raw, max_bytes);
    }
    // 逐档降低宽度重抓；PNG 体积大致随像素数线性增长，所以按比例缩。
    let (width, height) = {
        let probe = checked_frame(&raw, usize::MAX)?;
        (probe.width, probe.height)
    };
    for target in [MAX_WIDTH, 1024, 800, 640] {
        if target >= width {
            continue;
        }
        let scaled_height = (u64::from(height) * u64::from(target) / u64::from(width)).max(1);
        run_tool(
            "screencap",
            &[
                "-p".into(),
                "-w".into(),
                target.to_string().into(),
                "-h".into(),
                scaled_height.to_string().into(),
                raw.clone().into(),
            ],
        )?;
        if std::fs::metadata(&raw)?.len() as usize <= max_bytes {
            return checked_frame(&raw, max_bytes);
        }
    }
    bail!("screen frame exceeds {max_bytes} bytes after downscaling")
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "android")))]
fn native_capture_frame(_max_bytes: usize) -> Result<ScreenFrame> {
    bail!("screen capture is unavailable on this platform")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_screen_support_is_false_without_current_authorization() {
        let denied = macos_display_support(2);
        assert!(
            !denied.available,
            "installed tools do not confer TCC access"
        );
        assert!(denied.reason.contains("授权"));
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    #[test]
    fn png_dimensions_are_validated_before_returning_a_frame() {
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        png.extend(13_u32.to_be_bytes());
        png.extend(b"IHDR");
        png.extend(2_u32.to_be_bytes());
        png.extend(3_u32.to_be_bytes());
        png.extend([8, 2, 0, 0, 0]);
        png.extend(0_u32.to_be_bytes());
        assert_eq!(png_dimensions(&png).unwrap(), (2, 3));
        assert!(png_dimensions(&png[..12]).is_err());
        assert!(png_dimensions(b"not a png").is_err());
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    #[test]
    fn jpeg_dimensions_are_read_from_the_frame_header() {
        let jpeg = [
            0xff, 0xd8, 0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 0x03, 0x00, 0x02, 0x03, 0x01, 0x11,
            0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
        ];
        assert_eq!(jpeg_dimensions(&jpeg).unwrap(), (2, 3));
        assert!(jpeg_dimensions(&jpeg[..5]).is_err());
        assert!(jpeg_dimensions(b"not a jpeg").is_err());
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    #[test]
    fn tool_errors_are_bounded_and_do_not_leak_paths() {
        let mut log = tempfile::tempfile().unwrap();
        use std::io::Write;
        writeln!(log).unwrap();
        writeln!(
            log,
            "import: unable to open /tmp/.tmpAbC123/frame.jpg and '/home/u/secret' {}",
            "x".repeat(400)
        )
        .unwrap();
        writeln!(log, "second line is ignored").unwrap();
        let hint = tool_hint(&mut log);
        assert!(hint.starts_with(": import: unable to open <path> and <path> xxx"));
        assert!(!hint.contains("tmpAbC123") && !hint.contains("secret"));
        assert!(!hint.contains("second line"));
        assert!(hint.chars().count() <= 202);
        assert_eq!(tool_hint(&mut tempfile::tempfile().unwrap()), "");
    }

    #[test]
    fn unsupported_platforms_fail_closed() {
        if !support().available {
            assert!(capture_frame(DEFAULT_MAX_FRAME_BYTES).is_err());
        }
    }
}
