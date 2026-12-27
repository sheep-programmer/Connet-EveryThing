use cet_api::{ApiAction, ApiRequest, Command, Core, Query, StageDto};
use cet_core::{
    ClusterTopology, ClusterTopologyProvider, JoinStatus, LocalRuntime, PeerAdapter, RunState,
    UnavailableHost,
};
use cet_fabric::frame::RunId;
use cet_model::*;
use cet_plan::{DeviceKind, PlanDevice, PlanLink, Trust};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

fn model_fixture_with_layers(layers: u32) -> (SignedManifest, HashMap<String, Vec<u8>>) {
    fn shard(bytes: Vec<u8>) -> ShardSpec {
        let hash = *blake3::hash(&bytes).as_bytes();
        ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
        }
    }
    let common = shard(vec![1; 12]);
    let layer_shards = (0..layers)
        .map(|layer| shard(vec![2 + layer as u8; 8]))
        .collect::<Vec<_>>();
    let mut tensors = vec![
        TensorSpec {
            name: "token_embedding".into(),
            shard: common.id.clone(),
            offset: 0,
            len: 4,
            shape: vec![1],
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        },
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
    ];
    for (layer, shard) in layer_shards.iter().enumerate() {
        tensors.push(TensorSpec {
            name: format!("layers.{layer}.attn_norm"),
            shard: shard.id.clone(),
            offset: 0,
            len: 8,
            shape: vec![2],
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
    }
    let signed = sign_manifest(
        UnsignedManifest {
            name: "cluster-test".into(),
            config: ModelConfig {
                architecture: "cet_decoder_v1".into(),
                hidden_size: 1,
                intermediate_size: 1,
                layers,
                attention_heads: 1,
                kv_heads: 1,
                head_dim: 1,
                vocab_size: 1,
                max_context: 8,
                rms_norm_eps: 1e-5,
                rope_theta: 10_000.0,
                experts: None,
            },
            shards: std::iter::once(common.clone())
                .chain(layer_shards.iter().cloned())
                .collect(),
            tensors,
            tokenizer: None,
        },
        &iroh_base::SecretKey::generate(),
    );
    let sources = std::iter::once((common.id, vec![1; 12]))
        .chain(
            layer_shards
                .into_iter()
                .enumerate()
                .map(|(layer, shard)| (shard.id, vec![2 + layer as u8; 8])),
        )
        .collect();
    (signed, sources)
}

fn import_model(core: &LocalRuntime) -> (String, tempfile::TempDir) {
    import_model_with_layers(core, 1)
}

fn import_model_with_layers(core: &LocalRuntime, layers: u32) -> (String, tempfile::TempDir) {
    let objects = tempfile::tempdir().unwrap();
    let (signed, sources) = model_fixture_with_layers(layers);
    for (id, bytes) in sources {
        fs::write(objects.path().join(id), bytes).unwrap();
    }
    let pending = core.dispatch(Command::ModelImport {
        manifest: serde_json::to_vec(&signed).unwrap(),
        object_root: objects.path().to_string_lossy().into_owned(),
    });
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let result = core.dispatch(Command::Approve { id });
    assert!(result.ok, "{result:?}");
    (
        result.data.unwrap()["model_id"]
            .as_str()
            .unwrap()
            .to_owned(),
        objects,
    )
}

fn topology(generation: &str) -> ClusterTopology {
    ClusterTopology {
        generation: generation.into(),
        devices: vec![PlanDevice {
            id: "device-a".into(),
            host: "node-a".into(),
            kind: DeviceKind::Cpu,
            budget_bytes: 1024 * 1024 * 1024,
            read_gbps: Some(1.0),
            trust: Trust::Own,
        }],
        links: vec![],
        unavailable: vec![],
    }
}

struct StaticTopology(Mutex<ClusterTopology>);
impl ClusterTopologyProvider for StaticTopology {
    fn topology(&self) -> anyhow::Result<ClusterTopology> {
        Ok(self.0.lock().unwrap().clone())
    }
}

fn configured_core(root: &std::path::Path) -> LocalRuntime {
    let core = LocalRuntime::open(root, None, 0).unwrap();
    core.set_cluster_topology_provider(Arc::new(StaticTopology(Mutex::new(topology("one")))));
    core
}

fn approve(core: &LocalRuntime, result: cet_api::CmdResult) -> Value {
    assert!(result.ok, "{result:?}");
    let id = result.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let approved = core.dispatch(Command::Approve { id });
    assert!(approved.ok, "{approved:?}");
    approved.data.unwrap()
}

fn cluster_token(core: &LocalRuntime, model_id: &str, may_generate: bool) -> String {
    let result = core.dispatch(Command::IssueClusterToken {
        name: "cluster-test".into(),
        pod_id: Some("cluster-pod".into()),
        expires_s: 3_600,
        models: vec![model_id.into()],
        max_requests_per_minute: 60,
        max_sensitivity: "private".into(),
        may_host: true,
        may_generate,
    });
    approve(core, result)["token"].as_str().unwrap().to_owned()
}

#[test]
fn cluster_start_requires_one_owner_approval_and_remote_join_approval() {
    let remote_root = tempfile::tempdir().unwrap();
    let remote = configured_core(remote_root.path());
    let (model_id, _objects) = import_model(&remote);
    let token = cluster_token(&remote, &model_id, true);
    let coordinator = cet_net::SecretKey::generate().public().to_string();
    let run = RunId([8; 16]);
    let join = || ApiRequest {
        id: "remote-join".into(),
        token: token.clone(),
        action: ApiAction::Command {
            command: Command::JoinCluster {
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
                coordinator: coordinator.clone(),
                source: "node-a".into(),
                sensitivity: "private".into(),
                ttl_seconds: 3_600,
            },
        },
    };
    let pending = remote.handle_from_peer(join(), "peer-a");
    assert!(pending.result.ok, "{pending:?}");
    assert_eq!(pending.result.data.unwrap()["status"], "pending_approval");
    let remote_approve = remote.handle_from_peer(
        ApiRequest {
            id: "remote-approve".into(),
            token: token.clone(),
            action: ApiAction::Command {
                command: Command::Approve {
                    id: "anything".into(),
                },
            },
        },
        "peer-a",
    );
    assert!(!remote_approve.result.ok);
    let approval = remote.snapshot().approvals[0].id.clone();
    let joined = remote.dispatch(Command::Approve { id: approval });
    assert!(joined.ok, "{joined:?}");
    let replay = remote.handle_from_peer(join(), "peer-a");
    assert!(replay.result.ok, "{replay:?}");

    let local_root = tempfile::tempdir().unwrap();
    let local = configured_core(local_root.path());
    let (local_model, _local_objects) = import_model(&local);
    let plan = local.dispatch(Command::ClusterPlan {
        model_id: local_model.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let plan_id = plan.data.unwrap()["plan_id"].as_str().unwrap().to_owned();
    let local_token = cluster_token(&local, &local_model, true);
    let remote_start = local.handle_from_peer(
        ApiRequest {
            id: "remote-start".into(),
            token: local_token,
            action: ApiAction::Command {
                command: Command::ClusterStart {
                    plan_id: plan_id.clone(),
                    alternative: Some(0),
                },
            },
        },
        "peer-a",
    );
    assert!(!remote_start.result.ok);
    let start = local.dispatch(Command::ClusterStart {
        plan_id,
        alternative: Some(0),
    });
    let started = approve(&local, start);
    assert!(started["run_id"].as_str().is_some());
}

struct BlockingAdapter {
    entered: (Mutex<bool>, Condvar),
    release: (Mutex<bool>, Condvar),
}
impl BlockingAdapter {
    fn new() -> Self {
        Self {
            entered: (Mutex::new(false), Condvar::new()),
            release: (Mutex::new(false), Condvar::new()),
        }
    }
}
impl PeerAdapter for BlockingAdapter {
    fn join(&self, _run: RunId, _model_id: &str, _sensitivity: &str) -> anyhow::Result<JoinStatus> {
        let mut entered = self.entered.0.lock().unwrap();
        *entered = true;
        self.entered.1.notify_all();
        drop(entered);
        let mut released = self.release.0.lock().unwrap();
        while !*released {
            released = self.release.1.wait(released).unwrap();
        }
        Ok(JoinStatus::Joined)
    }
    fn prepare(&self, _run: RunId) -> anyhow::Result<()> {
        Ok(())
    }
    fn load(&self, _run: RunId) -> anyhow::Result<()> {
        Ok(())
    }
    fn warm(&self, _run: RunId) -> anyhow::Result<()> {
        Ok(())
    }
}

#[path = "common/mod.rs"]
mod common;

#[test]
fn local_peer_adapter_runs_default_single_node_cluster() {
    let root = tempfile::tempdir().unwrap();
    let core = Arc::new(configured_core(root.path()));
    let package = common::tiny_model(&core.model_store(), "PRIVATE");
    let model_id = package.id().to_owned();
    let owner = LocalRuntime::credential(root.path(), "owner.token").unwrap();
    let coordinator = LocalRuntime::credential(root.path(), "mesh.key")
        .unwrap()
        .parse::<cet_net::SecretKey>()
        .unwrap()
        .public();
    core.set_peer_adapter(Arc::new(cet_core::LocalPeerAdapter::new(
        &core,
        owner,
        coordinator,
    )));
    let plan = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    assert!(plan.ok, "{plan:?}");
    let plan_id = plan.data.unwrap()["plan_id"].as_str().unwrap().to_owned();
    let started = approve(
        &core,
        core.dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(0),
        }),
    );
    let run: RunId = started["run_id"].as_str().unwrap().parse().unwrap();
    for _ in 0..200 {
        let pending = core.query(Query::Snapshot).data.unwrap()["approvals"]
            .as_array()
            .unwrap()
            .clone();
        for approval in pending {
            assert!(
                core.dispatch(Command::Approve {
                    id: approval["id"].as_str().unwrap().into(),
                })
                .ok
            );
        }
        if core.supervisor_snapshot().run(&run).unwrap().state == RunState::Serving {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(
        core.supervisor_snapshot().run(&run).unwrap().state,
        RunState::Serving,
        "{:?}",
        core.supervisor_snapshot().run(&run).unwrap()
    );
    assert!(core.stage_runtime().metrics(run, 0).is_ok());
}

#[test]
fn cluster_commands_do_not_hold_inner_lock_across_mesh_io() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_id, _objects) = import_model(&core);
    let adapter = Arc::new(BlockingAdapter::new());
    core.set_peer_adapter(adapter.clone());
    let plan = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let plan_id = plan.data.unwrap()["plan_id"].as_str().unwrap().to_owned();
    let started = approve(
        &core,
        core.dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(0),
        }),
    );
    let run: RunId = started["run_id"].as_str().unwrap().parse().unwrap();
    let mut entered = adapter.entered.0.lock().unwrap();
    while !*entered {
        entered = adapter.entered.1.wait(entered).unwrap();
    }
    drop(entered);
    std::thread::scope(|scope| {
        let (send, recv) = std::sync::mpsc::channel();
        let core_ref = &core;
        scope.spawn(move || {
            let info = core_ref.query(Query::Info);
            let local = core_ref.dispatch(Command::CheckLocation { path: "/".into() });
            send.send((info.ok, local.ok)).unwrap();
        });
        // A real deadlock never returns, so any finite bound catches it. The bound is
        // generous because a loaded machine can take over a second for Query::Info
        // (measured at 1.3 s under load 20+, while CheckLocation returned in under 1 ms).
        assert_eq!(
            recv.recv_timeout(Duration::from_secs(30)).unwrap(),
            (true, true)
        );
    });
    *adapter.release.0.lock().unwrap() = true;
    adapter.release.1.notify_all();
    for _ in 0..100 {
        if core.supervisor_snapshot().run(&run).unwrap().state == RunState::Serving {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(
        core.supervisor_snapshot().run(&run).unwrap().state,
        RunState::Serving
    );
}

fn scoped_request(
    core: &LocalRuntime,
    token: &str,
    id: &str,
    action: ApiAction,
) -> cet_api::CmdResult {
    core.handle(
        ApiRequest {
            id: id.into(),
            token: token.into(),
            action,
        },
        false,
    )
    .result
}

fn start_scoped_model(core: &LocalRuntime, model_id: String) -> RunId {
    let planned = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let plan_id = planned.data.unwrap()["plan_id"]
        .as_str()
        .unwrap()
        .to_owned();
    approve(
        core,
        core.dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(0),
        }),
    )["run_id"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap()
}

#[test]
fn generation_credential_cannot_stop_another_models_run() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_a, _objects_a) = import_model_with_layers(&core, 1);
    let (model_b, _objects_b) = import_model_with_layers(&core, 2);
    let token = cluster_token(&core, &model_a, true);
    let run_b = start_scoped_model(&core, model_b);
    let stopped = scoped_request(
        &core,
        &token,
        "foreign-stop",
        ApiAction::Command {
            command: Command::ClusterStop {
                run_id: run_b.to_string(),
                drain_seconds: 0,
            },
        },
    );
    assert!(!stopped.ok);
    assert_eq!(stopped.error.unwrap().code, "forbidden");
}

#[test]
fn model_list_and_cluster_status_are_filtered_by_credential_scope() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_a, _objects_a) = import_model_with_layers(&core, 1);
    let (model_b, _objects_b) = import_model_with_layers(&core, 2);
    let token = cluster_token(&core, &model_a, true);
    let run_a = start_scoped_model(&core, model_a.clone());
    let run_b = start_scoped_model(&core, model_b);
    let models = scoped_request(
        &core,
        &token,
        "scoped-models",
        ApiAction::Query {
            query: Query::ModelList,
        },
    );
    assert!(models.ok, "{models:?}");
    let models = models.data.unwrap();
    assert_eq!(models["models"].as_array().unwrap().len(), 1);
    assert_eq!(models["models"][0]["id"], model_a);
    let status = scoped_request(
        &core,
        &token,
        "scoped-status",
        ApiAction::Query {
            query: Query::ClusterStatus { run_id: None },
        },
    );
    assert!(status.ok, "{status:?}");
    let runs = status.data.unwrap()["runs"].as_array().unwrap().clone();
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["run"], run_a.to_string());
    assert_ne!(runs[0]["run"], run_b.to_string());
}

struct FailingLoadAdapter {
    stops: AtomicUsize,
}
impl PeerAdapter for FailingLoadAdapter {
    fn join(&self, _run: RunId, _model_id: &str, _sensitivity: &str) -> anyhow::Result<JoinStatus> {
        Ok(JoinStatus::Joined)
    }
    fn prepare(&self, _run: RunId) -> anyhow::Result<()> {
        Ok(())
    }
    fn load(&self, _run: RunId) -> anyhow::Result<()> {
        Err(cet_core::MeshStageError::new("device-b", "injected second-stage load failure").into())
    }
    fn warm(&self, _run: RunId) -> anyhow::Result<()> {
        Ok(())
    }
    fn stop(&self, _run: RunId) -> anyhow::Result<()> {
        self.stops.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

#[test]
fn stage_failure_attributes_the_failed_device_and_cleans_up_partial_work() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let devices = ["device-a", "device-b"]
        .into_iter()
        .map(|id| PlanDevice {
            id: id.into(),
            host: id.into(),
            kind: DeviceKind::Cpu,
            budget_bytes: 1024 * 1024 * 1024,
            read_gbps: Some(1.0),
            trust: Trust::Own,
        })
        .collect();
    core.set_cluster_topology_provider(Arc::new(StaticTopology(Mutex::new(ClusterTopology {
        generation: "two-devices".into(),
        devices,
        links: vec![],
        unavailable: vec![],
    }))));
    let (model_id, _objects) = import_model_with_layers(&core, 2);
    let adapter = Arc::new(FailingLoadAdapter {
        stops: AtomicUsize::new(0),
    });
    core.set_peer_adapter(adapter.clone());
    let planned = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let planned = planned.data.unwrap();
    let plan_id = planned["plan_id"].as_str().unwrap().to_owned();
    let started = approve(
        &core,
        core.dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(0),
        }),
    );
    let run: RunId = started["run_id"].as_str().unwrap().parse().unwrap();
    for _ in 0..100 {
        if core.supervisor_snapshot().run(&run).unwrap().state == RunState::Failed {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let snapshot = core.supervisor_snapshot();
    assert_eq!(snapshot.run(&run).unwrap().state, RunState::Failed);
    assert_eq!(snapshot.failures.consecutive["device-b"], 1);
    assert!(!snapshot.failures.consecutive.contains_key("device-a"));
    assert_eq!(adapter.stops.load(Ordering::SeqCst), 1);
}

#[test]
fn expired_cluster_plan_is_rejected_before_owner_approval() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_id, _objects) = import_model(&core);
    let now = Arc::new(Mutex::new(1_000_000));
    core.set_cluster_clock({
        let now = now.clone();
        Arc::new(move || *now.lock().unwrap())
    });
    let planned = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let plan_id = planned.data.unwrap()["plan_id"]
        .as_str()
        .unwrap()
        .to_owned();
    *now.lock().unwrap() += 60_001;
    let started = core.dispatch(Command::ClusterStart {
        plan_id,
        alternative: Some(0),
    });
    assert!(!started.ok);
    assert!(core.snapshot().approvals.is_empty());
}

#[test]
fn plan_is_recomputed_from_signed_model_and_current_profiles() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_id, _objects) = import_model(&core);
    let provider = Arc::new(StaticTopology(Mutex::new(topology("one"))));
    core.set_cluster_topology_provider(provider.clone());
    let first = core.dispatch(Command::ClusterPlan {
        model_id: model_id.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    assert!(first.ok, "{first:?}");
    let stale = first.data.unwrap()["plan_id"].as_str().unwrap().to_owned();
    *provider.0.lock().unwrap() = topology("two");
    let second = core.dispatch(Command::ClusterPlan {
        model_id: model_id.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let fresh = second.data.unwrap()["plan_id"].as_str().unwrap().to_owned();
    assert_ne!(stale, fresh);
    let rejected = core.dispatch(Command::ClusterStart {
        plan_id: stale,
        alternative: Some(0),
    });
    assert!(!rejected.ok);
    let removed = approve(
        &core,
        core.dispatch(Command::ModelRemove {
            model_id: model_id.clone(),
        }),
    );
    assert_eq!(removed["removed"], true);
    let missing = core.dispatch(Command::ClusterStart {
        plan_id: fresh,
        alternative: Some(0),
    });
    assert!(!missing.ok);
    let audit = core.query(Query::Audit {
        after: 0,
        limit: 1_000,
    });
    assert!(!audit.data.unwrap().to_string().contains("CONTENT-MARKER"));
}

fn joined_remote_stage() -> (tempfile::TempDir, LocalRuntime, String, RunId, String) {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_id, _objects) = import_model(&core);
    let token = cluster_token(&core, &model_id, true);
    let coordinator = cet_net::SecretKey::generate().public().to_string();
    let run = RunId([41; 16]);
    let pending = core.handle_from_peer(
        ApiRequest {
            id: "stage-join".into(),
            token: token.clone(),
            action: ApiAction::Command {
                command: Command::JoinCluster {
                    run_id: run.to_string(),
                    model_id,
                    stage: StageDto {
                        index: 0,
                        layer_lo: 0,
                        layer_hi: 1,
                        holds_embed: true,
                        holds_head: true,
                        memory_bytes: 64 * 1024 * 1024,
                    },
                    coordinator: coordinator.clone(),
                    source: "source-node".into(),
                    sensitivity: "private".into(),
                    ttl_seconds: 3_600,
                },
            },
        },
        &coordinator,
    );
    assert!(pending.result.ok, "{pending:?}");
    let approval = core.snapshot().approvals[0].id.clone();
    assert!(core.dispatch(Command::Approve { id: approval }).ok);
    (root, core, token, run, coordinator)
}

#[test]
fn remote_stage_status_uses_the_local_joined_stage_and_model_scope() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let model = common::tiny_model(&core.model_store(), "REMOTE");
    let token = cluster_token(&core, model.id(), true);
    let coordinator = cet_net::SecretKey::generate().public();
    let run = RunId([74; 16]);
    approve(
        &core,
        core.dispatch(Command::JoinCluster {
            run_id: run.to_string(),
            model_id: model.id().into(),
            stage: StageDto {
                index: 1,
                layer_lo: 1,
                layer_hi: 3,
                holds_embed: false,
                holds_head: true,
                memory_bytes: 64 * 1024 * 1024,
            },
            coordinator: coordinator.to_string(),
            source: "source-node".into(),
            sensitivity: "private".into(),
            ttl_seconds: 3600,
        }),
    );
    for command in [
        Command::StageLoad {
            run_id: run.to_string(),
            stage: 1,
            coordinator: coordinator.to_string(),
        },
        Command::StageWarm {
            run_id: run.to_string(),
            stage: 1,
            coordinator: coordinator.to_string(),
        },
    ] {
        let result = core.dispatch(command);
        assert!(result.ok, "{result:?}");
    }
    let response = scoped_request(
        &core,
        &token,
        "remote-stage-status",
        ApiAction::Query {
            query: Query::StageStatus {
                run_id: run.to_string(),
                stage: 1,
            },
        },
    );
    assert!(response.ok, "{response:?}");
    let data = response.data.unwrap();
    assert_eq!(data["layer_lo"], 1);
    assert_eq!(data["layer_hi"], 3);
    assert_eq!(data["forwards"], 1);
    assert!(data["loaded_bytes"].as_u64().unwrap() > 0);
    let wrong = cluster_token(&core, "other-model", true);
    let denied = scoped_request(
        &core,
        &wrong,
        "other-remote-stage",
        ApiAction::Query {
            query: Query::StageStatus {
                run_id: run.to_string(),
                stage: 1,
            },
        },
    );
    assert_eq!(denied.error.unwrap().code, "not_found");
}

#[test]
fn remote_stage_commands_reject_a_spoofed_coordinator() {
    let (_root, core, token, run, coordinator) = joined_remote_stage();
    let stranger = cet_net::SecretKey::generate().public().to_string();
    let response = core.handle_from_peer(
        ApiRequest {
            id: "spoofed-stage".into(),
            token,
            action: ApiAction::Command {
                command: Command::StageLoad {
                    run_id: run.to_string(),
                    stage: 0,
                    coordinator: stranger,
                },
            },
        },
        &coordinator,
    );
    assert!(!response.result.ok);
    assert_eq!(response.result.error.unwrap().code, "forbidden");
}

#[test]
fn pending_join_retries_reuse_one_approval_across_request_ids() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_id, _objects) = import_model(&core);
    let token = cluster_token(&core, &model_id, true);
    let coordinator = cet_net::SecretKey::generate().public().to_string();
    let command = Command::JoinCluster {
        run_id: RunId([73; 16]).to_string(),
        model_id,
        stage: StageDto {
            index: 0,
            layer_lo: 0,
            layer_hi: 1,
            holds_embed: true,
            holds_head: true,
            memory_bytes: 64 * 1024 * 1024,
        },
        coordinator: coordinator.clone(),
        source: "source-node".into(),
        sensitivity: "private".into(),
        ttl_seconds: 3_600,
    };
    let mut approval_ids = Vec::new();
    for attempt in 0..3 {
        let response = core.handle_from_peer(
            ApiRequest {
                id: format!("join-attempt-{attempt}"),
                token: token.clone(),
                action: ApiAction::Command {
                    command: command.clone(),
                },
            },
            &coordinator,
        );
        assert!(response.result.ok, "{response:?}");
        approval_ids.push(
            response.result.data.unwrap()["approval_id"]
                .as_str()
                .unwrap()
                .to_owned(),
        );
    }
    assert_eq!(core.snapshot().approvals.len(), 1);
    assert_eq!(approval_ids[0], approval_ids[1]);
    assert_eq!(approval_ids[1], approval_ids[2]);
}

struct BlockingFetch {
    entered: (Mutex<bool>, Condvar),
    release: (Mutex<bool>, Condvar),
}
impl PeerAdapter for BlockingFetch {
    fn join(&self, _run: RunId, _model_id: &str, _sensitivity: &str) -> anyhow::Result<JoinStatus> {
        unreachable!()
    }
    fn prepare(&self, _run: RunId) -> anyhow::Result<()> {
        unreachable!()
    }
    fn load(&self, _run: RunId) -> anyhow::Result<()> {
        unreachable!()
    }
    fn warm(&self, _run: RunId) -> anyhow::Result<()> {
        unreachable!()
    }
    fn fetch(
        &self,
        _source: &str,
        _model_id: &str,
        _shard_id: &str,
        _offset: u64,
        _limit: u32,
    ) -> anyhow::Result<cet_core::ShardChunk> {
        let mut entered = self.entered.0.lock().unwrap();
        *entered = true;
        self.entered.1.notify_all();
        drop(entered);
        let mut released = self.release.0.lock().unwrap();
        while !*released {
            released = self.release.1.wait(released).unwrap();
        }
        anyhow::bail!("released test fetch")
    }
}

#[test]
fn explicit_selection_is_used_when_starting_without_an_alternative() {
    let root = tempfile::tempdir().unwrap();
    let core = split_core(root.path(), vec![]);
    let (model_id, _objects) = import_model_with_layers(&core, 2);
    let planned = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: vec!["device-b".into(), "device-a".into()],
        cuts: Some(vec![0, 1, 2]),
    });
    assert!(planned.ok, "{planned:?}");
    let plan_id = planned.data.unwrap()["plan_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let started = approve(
        &core,
        core.dispatch(Command::ClusterStart {
            plan_id,
            alternative: None,
        }),
    );
    let run = started["run_id"].as_str().unwrap().parse().unwrap();
    let snapshot = core.supervisor_snapshot();
    let stages = &snapshot.run(&run).unwrap().plan.replicas[0];
    assert_eq!(stages.len(), 2);
    assert_eq!(stages[0].device, "device-b");
    assert_eq!(stages[1].device, "device-a");
}

#[test]
fn an_infeasible_selection_has_no_borrowed_baseline_speed() {
    let root = tempfile::tempdir().unwrap();
    let core = split_core(root.path(), vec![]);
    let (model_id, _objects) = import_model_with_layers(&core, 2);
    let mut topology = split_topology(vec![]);
    topology.devices[1].budget_bytes = 1;
    core.set_cluster_topology_provider(Arc::new(StaticTopology(Mutex::new(topology))));
    let response = preview_query(&core, &model_id, vec!["device-b".into()], Some(vec![0, 2]));
    assert!(response.ok, "{response:?}");
    let data = response.data.unwrap();
    assert_eq!(data["fits"], false);
    assert!(data["baseline"].is_object());
    assert_eq!(data["decode_tok_s_single"], 0.0);
    assert!(data["missing_bytes"].as_u64().unwrap() > 0);
}

#[test]
fn automatic_preview_matches_the_saved_automatic_plan() {
    let root = tempfile::tempdir().unwrap();
    let core = configured_core(root.path());
    let (model_id, _objects) = import_model(&core);
    let preview = preview_query(&core, &model_id, vec![], None).data.unwrap();
    let planned = core
        .dispatch(Command::ClusterPlan {
            model_id,
            sensitivity: "private".into(),
            devices: vec![],
            cuts: None,
        })
        .data
        .unwrap();
    assert_eq!(
        preview["decode_tok_s_single"],
        planned["plans"][0]["predicted"]["decode_tok_s_single"]
    );
}

fn view_device(id: &str, host: &str) -> PlanDevice {
    PlanDevice {
        id: id.into(),
        host: host.into(),
        kind: DeviceKind::Cpu,
        budget_bytes: 1024 * 1024 * 1024,
        read_gbps: Some(1.0),
        trust: Trust::Own,
    }
}

fn split_topology(unavailable: Vec<UnavailableHost>) -> ClusterTopology {
    ClusterTopology {
        generation: "split".into(),
        devices: vec![
            view_device("device-a", "node-a"),
            view_device("device-b", "node-b"),
        ],
        links: vec![PlanLink {
            a: "node-a".into(),
            b: "node-b".into(),
            rtt_ms: 1.5,
            gbps: 2.0,
            relayed: false,
        }],
        unavailable,
    }
}

fn split_core(root: &std::path::Path, unavailable: Vec<UnavailableHost>) -> LocalRuntime {
    let core = LocalRuntime::open(root, None, 0).unwrap();
    core.set_cluster_topology_provider(Arc::new(StaticTopology(Mutex::new(split_topology(
        unavailable,
    )))));
    core
}

#[test]
fn cluster_devices_report_topology_and_unavailable_hosts() {
    let root = tempfile::tempdir().unwrap();
    let core = split_core(
        root.path(),
        vec![UnavailableHost {
            host: "node-b".into(),
            reason: "节点离线".into(),
        }],
    );
    let devices = core.query(Query::ClusterDevices);
    assert!(devices.ok, "{devices:?}");
    let data = devices.data.unwrap();
    assert_eq!(data["generation"], "split");
    let ids = data["devices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|device| device["id"].as_str().unwrap().to_owned())
        .collect::<Vec<_>>();
    assert_eq!(ids, vec!["device-a"]);
    let links = data["links"].as_array().unwrap();
    assert_eq!(links.len(), 1);
    assert_eq!(links[0]["a"], "node-a");
    assert_eq!(links[0]["gbps"], 2.0);
    let unavailable = data["unavailable"].as_array().unwrap();
    assert!(
        unavailable
            .iter()
            .any(|entry| entry["host"] == "node-b" && entry["reason"] == "节点离线"),
        "{unavailable:?}"
    );
}

fn preview_query(
    core: &LocalRuntime,
    model_id: &str,
    devices: Vec<String>,
    cuts: Option<Vec<u32>>,
) -> cet_api::CmdResult {
    core.query(Query::ClusterPreview {
        model_id: model_id.into(),
        devices,
        cuts,
        sensitivity: "private".into(),
    })
}

#[test]
fn cluster_preview_honours_selected_devices_and_manual_cuts() {
    let root = tempfile::tempdir().unwrap();
    let core = split_core(root.path(), vec![]);
    let (model_id, _objects) = import_model_with_layers(&core, 2);
    let devices = vec!["device-b".into(), "device-a".into()];
    let cuts = Some(vec![0, 1, 2]);
    let preview = preview_query(&core, &model_id, devices.clone(), cuts.clone());
    assert!(preview.ok, "{preview:?}");
    let data = preview.data.unwrap();
    let stages = data["stages"].as_array().unwrap();
    assert_eq!(stages.len(), 2);
    assert_eq!(stages[0]["device"], "device-b");
    assert_eq!(stages[0]["layer_hi"], 1);
    assert_eq!(stages[1]["device"], "device-a");
    assert_eq!(stages[1]["layer_lo"], 1);
    assert_eq!(stages[1]["layer_hi"], 2);
    assert_eq!(data["fits"], true);
    assert!(data["confidence"].as_str().is_some());
    let planned = core.dispatch(Command::ClusterPlan {
        model_id: model_id.clone(),
        sensitivity: "private".into(),
        devices: devices.clone(),
        cuts: cuts.clone(),
    });
    assert!(planned.ok, "{planned:?}");
    let planned = planned.data.unwrap();
    let predicted = &planned["plans"][0]["predicted"];
    assert_eq!(data["ttft_ms"], predicted["ttft_ms"]);
    assert_eq!(
        data["decode_tok_s_single"],
        predicted["decode_tok_s_single"]
    );
    assert_eq!(
        data["decode_tok_s_aggregate"],
        predicted["decode_tok_s_aggregate"]
    );
    assert_eq!(data["bottleneck"], predicted["bottleneck"]);
    let automatic = preview_query(&core, &model_id, vec!["device-a".into()], None);
    assert!(automatic.ok, "{automatic:?}");
    let automatic = automatic.data.unwrap();
    assert_eq!(automatic["stages"].as_array().unwrap().len(), 1);
    assert_eq!(automatic["stages"][0]["device"], "device-a");
    assert_eq!(automatic["stages"][0]["layer_hi"], 2);
}

#[test]
fn cluster_preview_rejects_a_device_outside_the_topology() {
    let root = tempfile::tempdir().unwrap();
    let core = split_core(root.path(), vec![]);
    let (model_id, _objects) = import_model_with_layers(&core, 2);
    let missing = preview_query(&core, &model_id, vec!["ghost".into()], None);
    assert!(!missing.ok);
    let error = missing.error.unwrap();
    assert!(error.message.contains("ghost"), "{error:?}");
}

#[test]
fn cluster_plan_record_is_not_returned_after_expiry() {
    let root = tempfile::tempdir().unwrap();
    let core = split_core(root.path(), vec![]);
    let (model_id, _objects) = import_model_with_layers(&core, 2);
    let now = Arc::new(Mutex::new(1_000_000));
    core.set_cluster_clock({
        let now = now.clone();
        Arc::new(move || *now.lock().unwrap())
    });
    let planned = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: vec!["device-a".into()],
        cuts: Some(vec![0, 2]),
    });
    assert!(planned.ok, "{planned:?}");
    let plan_id = planned.data.unwrap()["plan_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let live = core.query(Query::ClusterPlanRecord {
        plan_id: plan_id.clone(),
    });
    assert!(live.ok, "{live:?}");
    assert_eq!(live.data.unwrap()["id"], plan_id);
    *now.lock().unwrap() += 60_001;
    let expired = core.query(Query::ClusterPlanRecord { plan_id });
    assert!(!expired.ok);
    assert_eq!(expired.error.unwrap().code, "not_found");
}

/// 让集群 worker 能在本机真正加载阶段。
fn install_local_adapter(core: &Arc<LocalRuntime>, root: &std::path::Path) {
    let owner = LocalRuntime::credential(root, "owner.token").unwrap();
    let coordinator = LocalRuntime::credential(root, "mesh.key")
        .unwrap()
        .parse::<cet_net::SecretKey>()
        .unwrap()
        .public();
    core.set_peer_adapter(Arc::new(cet_core::LocalPeerAdapter::new(
        core,
        owner,
        coordinator,
    )));
}

fn serving_cluster(root: &std::path::Path) -> (Arc<LocalRuntime>, String) {
    let core = Arc::new(configured_core(root));
    let package = common::tiny_model(&core.model_store(), "PRIVATE");
    let model_id = package.id().to_owned();
    install_local_adapter(&core, root);
    (core, model_id)
}

fn serve_run(core: &Arc<LocalRuntime>, model_id: String) -> RunId {
    let planned = core.dispatch(Command::ClusterPlan {
        model_id,
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    assert!(planned.ok, "{planned:?}");
    let plan_id = planned.data.unwrap()["plan_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let started = approve(
        core,
        core.dispatch(Command::ClusterStart {
            plan_id,
            alternative: Some(0),
        }),
    );
    let run: RunId = started["run_id"].as_str().unwrap().parse().unwrap();
    for _ in 0..300 {
        for approval in core.query(Query::Snapshot).data.unwrap()["approvals"]
            .as_array()
            .unwrap()
            .clone()
        {
            core.dispatch(Command::Approve {
                id: approval["id"].as_str().unwrap().into(),
            });
        }
        if core
            .supervisor_snapshot()
            .run(&run)
            .is_some_and(|record| record.state == RunState::Serving)
        {
            return run;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    panic!(
        "cluster run did not reach serving: {:?}",
        core.supervisor_snapshot().run(&run)
    );
}

#[test]
fn stage_status_reports_live_stage_counters() {
    let root = tempfile::tempdir().unwrap();
    let (core, model_id) = serving_cluster(root.path());
    let run = serve_run(&core, model_id);
    let status = core.query(Query::StageStatus {
        run_id: run.to_string(),
        stage: 0,
    });
    assert!(status.ok, "{status:?}");
    let data = status.data.unwrap();
    assert_eq!(data["run_id"], run.to_string());
    assert_eq!(data["stage"], 0);
    assert_eq!(data["device"], "device-a");
    assert_eq!(data["layer_lo"], 0);
    assert_eq!(data["layer_hi"], 3);
    assert_eq!(data["state"], "serving");
    assert!(data["loaded_bytes"].as_u64().unwrap() > 0);
    assert_eq!(data["forwards"], 1);
    assert_eq!(data["tokens"], 0);
    let far = core.query(Query::StageStatus {
        run_id: run.to_string(),
        stage: 7,
    });
    assert!(!far.ok);
}

#[test]
fn cluster_metrics_report_gateway_queue_and_stage_timing() {
    let root = tempfile::tempdir().unwrap();
    let (core, model_id) = serving_cluster(root.path());
    let run = serve_run(&core, model_id);
    let predicted = core
        .supervisor_snapshot()
        .run(&run)
        .unwrap()
        .plan
        .predicted
        .clone();
    let metrics = core.query(Query::ClusterMetrics {
        run_id: run.to_string(),
    });
    assert!(metrics.ok, "{metrics:?}");
    let data = metrics.data.unwrap();
    assert_eq!(data["run_id"], run.to_string());
    assert_eq!(data["state"], "serving");
    assert!(
        data["endpoint"].is_null(),
        "no HTTP gateway is attached in a core-only runtime"
    );
    assert_eq!(data["queued"], 0);
    assert_eq!(data["active"], 0);
    assert_eq!(data["completed_tokens"], 0);
    assert!(data["stage_ms"].is_array());
    assert!(data["hop_ms"].is_array());
    assert_eq!(data["predicted"]["ttft_ms"], predicted.ttft_ms);
    assert_eq!(
        data["predicted"]["decode_tok_s_aggregate"],
        predicted.decode_tok_s_aggregate
    );
    assert_eq!(data["predicted"]["bottleneck"], predicted.bottleneck);
    let unknown = core.query(Query::ClusterMetrics {
        run_id: RunId([77; 16]).to_string(),
    });
    assert!(!unknown.ok);
    assert_eq!(unknown.error.unwrap().code, "not_found");
}

#[test]
fn cluster_view_queries_respect_credential_model_scope() {
    let root = tempfile::tempdir().unwrap();
    let core = Arc::new(configured_core(root.path()));
    let model_a = common::tiny_model(&core.model_store(), "MODEL-A")
        .id()
        .to_owned();
    let model_b = common::tiny_model(&core.model_store(), "MODEL-B")
        .id()
        .to_owned();
    install_local_adapter(&core, root.path());
    let token = cluster_token(&core, &model_a, true);
    let run_a = serve_run(&core, model_a.clone());
    let run_b = serve_run(&core, model_b.clone());
    let plan_b = core.dispatch(Command::ClusterPlan {
        model_id: model_b.clone(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    });
    let plan_b = plan_b.data.unwrap()["plan_id"].as_str().unwrap().to_owned();
    for (id, query) in [
        (
            "scope-preview",
            Query::ClusterPreview {
                model_id: model_b,
                devices: Vec::new(),
                cuts: None,
                sensitivity: "private".into(),
            },
        ),
        ("scope-plan", Query::ClusterPlanRecord { plan_id: plan_b }),
        (
            "scope-metrics",
            Query::ClusterMetrics {
                run_id: run_b.to_string(),
            },
        ),
        (
            "scope-stage",
            Query::StageStatus {
                run_id: run_b.to_string(),
                stage: 0,
            },
        ),
    ] {
        let denied = scoped_request(&core, &token, id, ApiAction::Query { query });
        assert!(!denied.ok, "{id} leaked {denied:?}");
        assert_eq!(denied.error.unwrap().code, "not_found", "{id}");
    }
    let allowed = scoped_request(
        &core,
        &token,
        "scope-own-metrics",
        ApiAction::Query {
            query: Query::ClusterMetrics {
                run_id: run_a.to_string(),
            },
        },
    );
    assert!(allowed.ok, "{allowed:?}");
    let devices = scoped_request(
        &core,
        &token,
        "scope-devices",
        ApiAction::Query {
            query: Query::ClusterDevices,
        },
    );
    assert!(!devices.ok);
    assert_eq!(devices.error.unwrap().code, "forbidden");
}

#[test]
fn remote_stage_fetch_does_not_hold_the_global_runtime_lock() {
    // The first capability probe in a fresh process can take seconds on macOS (the
    // accessibility trust check). Warm it up here so the timed query below measures
    // only the runtime lock, not that one-time cost.
    let _ = cet_input::support();
    let (root, core, token, run, coordinator) = joined_remote_stage();
    for entry in std::fs::read_dir(root.path().join("models/objects")).unwrap() {
        std::fs::remove_file(entry.unwrap().path()).unwrap();
    }
    let adapter = Arc::new(BlockingFetch {
        entered: (Mutex::new(false), Condvar::new()),
        release: (Mutex::new(false), Condvar::new()),
    });
    core.set_peer_adapter(adapter.clone());
    std::thread::scope(|scope| {
        let prepare_core = &core;
        let prepare_token = token.clone();
        let prepare_coordinator = coordinator.clone();
        scope.spawn(move || {
            let _ = prepare_core.handle_from_peer(
                ApiRequest {
                    id: "blocking-prepare".into(),
                    token: prepare_token,
                    action: ApiAction::Command {
                        command: Command::StagePrepare {
                            run_id: run.to_string(),
                            stage: 0,
                            coordinator: prepare_coordinator.clone(),
                        },
                    },
                },
                &prepare_coordinator,
            );
        });
        let mut entered = adapter.entered.0.lock().unwrap();
        while !*entered {
            entered = adapter.entered.1.wait(entered).unwrap();
        }
        drop(entered);
        let (send, recv) = std::sync::mpsc::channel();
        let query_core = &core;
        scope.spawn(move || send.send(query_core.query(Query::Info).ok).unwrap());
        let responsive = recv.recv_timeout(Duration::from_secs(2));
        *adapter.release.0.lock().unwrap() = true;
        adapter.release.1.notify_all();
        assert_eq!(responsive, Ok(true));
    });
}
