use crate::frame::{Frame, FrameKind, RunId};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const MAX_BATCH_SEQUENCES: usize = 64;
pub const MAX_BATCH_TOKENS: u32 = 4096;
const MAX_BATCH_HEADER_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum SamplingParams {
    Greedy,
    Temperature { millicelsius: u32, seed: u64 },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum BatchPrefixDirective {
    Restore { hash: String },
    Save { hash: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BatchSequence {
    pub sequence: u32,
    pub position: u64,
    pub input_len: u32,
    #[serde(default)]
    pub prefix: Option<BatchPrefixDirective>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BatchHeader {
    pub step: u32,
    pub sequences: Vec<BatchSequence>,
    pub sampling: SamplingParams,
}

#[derive(Debug)]
pub struct CompletedBatch {
    pub run: RunId,
    pub header: BatchHeader,
    pub frames: Vec<Frame>,
}

struct PendingBatch {
    run: RunId,
    header: BatchHeader,
    frames: BTreeMap<u32, Frame>,
}

#[derive(Default)]
pub struct BatchAssembler {
    pending: Option<PendingBatch>,
}

impl BatchAssembler {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(&mut self, frame: Frame) -> Result<Option<CompletedBatch>> {
        let result = self.push_inner(frame);
        if result.is_err() {
            self.pending = None;
        }
        result
    }

    fn push_inner(&mut self, frame: Frame) -> Result<Option<CompletedBatch>> {
        if frame.kind == FrameKind::BatchHeader {
            ensure!(self.pending.is_none(), "上一批尚未完成，收到额外批头");
            ensure!(
                frame.payload.len() <= MAX_BATCH_HEADER_BYTES,
                "批头超过 64 KiB"
            );
            let header: BatchHeader =
                serde_json::from_slice(&frame.payload).context("批头格式无效")?;
            validate_header(&frame, &header)?;
            self.pending = Some(PendingBatch {
                run: frame.run,
                header,
                frames: BTreeMap::new(),
            });
            return Ok(None);
        }
        let pending = self.pending.as_mut().context("数据帧之前缺少批头")?;
        ensure!(
            matches!(frame.kind, FrameKind::Prefill | FrameKind::Decode),
            "批次包含非激活帧"
        );
        ensure!(frame.run == pending.run, "批次 run ID 不匹配");
        ensure!(frame.step == pending.header.step, "批次 step 不匹配");
        ensure!(
            pending
                .header
                .sequences
                .iter()
                .any(|sequence| sequence.sequence == frame.seq),
            "批次包含未知 sequence"
        );
        ensure!(
            pending.frames.insert(frame.seq, frame).is_none(),
            "批次包含重复 sequence"
        );
        if pending.frames.len() != pending.header.sequences.len() {
            return Ok(None);
        }
        let pending = self.pending.take().expect("completed batch is present");
        let frames = pending
            .header
            .sequences
            .iter()
            .map(|sequence| {
                pending
                    .frames
                    .get(&sequence.sequence)
                    .expect("exact sequence set is complete")
                    .clone()
            })
            .collect();
        Ok(Some(CompletedBatch {
            run: pending.run,
            header: pending.header,
            frames,
        }))
    }
}

fn validate_header(frame: &Frame, header: &BatchHeader) -> Result<()> {
    ensure!(frame.step == header.step, "批头 step 字段不一致");
    ensure!(
        !header.sequences.is_empty() && header.sequences.len() <= MAX_BATCH_SEQUENCES,
        "批次 sequence 数量必须为 1 至 64"
    );
    let mut ids = BTreeSet::new();
    let mut tokens = 0_u32;
    for sequence in &header.sequences {
        ensure!(ids.insert(sequence.sequence), "批头包含重复 sequence");
        ensure!(sequence.input_len > 0, "批输入长度必须大于零");
        tokens = tokens
            .checked_add(sequence.input_len)
            .context("批 token 数溢出")?;
        if let Some(prefix) = &sequence.prefix {
            let hash = match prefix {
                BatchPrefixDirective::Restore { hash } | BatchPrefixDirective::Save { hash } => {
                    hash
                }
            };
            ensure!(
                hash.len() == 64
                    && hash
                        .bytes()
                        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)),
                "前缀 hash 必须为 64 位小写十六进制"
            );
        }
    }
    ensure!(tokens <= MAX_BATCH_TOKENS, "批次 token 数超过 4096");
    Ok(())
}

pub struct RunSequenceMap {
    run: RunId,
    next: u32,
    to_fabric: BTreeMap<u64, u32>,
    to_engine: BTreeMap<u32, u64>,
}

impl RunSequenceMap {
    pub fn new(run: RunId) -> Self {
        Self {
            run,
            next: 0,
            to_fabric: BTreeMap::new(),
            to_engine: BTreeMap::new(),
        }
    }

    pub fn run(&self) -> &RunId {
        &self.run
    }

    pub fn assign(&mut self, engine_id: u64) -> Result<u32> {
        if let Some(id) = self.to_fabric.get(&engine_id) {
            return Ok(*id);
        }
        let id = self.next;
        self.next = self
            .next
            .checked_add(1)
            .context("run 内 sequence ID 已耗尽")?;
        self.to_fabric.insert(engine_id, id);
        self.to_engine.insert(id, engine_id);
        Ok(id)
    }

    pub fn engine_id(&self, fabric_id: u32) -> Result<u64> {
        self.to_engine
            .get(&fabric_id)
            .copied()
            .context("未知 fabric sequence ID")
    }

    pub fn release(&mut self, fabric_id: u32) -> Result<u64> {
        let engine = self
            .to_engine
            .remove(&fabric_id)
            .context("未知 fabric sequence ID")?;
        self.to_fabric.remove(&engine);
        Ok(engine)
    }
}
