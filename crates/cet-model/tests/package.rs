use cet_model::*;
use iroh_base::SecretKey;
use std::{cell::Cell, collections::HashMap};
use tempfile::TempDir;

fn shard(bytes: &[u8]) -> ShardSpec {
    let hash = *blake3::hash(bytes).as_bytes();
    ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: bytes.len() as u64,
        hash,
    }
}

fn tensor(name: &str, shard: &ShardSpec, offset: u64) -> TensorSpec {
    TensorSpec {
        name: name.into(),
        shard: shard.id.clone(),
        offset,
        len: 4,
        shape: vec![1],
        dtype: TensorDtype::F32,
        quantization: Quantization::F32,
    }
}

fn fixture() -> (UnsignedManifest, HashMap<String, Vec<u8>>) {
    let common_bytes = [
        1.0_f32.to_le_bytes(),
        3.0_f32.to_le_bytes(),
        4.0_f32.to_le_bytes(),
    ]
    .concat();
    let layer_bytes = [2.0_f32.to_le_bytes(), 2.0_f32.to_le_bytes()].concat();
    let common = shard(&common_bytes);
    let layer = shard(&layer_bytes);
    let manifest = UnsignedManifest {
        name: "package".into(),
        config: ModelConfig {
            architecture: "cet_decoder_v1".into(),
            hidden_size: 1,
            intermediate_size: 1,
            layers: 2,
            attention_heads: 1,
            kv_heads: 1,
            head_dim: 1,
            vocab_size: 1,
            max_context: 8,
            rms_norm_eps: 1e-5,
            rope_theta: 10_000.0,
            experts: None,
        },
        shards: vec![common.clone(), layer.clone()],
        tensors: vec![
            tensor("token_embedding", &common, 0),
            tensor("layers.0.attn_norm", &layer, 0),
            tensor("layers.1.attn_norm", &layer, 4),
            tensor("output_head", &common, 4),
            tensor("final_norm", &common, 8),
        ],
        tokenizer: None,
    };
    let sources = HashMap::from([(common.id, common_bytes), (layer.id, layer_bytes.to_vec())]);
    (manifest, sources)
}

#[test]
fn package_deduplicates_shared_shards_and_projects_exact_planner_sizes() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let (manifest, mut sources) = fixture();
    let calls = Cell::new(0);
    let package = import_package(
        &store,
        sign_manifest(manifest, &SecretKey::generate()),
        |spec| {
            calls.set(calls.get() + 1);
            Ok(sources.remove(&spec.id).expect("source requested once"))
        },
    )
    .unwrap();
    assert_eq!(calls.get(), 2);
    assert!(sources.is_empty());
    package.verify_available().unwrap();
    assert_eq!(
        package.descriptor().unwrap(),
        cet_plan::ModelDescriptor {
            name: "package".into(),
            layers: 2,
            layer_bytes: vec![4, 4],
            embed_bytes: 4,
            head_bytes: 8,
            kv_bytes_per_token: 16,
            activation_bytes_per_token: 4,
            max_context: 8,
        }
    );
    let reopened = ModelPackage::open(&store, package.id()).unwrap();
    assert_eq!(reopened.manifest(), package.manifest());
}

#[test]
fn missing_shards_abort_availability_and_publication() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let (manifest, mut sources) = fixture();
    sources.values_mut().next().unwrap().clear();
    assert!(
        import_package(
            &store,
            sign_manifest(manifest, &SecretKey::generate()),
            |spec| {
                sources
                    .get(&spec.id)
                    .cloned()
                    .ok_or_else(|| ModelError::invalid("missing"))
            }
        )
        .is_err()
    );
    assert_eq!(
        std::fs::read_dir(root.path().join("manifests"))
            .unwrap()
            .count(),
        0
    );
}

#[test]
fn invalid_signatures_never_call_a_shard_source() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let (manifest, sources) = fixture();
    let mut signed = sign_manifest(manifest, &SecretKey::generate());
    signed.manifest.name.push_str("tampered");
    let called = Cell::new(false);
    assert!(
        import_package(&store, signed, |_| {
            called.set(true);
            Ok(Vec::new())
        })
        .is_err()
    );
    assert!(!called.get());
    drop(sources);
}
