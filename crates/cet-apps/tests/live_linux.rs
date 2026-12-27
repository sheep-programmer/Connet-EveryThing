//! Live checks against a real AT-SPI session. They need a desktop with the
//! accessibility bus and a GTK probe app installed; `scripts/check-linux-a11y.sh`
//! builds that environment and runs them. Ignored by default.

#![cfg(target_os = "linux")]

use std::time::{Duration, Instant};

const PROBE: &str = "cet-probe.desktop";

fn wait_for_tree() -> cet_apps::UiTree {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        match cet_apps::ui_tree(PROBE) {
            Ok(tree)
                if tree
                    .elements
                    .iter()
                    .any(|e| e.name.as_deref() == Some("Save")) =>
            {
                return tree;
            }
            other if Instant::now() > deadline => panic!("probe never showed up: {other:?}"),
            _ => std::thread::sleep(Duration::from_millis(500)),
        }
    }
}

fn record() -> String {
    std::fs::read_to_string(std::env::var("CET_PROBE_OUT").expect("set by the script"))
        .unwrap_or_default()
}

#[test]
#[ignore = "needs an AT-SPI session and the GTK probe; run by scripts/check-linux-a11y.sh"]
fn the_probe_is_listed_launched_read_pressed_and_typed_into() {
    let inventory = cet_apps::inventory();
    assert!(inventory.supported);
    assert!(
        inventory.accessibility_trusted,
        "the accessibility bus is reachable"
    );
    let listed = inventory
        .apps
        .iter()
        .find(|a| a.bundle_id == PROBE)
        .expect("probe is installed");
    assert_eq!(listed.name, "CET Probe");

    cet_apps::launch(PROBE).expect("gio launch starts the probe");
    let tree = wait_for_tree();
    assert_eq!(tree.window.as_deref(), Some("CET Probe"));
    let button = tree
        .elements
        .iter()
        .find(|e| e.role == "AXButton" && e.name.as_deref() == Some("Save"))
        .expect("the Save button is in the tree");
    assert!(button.actions.iter().any(|a| a == "AXPress"));
    let field = tree
        .elements
        .iter()
        .find(|e| e.role == "AXTextField")
        .expect("the text entry is in the tree");
    assert_eq!(field.value.as_deref(), Some("start"), "its text is read");

    let press = cet_apps::UiTarget {
        bundle_id: PROBE.into(),
        element: button.id.clone(),
        expect_role: "AXButton".into(),
        expect_name: Some("Save".into()),
        expect_window: Some("CET Probe".into()),
    };
    cet_apps::ui_act(&press, &cet_apps::UiAction::Press).expect("the press goes through");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !record().contains("pressed") && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(200));
    }
    assert!(
        record().contains("pressed"),
        "the button's handler ran: {}",
        record()
    );

    let typed = cet_apps::UiTarget {
        bundle_id: PROBE.into(),
        element: field.id.clone(),
        expect_role: "AXTextField".into(),
        expect_name: field.name.clone(),
        expect_window: Some("CET Probe".into()),
    };
    cet_apps::ui_act(&typed, &cet_apps::UiAction::SetText { text: "CET".into() })
        .expect("the text goes in");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !record().contains("text:CET") && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(200));
    }
    assert!(
        record().contains("text:CET"),
        "the entry received the text: {}",
        record()
    );
}

#[test]
#[ignore = "needs an AT-SPI session; run by scripts/check-linux-a11y.sh"]
fn a_password_manager_is_refused_before_anything_reads_it() {
    let error = cet_apps::ui_tree("org.keepassxc.KeePassXC.desktop").unwrap_err();
    assert!(error.to_string().contains("密码"), "{error}");
}
