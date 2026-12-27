use cet_engine::{DecoderLayer, KvCache, StageWeights, silu};
use cet_model::{ExpertConfig, ModelConfig, Quantization, TensorDtype, TensorSpec};
use std::collections::BTreeMap;

fn config(experts: Option<ExpertConfig>) -> ModelConfig {
    ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 2,
        intermediate_size: 2,
        layers: 1,
        attention_heads: 1,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 2,
        max_context: 4,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts,
    }
}
fn tensor(shape: Vec<u32>, values: &[f32]) -> (TensorSpec, Vec<u8>) {
    (
        TensorSpec {
            name: String::new(),
            shard: "00".repeat(32),
            offset: 0,
            len: values.len() as u64 * 4,
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        },
        values
            .iter()
            .flat_map(|value| value.to_le_bytes())
            .collect(),
    )
}
fn dense_tensors() -> BTreeMap<String, (TensorSpec, Vec<u8>)> {
    let identity = [1.0, 0.0, 0.0, 1.0];
    let ones = [1.0, 1.0];
    [
        ("attn_norm", tensor(vec![2], &ones)),
        ("q_proj", tensor(vec![2, 2], &identity)),
        ("k_proj", tensor(vec![2, 2], &identity)),
        ("v_proj", tensor(vec![2, 2], &identity)),
        ("o_proj", tensor(vec![2, 2], &identity)),
        ("ffn_norm", tensor(vec![2], &ones)),
        ("gate_proj", tensor(vec![2, 2], &identity)),
        ("up_proj", tensor(vec![2, 2], &identity)),
        ("down_proj", tensor(vec![2, 2], &identity)),
    ]
    .into_iter()
    .map(|(name, tensor)| (name.into(), tensor))
    .collect()
}
fn layer(tensors: BTreeMap<String, (TensorSpec, Vec<u8>)>, config: ModelConfig) -> DecoderLayer {
    DecoderLayer::new(&config, 0, &StageWeights::from_tensors(tensors).unwrap()).unwrap()
}

#[test]
fn dense_layer_orders_attention_norm_ffn_and_residuals() {
    let layer = layer(dense_tensors(), config(None));
    let mut cache = KvCache::new(1, 1, 1, 2, 4).unwrap();
    let output = layer.forward(&[1.0, 0.0], 1, 0, &mut cache).unwrap();
    let normalized = 1.0 / (0.5 + 1e-5_f32).sqrt();
    assert_eq!(cache.values(0, 1).unwrap(), vec![vec![normalized, 0.0]]);
    let residual = 1.0 + normalized;
    let ffn_normalized = residual / (residual * residual / 2.0 + 1e-5_f32).sqrt();
    assert_eq!(
        output,
        vec![residual + silu(ffn_normalized) * ffn_normalized, 0.0]
    );
}

#[test]
fn moe_normalizes_top_two_router_weights_and_sums_experts() {
    let mut tensors = dense_tensors();
    tensors.insert("router".into(), tensor(vec![2, 2], &[0.0, 0.0, 0.0, 0.0]));
    tensors.insert(
        "experts.0.gate_proj".into(),
        tensor(vec![2, 2], &[1.0, 0.0, 0.0, 1.0]),
    );
    tensors.insert(
        "experts.0.up_proj".into(),
        tensor(vec![2, 2], &[1.0, 0.0, 0.0, 1.0]),
    );
    tensors.insert(
        "experts.0.down_proj".into(),
        tensor(vec![2, 2], &[1.0, 0.0, 0.0, 1.0]),
    );
    tensors.insert(
        "experts.1.gate_proj".into(),
        tensor(vec![2, 2], &[1.0, 0.0, 0.0, 1.0]),
    );
    tensors.insert(
        "experts.1.up_proj".into(),
        tensor(vec![2, 2], &[1.0, 0.0, 0.0, 1.0]),
    );
    tensors.insert(
        "experts.1.down_proj".into(),
        tensor(vec![2, 2], &[3.0, 0.0, 0.0, 3.0]),
    );
    let layer = layer(tensors, config(Some(ExpertConfig { count: 2, top_k: 2 })));
    let mut cache = KvCache::new(1, 1, 1, 2, 4).unwrap();
    let output = layer.forward(&[1.0, 0.0], 1, 0, &mut cache).unwrap();
    let normalized = 1.0 / (0.5 + 1e-5_f32).sqrt();
    let residual = 1.0 + normalized;
    let ffn_normalized = residual / (residual * residual / 2.0 + 1e-5_f32).sqrt();
    let expert = silu(ffn_normalized) * ffn_normalized;
    let expected = residual + (0.5 * expert + 0.5 * (3.0 * expert));
    assert!(
        (output[0] - expected).abs() < 1e-5,
        "output={output:?}, expected={expected}"
    );
    assert_eq!(output[1], 0.0);
}

#[test]
fn missing_duplicate_wrong_shapes_and_invalid_moe_fail_at_load() {
    let mut missing = dense_tensors();
    missing.remove("q_proj");
    assert!(
        StageWeights::from_tensors(missing)
            .and_then(|weights| DecoderLayer::new(&config(None), 0, &weights))
            .is_err()
    );
    let mut wrong = dense_tensors();
    wrong.insert("q_proj".into(), tensor(vec![1, 2], &[1.0, 0.0]));
    assert!(
        StageWeights::from_tensors(wrong)
            .and_then(|weights| DecoderLayer::new(&config(None), 0, &weights))
            .is_err()
    );
    assert!(
        DecoderLayer::new(
            &config(Some(ExpertConfig { count: 0, top_k: 1 })),
            0,
            &StageWeights::from_tensors(dense_tensors()).unwrap()
        )
        .is_err()
    );
    assert!(
        DecoderLayer::new(
            &config(Some(ExpertConfig { count: 2, top_k: 3 })),
            0,
            &StageWeights::from_tensors(dense_tensors()).unwrap()
        )
        .is_err()
    );
}

#[test]
fn inconsistent_attention_geometry_is_rejected_before_rope_slicing() {
    let mut config = config(None);
    config.attention_heads = 2;
    assert!(
        DecoderLayer::new(
            &config,
            0,
            &StageWeights::from_tensors(dense_tensors()).unwrap()
        )
        .is_err()
    );
}
