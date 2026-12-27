//! 在 Android 设备上抓真实帧。默认跳过：它依赖 `screencap` 与 root/shell
//! 身份，普通 CI 环境没有。设置 `CET_REQUIRE_DISPLAY_TESTS=1` 时驱动缺失
//! 会明确失败，而不是静默通过。
//!
//! 在设备上运行：
//!
//! ```text
//! cargo ndk -t arm64-v8a --platform 26 test -p cet-display --no-run
//! adb push target/aarch64-linux-android/debug/deps/live_android-<hash> /data/local/tmp/
//! adb shell 'cd /data/local/tmp && ./live_android-<hash>'
//! ```

#![cfg(target_os = "android")]

use cet_display::{capture_frame, support};

const LIMIT: usize = 4 * 1024 * 1024;

fn display_or_skip() -> bool {
    let support = support();
    if support.available {
        return true;
    }
    assert!(
        std::env::var_os("CET_REQUIRE_DISPLAY_TESTS").is_none(),
        "这里需要屏幕采集驱动但不可用：{}",
        support.reason
    );
    eprintln!("skipped: no display driver ({})", support.reason);
    false
}

#[test]
fn the_driver_reports_android_screencap() {
    if !display_or_skip() {
        return;
    }
    let support = support();
    assert_eq!(support.driver, "android-screencap");
    // 必须如实说明它需要 root/shell 身份——不能让调用方以为普通应用也能用。
    assert!(
        support.reason.contains("root") || support.reason.contains("shell"),
        "说明里必须写清权限要求：{}",
        support.reason
    );
}

#[test]
fn captures_a_real_bounded_frame() {
    if !display_or_skip() {
        return;
    }
    let frame = capture_frame(LIMIT).expect("真实采集");
    assert!(frame.width > 0 && frame.height > 0);
    assert!(!frame.image.is_empty() && frame.image.len() <= LIMIT);
    // 声明的类型必须与实际字节一致。
    match frame.mime_type.as_str() {
        "image/png" => assert!(frame.image.starts_with(b"\x89PNG\r\n\x1a\n")),
        "image/jpeg" => assert!(frame.image.starts_with(&[0xff, 0xd8, 0xff])),
        other => panic!("unexpected mime type {other}"),
    }
    // 允许环境声明期望尺寸（模拟器通常是 1080x2400 之类）。
    if let Ok(expected) = std::env::var("CET_EXPECT_FRAME_SIZE") {
        assert_eq!(format!("{}x{}", frame.width, frame.height), expected);
    }
}

#[test]
fn an_oversized_frame_is_downscaled_or_refused_but_never_truncated() {
    if !display_or_skip() {
        return;
    }
    // 先证明采集可用，否则一个坏驱动会因为别的原因「通过」这条测试。
    capture_frame(LIMIT).expect("限制测试之前，采集必须可用");
    // Android 的降采样路径：一个很小的上限要么给出更小的合法帧，要么明确
    // 失败——绝不能返回被截断的图片。
    match capture_frame(1024) {
        Ok(frame) => {
            assert!(frame.image.len() <= 1024);
            assert!(frame.image.starts_with(b"\x89PNG\r\n\x1a\n"));
            assert!(frame.width > 0 && frame.height > 0);
        }
        Err(error) => {
            assert!(!error.to_string().is_empty(), "失败必须有可读原因");
        }
    }
}
