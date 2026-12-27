//! 在 Android 设备上做真实注入。默认跳过：它真的会点屏幕，且需要 root/shell
//! 身份。设置 `CET_LIVE_INPUT_TEST=1` 才运行；`CET_REQUIRE_INPUT_TESTS=1` 时
//! 驱动缺失会明确失败。
//!
//! 在设备上运行：
//!
//! ```text
//! cargo ndk -t arm64-v8a --platform 26 test -p cet-input --no-run
//! adb push target/aarch64-linux-android/debug/deps/live_android-<hash> /data/local/tmp/
//! adb shell 'cd /data/local/tmp && CET_LIVE_INPUT_TEST=1 ./live_android-<hash>'
//! ```

#![cfg(target_os = "android")]

use cet_api::{InputEvent, PointerButton};
use cet_input::{inject, release_all, support};

fn enabled() -> bool {
    if std::env::var_os("CET_LIVE_INPUT_TEST").is_none() {
        eprintln!("skipped: 设置 CET_LIVE_INPUT_TEST=1 才会真的注入（会点屏幕）");
        return false;
    }
    let support = support();
    if support.available {
        return true;
    }
    assert!(
        std::env::var_os("CET_REQUIRE_INPUT_TESTS").is_none(),
        "这里需要输入注入驱动但不可用：{}",
        support.reason
    );
    eprintln!("skipped: no input driver ({})", support.reason);
    false
}

#[test]
fn the_driver_reports_android_input() {
    if !enabled() {
        return;
    }
    let support = support();
    assert_eq!(support.driver, "android-input");
    // 必须如实说明它需要 root/shell 身份；普通应用要走无障碍服务。
    assert!(
        support.reason.contains("root")
            || support.reason.contains("shell")
            || support.reason.contains("无障碍"),
        "说明里必须写清权限要求：{}",
        support.reason
    );
}

#[test]
fn a_tap_at_the_centre_is_delivered() {
    if !enabled() {
        return;
    }
    // 中心点轻点：不改动任何持久状态，最安全的一次真实注入。
    let events = [
        InputEvent::MouseMove { x: 0.5, y: 0.5 },
        InputEvent::MouseButton {
            button: PointerButton::Left,
            pressed: true,
        },
    ];
    inject(&events).expect("真实注入");
    release_all().expect("释放");
}

#[test]
fn text_and_named_keys_are_delivered() {
    if !enabled() {
        return;
    }
    // 文本走 `input text`，命名键走 keyevent 映射。
    inject(&[InputEvent::Text { text: "cet".into() }]).expect("文本注入");
    inject(&[InputEvent::Key {
        key: "Enter".into(),
        pressed: true,
    }])
    .expect("命名键注入");
    release_all().expect("释放");
}

#[test]
fn a_click_without_a_known_position_is_refused_not_guessed() {
    if !enabled() {
        return;
    }
    // 先清掉记住的位置：没有位置就点击必须被拒绝，而不是点 (0,0)。
    release_all().expect("清空位置");
    let error = inject(&[InputEvent::MouseButton {
        button: PointerButton::Left,
        pressed: true,
    }])
    .unwrap_err()
    .to_string();
    assert!(
        error.contains("没有指针位置"),
        "没有位置时必须明确拒绝，实际：{error}"
    );
}

#[test]
fn the_middle_button_is_refused_rather_than_treated_as_left() {
    if !enabled() {
        return;
    }
    inject(&[InputEvent::MouseMove { x: 0.5, y: 0.5 }]).expect("移动");
    let error = inject(&[InputEvent::MouseButton {
        button: PointerButton::Middle,
        pressed: true,
    }])
    .unwrap_err()
    .to_string();
    assert!(error.contains("中键"), "中键必须明确拒绝，实际：{error}");
    release_all().expect("释放");
}
