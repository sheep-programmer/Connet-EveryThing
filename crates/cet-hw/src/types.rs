use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Confidence {
    Measured,
    Reported,
    Estimated,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Sourced<T> {
    pub value: T,
    pub source: String,
    pub confidence: Confidence,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CpuProfile {
    pub physical_cores: Option<u32>,
    pub logical_threads: u32,
    pub features: Vec<String>,
    pub f32_gflops: Option<Sourced<f64>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MemProfile {
    pub total_bytes: u64,
    pub available_bytes: u64,
    pub bandwidth_gbps: Option<Sourced<f64>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GpuVendor {
    Nvidia,
    Amd,
    Apple,
    Intel,
    Other,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GpuBackend {
    Cuda,
    Metal,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GpuProfile {
    pub vendor: GpuVendor,
    pub name: String,
    pub memory_total_bytes: Option<Sourced<u64>>,
    pub memory_available_bytes: Option<Sourced<u64>>,
    pub read_gbps: Option<Sourced<f64>>,
    pub unified_memory: bool,
    pub driver: Option<String>,
    pub backends: Vec<GpuBackend>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceProfile {
    pub cpu: CpuProfile,
    pub mem: MemProfile,
    pub gpus: Vec<GpuProfile>,
    pub os: String,
    pub arch: String,
    pub probed_at_ms: i64,
}

impl DeviceProfile {
    pub fn has_gpu(&self) -> bool {
        !self.gpus.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_is_serialized_as_null_not_zero() {
        let gpu = GpuProfile {
            vendor: GpuVendor::Other,
            name: "unknown".into(),
            memory_total_bytes: None,
            memory_available_bytes: None,
            read_gbps: None,
            unified_memory: false,
            driver: None,
            backends: vec![],
        };

        let value = serde_json::to_value(gpu).unwrap();
        assert!(value["memory_total_bytes"].is_null());
        assert!(value["memory_available_bytes"].is_null());
        assert!(value["read_gbps"].is_null());
    }

    #[test]
    fn sourced_values_carry_their_confidence() {
        let sourced = Sourced {
            value: 1u64,
            source: "x".into(),
            confidence: Confidence::Estimated,
        };

        let value = serde_json::to_value(sourced).unwrap();
        assert_eq!(value["confidence"], "estimated");
    }

    #[test]
    fn has_gpu_is_false_for_empty_list_and_true_otherwise() {
        let mut profile = DeviceProfile {
            cpu: CpuProfile {
                physical_cores: None,
                logical_threads: 1,
                features: vec![],
                f32_gflops: None,
            },
            mem: MemProfile {
                total_bytes: 0,
                available_bytes: 0,
                bandwidth_gbps: None,
            },
            gpus: vec![],
            os: "test".into(),
            arch: "test".into(),
            probed_at_ms: 0,
        };
        assert!(!profile.has_gpu());

        profile.gpus.push(GpuProfile {
            vendor: GpuVendor::Apple,
            name: "test".into(),
            memory_total_bytes: None,
            memory_available_bytes: None,
            read_gbps: None,
            unified_memory: true,
            driver: None,
            backends: vec![GpuBackend::Metal],
        });
        assert!(profile.has_gpu());
    }
}
