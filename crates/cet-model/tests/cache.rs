use cet_model::*;
use iroh_base::SecretKey;
use std::{collections::HashMap, io::Read, sync::Barrier, thread};
use tempfile::TempDir;

fn package(store: &ModelStore, value: f32) -> ModelPackage {
    let bytes = value.to_le_bytes().to_vec();
    let hash = *blake3::hash(&bytes).as_bytes();
    let spec = ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: 4,
        hash,
    };
    let tensor = |name: &str| TensorSpec {
        name: name.into(),
        shard: spec.id.clone(),
        offset: 0,
        len: 4,
        shape: vec![1],
        dtype: TensorDtype::F32,
        quantization: Quantization::F32,
    };
    // Each model has one non-overlapping layer/common shard; descriptor common tensors are added below.
    let common_bytes = [
        value.to_le_bytes(),
        value.to_le_bytes(),
        value.to_le_bytes(),
    ]
    .concat();
    let common_hash = *blake3::hash(&common_bytes).as_bytes();
    let common = ShardSpec {
        id: blake3::Hash::from_bytes(common_hash).to_hex().to_string(),
        bytes: 12,
        hash: common_hash,
    };
    let common_tensor = |name: &str, offset| TensorSpec {
        name: name.into(),
        shard: common.id.clone(),
        offset,
        len: 4,
        shape: vec![1],
        dtype: TensorDtype::F32,
        quantization: Quantization::F32,
    };
    let manifest = UnsignedManifest {
        name: format!("model-{value}"),
        config: ModelConfig {
            architecture: "cet_decoder_v1".into(),
            hidden_size: 1,
            intermediate_size: 1,
            layers: 1,
            attention_heads: 1,
            kv_heads: 1,
            head_dim: 1,
            vocab_size: 1,
            max_context: 1,
            rms_norm_eps: 1e-5,
            rope_theta: 10_000.0,
            experts: None,
        },
        shards: vec![spec.clone(), common.clone()],
        tensors: vec![
            tensor("layers.0.attn_norm"),
            common_tensor("token_embedding", 0),
            common_tensor("output_head", 4),
            common_tensor("final_norm", 8),
        ],
        tokenizer: None,
    };
    import_package(
        store,
        sign_manifest(manifest, &SecretKey::generate()),
        |spec| {
            if spec.id == common.id {
                Ok(common_bytes.clone())
            } else {
                Ok(bytes.clone())
            }
        },
    )
    .unwrap()
}

fn saved_sources(store: &ModelStore, package: &ModelPackage) -> HashMap<String, Vec<u8>> {
    package
        .manifest()
        .shards
        .iter()
        .map(|shard| {
            let mut bytes = Vec::new();
            store
                .open_verified(&shard.id)
                .unwrap()
                .read_to_end(&mut bytes)
                .unwrap();
            (shard.id.clone(), bytes)
        })
        .collect()
}

fn restore_package(
    store: &ModelStore,
    id: &str,
    signed: &SignedManifest,
    sources: &HashMap<String, Vec<u8>>,
) {
    if ModelPackage::open(store, id)
        .and_then(|package| package.verify_available())
        .is_err()
    {
        import_package(store, signed.clone(), |spec| Ok(sources[&spec.id].clone())).unwrap();
    }
}

#[test]
fn stage_pin_does_not_require_unrelated_layers() {
    let root = TempDir::new().unwrap();
    let source = ModelStore::open(root.path().join("source")).unwrap();
    let package = package(&source, 1.0);
    let layer = package
        .manifest()
        .tensors
        .iter()
        .find(|tensor| tensor.name == "layers.0.attn_norm")
        .unwrap()
        .shard
        .clone();
    let layer_spec = package
        .manifest()
        .shards
        .iter()
        .find(|shard| shard.id == layer)
        .unwrap()
        .clone();

    let store = ModelStore::open(root.path().join("partial")).unwrap();
    let published = store.publish_manifest(package.signed_manifest()).unwrap();
    let mut bytes = Vec::new();
    source
        .open_verified(&layer)
        .unwrap()
        .read_to_end(&mut bytes)
        .unwrap();
    store.import_shard(&layer_spec, bytes.chunks(1024)).unwrap();

    let pin = store
        .pin_stage(
            published.id(),
            &StageSelection {
                layer_lo: 0,
                layer_hi: 1,
                holds_embed: false,
                holds_head: false,
            },
        )
        .unwrap();
    assert_eq!(
        store.evict_to(0),
        Err(ModelError::CachePressure(
            "pinned model data exceeds the 0-byte cache budget".into()
        ))
    );
    drop(pin);
}

#[test]
fn package_references_and_duplicate_pins_survive_reopen_until_last_release() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let package = package(&store, 1.0);
    let id = package.id().to_owned();
    let duplicate = import_package(&store, package.signed_manifest().clone(), |spec| {
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut store.open_verified(&spec.id).unwrap(), &mut bytes)
            .unwrap();
        Ok(bytes)
    })
    .unwrap();
    let first = store.pin_manifest(&id).unwrap();
    let second = store.pin_manifest(&id).unwrap();
    drop(first);
    drop(package);
    drop(store);
    let reopened = ModelStore::open(root.path()).unwrap();
    assert!(matches!(
        reopened.evict_to(0),
        Err(ModelError::CachePressure(_))
    ));
    drop(second);
    drop(duplicate);
    reopened.evict_to(0).unwrap();
    assert!(ModelPackage::open(&reopened, &id).is_err());
}

#[test]
fn lru_eviction_does_not_cross_the_pinned_working_set() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let first = package(&store, 1.0);
    let first_id = first.id().to_owned();
    let second = package(&store, 2.0);
    let pinned = store.pin_manifest(second.id()).unwrap();
    store.evict_to(0).unwrap_err();
    drop(pinned);
    drop(second);
    drop(first);
    store.evict_to(0).unwrap_or_else(|error| {
        panic!(
            "{error}: {}",
            std::fs::read_to_string(root.path().join("cache.json")).unwrap()
        )
    });
    assert!(ModelPackage::open(&store, &first_id).is_err());
}

#[test]
#[cfg(unix)]
fn eviction_removes_only_regular_files_inside_the_store() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let outside = TempDir::new().unwrap();
    let target = outside.path().join("keep");
    std::fs::write(&target, b"keep").unwrap();
    #[cfg(unix)]
    {
        let package = package(&store, 3.0);
        let id = package.id().to_owned();
        for shard in &package.manifest().shards {
            std::fs::remove_file(root.path().join("objects").join(&shard.id)).unwrap();
            std::os::unix::fs::symlink(&target, root.path().join("objects").join(&shard.id))
                .unwrap();
        }
        drop(package);
        store.evict_to(0).unwrap();
        assert_eq!(std::fs::read(&target).unwrap(), b"keep");
        assert!(ModelPackage::open(&store, &id).is_err());
    }
}

#[test]
fn successful_pins_are_atomic_with_eviction() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let package = package(&store, 4.0);
    let id = package.id().to_owned();
    let signed = package.signed_manifest().clone();
    let sources = saved_sources(&store, &package);
    drop(package);

    for _ in 0..64 {
        let barrier = Barrier::new(3);
        let (pin, eviction) = thread::scope(|scope| {
            let pin = scope.spawn(|| {
                barrier.wait();
                store.pin_manifest(&id)
            });
            let eviction = scope.spawn(|| {
                barrier.wait();
                store.evict_to(0)
            });
            barrier.wait();
            (pin.join().unwrap(), eviction.join().unwrap())
        });
        if let Ok(pin) = pin {
            for shard in &signed.manifest.shards {
                store.open_verified(&shard.id).unwrap();
            }
            drop(pin);
        }
        assert!(eviction.is_ok() || matches!(eviction, Err(ModelError::CachePressure(_))));
        restore_package(&store, &id, &signed, &sources);
    }
}

#[test]
fn reopened_stores_do_not_lose_pin_reference_updates() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let package = package(&store, 5.0);
    let id = package.id().to_owned();
    drop(package);
    let stores = (0..16)
        .map(|_| ModelStore::open(root.path()).unwrap())
        .collect::<Vec<_>>();
    let barrier = Barrier::new(stores.len() + 1);
    let pins = thread::scope(|scope| {
        let handles = stores
            .iter()
            .map(|store| {
                scope.spawn(|| {
                    barrier.wait();
                    store.pin_manifest(&id)
                })
            })
            .collect::<Vec<_>>();
        barrier.wait();
        handles
            .into_iter()
            .map(|handle| handle.join().unwrap())
            .collect::<Vec<_>>()
    });
    let mut pins = pins.into_iter().collect::<Result<Vec<_>>>().unwrap();
    let last = pins.pop().unwrap();
    drop(pins);
    assert!(matches!(
        store.evict_to(0),
        Err(ModelError::CachePressure(_))
    ));
    drop(last);
}
