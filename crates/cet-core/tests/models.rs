use cet_api::{Command, Core, Query};
use cet_core::{LocalRuntime, ModelRepository, ShardChunk, StagePrefetch, prefetch_stage};
use cet_model::*;
use iroh_base::SecretKey;
use std::{collections::HashMap, fs, path::Path};
use tempfile::TempDir;

fn shard(bytes: &[u8]) -> ShardSpec {
    let hash = *blake3::hash(bytes).as_bytes();
    ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: bytes.len() as u64,
        hash,
    }
}

fn tensor(name: &str, shard: &ShardSpec) -> TensorSpec {
    TensorSpec {
        name: name.into(),
        shard: shard.id.clone(),
        offset: 0,
        len: shard.bytes,
        shape: vec![(shard.bytes / 4) as u32],
        dtype: TensorDtype::F32,
        quantization: Quantization::F32,
    }
}

fn fixture() -> (SignedManifest, HashMap<String, Vec<u8>>) {
    let common_bytes = [1.0_f32, 2.0, 3.0]
        .into_iter()
        .flat_map(f32::to_le_bytes)
        .collect::<Vec<_>>();
    let layer0_bytes = [4.0_f32, 5.0]
        .into_iter()
        .flat_map(f32::to_le_bytes)
        .collect::<Vec<_>>();
    let layer1_bytes = 6.0_f32.to_le_bytes().to_vec();
    let common = shard(&common_bytes);
    let layer0 = shard(&layer0_bytes);
    let layer1 = shard(&layer1_bytes);
    let manifest = UnsignedManifest {
        name: "prefetch-fixture".into(),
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
        shards: vec![common.clone(), layer0.clone(), layer1.clone()],
        tensors: vec![
            TensorSpec {
                name: "token_embedding".into(),
                shard: common.id.clone(),
                offset: 0,
                len: 4,
                shape: vec![1],
                dtype: TensorDtype::F32,
                quantization: Quantization::F32,
            },
            tensor("layers.0.attn_norm", &layer0),
            tensor("layers.1.attn_norm", &layer1),
            TensorSpec {
                name: "output_head".into(),
                shard: common.id.clone(),
                offset: 4,
                len: 4,
                shape: vec![1],
                dtype: TensorDtype::F32,
                quantization: Quantization::F32,
            },
            TensorSpec {
                name: "final_norm".into(),
                shard: common.id.clone(),
                offset: 8,
                len: 4,
                shape: vec![1],
                dtype: TensorDtype::F32,
                quantization: Quantization::F32,
            },
        ],
        tokenizer: None,
    };
    let sources = HashMap::from([
        (common.id, common_bytes),
        (layer0.id, layer0_bytes),
        (layer1.id, layer1_bytes),
    ]);
    (sign_manifest(manifest, &SecretKey::generate()), sources)
}

fn middle() -> StageSelection {
    StageSelection {
        layer_lo: 0,
        layer_hi: 1,
        holds_embed: false,
        holds_head: false,
    }
}

fn chunk(
    signed: &SignedManifest,
    package_id: &str,
    shard_id: &str,
    offset: u64,
    bytes: Vec<u8>,
) -> ShardChunk {
    let _ = signed;
    ShardChunk {
        model_id: package_id.into(),
        shard_id: shard_id.into(),
        offset,
        bytes,
    }
}

#[test]
fn prefetch_requests_only_stage_shards_and_resumes_acknowledged_offset() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let (signed, sources) = fixture();
    let selected = signed.manifest.stage_shards(&middle()).unwrap();
    assert_eq!(selected.len(), 1);
    let spec = &selected[0];
    let mut resume = store.resume_import(spec).unwrap();
    resume.push(&sources[&spec.id][..3]).unwrap();
    assert_eq!(resume.offset(), 3);
    drop(resume);

    let mut calls = Vec::new();
    let package_id = blake3::hash(&serde_json::to_vec(&signed).unwrap())
        .to_hex()
        .to_string();
    let report: StagePrefetch = prefetch_stage(
        &store,
        "node-a",
        &signed,
        &middle(),
        |source, model_id, shard_id, offset, limit| {
            assert_eq!(source, "node-a");
            assert_eq!(model_id, package_id);
            assert_eq!(shard_id, spec.id);
            assert!(limit <= 1024 * 1024);
            calls.push((shard_id.into(), offset));
            let end = offset as usize + limit as usize;
            Ok(chunk(
                &signed,
                model_id,
                shard_id,
                offset,
                sources[shard_id][offset as usize..end].to_vec(),
            ))
        },
    )
    .unwrap();
    assert_eq!(report.requested, vec![spec.id.clone()]);
    assert_eq!(report.resumed, vec![spec.id.clone()]);
    assert_eq!(report.bytes, spec.bytes - 3);
    assert_eq!(calls, vec![(spec.id.clone(), 3)]);
    assert_eq!(store.open_verified(&spec.id).unwrap().spec(), spec);
    for unrelated in signed
        .manifest
        .shards
        .iter()
        .filter(|shard| shard.id != spec.id)
    {
        assert!(store.open_verified(&unrelated.id).is_err());
    }
}

#[test]
fn prefetch_rejects_wrong_identity_offset_and_oversized_chunks() {
    let (signed, sources) = fixture();
    let spec = signed.manifest.stage_shards(&middle()).unwrap().remove(0);
    let package_id = blake3::hash(&serde_json::to_vec(&signed).unwrap())
        .to_hex()
        .to_string();
    for case in ["model", "shard", "offset", "oversized"] {
        let root = TempDir::new().unwrap();
        let store = ModelStore::open(root.path()).unwrap();
        let mut resume = store.resume_import(&spec).unwrap();
        resume.push(&sources[&spec.id][..3]).unwrap();
        drop(resume);
        let result = prefetch_stage(
            &store,
            "node-a",
            &signed,
            &middle(),
            |_source, model_id, shard_id, offset, _limit| {
                let mut response = chunk(
                    &signed,
                    model_id,
                    shard_id,
                    offset,
                    sources[shard_id][offset as usize..].to_vec(),
                );
                match case {
                    "model" => response.model_id = "wrong-model".into(),
                    "shard" => response.shard_id = "wrong-shard".into(),
                    "offset" => response.offset += 1,
                    "oversized" => response.bytes = vec![0; 1024 * 1024 + 1],
                    _ => unreachable!(),
                }
                assert_eq!(model_id, package_id);
                Ok(response)
            },
        );
        assert!(result.is_err(), "remote {case} substitution was accepted");
        assert_eq!(store.resume_import(&spec).unwrap().offset(), 3);
        assert!(store.open_verified(&spec.id).is_err());
    }
}

#[test]
fn model_listing_and_scoped_reads_never_expose_store_paths() {
    let root = TempDir::new().unwrap();
    let objects = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let repository = ModelRepository::new(store.clone());
    let (signed, sources) = fixture();
    for (id, bytes) in &sources {
        fs::write(objects.path().join(id), bytes).unwrap();
    }
    let package = repository
        .import_local(signed.clone(), objects.path())
        .unwrap();
    let listed = repository.list().unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].id, package.id());
    let encoded = serde_json::to_string(&listed).unwrap();
    assert!(!encoded.contains(root.path().to_str().unwrap()));
    assert!(!encoded.contains("objects"));
    assert!(!encoded.contains("manifests"));
    assert_eq!(repository.manifest(package.id()).unwrap(), signed);

    let spec = &signed.manifest.shards[0];
    let chunk = repository.read_chunk(package.id(), &spec.id, 4, 4).unwrap();
    assert_eq!(chunk.bytes, sources[&spec.id][4..8]);
    assert!(
        repository
            .read_chunk(package.id(), &spec.id, spec.bytes, 1)
            .is_err()
    );
    assert!(repository.read_chunk(package.id(), &spec.id, 0, 0).is_err());
    assert!(
        repository
            .read_chunk(package.id(), &spec.id, 0, 1024 * 1024 + 1)
            .is_err()
    );

    drop(package);
    let model_id = listed[0].id.clone();
    let _pin = store.pin_manifest(&model_id).unwrap();
    assert!(repository.remove(&model_id).is_err());
    drop(_pin);
    repository.remove(&model_id).unwrap();
    assert!(repository.list().unwrap().is_empty());
    assert!(!Path::new(objects.path()).join("unrelated").exists());
}

#[test]
fn runtime_model_commands_and_queries_use_bounded_repository() {
    let root = TempDir::new().unwrap();
    let objects = TempDir::new().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let (signed, sources) = fixture();
    for (id, bytes) in &sources {
        fs::write(objects.path().join(id), bytes).unwrap();
    }
    let pending = core.dispatch(Command::ModelImport {
        manifest: serde_json::to_vec(&signed).unwrap(),
        object_root: objects.path().to_string_lossy().into_owned(),
    });
    assert!(pending.ok, "{pending:?}");
    let approval_id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let imported = core.dispatch(Command::Approve { id: approval_id });
    assert!(imported.ok, "{imported:?}");
    let model_id = imported.data.unwrap()["model_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let listed = core.query(Query::ModelList);
    assert!(listed.ok, "{listed:?}");
    assert_eq!(listed.data.unwrap()["models"][0]["id"], model_id);
    let manifest = core.query(Query::ModelManifest {
        model_id: model_id.clone(),
    });
    assert!(manifest.ok, "{manifest:?}");
    assert!(!manifest.data.unwrap().to_string().contains("object_root"));
    let spec = &signed.manifest.shards[0];
    let chunk = core.query(Query::ModelShard {
        model_id: model_id.clone(),
        shard_id: spec.id.clone(),
        offset: 4,
        limit: 4,
    });
    assert!(chunk.ok, "{chunk:?}");
    assert_eq!(
        chunk.data.unwrap()["bytes"],
        serde_json::to_value(&sources[&spec.id][4..8]).unwrap()
    );

    let pending = core.dispatch(Command::ModelRemove {
        model_id: model_id.clone(),
    });
    let approval_id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(core.dispatch(Command::Approve { id: approval_id }).ok);
    assert_eq!(
        core.query(Query::ModelList).data.unwrap()["models"],
        serde_json::json!([])
    );
}
