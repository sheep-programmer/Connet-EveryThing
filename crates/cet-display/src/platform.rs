//! Process-installed application driver (MediaProjection on Android).
use crate::{AudioClip, AudioSupport, DisplaySupport, ScreenFrame};
use anyhow::Result;
use std::sync::{Arc, RwLock};

pub trait PlatformCapture: Send + Sync {
    fn authorization_epoch(&self) -> u64 {
        0
    }
    fn display_support(&self) -> DisplaySupport;
    fn audio_support(&self) -> AudioSupport;
    fn capture_frame(&self, max_bytes: usize) -> Result<ScreenFrame>;
    fn capture_audio(&self, seconds: u32) -> Result<AudioClip>;
}
static CAPTURE: RwLock<Option<Arc<dyn PlatformCapture>>> = RwLock::new(None);

pub fn install_capture(driver: Arc<dyn PlatformCapture>) {
    *CAPTURE.write().unwrap_or_else(|e| e.into_inner()) = Some(driver);
}
pub(crate) fn capture_driver() -> Option<Arc<dyn PlatformCapture>> {
    CAPTURE.read().unwrap_or_else(|e| e.into_inner()).clone()
}
pub fn authorization_epoch() -> u64 {
    if let Some(driver) = capture_driver() {
        return driver.authorization_epoch();
    }
    use std::sync::atomic::{AtomicU64, Ordering};
    static STATE: AtomicU64 = AtomicU64::new(0);
    let available = u64::from(crate::support().available);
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    struct Revocable(AtomicBool);
    impl PlatformCapture for Revocable {
        fn display_support(&self) -> DisplaySupport {
            DisplaySupport {
                available: self.0.load(Ordering::SeqCst),
                driver: "projection".into(),
                reason: "permission".into(),
            }
        }
        fn audio_support(&self) -> AudioSupport {
            AudioSupport {
                available: self.0.load(Ordering::SeqCst),
                driver: "playback".into(),
                reason: "permission".into(),
            }
        }
        fn capture_frame(&self, _: usize) -> Result<ScreenFrame> {
            anyhow::bail!("revoked")
        }
        fn capture_audio(&self, _: u32) -> Result<AudioClip> {
            anyhow::bail!("revoked")
        }
    }
    #[test]
    fn installed_permissions_are_rechecked_and_capture_errors_propagate() {
        let driver = Arc::new(Revocable(AtomicBool::new(true)));
        install_capture(driver.clone());
        assert!(crate::support().available);
        assert!(crate::audio_support().available);
        driver.0.store(false, Ordering::SeqCst);
        assert!(!crate::support().available);
        assert!(!crate::audio_support().available);
        assert!(crate::capture_frame(512).is_err());
        assert!(crate::capture_audio(1).is_err());
        *CAPTURE.write().unwrap() = None;
    }
}
