use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fmt;

pub const MAX_DEVICES: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Trust {
    Own,
    Trusted,
    Tenant,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Sensitivity {
    Public,
    Private,
    Confidential,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceKind {
    Cpu,
    Gpu,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanDevice {
    pub id: String,
    pub host: String,
    pub kind: DeviceKind,
    pub budget_bytes: u64,
    pub read_gbps: Option<f64>,
    pub trust: Trust,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanLink {
    pub a: String,
    pub b: String,
    pub rtt_ms: f64,
    pub gbps: f64,
    pub relayed: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ModelDescriptor {
    pub name: String,
    pub layers: u32,
    pub layer_bytes: Vec<u64>,
    pub embed_bytes: u64,
    pub head_bytes: u64,
    pub kv_bytes_per_token: u64,
    pub activation_bytes_per_token: u64,
    pub max_context: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Objective {
    Latency,
    Throughput,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Goal {
    pub objective: Objective,
    pub concurrency: u32,
    pub context_tokens: u32,
    pub prompt_tokens: u32,
    pub sensitivity: Sensitivity,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum PlanError {
    InvalidInput(String),
    TooManyDevices { given: usize, max: usize },
}

impl fmt::Display for PlanError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidInput(message) => f.write_str(message),
            Self::TooManyDevices { given, max } => {
                write!(f, "devices contains {given} entries; maximum is {max}")
            }
        }
    }
}

impl std::error::Error for PlanError {}

pub fn validate(
    model: &ModelDescriptor,
    devices: &[PlanDevice],
    links: &[PlanLink],
    goal: &Goal,
) -> Result<(), PlanError> {
    if model.layers == 0 {
        return invalid("layers must be greater than zero");
    }
    if model.layer_bytes.len() != model.layers as usize {
        return invalid("layer_bytes length must equal layers");
    }
    if model.layer_bytes.contains(&0) {
        return invalid("layer_bytes entries must be greater than zero");
    }
    if goal.concurrency == 0 {
        return invalid("concurrency must be greater than zero");
    }
    if goal.context_tokens > model.max_context {
        return invalid("context_tokens exceeds max_context");
    }
    if devices.is_empty() {
        return invalid("devices must not be empty");
    }
    if devices.len() > MAX_DEVICES {
        return Err(PlanError::TooManyDevices {
            given: devices.len(),
            max: MAX_DEVICES,
        });
    }
    let mut ids = HashSet::new();
    for device in devices {
        if !ids.insert(&device.id) {
            return invalid(format!("device id is duplicated: {}", device.id));
        }
        if device
            .read_gbps
            .is_some_and(|value| !value.is_finite() || value <= 0.0)
        {
            return invalid(format!(
                "read_gbps for device {} must be finite and positive",
                device.id
            ));
        }
    }
    for link in links {
        if !link.rtt_ms.is_finite() || link.rtt_ms < 0.0 {
            return invalid("rtt_ms must be finite and non-negative");
        }
        if !link.gbps.is_finite() || link.gbps <= 0.0 {
            return invalid("gbps must be finite and positive");
        }
    }
    Ok(())
}

fn invalid<T>(message: impl Into<String>) -> Result<T, PlanError> {
    Err(PlanError::InvalidInput(message.into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model() -> ModelDescriptor {
        ModelDescriptor {
            name: "test".into(),
            layers: 2,
            layer_bytes: vec![100, 100],
            embed_bytes: 10,
            head_bytes: 10,
            kv_bytes_per_token: 4,
            activation_bytes_per_token: 2,
            max_context: 4096,
        }
    }

    fn devices() -> Vec<PlanDevice> {
        vec![PlanDevice {
            id: "a".into(),
            host: "host-a".into(),
            kind: DeviceKind::Cpu,
            budget_bytes: 1_000_000,
            read_gbps: Some(10.0),
            trust: Trust::Own,
        }]
    }

    fn goal() -> Goal {
        Goal {
            objective: Objective::Latency,
            concurrency: 1,
            context_tokens: 128,
            prompt_tokens: 32,
            sensitivity: Sensitivity::Private,
        }
    }

    fn valid(model: &ModelDescriptor, devices: &[PlanDevice], links: &[PlanLink], goal: &Goal) {
        validate(model, devices, links, goal).unwrap();
    }

    fn invalid_field(
        model: &ModelDescriptor,
        devices: &[PlanDevice],
        links: &[PlanLink],
        goal: &Goal,
        field: &str,
    ) {
        let error = validate(model, devices, links, goal)
            .unwrap_err()
            .to_string();
        assert!(error.contains(field), "{error} does not name {field}");
    }

    #[test]
    fn valid_input_passes() {
        valid(&model(), &devices(), &[], &goal());
        let json = serde_json::to_value(goal()).unwrap();
        assert_eq!(json["objective"], "latency");
        assert_eq!(json["sensitivity"], "private");
    }

    #[test]
    fn zero_layers_is_rejected() {
        let mut m = model();
        m.layers = 0;
        invalid_field(&m, &devices(), &[], &goal(), "layers");
    }

    #[test]
    fn layer_byte_count_must_match_layers() {
        let mut m = model();
        m.layer_bytes.pop();
        invalid_field(&m, &devices(), &[], &goal(), "layer_bytes");
    }

    #[test]
    fn zero_layer_bytes_is_rejected() {
        let mut m = model();
        m.layer_bytes[0] = 0;
        invalid_field(&m, &devices(), &[], &goal(), "layer_bytes");
    }

    #[test]
    fn zero_concurrency_is_rejected() {
        let mut g = goal();
        g.concurrency = 0;
        invalid_field(&model(), &devices(), &[], &g, "concurrency");
    }

    #[test]
    fn context_above_model_limit_is_rejected() {
        let mut g = goal();
        g.context_tokens = 4097;
        invalid_field(&model(), &devices(), &[], &g, "context_tokens");
    }

    #[test]
    fn empty_devices_is_rejected() {
        invalid_field(&model(), &[], &[], &goal(), "devices");
    }

    #[test]
    fn seventeen_devices_is_too_many_not_truncated() {
        let devices: Vec<_> = (0..17)
            .map(|i| PlanDevice {
                id: i.to_string(),
                host: i.to_string(),
                kind: DeviceKind::Cpu,
                budget_bytes: 1_000_000,
                read_gbps: Some(10.0),
                trust: Trust::Own,
            })
            .collect();
        assert_eq!(
            validate(&model(), &devices, &[], &goal()),
            Err(PlanError::TooManyDevices { given: 17, max: 16 })
        );
        assert_eq!(devices.len(), 17);
    }

    #[test]
    fn duplicate_device_id_is_rejected() {
        let mut d = devices();
        d.push(d[0].clone());
        invalid_field(&model(), &d, &[], &goal(), "id");
    }

    #[test]
    fn nan_and_infinite_numbers_are_rejected() {
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, 0.0, -1.0] {
            let mut d = devices();
            d[0].read_gbps = Some(value);
            invalid_field(&model(), &d, &[], &goal(), "read_gbps");
        }
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -1.0] {
            let link = PlanLink {
                a: "a".into(),
                b: "b".into(),
                rtt_ms: value,
                gbps: 10.0,
                relayed: false,
            };
            invalid_field(&model(), &devices(), &[link], &goal(), "rtt_ms");
        }
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, 0.0, -1.0] {
            let link = PlanLink {
                a: "a".into(),
                b: "b".into(),
                rtt_ms: 1.0,
                gbps: value,
                relayed: false,
            };
            invalid_field(&model(), &devices(), &[link], &goal(), "gbps");
        }
    }

    #[test]
    fn read_gbps_none_is_allowed_at_validation_time() {
        let mut d = devices();
        d[0].read_gbps = None;
        valid(&model(), &d, &[], &goal());
    }
}
