//! Host measurements. Missing GPU/temperature sensors are never simulated.
use cet_api::*;
use serde::{Deserialize, Serialize};
use std::{collections::VecDeque, time::Instant};
use sysinfo::{Networks, System};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Sample {
    pub at_ms: i64,
    pub cpu_pct: f64,
    pub cpu_ready: bool,
    pub memory_used_bytes: u64,
    pub memory_total_bytes: u64,
    pub down_mbps: f64,
    pub up_mbps: f64,
}
/// 设备显示名。
///
/// Android 应用进程里 `gethostname()` 固定返回 `localhost`（bionic 默认值），
/// 而 `ro.product.model` 既拿不到（SELinux 不让应用起 `getprop`、也不让读
/// `/system/build.prop`），所以这种情况下如实显示「Android 设备」而不是
/// 让每台安卓都叫 `localhost`。桌面端仍用真实主机名。
fn device_name() -> String {
    match System::host_name() {
        Some(name) if !name.trim().is_empty() && name != "localhost" => name,
        _ if cfg!(target_os = "android") => "Android 设备".into(),
        _ => "Local device".into(),
    }
}

pub struct Collector {
    system: System,
    networks: Networks,
    previous: Instant,
    ready: bool,
    history: VecDeque<Sample>,
}
impl Default for Collector {
    fn default() -> Self {
        let mut system = System::new();
        system.refresh_cpu_all();
        system.refresh_memory();
        Self {
            system,
            networks: Networks::new_with_refreshed_list(),
            previous: Instant::now(),
            ready: false,
            history: VecDeque::new(),
        }
    }
}
impl Collector {
    pub fn sample(&mut self, at_ms: i64) -> Sample {
        let elapsed = self.previous.elapsed().as_secs_f64();
        self.system.refresh_cpu_usage();
        self.system.refresh_memory();
        self.networks.refresh(true);
        let (down, up) = self.networks.iter().fold((0u64, 0u64), |(d, u), (_, n)| {
            (
                d.saturating_add(n.received()),
                u.saturating_add(n.transmitted()),
            )
        });
        let sample = Sample {
            at_ms,
            cpu_pct: f64::from(self.system.global_cpu_usage()).clamp(0.0, 100.0),
            cpu_ready: self.ready && elapsed >= 0.2,
            memory_used_bytes: self.system.used_memory(),
            memory_total_bytes: self.system.total_memory(),
            down_mbps: if self.ready {
                down as f64 * 8.0 / elapsed.max(0.001) / 1e6
            } else {
                0.0
            },
            up_mbps: if self.ready {
                up as f64 * 8.0 / elapsed.max(0.001) / 1e6
            } else {
                0.0
            },
        };
        self.ready = true;
        self.previous = Instant::now();
        if self.history.len() == 300 {
            self.history.pop_front();
        }
        self.history.push_back(sample.clone());
        sample
    }
    pub fn history(&self, limit: usize) -> Vec<Sample> {
        self.history
            .iter()
            .rev()
            .take(limit.min(300))
            .cloned()
            .collect()
    }
    pub fn node(&self, id: &str) -> Node {
        let s = self.history.back();
        Node {
            id: id.into(),
            name: device_name(),
            os: match std::env::consts::OS {
                "windows" => OsKind::Windows,
                "macos" => OsKind::Macos,
                "android" => OsKind::Android,
                "ios" => OsKind::Ios,
                _ => OsKind::Linux,
            },
            os_version: System::long_os_version().unwrap_or_default(),
            kind: DeviceKind::Desktop,
            online: true,
            // The local node has no peer link to measure, so it must not claim a
            // path kind or loss figure. Pending means "未测量" in the interface.
            path: PathInfo {
                kind: PathKind::Pending,
                rtt_ms: None,
                loss_pct: 0.0,
                bandwidth_mbps: None,
                via: None,
                standby: vec![],
                nat_self: "unknown".into(),
                nat_peer: "unknown".into(),
                switches_last_hour: 0,
                why_not_direct: Some("本机节点没有可测量的对端链路".into()),
            },
            hardware: format!(
                "{} · {} logical CPUs",
                System::cpu_arch(),
                self.system.cpus().len()
            ),
            cpu_model: self.system.cpus().first().map(|c| c.brand().to_owned()),
            mem_total_gb: s.map(|s| s.memory_total_bytes as f64 / 1e9),
            cpu: s.map_or(0.0, |s| s.cpu_pct),
            mem: s.map_or(0.0, |s| {
                if s.memory_total_bytes > 0 {
                    s.memory_used_bytes as f64 / s.memory_total_bytes as f64 * 100.0
                } else {
                    0.0
                }
            }),
            gpu: None,
            gpu_mem_used_gb: None,
            gpu_mem_total_gb: cet_hw::try_profile()
                .and_then(|profile| profile.gpus.first().cloned())
                .and_then(|gpu| gpu.memory_total_bytes)
                .map(|memory| memory.value as f64 / 1e9),
            temp_c: None,
            charging: None,
            battery: None,
            net_down_mbps: s.map_or(0.0, |s| s.down_mbps),
            net_up_mbps: s.map_or(0.0, |s| s.up_mbps),
            pods: vec![],
            last_seen_s: None,
            is_self: true,
            can_be_controlled: false,
            governor: Some("wasm-fuel".into()),
            isolation_tiers: vec![IsolationTier::T0, IsolationTier::T1],
        }
    }
}
#[cfg(test)]
mod tests {
    #[test]
    fn bounded_real_samples() {
        let mut c = super::Collector::default();
        let s = c.sample(1);
        assert!(s.cpu_pct.is_finite());
        assert!(!s.cpu_ready);
        assert_eq!(c.history(999).len(), 1);
        assert!(!c.node("local").can_be_controlled);
    }

    #[test]
    fn the_local_node_does_not_claim_a_measured_path() {
        let c = super::Collector::default();
        let node = c.node("local");
        assert_eq!(node.path.kind, cet_api::PathKind::Pending);
        assert!(node.path.rtt_ms.is_none());
        assert!(node.path.bandwidth_mbps.is_none());
        assert_eq!(node.path.nat_self, "unknown");
        assert_eq!(node.path.nat_peer, "unknown");
        assert!(node.path.why_not_direct.is_some());
    }
}
