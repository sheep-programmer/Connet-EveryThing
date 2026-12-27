use anyhow::{Context, Result, ensure};
use cet_fabric::frame::RunId;
use cet_plan::calibrate::Calibration;
use cet_plan::plan::Plan;
use cet_plan::{Goal, ModelDescriptor, PlanDevice, PlanLink};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub const DEVICE_COOLDOWN_MS: i64 = 60_000;
pub const MAX_AUTOMATIC_REPLANS: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RunState {
    Planned,
    Approving,
    Staging,
    Loading,
    Warm,
    Serving,
    Draining,
    Stopped,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StageFailure {
    Mesh,
    Load,
    Warm,
    Forward,
    Timeout,
}

impl StageFailure {
    fn reason(self) -> (&'static str, &'static str) {
        match self {
            Self::Mesh => ("stage_mesh", "阶段网格调用失败"),
            Self::Load => ("stage_load", "阶段模型加载失败"),
            Self::Warm => ("stage_warm", "阶段预热失败"),
            Self::Forward => ("stage_forward", "阶段推理失败"),
            Self::Timeout => ("stage_timeout", "阶段心跳或响应超时"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RunFailure {
    pub code: String,
    pub message: String,
    pub device: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RunRecord {
    pub run: RunId,
    pub origin: RunId,
    pub generation: u32,
    pub replans: u32,
    pub state: RunState,
    pub plan: Plan,
    pub failure: Option<RunFailure>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct FailureBook {
    pub consecutive: BTreeMap<String, u32>,
    pub cooldown_until: BTreeMap<String, i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReplanInput {
    pub model: ModelDescriptor,
    pub devices: Vec<PlanDevice>,
    pub links: Vec<PlanLink>,
    pub goal: Goal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReplanOutcome {
    Replanned { run: RunId },
    DoesNotFit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecoveryReport {
    Rebuilt { old_run: RunId, new_run: RunId },
    Failed { reason: String },
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Supervisor {
    runs: Vec<RunRecord>,
    pub failures: FailureBook,
    pub calibration: Calibration,
}

impl Supervisor {
    pub(crate) fn recover_interrupted(&mut self) {
        for record in &mut self.runs {
            if !matches!(record.state, RunState::Stopped | RunState::Failed) {
                record.state = RunState::Failed;
                record.failure = Some(RunFailure {
                    code: "interrupted_by_restart".into(),
                    message: "运行已中断，必须重新规划并加载阶段".into(),
                    device: None,
                });
            }
        }
    }

    pub fn records(&self) -> &[RunRecord] {
        &self.runs
    }

    pub fn run(&self, run: &RunId) -> Option<&RunRecord> {
        self.runs.iter().find(|record| record.run == *run)
    }

    fn run_mut(&mut self, run: RunId) -> Result<&mut RunRecord> {
        self.runs
            .iter_mut()
            .find(|record| record.run == run)
            .context("集群 run 不存在")
    }

    fn insert(&mut self, plan: Plan, origin: RunId, generation: u32, replans: u32) -> RunId {
        let run = loop {
            let candidate = RunId::random();
            if self.run(&candidate).is_none() {
                break candidate;
            }
        };
        self.runs.push(RunRecord {
            run,
            origin,
            generation,
            replans,
            state: RunState::Planned,
            plan,
            failure: None,
        });
        run
    }

    pub fn begin(&mut self, plan: Plan) -> Result<RunId> {
        ensure!(!plan.replicas.is_empty(), "不能启动空集群计划");
        let run = self.insert(plan, RunId([0; 16]), 0, 0);
        self.run_mut(run)?.origin = run;
        Ok(run)
    }

    pub fn transition(&mut self, run: RunId, next: RunState) -> Result<()> {
        let record = self.run_mut(run)?;
        let allowed = matches!(
            (record.state, next),
            (RunState::Planned, RunState::Approving)
                | (RunState::Approving, RunState::Staging)
                | (RunState::Staging, RunState::Loading)
                | (RunState::Loading, RunState::Warm)
                | (RunState::Warm, RunState::Serving)
                | (RunState::Serving, RunState::Draining)
                | (RunState::Draining, RunState::Stopped)
        );
        ensure!(
            allowed,
            "集群状态不允许从 {:?} 跳到 {:?}",
            record.state,
            next
        );
        record.state = next;
        record.failure = None;
        if next == RunState::Serving {
            let devices = record
                .plan
                .replicas
                .iter()
                .flatten()
                .map(|stage| stage.device.clone())
                .collect::<Vec<_>>();
            for device in devices {
                self.failures.consecutive.remove(&device);
                self.failures.cooldown_until.remove(&device);
            }
        }
        Ok(())
    }

    pub fn observe_warm(
        &mut self,
        run: RunId,
        output: &cet_gateway::PipelineOutput,
        predicted_hop_ms: &[f64],
    ) -> Result<()> {
        let record = self.run(&run).context("集群 run 不存在")?;
        ensure!(
            matches!(record.state, RunState::Warm | RunState::Serving),
            "只有 Warm 或 Serving 状态可以记录预热"
        );
        ensure!(record.plan.replicas.len() == 1, "F4 只支持单条流水线");
        let stages = record.plan.replicas[0].clone();
        ensure!(
            output.stage_ms.len() == stages.len()
                && output.hop_ms.len() == stages.len().saturating_sub(1)
                && predicted_hop_ms.len() == output.hop_ms.len()
                && output.tokens.len() == 1,
            "预热观测数量不完整"
        );
        for (stage, observed_ms) in stages.iter().zip(&output.stage_ms) {
            self.calibration.observe_stage(
                &stage.device,
                cet_plan::calibrate::Observation {
                    predicted_ms: stage.ms_per_token,
                    observed_ms: *observed_ms as f64,
                },
            );
        }
        for (pair, (predicted_ms, observed_ms)) in stages
            .windows(2)
            .zip(predicted_hop_ms.iter().zip(&output.hop_ms))
        {
            self.calibration.observe_hop(
                &pair[0].device,
                &pair[1].device,
                cet_plan::calibrate::Observation {
                    predicted_ms: *predicted_ms,
                    observed_ms: *observed_ms as f64,
                },
            );
        }
        Ok(())
    }

    pub fn record_stage_failure(
        &mut self,
        run: RunId,
        device: &str,
        failure: StageFailure,
        now_ms: i64,
    ) -> Result<()> {
        ensure!(
            !device.is_empty() && device.len() <= 128,
            "失败设备 ID 无效"
        );
        let record = self.run_mut(run)?;
        ensure!(
            !matches!(record.state, RunState::Stopped | RunState::Failed),
            "终态 run 不能再次记录阶段失败"
        );
        let (code, message) = failure.reason();
        record.state = RunState::Failed;
        record.failure = Some(RunFailure {
            code: code.into(),
            message: message.into(),
            device: Some(device.into()),
        });
        let consecutive = self
            .failures
            .consecutive
            .entry(device.into())
            .and_modify(|count| *count = count.saturating_add(1))
            .or_insert(1);
        if *consecutive >= 3 {
            self.failures
                .cooldown_until
                .insert(device.into(), now_ms.saturating_add(DEVICE_COOLDOWN_MS));
        }
        Ok(())
    }

    pub fn replan(&mut self, run: RunId, input: ReplanInput, now_ms: i64) -> Result<ReplanOutcome> {
        let previous = self.run_mut(run)?.clone();
        ensure!(
            previous.state == RunState::Failed,
            "只有失败 run 可以重规划"
        );
        ensure!(
            previous.replans < MAX_AUTOMATIC_REPLANS,
            "原 run 已达到一次自动重建上限"
        );
        let failed_device = previous
            .failure
            .as_ref()
            .and_then(|failure| failure.device.as_deref());
        let devices = input
            .devices
            .iter()
            .filter(|device| Some(device.id.as_str()) != failed_device)
            .filter(|device| {
                self.failures
                    .cooldown_until
                    .get(&device.id)
                    .is_none_or(|until| *until <= now_ms)
            })
            .cloned()
            .collect::<Vec<_>>();
        let candidate = if devices.is_empty() {
            None
        } else {
            let plans = cet_plan::search::plan(
                &input.model,
                &devices,
                &input.links,
                &input.goal,
                &self.calibration,
            )?;
            plans.alternatives.first().cloned().or(plans.baseline)
        };
        let Some(plan) = candidate else {
            let record = self.run_mut(run)?;
            record.failure = Some(RunFailure {
                code: "does_not_fit".into(),
                message: "剩余设备无法容纳模型".into(),
                device: failed_device.map(str::to_owned),
            });
            return Ok(ReplanOutcome::DoesNotFit);
        };
        let replacement = self.insert(
            plan,
            previous.origin,
            previous.generation + 1,
            previous.replans + 1,
        );
        Ok(ReplanOutcome::Replanned { run: replacement })
    }

    pub fn recover(
        &mut self,
        run: RunId,
        input: ReplanInput,
        now_ms: i64,
    ) -> Result<RecoveryReport> {
        Ok(match self.replan(run, input, now_ms)? {
            ReplanOutcome::Replanned { run: new_run } => RecoveryReport::Rebuilt {
                old_run: run,
                new_run,
            },
            ReplanOutcome::DoesNotFit => RecoveryReport::Failed {
                reason: "does_not_fit".into(),
            },
        })
    }

    pub fn drain(&mut self, run: RunId) -> Result<()> {
        self.transition(run, RunState::Draining)
    }
}
