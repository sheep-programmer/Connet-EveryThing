//! 提供者宿主：把 [`crate::ProviderRequest`] 落到一个 `Engine` 上。
//!
//! 宿主持有自己的 `ModelStore`（提供者只读自己那份内容寻址库，不接收宿主
//! 推送的张量），因此与阶段运行时之间只有激活与 KV 跨进程，权重不跨。
//! 同一份实现既用于进程内测试，也用于将来独立提供者进程的主循环。

use std::collections::HashMap;

use crate::{
    Activations, Batch, Engine, EngineError, ProviderRequest, ProviderResponse, ReferenceEngine,
    Result, Sequence, StageHandle, StageSpec,
};

/// 段内 KV 的序列 id 由运行时分配，宿主原样使用。
pub struct ProviderHost<E: Engine = ReferenceEngine> {
    engine: E,
    store: cet_model::ModelStore,
    stages: HashMap<u64, StageHandle>,
}

impl ProviderHost<ReferenceEngine> {
    pub fn reference(store: cet_model::ModelStore) -> Self {
        Self::new(ReferenceEngine::new(), store)
    }
}

impl<E: Engine> ProviderHost<E> {
    pub fn new(engine: E, store: cet_model::ModelStore) -> Self {
        Self {
            engine,
            store,
            stages: HashMap::new(),
        }
    }

    pub fn loaded_stages(&self) -> usize {
        self.stages.len()
    }

    /// 处理一条请求。任何失败都变成 `ProviderResponse::Error`，绝不 panic
    /// 到连接层：提供者崩溃只应影响这一条请求。
    pub fn handle(&mut self, request: ProviderRequest, blob: &[u8]) -> (ProviderResponse, Vec<u8>) {
        let mut out = Vec::new();
        let response = match self.dispatch(request, blob, &mut out) {
            Ok(response) => response,
            Err(error) => ProviderResponse::Error {
                message: error.to_string(),
            },
        };
        if matches!(response, ProviderResponse::Error { .. }) {
            out.clear();
        }
        (response, out)
    }

    fn dispatch(
        &mut self,
        request: ProviderRequest,
        blob: &[u8],
        out: &mut Vec<u8>,
    ) -> Result<ProviderResponse> {
        match request {
            ProviderRequest::Hello => Ok(ProviderResponse::Hello {
                protocol: crate::PROVIDER_PROTOCOL,
            }),
            ProviderRequest::Probe => {
                let caps = self.engine.probe();
                Ok(ProviderResponse::Caps {
                    architectures: caps.architectures,
                    quantizations: caps
                        .quantizations
                        .iter()
                        .map(|quantization| {
                            serde_json::to_value(quantization)
                                .ok()
                                .and_then(|value| value.as_str().map(str::to_owned))
                                .unwrap_or_else(|| "unknown".to_owned())
                        })
                        .collect(),
                    accelerated: caps.accelerated,
                    max_batch_sequences: u32::try_from(caps.max_batch_sequences)
                        .unwrap_or(u32::MAX),
                    max_batch_tokens: u32::try_from(caps.max_batch_tokens).unwrap_or(u32::MAX),
                })
            }
            ProviderRequest::Load {
                stage_id,
                model_id,
                config,
                layer_lo,
                layer_hi,
                holds_embed,
                holds_head,
                max_context,
            } => {
                if self.stages.contains_key(&stage_id) {
                    return Err(EngineError::invalid("阶段 id 已加载，先卸载再重载"));
                }
                let spec = StageSpec {
                    model_id,
                    config,
                    layer_lo,
                    layer_hi,
                    holds_embed,
                    holds_head,
                    max_context,
                };
                let handle = self.engine.load(&self.store, spec)?;
                let loaded_bytes = handle.loaded_bytes();
                self.stages.insert(stage_id, handle);
                Ok(ProviderResponse::Loaded { loaded_bytes })
            }
            ProviderRequest::Forward { stage_id, batch } => {
                let batch = decode_batch(batch, blob)?;
                let handle = self
                    .stages
                    .get_mut(&stage_id)
                    .ok_or_else(|| EngineError::invalid("阶段尚未加载"))?;
                let activations = self.engine.forward(handle, batch)?;
                encode_activations(&activations, out)
            }
            ProviderRequest::ReleaseKv { stage_id, sequence } => {
                let handle = self
                    .stages
                    .get_mut(&stage_id)
                    .ok_or_else(|| EngineError::invalid("阶段尚未加载"))?;
                self.engine.release_kv(handle, sequence);
                Ok(ProviderResponse::Done)
            }
            ProviderRequest::KvLen { stage_id, sequence } => {
                let handle = self
                    .stages
                    .get(&stage_id)
                    .ok_or_else(|| EngineError::invalid("阶段尚未加载"))?;
                let len_bytes = self.engine.kv_exported_len(handle, sequence)?;
                Ok(ProviderResponse::KvLen { len_bytes })
            }
            ProviderRequest::ExportKv {
                stage_id,
                sequence,
                len_bytes,
            } => {
                let handle = self
                    .stages
                    .get(&stage_id)
                    .ok_or_else(|| EngineError::invalid("阶段尚未加载"))?;
                let bytes = self.engine.export_kv(handle, sequence)?;
                if bytes.len() as u64 != len_bytes {
                    return Err(EngineError::invalid(format!(
                        "KV 长度与请求不符：实际 {} 字节，请求声明 {len_bytes}",
                        bytes.len()
                    )));
                }
                out.extend_from_slice(&bytes);
                Ok(ProviderResponse::Kv { len_bytes })
            }
            ProviderRequest::ImportKv {
                stage_id,
                sequence,
                len_bytes,
            } => {
                if blob.len() as u64 != len_bytes {
                    return Err(EngineError::invalid("KV 负载长度与请求不符"));
                }
                let handle = self
                    .stages
                    .get_mut(&stage_id)
                    .ok_or_else(|| EngineError::invalid("阶段尚未加载"))?;
                self.engine.import_kv(handle, sequence, blob)?;
                Ok(ProviderResponse::Done)
            }
            ProviderRequest::Unload { stage_id } => {
                let handle = self
                    .stages
                    .remove(&stage_id)
                    .ok_or_else(|| EngineError::invalid("阶段尚未加载"))?;
                self.engine.unload(handle);
                Ok(ProviderResponse::Done)
            }
        }
    }
}

impl<E: Engine> Drop for ProviderHost<E> {
    fn drop(&mut self) {
        for (_, handle) in self.stages.drain() {
            self.engine.unload(handle);
        }
    }
}

/// 线上批次 + F32 块 → 引擎批次。激活按序列顺序拼接，长度来自每段的声明。
pub(crate) fn decode_batch(wire: crate::BatchWire, blob: &[u8]) -> Result<Batch> {
    let expected: usize = wire
        .sequences
        .iter()
        .map(|sequence| sequence.activations_len as usize)
        .sum();
    if expected != blob.len() {
        return Err(EngineError::invalid(format!(
            "激活负载长度不符：声明 {expected} 字节，实际 {}",
            blob.len()
        )));
    }
    let mut offset = 0usize;
    let mut sequences = Vec::with_capacity(wire.sequences.len());
    for sequence in wire.sequences {
        let len = sequence.activations_len as usize;
        let activations = if len == 0 {
            None
        } else {
            let slice = &blob[offset..offset + len];
            offset += len;
            let values = slice
                .as_chunks::<4>()
                .0
                .iter()
                .map(|chunk| f32::from_le_bytes(*chunk))
                .collect();
            Some(values)
        };
        if sequence.tokens.is_none() && activations.is_none() {
            return Err(EngineError::invalid("序列必须带 token 或激活"));
        }
        sequences.push(Sequence {
            id: sequence.id,
            start_position: sequence.start_position,
            tokens: sequence.tokens,
            activations,
        });
    }
    Ok(Batch { sequences })
}

/// 引擎输出 → 线上形状 + F32 块。
pub(crate) fn encode_activations(
    activations: &Activations,
    out: &mut Vec<u8>,
) -> Result<ProviderResponse> {
    let mut shapes = Vec::with_capacity(activations.sequences.len());
    for sequence in &activations.sequences {
        out.extend(sequence.values.iter().flat_map(|value| value.to_le_bytes()));
        shapes.push((sequence.id, (sequence.values.len() * 4) as u64));
    }
    Ok(ProviderResponse::Activations { shapes })
}

/// 引擎批次 → 线上批次 + F32 块（客户端用）。
#[cfg(unix)]
pub(crate) fn encode_batch(batch: &Batch) -> Result<(crate::BatchWire, Vec<u8>)> {
    let mut blob = Vec::new();
    let mut sequences = Vec::with_capacity(batch.sequences.len());
    for sequence in &batch.sequences {
        let activations_len = sequence
            .activations
            .as_ref()
            .map(|values| (values.len() * 4) as u64)
            .unwrap_or(0);
        if let Some(values) = &sequence.activations {
            blob.extend(values.iter().flat_map(|value| value.to_le_bytes()));
        }
        if sequence.tokens.is_none() && sequence.activations.is_none() {
            return Err(EngineError::invalid("序列必须带 token 或激活"));
        }
        sequences.push(crate::SequenceWire {
            id: sequence.id,
            start_position: sequence.start_position,
            tokens: sequence.tokens.clone(),
            activations_len,
        });
    }
    Ok((crate::BatchWire { sequences }, blob))
}

/// 线上形状 + F32 块 → 每个序列的激活。
#[cfg(unix)]
pub(crate) fn decode_activations(
    shapes: &[(u64, u64)],
    blob: &[u8],
) -> Result<Vec<(u64, Vec<f32>)>> {
    let mut offset = 0usize;
    let mut out = Vec::with_capacity(shapes.len());
    for (id, len) in shapes {
        let end = offset
            .checked_add(*len as usize)
            .filter(|end| *end <= blob.len())
            .ok_or_else(|| EngineError::invalid("激活形状超出负载长度"))?;
        let values = blob[offset..end]
            .as_chunks::<4>()
            .0
            .iter()
            .map(|chunk| f32::from_le_bytes(*chunk))
            .collect();
        out.push((*id, values));
        offset = end;
    }
    if offset != blob.len() {
        return Err(EngineError::invalid("激活负载有未解释的尾部字节"));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_missing_stage_is_a_readable_error() {
        let root = tempfile::TempDir::new().unwrap();
        let store = cet_model::ModelStore::open(root.path()).unwrap();
        let mut host = ProviderHost::reference(store);
        let (response, blob) = host.handle(
            ProviderRequest::Forward {
                stage_id: 1,
                batch: crate::BatchWire {
                    sequences: Vec::new(),
                },
            },
            &[],
        );
        assert!(blob.is_empty());
        match response {
            ProviderResponse::Error { message } => assert!(message.contains("尚未加载")),
            other => panic!("expected an error, got {other:?}"),
        }
        assert_eq!(host.loaded_stages(), 0);
    }

    #[test]
    fn a_batch_without_tokens_or_activations_is_refused() {
        let root = tempfile::TempDir::new().unwrap();
        let store = cet_model::ModelStore::open(root.path()).unwrap();
        let mut host = ProviderHost::reference(store);
        let (response, _) = host.handle(
            ProviderRequest::Forward {
                stage_id: 9,
                batch: crate::BatchWire {
                    sequences: vec![crate::SequenceWire {
                        id: 1,
                        start_position: 0,
                        tokens: None,
                        activations_len: 0,
                    }],
                },
            },
            &[],
        );
        // 阶段不存在优先于输入形状检查，但两者都必须是可读错误。
        assert!(matches!(response, ProviderResponse::Error { .. }));
    }
}
