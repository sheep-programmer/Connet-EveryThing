use crate::cost;
use crate::model::{Goal, ModelDescriptor, PlanDevice};
use crate::plan::Stage;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PartitionObjective {
    MinBottleneck,
    MinLatency,
}

#[derive(Debug, Clone, Copy)]
struct Entry {
    cost: f64,
    previous: usize,
}

pub fn partition(
    model: &ModelDescriptor,
    order: &[&PlanDevice],
    hop_ms_between: &[f64],
    goal: &Goal,
    objective: PartitionObjective,
) -> Option<Vec<Stage>> {
    let devices = order.len();
    let layers = model.layers as usize;
    if devices == 0 || devices > layers || hop_ms_between.len() != devices {
        return None;
    }

    let mut prefix = Vec::with_capacity(layers + 1);
    prefix.push(0_u128);
    for bytes in &model.layer_bytes {
        let next = prefix.last().copied().unwrap() + u128::from(*bytes);
        prefix.push(next);
    }

    let width = layers + 1;
    let mut dp = vec![None; (devices + 1) * width];
    dp[0] = Some(Entry {
        cost: 0.0,
        previous: 0,
    });

    for (device_index, device) in order.iter().enumerate() {
        let depth = device_index + 1;
        let max_end = layers - (devices - depth);
        for end in depth..=max_end {
            for start in (depth - 1)..end {
                let Some(previous) = dp[(depth - 1) * width + start] else {
                    continue;
                };
                let weight_bytes = prefix[end] - prefix[start];
                let extra = if device_index == 0 {
                    model.embed_bytes
                } else {
                    0
                }
                .saturating_add(if depth == devices {
                    model.head_bytes
                } else {
                    0
                });
                let kv = cost::kv_bytes(model, goal, (end - start) as u32);
                let required = weight_bytes
                    + u128::from(extra)
                    + u128::from(kv)
                    + u128::from(cost::WORKSPACE_BYTES);
                let safe_budget =
                    u128::from(device.budget_bytes / 10 * 9 + (device.budget_bytes % 10) * 9 / 10);
                if required > safe_budget {
                    continue;
                }
                let timed_bytes = u64::try_from(weight_bytes + u128::from(extra))
                    .expect("a fitted stage must fit in u64");
                let Some(stage_ms) = device
                    .read_gbps
                    .and_then(|speed| cost::decode_stage_ms(timed_bytes, speed))
                else {
                    continue;
                };
                let candidate = match objective {
                    PartitionObjective::MinBottleneck => previous.cost.max(stage_ms),
                    PartitionObjective::MinLatency => previous.cost + stage_ms,
                };
                if !candidate.is_finite() {
                    continue;
                }
                let index = depth * width + end;
                let replace = dp[index].is_none_or(|current| {
                    candidate.total_cmp(&current.cost) == std::cmp::Ordering::Less
                });
                if replace {
                    dp[index] = Some(Entry {
                        cost: candidate,
                        previous: start,
                    });
                }
            }
        }
    }

    dp[devices * width + layers]?;
    let mut cuts = vec![0_usize; devices + 1];
    cuts[devices] = layers;
    for depth in (1..=devices).rev() {
        cuts[depth - 1] = dp[depth * width + cuts[depth]]?.previous;
    }

    Some(
        (0..devices)
            .map(|device_index| {
                let lo = cuts[device_index];
                let hi = cuts[device_index + 1];
                let holds_embed = device_index == 0;
                let holds_head = device_index + 1 == devices;
                let weight_bytes = prefix[hi] - prefix[lo];
                let timed_bytes = u64::try_from(
                    weight_bytes
                        + u128::from(if holds_embed { model.embed_bytes } else { 0 })
                        + u128::from(if holds_head { model.head_bytes } else { 0 }),
                )
                .expect("a fitted stage must fit in u64");
                Stage {
                    device: order[device_index].id.clone(),
                    layer_lo: lo as u32,
                    layer_hi: hi as u32,
                    holds_embed,
                    holds_head,
                    weight_bytes: timed_bytes,
                    kv_bytes: cost::kv_bytes(model, goal, (hi - lo) as u32),
                    ms_per_token: cost::decode_stage_ms(
                        timed_bytes,
                        order[device_index].read_gbps.unwrap(),
                    )
                    .unwrap(),
                }
            })
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::{PartitionObjective, partition};
    use crate::model::{
        DeviceKind, Goal, ModelDescriptor, Objective, PlanDevice, Sensitivity, Trust,
    };

    const GIB: u64 = 1 << 30;

    fn model(layers: u32) -> ModelDescriptor {
        ModelDescriptor {
            name: "test".into(),
            layers,
            layer_bytes: vec![GIB; layers as usize],
            embed_bytes: 0,
            head_bytes: 0,
            kv_bytes_per_token: 0,
            activation_bytes_per_token: 0,
            max_context: 4096,
        }
    }

    fn device(id: &str, budget_gib: u64, read_gbps: f64) -> PlanDevice {
        PlanDevice {
            id: id.into(),
            host: id.into(),
            kind: DeviceKind::Gpu,
            budget_bytes: budget_gib * GIB,
            read_gbps: Some(read_gbps),
            trust: Trust::Own,
        }
    }

    fn goal() -> Goal {
        Goal {
            objective: Objective::Latency,
            concurrency: 1,
            context_tokens: 1024,
            prompt_tokens: 128,
            sensitivity: Sensitivity::Private,
        }
    }

    fn split(
        model: &ModelDescriptor,
        devices: &[PlanDevice],
        objective: PartitionObjective,
    ) -> Option<Vec<crate::plan::Stage>> {
        let order: Vec<_> = devices.iter().collect();
        partition(model, &order, &vec![0.0; devices.len()], &goal(), objective)
    }

    #[test]
    fn two_equal_devices_split_evenly() {
        let devices = vec![device("a", 20, 100.0), device("b", 20, 100.0)];
        let stages = split(&model(8), &devices, PartitionObjective::MinBottleneck).unwrap();
        assert_eq!((stages[0].layer_lo, stages[0].layer_hi), (0, 4));
        assert_eq!((stages[1].layer_lo, stages[1].layer_hi), (4, 8));
    }

    #[test]
    fn a_faster_device_gets_more_layers_under_min_bottleneck() {
        let devices = vec![device("a", 20, 100.0), device("b", 20, 300.0)];
        let stages = split(&model(8), &devices, PartitionObjective::MinBottleneck).unwrap();
        assert_eq!(stages[0].layer_hi - stages[0].layer_lo, 2);
        assert_eq!(stages[1].layer_hi - stages[1].layer_lo, 6);
    }

    #[test]
    fn memory_constraint_forces_an_uneven_split() {
        let devices = vec![device("small", 3, 100.0), device("large", 20, 100.0)];
        let stages = split(&model(8), &devices, PartitionObjective::MinBottleneck).unwrap();
        assert_eq!(stages[0].layer_hi, 2);
        assert_eq!(stages[1].layer_hi, 8);
    }

    #[test]
    fn no_feasible_partition_returns_none() {
        let devices = vec![device("a", 1, 100.0), device("b", 1, 100.0)];
        assert!(split(&model(8), &devices, PartitionObjective::MinBottleneck).is_none());
    }

    #[test]
    fn embed_and_head_bytes_are_charged_to_the_first_and_last_stage() {
        let mut model = model(8);
        model.embed_bytes = 4 * GIB;
        let devices = vec![device("small", 6, 100.0), device("large", 30, 100.0)];
        let stages = split(&model, &devices, PartitionObjective::MinBottleneck).unwrap();
        assert_eq!(stages[0].layer_hi, 1);
        assert!(stages[0].holds_embed);
        assert!(!stages[0].holds_head);
        assert!(!stages[1].holds_embed);
        assert!(stages[1].holds_head);
        assert_eq!(stages[0].weight_bytes, 5 * GIB);
    }

    #[test]
    fn every_device_gets_at_least_one_layer() {
        let devices = vec![
            device("a", 20, 100.0),
            device("b", 20, 200.0),
            device("c", 20, 300.0),
        ];
        let stages = split(&model(8), &devices, PartitionObjective::MinBottleneck).unwrap();
        assert_eq!(stages.len(), 3);
        assert!(stages.iter().all(|stage| stage.layer_hi > stage.layer_lo));
        assert_eq!(stages.first().unwrap().layer_lo, 0);
        assert_eq!(stages.last().unwrap().layer_hi, 8);
        assert!(
            stages
                .windows(2)
                .all(|pair| pair[0].layer_hi == pair[1].layer_lo)
        );
    }

    #[test]
    fn saturated_layer_totals_never_make_an_oversized_interval_fit() {
        let model = ModelDescriptor {
            name: "huge".into(),
            layers: 4,
            layer_bytes: vec![u64::MAX / 2, u64::MAX / 2, u64::MAX / 2, u64::MAX],
            embed_bytes: 0,
            head_bytes: 0,
            kv_bytes_per_token: 0,
            activation_bytes_per_token: 0,
            max_context: 4096,
        };
        let mut devices = vec![
            device("large-a", 20, 100.0),
            device("large-b", 20, 100.0),
            device("large-c", 20, 100.0),
            device("small", 1, 100.0),
        ];
        for large in &mut devices[..3] {
            large.budget_bytes = u64::MAX;
        }
        assert!(split(&model, &devices, PartitionObjective::MinLatency).is_none());
    }

    #[test]
    fn deterministic_on_ties() {
        let model = model(8);
        let devices = vec![device("a", 20, 100.0), device("b", 20, 100.0)];
        let first = split(&model, &devices, PartitionObjective::MinBottleneck);
        let second = split(&model, &devices, PartitionObjective::MinBottleneck);
        assert_eq!(first, second);
    }

    #[test]
    fn min_latency_prefers_the_faster_device_even_if_it_unbalances_the_stages() {
        let devices = vec![device("a", 20, 100.0), device("b", 20, 300.0)];
        let stages = split(&model(8), &devices, PartitionObjective::MinLatency).unwrap();
        assert_eq!(stages[0].layer_hi, 1);
        assert_eq!(stages[1].layer_lo, 1);
    }
}
