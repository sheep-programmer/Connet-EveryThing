use crate::DeviceProfile;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use sysinfo::System;

pub fn load_or_probe(
    dir: &Path,
    now_ms: i64,
    ttl_ms: i64,
    probe: impl FnOnce() -> DeviceProfile,
) -> DeviceProfile {
    let path = dir.join("hw-profile.json");
    let mut system = System::new();
    system.refresh_memory();
    let total = system.total_memory();
    if let Ok(bytes) = fs::read(&path)
        && let Ok(cached) = serde_json::from_slice::<DeviceProfile>(&bytes)
        && cached.os == std::env::consts::OS
        && cached.arch == std::env::consts::ARCH
        && cached.mem.total_bytes == total
        && now_ms >= cached.probed_at_ms
        && now_ms - cached.probed_at_ms <= ttl_ms
    {
        return cached;
    }

    let profile = probe();
    if fs::create_dir_all(dir).is_ok()
        && let Ok(bytes) = serde_json::to_vec(&profile)
    {
        let temporary = dir.join(format!("hw-profile.json.{}.tmp", std::process::id()));
        let mut options = OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        if let Ok(mut file) = options.open(&temporary)
            && file.write_all(&bytes).is_ok()
            && file.sync_all().is_ok()
        {
            #[cfg(windows)]
            if path.exists() {
                let _ = fs::remove_file(&path);
            }
            let _ = fs::rename(&temporary, &path);
        }
        let _ = fs::remove_file(&temporary);
    }
    profile
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{CpuProfile, DeviceProfile, MemProfile};

    fn profile(total: u64, probed_at_ms: i64) -> DeviceProfile {
        DeviceProfile {
            cpu: CpuProfile {
                physical_cores: None,
                logical_threads: 1,
                features: vec![],
                f32_gflops: None,
            },
            mem: MemProfile {
                total_bytes: total,
                available_bytes: total,
                bandwidth_gbps: None,
            },
            gpus: vec![],
            os: std::env::consts::OS.into(),
            arch: std::env::consts::ARCH.into(),
            probed_at_ms,
        }
    }

    fn current_total() -> u64 {
        let mut system = sysinfo::System::new();
        system.refresh_memory();
        system.total_memory()
    }

    #[test]
    fn cache_hit_skips_the_probe_closure() {
        let dir = tempfile::tempdir().unwrap();
        let cached = profile(current_total(), 1500);
        std::fs::write(
            dir.path().join("hw-profile.json"),
            serde_json::to_vec(&cached).unwrap(),
        )
        .unwrap();
        let loaded = load_or_probe(dir.path(), 2000, 1000, || panic!("cache should hit"));
        assert_eq!(loaded, cached);
    }

    #[test]
    fn cache_miss_after_ttl() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("hw-profile.json"),
            serde_json::to_vec(&profile(current_total(), 0)).unwrap(),
        )
        .unwrap();
        let loaded = load_or_probe(dir.path(), 5000, 1000, || profile(current_total(), 5000));
        assert_eq!(loaded.probed_at_ms, 5000);
    }

    #[test]
    fn cache_invalidated_when_total_memory_changes() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("hw-profile.json"),
            serde_json::to_vec(&profile(1, 1500)).unwrap(),
        )
        .unwrap();
        let loaded = load_or_probe(dir.path(), 2000, 1000, || profile(current_total(), 2000));
        assert_eq!(loaded.mem.total_bytes, current_total());
    }

    #[test]
    fn corrupt_cache_file_is_replaced_not_fatal() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("hw-profile.json"), b"not json").unwrap();
        let loaded = load_or_probe(dir.path(), 2000, 1000, || profile(current_total(), 2000));
        assert_eq!(loaded.probed_at_ms, 2000);
        let on_disk: DeviceProfile =
            serde_json::from_slice(&std::fs::read(dir.path().join("hw-profile.json")).unwrap())
                .unwrap();
        assert_eq!(on_disk, loaded);
    }
}
