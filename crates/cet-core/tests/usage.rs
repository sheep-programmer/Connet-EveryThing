use cet_api::{ApiAction, ApiRequest, Command, Core, Query};
use cet_core::{DeviceUsage, LocalRuntime, UsageLedger, UsageRequest};
use cet_fabric::{batch::SamplingParams, frame::RunId};
use cet_gateway::{
    GatewayConfig, GenerationEvent, GenerationPipeline, GenerationRequest, PipelineBatch,
    PipelineOutput, Result, Scheduler, SelectedToken, Tokenizer,
};
use cet_model::*;
use cet_plan::plan::{Mode, Plan, Predicted, Stage};
use std::{collections::HashMap, sync::Arc};

fn request(request_id: &str) -> UsageRequest {
    UsageRequest {
        request_id: request_id.into(),
        run_id: RunId([51; 16]).to_string(),
        model_id: "tiny".into(),
        input_tokens: 3,
        output_tokens: 2,
        devices: vec![DeviceUsage::new("device-a", 0, 1_250)],
        issued_at_ms: 1_234,
    }
}

#[test]
fn usage_receipt_verifies_and_tampering_is_rejected() {
    let key = iroh_base::SecretKey::generate();
    let ledger = UsageLedger::new(key.clone());
    let receipt = ledger.issue(request("request-a")).unwrap();
    receipt.verify(&key.public()).unwrap();
    let mut changed_tokens = receipt.clone();
    changed_tokens.output_tokens += 1;
    assert!(changed_tokens.verify(&key.public()).is_err());
    let mut changed_device = receipt.clone();
    changed_device.devices[0].compute_ms += 1;
    assert!(changed_device.verify(&key.public()).is_err());
    assert!(
        receipt
            .verify(&iroh_base::SecretKey::generate().public())
            .is_err()
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn receipts_pending_state_and_audit_never_contain_content() {
    let marker = "cet-content-marker-7f3c9e-private";
    let root = tempfile::tempdir().unwrap();
    let runtime = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    let run = runtime.supervisor_begin(plan()).unwrap();
    let model = model(marker);
    let tokenizer = Tokenizer::load(&model.store, model.package.manifest()).unwrap();
    let pipeline = MarkerPipeline;
    let scheduler = Scheduler::new(
        GatewayConfig {
            max_output_tokens: 4,
            ..GatewayConfig::default()
        },
        Box::new(pipeline),
    )
    .unwrap();
    scheduler.set_usage_observer(runtime.clone()).unwrap();
    let mut stream = scheduler
        .submit(GenerationRequest {
            run,
            model_id: "tiny".into(),
            tenant_id: "tenant-a".into(),
            prompt: tokenizer.encode(marker).unwrap(),
            max_output_tokens: 1,
            sampling: SamplingParams::Greedy,
            eos_token: 1,
        })
        .unwrap();
    let request_id = stream.request_id().to_string();
    loop {
        match stream.next().await {
            Some(Ok(GenerationEvent::Token { token })) => {
                assert_eq!(tokenizer.decode(&[token]).unwrap(), marker);
            }
            Some(Ok(GenerationEvent::Finished(_))) => break,
            other => panic!("unexpected generation event: {other:?}"),
        }
    }
    let receipt = runtime
        .query(Query::UsageReceipt {
            request_id: request_id.clone(),
        })
        .data
        .unwrap();
    assert!(!receipt.to_string().contains(marker));
    assert_eq!(receipt["request_id"], request_id);

    let next_run = runtime.supervisor_begin(plan()).unwrap();
    let scheduler = Scheduler::new(
        GatewayConfig {
            max_output_tokens: 4,
            ..GatewayConfig::default()
        },
        Box::new(MarkerPipeline),
    )
    .unwrap();
    scheduler.set_usage_observer(runtime.clone()).unwrap();
    let mut next_stream = scheduler
        .submit(GenerationRequest {
            run: next_run,
            model_id: "tiny".into(),
            tenant_id: "tenant-a".into(),
            prompt: tokenizer.encode(marker).unwrap(),
            max_output_tokens: 1,
            sampling: SamplingParams::Greedy,
            eos_token: 1,
        })
        .unwrap();
    assert_eq!(next_stream.request_id(), stream.request_id());
    while !matches!(
        next_stream.next().await,
        Some(Ok(GenerationEvent::Finished(_)))
    ) {}
    let next_receipt = runtime
        .query(Query::UsageReceipt {
            request_id: request_id.clone(),
        })
        .data
        .unwrap();
    assert_eq!(next_receipt["run_id"], next_run.to_string());

    let pending = runtime.dispatch(Command::IssueClusterToken {
        name: "pending".into(),
        pod_id: Some("pod-a".into()),
        expires_s: 60,
        models: vec!["tiny".into()],
        max_requests_per_minute: 10,
        max_sensitivity: "private".into(),
        may_host: false,
        may_generate: true,
    });
    assert!(pending.ok);
    let audit = runtime.query(Query::Audit {
        after: 0,
        limit: 100,
    });
    assert!(!audit.data.unwrap().to_string().contains(marker));
    let snapshot = runtime.query(Query::Snapshot);
    assert!(!snapshot.data.unwrap().to_string().contains(marker));
    for name in ["state.db", "state.db-wal", "state.db-shm"] {
        let path = root.path().join(name);
        if path.exists() {
            let bytes = std::fs::read(path).unwrap();
            assert!(!String::from_utf8_lossy(&bytes).contains(marker), "{name}");
        }
    }
    let mut duplicate = request(&stream.request_id().to_string());
    duplicate.run_id = run.to_string();
    assert!(runtime.issue_usage("tenant-a", duplicate).is_err());
}

#[test]
fn tenant_can_read_only_own_receipt() {
    let root = tempfile::tempdir().unwrap();
    let runtime = LocalRuntime::open(root.path(), None, 0).unwrap();
    let first = cluster_token(&runtime, "first");
    let second = cluster_token(&runtime, "second");
    let first_identity = cet_gateway::GatewayAuthenticator::authenticate(&runtime, &first).unwrap();
    let second_identity =
        cet_gateway::GatewayAuthenticator::authenticate(&runtime, &second).unwrap();
    runtime
        .issue_usage(&first_identity.caller_id, request("request-first"))
        .unwrap();
    runtime
        .issue_usage(&second_identity.caller_id, request("request-second"))
        .unwrap();
    let own = receipt_query(&runtime, &first, "request-first");
    assert!(own.result.ok, "{own:?}");
    assert_eq!(own.result.data.unwrap()["request_id"], "request-first");
    let other = receipt_query(&runtime, &first, "request-second");
    assert!(!other.result.ok);
    assert!(other.result.data.is_none());
    drop(runtime);
    let runtime = LocalRuntime::open(root.path(), None, 0).unwrap();
    let restored = receipt_query(&runtime, &first, "request-first");
    assert!(restored.result.ok, "{restored:?}");
    assert_eq!(restored.result.data.unwrap()["request_id"], "request-first");
    assert!(!receipt_query(&runtime, &first, "request-second").result.ok);
}

fn receipt_query(runtime: &LocalRuntime, token: &str, request_id: &str) -> cet_api::ApiResponse {
    runtime.handle(
        ApiRequest {
            id: "receipt-query".into(),
            token: token.into(),
            action: ApiAction::Query {
                query: Query::UsageReceipt {
                    request_id: request_id.into(),
                },
            },
        },
        false,
    )
}

fn cluster_token(runtime: &LocalRuntime, name: &str) -> String {
    let pending = runtime.dispatch(Command::IssueClusterToken {
        name: name.into(),
        pod_id: Some("pod-a".into()),
        expires_s: 60,
        models: vec!["tiny".into()],
        max_requests_per_minute: 10,
        max_sensitivity: "private".into(),
        may_host: false,
        may_generate: true,
    });
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    runtime.dispatch(Command::Approve { id }).data.unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn plan() -> Plan {
    Plan {
        mode: Mode::Pipeline,
        replicas: vec![vec![Stage {
            device: "device-a".into(),
            layer_lo: 0,
            layer_hi: 1,
            holds_embed: true,
            holds_head: true,
            weight_bytes: 1,
            kv_bytes: 1,
            ms_per_token: 1.0,
        }]],
        predicted: Predicted {
            fits: true,
            ttft_ms: 1.0,
            decode_tok_s_single: 1.0,
            decode_tok_s_aggregate: 1.0,
            bottleneck: "test".into(),
        },
        warnings: vec![],
    }
}

struct MarkerPipeline;
impl GenerationPipeline for MarkerPipeline {
    fn forward(&self, batch: PipelineBatch) -> Result<PipelineOutput> {
        Ok(PipelineOutput {
            tokens: batch
                .batch
                .sequences
                .iter()
                .map(|sequence| SelectedToken {
                    sequence: sequence.id,
                    token: 0,
                })
                .collect(),
            stage_ms: vec![5],
            hop_ms: vec![],
        })
    }
    fn prefix_available(&self, _tenant_id: &str, _hash: &str) -> Result<bool> {
        Ok(false)
    }
    fn release(&self, _sequence: u64) -> Result<()> {
        Ok(())
    }
    fn close(&self) {}
}

struct TestModel {
    _root: tempfile::TempDir,
    store: ModelStore,
    package: ModelPackage,
}
fn model(marker: &str) -> TestModel {
    let root = tempfile::tempdir().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 1,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 2,
        max_context: 32,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let descriptions = [
        ("token_embedding", vec![2, 4], 8),
        ("output_head", vec![2, 4], 8),
        ("final_norm", vec![4], 4),
        ("layers.0.attn_norm", vec![4], 4),
        ("layers.0.q_proj", vec![4, 4], 16),
        ("layers.0.k_proj", vec![2, 4], 8),
        ("layers.0.v_proj", vec![2, 4], 8),
        ("layers.0.o_proj", vec![4, 4], 16),
        ("layers.0.ffn_norm", vec![4], 4),
        ("layers.0.gate_proj", vec![4, 4], 16),
        ("layers.0.up_proj", vec![4, 4], 16),
        ("layers.0.down_proj", vec![4, 4], 16),
    ];
    let mut shards = vec![];
    let mut tensors = vec![];
    let mut sources = HashMap::new();
    for (salt, (name, shape, count)) in descriptions.into_iter().enumerate() {
        let bytes = vec![salt as u8; count * 4];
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
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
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
    let package = import_package(
        &store,
        sign_manifest(
            UnsignedManifest {
                name: "usage-test".into(),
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
        ),
        |spec| Ok(sources[spec.id.as_str()].clone()),
    )
    .unwrap();
    TestModel {
        _root: root,
        store,
        package,
    }
}
