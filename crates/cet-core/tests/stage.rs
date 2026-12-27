use cet_core::{ModelRepository, PrefixKey, StageMetrics, StagePrefixStore, StageRuntime, now_ms};
use cet_engine::{Batch, Sequence, StageSpec};
use cet_fabric::frame::RunId;
use cet_fabric::grant::FabricGrant;
use cet_model::*;
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicI64, Ordering},
    },
};
use tempfile::TempDir;

struct TinyModel {
    _root: TempDir,
    store: ModelStore,
    package: ModelPackage,
}

fn tiny_model() -> TinyModel {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 2,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 3,
        max_context: 8,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let mut descriptions = vec![
        ("token_embedding".to_owned(), vec![3, 4], 12),
        ("output_head".to_owned(), vec![3, 4], 12),
        ("final_norm".to_owned(), vec![4], 4),
    ];
    for layer in 0..2 {
        for (name, shape, count) in [
            ("attn_norm", vec![4], 4),
            ("q_proj", vec![4, 4], 16),
            ("k_proj", vec![2, 4], 8),
            ("v_proj", vec![2, 4], 8),
            ("o_proj", vec![4, 4], 16),
            ("ffn_norm", vec![4], 4),
            ("gate_proj", vec![4, 4], 16),
            ("up_proj", vec![4, 4], 16),
            ("down_proj", vec![4, 4], 16),
        ] {
            descriptions.push((format!("layers.{layer}.{name}"), shape, count));
        }
    }
    let mut shards = Vec::new();
    let mut tensors = Vec::new();
    let mut sources = HashMap::new();
    for (salt, (name, shape, count)) in descriptions.into_iter().enumerate() {
        let bytes = (0..count)
            .flat_map(|index| (index as f32 / 100.0 + salt as f32 / 1000.0).to_le_bytes())
            .collect::<Vec<_>>();
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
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
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
    }
    let package = import_package(
        &store,
        sign_manifest(
            UnsignedManifest {
                name: "stage-test".into(),
                config,
                shards,
                tensors,
                tokenizer: None,
            },
            &iroh_base::SecretKey::generate(),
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

fn grant(model: &TinyModel, run: RunId, stage: u16) -> (FabricGrant, cet_net::EndpointId) {
    let _ = model;
    let coordinator = cet_net::SecretKey::generate().public();
    let now = now_ms();
    (
        FabricGrant {
            run,
            stage,
            coordinator,
            upstream: None,
            downstream: None,
            issued_at_ms: now,
            expires_at_ms: now + 60_000,
            max_bytes_per_s: None,
            max_memory_bytes: 64 * 1024 * 1024,
        },
        coordinator,
    )
}

fn spec(model: &TinyModel) -> StageSpec {
    StageSpec {
        model_id: model.package.id().into(),
        config: model.package.manifest().config.clone(),
        layer_lo: 0,
        layer_hi: 1,
        holds_embed: true,
        holds_head: false,
        max_context: 8,
    }
}

fn prefix_key(run: RunId, model: &TinyModel, tenant: &str, hash: String) -> PrefixKey {
    PrefixKey {
        run,
        model: model.package.id().into(),
        tenant: tenant.into(),
        stage: 0,
        hash,
    }
}

#[test]
fn stage_prepare_load_warm_forward_uses_only_local_grant() {
    let source = tiny_model();
    let target_root = TempDir::new().unwrap();
    let target = ModelStore::open(target_root.path()).unwrap();
    let runtime = StageRuntime::new(target, cet_fabric::grant::GrantTable::new());
    let run = RunId([5; 16]);
    let (local_grant, coordinator) = grant(&source, run, 0);
    let signed = source.package.signed_manifest().clone();
    let selection = spec(&source).selection();
    let repository = Arc::new(ModelRepository::new(source.store.clone()));
    let source_id = source.package.id().to_owned();
    let prepare = |runtime: &StageRuntime, coordinator| {
        let repository = repository.clone();
        let source_id = source_id.clone();
        runtime.prepare(
            run,
            0,
            coordinator,
            "source-a",
            &signed,
            &selection,
            move |_source, model, shard, offset, limit| {
                assert_eq!(model, source_id.as_str());
                repository.read_chunk(model, shard, offset, limit)
            },
        )
    };
    let wrong_coordinator = cet_net::SecretKey::generate().public();
    assert!(prepare(&runtime, wrong_coordinator).is_err());
    runtime.join(local_grant.clone(), "source-a").unwrap();
    assert!(prepare(&runtime, wrong_coordinator).is_err());
    let report = prepare(&runtime, coordinator).unwrap();
    assert_eq!(
        report.requested,
        signed
            .manifest
            .stage_shards(&selection)
            .unwrap()
            .iter()
            .map(|s| s.id.clone())
            .collect::<Vec<_>>()
    );
    runtime.load(run, 0, coordinator, spec(&source)).unwrap();
    runtime.warm(run, 0, coordinator).unwrap();
    let metrics: StageMetrics = runtime.metrics(run, 0).unwrap();
    assert!(metrics.loaded_bytes > 0);
    assert_eq!(metrics.kv_bytes, 0);
    let output = runtime
        .forward(
            run,
            0,
            coordinator,
            Batch {
                sequences: vec![Sequence {
                    id: 7,
                    start_position: 0,
                    tokens: Some(vec![0]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    assert_eq!(output.sequences[0].values.len(), 4);
    let key = prefix_key(run, &source, "tenant-a", "44".repeat(32));
    assert!(runtime.save_prefix_at(&key, 7, 2, now_ms()).is_err());
    assert!(!runtime.prefix_available(&key));
    runtime.save_prefix_at(&key, 7, 1, now_ms()).unwrap();
    runtime.release(run, 0, 7).unwrap();
    assert_eq!(runtime.metrics(run, 0).unwrap().kv_bytes, 0);
    runtime.restore_prefix(&key, 8, now_ms()).unwrap();
    assert_eq!(runtime.metrics(run, 0).unwrap().sequences, 1);
    runtime.release(run, 0, 8).unwrap();
    assert_eq!(runtime.metrics(run, 0).unwrap().kv_bytes, 0);
    assert!(
        runtime
            .forward(run, 1, coordinator, Batch { sequences: vec![] })
            .is_err()
    );
    assert!(
        runtime
            .forward(RunId([9; 16]), 0, coordinator, Batch { sequences: vec![] })
            .is_err()
    );
    runtime.stop(run, 0, coordinator).unwrap();
    assert!(runtime.metrics(run, 0).is_err());

    let memory_run = RunId([10; 16]);
    let (mut memory_grant, memory_coordinator) = grant(&source, memory_run, 0);
    memory_grant.max_memory_bytes = 1;
    runtime.join(memory_grant, "source-a").unwrap();
    assert!(
        runtime
            .load(memory_run, 0, memory_coordinator, spec(&source))
            .is_err()
    );
    runtime.stop(memory_run, 0, memory_coordinator).unwrap();

    let registered_run = RunId([11; 16]);
    let (mut registered_grant, registered_coordinator) = grant(&source, registered_run, 0);
    registered_grant.max_memory_bytes = 1;
    runtime.join(registered_grant, "source-a").unwrap();
    runtime
        .remember_selection(registered_run, 0, source.package.id(), selection)
        .unwrap();
    assert!(
        runtime
            .load_registered(registered_run, 0, registered_coordinator)
            .is_err()
    );
    assert!(
        runtime.metrics(registered_run, 0).is_err(),
        "over-budget registered load must unload the handle"
    );
    runtime
        .stop(registered_run, 0, registered_coordinator)
        .unwrap();
}

#[test]
fn prefix_snapshots_honor_budget_lru_and_identity() {
    let model = tiny_model();
    let run = RunId([6; 16]);
    let store = StagePrefixStore::new(100);
    let a = prefix_key(run, &model, "tenant-a", "11".repeat(32));
    let b = prefix_key(run, &model, "tenant-b", "22".repeat(32));
    store.put(a.clone(), vec![1; 60], 1).unwrap();
    store.put(b.clone(), vec![2; 60], 2).unwrap();
    assert!(store.get(&a, 3).is_none());
    assert_eq!(store.get(&b, 3).unwrap(), vec![2; 60]);
    let mut wrong = b.clone();
    wrong.tenant = "tenant-a".into();
    assert!(store.get(&wrong, 4).is_none());
    assert!(store.put(a.clone(), vec![0; 101], 5).is_err());
    store.evict(run);
    assert!(store.get(&b, 6).is_none());
}

#[test]
fn coordinator_timeout_unloads_and_clears_kv() {
    let model = tiny_model();
    let clock = Arc::new(AtomicI64::new(10_000));
    let runtime =
        StageRuntime::with_clock(model.store.clone(), cet_fabric::grant::GrantTable::new(), {
            let clock = clock.clone();
            move || clock.load(Ordering::SeqCst)
        });
    let run = RunId([7; 16]);
    let (mut local_grant, coordinator) = grant(&model, run, 0);
    local_grant.issued_at_ms = 10_000;
    local_grant.expires_at_ms = 70_000;
    runtime.join(local_grant, "source-a").unwrap();
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    runtime
        .forward(
            run,
            0,
            coordinator,
            Batch {
                sequences: vec![Sequence {
                    id: 7,
                    start_position: 0,
                    tokens: Some(vec![0]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    let key = prefix_key(run, &model, "tenant-a", "33".repeat(32));
    runtime.save_prefix(&key, 7, 1).unwrap();
    assert!(runtime.prefix_available(&key));
    clock.store(11_000, Ordering::SeqCst);
    runtime
        .heartbeat(run, 0, coordinator, clock.load(Ordering::SeqCst))
        .unwrap();
    clock.store(24_999, Ordering::SeqCst);
    runtime.maintain(clock.load(Ordering::SeqCst)).unwrap();
    assert!(runtime.metrics(run, 0).is_ok());
    clock.store(26_000, Ordering::SeqCst);
    runtime.maintain(clock.load(Ordering::SeqCst)).unwrap();
    assert!(runtime.metrics(run, 0).is_err());
    assert!(!runtime.prefix_available(&key));
}

#[test]
fn configured_kv_budget_limits_live_stage_memory() {
    let model = tiny_model();
    let runtime = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    runtime.set_kv_budget_bytes(1).unwrap();
    let run = RunId([92; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);
    runtime.join(local_grant, "source-a").unwrap();
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    let error = runtime.forward(
        run,
        0,
        coordinator,
        Batch {
            sequences: vec![Sequence {
                id: 1,
                start_position: 0,
                tokens: Some(vec![0]),
                activations: None,
            }],
        },
    );
    assert!(error.is_err());
    assert!(error.unwrap_err().to_string().contains("KV"));
}

#[test]
fn stopping_one_stage_preserves_other_grants_on_the_same_node() {
    let model = tiny_model();
    let grants = Arc::new(cet_fabric::grant::GrantTable::new());
    let runtime = StageRuntime::new(model.store.clone(), grants.clone());
    let run = RunId([91; 16]);
    let (first, coordinator) = grant(&model, run, 0);
    let (second, _) = grant(&model, run, 1);
    runtime.join(first, "source-a").unwrap();
    runtime.join(second, "source-a").unwrap();
    runtime.stop(run, 0, coordinator).unwrap();
    let active = grants.active(now_ms());
    assert!(!active.iter().any(|grant| grant.stage == 0));
    assert!(active.iter().any(|grant| grant.stage == 1));
}

fn prepared_stage(run: RunId) -> (StageRuntime, TinyModel, TempDir, cet_net::EndpointId) {
    let source = tiny_model();
    let target_root = TempDir::new().unwrap();
    let target = ModelStore::open(target_root.path()).unwrap();
    let runtime = StageRuntime::new(target, cet_fabric::grant::GrantTable::new());
    let (local_grant, coordinator) = grant(&source, run, 0);
    runtime.join(local_grant, "source-a").unwrap();
    let signed = source.package.signed_manifest().clone();
    let selection = spec(&source).selection();
    let repository = Arc::new(ModelRepository::new(source.store.clone()));
    let source_id = source.package.id().to_owned();
    runtime
        .prepare(
            run,
            0,
            coordinator,
            "source-a",
            &signed,
            &selection,
            move |_source, model, shard, offset, limit| {
                assert_eq!(model, source_id.as_str());
                repository.read_chunk(model, shard, offset, limit)
            },
        )
        .unwrap();
    runtime.load(run, 0, coordinator, spec(&source)).unwrap();
    (runtime, source, target_root, coordinator)
}

#[test]
fn stage_metrics_report_forward_counts_and_last_duration() {
    let run = RunId([12; 16]);
    let (runtime, _source, _target_root, coordinator) = prepared_stage(run);
    assert_eq!(runtime.metrics(run, 0).unwrap().forwards, 0);
    runtime.warm(run, 0, coordinator).unwrap();
    let batch = |id: u64| Batch {
        sequences: vec![Sequence {
            id,
            start_position: 0,
            tokens: Some(vec![0, 1]),
            activations: None,
        }],
    };
    runtime.forward(run, 0, coordinator, batch(1)).unwrap();
    runtime.forward(run, 0, coordinator, batch(2)).unwrap();
    let metrics = runtime.metrics(run, 0).unwrap();
    assert_eq!(metrics.forwards, 3);
    assert_eq!(metrics.tokens, 4);
    assert!(metrics.last_forward_ms >= 1);
}

#[test]
fn failed_forward_does_not_increment_metrics() {
    let run = RunId([13; 16]);
    let (runtime, _source, _target_root, coordinator) = prepared_stage(run);
    let batch = Batch {
        sequences: vec![Sequence {
            id: 1,
            start_position: 0,
            tokens: Some(vec![0]),
            activations: None,
        }],
    };
    runtime.forward(run, 0, coordinator, batch.clone()).unwrap();
    let stranger = cet_net::SecretKey::generate().public();
    assert!(runtime.forward(run, 0, stranger, batch).is_err());
    let metrics = runtime.metrics(run, 0).unwrap();
    assert_eq!(metrics.forwards, 1);
    assert_eq!(metrics.tokens, 1);
}

#[test]
fn metrics_disappear_after_stop() {
    let run = RunId([14; 16]);
    let (runtime, _source, _target_root, coordinator) = prepared_stage(run);
    runtime.stop(run, 0, coordinator).unwrap();
    assert!(runtime.metrics(run, 0).is_err());
}

/// In-memory spill store with an optional failure switch for the load path.
#[derive(Clone, Default)]
struct MemSpill {
    blobs: Arc<std::sync::Mutex<HashMap<u64, Vec<u8>>>>,
    next: Arc<AtomicI64>,
    fail_load: Arc<std::sync::atomic::AtomicBool>,
}

impl cet_core::KvSpillStore for MemSpill {
    fn store(&mut self, bytes: &[u8]) -> anyhow::Result<Vec<u8>> {
        let id = self.next.fetch_add(1, Ordering::SeqCst) as u64;
        self.blobs.lock().unwrap().insert(id, bytes.to_vec());
        Ok(id.to_le_bytes().to_vec())
    }
    fn load(&mut self, handle: &[u8]) -> anyhow::Result<Vec<u8>> {
        if self.fail_load.load(Ordering::SeqCst) {
            anyhow::bail!("lender unreachable");
        }
        let id = u64::from_le_bytes(handle.try_into()?);
        self.blobs
            .lock()
            .unwrap()
            .get(&id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("block {id} is gone"))
    }
    fn forget(&mut self, handle: &[u8]) {
        if let Ok(id) = <[u8; 8]>::try_from(handle) {
            self.blobs.lock().unwrap().remove(&u64::from_le_bytes(id));
        }
    }
}

fn step(sequence: u64, start: u64, tokens: Vec<u32>) -> Batch {
    Batch {
        sequences: vec![Sequence {
            id: sequence,
            start_position: start,
            tokens: Some(tokens),
            activations: None,
        }],
    }
}

#[test]
fn spilled_sequences_continue_exactly_as_if_they_never_left() {
    let model = tiny_model();
    let run = RunId([81; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);

    // Control: a budget large enough that nothing ever spills.
    let control = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    control.join(local_grant.clone(), "source-a").unwrap();
    control.load(run, 0, coordinator, spec(&model)).unwrap();

    // Tight: this stage holds one layer, so a 3-token sequence exports to 92 bytes and each
    // further token adds 16. A budget of 116 fits one 3-token sequence (and a 4-token one) but
    // not a 3-token and a 2-token sequence together, so the second one forces a spill.
    let tight = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    let store = MemSpill::default();
    tight.set_kv_budget_bytes(116).unwrap();
    tight.set_kv_spill(Box::new(store.clone())).unwrap();
    tight.join(local_grant, "source-a").unwrap();
    tight.load(run, 0, coordinator, spec(&model)).unwrap();

    let script = [
        (1, 0, vec![0, 1, 2]),
        (2, 0, vec![2, 1]),
        (1, 3, vec![1]),
        (2, 2, vec![0]),
    ];
    for (sequence, start, tokens) in script {
        let expected = control
            .forward(run, 0, coordinator, step(sequence, start, tokens.clone()))
            .unwrap();
        let actual = tight
            .forward(run, 0, coordinator, step(sequence, start, tokens))
            .unwrap();
        assert_eq!(actual, expected, "sequence {sequence} at {start}");
    }
    // The test is only meaningful if spilling really happened, in both directions.
    assert!(
        store.next.load(Ordering::SeqCst) >= 3,
        "expected several spills"
    );
    assert!(
        store.blobs.lock().unwrap().len() <= 2,
        "blobs are released once their sequence is back on the stage"
    );
}

#[test]
fn a_spilled_sequence_that_cannot_be_restored_is_an_error_not_a_silent_restart() {
    let model = tiny_model();
    let run = RunId([82; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);
    let runtime = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    let store = MemSpill::default();
    runtime.set_kv_budget_bytes(116).unwrap();
    runtime.set_kv_spill(Box::new(store.clone())).unwrap();
    runtime.join(local_grant, "source-a").unwrap();
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();

    runtime
        .forward(run, 0, coordinator, step(1, 0, vec![0, 1, 2]))
        .unwrap();
    // Sequence 2 needs the room, so sequence 1 is spilled.
    runtime
        .forward(run, 0, coordinator, step(2, 0, vec![2, 1]))
        .unwrap();
    assert_eq!(runtime.metrics(run, 0).unwrap().spilled, 1);

    // The external copy becomes unreadable: continuing sequence 1 must fail loudly.
    store.fail_load.store(true, Ordering::SeqCst);
    let error = runtime
        .forward(run, 0, coordinator, step(1, 3, vec![1]))
        .unwrap_err()
        .to_string();
    assert!(error.contains("需要重新计算"), "{error}");
}

#[test]
fn a_tight_budget_without_a_spill_store_still_refuses_the_batch() {
    let model = tiny_model();
    let run = RunId([83; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);
    let runtime = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    runtime.set_kv_budget_bytes(116).unwrap();
    runtime.join(local_grant, "source-a").unwrap();
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    runtime
        .forward(run, 0, coordinator, step(1, 0, vec![0, 1, 2]))
        .unwrap();
    let error = runtime
        .forward(run, 0, coordinator, step(2, 0, vec![2, 1]))
        .unwrap_err()
        .to_string();
    assert!(error.contains("KV"), "{error}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_spilled_sequence_round_trips_through_a_paired_lender_over_quic() {
    use cet_memx::{Key, Lender, MEMX_ALPN, Peer, RemoteKvSpill, RemotePool, lender_service};
    use std::collections::HashMap as Map;

    // A lender paired with this owner, on a real QUIC connection.
    let server = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let owner = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let lender = Arc::new(Lender::new(16 * 1024 * 1024));
    let paired = owner.id();
    let server_task = tokio::spawn(cet_net::serve_mesh_with_services(
        server.clone(),
        Arc::new(move |id| id == paired),
        Arc::new(|_, _| panic!("no control calls here")),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        Map::from([(MEMX_ALPN, lender_service(lender.clone()))]),
    ));
    let pool = Arc::new(
        RemotePool::new(
            Key::generate().unwrap(),
            vec![Peer::Mesh {
                endpoint: owner.clone(),
                address: server.addr(),
            }],
            1,
        )
        .unwrap(),
    );

    let model = tiny_model();
    let run = RunId([84; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);
    let control = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    control.join(local_grant.clone(), "source-a").unwrap();
    control.load(run, 0, coordinator, spec(&model)).unwrap();

    let tight = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    tight.set_kv_budget_bytes(116).unwrap();
    tight
        .set_kv_spill(Box::new(RemoteKvSpill::new(
            tokio::runtime::Handle::current(),
            pool.clone(),
            cet_memx::DEFAULT_CHUNK_BYTES,
        )))
        .unwrap();
    tight.join(local_grant, "source-a").unwrap();
    tight.load(run, 0, coordinator, spec(&model)).unwrap();

    for (sequence, start, tokens) in [
        (1, 0, vec![0, 1, 2]),
        (2, 0, vec![2, 1]),
        (1, 3, vec![1]),
        (2, 2, vec![0]),
    ] {
        let expected = control
            .forward(run, 0, coordinator, step(sequence, start, tokens.clone()))
            .unwrap();
        let actual = tight
            .forward(run, 0, coordinator, step(sequence, start, tokens))
            .unwrap();
        assert_eq!(actual, expected, "sequence {sequence} at {start}");
    }
    // The spilled KV really went to the lender, as ciphertext it could not read.
    assert!(lender.used(&owner.id().to_string()) > 0);
    // After the script one sequence is still on the lender, the other is on the stage.
    assert_eq!(tight.metrics(run, 0).unwrap().spilled, 1);
    server_task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_spilled_sequence_survives_the_loss_of_one_of_two_lenders() {
    use cet_memx::{Key, Lender, MEMX_ALPN, Peer, RemoteKvSpill, RemotePool, lender_service};
    use std::collections::HashMap as Map;

    let owner = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let paired = owner.id();
    let mut servers = Vec::new();
    let mut peers = Vec::new();
    for _ in 0..2 {
        let server = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap();
        let lender = Arc::new(Lender::new(16 * 1024 * 1024));
        let task = tokio::spawn(cet_net::serve_mesh_with_services(
            server.clone(),
            Arc::new(move |id| id == paired),
            Arc::new(|_, _| panic!("no control calls here")),
            None,
            Arc::new(cet_net::PairRateLimiter::default_limits()),
            Map::from([(MEMX_ALPN, lender_service(lender.clone()))]),
        ));
        peers.push(Peer::Mesh {
            endpoint: owner.clone(),
            address: server.addr(),
        });
        servers.push((server, task, lender));
    }
    // Two copies of everything: either lender alone is enough.
    let pool = Arc::new(RemotePool::new(Key::generate().unwrap(), peers, 2).unwrap());

    let model = tiny_model();
    let run = RunId([85; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);
    let control = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    control.join(local_grant.clone(), "source-a").unwrap();
    control.load(run, 0, coordinator, spec(&model)).unwrap();
    let tight = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    tight.set_kv_budget_bytes(116).unwrap();
    tight
        .set_kv_spill(Box::new(RemoteKvSpill::new(
            tokio::runtime::Handle::current(),
            pool,
            cet_memx::DEFAULT_CHUNK_BYTES,
        )))
        .unwrap();
    tight.join(local_grant, "source-a").unwrap();
    tight.load(run, 0, coordinator, spec(&model)).unwrap();

    let script = [
        (1, 0, vec![0, 1, 2]),
        (2, 0, vec![2, 1]), // spills sequence 1 onto both lenders
        (1, 3, vec![1]),    // restores it, after the first lender is gone
        (2, 2, vec![0]),
    ];
    for (index, (sequence, start, tokens)) in script.into_iter().enumerate() {
        if index == 2 {
            // Lender 0 disappears while sequence 1 lives only on the lenders.
            let (server, task, lender) = servers.remove(0);
            task.abort();
            server.close().await;
            drop(lender);
        }
        let expected = control
            .forward(run, 0, coordinator, step(sequence, start, tokens.clone()))
            .unwrap();
        let actual = tokio::task::block_in_place(|| {
            tight.forward(run, 0, coordinator, step(sequence, start, tokens))
        })
        .unwrap();
        assert_eq!(actual, expected, "sequence {sequence} at {start}");
    }
}

/// 与参考引擎等价、每个输出交替加减 5e-6 的候选后端（镜像 cet-engine
/// 一致性测试里的扰动后端）。验证 StageRuntime 可整体切换引擎。
struct PerturbedEngine(cet_engine::ReferenceEngine);

impl cet_engine::Engine for PerturbedEngine {
    fn probe(&self) -> cet_engine::EngineCaps {
        let mut caps = self.0.probe();
        caps.accelerated = true;
        caps
    }
    fn load(
        &self,
        store: &ModelStore,
        spec: StageSpec,
    ) -> cet_engine::Result<cet_engine::StageHandle> {
        self.0.load(store, spec)
    }
    fn forward(
        &self,
        handle: &mut cet_engine::StageHandle,
        batch: Batch,
    ) -> cet_engine::Result<cet_engine::Activations> {
        let mut out = self.0.forward(handle, batch)?;
        for sequence in &mut out.sequences {
            for (index, value) in sequence.values.iter_mut().enumerate() {
                *value += if index % 2 == 0 { 5e-6 } else { -5e-6 };
            }
        }
        Ok(out)
    }
    fn release_kv(&self, handle: &mut cet_engine::StageHandle, sequence: u64) {
        self.0.release_kv(handle, sequence);
    }
    fn export_kv(
        &self,
        handle: &cet_engine::StageHandle,
        sequence: u64,
    ) -> cet_engine::Result<Vec<u8>> {
        self.0.export_kv(handle, sequence)
    }
    fn import_kv(
        &self,
        handle: &mut cet_engine::StageHandle,
        sequence: u64,
        bytes: &[u8],
    ) -> cet_engine::Result<()> {
        self.0.import_kv(handle, sequence, bytes)
    }
    fn kv_exported_len(
        &self,
        handle: &cet_engine::StageHandle,
        sequence: u64,
    ) -> cet_engine::Result<u64> {
        self.0.kv_exported_len(handle, sequence)
    }
    fn export_kv_layer(
        &self,
        handle: &cet_engine::StageHandle,
        sequence: u64,
        layer: u32,
        out: &mut Vec<u8>,
    ) -> cet_engine::Result<()> {
        self.0.export_kv_layer(handle, sequence, layer, out)
    }
    fn import_kv_layer(
        &self,
        handle: &mut cet_engine::StageHandle,
        sequence: u64,
        layer: u32,
        bytes: &[u8],
    ) -> cet_engine::Result<()> {
        self.0.import_kv_layer(handle, sequence, layer, bytes)
    }
    fn unload(&self, handle: cet_engine::StageHandle) {
        self.0.unload(handle);
    }
}

#[test]
fn set_engine_switches_the_backend_and_unloads_live_stages() {
    let model = tiny_model();
    let runtime = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    let run = RunId([9; 16]);
    let (local_grant, coordinator) = grant(&model, run, 0);
    runtime.join(local_grant, "source-a").unwrap();
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    assert!(runtime.metrics(run, 0).unwrap().loaded_bytes > 0);
    assert_eq!(
        runtime.engine_abi().unwrap(),
        cet_engine::REFERENCE_ENGINE_ABI
    );

    // 切换前必须先卸载：切换后已加载阶段为空。
    runtime
        .set_engine(
            Box::new(PerturbedEngine(cet_engine::ReferenceEngine::new())),
            "perturbed-abi1",
        )
        .unwrap();
    assert_eq!(runtime.engine_abi().unwrap(), "perturbed-abi1");
    assert!(runtime.metrics(run, 0).is_err(), "切换必须卸载已加载阶段");

    // unload 撤销了 grant，与真实流程一致：同一协调方为重载重新签发。
    let (reissued, _) = grant(&model, run, 0);
    let reissued = FabricGrant {
        coordinator,
        ..reissued
    };
    runtime.join(reissued, "source-a").unwrap();
    // 新后端可正常加载、前向；输出带扰动但不改长度。
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    let output = runtime
        .forward(run, 0, coordinator, step(3, 0, vec![0]))
        .unwrap();
    assert_eq!(output.sequences[0].values.len(), 4);

    // 空的 ABI 名单被拒绝。
    assert!(
        runtime
            .set_engine(Box::new(cet_engine::ReferenceEngine::new()), "")
            .is_err()
    );
}

#[test]
fn forward_matches_the_reference_after_switching_back() {
    let model = tiny_model();
    let control = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    let runtime = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
    let run = RunId([11; 16]);
    let (grant_a, coordinator) = grant(&model, run, 0);
    let grant_b = grant_a.clone();
    control.join(grant_a, "source-a").unwrap();
    runtime.join(grant_b, "source-a").unwrap();

    let expected = {
        control.load(run, 0, coordinator, spec(&model)).unwrap();
        let out = control
            .forward(run, 0, coordinator, step(7, 0, vec![0, 1]))
            .unwrap();
        control.release(run, 0, 7).unwrap();
        out
    };
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    runtime
        .set_engine(
            Box::new(PerturbedEngine(cet_engine::ReferenceEngine::new())),
            "perturbed-abi1",
        )
        .unwrap();
    // 切回参考引擎后输出必须与从未切换的控制组逐位一致。
    runtime
        .set_engine(
            Box::new(cet_engine::ReferenceEngine::new()),
            cet_engine::REFERENCE_ENGINE_ABI,
        )
        .unwrap();
    // 两次切换各撤销了一次 grant，同一协调方为重载重新签发。
    let (grant_c, _) = grant(&model, run, 0);
    let grant_c = FabricGrant {
        coordinator,
        ..grant_c
    };
    runtime.join(grant_c, "source-a").unwrap();
    runtime.load(run, 0, coordinator, spec(&model)).unwrap();
    let actual = runtime
        .forward(run, 0, coordinator, step(7, 0, vec![0, 1]))
        .unwrap();
    assert_eq!(actual, expected);
}
