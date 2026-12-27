use anyhow::{Context, Result, ensure};

pub mod topology;
use cet_core::{
    ClusterPipeline, LocalRuntime, PipelineStage, RunRecord, StageAdapter, StageOutput,
    StageRuntime, StageRuntimeAdapter,
};
use cet_fabric::{
    batch::{BatchAssembler, BatchHeader, CompletedBatch},
    frame::{Frame, FrameKind, RunId, read_frame, write_frame},
    grant::GrantTable,
    pipe::{ActivationRx, ActivationTx, activation_pipe_split},
    service::{FabricService, RunHandler, RunSession},
    shaper::LinkShape,
};
use cet_gateway::{GatewayError, Result as GatewayResult};
use cet_model::ModelConfig;
use cet_net::{Endpoint, EndpointAddr, EndpointId, ServiceFuture, ServiceHandler};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    net::SocketAddr,
    sync::{Arc, Mutex},
};

/// 本机能否作为**融合宿主**（跑模型阶段、参与集群）。
///
/// 与「能否被远程查看/控制」是两件事：Android 已有屏幕采集与输入注入驱动，
/// 可以作为**被查看/被控制**的设备运行 daemon；但它没有 PTY、也不该承担
/// 长时间模型计算，所以不能做融合宿主。把两件事分开判定，能力位才能如实
/// 反映现状，而不是按 OS 一刀切。
pub fn validate_daemon_config(listen: SocketAddr, os: &str) -> Result<()> {
    ensure!(
        listen.ip().is_loopback(),
        "--listen must be loopback; use --mesh for remote access"
    );
    ensure!(
        os != "ios",
        "iOS 不能作为宿主（系统不允许后台长时间运行）；只能作为控制端"
    );
    Ok(())
}

/// 本机能否承担**融合宿主**职责（模型阶段、集群参与）。
///
/// Android 可以跑 daemon 被远程查看/控制，但不承担模型阶段：没有 PTY，
/// 也不适合长时间计算。请求集群能力时用这个判定，给出明确原因。
pub fn fusion_host_supported(os: &str) -> bool {
    !matches!(os, "android" | "ios")
}

pub fn validate_fusion_hosting(os: &str) -> Result<()> {
    ensure!(
        fusion_host_supported(os),
        "融合宿主不支持 {os}（Android 可作为被查看/被控制的设备，但不承担模型阶段）"
    );
    Ok(())
}

#[derive(Serialize, Deserialize)]
struct WireBatch {
    header: BatchHeader,
    tenants: Vec<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Control {
    Prefix { tenant: String, hash: String },
    Release { sequence: u64 },
    Ready { value: bool },
    Metrics { stage_ms: u64, hop_ms: u64 },
    Error { message: String },
}

struct StageRunHandler {
    stages: StageRuntime,
}

impl RunHandler for StageRunHandler {
    fn on_run(&self, session: RunSession) -> ServiceFuture {
        let stages = self.stages.clone();
        Box::pin(async move {
            let _ = serve_stage(stages, session).await;
        })
    }
}

async fn serve_stage(stages: StageRuntime, session: RunSession) -> Result<()> {
    let spec = stages.spec(session.grant.run, session.grant.stage)?;
    let adapter = StageRuntimeAdapter::new(
        stages,
        session.grant.run,
        session.grant.stage,
        session.grant.coordinator,
        &spec.model_id,
        spec.config,
    );
    let (send, recv) = session.connection.accept_bi().await?;
    let (tx, mut rx) = activation_pipe_split(recv, send, cet_fabric::pipe::DEFAULT_WINDOW);
    let mut assembler = BatchAssembler::new();
    while let Some(frame) = rx.recv().await {
        let frame = frame.map_err(|error| anyhow::anyhow!(error.to_string()))?;
        match frame.kind {
            FrameKind::BatchHeader => {
                let wire: WireBatch = serde_json::from_slice(&frame.payload)?;
                ensure!(wire.header.sequences.len() == wire.tenants.len());
                let mut completed = assembler.push(Frame {
                    payload: serde_json::to_vec(&wire.header)?,
                    ..frame
                })?;
                while completed.is_none() {
                    let next = rx
                        .recv()
                        .await
                        .context("激活批次提前结束")?
                        .map_err(|error| anyhow::anyhow!(error.to_string()))?;
                    completed = assembler.push(next)?;
                }
                let completed = completed.expect("complete batch");
                let started = std::time::Instant::now();
                match adapter.forward(completed, &wire.tenants) {
                    Ok(output) => {
                        for frame in output.frames {
                            tx.send(frame)
                                .await
                                .map_err(|error| anyhow::anyhow!(error.to_string()))?;
                        }
                        tx.send(control(
                            FrameKind::Heartbeat,
                            Control::Metrics {
                                stage_ms: output.stage_ms,
                                hop_ms: started.elapsed().as_millis() as u64,
                            },
                            session.grant.run,
                        ))
                        .await
                        .map_err(|error| anyhow::anyhow!(error.to_string()))?;
                    }
                    Err(error) => {
                        tx.send(control(
                            FrameKind::Heartbeat,
                            Control::Error {
                                message: error.to_string(),
                            },
                            session.grant.run,
                        ))
                        .await
                        .map_err(|error| anyhow::anyhow!(error.to_string()))?;
                    }
                }
            }
            FrameKind::Heartbeat | FrameKind::Abort => {
                let operation: Control = serde_json::from_slice(&frame.payload)?;
                let result = match operation {
                    Control::Prefix { tenant, hash } => adapter.prefix_available(&tenant, &hash),
                    Control::Release { sequence } => adapter.release(sequence).map(|_| false),
                    _ => continue,
                };
                let reply = match result {
                    Ok(value) => Control::Ready { value },
                    Err(error) => Control::Error {
                        message: error.to_string(),
                    },
                };
                tx.send(control(FrameKind::Heartbeat, reply, session.grant.run))
                    .await
                    .map_err(|error| anyhow::anyhow!(error.to_string()))?;
            }
            _ => {}
        }
    }
    tx.close().await;
    Ok(())
}

fn control(kind: FrameKind, operation: Control, run: RunId) -> Frame {
    Frame {
        kind,
        run,
        seq: 0,
        step: 0,
        position: 0,
        dtype: cet_fabric::frame::Dtype::U32,
        dims: [1, 1, 1, 1],
        payload: serde_json::to_vec(&operation).expect("control JSON"),
    }
}

struct RemotePipe {
    tx: ActivationTx,
    rx: ActivationRx,
}

pub struct FabricStageAdapter {
    runtime: tokio::runtime::Handle,
    pipe: tokio::sync::Mutex<RemotePipe>,
    run: RunId,
    shape: LinkShape,
    io_timeout: std::time::Duration,
}

impl FabricStageAdapter {
    pub async fn connect(
        endpoint: Endpoint,
        address: EndpointAddr,
        coordinator: EndpointId,
        run: RunId,
        shape: LinkShape,
    ) -> Result<Self> {
        let connection = endpoint.connect(address, cet_net::FABRIC_ALPN).await?;
        let (mut hello_send, mut hello_recv) = connection.open_bi().await?;
        write_frame(
            &mut hello_send,
            &Frame {
                kind: FrameKind::Hello,
                run,
                seq: 0,
                step: 0,
                position: 0,
                dtype: cet_fabric::frame::Dtype::U32,
                dims: [1, 1, 1, 1],
                payload: serde_json::to_vec(&serde_json::json!({"role":"coordinator"}))?,
            },
        )
        .await?;
        hello_send.finish()?;
        let ack = read_frame(&mut hello_recv, cet_fabric::frame::MAX_PAYLOAD)
            .await?
            .context("fabric hello 未确认")?;
        ensure!(ack.kind == FrameKind::Hello && ack.run == run);
        let (send, recv) = connection.open_bi().await?;
        let (tx, rx) = activation_pipe_split(recv, send, cet_fabric::pipe::DEFAULT_WINDOW);
        tx.set_max_bytes_per_s(shape.bytes_per_sec)
            .map_err(|error| anyhow::anyhow!(error.to_string()))?;
        let _ = coordinator;
        Ok(Self {
            runtime: tokio::runtime::Handle::current(),
            pipe: tokio::sync::Mutex::new(RemotePipe { tx, rx }),
            run,
            shape,
            io_timeout: std::time::Duration::from_secs(30),
        })
    }

    pub fn with_io_timeout(mut self, timeout: std::time::Duration) -> Self {
        self.io_timeout = timeout.max(std::time::Duration::from_millis(1));
        self
    }

    async fn reply(rx: &mut ActivationRx) -> GatewayResult<Control> {
        let frame = rx
            .recv()
            .await
            .ok_or_else(|| GatewayError::Retryable("fabric 连接已关闭".into()))?
            .map_err(|error| GatewayError::Retryable(error.to_string()))?;
        serde_json::from_slice(&frame.payload)
            .map_err(|error| GatewayError::Internal(error.to_string()))
    }
}

impl StageAdapter for FabricStageAdapter {
    fn forward(&self, batch: CompletedBatch, tenants: &[String]) -> GatewayResult<StageOutput> {
        ensure_batch(self.run, &batch, tenants)?;
        let _enter = self.runtime.enter();
        self.runtime
            .block_on(tokio::time::timeout(self.io_timeout, async {
                let started = std::time::Instant::now();
                if !self.shape.one_way_delay.is_zero() {
                    tokio::time::sleep(self.shape.one_way_delay).await;
                }
                let mut pipe = self.pipe.lock().await;
                let count = batch.frames.len();
                let header = Frame {
                    kind: FrameKind::BatchHeader,
                    run: self.run,
                    seq: 0,
                    step: batch.header.step,
                    position: 0,
                    dtype: cet_fabric::frame::Dtype::U32,
                    dims: [1, 1, 1, 1],
                    payload: serde_json::to_vec(&WireBatch {
                        header: batch.header,
                        tenants: tenants.to_vec(),
                    })
                    .map_err(|error| GatewayError::Internal(error.to_string()))?,
                };
                pipe.tx
                    .send(header)
                    .await
                    .map_err(|error| GatewayError::Retryable(error.to_string()))?;
                for frame in batch.frames {
                    pipe.tx
                        .send(frame)
                        .await
                        .map_err(|error| GatewayError::Retryable(error.to_string()))?;
                }
                let mut frames = Vec::with_capacity(count);
                let mut metrics = None;
                while frames.len() < count || metrics.is_none() {
                    let frame = pipe
                        .rx
                        .recv()
                        .await
                        .ok_or_else(|| GatewayError::Retryable("fabric 连接已关闭".into()))?
                        .map_err(|error| GatewayError::Retryable(error.to_string()))?;
                    if matches!(frame.kind, FrameKind::Heartbeat | FrameKind::Abort) {
                        match serde_json::from_slice(&frame.payload)
                            .map_err(|error| GatewayError::Internal(error.to_string()))?
                        {
                            Control::Metrics { stage_ms, hop_ms } => {
                                if metrics.replace((stage_ms, hop_ms)).is_some() {
                                    return Err(GatewayError::Internal("fabric 批指标重复".into()));
                                }
                            }
                            Control::Error { message } => {
                                return Err(GatewayError::Retryable(message));
                            }
                            _ => return Err(GatewayError::Internal("fabric 批响应无效".into())),
                        }
                    } else {
                        frames.push(frame);
                    }
                }
                let (stage_ms, hop_ms) = metrics.expect("metrics collected");
                Ok(StageOutput {
                    frames,
                    stage_ms,
                    hop_ms: hop_ms.max(started.elapsed().as_millis() as u64),
                })
            }))
            .unwrap_or_else(|_| Err(GatewayError::Retryable("fabric I/O 超时".into())))
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> GatewayResult<bool> {
        let _enter = self.runtime.enter();
        self.runtime
            .block_on(tokio::time::timeout(self.io_timeout, async {
                let mut pipe = self.pipe.lock().await;
                pipe.tx
                    .send(control(
                        FrameKind::Heartbeat,
                        Control::Prefix {
                            tenant: tenant.into(),
                            hash: hash.into(),
                        },
                        self.run,
                    ))
                    .await
                    .map_err(|error| GatewayError::Retryable(error.to_string()))?;
                match Self::reply(&mut pipe.rx).await? {
                    Control::Ready { value } => Ok(value),
                    Control::Error { message } => Err(GatewayError::Retryable(message)),
                    _ => Err(GatewayError::Internal("fabric 控制响应无效".into())),
                }
            }))
            .unwrap_or_else(|_| Err(GatewayError::Retryable("fabric I/O 超时".into())))
    }

    fn release(&self, sequence: u64) -> GatewayResult<()> {
        let _enter = self.runtime.enter();
        self.runtime
            .block_on(tokio::time::timeout(self.io_timeout, async {
                let mut pipe = self.pipe.lock().await;
                pipe.tx
                    .send(control(
                        FrameKind::Abort,
                        Control::Release { sequence },
                        self.run,
                    ))
                    .await
                    .map_err(|error| GatewayError::Retryable(error.to_string()))?;
                match Self::reply(&mut pipe.rx).await? {
                    Control::Ready { .. } => Ok(()),
                    Control::Error { message } => Err(GatewayError::Retryable(message)),
                    _ => Err(GatewayError::Internal("fabric 控制响应无效".into())),
                }
            }))
            .unwrap_or_else(|_| Err(GatewayError::Retryable("fabric I/O 超时".into())))
    }
}

fn ensure_batch(run: RunId, batch: &CompletedBatch, tenants: &[String]) -> GatewayResult<()> {
    if batch.run != run
        || batch.frames.len() != batch.header.sequences.len()
        || tenants.len() != batch.frames.len()
    {
        Err(GatewayError::Internal("远程批次身份或长度无效".into()))
    } else {
        Ok(())
    }
}

#[allow(clippy::too_many_arguments)]
pub async fn build_serving_pipeline(
    endpoint: Endpoint,
    addresses: &HashMap<String, EndpointAddr>,
    coordinator: EndpointId,
    record: &RunRecord,
    model: &str,
    config: ModelConfig,
    shape: LinkShape,
    local_stages: Option<StageRuntime>,
) -> Result<ClusterPipeline> {
    ensure!(
        record.state == cet_core::RunState::Serving,
        "只有 Serving run 可以发布流水线"
    );
    ensure!(record.plan.replicas.len() == 1);
    let mut stages = Vec::new();
    for (index, stage) in record.plan.replicas[0].iter().enumerate() {
        let address = addresses
            .get(&stage.device)
            .with_context(|| format!("阶段设备 {} 没有路由", stage.device))?;
        let adapter: Arc<dyn StageAdapter> = if address.id == coordinator {
            let stages = local_stages.clone().context("协调者本地阶段运行时不存在")?;
            Arc::new(StageRuntimeAdapter::new(
                stages,
                record.run,
                index as u16,
                coordinator,
                model,
                config.clone(),
            ))
        } else {
            Arc::new(
                FabricStageAdapter::connect(
                    endpoint.clone(),
                    address.clone(),
                    coordinator,
                    record.run,
                    shape,
                )
                .await
                .with_context(|| format!("连接阶段 {index} 失败"))?,
            )
        };
        stages.push(PipelineStage {
            device: stage.device.clone(),
            adapter,
        });
    }
    Ok(ClusterPipeline::new(record.run, model, stages)?)
}

#[allow(clippy::too_many_arguments)]
async fn build_configured_serving_pipeline(
    endpoint: Option<Endpoint>,
    addresses: &HashMap<String, EndpointAddr>,
    coordinator: EndpointId,
    record: &RunRecord,
    model: &str,
    config: ModelConfig,
    shape: LinkShape,
    local_stages: StageRuntime,
) -> Result<ClusterPipeline> {
    if let Some(endpoint) = endpoint {
        return build_serving_pipeline(
            endpoint,
            addresses,
            coordinator,
            record,
            model,
            config,
            shape,
            Some(local_stages),
        )
        .await;
    }
    ensure!(
        record.state == cet_core::RunState::Serving,
        "只有 Serving run 可以发布流水线"
    );
    ensure!(record.plan.replicas.len() == 1);
    let stages = record.plan.replicas[0]
        .iter()
        .enumerate()
        .map(|(index, stage)| PipelineStage {
            device: stage.device.clone(),
            adapter: Arc::new(StageRuntimeAdapter::new(
                local_stages.clone(),
                record.run,
                index as u16,
                coordinator,
                model,
                config.clone(),
            )) as Arc<dyn StageAdapter>,
        })
        .collect();
    Ok(ClusterPipeline::new(record.run, model, stages)?)
}

pub fn warm_serving_pipeline(
    runtime: &LocalRuntime,
    record: &RunRecord,
    pipeline: &ClusterPipeline,
) -> Result<()> {
    let output = pipeline.warm().map_err(anyhow::Error::from)?;
    runtime.observe_pipeline_warm(record.run, &output)
}

pub struct RecoveryContext {
    pub runtime: Arc<LocalRuntime>,
    pub gateway: cet_gateway::HttpGateway,
    pub endpoint: Option<Endpoint>,
    pub addresses: HashMap<String, EndpointAddr>,
    pub coordinator: EndpointId,
    pub model_id: String,
    pub model_config: ModelConfig,
    pub shape: LinkShape,
    pub serving: cet_gateway::ServingModel,
    pub gateway_address: SocketAddr,
    pub sensitivity: String,
}

struct CurrentPipeline {
    run: RunId,
    pipeline: Arc<dyn cet_gateway::GenerationPipeline>,
}

pub struct RecoveringPipeline {
    context: RecoveryContext,
    current: Mutex<CurrentPipeline>,
    recovery: Mutex<()>,
    runtime: tokio::runtime::Handle,
}

impl RecoveringPipeline {
    pub fn new(
        context: RecoveryContext,
        pipeline: Arc<dyn cet_gateway::GenerationPipeline>,
    ) -> Result<Self> {
        ensure!(context.serving.run != RunId([0; 16]));
        Ok(Self {
            current: Mutex::new(CurrentPipeline {
                run: context.serving.run,
                pipeline,
            }),
            runtime: tokio::runtime::Handle::current(),
            context,
            recovery: Mutex::new(()),
        })
    }

    fn fail(context: &RecoveryContext, run: RunId) {
        let _ = context.gateway.scheduler().fail_run(run);
        context.gateway.unpublish_run(run);
        context.runtime.remove_gateway_endpoint(run);
    }

    fn recover(&self, old_run: RunId, device: &str, original: GatewayError) -> GatewayError {
        let Ok(_guard) = self.recovery.lock() else {
            Self::fail(&self.context, old_run);
            return original;
        };
        {
            let Ok(current) = self.current.lock() else {
                Self::fail(&self.context, old_run);
                return original;
            };
            if current.run != old_run {
                return original;
            }
        }
        if self.context.gateway.scheduler().pause_run(old_run).is_err()
            || self
                .context
                .runtime
                .supervisor_record_stage_failure(
                    old_run,
                    device,
                    cet_core::StageFailure::Forward,
                    cet_core::now_ms(),
                )
                .is_err()
        {
            Self::fail(&self.context, old_run);
            return original;
        }
        // 故障窗口：重建完成前不要让新请求再排到这个副本上。其余副本
        // 继续服务；重建成功后新 run 以新副本加入，旧 run 由 unpublish 摘除。
        let _ = self.context.gateway.mark_replica_down(old_run);
        let _ = self.context.runtime.stop_cluster_stages(old_run);
        let replacement = match self.context.runtime.replan_cluster(
            old_run,
            &self.context.model_id,
            &self.context.sensitivity,
        ) {
            Ok(cet_core::ReplanOutcome::Replanned { run }) => run,
            Ok(cet_core::ReplanOutcome::DoesNotFit) | Err(_) => {
                Self::fail(&self.context, old_run);
                return original;
            }
        };
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
        let record = loop {
            let snapshot = self.context.runtime.supervisor_snapshot();
            let Some(record) = snapshot.run(&replacement).cloned() else {
                Self::fail(&self.context, old_run);
                return original;
            };
            match record.state {
                cet_core::RunState::Serving => break record,
                cet_core::RunState::Failed | cet_core::RunState::Stopped => {
                    Self::fail(&self.context, old_run);
                    Self::fail(&self.context, replacement);
                    return original;
                }
                _ if std::time::Instant::now() >= deadline => {
                    Self::fail(&self.context, old_run);
                    Self::fail(&self.context, replacement);
                    return original;
                }
                _ => std::thread::sleep(std::time::Duration::from_millis(50)),
            }
        };
        let pipeline = match self.runtime.block_on(build_configured_serving_pipeline(
            self.context.endpoint.clone(),
            &self.context.addresses,
            self.context.coordinator,
            &record,
            &self.context.model_id,
            self.context.model_config.clone(),
            self.context.shape,
            self.context.runtime.stage_runtime(),
        )) {
            Ok(pipeline) => pipeline,
            Err(_) => {
                Self::fail(&self.context, old_run);
                Self::fail(&self.context, replacement);
                return original;
            }
        };
        if warm_serving_pipeline(&self.context.runtime, &record, &pipeline).is_err() {
            Self::fail(&self.context, old_run);
            Self::fail(&self.context, replacement);
            return original;
        }
        let pipeline = Arc::new(pipeline) as Arc<dyn cet_gateway::GenerationPipeline>;
        if let Ok(mut current) = self.current.lock() {
            current.run = replacement;
            current.pipeline = pipeline.clone();
        } else {
            Self::fail(&self.context, old_run);
            Self::fail(&self.context, replacement);
            return original;
        }
        if self
            .context
            .gateway
            .scheduler()
            .recover_current(old_run, replacement)
            .is_err()
        {
            Self::fail(&self.context, old_run);
            Self::fail(&self.context, replacement);
            return original;
        }
        // 顺序很重要：先把重建后的副本加入副本组，再摘掉旧副本。
        // 反过来的话，单副本模型会在两步之间从 Serving 目录里消失，客户端
        // 会收到「模型当前不在 Serving 状态」——明明只是换了个 run。
        let mut serving = self.context.serving.clone();
        serving.run = replacement;
        serving.latency_ms = record.plan.predicted.ttft_ms.ceil() as u64;
        serving.tokens_per_sec = record.plan.predicted.decode_tok_s_single;
        // 副本组必须只含新运行：克隆来的组还列着旧 run，若目录项此刻已被
        // 摘掉，publish 会带着这个陈旧成员重新插入，随后摘旧副本就把整项删了。
        serving.group = match cet_gateway::ReplicaGroup::new(
            vec![replacement],
            self.context.serving.group.policy(),
        ) {
            Ok(group) => group,
            Err(_) => {
                Self::fail(&self.context, old_run);
                Self::fail(&self.context, replacement);
                return original;
            }
        };
        let published = self.context.gateway.publish(serving).is_ok();
        self.context.gateway.unpublish_run(old_run);
        if !published
            || self
                .context
                .runtime
                .publish_gateway_endpoint(
                    replacement,
                    cet_api::Endpoint {
                        model: self.context.model_id.clone(),
                        node_id: self.context.endpoint.as_ref().map_or_else(
                            || self.context.runtime.node_id(),
                            |endpoint| endpoint.id().to_string(),
                        ),
                        url: format!("http://{}", self.context.gateway_address),
                        load_pct: 0.0,
                        latency_ms: record.plan.predicted.ttft_ms.ceil() as u32,
                        tokens_per_sec: record.plan.predicted.decode_tok_s_single,
                        quant: self.context.serving.quant.clone(),
                    },
                )
                .is_err()
        {
            Self::fail(&self.context, replacement);
        }
        original
    }
}

impl cet_gateway::GenerationPipeline for RecoveringPipeline {
    fn forward(
        &self,
        batch: cet_gateway::PipelineBatch,
    ) -> GatewayResult<cet_gateway::PipelineOutput> {
        let (run, pipeline) = {
            let current = self
                .current
                .lock()
                .map_err(|_| GatewayError::Internal("恢复流水线锁已损坏".into()))?;
            (current.run, current.pipeline.clone())
        };
        match pipeline.forward(batch) {
            Err(error) => {
                if let GatewayError::StageFailure { device, .. } = &error {
                    let device = device.clone();
                    Err(self.recover(run, &device, error))
                } else {
                    Err(error)
                }
            }
            result => result,
        }
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> GatewayResult<bool> {
        self.current
            .lock()
            .map_err(|_| GatewayError::Internal("恢复流水线锁已损坏".into()))?
            .pipeline
            .prefix_available(tenant, hash)
    }

    fn release(&self, sequence: u64) -> GatewayResult<()> {
        self.current
            .lock()
            .map_err(|_| GatewayError::Internal("恢复流水线锁已损坏".into()))?
            .pipeline
            .release(sequence)
    }

    fn close(&self) {
        if let Ok(current) = self.current.lock() {
            current.pipeline.close();
        }
    }
}

pub struct ServingWatcher {
    pub runtime: Arc<LocalRuntime>,
    pub gateway: cet_gateway::HttpGateway,
    pub endpoint: Option<Endpoint>,
    pub addresses: HashMap<String, EndpointAddr>,
    pub coordinator: EndpointId,
    pub gateway_address: SocketAddr,
}

impl ServingWatcher {
    pub async fn run(self) -> Result<()> {
        let mut managed = HashSet::new();
        let mut failed = HashSet::new();
        loop {
            let records = self.runtime.supervisor_snapshot().records().to_vec();
            for record in &records {
                if !managed.contains(&record.run) {
                    continue;
                }
                if record.state != cet_core::RunState::Serving {
                    self.gateway.unpublish_run(record.run);
                    self.runtime.remove_gateway_endpoint(record.run);
                    managed.remove(&record.run);
                }
            }
            let candidates = records
                .iter()
                .filter(|record| {
                    record.generation == 0
                        && record.state == cet_core::RunState::Serving
                        && !managed.contains(&record.run)
                })
                .cloned()
                .collect::<Vec<_>>();
            for record in &candidates {
                let published = async {
                    let job = self
                        .runtime
                        .cluster_job(record.run)
                        .context("Serving run 缺少模型元数据")?;
                    let package =
                        cet_model::ModelPackage::open(&self.runtime.model_store(), &job.model_id)?;
                    let pipeline = build_configured_serving_pipeline(
                        self.endpoint.clone(),
                        &self.addresses,
                        self.coordinator,
                        record,
                        &job.model_id,
                        package.manifest().config.clone(),
                        LinkShape {
                            one_way_delay: std::time::Duration::ZERO,
                            bytes_per_sec: None,
                        },
                        self.runtime.stage_runtime(),
                    )
                    .await?;
                    let pipeline = tokio::task::spawn_blocking({
                        let runtime = self.runtime.clone();
                        let record = record.clone();
                        move || {
                            warm_serving_pipeline(&runtime, &record, &pipeline)?;
                            Ok::<ClusterPipeline, anyhow::Error>(pipeline)
                        }
                    })
                    .await??;
                    let serving = cet_gateway::ServingModel {
                        run: record.run,
                        model_id: job.model_id.clone(),
                        quant: "f32".into(),
                        load_pct: 0,
                        latency_ms: record.plan.predicted.ttft_ms.ceil() as u64,
                        tokens_per_sec: record.plan.predicted.decode_tok_s_single,
                        sensitivity: cet_auth::ClusterSensitivity::parse(&job.sensitivity)
                            .context("无效集群敏感级别")?,
                        tokenizer: cet_gateway::Tokenizer::load(
                            &self.runtime.model_store(),
                            package.manifest(),
                        )?,
                        group: cet_gateway::ReplicaGroup::new(
                            vec![record.run],
                            cet_gateway::RoutePolicy::LeastInflight,
                        )
                        .context("副本组初始化失败")?,
                    };
                    let recovering = RecoveringPipeline::new(
                        RecoveryContext {
                            runtime: self.runtime.clone(),
                            gateway: self.gateway.clone(),
                            endpoint: self.endpoint.clone(),
                            addresses: self.addresses.clone(),
                            coordinator: self.coordinator,
                            model_id: job.model_id,
                            model_config: package.manifest().config.clone(),
                            shape: LinkShape {
                                one_way_delay: std::time::Duration::ZERO,
                                bytes_per_sec: None,
                            },
                            serving: serving.clone(),
                            gateway_address: self.gateway_address,
                            sensitivity: job.sensitivity,
                        },
                        Arc::new(pipeline),
                    )?;
                    self.gateway
                        .scheduler()
                        .replace_pipeline(Box::new(recovering))?;
                    self.gateway.publish(serving.clone())?;
                    self.runtime.publish_gateway_endpoint(
                        record.run,
                        cet_api::Endpoint {
                            model: serving.model_id,
                            node_id: self.endpoint.as_ref().map_or_else(
                                || self.runtime.node_id(),
                                |endpoint| endpoint.id().to_string(),
                            ),
                            url: format!("http://{}", self.gateway_address),
                            load_pct: 0.0,
                            latency_ms: record.plan.predicted.ttft_ms.ceil() as u32,
                            tokens_per_sec: record.plan.predicted.decode_tok_s_single,
                            quant: serving.quant,
                        },
                    )?;
                    Ok::<(), anyhow::Error>(())
                }
                .await;
                match published {
                    Ok(()) => {
                        failed.remove(&record.run);
                        managed.insert(record.run);
                    }
                    Err(error) => {
                        if failed.insert(record.run) {
                            eprintln!(
                                "Serving pipeline publication failed for {}: {error:#}",
                                record.run
                            );
                        }
                    }
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    }
}

pub struct FusionHandles {
    _runtime: Arc<LocalRuntime>,
    stages: StageRuntime,
    grants: Arc<GrantTable>,
}

impl FusionHandles {
    pub fn new(runtime: Arc<LocalRuntime>) -> Self {
        let stages = runtime.stage_runtime();
        let grants = runtime.fabric_grants();
        Self {
            _runtime: runtime,
            stages,
            grants,
        }
    }
    pub fn stages(&self) -> &StageRuntime {
        &self.stages
    }
    pub fn grants(&self) -> &Arc<GrantTable> {
        &self.grants
    }
    pub fn fabric_services(
        &self,
        handler: Arc<dyn RunHandler>,
    ) -> HashMap<&'static [u8], ServiceHandler> {
        HashMap::from([(
            cet_net::FABRIC_ALPN,
            Arc::new(FabricService::new(
                self.grants.clone(),
                handler,
                Arc::new(cet_core::now_ms),
            ))
            .service_handler(),
        )])
    }
    pub fn stage_fabric_services(&self) -> HashMap<&'static [u8], ServiceHandler> {
        self.fabric_services(Arc::new(StageRunHandler {
            stages: self.stages.clone(),
        }))
    }
    pub fn shutdown_run(&self, run: RunId) {
        let _ = self.stages.shutdown_run(run);
        self.grants.revoke(&run);
    }
    pub fn shutdown(&self) {
        let _ = self.stages.shutdown_all();
        self.grants.revoke_all();
    }
}
