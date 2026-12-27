use crate::runtime::{PrefixKey, StageRuntime, now_ms};
use cet_engine::{Batch, SamplerParams, Sequence, sample};
use cet_fabric::{
    batch::{
        BatchHeader, BatchPrefixDirective, BatchSequence, CompletedBatch, RunSequenceMap,
        SamplingParams,
    },
    frame::{Dtype, Frame, FrameKind, RunId},
};
use cet_gateway::{
    GatewayError, GenerationPipeline, PipelineBatch, PipelineOutput, PrefixDirective, Result,
    SelectedToken,
};
use cet_model::ModelConfig;
use std::{
    collections::BTreeSet,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU32, Ordering},
    },
    time::Instant,
};

pub struct StageOutput {
    pub frames: Vec<Frame>,
    pub stage_ms: u64,
    pub hop_ms: u64,
}

pub trait StageAdapter: Send + Sync + 'static {
    fn forward(&self, batch: CompletedBatch, tenants: &[String]) -> Result<StageOutput>;
    fn prefix_available(&self, tenant: &str, hash: &str) -> Result<bool>;
    fn release(&self, sequence: u64) -> Result<()>;
}

pub struct PipelineStage {
    pub device: String,
    pub adapter: Arc<dyn StageAdapter>,
}

pub struct StageRuntimeAdapter {
    runtime: StageRuntime,
    run: RunId,
    stage: u16,
    coordinator: cet_net::EndpointId,
    model: String,
    config: ModelConfig,
}

impl StageRuntimeAdapter {
    pub fn new(
        runtime: StageRuntime,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
        model: &str,
        config: ModelConfig,
    ) -> Self {
        Self {
            runtime,
            run,
            stage,
            coordinator,
            model: model.into(),
            config,
        }
    }

    fn prefix_key(&self, tenant: &str, hash: &str) -> Result<PrefixKey> {
        if tenant.is_empty() {
            return Err(GatewayError::Invalid("前缀 tenant 不能为空".into()));
        }
        Ok(PrefixKey {
            run: self.run,
            model: self.model.clone(),
            tenant: tenant.into(),
            stage: self.stage,
            hash: hash.into(),
        })
    }
}

impl StageAdapter for StageRuntimeAdapter {
    fn forward(&self, completed: CompletedBatch, tenants: &[String]) -> Result<StageOutput> {
        let started = Instant::now();
        if completed.run != self.run
            || completed.frames.len() != completed.header.sequences.len()
            || tenants.len() != completed.header.sequences.len()
        {
            return Err(GatewayError::Internal("阶段批次身份或长度不匹配".into()));
        }
        let spec = self.runtime.spec(self.run, self.stage).map_err(retryable)?;
        if spec.config != self.config {
            return Err(GatewayError::Internal("阶段模型配置已改变".into()));
        }
        let mut sequences = Vec::with_capacity(completed.header.sequences.len());
        for (index, (header, frame)) in completed
            .header
            .sequences
            .iter()
            .zip(&completed.frames)
            .enumerate()
        {
            validate_input_frame(completed.run, &completed.header, header, frame)?;
            let sequence = u64::from(header.sequence);
            if let Some(BatchPrefixDirective::Restore { hash }) = &header.prefix {
                let key = self.prefix_key(&tenants[index], hash)?;
                self.runtime
                    .restore_prefix(&key, sequence, now_ms())
                    .map_err(retryable)?;
            }
            let (tokens, activations) = if spec.holds_embed {
                if frame.dtype != Dtype::U32
                    || frame.dims != [header.input_len, 1, 1, 1]
                    || frame.payload.len() != header.input_len as usize * 4
                {
                    return Err(GatewayError::Internal("token 帧 metadata 无效".into()));
                }
                (
                    Some(
                        frame
                            .payload
                            .as_chunks::<4>()
                            .0
                            .iter()
                            .map(|bytes| u32::from_le_bytes(*bytes))
                            .collect(),
                    ),
                    None,
                )
            } else {
                let values = frame.dims[0] as usize * frame.dims[1] as usize;
                if frame.dtype != Dtype::F32
                    || frame.dims != [self.config.hidden_size, header.input_len, 1, 1]
                    || frame.payload.len() != values * 4
                {
                    return Err(GatewayError::Internal("激活帧 metadata 无效".into()));
                }
                (
                    None,
                    Some(
                        frame
                            .payload
                            .as_chunks::<4>()
                            .0
                            .iter()
                            .map(|bytes| f32::from_le_bytes(*bytes))
                            .collect(),
                    ),
                )
            };
            sequences.push(Sequence {
                id: sequence,
                start_position: header.position,
                tokens,
                activations,
            });
        }
        let stage_started = Instant::now();
        let output = self
            .runtime
            .forward(self.run, self.stage, self.coordinator, Batch { sequences })
            .map_err(retryable)?;
        let stage_ms = millis(stage_started.elapsed());
        let mut frames = Vec::with_capacity(output.sequences.len());
        for (index, (header, output)) in completed
            .header
            .sequences
            .iter()
            .zip(output.sequences)
            .enumerate()
        {
            let kind = completed.frames[index].kind;
            if output.id != u64::from(header.sequence) || output.start_position != header.position {
                return Err(GatewayError::Internal(
                    "阶段输出 sequence metadata 不匹配".into(),
                ));
            }
            if let Some(BatchPrefixDirective::Save { hash }) = &header.prefix {
                let key = self.prefix_key(&tenants[index], hash)?;
                let position = header
                    .position
                    .checked_add(u64::from(header.input_len))
                    .ok_or_else(|| GatewayError::Invalid("前缀位置溢出".into()))?;
                self.runtime
                    .save_prefix_at(&key, output.id, position, now_ms())
                    .map_err(retryable)?;
            }
            if spec.holds_head {
                let start = output
                    .values
                    .len()
                    .checked_sub(self.config.vocab_size as usize)
                    .ok_or_else(|| GatewayError::Internal("末段 logits 长度无效".into()))?;
                let logits = output
                    .values
                    .get(start..)
                    .ok_or_else(|| GatewayError::Internal("末段 logits 长度无效".into()))?;
                let sampling = match completed.header.sampling {
                    SamplingParams::Greedy => SamplerParams::Greedy,
                    SamplingParams::Temperature { millicelsius, seed } => {
                        SamplerParams::Temperature { millicelsius, seed }
                    }
                };
                let token = sample(
                    logits,
                    sampling,
                    self.run.0,
                    output.id,
                    completed.header.step,
                )
                .map_err(retryable)?;
                frames.push(Frame {
                    kind: FrameKind::Result,
                    run: self.run,
                    seq: header.sequence,
                    step: completed.header.step,
                    position: u32::try_from(header.position)
                        .map_err(|_| GatewayError::Invalid("结果位置超过 u32".into()))?,
                    dtype: Dtype::U32,
                    dims: [1, 1, 1, 1],
                    payload: token.to_le_bytes().to_vec(),
                });
            } else {
                let count = u32::try_from(output.values.len() / self.config.hidden_size as usize)
                    .map_err(|_| GatewayError::Internal("激活 token 数超过 u32".into()))?;
                frames.push(Frame {
                    kind,
                    run: self.run,
                    seq: header.sequence,
                    step: completed.header.step,
                    position: u32::try_from(header.position)
                        .map_err(|_| GatewayError::Invalid("激活位置超过 u32".into()))?,
                    dtype: Dtype::F32,
                    dims: [self.config.hidden_size, count, 1, 1],
                    payload: output
                        .values
                        .iter()
                        .flat_map(|value| value.to_le_bytes())
                        .collect(),
                });
            }
        }
        Ok(StageOutput {
            frames,
            stage_ms,
            hop_ms: millis(started.elapsed()),
        })
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> Result<bool> {
        let key = self.prefix_key(tenant, hash)?;
        Ok(self.runtime.prefix_available(&key))
    }

    fn release(&self, sequence: u64) -> Result<()> {
        self.runtime
            .release(self.run, self.stage, sequence)
            .map_err(retryable)
    }
}

struct SequenceState {
    map: RunSequenceMap,
    active: BTreeSet<u64>,
}

pub struct ClusterPipeline {
    run: RunId,
    stages: Vec<PipelineStage>,
    sequences: Mutex<SequenceState>,
    step: AtomicU32,
    closed: AtomicBool,
}

impl ClusterPipeline {
    pub fn new(run: RunId, _model: &str, stages: Vec<PipelineStage>) -> Result<Self> {
        if stages.is_empty()
            || stages.len() > u16::MAX as usize
            || stages
                .iter()
                .any(|stage| stage.device.is_empty() || stage.device.len() > 128)
        {
            return Err(GatewayError::Invalid("流水线阶段配置无效".into()));
        }
        Ok(Self {
            run,
            stages,
            sequences: Mutex::new(SequenceState {
                map: RunSequenceMap::new(run),
                active: BTreeSet::new(),
            }),
            step: AtomicU32::new(0),
            closed: AtomicBool::new(false),
        })
    }

    pub fn warm(&self) -> Result<PipelineOutput> {
        let batch = PipelineBatch::new(
            Batch {
                sequences: vec![Sequence {
                    id: u64::MAX,
                    start_position: 0,
                    tokens: Some(vec![0]),
                    activations: None,
                }],
            },
            SamplingParams::Greedy,
            vec![None],
            vec![true],
        )
        .with_tenants(vec!["warm".into()]);
        let output = self.forward(batch);
        let _ = self.release(u64::MAX);
        output
    }

    fn next_step(&self) -> Result<u32> {
        loop {
            let step = self.step.load(Ordering::Relaxed);
            let next = step
                .checked_add(1)
                .ok_or_else(|| GatewayError::Internal("流水线 step 已耗尽".into()))?;
            if self
                .step
                .compare_exchange_weak(step, next, Ordering::Relaxed, Ordering::Relaxed)
                .is_ok()
            {
                return Ok(step);
            }
        }
    }
}

impl GenerationPipeline for ClusterPipeline {
    fn forward(&self, batch: PipelineBatch) -> Result<PipelineOutput> {
        if self.closed.load(Ordering::Acquire) {
            return Err(GatewayError::Retryable("流水线已关闭".into()));
        }
        if batch.batch.sequences.is_empty()
            || batch.prefixes.len() != batch.batch.sequences.len()
            || batch.batch.sequences.iter().any(|sequence| {
                sequence.tokens.as_ref().is_none_or(Vec::is_empty) || sequence.activations.is_some()
            })
        {
            return Err(GatewayError::Invalid("流水线输入批次无效".into()));
        }
        let tenants = (0..batch.batch.sequences.len())
            .map(|index| {
                batch
                    .tenant(index)
                    .filter(|tenant| !tenant.is_empty())
                    .map(str::to_owned)
                    .ok_or_else(|| GatewayError::Invalid("流水线 tenant 元数据缺失".into()))
            })
            .collect::<Result<Vec<_>>>()?;
        let step = self.next_step()?;
        let mut state = self
            .sequences
            .lock()
            .map_err(|_| GatewayError::Internal("sequence 映射锁已损坏".into()))?;
        let mut headers = Vec::with_capacity(batch.batch.sequences.len());
        let mut frames = Vec::with_capacity(batch.batch.sequences.len());
        for (index, sequence) in batch.batch.sequences.iter().enumerate() {
            let fabric = state.map.assign(sequence.id).map_err(retryable)?;
            state.active.insert(sequence.id);
            let tokens = sequence.tokens.as_ref().expect("validated");
            let position = u32::try_from(sequence.start_position)
                .map_err(|_| GatewayError::Invalid("sequence 位置超过 u32".into()))?;
            let input_len = u32::try_from(tokens.len())
                .map_err(|_| GatewayError::Invalid("sequence 输入超过 u32".into()))?;
            let prefix = batch.prefixes[index]
                .as_ref()
                .map(|directive| match directive {
                    PrefixDirective::Restore(hash) => {
                        BatchPrefixDirective::Restore { hash: hash.clone() }
                    }
                    PrefixDirective::Save(hash) => {
                        BatchPrefixDirective::Save { hash: hash.clone() }
                    }
                });
            headers.push(BatchSequence {
                sequence: fabric,
                position: sequence.start_position,
                input_len,
                prefix,
            });
            frames.push(Frame {
                kind: if batch.is_prefill(index) == Some(true) {
                    FrameKind::Prefill
                } else {
                    FrameKind::Decode
                },
                run: self.run,
                seq: fabric,
                step,
                position,
                dtype: Dtype::U32,
                dims: [input_len, 1, 1, 1],
                payload: tokens
                    .iter()
                    .flat_map(|token| token.to_le_bytes())
                    .collect(),
            });
        }
        drop(state);
        let header = BatchHeader {
            step,
            sequences: headers,
            sampling: batch.sampling,
        };
        let mut stage_ms = Vec::with_capacity(self.stages.len());
        let mut hop_ms = Vec::with_capacity(self.stages.len().saturating_sub(1));
        for (index, stage) in self.stages.iter().enumerate() {
            let output = stage
                .adapter
                .forward(
                    CompletedBatch {
                        run: self.run,
                        header: header.clone(),
                        frames,
                    },
                    &tenants,
                )
                .map_err(|error| GatewayError::StageFailure {
                    device: stage.device.clone(),
                    message: error.to_string(),
                })?;
            if output.frames.len() != header.sequences.len() {
                return Err(GatewayError::Internal("阶段返回帧集合不完整".into()));
            }
            stage_ms.push(output.stage_ms);
            if index + 1 < self.stages.len() {
                hop_ms.push(output.hop_ms);
            }
            frames = output.frames;
        }
        let mut tokens = Vec::with_capacity(frames.len());
        let state = self
            .sequences
            .lock()
            .map_err(|_| GatewayError::Internal("sequence 映射锁已损坏".into()))?;
        for (header, frame) in header.sequences.iter().zip(frames) {
            if frame.kind != FrameKind::Result
                || frame.run != self.run
                || frame.seq != header.sequence
                || frame.step != step
                || u64::from(frame.position) != header.position
                || frame.dtype != Dtype::U32
                || frame.dims != [1, 1, 1, 1]
                || frame.payload.len() != 4
            {
                return Err(GatewayError::Internal(
                    "结果帧 metadata 或 token 长度无效".into(),
                ));
            }
            tokens.push(SelectedToken {
                sequence: state.map.engine_id(frame.seq).map_err(retryable)?,
                token: u32::from_le_bytes(frame.payload.as_slice().try_into().expect("four bytes")),
            });
        }
        Ok(PipelineOutput {
            tokens,
            stage_ms,
            hop_ms,
        })
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> Result<bool> {
        for stage in &self.stages {
            if !stage.adapter.prefix_available(tenant, hash)? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn release(&self, sequence: u64) -> Result<()> {
        let fabric = {
            let mut state = self
                .sequences
                .lock()
                .map_err(|_| GatewayError::Internal("sequence 映射锁已损坏".into()))?;
            if !state.active.remove(&sequence) {
                return Ok(());
            }
            let fabric = state.map.assign(sequence).map_err(retryable)?;
            state.map.release(fabric).map_err(retryable)?;
            fabric
        };
        let mut first_error = None;
        for stage in &self.stages {
            if let Err(error) = stage.adapter.release(u64::from(fabric))
                && first_error.is_none()
            {
                first_error = Some(error);
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
        let active = self
            .sequences
            .lock()
            .map(|state| state.active.iter().copied().collect::<Vec<_>>())
            .unwrap_or_default();
        for sequence in active {
            let _ = self.release(sequence);
        }
    }
}

fn validate_input_frame(
    run: RunId,
    batch: &BatchHeader,
    sequence: &BatchSequence,
    frame: &Frame,
) -> Result<()> {
    if frame.run != run
        || frame.seq != sequence.sequence
        || frame.step != batch.step
        || u64::from(frame.position) != sequence.position
        || !matches!(frame.kind, FrameKind::Prefill | FrameKind::Decode)
        || frame.dims[2..] != [1, 1]
    {
        return Err(GatewayError::Internal(
            "输入帧 run/seq/step/position/dims 不匹配".into(),
        ));
    }
    Ok(())
}

fn millis(duration: std::time::Duration) -> u64 {
    (duration.as_secs_f64() * 1000.0).ceil().max(1.0) as u64
}

fn retryable(error: impl std::fmt::Display) -> GatewayError {
    GatewayError::Retryable(error.to_string())
}
