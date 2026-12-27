//! Keyboard and pointer injection for an approved remote-control session.
//!
//! Every entry point takes events that have already passed
//! `RemoteInputRequest::validate`, and re-checks the parts that matter for
//! safety (key allowlist, coordinate range) because this is the last stop before
//! the operating system. Platforms without a driver report themselves
//! unavailable; there is no fallback that "pretends" to inject.

use anyhow::Result;
use cet_api::InputEvent;
use std::sync::{Arc, RwLock};

pub trait PlatformInput: Send + Sync {
    fn authorization_epoch(&self) -> u64 {
        0
    }
    fn support(&self) -> InputSupport;
    fn inject(&self, events: &[InputEvent]) -> Result<()>;
    fn release_all(&self) -> Result<()>;
}
static PLATFORM: RwLock<Option<Arc<dyn PlatformInput>>> = RwLock::new(None);
pub fn install_input(driver: Arc<dyn PlatformInput>) {
    *PLATFORM.write().unwrap_or_else(|e| e.into_inner()) = Some(driver);
}
fn platform_input() -> Option<Arc<dyn PlatformInput>> {
    PLATFORM.read().unwrap_or_else(|e| e.into_inner()).clone()
}
pub fn authorization_epoch() -> u64 {
    if let Some(driver) = platform_input() {
        return driver.authorization_epoch();
    }
    use std::sync::atomic::{AtomicU64, Ordering};
    static STATE: AtomicU64 = AtomicU64::new(0);
    let available = u64::from(support().available);
    // The low bit is availability. Only a transition increments the epoch.
    let mut state = STATE.load(Ordering::SeqCst);
    while state & 1 != available {
        let next = (state & !1).wrapping_add(2) | available;
        match STATE.compare_exchange_weak(state, next, Ordering::SeqCst, Ordering::SeqCst) {
            Ok(_) => return next >> 1,
            Err(observed) => state = observed,
        }
    }
    state >> 1
}

#[cfg(target_os = "android")]
mod android;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "linux")]
mod x11;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InputSupport {
    pub available: bool,
    pub driver: String,
    pub reason: String,
}

fn unavailable(reason: impl Into<String>) -> InputSupport {
    InputSupport {
        available: false,
        driver: "unavailable".into(),
        reason: reason.into(),
    }
}

pub fn support() -> InputSupport {
    if let Some(driver) = platform_input() {
        return driver.support();
    }
    #[cfg(target_os = "linux")]
    return x11::support();
    #[cfg(target_os = "macos")]
    return macos::support();
    #[cfg(target_os = "android")]
    return android::support();
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "android")))]
    unavailable("当前平台没有已验证的输入注入驱动")
}

/// Deliver already-validated events in order. Stops at the first failure.
pub fn inject(events: &[InputEvent]) -> Result<()> {
    for event in events {
        check(event)?;
    }
    if let Some(driver) = platform_input() {
        anyhow::ensure!(driver.support().available, "input authorization revoked");
        return driver.inject(events);
    }
    #[cfg(target_os = "linux")]
    return x11::inject(events);
    #[cfg(target_os = "macos")]
    return macos::inject(events);
    #[cfg(target_os = "android")]
    return android::inject(events);
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "android")))]
    anyhow::bail!("input injection is unavailable on this platform")
}

/// Release every key and button that could still be held. Called when a session
/// ends so a dropped connection never leaves Shift or a mouse button stuck.
pub fn release_all() -> Result<()> {
    if let Some(driver) = platform_input() {
        return driver.release_all();
    }
    #[cfg(target_os = "linux")]
    return x11::release_all();
    #[cfg(target_os = "macos")]
    return macos::release_all();
    #[cfg(target_os = "android")]
    return android::release_all();
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "android")))]
    Ok(())
}

fn check(event: &InputEvent) -> Result<()> {
    match event {
        InputEvent::MouseMove { x, y } => anyhow::ensure!(
            x.is_finite() && y.is_finite() && (0.0..=1.0).contains(x) && (0.0..=1.0).contains(y),
            "pointer coordinates out of range"
        ),
        InputEvent::Key { key, .. } => {
            anyhow::ensure!(cet_api::is_allowed_input_key(key), "key not allowed")
        }
        InputEvent::Text { text } => anyhow::ensure!(
            !text.is_empty() && !text.chars().any(char::is_control),
            "text must be printable"
        ),
        InputEvent::MouseButton { .. } | InputEvent::Scroll { .. } => {}
    }
    Ok(())
}

/// Map a normalised coordinate onto a pixel range without ever leaving it.
#[allow(dead_code)]
fn to_pixel(fraction: f32, extent: u32) -> u32 {
    let max = extent.saturating_sub(1) as f32;
    (fraction.clamp(0.0, 1.0) * max).round() as u32
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Revoked;
    impl PlatformInput for Revoked {
        fn support(&self) -> InputSupport {
            unavailable("revoked")
        }
        fn inject(&self, _: &[InputEvent]) -> Result<()> {
            anyhow::bail!("revoked")
        }
        fn release_all(&self) -> Result<()> {
            Ok(())
        }
    }
    #[test]
    fn installed_input_fails_closed_after_revocation() {
        install_input(Arc::new(Revoked));
        assert_eq!(support().reason, "revoked");
        assert!(
            inject(&[InputEvent::Text {
                text: "你好".into()
            }])
            .is_err()
        );
        assert!(release_all().is_ok());
        *PLATFORM.write().unwrap() = None;
    }

    #[test]
    fn pixels_stay_inside_the_screen() {
        assert_eq!(to_pixel(0.0, 1920), 0);
        assert_eq!(to_pixel(1.0, 1920), 1919);
        assert_eq!(to_pixel(0.5, 1001), 500);
        assert_eq!(to_pixel(7.0, 100), 99);
        assert_eq!(to_pixel(-3.0, 100), 0);
        assert_eq!(to_pixel(1.0, 0), 0);
    }

    #[test]
    fn the_last_gate_rejects_what_validation_should_have() {
        for event in [
            InputEvent::MouseMove {
                x: f32::NAN,
                y: 0.0,
            },
            InputEvent::MouseMove { x: 1.5, y: 0.0 },
            InputEvent::Key {
                key: "F13".into(),
                pressed: true,
            },
            InputEvent::Key {
                key: "ls; rm".into(),
                pressed: true,
            },
            InputEvent::Text {
                text: "a\nb".into(),
            },
            InputEvent::Text {
                text: String::new(),
            },
        ] {
            assert!(inject(std::slice::from_ref(&event)).is_err(), "{event:?}");
        }
    }

    #[test]
    fn unsupported_hosts_report_why() {
        let support = support();
        if !support.available {
            assert_eq!(support.driver, "unavailable");
            assert!(!support.reason.is_empty());
        }
    }
}
