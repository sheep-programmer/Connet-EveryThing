#![cfg(target_os = "macos")]
use cet_ffi::*;
use serde_json::{Value, json};
use std::ffi::{CStr, CString};

fn take(pointer: *mut std::ffi::c_char) -> Value {
    assert!(!pointer.is_null());
    let text = unsafe { CStr::from_ptr(pointer) }
        .to_str()
        .unwrap()
        .to_owned();
    unsafe { cet_string_free(pointer) };
    assert!(text.len() <= 65536);
    serde_json::from_str(&text).unwrap()
}

#[test]
fn mac_host_uses_ui_runtime_and_stop_preserves_local_sharing() {
    let inactive = take(cet_host_status());
    assert_eq!(
        inactive["view_count"], 0,
        "local host status must expose real view count"
    );
    assert_eq!(inactive["control_count"], 0);
    assert_eq!(
        take(cet_host_status())["state"],
        "stopped",
        "no automatic listener"
    );
    let root = tempfile::tempdir().unwrap();
    let config = CString::new(
        json!({
            "mode": "local", "data_dir": root.path(), "tick_ms": 0
        })
        .to_string(),
    )
    .unwrap();
    let ui = unsafe { cet_core_new(config.as_ptr()) };
    assert!(!ui.is_null());
    let snapshot = take(unsafe { cet_core_snapshot(ui) });
    let host = CString::new(json!({"data_dir": root.path()}).to_string()).unwrap();
    let started = take(unsafe { cet_host_start(host.as_ptr()) });
    assert_eq!(
        started["ok"], true,
        "UI and host must not contend on the data-dir lock: {started}"
    );
    assert_eq!(started["state"], "running");
    let status = take(cet_host_status());
    assert_eq!(status["peer_id"], started["peer_id"]);
    assert!(status["address"].is_object());
    assert_eq!(
        take(unsafe { cet_host_start(host.as_ptr()) })["peer_id"],
        started["peer_id"]
    );
    let other = tempfile::tempdir().unwrap();
    let wrong = CString::new(json!({"data_dir":other.path()}).to_string()).unwrap();
    assert_eq!(take(unsafe { cet_host_start(wrong.as_ptr()) })["ok"], false);
    assert_eq!(take(cet_host_stop())["state"], "stopped");
    assert_eq!(take(cet_host_stop())["state"], "stopped");
    let after = take(unsafe { cet_core_snapshot(ui) });
    assert_eq!(
        after["sharing_enabled"], snapshot["sharing_enabled"],
        "stop must not recall shared work"
    );
    assert!(
        !after["nodes"].as_array().unwrap().is_empty(),
        "UI runtime remains alive"
    );
    let restarted = take(unsafe { cet_host_start(host.as_ptr()) });
    assert_eq!(
        restarted["peer_id"], started["peer_id"],
        "same runtime identity survives stop/start"
    );
    assert_eq!(take(cet_host_stop())["ok"], true);
    unsafe { cet_core_free(ui) };
    assert!(
        cet_core::LocalRuntime::open(root.path(), None, 0).is_ok(),
        "last owner releases directory lock"
    );

    let missing = take(unsafe { cet_host_start(std::ptr::null()) });
    assert_eq!(missing["ok"], false);
    assert_eq!(
        missing["state"], "failed",
        "all host replies carry lifecycle state"
    );
    let not_utf8 = CString::new(vec![0xff]).unwrap();
    let invalid = take(unsafe { cet_host_start(not_utf8.as_ptr()) });
    assert_eq!(invalid["state"], "failed");
    assert_eq!(invalid["error"]["code"], "invalid_argument");
    for text in [
        "{bad".to_string(),
        r#"{"data_dir":"relative"}"#.into(),
        "x".repeat(65537),
    ] {
        let text = CString::new(text).unwrap();
        let invalid = take(unsafe { cet_host_start(text.as_ptr()) });
        assert_eq!(invalid["ok"], false);
        assert_eq!(
            invalid["state"], "failed",
            "invalid config must retain host schema"
        );
    }
    assert_eq!(take(cet_host_status())["state"], "stopped");
}
