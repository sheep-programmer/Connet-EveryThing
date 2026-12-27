use crate::cost::{self, FIXED_OVERHEAD_MS, WORKSPACE_BYTES};
use crate::model::{Goal, ModelDescriptor, PlanDevice};
use crate::plan::{Mode, Plan, Predicted, Stage};

pub fn best_single(model: &ModelDescriptor, devices: &[PlanDevice], goal: &Goal) -> Option<Plan> {
    let weight_bytes = total_weight_bytes(model);
    let kv = cost::kv_bytes(model, goal, model.layers);
    let required = cost::stage_required_bytes(weight_bytes, 0, kv);
    let (device, ms_per_token, ttft_ms, decode_tok_s) = devices
        .iter()
        .filter_map(|device| {
            let read_gbps = device.read_gbps?;
            if !cost::fits(required, device.budget_bytes) {
                return None;
            }
            let milliseconds = cost::decode_stage_ms(weight_bytes, read_gbps)?;
            let ttft = goal.prompt_tokens as f64 * (milliseconds - FIXED_OVERHEAD_MS) / 8.0;
            let decode = 1000.0 / milliseconds;
            (ttft.is_finite() && decode.is_finite()).then_some((device, milliseconds, ttft, decode))
        })
        .min_by(|(a, a_ms, _, _), (b, b_ms, _, _)| {
            a_ms.total_cmp(b_ms).then_with(|| a.id.cmp(&b.id))
        })?;

    Some(Plan {
        mode: Mode::Single,
        replicas: vec![vec![Stage {
            device: device.id.clone(),
            layer_lo: 0,
            layer_hi: model.layers,
            holds_embed: true,
            holds_head: true,
            weight_bytes,
            kv_bytes: kv,
            ms_per_token,
        }]],
        predicted: Predicted {
            fits: true,
            ttft_ms,
            decode_tok_s_single: decode_tok_s,
            decode_tok_s_aggregate: decode_tok_s,
            bottleneck: device.id.clone(),
        },
        warnings: Vec::new(),
    })
}

pub fn missing_bytes(model: &ModelDescriptor, devices: &[PlanDevice], goal: &Goal) -> u64 {
    let kv = cost::kv_bytes(model, goal, model.layers);
    let required = total_weight_bytes(model)
        .saturating_add(kv)
        .saturating_add(WORKSPACE_BYTES.saturating_mul(devices.len() as u64));
    let available = devices.iter().fold(0_u64, |total, device| {
        total.saturating_add(safe_budget(device.budget_bytes))
    });
    required.saturating_sub(available)
}

fn total_weight_bytes(model: &ModelDescriptor) -> u64 {
    model
        .layer_bytes
        .iter()
        .fold(0_u64, |total, bytes| total.saturating_add(*bytes))
        .saturating_add(model.embed_bytes)
        .saturating_add(model.head_bytes)
}

fn safe_budget(budget_bytes: u64) -> u64 {
    budget_bytes / 10 * 9 + (budget_bytes % 10) * 9 / 10
}

#[cfg(test)]
mod tests {
    use super::{best_single, missing_bytes};
    use crate::cost::WORKSPACE_BYTES;
    use crate::model::{
        DeviceKind, Goal, ModelDescriptor, Objective, PlanDevice, Sensitivity, Trust,
    };
    use crate::plan::Mode;

    const GIB: u64 = 1 << 30;

    fn model(weight_bytes: u64) -> ModelDescriptor {
        ModelDescriptor {
            name: "test".into(),
            layers: 4,
            layer_bytes: vec![weight_bytes / 4; 4],
            embed_bytes: 0,
            head_bytes: 0,
            kv_bytes_per_token: 1 << 20,
            activation_bytes_per_token: 0,
            max_context: 4096,
        }
    }

    fn device(id: &str, budget_gib: u64, read_gbps: Option<f64>) -> PlanDevice {
        PlanDevice {
            id: id.into(),
            host: id.into(),
            kind: DeviceKind::Gpu,
            budget_bytes: budget_gib * GIB,
            read_gbps,
            trust: Trust::Own,
        }
    }

    fn goal(concurrency: u32) -> Goal {
        Goal {
            objective: Objective::Latency,
            concurrency,
            context_tokens: 1024,
            prompt_tokens: 128,
            sensitivity: Sensitivity::Private,
        }
    }

    #[test]
    fn best_single_picks_the_fastest_device_that_fits() {
        let devices = vec![
            device("slow", 20, Some(100.0)),
            device("fast", 20, Some(400.0)),
        ];
        let plan = best_single(&model(6 * GIB), &devices, &goal(1)).unwrap();
        assert!(matches!(plan.mode, Mode::Single));
        assert_eq!(plan.replicas.len(), 1);
        assert_eq!(plan.replicas[0].len(), 1);
        assert_eq!(plan.replicas[0][0].device, "fast");
        assert_eq!(plan.predicted.bottleneck, "fast");
        assert!(plan.predicted.fits);
    }

    #[test]
    fn a_faster_device_that_does_not_fit_is_skipped() {
        let devices = vec![
            device("slow", 20, Some(100.0)),
            device("fast", 6, Some(400.0)),
        ];
        let plan = best_single(&model(6 * GIB), &devices, &goal(1)).unwrap();
        assert_eq!(plan.replicas[0][0].device, "slow");
    }

    #[test]
    fn unknown_speed_devices_are_never_chosen() {
        let devices = vec![device("unknown", 20, None)];
        assert!(best_single(&model(6 * GIB), &devices, &goal(1)).is_none());
        let devices = vec![
            device("unknown", 20, None),
            device("known", 20, Some(100.0)),
        ];
        let plan = best_single(&model(6 * GIB), &devices, &goal(1)).unwrap();
        assert_eq!(plan.replicas[0][0].device, "known");
    }

    #[test]
    fn missing_bytes_is_the_exact_shortfall() {
        let model = model(100 * GIB);
        let devices = vec![device("a", 30, Some(100.0)), device("b", 30, Some(100.0))];
        let kv = 1024_u64 * (1 << 20);
        let expected = 100 * GIB + 2 * WORKSPACE_BYTES + kv - 54 * GIB;
        assert_eq!(missing_bytes(&model, &devices, &goal(1)), expected);
    }

    #[test]
    fn missing_bytes_is_zero_when_everything_fits_across_devices() {
        let model = model(40 * GIB);
        let devices = vec![device("a", 30, Some(100.0)), device("b", 30, Some(100.0))];
        assert_eq!(missing_bytes(&model, &devices, &goal(1)), 0);
    }

    #[test]
    fn kv_budget_grows_with_concurrency_and_can_flip_fits_to_false() {
        let model = model(GIB);
        let devices = vec![device("a", 3, Some(100.0))];
        assert!(best_single(&model, &devices, &goal(1)).is_some());
        assert!(best_single(&model, &devices, &goal(2)).is_none());
        assert!(missing_bytes(&model, &devices, &goal(2)) > 0);
    }
}
