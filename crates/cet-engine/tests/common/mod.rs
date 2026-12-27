#![allow(dead_code)]
use cet_engine::StageSpec;
use cet_model::*;
use iroh_base::SecretKey;
use std::collections::HashMap;
use tempfile::TempDir;

pub struct TinyModel {
    pub _root: TempDir,
    pub store: ModelStore,
    pub package: ModelPackage,
}
pub fn tiny_model() -> TinyModel {
    tiny_model_with(2, false)
}
pub fn tiny_model_with(layers: u32, moe: bool) -> TinyModel {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let experts = moe.then_some(ExpertConfig { count: 3, top_k: 2 });
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 3,
        max_context: 8,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts,
    };
    let mut tensors = Vec::new();
    tensors.push(("token_embedding".into(), vec![3, 4], values(12)));
    tensors.push(("output_head".into(), vec![3, 4], values(12)));
    tensors.push(("final_norm".into(), vec![4], vec![1.0; 4]));
    for layer in 0..layers {
        let prefix = format!("layers.{layer}.");
        tensors.push((format!("{prefix}attn_norm"), vec![4], vec![1.0; 4]));
        tensors.push((format!("{prefix}q_proj"), vec![4, 4], values(16)));
        tensors.push((format!("{prefix}k_proj"), vec![2, 4], values(8)));
        tensors.push((format!("{prefix}v_proj"), vec![2, 4], values(8)));
        tensors.push((format!("{prefix}o_proj"), vec![4, 4], values(16)));
        tensors.push((format!("{prefix}ffn_norm"), vec![4], vec![1.0; 4]));
        if moe {
            tensors.push((format!("{prefix}router"), vec![3, 4], values(12)));
            for expert in 0..3 {
                tensors.push((
                    format!("{prefix}experts.{expert}.gate_proj"),
                    vec![4, 4],
                    values(16),
                ));
                tensors.push((
                    format!("{prefix}experts.{expert}.up_proj"),
                    vec![4, 4],
                    values(16),
                ));
                tensors.push((
                    format!("{prefix}experts.{expert}.down_proj"),
                    vec![4, 4],
                    values(16),
                ));
            }
        } else {
            tensors.push((format!("{prefix}gate_proj"), vec![4, 4], values(16)));
            tensors.push((format!("{prefix}up_proj"), vec![4, 4], values(16)));
            tensors.push((format!("{prefix}down_proj"), vec![4, 4], values(16)));
        }
    }
    let mut shards = Vec::new();
    let mut specs = Vec::new();
    let mut sources = HashMap::new();
    for (salt, (name, shape, values)) in tensors.into_iter().enumerate() {
        let bytes: Vec<u8> = values
            .iter()
            .map(|value| value + salt as f32 / 1000.0)
            .flat_map(|value| value.to_le_bytes())
            .collect();
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
        };
        specs.push(TensorSpec {
            name,
            shard: shard.id.clone(),
            offset: 0,
            len: shard.bytes,
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
    }
    let package = import_package(
        &store,
        sign_manifest(
            UnsignedManifest {
                name: "tiny-reference".into(),
                config,
                shards,
                tensors: specs,
                tokenizer: None,
            },
            &SecretKey::generate(),
        ),
        |spec| Ok(sources[spec.id.as_str()].clone()),
    )
    .unwrap();
    TinyModel {
        _root: root,
        store,
        package,
    }
}
pub fn spec(model: &TinyModel, lo: u32, hi: u32, embed: bool, head: bool) -> StageSpec {
    StageSpec {
        model_id: model.package.id().into(),
        config: model.package.manifest().config.clone(),
        layer_lo: lo,
        layer_hi: hi,
        holds_embed: embed,
        holds_head: head,
        max_context: 8,
    }
}
fn values(count: usize) -> Vec<f32> {
    (0..count)
        .map(|index| ((index % 7) as f32 - 2.0) / 17.0)
        .collect()
}
