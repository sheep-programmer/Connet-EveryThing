use cet_model::{
    ModelConfig, Quantization, ShardSpec, TensorDtype, TensorSpec, TokenizerSpec, UnsignedManifest,
    sign_manifest, validate_manifest, verify_manifest,
};
use iroh_base::SecretKey;

fn manifest() -> UnsignedManifest {
    UnsignedManifest {
        name: "tiny".into(),
        config: ModelConfig {
            architecture: "cet_decoder_v1".into(),
            hidden_size: 32,
            intermediate_size: 64,
            layers: 1,
            attention_heads: 1,
            kv_heads: 1,
            head_dim: 32,
            vocab_size: 32,
            max_context: 16,
            rms_norm_eps: 1e-5,
            rope_theta: 10_000.0,
            experts: None,
        },
        shards: vec![ShardSpec {
            id: "01".repeat(32),
            bytes: 8448,
            hash: [1; 32],
        }],
        tensors: vec![
            tensor("token_embedding", 0, 4096, vec![32, 32]),
            tensor("layers.0.attn_norm", 4096, 128, vec![32]),
            tensor("output_head", 4224, 4096, vec![32, 32]),
            tensor("final_norm", 8320, 128, vec![32]),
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
fn signed_manifest_round_trip_and_tampering_are_detected() {
    let key = SecretKey::generate();
    let signed = sign_manifest(manifest(), &key);
    assert_eq!(verify_manifest(&signed).unwrap(), &manifest());

    let mut changed_payload = signed.clone();
    changed_payload.manifest.name.push('x');
    assert!(verify_manifest(&changed_payload).is_err());

    let mut changed_signature = signed.clone();
    changed_signature.signature[0] ^= 1;
    assert!(verify_manifest(&changed_signature).is_err());

    let mut changed_signer = signed;
    changed_signer.signer = *SecretKey::generate().public().as_bytes();
    assert!(verify_manifest(&changed_signer).is_err());
}

#[test]
fn tokenizer_must_be_signed_known_and_content_addressed() {
    let key = SecretKey::generate();
    let mut signed = sign_manifest(manifest(), &key);
    let shard = signed.manifest.shards[0].clone();
    signed.manifest.tokenizer = Some(TokenizerSpec {
        format: "cet-vocab-v1".into(),
        shard: shard.id.clone(),
        bytes: shard.bytes,
        hash: shard.hash,
        eos_token: 31,
    });
    signed.signature = key
        .sign(
            &[
                cet_model::MANIFEST_DOMAIN,
                &cet_model::canonical_manifest_bytes(&signed.manifest).unwrap(),
            ]
            .concat(),
        )
        .to_bytes();
    assert!(verify_manifest(&signed).is_ok());

    let mut unknown = signed.clone();
    unknown.manifest.tokenizer.as_mut().unwrap().format = "unknown".into();
    assert!(validate_manifest(&unknown.manifest).is_err());

    let mut missing = signed.clone();
    missing.manifest.tokenizer.as_mut().unwrap().shard = "02".repeat(32);
    assert!(validate_manifest(&missing.manifest).is_err());

    let mut wrong_bytes = signed.clone();
    wrong_bytes.manifest.tokenizer.as_mut().unwrap().bytes += 1;
    assert!(validate_manifest(&wrong_bytes.manifest).is_err());

    let mut wrong_hash = signed;
    wrong_hash.manifest.tokenizer.as_mut().unwrap().hash[0] ^= 1;
    assert!(validate_manifest(&wrong_hash.manifest).is_err());
}

#[test]
fn duplicate_names_and_missing_shards_are_rejected() {
    let mut duplicate_tensor = manifest();
    duplicate_tensor
        .tensors
        .push(duplicate_tensor.tensors[0].clone());
    assert!(validate_manifest(&duplicate_tensor).is_err());

    let mut duplicate_shard = manifest();
    duplicate_shard
        .shards
        .push(duplicate_shard.shards[0].clone());
    assert!(validate_manifest(&duplicate_shard).is_err());

    let mut missing_shard = manifest();
    missing_shard.tensors[0].shard = "02".repeat(32);
    assert!(validate_manifest(&missing_shard).is_err());
}

#[test]
fn dimensions_and_ranges_use_checked_arithmetic() {
    let mut zero_dimension = manifest();
    zero_dimension.tensors[0].shape = vec![32, 0];
    assert!(validate_manifest(&zero_dimension).is_err());

    let mut overflowing_dimension = manifest();
    overflowing_dimension.tensors[0].shape = vec![u32::MAX, u32::MAX];
    assert!(validate_manifest(&overflowing_dimension).is_err());

    let mut overflowing_range = manifest();
    overflowing_range.tensors[0].offset = u64::MAX - 3;
    assert!(validate_manifest(&overflowing_range).is_err());

    let mut outside_shard = manifest();
    outside_shard.tensors[0].offset = 5000;
    assert!(validate_manifest(&outside_shard).is_err());
}

#[test]
fn overlapping_tensor_ranges_are_rejected() {
    let mut manifest = manifest();
    manifest
        .tensors
        .push(tensor("layers.0.copy", 4160, 128, vec![32]));
    assert!(validate_manifest(&manifest).is_err());
}

#[test]
fn quantization_requires_complete_blocks_and_an_engine_dtype() {
    let mut invalid_q8 = manifest();
    invalid_q8.tensors[1].shape = vec![33];
    invalid_q8.tensors[1].len = 72;
    invalid_q8.tensors[1].quantization = Quantization::Q8;
    assert!(validate_manifest(&invalid_q8).is_err());

    let mut invalid_q4 = manifest();
    invalid_q4.tensors[1].shape = vec![33];
    invalid_q4.tensors[1].len = 40;
    invalid_q4.tensors[1].quantization = Quantization::Q4;
    assert!(validate_manifest(&invalid_q4).is_err());

    let mut f16 = manifest();
    f16.tensors[1].dtype = TensorDtype::F16;
    f16.tensors[1].len = 64;
    assert!(validate_manifest(&f16).is_err());
}

#[test]
fn tensor_count_is_bounded_before_validation_work_grows() {
    let mut manifest = manifest();
    for index in 0..4097 {
        manifest
            .tensors
            .push(tensor(&format!("layers.0.extra.{index}"), 0, 4, vec![1]));
    }
    assert!(validate_manifest(&manifest).is_err());
}

#[test]
fn head_dimension_overflow_is_an_error_not_a_panic() {
    let mut manifest = manifest();
    manifest.config.attention_heads = u32::MAX;
    manifest.config.kv_heads = 1;
    manifest.config.head_dim = u32::MAX;
    assert!(validate_manifest(&manifest).is_err());
}
