use crate::baseline::{best_single, missing_bytes};
use crate::calibrate::Calibration;
use crate::cost::{self, FIXED_OVERHEAD_MS, WORKSPACE_BYTES};
use crate::model::{Goal, ModelDescriptor, Objective, PlanDevice, PlanError, PlanLink, validate};
use crate::pipeline::{PartitionObjective, partition};
use crate::plan::{
    Mode, Plan, PlanSet, Predicted, Stage, Suggestion, Verdict, Warning, WarningKind,
};
use crate::trust::filter_by_trust;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

const MAX_EVALUATIONS: usize = 2000;
const MAX_PARTITION_WORK: usize = 8_000_000;

pub fn plan(
    model: &ModelDescriptor,
    devices: &[PlanDevice],
    links: &[PlanLink],
    goal: &Goal,
    calibration: &Calibration,
) -> Result<PlanSet, PlanError> {
    validate(model, devices, links, goal)?;
    let (trusted, mut excluded) = filter_by_trust(devices, goal.sensitivity);
    let mut eligible = Vec::new();
    for device in &trusted {
        if device.read_gbps.is_none() {
            excluded.push(Warning {
                kind: WarningKind::UnknownSpeed,
                device: Some(device.id.clone()),
                text: format!("{} 被排除：尚未测得读带宽", device.id),
            });
            continue;
        }
        let mut calibrated = device.clone();
        calibrated.read_gbps = calibrated
            .read_gbps
            .map(|speed| speed * calibration.read_scale(&device.id));
        let min_layer = model.layer_bytes.iter().copied().min().unwrap_or(0);
        let min_required = cost::stage_required_bytes(min_layer, 0, cost::kv_bytes(model, goal, 1));
        if !cost::fits(min_required, calibrated.budget_bytes) {
            excluded.push(Warning {
                kind: WarningKind::Excluded,
                device: Some(device.id.clone()),
                text: format!("{} 被排除：无法容纳最小单层及工作区", device.id),
            });
            continue;
        }
        eligible.push(calibrated);
    }
    let calibrated_links: Vec<_> = links
        .iter()
        .map(|link| {
            let mut calibrated = link.clone();
            let a_host = devices
                .iter()
                .find(|device| device.id == link.a)
                .map_or(link.a.as_str(), |device| device.host.as_str());
            let b_host = devices
                .iter()
                .find(|device| device.id == link.b)
                .map_or(link.b.as_str(), |device| device.host.as_str());
            calibrated.rtt_ms *= calibration.rtt_scale(a_host, b_host);
            calibrated
        })
        .collect();

    let baseline = best_single(model, &eligible, goal);
    let mut candidates = Vec::new();
    let mut candidate_signatures = HashSet::new();
    let mut fitting_singles = Vec::new();
    for device in &eligible {
        if let Some(single) = best_single(model, std::slice::from_ref(device), goal) {
            push_candidate(&mut candidates, &mut candidate_signatures, single.clone());
            fitting_singles.push(single);
        }
    }
    if fitting_singles.len() >= 2 {
        let replicas = replica_plan(&fitting_singles, &eligible);
        push_candidate(&mut candidates, &mut candidate_signatures, replicas);
    }

    let orders = candidate_orders(&eligible, &calibrated_links);
    let mut evaluations = 0;
    let mut partition_work = 0_usize;
    'orders: for order in orders {
        if order.len() < 2 || order.len() > model.layers as usize {
            continue;
        }
        let order_devices: Vec<_> = order.iter().map(|index| &eligible[*index]).collect();
        let Some(hops) = hops_between(model, &order_devices, &calibrated_links) else {
            continue;
        };
        let order_work = order
            .len()
            .saturating_mul((model.layers as usize).saturating_pow(2));
        for objective in [
            PartitionObjective::MinBottleneck,
            PartitionObjective::MinLatency,
        ] {
            if evaluations >= MAX_EVALUATIONS
                || partition_work.saturating_add(order_work) > MAX_PARTITION_WORK
            {
                break 'orders;
            }
            evaluations += 1;
            partition_work += order_work;
            let Some(stages) = partition(model, &order_devices, &hops, goal, objective) else {
                continue;
            };
            let pipeline = pipeline_plan(goal, stages, &hops, &order_devices, &calibrated_links);
            push_candidate(&mut candidates, &mut candidate_signatures, pipeline);
        }
    }

    let best_latency = candidates.iter().reduce(|best, candidate| {
        let tolerance = best.predicted.ttft_ms.abs().max(1.0) * 1e-9;
        if candidate.predicted.ttft_ms + tolerance < best.predicted.ttft_ms {
            candidate
        } else {
            best
        }
    });
    let best_throughput = candidates.iter().max_by(|a, b| {
        a.predicted
            .decode_tok_s_aggregate
            .total_cmp(&b.predicted.decode_tok_s_aggregate)
            .then_with(|| plan_signature(b).cmp(&plan_signature(a)))
    });
    let fewest = candidates.iter().reduce(|best, candidate| {
        let candidate_count = device_count(candidate);
        let best_count = device_count(best);
        let tolerance = best.predicted.ttft_ms.abs().max(1.0) * 1e-9;
        if candidate_count < best_count
            || (candidate_count == best_count
                && candidate.predicted.ttft_ms + tolerance < best.predicted.ttft_ms)
        {
            candidate
        } else {
            best
        }
    });

    let verdict = match (&baseline, goal.objective) {
        (Some(_), Objective::Latency) => Verdict::Worth,
        (Some(base), Objective::Throughput) => {
            let best = best_throughput.unwrap_or(base);
            let base_speed = base.predicted.decode_tok_s_aggregate;
            let best_speed = best.predicted.decode_tok_s_aggregate;
            if best_speed < base_speed * 1.15 {
                Verdict::NotWorth {
                    reason: format!(
                        "单台 {} 预测 {:.1} token/s；候选方案预测 {:.1} token/s；吞吐提升不足 15%",
                        base.predicted.bottleneck, base_speed, best_speed
                    ),
                }
            } else {
                Verdict::Worth
            }
        }
        (None, _) if fewest.is_some() => Verdict::Worth,
        (None, _) => {
            let missing = missing_bytes(model, &trusted, goal);
            let mut suggestions = vec![Suggestion::AddDevice];
            if goal.context_tokens > 0 {
                let mut shorter = goal.clone();
                shorter.context_tokens /= 2;
                shorter.prompt_tokens = shorter.prompt_tokens.min(shorter.context_tokens);
                if missing_bytes(model, &trusted, &shorter) == 0 {
                    suggestions.push(Suggestion::ShorterContext);
                }
            }
            Verdict::DoesNotFit {
                missing_bytes: missing,
                suggestions,
            }
        }
    };

    let preferred = match (&baseline, goal.objective) {
        (None, _) => fewest,
        (Some(_), Objective::Throughput) => best_throughput,
        (Some(_), Objective::Latency) => best_latency,
    };
    let mut alternatives = Vec::new();
    let mut alternative_signatures = HashSet::new();
    for candidate in [preferred, best_latency, best_throughput, fewest]
        .into_iter()
        .flatten()
    {
        if alternatives.len() == 3 {
            break;
        }
        push_candidate(
            &mut alternatives,
            &mut alternative_signatures,
            candidate.clone(),
        );
    }

    Ok(PlanSet {
        baseline,
        alternatives,
        verdict,
        excluded,
        confidence: calibration.confidence(),
    })
}

/// 一段手动分段的评估结果：内存是否放得下、预计每 token 耗时，以及该段设备的预算。
///
/// 设备顺序就是阶段顺序；`layer_lo..layer_hi` 与传入的 `cuts` 完全一致，不做重排。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StageEvaluation {
    pub device: String,
    pub layer_lo: u32,
    pub layer_hi: u32,
    pub holds_embed: bool,
    pub holds_head: bool,
    pub weight_bytes: u64,
    pub kv_bytes: u64,
    pub required_bytes: u64,
    pub budget_bytes: u64,
    pub ms_per_token: Option<f64>,
    pub fits: bool,
}

/// 固定分段的完整评估。`plan` 仅在每段都放得下、速度已知且链路齐全时给出。
#[derive(Debug, Clone, PartialEq)]
pub struct SplitEvaluation {
    pub stages: Vec<StageEvaluation>,
    pub plan: Option<Plan>,
    pub missing_bytes: u64,
}

/// 评估用户手动确定的分段边界。不搜索、不排序、不丢设备。
///
/// 与 `plan` 使用同一套代价公式和校准，因此同一组设备与 `cuts` 得到同一份预测；
/// 越权设备（敏感级别不允许）直接拒绝，避免界面承诺一个启动时会被排除的方案。
pub fn evaluate_split(
    model: &ModelDescriptor,
    devices: &[PlanDevice],
    links: &[PlanLink],
    goal: &Goal,
    cuts: &[u32],
    calibration: &Calibration,
) -> Result<SplitEvaluation, PlanError> {
    validate(model, devices, links, goal)?;
    validate_cuts(model, devices, cuts)?;
    for device in devices {
        if !device.trust.allows(goal.sensitivity) {
            return Err(PlanError::InvalidInput(format!(
                "device {} is not allowed for {:?} requests",
                device.id, goal.sensitivity
            )));
        }
    }

    let (calibrated, calibrated_links) = calibrated_inputs(devices, links, calibration);

    let mut prefix = Vec::with_capacity(model.layer_bytes.len() + 1);
    prefix.push(0_u128);
    for bytes in &model.layer_bytes {
        let next = prefix.last().copied().unwrap() + u128::from(*bytes);
        prefix.push(next);
    }

    let mut stages = Vec::with_capacity(devices.len());
    let mut shortfall = 0_u128;
    for (index, device) in calibrated.iter().enumerate() {
        let lo = cuts[index] as usize;
        let hi = cuts[index + 1] as usize;
        let holds_embed = index == 0;
        let holds_head = index + 1 == devices.len();
        let layer_bytes = prefix[hi] - prefix[lo];
        let extra = u128::from(if holds_embed { model.embed_bytes } else { 0 })
            + u128::from(if holds_head { model.head_bytes } else { 0 });
        let timed = layer_bytes + extra;
        let kv = cost::kv_bytes(model, goal, (hi - lo) as u32);
        let required = timed + u128::from(kv) + u128::from(WORKSPACE_BYTES);
        let safe_budget =
            u128::from(device.budget_bytes / 10 * 9 + (device.budget_bytes % 10) * 9 / 10);
        let fits = required <= safe_budget;
        if !fits {
            shortfall += required - safe_budget;
        }
        let ms_per_token = u64::try_from(timed).ok().and_then(|bytes| {
            device
                .read_gbps
                .and_then(|speed| cost::decode_stage_ms(bytes, speed))
        });
        stages.push(StageEvaluation {
            device: device.id.clone(),
            layer_lo: lo as u32,
            layer_hi: hi as u32,
            holds_embed,
            holds_head,
            weight_bytes: u64::try_from(timed).unwrap_or(u64::MAX),
            kv_bytes: kv,
            required_bytes: u64::try_from(required).unwrap_or(u64::MAX),
            budget_bytes: device.budget_bytes,
            ms_per_token,
            fits,
        });
    }

    let device_refs: Vec<&PlanDevice> = calibrated.iter().collect();
    let plan = if stages.iter().all(|stage| stage.fits)
        && stages.iter().all(|stage| stage.ms_per_token.is_some())
    {
        hops_between(model, &device_refs, &calibrated_links).map(|hops| {
            let planner_stages = stages
                .iter()
                .map(|stage| Stage {
                    device: stage.device.clone(),
                    layer_lo: stage.layer_lo,
                    layer_hi: stage.layer_hi,
                    holds_embed: stage.holds_embed,
                    holds_head: stage.holds_head,
                    weight_bytes: stage.weight_bytes,
                    kv_bytes: stage.kv_bytes,
                    ms_per_token: stage.ms_per_token.unwrap(),
                })
                .collect();
            pipeline_plan(goal, planner_stages, &hops, &device_refs, &calibrated_links)
        })
    } else {
        None
    };

    Ok(SplitEvaluation {
        stages,
        plan,
        missing_bytes: u64::try_from(shortfall).unwrap_or(u64::MAX),
    })
}

/// 为一组固定设备（保持给定顺序）选择分段边界，再按手动分段评估。
///
/// 能分段时与 `plan` 的同一目标函数一致；无法分段时退化为均分，
/// 让评估结果指出每个阶段具体缺多少字节，而不是只报一个失败。
pub fn auto_split(
    model: &ModelDescriptor,
    devices: &[PlanDevice],
    links: &[PlanLink],
    goal: &Goal,
    calibration: &Calibration,
) -> Result<SplitEvaluation, PlanError> {
    validate(model, devices, links, goal)?;
    if devices.len() > model.layers as usize {
        return Err(PlanError::InvalidInput(format!(
            "{} devices cannot each hold at least one of {} layers",
            devices.len(),
            model.layers
        )));
    }
    let (calibrated, calibrated_links) = calibrated_inputs(devices, links, calibration);
    let device_refs: Vec<&PlanDevice> = calibrated.iter().collect();
    let objective = match goal.objective {
        Objective::Latency => PartitionObjective::MinLatency,
        Objective::Throughput => PartitionObjective::MinBottleneck,
    };
    let cuts = hops_between(model, &device_refs, &calibrated_links)
        .and_then(|hops| partition(model, &device_refs, &hops, goal, objective))
        .map(|stages| {
            let mut cuts = Vec::with_capacity(stages.len() + 1);
            cuts.push(0);
            cuts.extend(stages.iter().map(|stage| stage.layer_hi));
            cuts
        })
        .unwrap_or_else(|| even_cuts(model.layers, devices.len()));
    evaluate_split(model, devices, links, goal, &cuts, calibration)
}

fn calibrated_inputs(
    devices: &[PlanDevice],
    links: &[PlanLink],
    calibration: &Calibration,
) -> (Vec<PlanDevice>, Vec<PlanLink>) {
    let calibrated = devices
        .iter()
        .map(|device| {
            let mut calibrated = device.clone();
            calibrated.read_gbps = calibrated
                .read_gbps
                .map(|speed| speed * calibration.read_scale(&device.id));
            calibrated
        })
        .collect();
    let calibrated_links = links
        .iter()
        .map(|link| {
            let a_host = devices
                .iter()
                .find(|device| device.id == link.a)
                .map_or(link.a.as_str(), |device| device.host.as_str());
            let b_host = devices
                .iter()
                .find(|device| device.id == link.b)
                .map_or(link.b.as_str(), |device| device.host.as_str());
            let mut calibrated = link.clone();
            calibrated.rtt_ms *= calibration.rtt_scale(a_host, b_host);
            calibrated
        })
        .collect();
    (calibrated, calibrated_links)
}

fn even_cuts(layers: u32, devices: usize) -> Vec<u32> {
    let devices = devices.max(1) as u32;
    let base = layers / devices;
    let extra = layers % devices;
    (0..devices)
        .map(|index| index * base + index.min(extra))
        .chain(std::iter::once(layers))
        .collect()
}

fn validate_cuts(
    model: &ModelDescriptor,
    devices: &[PlanDevice],
    cuts: &[u32],
) -> Result<(), PlanError> {
    if cuts.len() != devices.len() + 1 {
        return Err(PlanError::InvalidInput(format!(
            "cuts must contain one more entry than devices ({} vs {})",
            cuts.len(),
            devices.len() + 1
        )));
    }
    if cuts[0] != 0 || cuts[cuts.len() - 1] != model.layers {
        return Err(PlanError::InvalidInput(
            "cuts must start at layer 0 and end at the last layer".into(),
        ));
    }
    if cuts.windows(2).any(|pair| pair[1] <= pair[0]) {
        return Err(PlanError::InvalidInput(
            "cuts must be strictly increasing".into(),
        ));
    }
    Ok(())
}

fn replica_plan(singles: &[Plan], devices: &[PlanDevice]) -> Plan {
    let replicas: Vec<_> = singles
        .iter()
        .map(|plan| plan.replicas[0].clone())
        .collect();
    let aggregate = singles
        .iter()
        .map(|plan| plan.predicted.decode_tok_s_single)
        .sum();
    let single = singles
        .iter()
        .map(|plan| plan.predicted.decode_tok_s_single)
        .reduce(f64::min)
        .unwrap_or(0.0);
    let ttft_ms = singles
        .iter()
        .map(|plan| plan.predicted.ttft_ms)
        .reduce(f64::max)
        .unwrap_or(0.0);
    let bottleneck = singles
        .iter()
        .min_by(|a, b| {
            a.predicted
                .decode_tok_s_single
                .total_cmp(&b.predicted.decode_tok_s_single)
        })
        .map(|plan| plan.predicted.bottleneck.clone())
        .unwrap_or_default();
    let mut warnings = Vec::new();
    let device_refs: Vec<_> = devices.iter().collect();
    for stages in &replicas {
        add_tight_memory_warnings(&mut warnings, stages, &device_refs);
    }
    Plan {
        mode: Mode::Replicas {
            n: replicas.len() as u32,
        },
        replicas,
        predicted: Predicted {
            fits: true,
            ttft_ms,
            decode_tok_s_single: single,
            decode_tok_s_aggregate: aggregate,
            bottleneck,
        },
        warnings,
    }
}

fn pipeline_plan(
    goal: &Goal,
    stages: Vec<Stage>,
    hops: &[f64],
    devices: &[&PlanDevice],
    links: &[PlanLink],
) -> Plan {
    let stage_ms: Vec<_> = stages.iter().map(|stage| stage.ms_per_token).collect();
    let latency = cost::pipeline_latency_ms(&stage_ms, hops);
    let compute_ms: f64 = stage_ms
        .iter()
        .map(|milliseconds| (milliseconds - FIXED_OVERHEAD_MS).max(0.0))
        .sum();
    let ttft_ms = goal.prompt_tokens as f64 * compute_ms / 8.0 + hops.iter().sum::<f64>();
    let bottleneck = stages
        .iter()
        .max_by(|a, b| a.ms_per_token.total_cmp(&b.ms_per_token))
        .map(|stage| stage.device.clone())
        .unwrap_or_default();
    let mut warnings = Vec::new();
    add_tight_memory_warnings(&mut warnings, &stages, devices);
    add_link_warnings(&mut warnings, devices, links);
    Plan {
        mode: Mode::Pipeline,
        replicas: vec![stages],
        predicted: Predicted {
            fits: true,
            ttft_ms,
            decode_tok_s_single: 1000.0 / latency,
            decode_tok_s_aggregate: cost::pipeline_throughput_tok_s(
                goal.concurrency,
                latency,
                &stage_ms,
            ),
            bottleneck,
        },
        warnings,
    }
}

fn add_tight_memory_warnings(
    warnings: &mut Vec<Warning>,
    stages: &[Stage],
    devices: &[&PlanDevice],
) {
    for stage in stages {
        let Some(device) = devices.iter().find(|device| device.id == stage.device) else {
            continue;
        };
        let required = stage
            .weight_bytes
            .saturating_add(stage.kv_bytes)
            .saturating_add(WORKSPACE_BYTES);
        if (required as u128) * 100 > (device.budget_bytes as u128) * 85 {
            push_warning(
                warnings,
                Warning {
                    kind: WarningKind::TightMemory,
                    device: Some(device.id.clone()),
                    text: format!("{} 的内存占用超过预算的 85%", device.id),
                },
            );
        }
    }
}

fn add_link_warnings(warnings: &mut Vec<Warning>, devices: &[&PlanDevice], links: &[PlanLink]) {
    for index in 0..devices.len() {
        let a = devices[index];
        let b = devices[(index + 1) % devices.len()];
        let Some(link) = link_between(a, b, links) else {
            continue;
        };
        if link.relayed {
            push_warning(
                warnings,
                Warning {
                    kind: WarningKind::RelayedLink,
                    device: None,
                    text: format!(
                        "中继链路 {} ↔ {}：每跳增加约 {:.1} ms",
                        a.id,
                        b.id,
                        link.rtt_ms / 2.0
                    ),
                },
            );
        }
        if link.rtt_ms > 30.0 {
            push_warning(
                warnings,
                Warning {
                    kind: WarningKind::SlowLink,
                    device: None,
                    text: format!("链路 {} ↔ {} 的 RTT 为 {:.1} ms", a.id, b.id, link.rtt_ms),
                },
            );
        }
    }
}

fn push_warning(warnings: &mut Vec<Warning>, warning: Warning) {
    if !warnings
        .iter()
        .any(|existing| existing.kind == warning.kind && existing.text == warning.text)
    {
        warnings.push(warning);
    }
}

fn hops_between(
    model: &ModelDescriptor,
    devices: &[&PlanDevice],
    links: &[PlanLink],
) -> Option<Vec<f64>> {
    (0..devices.len())
        .map(|index| {
            let a = devices[index];
            let b = devices[(index + 1) % devices.len()];
            let milliseconds = if a.host == b.host {
                0.0
            } else {
                let link = link_between(a, b, links)?;
                cost::hop_ms(Some(link), model.activation_bytes_per_token)?
            };
            milliseconds.is_finite().then_some(milliseconds)
        })
        .collect()
}

fn link_between<'a>(a: &PlanDevice, b: &PlanDevice, links: &'a [PlanLink]) -> Option<&'a PlanLink> {
    links.iter().find(|link| {
        (link.a == a.id && link.b == b.id)
            || (link.a == b.id && link.b == a.id)
            || (link.a == a.host && link.b == b.host)
            || (link.a == b.host && link.b == a.host)
    })
}

fn candidate_orders(devices: &[PlanDevice], links: &[PlanLink]) -> Vec<Vec<usize>> {
    let mut orders = Vec::new();
    let mut seen = HashSet::new();
    let mut speed_order: Vec<_> = (0..devices.len()).collect();
    speed_order.sort_by(|a, b| {
        devices[*b]
            .read_gbps
            .unwrap()
            .total_cmp(&devices[*a].read_gbps.unwrap())
            .then_with(|| devices[*a].id.cmp(&devices[*b].id))
    });
    add_order(&mut orders, &mut seen, speed_order.clone());
    add_order(&mut orders, &mut seen, reversed(&speed_order));

    for seed in 0..devices.len() {
        let mut nearest = vec![seed];
        while nearest.len() < devices.len() {
            let next = (0..devices.len())
                .filter(|candidate| !nearest.contains(candidate))
                .min_by(|a, b| {
                    nearest_rtt(*a, &nearest, devices, links)
                        .total_cmp(&nearest_rtt(*b, &nearest, devices, links))
                        .then_with(|| devices[*a].id.cmp(&devices[*b].id))
                })
                .unwrap();
            nearest.push(next);
        }
        for size in 2..=devices.len() {
            let prefix = nearest[..size].to_vec();
            add_order(&mut orders, &mut seen, reversed(&prefix));
            add_order(&mut orders, &mut seen, prefix);
        }
    }

    for size in 2..=devices.len() {
        let mut combination = Vec::new();
        add_combinations(
            devices,
            size,
            0,
            &mut combination,
            &speed_order,
            &mut orders,
            &mut seen,
        );
        if orders.len() >= MAX_EVALUATIONS / 2 {
            break;
        }
    }
    orders.truncate(MAX_EVALUATIONS / 2);
    orders
}

fn nearest_rtt(
    candidate: usize,
    selected: &[usize],
    devices: &[PlanDevice],
    links: &[PlanLink],
) -> f64 {
    selected
        .iter()
        .filter_map(|index| link_between(&devices[candidate], &devices[*index], links))
        .map(|link| link.rtt_ms)
        .reduce(f64::min)
        .unwrap_or(f64::INFINITY)
}

fn add_combinations(
    devices: &[PlanDevice],
    size: usize,
    start: usize,
    current: &mut Vec<usize>,
    speed_order: &[usize],
    orders: &mut Vec<Vec<usize>>,
    seen: &mut HashSet<Vec<usize>>,
) {
    if orders.len() >= MAX_EVALUATIONS / 2 {
        return;
    }
    if current.len() == size {
        let mut ordered = current.clone();
        ordered.sort_by_key(|index| {
            speed_order
                .iter()
                .position(|candidate| candidate == index)
                .unwrap()
        });
        add_order(orders, seen, reversed(&ordered));
        add_order(orders, seen, ordered);
        return;
    }
    let remaining = size - current.len();
    for index in start..=devices.len() - remaining {
        current.push(index);
        add_combinations(devices, size, index + 1, current, speed_order, orders, seen);
        current.pop();
        if orders.len() >= MAX_EVALUATIONS / 2 {
            return;
        }
    }
}

fn add_order(orders: &mut Vec<Vec<usize>>, seen: &mut HashSet<Vec<usize>>, order: Vec<usize>) {
    if seen.insert(order.clone()) {
        orders.push(order);
    }
}

fn reversed(order: &[usize]) -> Vec<usize> {
    order.iter().rev().copied().collect()
}

fn push_candidate(candidates: &mut Vec<Plan>, signatures: &mut HashSet<String>, candidate: Plan) {
    let finite = candidate.predicted.ttft_ms.is_finite()
        && candidate.predicted.decode_tok_s_single.is_finite()
        && candidate.predicted.decode_tok_s_aggregate.is_finite()
        && candidate
            .replicas
            .iter()
            .flatten()
            .all(|stage| stage.ms_per_token.is_finite());
    if finite && signatures.insert(plan_signature(&candidate)) {
        candidates.push(candidate);
    }
}

fn plan_signature(plan: &Plan) -> String {
    let mut signature = format!("{:?}", plan.mode);
    for replica in &plan.replicas {
        signature.push('|');
        for stage in replica {
            signature.push_str(&format!(
                "{}:{}-{};",
                stage.device, stage.layer_lo, stage.layer_hi
            ));
        }
    }
    signature
}

fn device_count(plan: &Plan) -> usize {
    match plan.mode {
        Mode::Single => 1,
        Mode::Replicas { n } => n as usize,
        Mode::Pipeline => plan.replicas.first().map_or(0, Vec::len),
    }
}

#[cfg(test)]
mod tests {
    use super::{auto_split, evaluate_split, plan};
    use crate::calibrate::{Calibration, Confidence, Observation};
    use crate::model::{
        DeviceKind, Goal, ModelDescriptor, Objective, PlanDevice, PlanLink, Sensitivity, Trust,
    };
    use crate::plan::{Mode, Verdict, WarningKind};
    use std::time::{Duration, Instant};

    const GIB: u64 = 1 << 30;

    fn model(weight_gib: u64) -> ModelDescriptor {
        ModelDescriptor {
            name: "test".into(),
            layers: 8,
            layer_bytes: vec![weight_gib * GIB / 8; 8],
            embed_bytes: 0,
            head_bytes: 0,
            kv_bytes_per_token: 1 << 20,
            activation_bytes_per_token: 16 * 1024,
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

    fn goal(objective: Objective) -> Goal {
        Goal {
            objective,
            concurrency: 1,
            context_tokens: 1024,
            prompt_tokens: 128,
            sensitivity: Sensitivity::Private,
        }
    }

    fn link(rtt_ms: f64, relayed: bool) -> PlanLink {
        PlanLink {
            a: "a".into(),
            b: "b".into(),
            rtt_ms,
            gbps: 10.0,
            relayed,
        }
    }

    #[test]
    fn missing_cross_host_links_never_become_zero_cost_pipeline_hops() {
        let devices = vec![device("a", 30, 100.0), device("b", 30, 100.0)];
        let missing = plan(
            &model(40),
            &devices,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert!(matches!(missing.verdict, Verdict::DoesNotFit { .. }));

        let mut local = devices;
        local[1].host = local[0].host.clone();
        let same_host = plan(
            &model(40),
            &local,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(same_host.verdict, Verdict::Worth);
        assert!(matches!(same_host.alternatives[0].mode, Mode::Pipeline));
    }

    #[test]
    fn unusable_devices_cannot_hide_a_feasible_small_subset() {
        let mut four_layer = model(4);
        four_layer.layers = 4;
        four_layer.layer_bytes = vec![GIB; 4];
        four_layer.kv_bytes_per_token = 0;
        let large = || {
            (0..4)
                .map(|index| {
                    let mut device = device(&format!("z{index:02}"), 3, 100.0);
                    device.host = "same-host".into();
                    device.budget_bytes = 3 * GIB / 2;
                    device
                })
                .collect::<Vec<_>>()
        };
        let feasible = large();
        let before = plan(
            &four_layer,
            &feasible,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(before.verdict, Verdict::Worth);

        let mut expanded = (0..12)
            .map(|index| device(&format!("a{index:02}"), 0, 100.0))
            .collect::<Vec<_>>();
        expanded.extend(large());
        let after = plan(
            &four_layer,
            &expanded,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(after.verdict, Verdict::Worth);
        assert!(
            after.alternatives[0].predicted.decode_tok_s_aggregate
                >= before.alternatives[0].predicted.decode_tok_s_aggregate
        );
    }

    #[test]
    fn extreme_finite_speeds_and_links_never_emit_non_finite_predictions() {
        let tiny = f64::from_bits(1);
        let mut zero_prompt = goal(Objective::Latency);
        zero_prompt.prompt_tokens = 0;
        let result = plan(
            &model(8),
            &[device("tiny", 20, tiny)],
            &[],
            &zero_prompt,
            &Calibration::default(),
        )
        .unwrap();
        for candidate in result.baseline.iter().chain(&result.alternatives) {
            assert!(candidate.predicted.ttft_ms.is_finite());
            assert!(candidate.predicted.decode_tok_s_single.is_finite());
            assert!(candidate.predicted.decode_tok_s_aggregate.is_finite());
            assert!(
                candidate
                    .replicas
                    .iter()
                    .flatten()
                    .all(|stage| stage.ms_per_token.is_finite())
            );
        }

        let result = plan(
            &model(40),
            &[device("a", 30, 100.0), device("b", 30, 100.0)],
            &[PlanLink {
                a: "a".into(),
                b: "b".into(),
                rtt_ms: f64::MAX,
                gbps: tiny,
                relayed: false,
            }],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        for candidate in result.baseline.iter().chain(&result.alternatives) {
            assert!(candidate.predicted.ttft_ms.is_finite());
            assert!(candidate.predicted.decode_tok_s_single.is_finite());
            assert!(candidate.predicted.decode_tok_s_aggregate.is_finite());
        }
    }

    fn fully_connected(devices: &[PlanDevice]) -> Vec<PlanLink> {
        let mut links = Vec::new();
        for (index, a) in devices.iter().enumerate() {
            for b in &devices[index + 1..] {
                links.push(PlanLink {
                    a: a.id.clone(),
                    b: b.id.clone(),
                    ..link(2.0, false)
                });
            }
        }
        links
    }

    #[test]
    fn fits_on_one_device_and_latency_goal_returns_the_single_baseline() {
        let devices = vec![device("desk", 20, 100.0)];
        let result = plan(
            &model(8),
            &devices,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(result.verdict, Verdict::Worth);
        assert_eq!(result.baseline.unwrap().replicas[0][0].device, "desk");
        assert!(matches!(result.alternatives[0].mode, Mode::Single));
        assert_eq!(result.confidence, Confidence::Low);
    }

    #[test]
    fn model_too_big_for_any_one_device_is_pipelined_over_the_fewest_devices() {
        let devices = vec![
            device("a", 30, 100.0),
            device("b", 30, 100.0),
            device("c", 30, 100.0),
        ];
        let result = plan(
            &model(40),
            &devices,
            &fully_connected(&devices),
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert!(result.baseline.is_none());
        assert_eq!(result.verdict, Verdict::Worth);
        assert!(matches!(result.alternatives[0].mode, Mode::Pipeline));
        assert_eq!(result.alternatives[0].replicas[0].len(), 2);
    }

    #[test]
    fn everything_together_too_small_is_does_not_fit_with_the_exact_gap() {
        let devices = vec![device("a", 30, 100.0), device("b", 30, 100.0)];
        let result = plan(
            &model(100),
            &devices,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        let expected = 100 * GIB + 2 * crate::cost::WORKSPACE_BYTES + GIB - 54 * GIB;
        assert_eq!(
            result.verdict,
            Verdict::DoesNotFit {
                missing_bytes: expected,
                suggestions: vec![crate::plan::Suggestion::AddDevice],
            }
        );
    }

    #[test]
    fn throughput_goal_with_two_fitting_devices_prefers_replicas() {
        let devices = vec![device("a", 20, 100.0), device("b", 20, 100.0)];
        let result = plan(
            &model(8),
            &devices,
            &[],
            &goal(Objective::Throughput),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(result.verdict, Verdict::Worth);
        assert!(matches!(
            result.alternatives[0].mode,
            Mode::Replicas { n: 2 }
        ));
        assert!(
            result.alternatives[0].predicted.decode_tok_s_aggregate
                > result.baseline.unwrap().predicted.decode_tok_s_aggregate * 1.15
        );
    }

    #[test]
    fn splitting_a_model_that_fits_is_not_worth_it_and_the_reason_names_both_numbers() {
        let devices = vec![device("desk", 20, 100.0), device("slow", 4, 10.0)];
        let links = vec![PlanLink {
            a: "desk".into(),
            b: "slow".into(),
            ..link(2.0, false)
        }];
        let result = plan(
            &model(8),
            &devices,
            &links,
            &goal(Objective::Throughput),
            &Calibration::default(),
        )
        .unwrap();
        let baseline = result.baseline.unwrap().predicted.decode_tok_s_aggregate;
        let Verdict::NotWorth { reason } = result.verdict else {
            panic!("expected NotWorth");
        };
        assert!(reason.contains(&format!("{baseline:.1}")), "{reason}");
        let alternative = result.alternatives[0].predicted.decode_tok_s_aggregate;
        assert!(reason.contains(&format!("{alternative:.1}")), "{reason}");
    }

    #[test]
    fn a_relayed_link_is_flagged_and_costs_more_than_a_direct_one() {
        let devices = vec![device("a", 30, 100.0), device("b", 30, 100.0)];
        let direct = plan(
            &model(40),
            &devices,
            &[link(2.0, false)],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        let relayed = plan(
            &model(40),
            &devices,
            &[link(20.0, true)],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert!(
            direct.alternatives[0].predicted.decode_tok_s_single
                > relayed.alternatives[0].predicted.decode_tok_s_single
        );
        assert!(relayed.alternatives[0].warnings.iter().any(|warning| {
            warning.kind == WarningKind::RelayedLink && warning.text.contains("10.0")
        }));
    }

    #[test]
    fn search_is_bounded() {
        let devices: Vec<_> = (0..16)
            .map(|i| device(&format!("d{i:02}"), 20, 100.0 + i as f64))
            .collect();
        let started = Instant::now();
        plan(
            &model(8),
            &devices,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn plan_never_places_a_stage_on_an_excluded_device() {
        let mut tenant = device("tenant", 20, 400.0);
        tenant.trust = Trust::Tenant;
        let devices = vec![device("own", 20, 100.0), tenant];
        let mut goal = goal(Objective::Latency);
        goal.sensitivity = Sensitivity::Confidential;
        let result = plan(&model(8), &devices, &[], &goal, &Calibration::default()).unwrap();
        assert!(
            result
                .alternatives
                .iter()
                .flat_map(|plan| &plan.replicas)
                .flatten()
                .all(|stage| stage.device != "tenant")
        );
        assert!(
            result
                .excluded
                .iter()
                .any(|warning| warning.device.as_deref() == Some("tenant"))
        );
    }

    #[test]
    fn plan_with_all_devices_excluded_is_does_not_fit_not_a_panic() {
        let mut tenant = device("tenant", 20, 400.0);
        tenant.trust = Trust::Tenant;
        let mut goal = goal(Objective::Latency);
        goal.sensitivity = Sensitivity::Confidential;
        let result = plan(&model(8), &[tenant], &[], &goal, &Calibration::default()).unwrap();
        assert!(matches!(result.verdict, Verdict::DoesNotFit { .. }));
        assert!(result.alternatives.is_empty());
    }

    #[test]
    fn a_calibrated_slow_device_changes_the_plan() {
        let devices = vec![device("a", 45, 100.0), device("b", 45, 100.0)];
        let before = plan(
            &model(40),
            &devices,
            &fully_connected(&devices),
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        let before_layers = {
            let stages = &before.alternatives[0].replicas[0];
            let stage = stages.iter().find(|stage| stage.device == "a").unwrap();
            stage.layer_hi - stage.layer_lo
        };
        let mut calibration = Calibration::default();
        for _ in 0..20 {
            calibration.observe_stage(
                "a",
                Observation {
                    predicted_ms: 10.0,
                    observed_ms: 40.0,
                },
            );
        }
        let after = plan(
            &model(40),
            &devices,
            &fully_connected(&devices),
            &goal(Objective::Latency),
            &calibration,
        )
        .unwrap();
        let after_layers = {
            let stages = &after.alternatives[0].replicas[0];
            let stage = stages.iter().find(|stage| stage.device == "a").unwrap();
            stage.layer_hi - stage.layer_lo
        };
        assert!(
            after_layers < before_layers,
            "before={before_layers} after={after_layers}"
        );
    }

    fn manual_cuts(stages: &[crate::plan::Stage]) -> Vec<u32> {
        let mut cuts = vec![0_u32];
        cuts.extend(stages.iter().map(|stage| stage.layer_hi));
        cuts
    }

    #[test]
    fn manual_split_reports_each_stage_and_matches_the_partition_prediction() {
        let model = model(40);
        let devices = vec![device("a", 30, 100.0), device("b", 30, 100.0)];
        let links = fully_connected(&devices);
        let goal = goal(Objective::Latency);
        let found = plan(&model, &devices, &links, &goal, &Calibration::default()).unwrap();
        let pipeline = found
            .alternatives
            .iter()
            .find(|candidate| matches!(candidate.mode, Mode::Pipeline))
            .expect("a two-device pipeline")
            .clone();
        let order: Vec<_> = pipeline.replicas[0]
            .iter()
            .map(|stage| {
                devices
                    .iter()
                    .find(|device| device.id == stage.device)
                    .unwrap()
                    .clone()
            })
            .collect();
        let evaluation = evaluate_split(
            &model,
            &order,
            &links,
            &goal,
            &manual_cuts(&pipeline.replicas[0]),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(evaluation.stages.len(), 2);
        assert!(evaluation.stages.iter().all(|stage| stage.fits));
        assert_eq!(evaluation.stages[0].layer_lo, 0);
        assert_eq!(evaluation.stages[1].layer_lo, evaluation.stages[0].layer_hi);
        assert_eq!(evaluation.stages[1].device, pipeline.replicas[0][1].device);
        assert_eq!(evaluation.missing_bytes, 0);
        assert_eq!(evaluation.plan, Some(pipeline));
    }

    #[test]
    fn a_manual_split_that_overflows_names_the_shortfall() {
        let devices = vec![device("a", 30, 100.0), device("b", 10, 100.0)];
        let evaluation = evaluate_split(
            &model(40),
            &devices,
            &[],
            &goal(Objective::Latency),
            &[0, 2, 8],
            &Calibration::default(),
        )
        .unwrap();
        assert!(evaluation.stages[0].fits);
        assert!(!evaluation.stages[1].fits);
        assert!(evaluation.plan.is_none());
        assert_eq!(evaluation.missing_bytes, 22 * GIB);
    }

    #[test]
    fn invalid_cuts_are_rejected() {
        let model = model(8);
        let devices = vec![device("a", 30, 100.0), device("b", 30, 100.0)];
        let goal = goal(Objective::Latency);
        for cuts in [
            vec![0, 8],
            vec![0, 4, 8, 8],
            vec![1, 4, 8],
            vec![0, 4, 7],
            vec![0, 8, 8],
            vec![0, 4, 4],
        ] {
            assert!(
                evaluate_split(&model, &devices, &[], &goal, &cuts, &Calibration::default())
                    .is_err(),
                "{cuts:?} should be rejected"
            );
        }
    }

    #[test]
    fn unknown_speed_device_makes_the_split_unpredictable() {
        let mut unknown = device("a", 30, 100.0);
        unknown.read_gbps = None;
        let evaluation = evaluate_split(
            &model(8),
            &[unknown],
            &[],
            &goal(Objective::Latency),
            &[0, 8],
            &Calibration::default(),
        )
        .unwrap();
        assert!(evaluation.stages[0].fits);
        assert_eq!(evaluation.stages[0].ms_per_token, None);
        assert!(evaluation.plan.is_none());
        assert_eq!(evaluation.missing_bytes, 0);
    }

    #[test]
    fn a_device_outside_the_sensitivity_scope_is_rejected() {
        let mut tenant = device("tenant", 30, 100.0);
        tenant.trust = Trust::Tenant;
        let mut confidential = goal(Objective::Latency);
        confidential.sensitivity = Sensitivity::Confidential;
        let error = evaluate_split(
            &model(8),
            &[tenant],
            &[],
            &confidential,
            &[0, 8],
            &Calibration::default(),
        )
        .unwrap_err();
        assert!(error.to_string().contains("tenant"), "{error}");
    }

    #[test]
    fn auto_split_chooses_a_pipeline_for_the_selected_devices() {
        let devices = vec![device("a", 30, 100.0), device("b", 30, 100.0)];
        let evaluation = auto_split(
            &model(40),
            &devices,
            &[link(0.1, false)],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(evaluation.stages.len(), 2);
        assert!(evaluation.stages.iter().all(|stage| stage.fits));
        assert_eq!(evaluation.stages[0].layer_lo, 0);
        assert_eq!(evaluation.stages[1].layer_hi, 8);
        let plan = evaluation.plan.expect("a feasible selection has a plan");
        assert_eq!(plan.replicas[0][0].device, "a");
        assert_eq!(plan.replicas[0][1].device, "b");
    }

    #[test]
    fn auto_split_falls_back_to_even_cuts_when_no_split_fits() {
        let devices = vec![device("a", 10, 100.0), device("b", 10, 100.0)];
        let evaluation = auto_split(
            &model(100),
            &devices,
            &[link(0.1, false)],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap();
        assert_eq!(evaluation.stages.len(), 2);
        assert_eq!(evaluation.stages[0].layer_hi, 4);
        assert!(!evaluation.stages.iter().all(|stage| stage.fits));
        assert!(evaluation.plan.is_none());
        assert!(evaluation.missing_bytes > 0);

        let too_many = (0..9)
            .map(|index| device(&format!("d{index}"), 30, 100.0))
            .collect::<Vec<_>>();
        let error = auto_split(
            &model(8),
            &too_many,
            &[],
            &goal(Objective::Latency),
            &Calibration::default(),
        )
        .unwrap_err();
        assert!(error.to_string().contains("devices"), "{error}");
    }

    #[test]
    fn confidence_is_low_without_history_and_high_after_accurate_observations() {
        let devices = vec![device("a", 20, 100.0)];
        let mut calibration = Calibration::default();
        let low = plan(
            &model(8),
            &devices,
            &[],
            &goal(Objective::Latency),
            &calibration,
        )
        .unwrap();
        assert_eq!(low.confidence, Confidence::Low);
        for _ in 0..5 {
            calibration.observe_stage(
                "a",
                Observation {
                    predicted_ms: 10.0,
                    observed_ms: 10.0,
                },
            );
        }
        let high = plan(
            &model(8),
            &devices,
            &[],
            &goal(Objective::Latency),
            &calibration,
        )
        .unwrap();
        assert_eq!(high.confidence, Confidence::High);
    }
}
