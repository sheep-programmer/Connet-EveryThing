pub mod amd;
use crate::GpuProfile;
use crate::exec::CommandRunner;
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Linux,
    Macos,
    Windows,
    Other,
}

impl Platform {
    pub fn current() -> Platform {
        #[cfg(target_os = "linux")]
        return Platform::Linux;
        #[cfg(target_os = "macos")]
        return Platform::Macos;
        #[cfg(target_os = "windows")]
        return Platform::Windows;
        #[allow(unreachable_code)]
        Platform::Other
    }
}

pub trait SysfsReader: Send + Sync {
    fn amd_cards(&self) -> Vec<AmdCard>;
}

pub struct SystemSysfs;

impl SysfsReader for SystemSysfs {
    fn amd_cards(&self) -> Vec<AmdCard> {
        #[cfg(target_os = "linux")]
        {
            let Ok(entries) = std::fs::read_dir("/sys/class/drm") else {
                return vec![];
            };
            let mut cards = vec![];
            for entry in entries.flatten() {
                let name = entry.file_name();
                let Some(name) = name.to_str() else { continue };
                if !name
                    .strip_prefix("card")
                    .is_some_and(|n| n.chars().all(|c| c.is_ascii_digit()))
                {
                    continue;
                }
                let device = entry.path().join("device");
                let Ok(vendor) = std::fs::read_to_string(device.join("vendor")) else {
                    continue;
                };
                if vendor.trim() != "0x1002" {
                    continue;
                }
                let number = |file: &str| {
                    std::fs::read_to_string(device.join(file))
                        .ok()?
                        .trim()
                        .parse()
                        .ok()
                };
                let product = std::fs::read_to_string(device.join("product_name"))
                    .ok()
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty());
                cards.push(AmdCard {
                    name: product,
                    vram_total: number("mem_info_vram_total"),
                    vram_used: number("mem_info_vram_used"),
                });
            }
            cards
        }
        #[cfg(not(target_os = "linux"))]
        {
            vec![]
        }
    }
}

pub fn probe_gpus(
    platform: Platform,
    runner: &dyn CommandRunner,
    sysfs: &dyn SysfsReader,
    total_memory_bytes: u64,
    timeout: Duration,
) -> Vec<GpuProfile> {
    if timeout.is_zero() {
        return vec![];
    }
    fn nvidia(runner: &dyn CommandRunner, timeout: Duration) -> Vec<GpuProfile> {
        runner
            .run(
                "nvidia-smi",
                &[
                    "--query-gpu=name,memory.total,memory.free,driver_version",
                    "--format=csv,noheader,nounits",
                ],
                timeout,
            )
            .map(|output| parse_nvidia_smi(&output))
            .unwrap_or_default()
    }

    match platform {
        Platform::Linux => {
            let mut cards = nvidia(runner, timeout);
            cards.extend(parse_amd_cards(&sysfs.amd_cards()));
            cards
        }
        Platform::Macos => runner
            .run("system_profiler", &["SPDisplaysDataType", "-json"], timeout)
            .map(|output| parse_apple_displays(&output, total_memory_bytes))
            .unwrap_or_default(),
        Platform::Windows => nvidia(runner, timeout),
        Platform::Other => vec![],
    }
}

pub mod apple;
pub mod nvidia;

pub use amd::*;
pub use apple::*;
pub use nvidia::*;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::GpuVendor;
    use crate::exec::CommandRunner;
    use std::sync::Mutex;

    const NVIDIA: &str = "NVIDIA Test, 8192, 7000, 1.0\n";
    const APPLE: &str = r#"{"SPDisplaysDataType":[{"sppci_model":"Apple Test"}]}"#;

    #[derive(Default)]
    struct FakeRunner {
        nvidia_ok: bool,
        apple_ok: bool,
        calls: Mutex<Vec<String>>,
    }

    impl CommandRunner for FakeRunner {
        fn run(&self, program: &str, _args: &[&str], _timeout: Duration) -> anyhow::Result<String> {
            self.calls.lock().unwrap().push(program.into());
            match program {
                "nvidia-smi" if self.nvidia_ok => Ok(NVIDIA.into()),
                "system_profiler" if self.apple_ok => Ok(APPLE.into()),
                _ => anyhow::bail!("not available"),
            }
        }
    }

    struct FakeSysfs(Vec<AmdCard>);
    impl SysfsReader for FakeSysfs {
        fn amd_cards(&self) -> Vec<AmdCard> {
            self.0.clone()
        }
    }

    fn amd() -> FakeSysfs {
        FakeSysfs(vec![AmdCard {
            name: Some("Radeon".into()),
            vram_total: Some(1000),
            vram_used: Some(200),
        }])
    }

    #[test]
    fn linux_merges_nvidia_and_amd() {
        let runner = FakeRunner {
            nvidia_ok: true,
            ..Default::default()
        };
        let cards = probe_gpus(Platform::Linux, &runner, &amd(), 0, Duration::from_secs(1));
        assert_eq!(cards.len(), 2);
        assert!(cards.iter().any(|c| c.vendor == GpuVendor::Nvidia));
        assert!(cards.iter().any(|c| c.vendor == GpuVendor::Amd));
    }

    #[test]
    fn linux_without_nvidia_smi_still_reports_amd() {
        let runner = FakeRunner::default();
        let cards = probe_gpus(Platform::Linux, &runner, &amd(), 0, Duration::from_secs(1));
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].vendor, GpuVendor::Amd);
    }

    #[test]
    fn macos_uses_system_profiler_only() {
        let runner = FakeRunner {
            apple_ok: true,
            ..Default::default()
        };
        let cards = probe_gpus(
            Platform::Macos,
            &runner,
            &amd(),
            3000,
            Duration::from_secs(1),
        );
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].vendor, GpuVendor::Apple);
        assert!(
            !runner
                .calls
                .lock()
                .unwrap()
                .iter()
                .any(|p| p == "nvidia-smi")
        );
    }

    #[test]
    fn windows_reports_only_nvidia() {
        let runner = FakeRunner {
            nvidia_ok: true,
            apple_ok: true,
            ..Default::default()
        };
        let cards = probe_gpus(
            Platform::Windows,
            &runner,
            &amd(),
            3000,
            Duration::from_secs(1),
        );
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].vendor, GpuVendor::Nvidia);
    }

    #[test]
    fn other_platform_is_empty() {
        let runner = FakeRunner {
            nvidia_ok: true,
            apple_ok: true,
            ..Default::default()
        };
        assert!(
            probe_gpus(
                Platform::Other,
                &runner,
                &amd(),
                3000,
                Duration::from_secs(1)
            )
            .is_empty()
        );
        assert!(runner.calls.lock().unwrap().is_empty());
    }

    #[test]
    fn a_failing_probe_never_panics_or_poisons_the_rest() {
        let runner = FakeRunner::default();
        for platform in [
            Platform::Linux,
            Platform::Macos,
            Platform::Windows,
            Platform::Other,
        ] {
            let _ = probe_gpus(platform, &runner, &amd(), 3000, Duration::from_secs(1));
        }
        let cards = probe_gpus(
            Platform::Linux,
            &runner,
            &amd(),
            3000,
            Duration::from_secs(1),
        );
        assert_eq!(cards.len(), 1);
    }
}
