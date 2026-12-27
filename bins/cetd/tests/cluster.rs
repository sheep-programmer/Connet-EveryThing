use cet_api::{Command, Core, StageDto};
use cet_core::{ClusterTopologyProvider, LocalRuntime, PrefixKey, now_ms};
use cet_engine::{Batch, Sequence, StageSpec};
use cet_fabric::{
    frame::RunId,
    service::{RunHandler, RunSession},
};
use cet_model::*;
use cet_net::{ServiceFuture, serve_mesh_with_services};
use cetd::{
    FabricStageAdapter, FusionHandles, fusion_host_supported, validate_daemon_config,
    validate_fusion_hosting,
};
use std::{collections::HashMap, sync::Arc, time::Duration};

#[test]
fn daemon_registers_fabric_without_weakening_pair_admission() {
    tokio::runtime::Runtime::new().unwrap().block_on(async {
        let root = tempfile::tempdir().unwrap();
        let runtime = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
        let fusion = FusionHandles::new(runtime);
        struct Noop;
        impl RunHandler for Noop {
            fn on_run(&self, _session: RunSession) -> ServiceFuture {
                Box::pin(async {})
            }
        }
        let server = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap();
        let client = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap();
        let address = server.addr();
        let task = tokio::spawn(serve_mesh_with_services(
            server.clone(),
            Arc::new(|_| false),
            Arc::new(|_, _| panic!("unpaired control call")),
            None,
            Arc::new(cet_net::PairRateLimiter::default_limits()),
            fusion.fabric_services(Arc::new(Noop)),
        ));
        let connection = client.connect(address, cet_net::FABRIC_ALPN).await.unwrap();
        let reason = tokio::time::timeout(Duration::from_secs(5), connection.closed())
            .await
            .unwrap();
        assert!(format!("{reason:?}").contains("unpaired"));
        task.abort();
        client.close().await;
        server.close().await;
    });
}

#[test]
fn connected_but_silent_fabric_peer_returns_a_bounded_error() {
    tokio::runtime::Runtime::new().unwrap().block_on(async {
        let run = RunId([95; 16]);
        let grants = Arc::new(cet_fabric::grant::GrantTable::new());
        let server = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap();
        let client = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap();
        let now = now_ms();
        grants
            .issue(
                cet_fabric::grant::FabricGrant {
                    run,
                    stage: 0,
                    coordinator: client.id(),
                    upstream: None,
                    downstream: None,
                    issued_at_ms: now,
                    expires_at_ms: now + 60_000,
                    max_bytes_per_s: None,
                    max_memory_bytes: 64 * 1024 * 1024,
                },
                now,
            )
            .unwrap();
        struct Silent;
        impl RunHandler for Silent {
            fn on_run(&self, _session: RunSession) -> ServiceFuture {
                Box::pin(std::future::pending())
            }
        }
        let service = Arc::new(cet_fabric::service::FabricService::new(
            grants,
            Arc::new(Silent),
            Arc::new(now_ms),
        ));
        let task = tokio::spawn(serve_mesh_with_services(
            server.clone(),
            Arc::new(|_| true),
            Arc::new(|_, _| panic!("unexpected control call")),
            None,
            Arc::new(cet_net::PairRateLimiter::default_limits()),
            HashMap::from([(cet_net::FABRIC_ALPN, service.service_handler())]),
        ));
        let adapter = FabricStageAdapter::connect(
            client.clone(),
            server.addr(),
            client.id(),
            run,
            cet_fabric::shaper::LinkShape {
                one_way_delay: Duration::ZERO,
                bytes_per_sec: None,
            },
        )
        .await
        .unwrap()
        .with_io_timeout(Duration::from_millis(30));
        let result = tokio::time::timeout(
            Duration::from_millis(200),
            tokio::task::spawn_blocking(move || {
                cet_core::StageAdapter::forward(
                    &adapter,
                    cet_fabric::batch::CompletedBatch {
                        run,
                        header: cet_fabric::batch::BatchHeader {
                            step: 0,
                            sequences: vec![cet_fabric::batch::BatchSequence {
                                sequence: 1,
                                position: 0,
                                input_len: 1,
                                prefix: None,
                            }],
                            sampling: cet_fabric::batch::SamplingParams::Greedy,
                        },
                        frames: vec![cet_fabric::frame::Frame {
                            kind: cet_fabric::frame::FrameKind::Prefill,
                            run,
                            seq: 1,
                            step: 0,
                            position: 0,
                            dtype: cet_fabric::frame::Dtype::U32,
                            dims: [1, 1, 1, 1],
                            payload: 0_u32.to_le_bytes().to_vec(),
                        }],
                    },
                    &["owner".into()],
                )
            }),
        )
        .await
        .expect("silent fabric peer must time out")
        .unwrap();
        assert!(matches!(
            result,
            Err(cet_gateway::GatewayError::Retryable(_))
        ));
        task.abort();
        client.close().await;
        server.close().await;
    });
}

#[test]
fn non_loopback_gateway_and_android_hosting_are_rejected() {
    assert!(validate_daemon_config("127.0.0.1:4777".parse().unwrap(), "macos").is_ok());
    assert!(validate_daemon_config("0.0.0.0:4777".parse().unwrap(), "linux").is_err());
    // Android 可以跑 daemon 被远程查看/控制（屏幕与输入驱动已实现）。
    assert!(validate_daemon_config("127.0.0.1:4777".parse().unwrap(), "android").is_ok());
    assert!(validate_daemon_config("127.0.0.1:4777".parse().unwrap(), "ios").is_err());
    // 但 Android 不能承担融合宿主（模型阶段）。
    assert!(validate_fusion_hosting("android").is_err());
    assert!(validate_fusion_hosting("ios").is_err());
    assert!(validate_fusion_hosting("macos").is_ok());
    assert!(validate_fusion_hosting("linux").is_ok());
    assert!(validate_fusion_hosting("windows").is_ok());
    assert!(!fusion_host_supported("android"));
}

struct WarmStage;
impl cet_core::StageAdapter for WarmStage {
    fn forward(
        &self,
        batch: cet_fabric::batch::CompletedBatch,
        _tenants: &[String],
    ) -> cet_gateway::Result<cet_core::StageOutput> {
        Ok(cet_core::StageOutput {
            frames: batch
                .header
                .sequences
                .iter()
                .map(|sequence| cet_fabric::frame::Frame {
                    kind: cet_fabric::frame::FrameKind::Result,
                    run: batch.run,
                    seq: sequence.sequence,
                    step: batch.header.step,
                    position: u32::try_from(sequence.position).unwrap(),
                    dtype: cet_fabric::frame::Dtype::U32,
                    dims: [1, 1, 1, 1],
                    payload: 0_u32.to_le_bytes().to_vec(),
                })
                .collect(),
            stage_ms: 20,
            hop_ms: 4,
        })
    }
    fn prefix_available(&self, _tenant: &str, _hash: &str) -> cet_gateway::Result<bool> {
        Ok(false)
    }
    fn release(&self, _sequence: u64) -> cet_gateway::Result<()> {
        Ok(())
    }
}

#[test]
fn full_pipeline_warm_calibrates_a_serving_run() {
    let root = tempfile::tempdir().unwrap();
    let runtime = LocalRuntime::open(root.path(), None, 0).unwrap();
    let run = runtime
        .supervisor_begin(single_stage_plan("device-a"))
        .unwrap();
    for state in [
        cet_core::RunState::Approving,
        cet_core::RunState::Staging,
        cet_core::RunState::Loading,
        cet_core::RunState::Warm,
        cet_core::RunState::Serving,
    ] {
        runtime.supervisor_transition(run, state).unwrap();
    }
    let record = runtime.supervisor_snapshot().run(&run).unwrap().clone();
    let pipeline = cet_core::ClusterPipeline::new(
        run,
        "model-a",
        vec![cet_core::PipelineStage {
            device: "device-a".into(),
            adapter: Arc::new(WarmStage),
        }],
    )
    .unwrap();
    cetd::warm_serving_pipeline(&runtime, &record, &pipeline).unwrap();
    assert_ne!(runtime.cluster_calibration().read_scale("device-a"), 1.0);
    assert_eq!(pipeline.warm().unwrap().stage_ms, vec![20]);
}

struct NoopPipeline;
impl cet_gateway::GenerationPipeline for NoopPipeline {
    fn forward(
        &self,
        _batch: cet_gateway::PipelineBatch,
    ) -> cet_gateway::Result<cet_gateway::PipelineOutput> {
        Err(cet_gateway::GatewayError::Retryable("not ready".into()))
    }
    fn prefix_available(&self, _tenant_id: &str, _hash: &str) -> cet_gateway::Result<bool> {
        Ok(false)
    }
    fn release(&self, _sequence: u64) -> cet_gateway::Result<()> {
        Ok(())
    }
    fn close(&self) {}
}

fn single_stage_plan(device: &str) -> cet_plan::plan::Plan {
    cet_plan::plan::Plan {
        mode: cet_plan::plan::Mode::Single,
        replicas: vec![vec![cet_plan::plan::Stage {
            device: device.into(),
            layer_lo: 0,
            layer_hi: 1,
            holds_embed: true,
            holds_head: true,
            weight_bytes: 1,
            kv_bytes: 1,
            ms_per_token: 1.0,
        }]],
        predicted: cet_plan::plan::Predicted {
            fits: true,
            ttft_ms: 1.0,
            decode_tok_s_single: 1.0,
            decode_tok_s_aggregate: 1.0,
            bottleneck: "test".into(),
        },
        warnings: vec![],
    }
}

#[test]
fn serving_watcher_survives_a_transient_candidate_error() {
    tokio::runtime::Runtime::new().unwrap().block_on(async {
        let root = tempfile::tempdir().unwrap();
        let runtime = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
        let run = runtime
            .supervisor_begin(single_stage_plan("device-a"))
            .unwrap();
        for state in [
            cet_core::RunState::Approving,
            cet_core::RunState::Staging,
            cet_core::RunState::Loading,
            cet_core::RunState::Warm,
            cet_core::RunState::Serving,
        ] {
            runtime.supervisor_transition(run, state).unwrap();
        }
        let gateway = cet_gateway::HttpGateway::new(
            cet_gateway::GatewayConfig::default(),
            Box::new(NoopPipeline),
            runtime.clone(),
        )
        .unwrap();
        let endpoint = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap();
        let watcher = tokio::spawn(
            cetd::ServingWatcher {
                runtime,
                gateway,
                endpoint: Some(endpoint.clone()),
                addresses: HashMap::new(),
                coordinator: endpoint.id(),
                gateway_address: "127.0.0.1:4788".parse().unwrap(),
            }
            .run(),
        );
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert!(!watcher.is_finished());
        watcher.abort();
        endpoint.close().await;
    });
}

fn one_layer_model(store: &ModelStore) -> ModelPackage {
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 1,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 1,
        max_context: 8,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let descriptions = [
        ("token_embedding".to_owned(), vec![1, 4], 4),
        ("output_head".to_owned(), vec![1, 4], 4),
        ("final_norm".to_owned(), vec![4], 4),
        ("layers.0.attn_norm".to_owned(), vec![4], 4),
        ("layers.0.q_proj".to_owned(), vec![4, 4], 16),
        ("layers.0.k_proj".to_owned(), vec![2, 4], 8),
        ("layers.0.v_proj".to_owned(), vec![2, 4], 8),
        ("layers.0.o_proj".to_owned(), vec![4, 4], 16),
        ("layers.0.ffn_norm".to_owned(), vec![4], 4),
        ("layers.0.gate_proj".to_owned(), vec![4, 4], 16),
        ("layers.0.up_proj".to_owned(), vec![4, 4], 16),
        ("layers.0.down_proj".to_owned(), vec![4, 4], 16),
    ];
    let mut shards = vec![];
    let mut tensors = vec![];
    let mut sources = HashMap::new();
    for (salt, (name, shape, count)) in descriptions.into_iter().enumerate() {
        let bytes = (0..count)
            .flat_map(|index| (index as f32 + 1.0 + salt as f32 / 100.0).to_le_bytes())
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
    import_package(
        store,
        sign_manifest(
            UnsignedManifest {
                name: "daemon-stage".into(),
                config,
                shards,
                tensors,
                tokenizer: None,
            },
            &iroh_base::SecretKey::generate(),
        ),
        |spec| Ok(sources[spec.id.as_str()].clone()),
    )
    .unwrap()
}

#[test]
fn runtime_tick_unloads_stages_whose_heartbeat_expired() {
    let root = tempfile::tempdir().unwrap();
    let runtime = LocalRuntime::open(root.path(), None, 250).unwrap();
    let package = one_layer_model(&runtime.model_store());
    let run = RunId([93; 16]);
    let coordinator = cet_net::SecretKey::generate().public();
    let approval = runtime.dispatch(Command::JoinCluster {
        run_id: run.to_string(),
        model_id: package.id().into(),
        stage: StageDto {
            index: 0,
            layer_lo: 0,
            layer_hi: 1,
            holds_embed: true,
            holds_head: true,
            memory_bytes: 64 * 1024 * 1024,
        },
        coordinator: coordinator.to_string(),
        source: "source-a".into(),
        sensitivity: "private".into(),
        ttl_seconds: 60,
    });
    let id = approval.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(runtime.dispatch(Command::Approve { id }).ok);
    runtime
        .stage_runtime()
        .load(
            run,
            0,
            coordinator,
            StageSpec {
                model_id: package.id().into(),
                config: package.manifest().config.clone(),
                layer_lo: 0,
                layer_hi: 1,
                holds_embed: true,
                holds_head: true,
                max_context: 8,
            },
        )
        .unwrap();
    runtime
        .stage_runtime()
        .heartbeat(run, 0, coordinator, now_ms() - 16_000)
        .unwrap();
    for _ in 0..20 {
        if runtime.stage_runtime().metrics(run, 0).is_err() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("runtime tick did not maintain expired stage");
}

#[test]
fn restart_clears_volatile_stage_and_prefix_state() {
    let root = tempfile::tempdir().unwrap();
    let run = RunId([19; 16]);
    let coordinator = cet_net::SecretKey::generate().public();
    let model_id;
    {
        let runtime = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
        let package = one_layer_model(&runtime.model_store());
        model_id = package.id().to_owned();
        let fusion = FusionHandles::new(runtime.clone());
        let now = now_ms();
        let pending = runtime.dispatch(Command::JoinCluster {
            run_id: run.to_string(),
            model_id: model_id.clone(),
            stage: StageDto {
                index: 0,
                layer_lo: 0,
                layer_hi: 1,
                holds_embed: true,
                holds_head: true,
                memory_bytes: 64 * 1024 * 1024,
            },
            coordinator: coordinator.to_string(),
            source: "source-a".into(),
            sensitivity: "private".into(),
            ttl_seconds: 60,
        });
        let approval = pending.data.unwrap()["approval_id"]
            .as_str()
            .unwrap()
            .to_owned();
        assert!(runtime.dispatch(Command::Approve { id: approval }).ok);
        let spec = StageSpec {
            model_id: model_id.clone(),
            config: package.manifest().config.clone(),
            layer_lo: 0,
            layer_hi: 1,
            holds_embed: true,
            holds_head: true,
            max_context: 8,
        };
        fusion.stages().load(run, 0, coordinator, spec).unwrap();
        fusion
            .stages()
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
        fusion
            .stages()
            .save_prefix(
                &PrefixKey {
                    run,
                    model: model_id.clone(),
                    tenant: "owner".into(),
                    stage: 0,
                    hash: "44".repeat(32),
                },
                7,
                now,
            )
            .unwrap();
        assert_eq!(fusion.stages().metrics(run, 0).unwrap().sequences, 1);
        fusion.shutdown_run(run);
        assert!(fusion.stages().metrics(run, 0).is_err());
        assert!(fusion.grants().active(now_ms()).is_empty());
        let active_run = runtime
            .supervisor_begin(cet_plan::plan::Plan {
                mode: cet_plan::plan::Mode::Single,
                replicas: vec![vec![cet_plan::plan::Stage {
                    device: "device-a".into(),
                    layer_lo: 0,
                    layer_hi: 1,
                    holds_embed: true,
                    holds_head: true,
                    weight_bytes: 1,
                    kv_bytes: 1,
                    ms_per_token: 1.0,
                }]],
                predicted: cet_plan::plan::Predicted {
                    fits: true,
                    ttft_ms: 1.0,
                    decode_tok_s_single: 1.0,
                    decode_tok_s_aggregate: 1.0,
                    bottleneck: "test".into(),
                },
                warnings: vec![],
            })
            .unwrap();
        for state in [
            cet_core::RunState::Approving,
            cet_core::RunState::Staging,
            cet_core::RunState::Loading,
            cet_core::RunState::Warm,
            cet_core::RunState::Serving,
        ] {
            runtime.supervisor_transition(active_run, state).unwrap();
        }
        assert_eq!(
            runtime
                .supervisor_snapshot()
                .run(&active_run)
                .unwrap()
                .state,
            cet_core::RunState::Serving
        );
    }
    let restarted = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    let supervisor = restarted.supervisor_snapshot();
    let fusion = FusionHandles::new(restarted);
    assert!(fusion.stages().metrics(run, 0).is_err());
    assert!(fusion.grants().active(now_ms()).is_empty());
    assert_eq!(
        supervisor
            .records()
            .iter()
            .filter(|record| record.state == cet_core::RunState::Serving)
            .count(),
        0
    );
    let _ = model_id;
}

#[test]
fn scoped_gateway_auth_and_serving_endpoints_follow_runtime_state() {
    let root = tempfile::tempdir().unwrap();
    let runtime = LocalRuntime::open(root.path(), None, 0).unwrap();
    let issued = runtime.dispatch(Command::IssueClusterToken {
        name: "gateway".into(),
        pod_id: Some("pod-a".into()),
        expires_s: 60,
        models: vec!["tiny".into()],
        max_requests_per_minute: 10,
        max_sensitivity: "private".into(),
        may_host: false,
        may_generate: true,
    });
    assert!(issued.ok, "{:?}", issued.error);
    let approval = issued.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let issued = runtime.dispatch(Command::Approve { id: approval });
    assert!(issued.ok, "{:?}", issued.error);
    let token = issued.data.unwrap()["token"].as_str().unwrap().to_owned();
    let identity = cet_gateway::GatewayAuthenticator::authenticate(&runtime, &token).unwrap();
    assert_eq!(identity.models, vec!["tiny"]);
    assert!(cet_gateway::GatewayAuthenticator::authenticate(&runtime, "not-a-token").is_err());

    let run = runtime
        .supervisor_begin(cet_plan::plan::Plan {
            mode: cet_plan::plan::Mode::Single,
            replicas: vec![vec![cet_plan::plan::Stage {
                device: "device-a".into(),
                layer_lo: 0,
                layer_hi: 1,
                holds_embed: true,
                holds_head: true,
                weight_bytes: 1,
                kv_bytes: 1,
                ms_per_token: 1.0,
            }]],
            predicted: cet_plan::plan::Predicted {
                fits: true,
                ttft_ms: 1.0,
                decode_tok_s_single: 1.0,
                decode_tok_s_aggregate: 1.0,
                bottleneck: "test".into(),
            },
            warnings: vec![],
        })
        .unwrap();
    let endpoint = cet_api::Endpoint {
        model: "tiny".into(),
        node_id: "node-a".into(),
        url: "http://127.0.0.1:4788".into(),
        load_pct: 0.0,
        latency_ms: 1,
        tokens_per_sec: 1.0,
        quant: "f32".into(),
    };
    assert!(
        runtime
            .publish_gateway_endpoint(run, endpoint.clone())
            .is_err()
    );
    for state in [
        cet_core::RunState::Approving,
        cet_core::RunState::Staging,
        cet_core::RunState::Loading,
        cet_core::RunState::Warm,
        cet_core::RunState::Serving,
    ] {
        runtime.supervisor_transition(run, state).unwrap();
    }
    runtime.publish_gateway_endpoint(run, endpoint).unwrap();
    let snapshot = runtime.snapshot();
    assert_eq!(snapshot.endpoints.len(), 1);
    runtime
        .supervisor_transition(run, cet_core::RunState::Draining)
        .unwrap();
    let snapshot = runtime.snapshot();
    assert!(snapshot.endpoints.is_empty());
}

#[path = "../../../crates/cet-core/tests/common/mod.rs"]
mod common;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn local_serving_watcher_publishes_and_stops_single_node_cluster() {
    use cet_api::Query;
    use cet_core::{ClusterTopology, ClusterTopologyProvider, RunState};
    use cet_gateway::{GatewayConfig, HttpGateway};
    use cet_plan::{DeviceKind, PlanDevice, Trust};

    struct Static(std::sync::Mutex<ClusterTopology>);
    impl ClusterTopologyProvider for Static {
        fn topology(&self) -> anyhow::Result<ClusterTopology> {
            Ok(self.0.lock().unwrap().clone())
        }
    }

    let root = tempfile::tempdir().unwrap();
    let runtime = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    let topology = Arc::new(Static(std::sync::Mutex::new(ClusterTopology {
        generation: "local".into(),
        devices: ["local-a", "local-b"]
            .into_iter()
            .map(|id| PlanDevice {
                id: id.into(),
                host: id.into(),
                kind: DeviceKind::Cpu,
                budget_bytes: 360 * 1024 * 1024,
                read_gbps: Some(10.0),
                trust: Trust::Own,
            })
            .collect(),
        links: vec![cet_plan::PlanLink {
            a: "local-a".into(),
            b: "local-b".into(),
            gbps: 10.0,
            rtt_ms: 1.0,
            relayed: false,
        }],
        unavailable: vec![],
    })));
    runtime.set_cluster_topology_provider(topology.clone());
    let package = common::tiny_model(&runtime.model_store(), "PRIVATE");
    let model_id = package.id().to_owned();
    let owner = LocalRuntime::credential(root.path(), "owner.token").unwrap();
    let coordinator = LocalRuntime::credential(root.path(), "mesh.key")
        .unwrap()
        .parse::<cet_net::SecretKey>()
        .unwrap()
        .public();
    runtime.set_peer_adapter(Arc::new(cet_core::LocalPeerAdapter::new(
        &runtime,
        owner,
        coordinator,
    )));
    let gateway = HttpGateway::new(
        GatewayConfig::default(),
        Box::new(NoopPipeline),
        runtime.clone(),
    )
    .unwrap();
    runtime.set_cluster_drainer(gateway.clone());
    let listener = gateway.bind().await.unwrap();
    let address = listener.local_addr().unwrap();
    let serving_gateway = gateway.clone();
    let serving = tokio::spawn(async move { serving_gateway.serve(listener).await });
    let watcher = tokio::spawn(
        cetd::ServingWatcher {
            runtime: runtime.clone(),
            gateway: gateway.clone(),
            endpoint: None,
            addresses: HashMap::new(),
            coordinator,
            gateway_address: address,
        }
        .run(),
    );
    let token = approve(
        &runtime,
        runtime.dispatch(Command::IssueClusterToken {
            name: "local-gateway".into(),
            pod_id: Some("pod-a".into()),
            expires_s: 3600,
            models: vec![model_id.clone()],
            max_requests_per_minute: 60,
            max_sensitivity: "private".into(),
            may_host: false,
            may_generate: true,
        }),
    )["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let plan = runtime.dispatch(Command::ClusterPlan {
        model_id: model_id.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    assert!(plan.ok, "{plan:?}");
    let plan_data = plan.data.unwrap();
    let alternative = plan_data["plans"]
        .as_array()
        .unwrap()
        .iter()
        .position(|plan| plan["replicas"][0].as_array().unwrap().len() == 2)
        .unwrap_or_else(|| panic!("planner must offer a local pipeline: {plan_data}"));
    let plan_id = plan_data["plan_id"].as_str().unwrap().to_owned();
    let started = approve(
        &runtime,
        runtime.dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(alternative as u32),
        }),
    );
    let run = started["run_id"]
        .as_str()
        .unwrap()
        .parse::<RunId>()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let approvals = runtime.query(Query::Snapshot).data.unwrap()["approvals"]
                .as_array()
                .unwrap()
                .clone();
            for pending in approvals {
                assert!(
                    runtime
                        .dispatch(Command::Approve {
                            id: pending["id"].as_str().unwrap().into(),
                        })
                        .ok
                );
            }
            if runtime.supervisor_snapshot().run(&run).unwrap().state == RunState::Serving
                && !runtime.snapshot().endpoints.is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert_eq!(catalog.1["data"].as_array().unwrap().len(), 1);
    assert_eq!(runtime.snapshot().endpoints[0].node_id, runtime.node_id());
    let record = runtime.supervisor_snapshot().run(&run).unwrap().clone();
    assert_eq!(record.plan.replicas[0].len(), 2);
    runtime.stage_runtime().stop(run, 1, coordinator).unwrap();
    {
        let mut topology = topology.0.lock().unwrap();
        topology.generation = "local-recovery".into();
        topology.devices[0].budget_bytes = 700 * 1024 * 1024;
    }
    let recovery_token = token.clone();
    let recovery_model = model_id.clone();
    let recovered_request = tokio::spawn(async move {
        http_chat(address, &recovery_token, &recovery_model, "PRIVATE", 2).await
    });
    tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let approvals = runtime.query(Query::Snapshot).data.unwrap()["approvals"]
                .as_array()
                .unwrap()
                .clone();
            for pending in approvals {
                assert!(
                    runtime
                        .dispatch(Command::Approve {
                            id: pending["id"].as_str().unwrap().into(),
                        })
                        .ok
                );
            }
            if runtime
                .supervisor_snapshot()
                .records()
                .iter()
                .any(|record| {
                    record.origin == run
                        && record.generation == 1
                        && record.state == RunState::Serving
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let recovered = tokio::time::timeout(Duration::from_secs(20), recovered_request)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(recovered.0, 200, "{}", recovered.1);
    assert_eq!(chat_content(&recovered.1), "PRIVATE".repeat(2));
    let replacement = runtime
        .supervisor_snapshot()
        .records()
        .iter()
        .find(|record| record.origin == run && record.generation == 1)
        .unwrap()
        .clone();
    assert_eq!(replacement.plan.replicas[0].len(), 1);
    assert_eq!(replacement.plan.replicas[0][0].device, "local-a");
    assert_eq!(runtime.snapshot().endpoints.len(), 1);
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert_eq!(catalog.1["data"].as_array().unwrap().len(), 1);
    let stopped = runtime.dispatch(Command::ClusterStop {
        run_id: replacement.run.to_string(),
        drain_seconds: 0,
    });
    assert!(stopped.ok, "{stopped:?}");
    assert_eq!(stopped.data.unwrap()["state"], "stopped");
    assert!(runtime.snapshot().endpoints.is_empty());
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert!(catalog.1["data"].as_array().unwrap().is_empty());
    watcher.abort();
    serving.abort();
}

#[derive(Default)]
struct PipelineObservations {
    batches: Vec<cet_gateway::BatchObservation>,
    final_frame_payloads: Vec<usize>,
}

struct ObservedPipeline {
    inner: cet_core::ClusterPipeline,
    observations: Arc<std::sync::Mutex<PipelineObservations>>,
}

impl cet_gateway::GenerationPipeline for ObservedPipeline {
    fn forward(
        &self,
        batch: cet_gateway::PipelineBatch,
    ) -> cet_gateway::Result<cet_gateway::PipelineOutput> {
        self.observations
            .lock()
            .unwrap()
            .batches
            .push(batch.observation());
        self.inner.forward(batch)
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> cet_gateway::Result<bool> {
        self.inner.prefix_available(tenant, hash)
    }

    fn release(&self, sequence: u64) -> cet_gateway::Result<()> {
        self.inner.release(sequence)
    }

    fn close(&self) {
        self.inner.close();
    }
}

struct InspectFinalStage {
    inner: Arc<dyn cet_core::StageAdapter>,
    observations: Arc<std::sync::Mutex<PipelineObservations>>,
}

impl cet_core::StageAdapter for InspectFinalStage {
    fn forward(
        &self,
        batch: cet_fabric::batch::CompletedBatch,
        tenants: &[String],
    ) -> cet_gateway::Result<cet_core::StageOutput> {
        let output = self.inner.forward(batch, tenants)?;
        self.observations
            .lock()
            .unwrap()
            .final_frame_payloads
            .extend(output.frames.iter().map(|frame| {
                assert_eq!(frame.kind, cet_fabric::frame::FrameKind::Result);
                frame.payload.len()
            }));
        Ok(output)
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> cet_gateway::Result<bool> {
        self.inner.prefix_available(tenant, hash)
    }

    fn release(&self, sequence: u64) -> cet_gateway::Result<()> {
        self.inner.release(sequence)
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn three_shaped_nodes_serve_batch_prefix_and_recover() {
    use cet_api::{ApiAction, ApiRequest, Query};
    use cet_core::{ClusterTopology, ClusterTopologyProvider, RunState};
    use cet_gateway::{
        GatewayConfig, HttpGateway, ReplicaGroup, RoutePolicy, ServingModel, Tokenizer,
    };
    use cet_plan::{DeviceKind, PlanDevice, PlanLink, Trust};

    struct Dynamic(std::sync::Mutex<ClusterTopology>);
    impl ClusterTopologyProvider for Dynamic {
        fn topology(&self) -> anyhow::Result<ClusterTopology> {
            Ok(self.0.lock().unwrap().clone())
        }
    }
    struct Pending;
    impl cet_gateway::GenerationPipeline for Pending {
        fn forward(
            &self,
            _: cet_gateway::PipelineBatch,
        ) -> cet_gateway::Result<cet_gateway::PipelineOutput> {
            Err(cet_gateway::GatewayError::Retryable("not serving".into()))
        }
        fn prefix_available(&self, _: &str, _: &str) -> cet_gateway::Result<bool> {
            Ok(false)
        }
        fn release(&self, _: u64) -> cet_gateway::Result<()> {
            Ok(())
        }
        fn close(&self) {}
    }

    let roots = (0..3)
        .map(|_| tempfile::tempdir().unwrap())
        .collect::<Vec<_>>();
    let nodes = roots
        .iter()
        .map(|root| Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap()))
        .collect::<Vec<_>>();
    let (signed, sources) = common::tiny_manifest("PRIVATE");
    let package = import_package(&nodes[0].model_store(), signed.clone(), |spec| {
        Ok(sources[spec.id.as_str()].clone())
    })
    .unwrap();
    for node in nodes.iter().skip(1) {
        node.model_store().publish_manifest(&signed).unwrap();
    }
    let model_id = package.id().to_owned();
    let fusions = nodes
        .iter()
        .cloned()
        .map(FusionHandles::new)
        .collect::<Vec<_>>();
    let mut endpoints = Vec::new();
    let mut servers = Vec::new();
    for index in 0..3 {
        let endpoint = cet_net::bind_mesh(
            LocalRuntime::credential(roots[index].path(), "mesh.key")
                .unwrap()
                .parse()
                .unwrap(),
            None,
        )
        .await
        .unwrap();
        let allowed = (0..3)
            .map(|other| {
                LocalRuntime::credential(roots[other].path(), "mesh.key")
                    .unwrap()
                    .parse::<cet_net::SecretKey>()
                    .unwrap()
                    .public()
            })
            .collect::<std::collections::HashSet<_>>();
        let admitted = nodes[index].clone();
        let handler = nodes[index].clone();
        servers.push(tokio::spawn(serve_mesh_with_services(
            endpoint.clone(),
            Arc::new(move |peer| {
                allowed.contains(&peer) || admitted.admits_peer(&peer.to_string())
            }),
            Arc::new(move |peer, request| handler.handle_from_peer(request, &peer.to_string())),
            None,
            Arc::new(cet_net::PairRateLimiter::default_limits()),
            fusions[index].stage_fabric_services(),
        )));
        endpoints.push(endpoint);
    }
    let coordinator = endpoints[0].id();
    let addresses = endpoints
        .iter()
        .map(cet_net::Endpoint::addr)
        .collect::<Vec<_>>();
    let mut peer_entries = Vec::new();
    for index in 0..3 {
        let token = approve(
            &nodes[index],
            nodes[index].dispatch(Command::IssueClusterToken {
                name: "coordinator".into(),
                pod_id: Some("pod-a".into()),
                expires_s: 3600,
                models: vec![model_id.clone()],
                max_requests_per_minute: 60,
                max_sensitivity: "private".into(),
                may_host: true,
                may_generate: true,
            }),
        )["token"]
            .as_str()
            .unwrap()
            .to_owned();
        peer_entries.push(serde_json::json!({"node_id":format!("node-{index}"),"address":addresses[index],"credential":{"kind":"scoped","token":token}}));
    }
    let peer_file = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(
        peer_file.path(),
        serde_json::to_vec(&serde_json::json!({"peers":peer_entries})).unwrap(),
    )
    .unwrap();
    for (index, node) in nodes.iter().enumerate() {
        node.set_peer_adapter(Arc::new(
            cet_core::MeshPeerAdapter::new(
                endpoints[index].clone(),
                cet_core::PeerCatalog::load(peer_file.path()).unwrap(),
                coordinator,
            )
            .unwrap()
            .with_local(node),
        ));
    }
    let devices = (0..3)
        .map(|index| PlanDevice {
            id: format!("node-{index}"),
            host: format!("node-{index}"),
            kind: DeviceKind::Cpu,
            budget_bytes: 350 * 1024 * 1024,
            read_gbps: Some(10.0),
            trust: Trust::Own,
        })
        .collect::<Vec<_>>();
    let links = (0..3)
        .map(|index| PlanLink {
            a: format!("node-{index}"),
            b: format!("node-{}", (index + 1) % 3),
            gbps: 10.0,
            rtt_ms: 1.0,
            relayed: false,
        })
        .collect();
    let topology = Arc::new(Dynamic(std::sync::Mutex::new(ClusterTopology {
        generation: "three".into(),
        devices,
        links,
        unavailable: vec![],
    })));
    nodes[0].set_cluster_topology_provider(topology.clone());
    let plan = nodes[0].dispatch(Command::ClusterPlan {
        model_id: model_id.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    assert!(plan.ok, "{plan:?}");
    let plan_data = plan.data.unwrap();
    let alternative = plan_data["plans"]
        .as_array()
        .unwrap()
        .iter()
        .position(|plan| {
            plan["mode"] == "pipeline" && plan["replicas"][0].as_array().unwrap().len() == 3
        })
        .unwrap_or_else(|| panic!("planner must offer a multi-stage candidate: {plan_data}"))
        as u32;
    let plan_id = plan_data["plan_id"].as_str().unwrap().to_owned();
    let started = approve(
        &nodes[0],
        nodes[0].dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(alternative),
        }),
    );
    let run = started["run_id"]
        .as_str()
        .unwrap()
        .parse::<RunId>()
        .unwrap();
    for _ in 0..400 {
        for node in &nodes {
            let approvals = node.query(Query::Snapshot).data.unwrap()["approvals"]
                .as_array()
                .unwrap()
                .clone();
            for approval in approvals {
                let id = approval["id"].as_str().unwrap().to_owned();
                assert!(node.dispatch(Command::Approve { id }).ok);
            }
        }
        if nodes[0].supervisor_snapshot().run(&run).unwrap().state == RunState::Serving {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(
        nodes[0].supervisor_snapshot().run(&run).unwrap().state,
        RunState::Serving,
        "{:?} approvals={:?} / {:?}",
        nodes[0].supervisor_snapshot().run(&run).unwrap(),
        nodes[1].snapshot().approvals,
        nodes[2].snapshot().approvals
    );
    let record = nodes[0].supervisor_snapshot().run(&run).unwrap().clone();
    assert_eq!(record.plan.replicas[0].len(), 3);
    for (index, stage) in record.plan.replicas[0].iter().enumerate().skip(1) {
        let selection = StageSelection {
            layer_lo: stage.layer_lo,
            layer_hi: stage.layer_hi,
            holds_embed: stage.holds_embed,
            holds_head: stage.holds_head,
        };
        let expected = package
            .manifest()
            .stage_shards(&selection)
            .unwrap()
            .into_iter()
            .map(|shard| shard.id)
            .collect::<std::collections::BTreeSet<_>>();
        for shard in &package.manifest().shards {
            assert_eq!(
                nodes[index].model_store().open_verified(&shard.id).is_ok(),
                expected.contains(&shard.id),
                "node-{index} shard {}",
                shard.id
            );
        }
    }
    let gateway = HttpGateway::new(
        GatewayConfig {
            bind: "127.0.0.1:0".parse().unwrap(),
            max_output_tokens: 8,
            ..GatewayConfig::default()
        },
        Box::new(Pending),
        nodes[0].clone(),
    )
    .unwrap();
    assert!(nodes[0].snapshot().endpoints.is_empty());
    gateway
        .scheduler()
        .set_usage_observer(nodes[0].clone())
        .unwrap();
    nodes[0].set_cluster_drainer(gateway.clone());
    let listener = gateway.bind().await.unwrap();
    let address = listener.local_addr().unwrap();
    let serving_gateway = gateway.clone();
    let serving = tokio::spawn(async move { serving_gateway.serve(listener).await });
    let token = approve(
        &nodes[0],
        nodes[0].dispatch(Command::IssueClusterToken {
            name: "gateway-e2e".into(),
            pod_id: Some("pod-a".into()),
            expires_s: 3600,
            models: vec![model_id.clone()],
            max_requests_per_minute: 60,
            max_sensitivity: "private".into(),
            may_host: false,
            may_generate: true,
        }),
    )["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert!(catalog.1["data"].as_array().unwrap().is_empty());
    let device_addresses = addresses
        .iter()
        .enumerate()
        .map(|(index, address)| (format!("node-{index}"), address.clone()))
        .collect::<HashMap<_, _>>();
    let watcher = tokio::spawn(
        cetd::ServingWatcher {
            runtime: nodes[0].clone(),
            gateway: gateway.clone(),
            endpoint: Some(endpoints[0].clone()),
            addresses: device_addresses.clone(),
            coordinator,
            gateway_address: address,
        }
        .run(),
    );
    tokio::time::timeout(Duration::from_secs(10), async {
        while nodes[0].snapshot().endpoints.is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert_eq!(catalog.1["data"].as_array().unwrap().len(), 1);
    assert_eq!(catalog.1["data"][0]["id"], model_id);
    assert_ne!(
        nodes[0].cluster_calibration(),
        cet_plan::calibrate::Calibration::default(),
        "initial publication must record warm observations"
    );
    let stage_addresses: Vec<cet_net::EndpointAddr> = record.plan.replicas[0]
        .iter()
        .map(|stage| {
            let index = stage
                .device
                .strip_prefix("node-")
                .unwrap()
                .parse::<usize>()
                .unwrap();
            addresses[index].clone()
        })
        .collect();
    let observations = Arc::new(std::sync::Mutex::new(PipelineObservations::default()));
    let mut pipeline_stages = Vec::new();
    for (index, stage) in record.plan.replicas[0].iter().enumerate() {
        let adapter: Arc<dyn cet_core::StageAdapter> = if stage_addresses[index].id == coordinator {
            Arc::new(cet_core::StageRuntimeAdapter::new(
                nodes[0].stage_runtime(),
                run,
                index as u16,
                coordinator,
                &model_id,
                package.manifest().config.clone(),
            ))
        } else {
            Arc::new(
                FabricStageAdapter::connect(
                    endpoints[0].clone(),
                    stage_addresses[index].clone(),
                    coordinator,
                    run,
                    cet_fabric::shaper::LinkShape {
                        one_way_delay: Duration::from_millis(2),
                        bytes_per_sec: Some(2 * 1024 * 1024),
                    },
                )
                .await
                .unwrap(),
            )
        };
        let adapter = if index + 1 == record.plan.replicas[0].len() {
            Arc::new(InspectFinalStage {
                inner: adapter,
                observations: observations.clone(),
            }) as Arc<dyn cet_core::StageAdapter>
        } else {
            adapter
        };
        pipeline_stages.push(cet_core::PipelineStage {
            device: stage.device.clone(),
            adapter,
        });
    }
    let pipeline = cet_core::ClusterPipeline::new(run, &model_id, pipeline_stages).unwrap();
    let observed: Arc<dyn cet_gateway::GenerationPipeline> = Arc::new(ObservedPipeline {
        inner: pipeline,
        observations: observations.clone(),
    });
    let tokenizer = Tokenizer::load(&nodes[0].model_store(), package.manifest()).unwrap();
    let serving_model = ServingModel {
        run,
        model_id: model_id.clone(),
        quant: "f32".into(),
        load_pct: 0,
        latency_ms: record.plan.predicted.ttft_ms.ceil() as u64,
        tokens_per_sec: record.plan.predicted.decode_tok_s_single,
        sensitivity: cet_auth::ClusterSensitivity::Private,
        tokenizer: tokenizer.clone(),
        group: ReplicaGroup::new(vec![run], RoutePolicy::LeastInflight).unwrap(),
    };
    let recovering = cetd::RecoveringPipeline::new(
        cetd::RecoveryContext {
            runtime: nodes[0].clone(),
            gateway: gateway.clone(),
            endpoint: Some(endpoints[0].clone()),
            addresses: device_addresses.clone(),
            coordinator,
            model_id: model_id.clone(),
            model_config: package.manifest().config.clone(),
            shape: cet_fabric::shaper::LinkShape {
                one_way_delay: Duration::from_millis(2),
                bytes_per_sec: Some(2 * 1024 * 1024),
            },
            serving: serving_model,
            gateway_address: address,
            sensitivity: "private".into(),
        },
        observed,
    )
    .unwrap();
    gateway
        .scheduler()
        .replace_pipeline(Box::new(recovering))
        .unwrap();
    assert_eq!(nodes[0].snapshot().endpoints.len(), 1);

    use cet_engine::{Engine, ReferenceEngine, SamplerParams, sample};
    let reference_root = tempfile::tempdir().unwrap();
    let reference_store = ModelStore::open(reference_root.path()).unwrap();
    let reference = common::tiny_model(&reference_store, "PRIVATE");
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(
            &reference_store,
            StageSpec {
                model_id: reference.id().into(),
                config: reference.manifest().config.clone(),
                layer_lo: 0,
                layer_hi: 3,
                holds_embed: true,
                holds_head: true,
                max_context: reference.manifest().config.max_context,
            },
        )
        .unwrap();
    let mut history = tokenizer.encode("PRIVATE").unwrap();
    let mut expected_tokens = Vec::new();
    for step in 0..2 {
        let start_position = if step == 0 {
            0
        } else {
            history.len() as u64 - 1
        };
        let tokens = if step == 0 {
            history.clone()
        } else {
            vec![*history.last().unwrap()]
        };
        let output = engine
            .forward(
                &mut handle,
                Batch {
                    sequences: vec![Sequence {
                        id: 7,
                        start_position,
                        tokens: Some(tokens),
                        activations: None,
                    }],
                },
            )
            .unwrap();
        let values = &output.sequences[0].values;
        let token = sample(
            &values[values.len() - 2..],
            SamplerParams::Greedy,
            run.0,
            7,
            step,
        )
        .unwrap();
        expected_tokens.push(token);
        history.push(token);
    }
    let expected = tokenizer.decode(&expected_tokens).unwrap();
    assert_eq!(expected, "PRIVATEPRIVATE");

    let (first, second) = tokio::join!(
        http_chat(address, &token, &model_id, "PRIVATE", 2),
        http_chat(address, &token, &model_id, "PRIVATE", 2),
    );
    for response in [&first, &second] {
        assert_eq!(response.0, 200, "{}", response.1);
        assert_eq!(chat_content(&response.1), expected);
    }
    assert!(
        observations
            .lock()
            .unwrap()
            .batches
            .iter()
            .any(|batch| batch.sequences.len() >= 2)
    );
    assert!(
        observations
            .lock()
            .unwrap()
            .final_frame_payloads
            .iter()
            .all(|bytes| *bytes == 4)
    );

    observations.lock().unwrap().batches.clear();
    let prefixed = http_chat(address, &token, &model_id, "PRIVATEPRIVATE", 2).await;
    assert_eq!(prefixed.0, 200, "{}", prefixed.1);
    assert_eq!(chat_content(&prefixed.1), expected);
    let batches = observations.lock().unwrap().batches.clone();
    assert_eq!(
        batches.first().map(|batch| batch.prefill_tokens),
        Some(1),
        "{batches:?}"
    );
    assert!(batches.iter().all(|batch| batch.prefill_tokens <= 1));

    {
        let mut topology = topology.0.lock().unwrap();
        topology.generation = "recovery-fit".into();
        for device in &mut topology.devices {
            if device.id != "node-1" {
                device.budget_bytes = 700 * 1024 * 1024;
            }
        }
    }
    observations.lock().unwrap().batches.clear();
    let calibration_before_recovery = nodes[0].cluster_calibration();
    let recovery_token = token.clone();
    let recovery_model = model_id.clone();
    let recovered_request = tokio::spawn(async move {
        http_chat(address, &recovery_token, &recovery_model, "PRIVATE", 8).await
    });
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if observations
                .lock()
                .unwrap()
                .batches
                .iter()
                .any(|batch| batch.prefill_tokens == 0)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    servers[1].abort();
    endpoints[1].close().await;
    let approval_nodes = nodes.clone();
    let approval = tokio::spawn(async move {
        loop {
            for (index, node) in approval_nodes.iter().enumerate() {
                if index == 1 {
                    continue;
                }
                let approvals = node.query(Query::Snapshot).data.unwrap()["approvals"]
                    .as_array()
                    .unwrap()
                    .clone();
                for pending in approvals {
                    let id = pending["id"].as_str().unwrap().to_owned();
                    assert!(node.dispatch(Command::Approve { id }).ok);
                }
            }
            if approval_nodes[0]
                .supervisor_snapshot()
                .records()
                .iter()
                .any(|record| {
                    record.origin == run
                        && record.generation == 1
                        && record.state == RunState::Serving
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    });
    let recovered = tokio::time::timeout(Duration::from_secs(70), recovered_request)
        .await
        .unwrap()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(70), approval)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(recovered.0, 200, "{}", recovered.1);
    assert_eq!(chat_content(&recovered.1), "PRIVATE".repeat(8));
    let replacement = nodes[0]
        .supervisor_snapshot()
        .records()
        .iter()
        .find(|record| record.origin == run && record.generation == 1)
        .unwrap()
        .clone();
    assert_eq!(replacement.state, RunState::Serving);
    assert_ne!(
        nodes[0].cluster_calibration(),
        calibration_before_recovery,
        "recovery must record another full-pipeline warm observation"
    );
    assert!(
        replacement.plan.replicas[0]
            .iter()
            .all(|stage| stage.device != "node-1")
    );
    for (index, stage) in record.plan.replicas[0].iter().enumerate() {
        if stage.device == "node-2" {
            assert!(
                nodes[2].stage_runtime().spec(run, index as u16).is_err(),
                "failed middle stage must not prevent later cleanup"
            );
        }
    }
    assert!(
        nodes[2]
            .fabric_grants()
            .active(now_ms())
            .iter()
            .all(|grant| grant.run != run)
    );
    assert_eq!(nodes[0].snapshot().endpoints.len(), 1);
    let stopped = nodes[0].dispatch(Command::ClusterStop {
        run_id: replacement.run.to_string(),
        drain_seconds: 0,
    });
    assert!(stopped.ok, "{stopped:?}");
    assert_eq!(stopped.data.unwrap()["state"], "stopped");
    assert_eq!(
        nodes[0]
            .supervisor_snapshot()
            .run(&replacement.run)
            .unwrap()
            .state,
        RunState::Stopped
    );
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert!(
        catalog.1["data"].as_array().unwrap().is_empty(),
        "stopped run must leave the gateway model catalog"
    );
    for (index, stage) in replacement.plan.replicas[0].iter().enumerate() {
        let node = stage
            .device
            .strip_prefix("node-")
            .unwrap()
            .parse::<usize>()
            .unwrap();
        assert!(
            nodes[node]
                .stage_runtime()
                .spec(replacement.run, index as u16)
                .is_err()
        );
    }

    {
        let mut topology = topology.0.lock().unwrap();
        topology.generation = "no-fit-start".into();
        topology.devices.retain(|device| device.id != "node-1");
        for device in &mut topology.devices {
            device.budget_bytes = 360 * 1024 * 1024;
        }
        topology
            .links
            .retain(|link| link.a != "node-1" && link.b != "node-1");
        topology.links.push(PlanLink {
            a: "node-0".into(),
            b: "node-2".into(),
            gbps: 10.0,
            rtt_ms: 1.0,
            relayed: false,
        });
    }
    let plan = nodes[0].dispatch(Command::ClusterPlan {
        model_id: model_id.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let plan_data = plan.data.unwrap();
    let alternative = plan_data["plans"]
        .as_array()
        .unwrap()
        .iter()
        .position(|plan| plan["replicas"][0].as_array().unwrap().len() == 2)
        .unwrap_or_else(|| panic!("two-node candidate required: {plan_data}"))
        as u32;
    let started = approve(
        &nodes[0],
        nodes[0].dispatch(Command::ClusterStart {
            plan_id: plan_data["plan_id"].as_str().unwrap().to_owned(),
            alternative: Some(alternative),
        }),
    );
    let no_fit_run = started["run_id"]
        .as_str()
        .unwrap()
        .parse::<RunId>()
        .unwrap();
    for _ in 0..400 {
        for (index, node) in nodes.iter().enumerate() {
            if index == 1 {
                continue;
            }
            let approvals = node.query(Query::Snapshot).data.unwrap()["approvals"]
                .as_array()
                .unwrap()
                .clone();
            for pending in approvals {
                let id = pending["id"].as_str().unwrap().to_owned();
                assert!(node.dispatch(Command::Approve { id }).ok);
            }
        }
        if nodes[0]
            .supervisor_snapshot()
            .run(&no_fit_run)
            .unwrap()
            .state
            == RunState::Serving
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let no_fit_record = nodes[0]
        .supervisor_snapshot()
        .run(&no_fit_run)
        .unwrap()
        .clone();
    assert_eq!(no_fit_record.state, RunState::Serving, "{no_fit_record:?}");
    nodes[0].remove_gateway_endpoint(replacement.run);
    tokio::time::timeout(Duration::from_secs(10), async {
        while nodes[0].snapshot().endpoints.is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let no_fit_pipeline = cetd::build_serving_pipeline(
        endpoints[0].clone(),
        &device_addresses,
        coordinator,
        &no_fit_record,
        &model_id,
        package.manifest().config.clone(),
        cet_fabric::shaper::LinkShape {
            one_way_delay: Duration::from_millis(2),
            bytes_per_sec: Some(2 * 1024 * 1024),
        },
        Some(nodes[0].stage_runtime()),
    )
    .await
    .unwrap();
    observations.lock().unwrap().batches.clear();
    let observed: Arc<dyn cet_gateway::GenerationPipeline> = Arc::new(ObservedPipeline {
        inner: no_fit_pipeline,
        observations: observations.clone(),
    });
    let no_fit_serving = ServingModel {
        run: no_fit_run,
        model_id: model_id.clone(),
        quant: "f32".into(),
        load_pct: 0,
        latency_ms: no_fit_record.plan.predicted.ttft_ms.ceil() as u64,
        tokens_per_sec: no_fit_record.plan.predicted.decode_tok_s_single,
        sensitivity: cet_auth::ClusterSensitivity::Private,
        tokenizer: tokenizer.clone(),
        group: ReplicaGroup::new(vec![run], RoutePolicy::LeastInflight).unwrap(),
    };
    let recovering = cetd::RecoveringPipeline::new(
        cetd::RecoveryContext {
            runtime: nodes[0].clone(),
            gateway: gateway.clone(),
            endpoint: Some(endpoints[0].clone()),
            addresses: device_addresses.clone(),
            coordinator,
            model_id: model_id.clone(),
            model_config: package.manifest().config.clone(),
            shape: cet_fabric::shaper::LinkShape {
                one_way_delay: Duration::from_millis(2),
                bytes_per_sec: Some(2 * 1024 * 1024),
            },
            serving: no_fit_serving.clone(),
            gateway_address: address,
            sensitivity: "private".into(),
        },
        observed,
    )
    .unwrap();
    gateway
        .scheduler()
        .replace_pipeline(Box::new(recovering))
        .unwrap();
    gateway.publish(no_fit_serving).unwrap();
    topology
        .0
        .lock()
        .unwrap()
        .devices
        .iter_mut()
        .for_each(|device| device.budget_bytes = 350 * 1024 * 1024);
    let no_fit_token = token.clone();
    let no_fit_model = model_id.clone();
    let no_fit_request = tokio::spawn(async move {
        http_chat(address, &no_fit_token, &no_fit_model, "PRIVATE", 8).await
    });
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if observations
                .lock()
                .unwrap()
                .batches
                .iter()
                .any(|batch| batch.prefill_tokens == 0)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    servers[2].abort();
    endpoints[2].close().await;
    let no_fit = tokio::time::timeout(Duration::from_secs(70), no_fit_request)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(no_fit.0, 503, "{}", no_fit.1);
    let failed = nodes[0]
        .supervisor_snapshot()
        .run(&no_fit_run)
        .unwrap()
        .clone();
    assert_eq!(failed.state, RunState::Failed);
    assert_eq!(failed.failure.as_ref().unwrap().code, "does_not_fit");
    assert!(nodes[0].snapshot().endpoints.is_empty());
    let catalog = http_models(address, &token).await;
    assert_eq!(catalog.0, 200);
    assert!(catalog.1["data"].as_array().unwrap().is_empty());
    for (index, stage) in no_fit_record.plan.replicas[0].iter().enumerate() {
        if stage.device == "node-0" {
            assert!(
                nodes[0]
                    .stage_runtime()
                    .spec(no_fit_run, index as u16)
                    .is_err()
            );
        }
    }
    assert!(
        nodes[0]
            .fabric_grants()
            .active(now_ms())
            .iter()
            .all(|grant| grant.run != no_fit_run)
    );

    let request = ApiRequest {
        id: "receipt".into(),
        token,
        action: ApiAction::Query {
            query: Query::UsageReceipt {
                request_id: "1".into(),
            },
        },
    };
    let receipt = nodes[0].handle(request, false);
    assert!(receipt.result.ok, "{receipt:?}");
    let receipt = receipt.result.data.unwrap();
    assert!(!receipt.to_string().contains("PRIVATE"));
    let receipt: cet_core::UsageReceipt = serde_json::from_value(receipt).unwrap();
    let key = LocalRuntime::credential(roots[0].path(), "mesh.key")
        .unwrap()
        .parse::<iroh_base::SecretKey>()
        .unwrap();
    receipt.verify(&key.public()).unwrap();
    let audit = nodes[0]
        .query(Query::Audit {
            after: 0,
            limit: 1000,
        })
        .data
        .unwrap();
    assert_eq!(audit["verified"], true);
    assert!(!audit.to_string().contains("PRIVATE"));
    assert!(
        !nodes[0]
            .query(Query::Snapshot)
            .data
            .unwrap()
            .to_string()
            .contains("PRIVATE")
    );
    for name in ["state.db", "state.db-wal", "state.db-shm"] {
        let path = roots[0].path().join(name);
        if path.exists() {
            assert!(
                !String::from_utf8_lossy(&std::fs::read(path).unwrap()).contains("PRIVATE"),
                "{name}"
            );
        }
    }
    serving.abort();
    watcher.abort();
    for server in servers {
        server.abort();
    }
    for endpoint in endpoints {
        endpoint.close().await;
    }
    for fusion in fusions {
        fusion.shutdown();
    }
}

fn chat_content(response: &str) -> String {
    let body = response.split_once("\r\n\r\n").unwrap().1;
    serde_json::from_str::<serde_json::Value>(body).unwrap()["choices"][0]["message"]["content"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn http_models(address: std::net::SocketAddr, token: &str) -> (u16, serde_json::Value) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let request = "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer ".to_owned()
        + token
        + "\r\nConnection: close\r\n\r\n";
    let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut bytes = Vec::new();
    stream.read_to_end(&mut bytes).await.unwrap();
    let text = String::from_utf8(bytes).unwrap();
    let status = text.split_whitespace().nth(1).unwrap().parse().unwrap();
    let body = text.split_once("\r\n\r\n").unwrap().1;
    (status, serde_json::from_str(body).unwrap())
}

async fn http_chat(
    address: std::net::SocketAddr,
    token: &str,
    model: &str,
    content: &str,
    max_tokens: u32,
) -> (u16, String) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let body = serde_json::json!({"model":model,"messages":[{"role":"user","content":content}],"max_tokens":max_tokens,"stream":false});
    let request = format!(
        "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        serde_json::to_vec(&body).unwrap().len()
    );
    let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut bytes = Vec::new();
    stream.read_to_end(&mut bytes).await.unwrap();
    let text = String::from_utf8(bytes).unwrap();
    let status = text.split_whitespace().nth(1).unwrap().parse().unwrap();
    (status, text)
}

fn approve(core: &LocalRuntime, result: cet_api::CmdResult) -> serde_json::Value {
    assert!(result.ok, "{result:?}");
    let id = result.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let result = core.dispatch(Command::Approve { id });
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}

struct FixedTopology(std::sync::Mutex<cet_core::ClusterTopology>);

impl cet_core::ClusterTopologyProvider for FixedTopology {
    fn topology(&self) -> anyhow::Result<cet_core::ClusterTopology> {
        Ok(self.0.lock().unwrap().clone())
    }
}

fn fixed_topology(host: &str) -> std::sync::Arc<FixedTopology> {
    std::sync::Arc::new(FixedTopology(std::sync::Mutex::new(
        cet_core::ClusterTopology {
            generation: format!("{host}-generation"),
            devices: vec![cet_plan::PlanDevice {
                id: format!("{host}:cpu"),
                host: host.into(),
                kind: cet_plan::DeviceKind::Cpu,
                budget_bytes: 512 * 1024 * 1024,
                read_gbps: Some(10.0),
                trust: cet_plan::Trust::Own,
            }],
            links: vec![],
            unavailable: vec![],
        },
    )))
}

fn profile_request(token: &str) -> cet_api::ApiRequest {
    cet_api::ApiRequest {
        id: "device-profile".into(),
        token: token.into(),
        action: cet_api::ApiAction::Query {
            query: cet_api::Query::ClusterDeviceProfile,
        },
    }
}

fn cluster_token_with_hosting(runtime: &LocalRuntime, may_host: bool) -> String {
    approve(
        runtime,
        runtime.dispatch(Command::IssueClusterToken {
            name: "topology".into(),
            pod_id: Some("pod-a".into()),
            expires_s: 3600,
            models: vec!["m".into()],
            max_requests_per_minute: 60,
            max_sensitivity: "private".into(),
            may_host,
            may_generate: false,
        }),
    )["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
fn peer_device_profiles_require_a_hosting_cluster_credential() {
    let root = tempfile::tempdir().unwrap();
    let runtime = LocalRuntime::open(root.path(), None, 0).unwrap();
    runtime.set_cluster_topology_provider(fixed_topology("host-a"));
    let owner = LocalRuntime::credential(root.path(), "owner.token").unwrap();
    let local = runtime.handle(profile_request(&owner), false);
    assert!(local.result.ok, "{local:?}");
    assert_eq!(
        local.result.data.unwrap()["devices"]
            .as_array()
            .unwrap()
            .len(),
        1
    );

    let remote_owner = runtime.handle_from_peer(profile_request(&owner), "node-x");
    assert_eq!(
        remote_owner.result.error.unwrap().code,
        "forbidden",
        "remote owner credentials must not read device profiles"
    );

    let pod = approve(
        &runtime,
        runtime.dispatch(Command::CreatePod {
            node_id: runtime.snapshot().nodes[0].id.clone(),
            name: "tenant-pod".into(),
            location: "managed".into(),
            // The credential test needs a tenant Pod, not a native driver.
            tier: cet_api::IsolationTier::T1,
            quota_gb: 1.0,
            net: cet_api::NetPolicy::None,
        }),
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let tenant = approve(
        &runtime,
        runtime.dispatch(Command::IssueToken {
            name: "tenant".into(),
            pod_id: Some(pod),
            expires_s: 60,
        }),
    );
    let tenant = tenant["token"].as_str().unwrap().to_owned();
    let tenant = runtime.handle_from_peer(profile_request(&tenant), "node-x");
    assert_eq!(tenant.result.error.unwrap().code, "forbidden");

    let reader = cluster_token_with_hosting(&runtime, false);
    let reader = runtime.handle_from_peer(profile_request(&reader), "node-b");
    assert_eq!(
        reader.result.error.unwrap().code,
        "forbidden",
        "a may_generate-only credential must not host"
    );

    let hoster = cluster_token_with_hosting(&runtime, true);
    let hoster = runtime.handle_from_peer(profile_request(&hoster), "node-b");
    assert!(hoster.result.ok, "{hoster:?}");
    assert_eq!(hoster.result.data.unwrap()["devices"][0]["host"], "host-a");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn mesh_topology_merges_local_and_peer_devices() {
    use cet_api::ApiRequest;

    let roots = (0..2)
        .map(|_| tempfile::tempdir().unwrap())
        .collect::<Vec<_>>();
    let nodes = roots
        .iter()
        .map(|root| std::sync::Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap()))
        .collect::<Vec<_>>();
    nodes[0].set_cluster_topology_provider(fixed_topology("host-a"));
    nodes[1].set_cluster_topology_provider(fixed_topology("host-b"));
    let server_endpoint = cet_net::bind_mesh(
        LocalRuntime::credential(roots[1].path(), "mesh.key")
            .unwrap()
            .parse()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let client_endpoint = cet_net::bind_mesh(
        LocalRuntime::credential(roots[0].path(), "mesh.key")
            .unwrap()
            .parse()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let handler = nodes[1].clone();
    let server = tokio::spawn(serve_mesh_with_services(
        server_endpoint.clone(),
        Arc::new(|_| true),
        Arc::new(move |peer, request: ApiRequest| {
            handler.handle_from_peer(request, &peer.to_string())
        }),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        HashMap::new(),
    ));
    let token = cluster_token_with_hosting(&nodes[1], true);
    let peer_file = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(
        peer_file.path(),
        serde_json::to_vec(&serde_json::json!({"peers":[{
            "node_id":"node-b",
            "address":server_endpoint.addr(),
            "credential":{"kind":"scoped","token":token}
        }]}))
        .unwrap(),
    )
    .unwrap();
    let topology = std::sync::Arc::new(
        cetd::topology::MeshTopology::new(
            client_endpoint.clone(),
            cet_core::PeerCatalog::load(peer_file.path()).unwrap(),
            nodes[0].clone(),
        )
        .unwrap(),
    );
    let probe = topology.clone();
    let merged = tokio::task::spawn_blocking(move || probe.topology())
        .await
        .unwrap()
        .unwrap();
    let hosts = merged
        .devices
        .iter()
        .map(|device| device.host.as_str())
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(hosts, ["host-a", "host-b"].into_iter().collect());
    assert!(
        merged
            .devices
            .iter()
            .any(|device| device.id == "host-a:cpu")
    );
    assert!(
        merged
            .devices
            .iter()
            .any(|device| device.id == "host-b:cpu")
    );
    assert_eq!(merged.generation.len(), 64);
    let probe = topology.clone();
    let again = tokio::task::spawn_blocking(move || probe.topology())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(merged.generation, again.generation);
    server.abort();
    client_endpoint.close().await;
    server_endpoint.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_silent_peer_is_skipped_without_failing_the_topology() {
    let roots = (0..2)
        .map(|_| tempfile::tempdir().unwrap())
        .collect::<Vec<_>>();
    let nodes = roots
        .iter()
        .map(|root| std::sync::Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap()))
        .collect::<Vec<_>>();
    nodes[0].set_cluster_topology_provider(fixed_topology("host-a"));
    nodes[1].set_cluster_topology_provider(fixed_topology("host-b"));
    let server_endpoint = cet_net::bind_mesh(
        LocalRuntime::credential(roots[1].path(), "mesh.key")
            .unwrap()
            .parse()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let client_endpoint = cet_net::bind_mesh(
        LocalRuntime::credential(roots[0].path(), "mesh.key")
            .unwrap()
            .parse()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let server = tokio::spawn(serve_mesh_with_services(
        server_endpoint.clone(),
        Arc::new(|_| true),
        Arc::new(|_, _| {
            std::thread::sleep(Duration::from_secs(3));
            unreachable!("silent peer never answers")
        }),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        HashMap::new(),
    ));
    let token = cluster_token_with_hosting(&nodes[1], true);
    let peer_file = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(
        peer_file.path(),
        serde_json::to_vec(&serde_json::json!({"peers":[{
            "node_id":"node-b",
            "address":server_endpoint.addr(),
            "credential":{"kind":"scoped","token":token}
        }]}))
        .unwrap(),
    )
    .unwrap();
    let topology = std::sync::Arc::new(
        cetd::topology::MeshTopology::new(
            client_endpoint.clone(),
            cet_core::PeerCatalog::load(peer_file.path()).unwrap(),
            nodes[0].clone(),
        )
        .unwrap(),
    );
    let started = std::time::Instant::now();
    let merged = tokio::task::spawn_blocking(move || topology.topology())
        .await
        .unwrap()
        .unwrap();
    assert!(started.elapsed() < Duration::from_secs(3));
    assert_eq!(merged.devices.len(), 1, "{merged:?}");
    assert_eq!(merged.devices[0].host, "host-a");
    server.abort();
    client_endpoint.close().await;
    server_endpoint.close().await;
}

fn probe_test_config() -> cet_fabric::probe::ProbeConfig {
    cet_fabric::probe::ProbeConfig {
        pings: 5,
        burst_bytes: 512 * 1024,
    }
}

async fn probe_once(
    client: &cet_net::Endpoint,
    address: cet_net::EndpointAddr,
) -> std::result::Result<cet_fabric::probe::LinkProbe, String> {
    let connection = client
        .connect(address, cet_fabric::probe::PROBE_ALPN)
        .await
        .map_err(|error| error.to_string())?;
    let (send, recv) = connection
        .open_bi()
        .await
        .map_err(|error| error.to_string())?;
    let mut io = tokio::io::join(recv, send);
    cet_fabric::probe::run_probe(&mut io, &probe_test_config())
        .await
        .map_err(|error| error.to_string())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn probe_service_is_reachable_only_for_admitted_peers() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let admitted = Arc::new(AtomicBool::new(false));
    let gate = admitted.clone();
    let server_endpoint = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let mut services = HashMap::new();
    services.insert(
        cet_fabric::probe::PROBE_ALPN,
        cet_fabric::probe::probe_service(),
    );
    let server = tokio::spawn(serve_mesh_with_services(
        server_endpoint.clone(),
        Arc::new(move |_| gate.load(Ordering::SeqCst)),
        Arc::new(|_, _| unreachable!("探测不走控制通道")),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        services,
    ));
    let client_endpoint = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();

    let rejected = tokio::time::timeout(
        Duration::from_secs(10),
        probe_once(&client_endpoint, server_endpoint.addr()),
    )
    .await
    .expect("未配对探测必须快速失败");
    assert!(rejected.is_err(), "未配对 peer 不得探测: {rejected:?}");

    admitted.store(true, Ordering::SeqCst);
    let probe = tokio::time::timeout(
        Duration::from_secs(10),
        probe_once(&client_endpoint, server_endpoint.addr()),
    )
    .await
    .expect("已配对探测超时")
    .expect("已配对 peer 应能探测");
    assert!(probe.rtt_p50_ms > 0.0, "{probe:?}");
    assert!(probe.down_mbps > 0.0, "{probe:?}");

    server.abort();
    client_endpoint.close().await;
    server_endpoint.close().await;
}

async fn probe_peer_fixture(
    services: HashMap<&'static [u8], cet_net::ServiceHandler>,
) -> (
    Vec<tempfile::TempDir>,
    std::sync::Arc<cetd::topology::MeshTopology>,
    cet_core::PeerCatalog,
    cet_net::Endpoint,
    cet_net::Endpoint,
    tokio::task::JoinHandle<anyhow::Result<()>>,
) {
    let roots = (0..2)
        .map(|_| tempfile::tempdir().unwrap())
        .collect::<Vec<_>>();
    let nodes = roots
        .iter()
        .map(|root| Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap()))
        .collect::<Vec<_>>();
    nodes[0].set_cluster_topology_provider(fixed_topology("host-a"));
    nodes[1].set_cluster_topology_provider(fixed_topology("host-b"));
    let server_endpoint = cet_net::bind_mesh(
        LocalRuntime::credential(roots[1].path(), "mesh.key")
            .unwrap()
            .parse()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let client_endpoint = cet_net::bind_mesh(
        LocalRuntime::credential(roots[0].path(), "mesh.key")
            .unwrap()
            .parse()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let handler = nodes[1].clone();
    let server = tokio::spawn(serve_mesh_with_services(
        server_endpoint.clone(),
        Arc::new(|_| true),
        Arc::new(move |peer, request: cet_api::ApiRequest| {
            handler.handle_from_peer(request, &peer.to_string())
        }),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        services,
    ));
    let token = cluster_token_with_hosting(&nodes[1], true);
    let peer_file = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(
        peer_file.path(),
        serde_json::to_vec(&serde_json::json!({"peers":[{
            "node_id":"node-b",
            "address":server_endpoint.addr(),
            "credential":{"kind":"scoped","token":token}
        }]}))
        .unwrap(),
    )
    .unwrap();
    let peers = cet_core::PeerCatalog::load(peer_file.path()).unwrap();
    let topology = Arc::new(
        cetd::topology::MeshTopology::new(client_endpoint.clone(), peers.clone(), nodes[0].clone())
            .unwrap(),
    );
    (
        roots,
        topology,
        peers,
        client_endpoint,
        server_endpoint,
        server,
    )
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn link_refresh_writes_measured_links_into_the_topology() {
    let mut services = HashMap::new();
    services.insert(
        cet_fabric::probe::PROBE_ALPN,
        cet_fabric::probe::probe_service(),
    );
    let (_roots, topology, peers, client_endpoint, server_endpoint, server) =
        probe_peer_fixture(services).await;
    let refresher = cetd::topology::LinkRefresher::new(
        client_endpoint.clone(),
        peers,
        topology.clone(),
        Duration::from_secs(60),
        Duration::from_secs(5),
    );
    refresher.refresh().await;

    let probe = topology.clone();
    let merged = tokio::task::spawn_blocking(move || probe.topology())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(merged.links.len(), 1, "{merged:?}");
    let link = &merged.links[0];
    assert_eq!(link.b, "node-b");
    assert!(link.rtt_ms > 0.0, "{link:?}");
    assert!(link.gbps > 0.0, "{link:?}");
    assert!(!link.relayed, "{link:?}");

    server.abort();
    client_endpoint.close().await;
    server_endpoint.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_failed_probe_leaves_previous_links_untouched() {
    let (_roots, topology, peers, client_endpoint, server_endpoint, server) =
        probe_peer_fixture(HashMap::new()).await;
    let previous = cet_plan::PlanLink {
        a: "host-a".into(),
        b: "node-b".into(),
        rtt_ms: 12.5,
        gbps: 0.8,
        relayed: false,
    };
    topology.refresh_links(vec![previous.clone()]);
    let refresher = cetd::topology::LinkRefresher::new(
        client_endpoint.clone(),
        peers,
        topology.clone(),
        Duration::from_secs(60),
        Duration::from_secs(2),
    );
    refresher.refresh().await;
    let probe = topology.clone();
    let merged = tokio::task::spawn_blocking(move || probe.topology())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(merged.links, vec![previous]);

    server.abort();
    client_endpoint.close().await;
    server_endpoint.close().await;
}
