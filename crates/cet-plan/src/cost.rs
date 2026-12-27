use crate::model::{Goal, ModelDescriptor, PlanLink};

pub const FIXED_OVERHEAD_MS: f64 = 0.05;
pub const SAFETY_FRACTION: f64 = 0.9;
pub const WORKSPACE_BYTES: u64 = 256 * 1024 * 1024;

pub fn decode_stage_ms(stage_bytes: u64, read_gbps: f64) -> Option<f64> {
    if !read_gbps.is_finite() || read_gbps <= 0.0 {
        return None;
    }
    let milliseconds = stage_bytes as f64 / (read_gbps * 1e9) * 1000.0 + FIXED_OVERHEAD_MS;
    milliseconds.is_finite().then_some(milliseconds)
}

pub fn hop_ms(link: Option<&PlanLink>, bytes: u64) -> Option<f64> {
    let Some(link) = link else {
        return Some(0.0);
    };
    if !link.rtt_ms.is_finite() || link.rtt_ms < 0.0 || !link.gbps.is_finite() || link.gbps <= 0.0 {
        return None;
    }
    let milliseconds = link.rtt_ms / 2.0 + bytes as f64 * 8.0 / (link.gbps * 1e9) * 1000.0;
    milliseconds.is_finite().then_some(milliseconds)
}

pub fn kv_bytes(model: &ModelDescriptor, goal: &Goal, stage_layers: u32) -> u64 {
    if model.layers == 0 {
        return 0;
    }
    let numerator = (goal.context_tokens as u128)
        .saturating_mul(goal.concurrency as u128)
        .saturating_mul(model.kv_bytes_per_token as u128)
        .saturating_mul(stage_layers as u128);
    let rounded = numerator.saturating_add(model.layers as u128 - 1) / model.layers as u128;
    rounded.min(u64::MAX as u128) as u64
}

pub fn stage_required_bytes(layer_bytes_sum: u64, extra: u64, kv: u64) -> u64 {
    layer_bytes_sum
        .saturating_add(extra)
        .saturating_add(kv)
        .saturating_add(WORKSPACE_BYTES)
}

pub fn fits(required: u64, budget_bytes: u64) -> bool {
    let safe_budget = budget_bytes / 10 * 9 + (budget_bytes % 10) * 9 / 10;
    required <= safe_budget
}

pub fn pipeline_latency_ms(stage_ms: &[f64], hop_ms: &[f64]) -> f64 {
    stage_ms.iter().sum::<f64>() + hop_ms.iter().sum::<f64>()
}

pub fn pipeline_throughput_tok_s(concurrency: u32, latency_ms: f64, stage_ms: &[f64]) -> f64 {
    let Some(slowest) = stage_ms.iter().copied().reduce(f64::max) else {
        return 0.0;
    };
    if !latency_ms.is_finite() || latency_ms <= 0.0 || !slowest.is_finite() || slowest <= 0.0 {
        return 0.0;
    }
    (concurrency as f64 * 1000.0 / latency_ms).min(1000.0 / slowest)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Objective, Sensitivity};

    fn close(actual: f64, expected: f64) {
        assert!(
            (actual - expected).abs() <= expected.abs().max(1.0) * 1e-6,
            "{actual} != {expected}"
        );
    }

    #[test]
    fn decode_stage_time_matches_the_cost_formula() {
        close(
            decode_stage_ms(8 * (1_u64 << 30), 100.0).unwrap(),
            85.94934592,
        );
    }

    #[test]
    fn hop_time_includes_half_rtt_and_serialization() {
        let link = PlanLink {
            a: "a".into(),
            b: "b".into(),
            rtt_ms: 2.0,
            gbps: 10.0,
            relayed: false,
        };
        close(hop_ms(Some(&link), 16384).unwrap(), 1.0131072);
        assert_eq!(hop_ms(None, u64::MAX), Some(0.0));
    }

    #[test]
    fn kv_memory_is_proportional_to_stage_layers() {
        let model = ModelDescriptor {
            name: "m".into(),
            layers: 80,
            layer_bytes: vec![1; 80],
            embed_bytes: 0,
            head_bytes: 0,
            kv_bytes_per_token: 327680,
            activation_bytes_per_token: 0,
            max_context: 4096,
        };
        let goal = Goal {
            objective: Objective::Latency,
            concurrency: 2,
            context_tokens: 4096,
            prompt_tokens: 0,
            sensitivity: Sensitivity::Private,
        };
        assert_eq!(kv_bytes(&model, &goal, 20), 671088640);
    }

    #[test]
    fn fits_uses_exactly_ninety_percent_of_the_budget() {
        assert!(fits(900, 1000));
        assert!(!fits(901, 1000));
        assert_eq!(WORKSPACE_BYTES, 256 * 1024 * 1024);
        assert_eq!(SAFETY_FRACTION, 0.9);
    }

    #[test]
    fn pipeline_latency_sums_stages_and_hops() {
        assert_eq!(pipeline_latency_ms(&[10.0, 20.0], &[1.0, 1.0]), 32.0);
    }

    #[test]
    fn throughput_is_bounded_by_the_slowest_stage() {
        close(pipeline_throughput_tok_s(8, 52.0, &[10.0, 40.0]), 25.0);
        close(
            pipeline_throughput_tok_s(1, 52.0, &[10.0, 40.0]),
            1.0 / 0.052,
        );
    }

    #[test]
    fn invalid_inputs_return_none_never_infinity() {
        for speed in [0.0, -1.0, f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            assert_eq!(decode_stage_ms(100, speed), None);
            let link = PlanLink {
                a: "a".into(),
                b: "b".into(),
                rtt_ms: 1.0,
                gbps: speed,
                relayed: false,
            };
            assert_eq!(hop_ms(Some(&link), 100), None);
        }
        for rtt in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -1.0] {
            let link = PlanLink {
                a: "a".into(),
                b: "b".into(),
                rtt_ms: rtt,
                gbps: 1.0,
                relayed: false,
            };
            assert_eq!(hop_ms(Some(&link), 100), None);
        }
    }
}
