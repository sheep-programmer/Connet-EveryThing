use crate::{EngineError, KvCache, Result, weights::StageWeights};
use cet_model::{ModelConfig, ModelStore, Quantization, StorePin};

pub const MAX_BATCH_SEQUENCES: usize = 64;
pub const MAX_BATCH_TOKENS: usize = 4096;

/// 参考引擎的 ABI 标识。同一集群里的段必须使用兼容的 `engine_abi`；
/// 规划器据此排除不兼容的设备（docs/18 §6.4）。参考引擎的 ABI 随
/// `EngineCaps`/`StageSpec` 语义变化而递增。
pub const REFERENCE_ENGINE_ABI: &str = "cet-decoder-v1-abi1";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineCaps {
    pub architectures: Vec<String>,
    pub quantizations: Vec<Quantization>,
    pub accelerated: bool,
    pub max_batch_sequences: usize,
    pub max_batch_tokens: usize,
}
#[derive(Debug, Clone)]
pub struct StageSpec {
    pub model_id: String,
    pub config: ModelConfig,
    pub layer_lo: u32,
    pub layer_hi: u32,
    pub holds_embed: bool,
    pub holds_head: bool,
    pub max_context: u32,
}
impl StageSpec {
    pub fn selection(&self) -> cet_model::StageSelection {
        cet_model::StageSelection {
            layer_lo: self.layer_lo,
            layer_hi: self.layer_hi,
            holds_embed: self.holds_embed,
            holds_head: self.holds_head,
        }
    }
}
#[derive(Debug, Clone)]
pub struct Batch {
    pub sequences: Vec<Sequence>,
}
#[derive(Debug, Clone)]
pub struct Sequence {
    pub id: u64,
    pub start_position: u64,
    pub tokens: Option<Vec<u32>>,
    pub activations: Option<Vec<f32>>,
}
#[derive(Debug, Clone, PartialEq)]
pub struct Activations {
    pub sequences: Vec<SequenceActivations>,
}
#[derive(Debug, Clone, PartialEq)]
pub struct SequenceActivations {
    pub id: u64,
    pub start_position: u64,
    pub values: Vec<f32>,
}

/// 一段层的句柄。后端决定它装着什么：
///
/// - 进程内后端（参考引擎）持有权重、KV 与存储固定；
/// - 进程外后端只持有一个远端槽位号与提供者报告的权重字节数，
///   权重留在提供者进程里。
///
/// 因此句柄本身不暴露权重的具体表示，所有后端共用一个类型，
/// `StageRuntime` 不需要为「本地还是远端」分叉。
pub struct StageHandle {
    pub(crate) spec: StageSpec,
    pub(crate) kind: StageKind,
}

pub(crate) enum StageKind {
    // 远端句柄很小，本地状态很大；装箱避免每个句柄都为本地状态预留空间。
    Local(Box<LocalStage>),
    #[cfg(unix)]
    Remote {
        slot: u64,
        loaded_bytes: u64,
    },
}

pub(crate) struct LocalStage {
    pub(crate) weights: StageWeights,
    pub(crate) kv: KvCache,
    _package: cet_model::ModelPackage,
    pin: StorePin,
}

impl StageHandle {
    pub(crate) fn local(spec: StageSpec, stage: LocalStage) -> Self {
        Self {
            spec,
            kind: StageKind::Local(Box::new(stage)),
        }
    }

    #[cfg(unix)]
    pub(crate) fn remote(spec: StageSpec, slot: u64, loaded_bytes: u64) -> Self {
        Self {
            spec,
            kind: StageKind::Remote { slot, loaded_bytes },
        }
    }

    pub fn spec(&self) -> &StageSpec {
        &self.spec
    }

    pub fn loaded_bytes(&self) -> u64 {
        match &self.kind {
            StageKind::Local(stage) => stage.weights.loaded_bytes(),
            #[cfg(unix)]
            StageKind::Remote { loaded_bytes, .. } => *loaded_bytes,
        }
    }

    pub fn contains_tensor(&self, name: &str) -> bool {
        match &self.kind {
            StageKind::Local(stage) => stage.weights.contains(name),
            // 权重在提供者进程里，宿主无从得知；如实回答「不知道」。
            #[cfg(unix)]
            StageKind::Remote { .. } => false,
        }
    }

    pub fn has_store_pin(&self) -> bool {
        match &self.kind {
            StageKind::Local(stage) => !stage.pin.manifest_id().is_empty(),
            #[cfg(unix)]
            StageKind::Remote { .. } => false,
        }
    }

    /// 进程内状态；远端句柄在这里得到可读错误，而不是空指针或 panic。
    pub(crate) fn local_stage(&self) -> Result<&LocalStage> {
        match &self.kind {
            StageKind::Local(stage) => Ok(stage),
            #[cfg(unix)]
            StageKind::Remote { .. } => Err(EngineError::invalid(
                "这个句柄属于进程外后端，进程内引擎不能直接操作它",
            )),
        }
    }

    pub(crate) fn local_stage_mut(&mut self) -> Result<&mut LocalStage> {
        match &mut self.kind {
            StageKind::Local(stage) => Ok(stage),
            #[cfg(unix)]
            StageKind::Remote { .. } => Err(EngineError::invalid(
                "这个句柄属于进程外后端，进程内引擎不能直接操作它",
            )),
        }
    }

    #[cfg(unix)]
    pub(crate) fn remote_slot(&self) -> Result<u64> {
        match &self.kind {
            StageKind::Remote { slot, .. } => Ok(*slot),
            StageKind::Local(_) => Err(EngineError::invalid(
                "这个句柄属于进程内后端，进程外引擎不能操作它",
            )),
        }
    }
}

pub trait Engine: Send {
    fn probe(&self) -> EngineCaps;
    fn load(&self, store: &ModelStore, spec: StageSpec) -> Result<StageHandle>;
    fn forward(&self, handle: &mut StageHandle, batch: Batch) -> Result<Activations>;
    fn release_kv(&self, handle: &mut StageHandle, sequence: u64);
    fn export_kv(&self, handle: &StageHandle, sequence: u64) -> Result<Vec<u8>>;
    fn import_kv(&self, handle: &mut StageHandle, sequence: u64, bytes: &[u8]) -> Result<()>;
    /// Length of `export_kv(sequence)`, without exporting.
    fn kv_exported_len(&self, handle: &StageHandle, sequence: u64) -> Result<u64>;
    /// One layer of the stage-local cache, as a standalone blob.
    fn export_kv_layer(
        &self,
        handle: &StageHandle,
        sequence: u64,
        layer: u32,
        out: &mut Vec<u8>,
    ) -> Result<()>;
    fn import_kv_layer(
        &self,
        handle: &mut StageHandle,
        sequence: u64,
        layer: u32,
        bytes: &[u8],
    ) -> Result<()>;
    fn unload(&self, handle: StageHandle);
}

#[derive(Default)]
pub struct ReferenceEngine;
impl ReferenceEngine {
    pub fn new() -> Self {
        Self
    }
}
impl Engine for ReferenceEngine {
    fn probe(&self) -> EngineCaps {
        EngineCaps {
            architectures: vec!["cet_decoder_v1".into()],
            quantizations: vec![Quantization::F32, Quantization::Q8, Quantization::Q4],
            accelerated: false,
            max_batch_sequences: MAX_BATCH_SEQUENCES,
            max_batch_tokens: MAX_BATCH_TOKENS,
        }
    }
    fn load(&self, store: &ModelStore, spec: StageSpec) -> Result<StageHandle> {
        if spec.config.architecture != "cet_decoder_v1"
            || spec.layer_lo >= spec.layer_hi
            || spec.layer_hi > spec.config.layers
            || spec.max_context != spec.config.max_context
        {
            return Err(EngineError::invalid(
                "unsupported model or invalid stage range",
            ));
        }
        let package = cet_model::ModelPackage::open(store, &spec.model_id)?;
        if package.manifest().config != spec.config {
            return Err(EngineError::invalid(
                "stage configuration does not match its signed manifest",
            ));
        }
        let pin = store.pin_stage(&spec.model_id, &spec.selection())?;
        let weights = StageWeights::load(store, package.manifest(), &spec)?;
        let kv = KvCache::new(
            spec.layer_hi - spec.layer_lo,
            spec.config.attention_heads,
            spec.config.kv_heads,
            spec.config.head_dim,
            spec.max_context,
        )?;
        Ok(StageHandle::local(
            spec,
            LocalStage {
                weights,
                kv,
                _package: package,
                pin,
            },
        ))
    }
    fn forward(&self, handle: &mut StageHandle, batch: Batch) -> Result<Activations> {
        self.forward_reference(handle, batch)
    }
    fn release_kv(&self, handle: &mut StageHandle, sequence: u64) {
        // 释放是尽力而为：远端句柄在这里静默跳过，由提供者自己回收。
        if let Ok(stage) = handle.local_stage_mut() {
            stage.kv.release(sequence);
        }
    }
    fn export_kv(&self, handle: &StageHandle, sequence: u64) -> Result<Vec<u8>> {
        handle.local_stage()?.kv.export(sequence)
    }
    fn import_kv(&self, handle: &mut StageHandle, sequence: u64, bytes: &[u8]) -> Result<()> {
        handle.local_stage_mut()?.kv.import(sequence, bytes)
    }
    fn kv_exported_len(&self, handle: &StageHandle, sequence: u64) -> Result<u64> {
        handle.local_stage()?.kv.exported_len(sequence)
    }
    fn export_kv_layer(
        &self,
        handle: &StageHandle,
        sequence: u64,
        layer: u32,
        out: &mut Vec<u8>,
    ) -> Result<()> {
        handle
            .local_stage()?
            .kv
            .export_layer_into(sequence, layer, out)
    }
    fn import_kv_layer(
        &self,
        handle: &mut StageHandle,
        sequence: u64,
        layer: u32,
        bytes: &[u8],
    ) -> Result<()> {
        handle
            .local_stage_mut()?
            .kv
            .import_layer(sequence, layer, bytes)
    }
    fn unload(&self, handle: StageHandle) {
        drop(handle);
    }
}
