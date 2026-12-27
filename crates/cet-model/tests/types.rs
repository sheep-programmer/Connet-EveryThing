use cet_model::{
    ExpertConfig, ModelConfig, Quantization, ShardSpec, SignedManifest, TensorDtype, TensorSpec,
    UnsignedManifest,
};

fn manifest() -> UnsignedManifest {
    UnsignedManifest {
        name: "tiny".into(),
        config: ModelConfig {
            architecture: "cet_decoder_v1".into(),
            hidden_size: 2,
            intermediate_size: 4,
            layers: 2,
            attention_heads: 2,
            kv_heads: 1,
            head_dim: 1,
            vocab_size: 8,
            max_context: 16,
            rms_norm_eps: 1e-5,
            rope_theta: 10_000.0,
            experts: None,
        },
        shards: vec![ShardSpec {
            id: "01".repeat(32),
            bytes: 32,
            hash: [1; 32],
        }],
        tensors: vec![
            tensor("token_embedding", 0, 8, vec![2]),
            tensor("layers.0.attn_norm", 8, 4, vec![1]),
            tensor("layers.1.attn_norm", 12, 4, vec![1]),
            tensor("output_head", 16, 12, vec![3]),
            tensor("final_norm", 28, 4, vec![1]),
        ],
        tokenizer: None,
    }
}

fn tensor(name: &str, offset: u64, len: u64, shape: Vec<u32>) -> TensorSpec {
    TensorSpec {
        name: name.into(),
        shard: "01".repeat(32),
        offset,
        len,
        shape,
        dtype: TensorDtype::F32,
        quantization: Quantization::F32,
    }
}

#[test]
fn manifest_json_uses_snake_case_for_fields_and_quantization() {
    let json = serde_json::to_value(manifest()).unwrap();
    assert_eq!(json["config"]["attention_heads"], 2);
    assert!(json["config"].get("attentionHeads").is_none());
    for quantization in [Quantization::F32, Quantization::Q8, Quantization::Q4] {
        let json = serde_json::to_value(quantization).unwrap();
        assert!(matches!(json.as_str(), Some("f32" | "q8" | "q4")));
    }
}

#[test]
fn a_zero_signature_is_rejected_before_cryptographic_verification() {
    let signed = SignedManifest {
        manifest: manifest(),
        signer: [2; 32],
        signature: [0; 64],
    };
    assert!(signed.validate_structure().is_err());
}

#[test]
fn descriptor_preserves_exact_layer_and_common_sizes() {
    let descriptor = manifest().descriptor().unwrap();
    assert_eq!(descriptor.layers, 2);
    assert_eq!(descriptor.layer_bytes, vec![4, 4]);
    assert_eq!(descriptor.embed_bytes, 8);
    assert_eq!(descriptor.head_bytes, 16);
    assert_eq!(descriptor.kv_bytes_per_token, 16);
    assert_eq!(descriptor.activation_bytes_per_token, 8);
    assert_eq!(descriptor.max_context, 16);
}

#[test]
fn moe_configuration_is_serializable() {
    let experts = ExpertConfig { count: 4, top_k: 2 };
    let json = serde_json::to_value(experts).unwrap();
    assert_eq!(json["count"], 4);
    assert_eq!(json["top_k"], 2);
}
