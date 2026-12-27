use cet_plan::calibrate::Calibration;
use cet_plan::cost::{WORKSPACE_BYTES, kv_bytes};
use cet_plan::model::{
    DeviceKind, Goal, ModelDescriptor, Objective, PlanDevice, PlanLink, Sensitivity, Trust,
};
use cet_plan::plan::{Mode, Suggestion, Verdict};
use cet_plan::search::plan;
use std::time::{Duration, Instant};

const GIB: u64 = 1 << 30;

fn big_model() -> ModelDescriptor {
    ModelDescriptor {
        name: "big".into(),
        layers: 80,
        layer_bytes: vec![GIB / 2; 80],
        embed_bytes: GIB,
        head_bytes: GIB,
        kv_bytes_per_token: 327680,
        activation_bytes_per_token: 16 * 1024,
        max_context: 8192,
    }
}

fn mid_model() -> ModelDescriptor {
    ModelDescriptor {
        name: "mid".into(),
        layers: 8,
        layer_bytes: vec![GIB; 8],
        embed_bytes: 0,
        head_bytes: 0,
        kv_bytes_per_token: 327680,
        activation_bytes_per_token: 16 * 1024,
        max_context: 8192,
    }
}

fn device(id: &str, kind: DeviceKind, budget_gib: u64, read_gbps: f64) -> PlanDevice {
    PlanDevice {
        id: id.into(),
        host: id.into(),
        kind,
        budget_bytes: budget_gib * GIB,
        read_gbps: Some(read_gbps),
        trust: Trust::Own,
    }
}

fn devices() -> Vec<PlanDevice> {
    vec![
        device("desk", DeviceKind::Gpu, 24, 400.0),
        device("air", DeviceKind::Gpu, 24, 100.0),
        device("nas", DeviceKind::Cpu, 16, 20.0),
        device("pi", DeviceKind::Cpu, 4, 8.0),
    ]
}

fn links() -> Vec<PlanLink> {
    vec![
        link("desk", "air", 0.5, 10.0, false),
        link("desk", "nas", 1.0, 1.0, false),
        link("air", "nas", 60.0, 0.2, true),
        link("pi", "desk", 8.0, 0.1, false),
        link("pi", "air", 8.0, 0.1, false),
        link("pi", "nas", 8.0, 0.1, false),
    ]
}

fn link(a: &str, b: &str, rtt_ms: f64, gbps: f64, relayed: bool) -> PlanLink {
    PlanLink {
        a: a.into(),
        b: b.into(),
        rtt_ms,
        gbps,
        relayed,
    }
}

fn goal(objective: Objective) -> Goal {
    Goal {
        objective,
        concurrency: 1,
        context_tokens: 2048,
        prompt_tokens: 256,
        sensitivity: Sensitivity::Private,
    }
}

fn plan_for(
    model: &ModelDescriptor,
    devices: &[PlanDevice],
    objective: Objective,
) -> cet_plan::plan::PlanSet {
    plan(
        model,
        devices,
        &links(),
        &goal(objective),
        &Calibration::default(),
    )
    .unwrap()
}

fn best_speed(result: &cet_plan::plan::PlanSet) -> f64 {
    result
        .baseline
        .iter()
        .chain(&result.alternatives)
        .map(|plan| plan.predicted.decode_tok_s_aggregate)
        .fold(0.0, f64::max)
}

#[test]
fn the_mid_model_fits_on_desk_alone_and_the_baseline_is_always_reported() {
    let result = plan_for(&mid_model(), &devices()[..1], Objective::Latency);
    let baseline = result.baseline.unwrap();
    assert!(matches!(baseline.mode, Mode::Single));
    assert_eq!(baseline.replicas[0][0].device, "desk");
}

#[test]
fn the_big_model_needs_a_pipeline_and_never_crosses_the_slow_relay_when_it_can_avoid_it() {
    let result = plan_for(&big_model(), &devices(), Objective::Latency);
    assert!(result.baseline.is_none());
    let best = &result.alternatives[0];
    assert!(matches!(best.mode, Mode::Pipeline));
    let used: Vec<_> = best.replicas[0]
        .iter()
        .map(|stage| stage.device.as_str())
        .collect();
    assert!(used.contains(&"desk"));
    assert!(used.contains(&"air"));
    assert!(!used.contains(&"nas"));
}

#[test]
fn adding_a_device_never_makes_the_predicted_best_decode_speed_worse() {
    let all = devices();
    for objective in [Objective::Latency, Objective::Throughput] {
        for mask in 1..16_u32 {
            let subset: Vec<_> = all
                .iter()
                .enumerate()
                .filter(|(index, _)| mask & (1 << index) != 0)
                .map(|(_, device)| device.clone())
                .collect();
            let before = plan_for(&big_model(), &subset, objective);
            let before_baseline = before
                .baseline
                .as_ref()
                .map_or(0.0, |plan| plan.predicted.decode_tok_s_aggregate);
            let before_best = best_speed(&before);
            for (index, device) in all.iter().enumerate() {
                if mask & (1 << index) != 0 {
                    continue;
                }
                let mut added = subset.clone();
                added.push(device.clone());
                let after = plan_for(&big_model(), &added, objective);
                let after_baseline = after
                    .baseline
                    .as_ref()
                    .map_or(0.0, |plan| plan.predicted.decode_tok_s_aggregate);
                assert!(
                    after_baseline + 1e-9 >= before_baseline,
                    "baseline regressed from mask {mask:b} by adding {}",
                    device.id
                );
                assert!(
                    best_speed(&after) + 1e-9 >= before_best,
                    "best speed regressed from mask {mask:b} by adding {}: {before_best} -> {}",
                    device.id,
                    best_speed(&after)
                );
            }
        }
    }
}

#[test]
fn identical_inputs_serialize_to_identical_bytes() {
    let first = plan_for(&big_model(), &devices(), Objective::Latency);
    let second = plan_for(&big_model(), &devices(), Objective::Latency);
    assert_eq!(
        serde_json::to_string(&first).unwrap(),
        serde_json::to_string(&second).unwrap()
    );
}

#[test]
fn no_prediction_field_is_ever_nan_or_infinite() {
    let all = devices();
    for objective in [Objective::Latency, Objective::Throughput] {
        for mask in 1..16_u32 {
            let subset: Vec<_> = all
                .iter()
                .enumerate()
                .filter(|(index, _)| mask & (1 << index) != 0)
                .map(|(_, device)| device.clone())
                .collect();
            let result = plan_for(&mid_model(), &subset, objective);
            for plan in result.baseline.iter().chain(&result.alternatives) {
                let value = serde_json::to_value(&plan.predicted).unwrap();
                for (field, value) in value.as_object().unwrap() {
                    if matches!(
                        field.as_str(),
                        "ttft_ms" | "decode_tok_s_single" | "decode_tok_s_aggregate"
                    ) {
                        assert!(value.is_number(), "{field} is not a finite number: {value}");
                    }
                }
                for stage in plan.replicas.iter().flatten() {
                    assert!(stage.ms_per_token.is_finite());
                }
            }
        }
    }
}

#[test]
fn a_throughput_goal_on_a_model_that_fits_reports_not_worth_with_numbers() {
    let selected = vec![devices()[0].clone(), devices()[3].clone()];
    let result = plan_for(&mid_model(), &selected, Objective::Throughput);
    let Verdict::NotWorth { reason } = result.verdict else {
        panic!("expected NotWorth");
    };
    assert!(reason.contains("token/s"));
    assert!(reason.chars().any(|character| character.is_ascii_digit()));
}

#[test]
fn confidential_goal_only_uses_own_devices() {
    let mut selected = devices();
    selected[1].trust = Trust::Trusted;
    selected[2].trust = Trust::Tenant;
    let mut goal = goal(Objective::Latency);
    goal.sensitivity = Sensitivity::Confidential;
    let result = plan(
        &big_model(),
        &selected,
        &links(),
        &goal,
        &Calibration::default(),
    )
    .unwrap();
    for stage in result
        .alternatives
        .iter()
        .flat_map(|plan| &plan.replicas)
        .flatten()
    {
        let device = selected
            .iter()
            .find(|device| device.id == stage.device)
            .unwrap();
        assert_eq!(device.trust, Trust::Own);
    }
    assert!(
        result
            .excluded
            .iter()
            .any(|warning| warning.device.as_deref() == Some("air"))
    );
    assert!(
        result
            .excluded
            .iter()
            .any(|warning| warning.device.as_deref() == Some("nas"))
    );
}

#[test]
fn sixteen_devices_plan_within_two_seconds() {
    let selected: Vec<_> = (0..16)
        .map(|index| {
            device(
                &format!("device-{index:02}"),
                DeviceKind::Gpu,
                24,
                100.0 + index as f64,
            )
        })
        .collect();
    let started = Instant::now();
    plan_for(&big_model(), &selected, Objective::Latency);
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn does_not_fit_reports_the_gap_and_add_device_suggestion() {
    let selected = vec![devices()[3].clone()];
    let model = big_model();
    let result = plan_for(&model, &selected, Objective::Latency);
    let budget = 4 * GIB;
    let safe_budget = budget / 10 * 9 + (budget % 10) * 9 / 10;
    let expected =
        42 * GIB + kv_bytes(&model, &goal(Objective::Latency), model.layers) + WORKSPACE_BYTES
            - safe_budget;
    let Verdict::DoesNotFit {
        missing_bytes,
        suggestions,
    } = result.verdict
    else {
        panic!("expected DoesNotFit");
    };
    assert_eq!(missing_bytes, expected);
    assert!(suggestions.contains(&Suggestion::AddDevice));
}
