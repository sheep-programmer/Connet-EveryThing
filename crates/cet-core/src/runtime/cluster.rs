use crate::runtime::{Inner, NotFound, StageMetrics, now_ms};
use anyhow::{Context, Result, bail, ensure};
use cet_api::{ApiAction, ApiRequest, ApiResponse, Command, StageDto};
use cet_fabric::frame::RunId;
use cet_fabric::grant::FabricGrant;
use cet_net::{Endpoint, EndpointId, MeshClient};
use cet_plan::plan::{Plan, PlanSet, Stage, Verdict};
use cet_plan::search::{SplitEvaluation, auto_split, evaluate_split};
use cet_plan::{Goal, ModelDescriptor, Objective, PlanDevice, PlanLink};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, RwLock, Weak, mpsc},
    thread,
    time::Duration,
};

pub const CLUSTER_PLAN_TTL_MS: i64 = 60_000;
const JOIN_APPROVAL_WAIT: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClusterTopology {
    pub generation: String,
    pub devices: Vec<PlanDevice>,
    pub links: Vec<PlanLink>,
    /// 拓扑提供方明确知道不可用的主机。没有依据的猜测不写在这里。
    #[serde(default)]
    pub unavailable: Vec<UnavailableHost>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UnavailableHost {
    pub host: String,
    pub reason: String,
}

pub trait ClusterTopologyProvider: Send + Sync + 'static {
    fn topology(&self) -> Result<ClusterTopology>;
}

struct LocalTopology {
    node_id: String,
}

impl ClusterTopologyProvider for LocalTopology {
    fn topology(&self) -> Result<ClusterTopology> {
        let profile = cet_hw::try_profile().context("硬件画像尚未就绪")?;
        let mut devices = Vec::new();
        if let Some(read) = &profile.mem.bandwidth_gbps {
            devices.push(PlanDevice {
                id: format!("{}:cpu", self.node_id),
                host: self.node_id.clone(),
                kind: cet_plan::DeviceKind::Cpu,
                budget_bytes: profile.mem.available_bytes * 9 / 10,
                read_gbps: Some(read.value),
                trust: cet_plan::Trust::Own,
            });
        }
        for (index, gpu) in profile.gpus.iter().enumerate() {
            if let (Some(memory), Some(read)) = (&gpu.memory_available_bytes, &gpu.read_gbps) {
                devices.push(PlanDevice {
                    id: format!("{}:gpu:{index}", self.node_id),
                    host: self.node_id.clone(),
                    kind: cet_plan::DeviceKind::Gpu,
                    budget_bytes: memory.value * 9 / 10,
                    read_gbps: Some(read.value),
                    trust: cet_plan::Trust::Own,
                });
            }
        }
        let generation = blake3::hash(&serde_json::to_vec(&profile)?)
            .to_hex()
            .to_string();
        Ok(ClusterTopology {
            generation,
            devices,
            links: vec![],
            unavailable: vec![],
        })
    }
}

pub fn local_topology(node_id: &str) -> Arc<dyn ClusterTopologyProvider> {
    Arc::new(LocalTopology {
        node_id: node_id.into(),
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClusterPlanRecord {
    pub id: String,
    pub model_id: String,
    pub model_digest: String,
    pub topology_generation: String,
    pub created_at_ms: i64,
    pub expires_at_ms: i64,
    pub input: crate::ReplanInput,
    #[serde(default)]
    pub explicit_selection: bool,
    pub plans: PlanSet,
}

#[derive(Debug, Clone)]
pub struct ClusterJob {
    pub run: RunId,
    pub model_id: String,
    pub sensitivity: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinStatus {
    Joined,
    Pending,
}

#[derive(Debug)]
pub struct MeshStageError {
    device: String,
    message: String,
}

impl MeshStageError {
    pub fn new(device: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            device: device.into(),
            message: message.into(),
        }
    }
}

impl std::fmt::Display for MeshStageError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "stage on {} failed: {}",
            self.device, self.message
        )
    }
}

impl std::error::Error for MeshStageError {}

pub trait PeerAdapter: Send + Sync + 'static {
    fn register(&self, _run: &crate::RunRecord) -> Result<()> {
        Ok(())
    }
    fn join(&self, run: RunId, model_id: &str, sensitivity: &str) -> Result<JoinStatus>;
    fn prepare(&self, run: RunId) -> Result<()>;
    fn load(&self, run: RunId) -> Result<()>;
    fn warm(&self, run: RunId) -> Result<()>;
    fn fetch(
        &self,
        _source: &str,
        _model_id: &str,
        _shard_id: &str,
        _offset: u64,
        _limit: u32,
    ) -> Result<crate::ShardChunk> {
        bail!("未配置模型来源 peer adapter")
    }
    fn stop(&self, _run: RunId) -> Result<()> {
        Ok(())
    }
}

struct UnavailablePeer;
impl PeerAdapter for UnavailablePeer {
    fn join(&self, _run: RunId, _model_id: &str, _sensitivity: &str) -> Result<JoinStatus> {
        bail!("未配置集群 peer adapter")
    }
    fn prepare(&self, _run: RunId) -> Result<()> {
        bail!("未配置集群 peer adapter")
    }
    fn load(&self, _run: RunId) -> Result<()> {
        bail!("未配置集群 peer adapter")
    }
    fn warm(&self, _run: RunId) -> Result<()> {
        bail!("未配置集群 peer adapter")
    }
}

pub fn unavailable_peer() -> Arc<dyn PeerAdapter> {
    Arc::new(UnavailablePeer)
}

pub struct LocalPeerAdapter {
    runtime: Weak<crate::LocalRuntime>,
    owner_token: String,
    coordinator: EndpointId,
    plans: Mutex<HashMap<RunId, crate::RunRecord>>,
    attempts: std::sync::atomic::AtomicU64,
}

impl LocalPeerAdapter {
    pub fn new(
        runtime: &Arc<crate::LocalRuntime>,
        owner_token: String,
        coordinator: EndpointId,
    ) -> Self {
        Self {
            runtime: Arc::downgrade(runtime),
            owner_token,
            coordinator,
            plans: Mutex::new(HashMap::new()),
            attempts: std::sync::atomic::AtomicU64::new(0),
        }
    }

    fn plan(&self, run: RunId) -> Result<crate::RunRecord> {
        self.plans
            .lock()
            .map_err(|_| anyhow::anyhow!("local plan lock poisoned"))?
            .get(&run)
            .cloned()
            .context("集群 run 未注册到 local adapter")
    }

    fn call(&self, id: String, action: ApiAction) -> Result<Value> {
        let runtime = self.runtime.upgrade().context("本地 runtime 已关闭")?;
        let attempt = self
            .attempts
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let response = runtime.handle(
            ApiRequest {
                id: format!("{id}:{attempt}"),
                token: self.owner_token.clone(),
                action,
            },
            false,
        );
        if response.result.ok {
            response.result.data.context("本地集群响应缺少结果")
        } else {
            let message = response
                .result
                .error
                .map_or_else(|| "未知错误".into(), |error| error.message);
            bail!("本地集群拒绝请求：{message}")
        }
    }

    fn stage_call(&self, run: RunId, operation: &str) -> Result<()> {
        let record = self.plan(run)?;
        ensure!(record.plan.replicas.len() == 1, "F4 只支持单条流水线");
        for (index, stage) in record.plan.replicas[0].iter().enumerate() {
            let command = match operation {
                "prepare" => Command::StagePrepare {
                    run_id: run.to_string(),
                    stage: index as u32,
                    coordinator: self.coordinator.to_string(),
                },
                "load" => Command::StageLoad {
                    run_id: run.to_string(),
                    stage: index as u32,
                    coordinator: self.coordinator.to_string(),
                },
                "warm" => Command::StageWarm {
                    run_id: run.to_string(),
                    stage: index as u32,
                    coordinator: self.coordinator.to_string(),
                },
                _ => bail!("未知阶段操作"),
            };
            self.call(
                format!("{run}:{operation}:{index}"),
                ApiAction::Command { command },
            )
            .map_err(|error| {
                MeshStageError::new(&stage.device, format!("{operation}: {error:#}"))
            })?;
        }
        Ok(())
    }
}

impl PeerAdapter for LocalPeerAdapter {
    fn register(&self, run: &crate::RunRecord) -> Result<()> {
        self.plans
            .lock()
            .map_err(|_| anyhow::anyhow!("local plan lock poisoned"))?
            .insert(run.run, run.clone());
        Ok(())
    }

    fn join(&self, run: RunId, model_id: &str, sensitivity: &str) -> Result<JoinStatus> {
        let record = self.plan(run)?;
        ensure!(record.plan.replicas.len() == 1, "F4 只支持单条流水线");
        let source = record.plan.replicas[0]
            .first()
            .map(|stage| stage.device.clone())
            .context("空流水线")?;
        let mut pending = false;
        for (index, stage) in record.plan.replicas[0].iter().enumerate() {
            let result = self.call(
                format!("{run}:join:{index}"),
                ApiAction::Command {
                    command: Command::JoinCluster {
                        run_id: run.to_string(),
                        model_id: model_id.into(),
                        stage: StageDto {
                            index: index as u32,
                            layer_lo: stage.layer_lo,
                            layer_hi: stage.layer_hi,
                            holds_embed: stage.holds_embed,
                            holds_head: stage.holds_head,
                            memory_bytes: stage.weight_bytes.saturating_add(stage.kv_bytes),
                        },
                        coordinator: self.coordinator.to_string(),
                        source: source.clone(),
                        sensitivity: sensitivity.into(),
                        ttl_seconds: 3_600,
                    },
                },
            )?;
            pending |= result["status"] == "pending_approval";
        }
        Ok(if pending {
            JoinStatus::Pending
        } else {
            JoinStatus::Joined
        })
    }

    fn prepare(&self, run: RunId) -> Result<()> {
        self.stage_call(run, "prepare")
    }
    fn load(&self, run: RunId) -> Result<()> {
        self.stage_call(run, "load")
    }
    fn warm(&self, run: RunId) -> Result<()> {
        self.stage_call(run, "warm")
    }

    fn fetch(
        &self,
        source: &str,
        model_id: &str,
        shard_id: &str,
        offset: u64,
        limit: u32,
    ) -> Result<crate::ShardChunk> {
        let _ = source;
        serde_json::from_value(self.call(
            format!("local-shard:{offset}"),
            ApiAction::Query {
                query: cet_api::Query::ModelShard {
                    model_id: model_id.into(),
                    shard_id: shard_id.into(),
                    offset,
                    limit,
                },
            },
        )?)
        .context("模型分片响应格式无效")
    }

    fn stop(&self, run: RunId) -> Result<()> {
        let record = self.plan(run)?;
        let mut failures = Vec::new();
        for (index, stage) in record.plan.replicas[0].iter().enumerate() {
            let command = Command::StageStop {
                run_id: run.to_string(),
                stage: index as u32,
                coordinator: self.coordinator.to_string(),
            };
            if let Err(error) = self.call(
                format!("{run}:stop:{index}"),
                ApiAction::Command { command },
            ) {
                failures.push(format!("{}: {error:#}", stage.device));
            }
        }
        self.plans
            .lock()
            .map_err(|_| anyhow::anyhow!("local plan lock poisoned"))?
            .remove(&run);
        ensure!(
            failures.is_empty(),
            "部分阶段停止失败：{}",
            failures.join("; ")
        );
        Ok(())
    }
}

pub struct MeshPeerAdapter {
    runtime: tokio::runtime::Runtime,
    client: MeshClient,
    peers: crate::PeerCatalog,
    coordinator: EndpointId,
    local_id: EndpointId,
    plans: Mutex<HashMap<RunId, crate::RunRecord>>,
    attempts: std::sync::atomic::AtomicU64,
    local: Option<Weak<crate::LocalRuntime>>,
}

impl MeshPeerAdapter {
    pub fn new(
        endpoint: Endpoint,
        peers: crate::PeerCatalog,
        coordinator: EndpointId,
    ) -> Result<Self> {
        let local_id = endpoint.id();
        Ok(Self {
            runtime: tokio::runtime::Runtime::new()?,
            client: MeshClient::new(endpoint),
            peers,
            coordinator,
            local_id,
            plans: Mutex::new(HashMap::new()),
            attempts: std::sync::atomic::AtomicU64::new(0),
            local: None,
        })
    }

    pub fn with_local(mut self, runtime: &Arc<crate::LocalRuntime>) -> Self {
        self.local = Some(Arc::downgrade(runtime));
        self
    }

    fn plan(&self, run: RunId) -> Result<crate::RunRecord> {
        self.plans
            .lock()
            .map_err(|_| anyhow::anyhow!("mesh plan lock poisoned"))?
            .get(&run)
            .cloned()
            .context("集群 run 未注册到 mesh adapter")
    }

    fn call(&self, node: &str, id: String, action: ApiAction) -> Result<Value> {
        let attempt = self
            .attempts
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let id = format!("{id}:{attempt}");
        let route = self.peers.resolve(node)?;
        let response: ApiResponse = if route.address().id == self.local_id
            && let Some(runtime) = self.local.as_ref().and_then(Weak::upgrade)
        {
            runtime.handle_cluster_worker(id, action)
        } else {
            self.runtime.block_on(self.client.call(
                route.address().clone(),
                &ApiRequest {
                    id,
                    token: route.scoped_token().into(),
                    action,
                },
            ))?
        };
        if response.result.ok {
            response.result.data.context("集群 peer 响应缺少结果")
        } else {
            let message = response
                .result
                .error
                .map_or_else(|| "未知错误".into(), |error| error.message);
            bail!("集群 peer 拒绝请求：{message}")
        }
    }

    fn stage_call(&self, run: RunId, operation: &str) -> Result<()> {
        let record = self.plan(run)?;
        ensure!(record.plan.replicas.len() == 1, "F4 只支持单条流水线");
        for (index, stage) in record.plan.replicas[0].iter().enumerate() {
            let command = match operation {
                "prepare" => Command::StagePrepare {
                    run_id: run.to_string(),
                    stage: index as u32,
                    coordinator: self.coordinator.to_string(),
                },
                "load" => Command::StageLoad {
                    run_id: run.to_string(),
                    stage: index as u32,
                    coordinator: self.coordinator.to_string(),
                },
                "warm" => Command::StageWarm {
                    run_id: run.to_string(),
                    stage: index as u32,
                    coordinator: self.coordinator.to_string(),
                },
                _ => bail!("未知阶段操作"),
            };
            self.call(
                &stage.device,
                format!("{run}:{operation}:{index}"),
                ApiAction::Command { command },
            )
            .map_err(|error| {
                MeshStageError::new(&stage.device, format!("{operation}: {error:#}"))
            })?;
        }
        Ok(())
    }
}

impl PeerAdapter for MeshPeerAdapter {
    fn register(&self, run: &crate::RunRecord) -> Result<()> {
        self.plans
            .lock()
            .map_err(|_| anyhow::anyhow!("mesh plan lock poisoned"))?
            .insert(run.run, run.clone());
        Ok(())
    }

    fn join(&self, run: RunId, model_id: &str, sensitivity: &str) -> Result<JoinStatus> {
        let record = self.plan(run)?;
        ensure!(record.plan.replicas.len() == 1, "F4 只支持单条流水线");
        let source = record.plan.replicas[0]
            .iter()
            .find(|stage| {
                self.peers
                    .resolve(&stage.device)
                    .is_ok_and(|route| route.address().id == self.coordinator)
            })
            .or_else(|| record.plan.replicas[0].first())
            .map(|stage| stage.device.clone())
            .context("空流水线")?;
        let mut pending = false;
        for (index, stage) in record.plan.replicas[0].iter().enumerate() {
            let result = self.call(
                &stage.device,
                format!("{run}:join:{index}"),
                ApiAction::Command {
                    command: Command::JoinCluster {
                        run_id: run.to_string(),
                        model_id: model_id.into(),
                        stage: StageDto {
                            index: index as u32,
                            layer_lo: stage.layer_lo,
                            layer_hi: stage.layer_hi,
                            holds_embed: stage.holds_embed,
                            holds_head: stage.holds_head,
                            memory_bytes: stage.weight_bytes.saturating_add(stage.kv_bytes),
                        },
                        coordinator: self.coordinator.to_string(),
                        source: source.clone(),
                        sensitivity: sensitivity.into(),
                        ttl_seconds: 3_600,
                    },
                },
            )?;
            pending |= result["status"] == "pending_approval";
        }
        Ok(if pending {
            JoinStatus::Pending
        } else {
            JoinStatus::Joined
        })
    }

    fn prepare(&self, run: RunId) -> Result<()> {
        self.stage_call(run, "prepare")
    }
    fn load(&self, run: RunId) -> Result<()> {
        self.stage_call(run, "load")
    }
    fn warm(&self, run: RunId) -> Result<()> {
        self.stage_call(run, "warm")
    }

    fn fetch(
        &self,
        source: &str,
        model_id: &str,
        shard_id: &str,
        offset: u64,
        limit: u32,
    ) -> Result<crate::ShardChunk> {
        serde_json::from_value(self.call(
            source,
            format!("shard:{offset}"),
            ApiAction::Query {
                query: cet_api::Query::ModelShard {
                    model_id: model_id.into(),
                    shard_id: shard_id.into(),
                    offset,
                    limit,
                },
            },
        )?)
        .context("模型分片响应格式无效")
    }

    fn stop(&self, run: RunId) -> Result<()> {
        let record = self.plan(run)?;
        ensure!(record.plan.replicas.len() == 1, "F4 只支持单条流水线");
        let mut failures = Vec::new();
        for (index, stage) in record.plan.replicas[0].iter().enumerate() {
            let command = Command::StageStop {
                run_id: run.to_string(),
                stage: index as u32,
                coordinator: self.coordinator.to_string(),
            };
            if let Err(error) = self.call(
                &stage.device,
                format!("{run}:stop:{index}"),
                ApiAction::Command { command },
            ) {
                failures.push(format!("{}: {error:#}", stage.device));
            }
        }
        self.plans
            .lock()
            .map_err(|_| anyhow::anyhow!("mesh plan lock poisoned"))?
            .remove(&run);
        ensure!(
            failures.is_empty(),
            "部分阶段停止失败：{}",
            failures.join("; ")
        );
        Ok(())
    }
}

pub struct ClusterWorker;

impl ClusterWorker {
    pub(crate) fn spawn(
        inner: Weak<Mutex<Inner>>,
        jobs: mpsc::Receiver<ClusterJob>,
        adapters: Arc<RwLock<Arc<dyn PeerAdapter>>>,
    ) -> Result<()> {
        thread::Builder::new()
            .name("cet-cluster".into())
            .spawn(move || {
                while let Ok(job) = jobs.recv() {
                    let Some(inner) = inner.upgrade() else { break };
                    let adapters = adapters.clone();
                    thread::spawn(move || Self::process(inner, adapters, job));
                }
            })?;
        Ok(())
    }

    fn transition(inner: &Arc<Mutex<Inner>>, run: RunId, state: crate::RunState) -> Result<()> {
        let mut inner = inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        inner.state.supervisor.transition(run, state)?;
        inner.save(
            "cluster-worker",
            "cluster_supervisor_transition",
            "ok",
            json!({"run_id":run.to_string(),"state":state}),
        )
    }

    fn fail(
        inner: &Arc<Mutex<Inner>>,
        run: RunId,
        failure: crate::StageFailure,
        error: Option<&anyhow::Error>,
    ) {
        if let Some(error) = error {
            eprintln!("cluster stage failure for {run}: {error:#}");
        }
        let device = error
            .and_then(|error| error.downcast_ref::<MeshStageError>())
            .map(|error| error.device.clone())
            .or_else(|| {
                inner
                    .lock()
                    .ok()
                    .and_then(|inner| inner.state.supervisor.run(&run).cloned())
                    .and_then(|record| {
                        record.plan.replicas[0]
                            .first()
                            .map(|stage| stage.device.clone())
                    })
            })
            .unwrap_or_else(|| "unknown".into());
        if let Ok(mut inner) = inner.lock()
            && inner
                .state
                .supervisor
                .record_stage_failure(run, &device, failure, now_ms())
                .is_ok()
        {
            let _ = inner.save(
                "cluster-worker",
                "cluster_stage_failure",
                "ok",
                json!({"run_id":run.to_string(),"device":device,"kind":failure}),
            );
        }
    }

    fn process(
        inner: Arc<Mutex<Inner>>,
        adapters: Arc<RwLock<Arc<dyn PeerAdapter>>>,
        job: ClusterJob,
    ) {
        let record = inner
            .lock()
            .ok()
            .and_then(|inner| inner.state.supervisor.run(&job.run).cloned());
        let Some(record) = record else { return };
        let adapter = adapters.read().expect("peer adapter lock poisoned").clone();
        if adapter.register(&record).is_err() {
            Self::fail(&inner, job.run, crate::StageFailure::Mesh, None);
            return;
        }
        let started = std::time::Instant::now();
        loop {
            let adapter = adapters.read().expect("peer adapter lock poisoned").clone();
            match adapter.join(job.run, &job.model_id, &job.sensitivity) {
                Ok(JoinStatus::Joined) => break,
                Ok(JoinStatus::Pending) if started.elapsed() < JOIN_APPROVAL_WAIT => {
                    thread::sleep(Duration::from_millis(100));
                }
                Ok(JoinStatus::Pending) => {
                    let _ = adapter.stop(job.run);
                    Self::fail(&inner, job.run, crate::StageFailure::Timeout, None);
                    return;
                }
                Err(error) => {
                    let _ = adapter.stop(job.run);
                    Self::fail(&inner, job.run, crate::StageFailure::Mesh, Some(&error));
                    return;
                }
            }
        }
        for (state, failure, operation) in [
            (
                crate::RunState::Staging,
                crate::StageFailure::Mesh,
                "prepare",
            ),
            (crate::RunState::Loading, crate::StageFailure::Load, "load"),
            (crate::RunState::Warm, crate::StageFailure::Warm, "warm"),
        ] {
            if Self::transition(&inner, job.run, state).is_err() {
                return;
            }
            let adapter = adapters.read().expect("peer adapter lock poisoned").clone();
            let result = match operation {
                "prepare" => adapter.prepare(job.run),
                "load" => adapter.load(job.run),
                "warm" => adapter.warm(job.run),
                _ => unreachable!(),
            };
            if let Err(error) = result {
                let _ = adapter.stop(job.run);
                Self::fail(&inner, job.run, failure, Some(&error));
                return;
            }
        }
        let _ = Self::transition(&inner, job.run, crate::RunState::Serving);
    }
}

fn model_input(inner: &Inner, model_id: &str) -> Result<(ModelDescriptor, String)> {
    let package = cet_model::ModelPackage::open(inner.models.store(), model_id)?;
    let digest = blake3::hash(&serde_json::to_vec(package.signed_manifest())?)
        .to_hex()
        .to_string();
    Ok((package.descriptor()?, digest))
}

impl Inner {
    pub fn cluster_plan(
        &mut self,
        model_id: &str,
        sensitivity: &str,
        devices: &[String],
        cuts: Option<&[u32]>,
    ) -> Result<Value> {
        let sensitivity =
            cet_auth::ClusterSensitivity::parse(sensitivity).context("无效集群敏感级别")?;
        let (model, model_digest) = model_input(self, model_id)?;
        let topology = self.topology.topology()?;
        let generation = topology.generation.clone();
        let goal = Goal {
            objective: Objective::Latency,
            concurrency: 1,
            context_tokens: model.max_context,
            prompt_tokens: 0,
            sensitivity: crate::planner_sensitivity(sensitivity),
        };
        let calibration = &self.state.supervisor.calibration;
        let explicit_selection = !devices.is_empty();
        let (plans, devices, links) = if devices.is_empty() {
            let plans = cet_plan::search::plan(
                &model,
                &topology.devices,
                &topology.links,
                &goal,
                calibration,
            )?;
            (plans, topology.devices, topology.links)
        } else {
            let selected = resolve_devices(&topology, devices)?;
            let plans = selection_plans(&model, &topology, &selected, &goal, cuts, calibration)?;
            (plans, selected, topology.links)
        };
        let input = crate::ReplanInput {
            goal,
            model,
            devices,
            links,
        };
        let id = format!("plan-{}", &cet_auth::secret()?[..16]);
        let now = (self.cluster_clock)();
        self.state
            .cluster_plans
            .retain(|plan| plan.expires_at_ms > now);
        ensure!(
            self.state.cluster_plans.len() < 16,
            "集群候选计划数量达到上限"
        );
        self.state.cluster_plans.push(ClusterPlanRecord {
            id: id.clone(),
            model_id: model_id.into(),
            model_digest,
            topology_generation: generation,
            created_at_ms: now,
            expires_at_ms: now + CLUSTER_PLAN_TTL_MS,
            input,
            explicit_selection,
            plans,
        });
        let record = self.state.cluster_plans.last().expect("just inserted");
        Ok(json!({
            "plan_id":id,
            "plans":record.plans.alternatives,
            "baseline":record.plans.baseline,
            "verdict":record.plans.verdict,
        }))
    }

    pub fn validate_cluster_start(&self, plan_id: &str) -> Result<()> {
        let candidate = self
            .state
            .cluster_plans
            .iter()
            .find(|plan| plan.id == plan_id)
            .context("集群计划不存在或已消费")?;
        ensure!(
            candidate.expires_at_ms > (self.cluster_clock)(),
            "集群计划已过期"
        );
        let (_, digest) = model_input(self, &candidate.model_id)?;
        ensure!(digest == candidate.model_digest, "签名模型已变化");
        ensure!(
            self.topology.topology()?.generation == candidate.topology_generation,
            "设备画像已变化，请重新规划"
        );
        Ok(())
    }

    pub fn cluster_start(&mut self, plan_id: &str, alternative: Option<u32>) -> Result<Value> {
        let index = self
            .state
            .cluster_plans
            .iter()
            .position(|plan| plan.id == plan_id)
            .context("集群计划不存在或已消费")?;
        let candidate = self.state.cluster_plans[index].clone();
        ensure!(
            candidate.expires_at_ms > (self.cluster_clock)(),
            "集群计划已过期"
        );
        let (_, digest) = model_input(self, &candidate.model_id)?;
        ensure!(digest == candidate.model_digest, "签名模型已变化");
        ensure!(
            self.topology.topology()?.generation == candidate.topology_generation,
            "设备画像已变化，请重新规划"
        );
        let plan: Plan = match alternative {
            Some(index) => candidate
                .plans
                .alternatives
                .get(index as usize)
                .cloned()
                .context("备选计划索引无效")?,
            None if candidate.explicit_selection => candidate
                .plans
                .alternatives
                .first()
                .cloned()
                .context("所选设备与分段没有可执行方案")?,
            None => candidate
                .plans
                .baseline
                .clone()
                .or_else(|| candidate.plans.alternatives.first().cloned())
                .context("计划没有可执行方案")?,
        };
        self.state.cluster_plans.remove(index);
        let run = self.state.supervisor.begin(plan)?;
        self.save(
            "owner",
            "cluster_supervisor_begin",
            "ok",
            json!({"run_id":run.to_string()}),
        )?;
        self.state
            .supervisor
            .transition(run, crate::RunState::Approving)?;
        self.save(
            "owner",
            "cluster_supervisor_transition",
            "ok",
            json!({"run_id":run.to_string(),"state":crate::RunState::Approving}),
        )?;
        let job = ClusterJob {
            run,
            model_id: candidate.model_id,
            sensitivity: match candidate.input.goal.sensitivity {
                cet_plan::Sensitivity::Public => "public",
                cet_plan::Sensitivity::Private => "private",
                cet_plan::Sensitivity::Confidential => "confidential",
            }
            .into(),
        };
        self.cluster_models.insert(run, job.clone());
        self.cluster_jobs
            .send(job)
            .map_err(|_| anyhow::anyhow!("集群 worker 已停止"))?;
        Ok(json!({"run_id":run.to_string()}))
    }

    pub fn cluster_replan(
        &mut self,
        run: RunId,
        model_id: &str,
        sensitivity: &str,
    ) -> Result<crate::ReplanOutcome> {
        let sensitivity =
            cet_auth::ClusterSensitivity::parse(sensitivity).context("无效集群敏感级别")?;
        let (model, _) = model_input(self, model_id)?;
        let topology = self.topology.topology()?;
        let input = crate::ReplanInput {
            goal: Goal {
                objective: Objective::Latency,
                concurrency: 1,
                context_tokens: model.max_context,
                prompt_tokens: 0,
                sensitivity: crate::planner_sensitivity(sensitivity),
            },
            model,
            devices: topology.devices,
            links: topology.links,
        };
        let outcome = self.state.supervisor.replan(run, input, now_ms())?;
        self.save(
            "cluster-recovery",
            "cluster_supervisor_replan",
            "ok",
            json!({"run_id":run.to_string(),"replanned":matches!(outcome, crate::ReplanOutcome::Replanned { .. })}),
        )?;
        if let crate::ReplanOutcome::Replanned { run: replacement } = outcome {
            self.state
                .supervisor
                .transition(replacement, crate::RunState::Approving)?;
            self.save(
                "cluster-recovery",
                "cluster_supervisor_transition",
                "ok",
                json!({"run_id":replacement.to_string(),"state":crate::RunState::Approving}),
            )?;
            let job = ClusterJob {
                run: replacement,
                model_id: model_id.into(),
                sensitivity: match sensitivity {
                    cet_auth::ClusterSensitivity::Public => "public",
                    cet_auth::ClusterSensitivity::Private => "private",
                    cet_auth::ClusterSensitivity::Confidential => "confidential",
                }
                .into(),
            };
            self.cluster_models.insert(replacement, job.clone());
            self.cluster_jobs
                .send(job)
                .map_err(|_| anyhow::anyhow!("集群 worker 已停止"))?;
        }
        Ok(outcome)
    }

    pub fn join_cluster(
        &mut self,
        run_id: &str,
        model_id: &str,
        stage: StageDto,
        coordinator: &str,
        source: &str,
        ttl_seconds: u32,
    ) -> Result<Value> {
        let run: RunId = run_id
            .parse::<RunId>()
            .map_err(|error| anyhow::anyhow!(error))?;
        let coordinator: EndpointId = coordinator.parse().context("协调者 endpoint 无效")?;
        let package = cet_model::ModelPackage::open(self.models.store(), model_id)?;
        let selection = cet_model::StageSelection {
            layer_lo: stage.layer_lo,
            layer_hi: stage.layer_hi,
            holds_embed: stage.holds_embed,
            holds_head: stage.holds_head,
        };
        package.manifest().stage_shards(&selection)?;
        ensure!(stage.memory_bytes > 0, "阶段内存预算必须大于零");
        ensure!((1..=28_800).contains(&ttl_seconds), "grant TTL 无效");
        ensure!(!source.is_empty() && source.len() <= 128, "模型来源无效");
        let stage_index = u16::try_from(stage.index).context("阶段索引超出范围")?;
        let now = now_ms();
        if self.fabric_grants.active(now).into_iter().any(|grant| {
            grant.run == run
                && grant.stage == stage_index
                && grant.coordinator == coordinator
                && grant.max_memory_bytes == stage.memory_bytes
        }) {
            return Ok(json!({"status":"joined"}));
        }
        self.stage_runtime.join(
            FabricGrant {
                run,
                stage: stage_index,
                coordinator,
                upstream: None,
                downstream: None,
                issued_at_ms: now,
                expires_at_ms: now + i64::from(ttl_seconds) * 1_000,
                max_bytes_per_s: None,
                max_memory_bytes: stage.memory_bytes,
            },
            source,
        )?;
        self.stage_runtime
            .remember_selection(run, stage_index, model_id, selection)?;
        Ok(json!({"status":"joined"}))
    }

    pub fn cluster_status(&self, run_id: Option<&str>) -> Result<Value> {
        self.cluster_status_scoped(run_id, None)
    }

    pub fn cluster_status_scoped(
        &self,
        run_id: Option<&str>,
        allowed_models: Option<&[String]>,
    ) -> Result<Value> {
        let filter = run_id
            .map(|id| id.parse::<RunId>().map_err(|error| anyhow::anyhow!(error)))
            .transpose()?;
        Ok(json!({
            "runs":self.state.supervisor.records().iter().filter(|record| {
                filter.is_none_or(|run| record.run == run)
                    && allowed_models.is_none_or(|models| {
                        self.cluster_models.get(&record.run)
                            .is_some_and(|job| models.contains(&job.model_id))
                    })
            }).collect::<Vec<_>>()
        }))
    }

    /// 当前拓扑的设备与链路，外加由快照在线状态推导出的不可用主机。
    pub fn cluster_devices(&self) -> Result<Value> {
        let topology = self.topology.topology()?;
        let mut unavailable = topology.unavailable.clone();
        let snapshot = self.snapshot();
        for node in &snapshot.nodes {
            if !node.online && !unavailable.iter().any(|entry| entry.host == node.id) {
                unavailable.push(UnavailableHost {
                    host: node.id.clone(),
                    reason: "节点离线".into(),
                });
            }
        }
        let devices = topology
            .devices
            .iter()
            .filter(|device| !unavailable.iter().any(|entry| entry.host == device.host))
            .cloned()
            .collect::<Vec<_>>();
        let missing_profile = snapshot
            .nodes
            .iter()
            .filter(|node| node.online && !devices.iter().any(|device| device.host == node.id))
            .map(|node| UnavailableHost {
                host: node.id.clone(),
                reason: "设备画像未就绪".into(),
            })
            .collect::<Vec<_>>();
        unavailable.extend(missing_profile);
        let nodes = snapshot
            .nodes
            .iter()
            .map(|node| {
                let rtt_ms = topology
                    .links
                    .iter()
                    .filter(|link| link.a == node.id || link.b == node.id)
                    .map(|link| link.rtt_ms)
                    .reduce(f64::min);
                json!({
                    "id":node.id,
                    "name":node.name,
                    "online":node.online,
                    "rtt_ms":rtt_ms,
                    "bandwidth_mbps":node.net_down_mbps,
                })
            })
            .collect::<Vec<_>>();
        Ok(json!({
            "generation":topology.generation,
            "devices":devices,
            "links":topology.links,
            "nodes":nodes,
            "unavailable":unavailable,
        }))
    }

    /// 只暴露规划器需要的本机设备画像，供其他节点合并拓扑。
    pub fn cluster_device_profile(&self) -> Result<Value> {
        let topology = self.topology.topology()?;
        Ok(json!({
            "devices":topology.devices,
            "generation":topology.generation,
        }))
    }

    /// 评估一组设备与分段边界，不发布计划。与 `ClusterPlan` 共用同一套评估。
    pub fn cluster_preview(
        &self,
        model_id: &str,
        devices: &[String],
        cuts: Option<&[u32]>,
        sensitivity: &str,
        allowed_models: Option<&[String]>,
    ) -> Result<Value> {
        if let Some(models) = allowed_models
            && !models.iter().any(|model| model.as_str() == model_id)
        {
            return Err(NotFound("模型不存在".into()).into());
        }
        let sensitivity =
            cet_auth::ClusterSensitivity::parse(sensitivity).context("无效集群敏感级别")?;
        let (model, _) = model_input(self, model_id)?;
        let topology = self.topology.topology()?;
        let goal = Goal {
            objective: Objective::Latency,
            concurrency: 1,
            context_tokens: model.max_context,
            prompt_tokens: 0,
            sensitivity: crate::planner_sensitivity(sensitivity),
        };
        let calibration = &self.state.supervisor.calibration;
        let baseline =
            cet_plan::baseline::best_single(&model, &trusted_devices(&topology, &goal), &goal);
        let (evaluation, confidence) = if devices.is_empty() {
            let plans = cet_plan::search::plan(
                &model,
                &topology.devices,
                &topology.links,
                &goal,
                calibration,
            )?;
            let confidence = plans.confidence;
            let chosen = plans
                .alternatives
                .first()
                .or(plans.baseline.as_ref())
                .cloned();
            let evaluation = match &chosen {
                Some(plan) => {
                    let stages = plan.replicas.first().cloned().unwrap_or_default();
                    let order = stages
                        .iter()
                        .map(|stage| stage.device.clone())
                        .collect::<Vec<_>>();
                    let selected = resolve_devices(&topology, &order)?;
                    let mut evaluation = evaluate_split(
                        &model,
                        &selected,
                        &topology.links,
                        &goal,
                        &plan_cuts(&stages),
                        calibration,
                    )?;
                    evaluation.plan = Some(plan.clone());
                    evaluation
                }
                None => SplitEvaluation {
                    stages: Vec::new(),
                    plan: None,
                    missing_bytes: match plans.verdict {
                        Verdict::DoesNotFit { missing_bytes, .. } => missing_bytes,
                        _ => 0,
                    },
                },
            };
            (evaluation, confidence)
        } else {
            let selected = resolve_devices(&topology, devices)?;
            let evaluation = match cuts {
                Some(cuts) => {
                    evaluate_split(&model, &selected, &topology.links, &goal, cuts, calibration)?
                }
                None => auto_split(&model, &selected, &topology.links, &goal, calibration)?,
            };
            (evaluation, calibration.confidence())
        };
        let predicted = evaluation.plan.as_ref().map(|plan| &plan.predicted);
        let warnings = evaluation
            .plan
            .as_ref()
            .map(|plan| plan.warnings.clone())
            .unwrap_or_default();
        Ok(json!({
            "stages":evaluation.stages,
            "fits":evaluation.plan.is_some(),
            "ttft_ms":predicted.map_or(0.0, |predicted| predicted.ttft_ms),
            "decode_tok_s_single":predicted.map_or(0.0, |predicted| predicted.decode_tok_s_single),
            "decode_tok_s_aggregate":predicted.map_or(0.0, |predicted| predicted.decode_tok_s_aggregate),
            "bottleneck":predicted.map_or_else(String::new, |predicted| predicted.bottleneck.clone()),
            "warnings":warnings,
            "baseline":baseline,
            "missing_bytes":evaluation.missing_bytes,
            "confidence":confidence,
        }))
    }

    pub fn cluster_plan_record(
        &self,
        plan_id: &str,
        allowed_models: Option<&[String]>,
    ) -> Result<Value> {
        let now = (self.cluster_clock)();
        let record = self
            .state
            .cluster_plans
            .iter()
            .find(|plan| plan.id == plan_id && plan.expires_at_ms > now)
            .ok_or_else(|| NotFound("集群计划不存在或已过期".into()))?;
        if let Some(models) = allowed_models {
            ensure!(
                models.iter().any(|model| model == &record.model_id),
                NotFound("集群计划不存在或已过期".into())
            );
        }
        Ok(serde_json::to_value(record)?)
    }

    pub fn stage_status(
        &self,
        run_id: &str,
        stage: u32,
        allowed_models: Option<&[String]>,
    ) -> Result<Value> {
        let run = run_id
            .parse::<RunId>()
            .map_err(|error| anyhow::anyhow!(error))?;
        let index = u16::try_from(stage).map_err(|_| NotFound("阶段不存在".into()))?;
        let Some(record) = self.state.supervisor.run(&run) else {
            // 本节点只是被协调方 join 的阶段：没有本地 supervisor 记录，
            // 如实返回本地的阶段选择与计量，并按本地运行的模型做范围校验。
            let (model_id, selection, metrics) = self
                .stage_runtime
                .registered_status(run, index)
                .map_err(|_| NotFound("集群运行不存在".into()))?;
            if let Some(models) = allowed_models {
                ensure!(
                    models.iter().any(|model| model == &model_id),
                    NotFound("集群运行不存在".into())
                );
            }
            return Ok(json!({
                "run_id":run.to_string(),
                "stage":stage,
                // join 方只知道阶段在这一台节点上运行；具体设备由协调方的方案决定。
                "device":self.state.node_id,
                "layer_lo":selection.layer_lo,
                "layer_hi":selection.layer_hi,
                "state":stage_state(&metrics),
                "loaded_bytes":metrics.loaded_bytes,
                "kv_bytes":metrics.kv_bytes,
                "sequences":metrics.sequences,
                "last_heartbeat_ms":metrics.last_heartbeat_ms,
                "forwards":metrics.forwards,
                "tokens":metrics.tokens,
                "last_forward_ms":metrics.last_forward_ms,
            }));
        };
        self.ensure_run_scope(run, allowed_models)?;
        let planned = record
            .plan
            .replicas
            .first()
            .and_then(|replica| replica.get(stage as usize))
            .ok_or_else(|| NotFound("阶段不存在".into()))?;
        let metrics = self
            .stage_runtime
            .metrics(run, index)
            .map_err(|_| NotFound("阶段不在本节点运行".into()))?;
        Ok(json!({
            "run_id":run.to_string(),
            "stage":stage,
            "device":planned.device,
            "layer_lo":planned.layer_lo,
            "layer_hi":planned.layer_hi,
            "state":record.state,
            "loaded_bytes":metrics.loaded_bytes,
            "kv_bytes":metrics.kv_bytes,
            "sequences":metrics.sequences,
            "last_heartbeat_ms":metrics.last_heartbeat_ms,
            "forwards":metrics.forwards,
            "tokens":metrics.tokens,
            "last_forward_ms":metrics.last_forward_ms,
        }))
    }

    pub fn cluster_metrics(
        &self,
        run_id: &str,
        allowed_models: Option<&[String]>,
    ) -> Result<Value> {
        let run = run_id
            .parse::<RunId>()
            .map_err(|error| anyhow::anyhow!(error))?;
        let record = self
            .state
            .supervisor
            .run(&run)
            .ok_or_else(|| NotFound("集群运行不存在".into()))?;
        self.ensure_run_scope(run, allowed_models)?;
        let stats = self
            .cluster_drainer
            .read()
            .ok()
            .and_then(|gateway| {
                gateway
                    .as_ref()
                    .map(|gateway| gateway.scheduler().stats(run))
            })
            .unwrap_or_default();
        let endpoint = self
            .gateway_endpoints
            .iter()
            .find(|(endpoint_run, _)| *endpoint_run == run)
            .map(|(_, endpoint)| endpoint.url.clone());
        let predicted = &record.plan.predicted;
        Ok(json!({
            "run_id":run.to_string(),
            "state":record.state,
            "endpoint":endpoint,
            "queued":stats.queued,
            "active":stats.active,
            "tokens_per_second":stats.tokens_per_second,
            "completed_tokens":stats.completed_tokens,
            "stage_ms":stats.stage_ms,
            "hop_ms":stats.hop_ms,
            "predicted":{
                "ttft_ms":predicted.ttft_ms,
                "decode_tok_s_single":predicted.decode_tok_s_single,
                "decode_tok_s_aggregate":predicted.decode_tok_s_aggregate,
                "bottleneck":predicted.bottleneck,
            },
        }))
    }

    fn ensure_run_scope(&self, run: RunId, allowed_models: Option<&[String]>) -> Result<()> {
        if let Some(models) = allowed_models {
            let in_scope = self
                .cluster_models
                .get(&run)
                .is_some_and(|job| models.contains(&job.model_id));
            ensure!(in_scope, NotFound("集群运行不存在".into()));
        }
        Ok(())
    }
}

/// join 方没有协调方的运行状态机，只能按本地计量判断阶段进展；
/// 预热不计 token，因此有 token 才算真正开始服务。
fn stage_state(metrics: &StageMetrics) -> &'static str {
    if metrics.tokens > 0 {
        "serving"
    } else if metrics.forwards > 0 {
        "warm"
    } else {
        "loading"
    }
}

/// 按凭证范围排除设备后交给基线计算。
fn trusted_devices(topology: &ClusterTopology, goal: &Goal) -> Vec<PlanDevice> {
    cet_plan::trust::filter_by_trust(&topology.devices, goal.sensitivity).0
}

/// 把调用方给出的设备 id 解析成当前拓扑里的设备，顺序保持不变。
fn resolve_devices(topology: &ClusterTopology, ids: &[String]) -> Result<Vec<PlanDevice>> {
    let unavailable = topology
        .unavailable
        .iter()
        .map(|entry| entry.host.as_str())
        .collect::<HashSet<_>>();
    ids.iter()
        .map(|id| {
            let device = topology
                .devices
                .iter()
                .find(|device| device.id == *id)
                .with_context(|| format!("设备 {id} 不在当前拓扑"))?;
            ensure!(
                !unavailable.contains(device.host.as_str()),
                "设备 {id} 所在节点当前不可用"
            );
            Ok(device.clone())
        })
        .collect()
}

fn plan_cuts(stages: &[Stage]) -> Vec<u32> {
    let mut cuts = Vec::with_capacity(stages.len() + 1);
    cuts.push(0);
    cuts.extend(stages.iter().map(|stage| stage.layer_hi));
    cuts
}

/// 固定设备选择下的计划。与 `ClusterPreview` 共用 `evaluate_split`/`auto_split`，
/// 因此界面预览与真正启动的计划不可能给出不同预测。
fn selection_plans(
    model: &ModelDescriptor,
    topology: &ClusterTopology,
    selected: &[PlanDevice],
    goal: &Goal,
    cuts: Option<&[u32]>,
    calibration: &cet_plan::calibrate::Calibration,
) -> Result<PlanSet> {
    let evaluation = match cuts {
        Some(cuts) => evaluate_split(model, selected, &topology.links, goal, cuts, calibration)?,
        None => auto_split(model, selected, &topology.links, goal, calibration)?,
    };
    let baseline = cet_plan::baseline::best_single(model, &trusted_devices(topology, goal), goal);
    let verdict = match &evaluation.plan {
        Some(_) => Verdict::Worth,
        None => Verdict::DoesNotFit {
            missing_bytes: evaluation.missing_bytes,
            suggestions: Vec::new(),
        },
    };
    Ok(PlanSet {
        baseline,
        alternatives: evaluation.plan.into_iter().collect(),
        verdict,
        excluded: Vec::new(),
        confidence: calibration.confidence(),
    })
}
