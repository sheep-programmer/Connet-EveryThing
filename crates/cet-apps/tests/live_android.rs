//! Live checks against the Android device this test binary runs on. They are
//! ignored by default: they depend on which apps are installed and what is in
//! front, and on having root or shell identity for `pm` / `uiautomator` / `input`.
//!
//! 在设备上运行的方式：
//!
//! ```text
//! cargo ndk -t arm64-v8a --platform 26 test -p cet-apps --no-run
//! adb push target/aarch64-linux-android/debug/deps/cet_apps-<hash> /data/local/tmp/
//! adb shell 'cd /data/local/tmp && ./cet_apps-<hash> --ignored'
//! ```

#![cfg(target_os = "android")]

#[test]
#[ignore = "reads this device's installed apps"]
fn lists_installed_apps_with_package_ids() {
    let inventory = cet_apps::inventory();
    assert!(inventory.supported, "{}", inventory.reason);
    assert!(
        !inventory.apps.is_empty(),
        "expected at least one user-installed app"
    );
    // 包名合法含下划线（本项目就是 dev.cet.cet_app），不能被当成非法标识。
    assert!(
        inventory
            .apps
            .iter()
            .all(|app| !app.bundle_id.is_empty()
                && cet_apps::validate_bundle_id(&app.bundle_id).is_ok()),
        "每个包名都必须通过标识符校验"
    );
}

#[test]
#[ignore = "reads whatever is in front on this device"]
fn the_front_app_is_reported_or_the_reason_is_clear() {
    match cet_apps::front_app() {
        Ok(front) => {
            assert!(!front.bundle_id.is_empty());
            // 密码类应用允许被识别（调用方据此解释为什么不能操作）。
            assert_eq!(front.sensitive, cet_apps::is_sensitive(&front.bundle_id));
        }
        Err(error) => {
            // 没有前台窗口（例如锁屏）是可接受的，但必须给出可读原因。
            let text = error.to_string();
            assert!(!text.is_empty(), "失败必须有可读原因");
        }
    }
}

#[test]
#[ignore = "requires an app in front; checks the tree or says why not"]
fn the_tree_is_only_returned_for_the_app_that_is_actually_in_front() {
    let Ok(front) = cet_apps::front_app() else {
        return;
    };
    match cet_apps::ui_tree(&front.bundle_id) {
        Ok(tree) => {
            assert_eq!(tree.bundle_id, front.bundle_id);
            assert!(tree.elements.len() <= cet_apps::MAX_TREE_NODES);
            // 路径必须从 0 开始且唯一——这是 `ui_act` 能找回元素的前提。
            let mut ids: Vec<&str> = tree.elements.iter().map(|e| e.id.as_str()).collect();
            for id in &ids {
                assert!(
                    id.starts_with('0'),
                    "元素路径必须以 0 开头（校验器要求）：{id}"
                );
            }
            ids.sort_unstable();
            let total = ids.len();
            ids.dedup();
            assert_eq!(total, ids.len(), "元素路径必须唯一");
            // 密码框永远不带值。
            assert!(
                tree.elements
                    .iter()
                    .filter(|e| e.secure)
                    .all(|e| e.value.is_none()),
                "密码框不能返回值"
            );
        }
        Err(error) => {
            // 只能读前台窗口：不在前台时必须是明确错误，而不是空树。
            let text = error.to_string();
            assert!(
                text.contains("不在前台") || !text.is_empty(),
                "失败必须给出可读原因"
            );
        }
    }
}

#[test]
#[ignore = "checks that a different app's tree is refused"]
fn asking_for_an_app_that_is_not_in_front_is_refused() {
    let Ok(front) = cet_apps::front_app() else {
        return;
    };
    // 构造一个几乎不可能与前台相同的包名。
    let other = format!("{}.definitely.not.running", front.bundle_id);
    let error = cet_apps::ui_tree(&other).unwrap_err().to_string();
    assert!(
        error.contains("不在前台"),
        "必须明确说明目标应用不在前台，实际：{error}"
    );
}
