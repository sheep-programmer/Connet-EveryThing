use cet_model::*;
use std::collections::HashMap;

pub fn tiny_model(store: &ModelStore, marker: &str) -> ModelPackage {
    let (signed, sources) = tiny_manifest(marker);
    import_package(store, signed, |spec| Ok(sources[spec.id.as_str()].clone())).unwrap()
}

pub fn tiny_manifest(marker: &str) -> (SignedManifest, HashMap<String, Vec<u8>>) {
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 3,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 2,
        max_context: 2_000_000,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let mut descriptions = vec![
        ("token_embedding".into(), vec![2, 4], 8),
        ("output_head".into(), vec![2, 4], 8),
        ("final_norm".into(), vec![4], 4),
    ];
    for layer in 0..3 {
        descriptions.extend([
            (format!("layers.{layer}.attn_norm"), vec![4], 4),
            (format!("layers.{layer}.q_proj"), vec![4, 4], 16),
            (format!("layers.{layer}.k_proj"), vec![2, 4], 8),
            (format!("layers.{layer}.v_proj"), vec![2, 4], 8),
            (format!("layers.{layer}.o_proj"), vec![4, 4], 16),
            (format!("layers.{layer}.ffn_norm"), vec![4], 4),
            (format!("layers.{layer}.gate_proj"), vec![4, 4], 16),
            (format!("layers.{layer}.up_proj"), vec![4, 4], 16),
            (format!("layers.{layer}.down_proj"), vec![4, 4], 16),
        ]);
    }
    let mut shards = vec![];
    let mut shards_by_hash: HashMap<[u8; 32], ShardSpec> = HashMap::new();
    let mut tensors = vec![];
    let mut sources = HashMap::new();
    for (name, shape, count) in descriptions {
        let values: Vec<f32> = match name.as_str() {
            "token_embedding" => vec![1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0],
            "output_head" => vec![1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
            "final_norm" => vec![1.0; 4],
            name if name.ends_with("_norm") => vec![1.0; 4],
            name if name.ends_with("q_proj")
                || name.ends_with("k_proj")
                || name.ends_with("v_proj")
                || name.ends_with("o_proj")
                || name.ends_with("gate_proj")
                || name.ends_with("up_proj")
                || name.ends_with("down_proj") =>
            {
                vec![0.0; count]
            }
            _ => unreachable!("unexpected tensor"),
        };
        debug_assert_eq!(values.len(), count);
        let bytes = values
            .into_iter()
            .flat_map(|value| value.to_le_bytes())
            .collect::<Vec<_>>();
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = if let Some(shard) = shards_by_hash.get(&hash) {
            shard.clone()
        } else {
            let shard = ShardSpec {
                id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
                bytes: bytes.len() as u64,
                hash,
            };
            sources.insert(shard.id.clone(), bytes);
            shards.push(shard.clone());
            shards_by_hash.insert(hash, shard.clone());
            shard
        };
        tensors.push(TensorSpec {
            name,
            shard: shard.id.clone(),
            offset: 0,
            len: shard.bytes,
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
    }
    let vocab = serde_json::to_vec(&vec![marker.to_owned(), "<eos>".to_owned()]).unwrap();
    let hash = *blake3::hash(&vocab).as_bytes();
    let shard = ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: vocab.len() as u64,
        hash,
    };
    shards.push(shard.clone());
    sources.insert(shard.id.clone(), vocab);
    let signed = sign_manifest(
        UnsignedManifest {
            name: "three-node-test".into(),
            config,
            shards,
            tensors,
            tokenizer: Some(TokenizerSpec {
                format: "cet-vocab-v1".into(),
                shard: shard.id.clone(),
                bytes: shard.bytes,
                hash: shard.hash,
                eos_token: 1,
            }),
        },
        &iroh_base::SecretKey::generate(),
    );
    (signed, sources)
}
