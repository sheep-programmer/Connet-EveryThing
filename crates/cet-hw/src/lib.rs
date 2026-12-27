pub mod bench;
pub mod cache;
pub mod exec;
pub mod global;
pub mod gpu;
pub mod types;

pub use global::*;
pub use types::*;

use std::time::{Duration, Instant};
use sysinfo::System;

#[derive(Debug, Clone, Copy)]
pub struct ProbeBudget {
    pub total: Duration,
}

impl Default for ProbeBudget {
    fn default() -> Self {
        Self {
            total: Duration::from_millis(2500),
        }
    }
}

pub fn probe_device(
    runner: &dyn exec::CommandRunner,
    sysfs: &dyn gpu::SysfsReader,
    budget: ProbeBudget,
    now_ms: i64,
) -> DeviceProfile {
    probe_device_at(gpu::Platform::current(), runner, sysfs, budget, now_ms)
}

fn probe_device_at(
    platform: gpu::Platform,
    runner: &dyn exec::CommandRunner,
    sysfs: &dyn gpu::SysfsReader,
    budget: ProbeBudget,
    now_ms: i64,
) -> DeviceProfile {
    let started = Instant::now();
    let mem = probe_mem(budget.total.mul_f64(0.4));
    let cpu = probe_cpu(budget.total.mul_f64(0.3));
    let remaining = budget.total.saturating_sub(started.elapsed());
    let mut gpus = gpu::probe_gpus(platform, runner, sysfs, mem.total_bytes, remaining);
    apply_gpu_bandwidth_estimates(&mut gpus, mem.bandwidth_gbps.as_ref().map(|s| s.value));
    DeviceProfile {
        cpu,
        mem,
        gpus,
        os: std::env::consts::OS.into(),
        arch: std::env::consts::ARCH.into(),
        probed_at_ms: now_ms,
    }
}

fn apply_gpu_bandwidth_estimates(gpus: &mut [GpuProfile], bandwidth: Option<f64>) {
    let Some(bandwidth) = bandwidth else { return };
    for gpu in gpus {
        if gpu.vendor == GpuVendor::Apple && gpu.unified_memory {
            gpu.read_gbps = Some(Sourced {
                value: bandwidth,
                source: "cpu-bandwidth-estimate".into(),
                confidence: Confidence::Estimated,
            });
        }
    }
}

pub fn probe_cpu(budget: Duration) -> CpuProfile {
    CpuProfile {
        physical_cores: System::physical_core_count().and_then(|n| u32::try_from(n).ok()),
        logical_threads: std::thread::available_parallelism().map_or(1, |n| n.get() as u32),
        features: cpu_features(),
        f32_gflops: bench::f32_gflops(budget).map(|value| Sourced {
            value,
            source: "fma-microbenchmark".into(),
            confidence: Confidence::Measured,
        }),
    }
}

pub fn probe_mem(budget: Duration) -> MemProfile {
    let mut system = System::new();
    system.refresh_memory();
    let total = system.total_memory();
    let available = system.available_memory();
    MemProfile {
        total_bytes: total,
        available_bytes: available,
        bandwidth_gbps: bench::memory_bandwidth_gbps(budget, available).map(|value| Sourced {
            value,
            source: "triad-microbenchmark".into(),
            confidence: Confidence::Measured,
        }),
    }
}

fn cpu_features() -> Vec<String> {
    let mut features = vec![];
    #[cfg(target_arch = "x86_64")]
    for (name, detected) in [
        ("sse2", std::is_x86_feature_detected!("sse2")),
        ("avx", std::is_x86_feature_detected!("avx")),
        ("avx2", std::is_x86_feature_detected!("avx2")),
        ("avx512f", std::is_x86_feature_detected!("avx512f")),
        ("fma", std::is_x86_feature_detected!("fma")),
    ] {
        if detected {
            features.push(name.into());
        }
    }
    #[cfg(target_arch = "aarch64")]
    for (name, detected) in [
        ("neon", std::arch::is_aarch64_feature_detected!("neon")),
        (
            "dotprod",
            std::arch::is_aarch64_feature_detected!("dotprod"),
        ),
        ("fp16", std::arch::is_aarch64_feature_detected!("fp16")),
    ] {
        if detected {
            features.push(name.into());
        }
    }
    features
}

#[cfg(test)]
mod probe_tests {
    use super::*;
    use crate::exec::CommandRunner;
    use crate::gpu::{AmdCard, SysfsReader};
    use std::time::Instant;

    const NVIDIA: &str = "NVIDIA Test, 8192, 7000, 1.0\n";
    const APPLE: &str = r#"{"SPDisplaysDataType":[{"sppci_model":"Apple Test"}]}"#;

    struct FakeRunner;
    impl CommandRunner for FakeRunner {
        fn run(&self, program: &str, _args: &[&str], _timeout: Duration) -> anyhow::Result<String> {
            match program {
                "nvidia-smi" => Ok(NVIDIA.into()),
                "system_profiler" => Ok(APPLE.into()),
                _ => anyhow::bail!("unknown"),
            }
        }
    }

    struct EmptySysfs;
    impl SysfsReader for EmptySysfs {
        fn amd_cards(&self) -> Vec<AmdCard> {
            vec![]
        }
    }

    fn budget() -> ProbeBudget {
        ProbeBudget {
            total: Duration::from_millis(20),
        }
    }

    #[test]
    fn probe_device_fills_every_section_on_a_fake_machine() {
        let _guard = crate::bench::bench_lock();
        let profile = probe_device(&FakeRunner, &EmptySysfs, ProbeBudget::default(), 1234);
        assert!(profile.cpu.logical_threads >= 1);
        assert!(profile.mem.total_bytes > 0);
        assert!(!profile.os.is_empty());
        assert!(!profile.arch.is_empty());
        assert_eq!(profile.probed_at_ms, 1234);
        assert!(!profile.gpus.is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn vendor_commands_receive_only_the_remaining_total_budget() {
        let _guard = crate::bench::bench_lock();
        struct RecordingRunner {
            timeout: std::sync::Mutex<Option<Duration>>,
        }
        impl CommandRunner for RecordingRunner {
            fn run(
                &self,
                _program: &str,
                _args: &[&str],
                timeout: Duration,
            ) -> anyhow::Result<String> {
                *self.timeout.lock().unwrap() = Some(timeout);
                Ok(APPLE.into())
            }
        }
        let runner = RecordingRunner {
            timeout: std::sync::Mutex::new(None),
        };
        let profile = probe_device_at(
            gpu::Platform::Macos,
            &runner,
            &EmptySysfs,
            ProbeBudget::default(),
            0,
        );
        let timeout = runner.timeout.lock().unwrap().expect("GPU probe ran");
        assert!(timeout < Duration::from_secs(3));
        assert!(!profile.gpus.is_empty());
    }

    #[test]
    fn a_hanging_vendor_command_does_not_blow_the_budget() {
        let _guard = crate::bench::bench_lock();
        struct HangingRunner;
        impl CommandRunner for HangingRunner {
            fn run(
                &self,
                _program: &str,
                _args: &[&str],
                _timeout: Duration,
            ) -> anyhow::Result<String> {
                std::thread::sleep(Duration::from_millis(200));
                anyhow::bail!("vendor command timed out")
            }
        }
        let started = Instant::now();
        let profile = probe_device(&HangingRunner, &EmptySysfs, budget(), 0);
        assert!(started.elapsed() < budget().total + Duration::from_secs(1));
        assert!(profile.gpus.is_empty());
    }

    #[test]
    fn apple_gpu_inherits_cpu_bandwidth_as_an_estimate() {
        let mut gpus = gpu::parse_apple_displays(APPLE, 3 * (1u64 << 30));
        apply_gpu_bandwidth_estimates(&mut gpus, Some(123.0));
        let gpu = &gpus[0];
        assert_eq!(gpu.read_gbps.as_ref().unwrap().value, 123.0);
        assert_eq!(
            gpu.read_gbps.as_ref().unwrap().confidence,
            Confidence::Estimated
        );
        assert_eq!(
            gpu.read_gbps.as_ref().unwrap().source,
            "cpu-bandwidth-estimate"
        );
    }

    #[test]
    fn non_apple_gpu_bandwidth_stays_unknown() {
        let mut gpus = gpu::parse_nvidia_smi(NVIDIA);
        apply_gpu_bandwidth_estimates(&mut gpus, Some(123.0));
        assert_eq!(gpus[0].read_gbps, None);
    }
}
