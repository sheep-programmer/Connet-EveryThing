//! Live checks against this Mac. They are ignored by default because they depend
//! on what is installed and running here, and on whether the test host has been
//! granted Accessibility. Run with `cargo test -p cet-apps -- --ignored`.

#![cfg(target_os = "macos")]

#[test]
#[ignore = "reads this Mac's installed apps"]
fn lists_real_apps_with_bundle_ids() {
    let inventory = cet_apps::inventory();
    assert!(inventory.supported);
    assert!(
        inventory.apps.len() > 10,
        "expected real apps, got {}",
        inventory.apps.len()
    );
    assert!(
        inventory
            .apps
            .iter()
            .all(|app| !app.bundle_id.is_empty() && !app.path.is_empty())
    );
}

#[test]
#[ignore = "needs Finder running; checks the permission path honestly"]
fn tree_for_a_running_app_either_works_or_says_why_not() {
    match cet_apps::ui_tree("com.apple.finder") {
        Ok(tree) => assert!(tree.window.is_some() && !tree.elements.is_empty()),
        Err(error) => {
            let message = error.to_string();
            assert!(
                message.contains("辅助功能") || message.contains("没有可见窗口"),
                "unexpected error: {message}"
            );
        }
    }
}

#[test]
#[ignore = "a stopped app must say it is not running"]
fn a_stopped_app_is_reported_as_not_running() {
    let error = cet_apps::ui_tree("com.example.definitely-not-installed").unwrap_err();
    let message = error.to_string();
    assert!(
        message.contains("没有在运行") || message.contains("辅助功能"),
        "unexpected error: {message}"
    );
}

#[test]
#[ignore = "needs Finder running with a window; checks a real numeric or boolean value reads as text"]
fn a_checkbox_or_number_in_a_live_tree_is_read_as_text() {
    let tree = cet_apps::ui_tree("com.apple.finder").expect("Finder has a window");
    // Every element that carries a value must render it as text, never silently drop it
    // because the platform returned a number or a boolean.
    for element in &tree.elements {
        if element.role == "AXCheckBox" || element.role == "AXSlider" {
            assert!(
                element
                    .value
                    .as_deref()
                    .is_some_and(|v| v == "0" || v == "1" || v.parse::<f64>().is_ok()),
                "{} value {:?}",
                element.role,
                element.value
            );
        }
    }
}
