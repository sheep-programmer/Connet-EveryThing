use cet_engine::*;
use cet_model::*;
use iroh_base::SecretKey;
use std::collections::HashMap;

fn fixture(root: &std::path::Path) -> (ModelStore, ModelPackage) {
    let store = ModelStore::open(root).unwrap();
    let mut sources = HashMap::new();
    let mut shards = Vec::new();
    let mut tensors = Vec::new();
    for (name, values) in [
        ("token_embedding", vec![1.0_f32; 4]),
        ("layers.0.attn_norm", vec![2.0; 2]),
        ("layers.1.attn_norm", vec![3.0; 2]),
        ("output_head", vec![4.0; 4]),
        ("final_norm", vec![6.0; 2]),
        ("unrelated", vec![5.0; 32]),
    ] {
        let bytes: Vec<u8> = values
            .iter()
            .flat_map(|value| value.to_le_bytes())
            .collect();
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
        };
        tensors.push(TensorSpec {
            name: name.into(),
            shard: shard.id.clone(),
            offset: 0,
            len: shard.bytes,
            shape: if name == "unrelated" {
                vec![32]
            } else if name == "token_embedding" || name == "output_head" {
                vec![2, 2]
            } else {
                vec![values_len(name)]
            },
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
    }
    let signed = sign_manifest(
        UnsignedManifest {
            name: "stages".into(),
            config: ModelConfig {
                architecture: "cet_decoder_v1".into(),
                hidden_size: 2,
                intermediate_size: 2,
                layers: 2,
                attention_heads: 1,
                kv_heads: 1,
                head_dim: 2,
                vocab_size: 2,
                max_context: 8,
                rms_norm_eps: 1e-5,
                rope_theta: 10_000.0,
                experts: None,
            },
            shards,
            tensors,
            tokenizer: None,
        },
        &SecretKey::generate(),
    );
    let package =
        import_package(&store, signed, |spec| Ok(sources[spec.id.as_str()].clone())).unwrap();
    (store, package)
}
fn values_len(name: &str) -> u32 {
    if name.contains("norm") { 2 } else { 4 }
}
fn spec(package: &ModelPackage, lo: u32, hi: u32, embed: bool, head: bool) -> StageSpec {
    StageSpec {
        model_id: package.id().into(),
        config: package.manifest().config.clone(),
        layer_lo: lo,
        layer_hi: hi,
        holds_embed: embed,
        holds_head: head,
        max_context: 8,
    }
}

#[test]
fn stage_load_reads_only_selected_weight_bytes_and_keeps_a_pin() {
    let root = tempfile::TempDir::new().unwrap();
    let (store, package) = fixture(root.path());
    let engine = ReferenceEngine::new();
    let handle = engine
        .load(&store, spec(&package, 0, 1, true, false))
        .unwrap();
    assert_eq!(handle.loaded_bytes(), 24);
    assert!(handle.contains_tensor("token_embedding"));
    assert!(handle.contains_tensor("layers.0.attn_norm"));
    assert!(!handle.contains_tensor("layers.1.attn_norm"));
    assert!(!handle.contains_tensor("output_head"));
    assert!(!handle.contains_tensor("unrelated"));
    assert!(handle.has_store_pin());
    let caps = engine.probe();
    assert_eq!(caps.architectures, vec!["cet_decoder_v1"]);
    assert_eq!(
        caps.quantizations,
        vec![Quantization::F32, Quantization::Q8, Quantization::Q4]
    );
    assert!(!caps.accelerated);
}

#[test]
fn partial_stage_store_loads_without_full_model() {
    let root = tempfile::TempDir::new().unwrap();
    let (source, package) = fixture(root.path());
    let store = ModelStore::open(root.path().join("partial")).unwrap();
    let partial = store.publish_manifest(package.signed_manifest()).unwrap();
    let layer = package
        .manifest()
        .tensors
        .iter()
        .find(|tensor| tensor.name == "layers.0.attn_norm")
        .unwrap()
        .shard
        .clone();
    let shard_spec = package
        .manifest()
        .shards
        .iter()
        .find(|shard| shard.id == layer)
        .unwrap()
        .clone();
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut source.open_verified(&layer).unwrap(), &mut bytes).unwrap();
    store.import_shard(&shard_spec, bytes.chunks(1024)).unwrap();

    let engine = ReferenceEngine::new();
    let handle = engine
        .load(&store, spec(&partial, 0, 1, false, false))
        .unwrap();
    assert!(handle.has_store_pin());
    drop(handle);

    std::fs::remove_file(root.path().join("partial/objects").join(&layer)).unwrap();
    assert!(
        engine
            .load(&store, spec(&partial, 0, 1, false, false))
            .is_err()
    );
}

#[test]
fn invalid_ranges_and_missing_common_weights_are_rejected() {
    let root = tempfile::TempDir::new().unwrap();
    let (store, package) = fixture(root.path());
    let engine = ReferenceEngine::new();
    assert!(
        engine
            .load(&store, spec(&package, 1, 1, false, false))
            .is_err()
    );
    assert!(
        engine
            .load(&store, spec(&package, 0, 3, false, false))
            .is_err()
    );
    let mut modified = package.manifest().clone();
    modified
        .tensors
        .retain(|tensor| tensor.name != "token_embedding");
    let modified = import_package(
        &store,
        sign_manifest(modified, &SecretKey::generate()),
        |spec| {
            let mut bytes = Vec::new();
            std::io::Read::read_to_end(&mut store.open_verified(&spec.id).unwrap(), &mut bytes)
                .unwrap();
            Ok(bytes)
        },
    );
    assert!(modified.is_err());
}

#[test]
fn every_load_verifies_hashes_and_rejects_unsupported_configuration() {
    let root = tempfile::TempDir::new().unwrap();
    let (store, package) = fixture(root.path());
    let engine = ReferenceEngine::new();
    let shard = package
        .manifest()
        .tensors
        .iter()
        .find(|tensor| tensor.name == "layers.0.attn_norm")
        .unwrap()
        .shard
        .clone();
    std::fs::write(root.path().join("objects").join(&shard), vec![0; 8]).unwrap();
    assert!(
        engine
            .load(&store, spec(&package, 0, 1, false, false))
            .is_err()
    );
    let mut unsupported = spec(&package, 1, 2, false, false);
    unsupported.config.architecture = "unknown".into();
    assert!(engine.load(&store, unsupported).is_err());
    let mut context = spec(&package, 1, 2, false, false);
    context.max_context = 9;
    assert!(engine.load(&store, context).is_err());
}

#[test]
fn batch_caps_are_explicit_and_forward_is_not_yet_faked() {
    let root = tempfile::TempDir::new().unwrap();
    let (store, package) = fixture(root.path());
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(&store, spec(&package, 1, 2, false, false))
        .unwrap();
    assert_eq!(engine.probe().max_batch_sequences, 64);
    assert_eq!(engine.probe().max_batch_tokens, 4096);
    let batch = Batch {
        sequences: vec![Sequence {
            id: 1,
            start_position: 0,
            tokens: None,
            activations: Some(vec![0.0; 2]),
        }],
    };
    assert!(engine.forward(&mut handle, batch).is_err());
}

#[test]
fn head_loading_requires_final_norm_and_the_signed_vocab_shape() {
    let root = tempfile::TempDir::new().unwrap();
    let (store, package) = fixture(root.path());
    let stage = spec(&package, 1, 2, false, true);

    let mut missing = package.manifest().clone();
    missing.tensors.retain(|tensor| tensor.name != "final_norm");
    assert!(StageWeights::load(&store, &missing, &stage).is_err());

    let mut wrong = package.manifest().clone();
    wrong
        .tensors
        .iter_mut()
        .find(|tensor| tensor.name == "output_head")
        .unwrap()
        .shape = vec![1, 4];
    assert!(StageWeights::load(&store, &wrong, &stage).is_err());
}
