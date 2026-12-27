use crate::cache::load_or_probe_scoped;
use crate::exec::SystemRunner;
use crate::gpu::SystemSysfs;
use crate::{DeviceProfile, ProbeBudget, probe_device};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

static PROFILE: OnceLock<DeviceProfile> = OnceLock::new();
static STARTED: OnceLock<()> = OnceLock::new();

/// Stop cache publication when the runtime owning the directory goes away.
/// Hardware discovery itself can finish without holding up shutdown.
pub struct ProbeCacheGuard(Arc<Mutex<bool>>);

impl Drop for ProbeCacheGuard {
    fn drop(&mut self) {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = false;
    }
}

pub fn start_scoped_probe(data_dir: PathBuf) -> ProbeCacheGuard {
    let open = Arc::new(Mutex::new(true));
    start(Some(data_dir), open.clone());
    ProbeCacheGuard(open)
}

pub fn start_background_probe(data_dir: Option<PathBuf>) {
    start(data_dir, Arc::new(Mutex::new(true)));
}

fn start(data_dir: Option<PathBuf>, open: Arc<Mutex<bool>>) {
    STARTED.get_or_init(|| {
        std::thread::spawn(move || {
            let profile = match data_dir {
                Some(dir) => {
                    load_or_probe_scoped(&dir, now_ms(), 6 * 60 * 60 * 1000, fresh_probe, &open)
                }
                None => fresh_probe(),
            };
            let _ = PROFILE.set(profile);
        });
    });
}

pub fn try_profile() -> Option<DeviceProfile> {
    PROFILE.get().cloned()
}

pub fn gpu_available() -> bool {
    try_profile().is_some_and(|profile| profile.has_gpu())
}

fn fresh_probe() -> DeviceProfile {
    probe_device(
        &SystemRunner::default(),
        &SystemSysfs,
        ProbeBudget::default(),
        now_ms(),
    )
}

fn now_ms() -> i64 {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    i64::try_from(millis).unwrap_or(i64::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn try_profile_is_none_before_and_some_after_background_probe() {
        let _guard = crate::bench::bench_lock();
        assert!(try_profile().is_none());
        start_background_probe(None);
        let started = Instant::now();
        while try_profile().is_none() && started.elapsed() < Duration::from_secs(10) {
            std::thread::sleep(Duration::from_millis(20));
        }
        let profile = try_profile().expect("background probe should finish");
        assert!(profile.cpu.logical_threads >= 1);
        start_background_probe(None);
    }
}
