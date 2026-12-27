//! Shared Rust facade. Demo and persistent local runtimes are explicitly separate.
pub mod demo;
pub mod location;
mod runtime;
mod seed;
use cet_api::*;
pub use location::{LocationCheck, check_location};
pub use runtime::{
    ClusterPipeline, ClusterPlanRecord, ClusterTopology, ClusterTopologyProvider, ClusterWorker,
    DeviceUsage, FailureBook, JoinStatus, KvSpillStore, LocalPeerAdapter, LocalRuntime,
    MeshPeerAdapter, MeshStageError, ModelRepository, ModelSummary, PeerAdapter, PeerCatalog,
    PeerRoute, PipelineStage, PrefixKey, RecoveryReport, ReplanInput, ReplanOutcome, RunFailure,
    RunRecord, RunState, ShardChunk, StageAdapter, StageFailure, StageMetrics, StageOutput,
    StagePrefetch, StagePrefixStore, StageRuntime, StageRuntimeAdapter, Supervisor,
    UnavailableHost, UsageLedger, UsageReceipt, UsageRequest, local_topology, now_ms,
    planner_sensitivity, prefetch_stage, unavailable_peer,
};
use serde::Deserialize;
use std::path::PathBuf;

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    #[default]
    Local,
    Demo,
}
#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Config {
    pub mode: Mode,
    pub tick_ms: u64,
    pub seed: u64,
    pub data_dir: Option<PathBuf>,
    pub pod_root: Option<PathBuf>,
}
impl Default for Config {
    fn default() -> Self {
        Self {
            mode: Mode::Local,
            tick_ms: 1000,
            seed: 7,
            data_dir: None,
            pod_root: None,
        }
    }
}
pub enum Engine {
    Demo(demo::Engine),
    Local(LocalRuntime),
}
impl Engine {
    pub fn open(config: Config) -> anyhow::Result<Self> {
        match config.mode {
            Mode::Demo => Ok(Self::Demo(demo::Engine::new(demo::Config {
                tick_ms: config.tick_ms,
                seed: config.seed,
            }))),
            Mode::Local => Ok(Self::Local(LocalRuntime::open(
                config
                    .data_dir
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("local mode requires a dedicated data_dir"))?,
                config.pod_root.as_deref(),
                config.tick_ms,
            )?)),
        }
    }
    pub fn tick(&self) {
        match self {
            Self::Demo(e) => e.tick(),
            Self::Local(e) => e.tick(),
        }
    }
}
impl Core for Engine {
    fn info(&self) -> CoreInfo {
        match self {
            Self::Demo(e) => e.info(),
            Self::Local(e) => e.info(),
        }
    }
    fn snapshot(&self) -> Snapshot {
        match self {
            Self::Demo(e) => e.snapshot(),
            Self::Local(e) => e.snapshot(),
        }
    }
    fn query(&self, q: Query) -> CmdResult {
        match self {
            Self::Demo(e) => e.query(q),
            Self::Local(e) => e.query(q),
        }
    }
    fn dispatch(&self, c: Command) -> CmdResult {
        match self {
            Self::Demo(e) => e.dispatch(c),
            Self::Local(e) => e.dispatch(c),
        }
    }
    fn poll_events(&self) -> Vec<CoreEvent> {
        match self {
            Self::Demo(e) => e.poll_events(),
            Self::Local(e) => e.poll_events(),
        }
    }
}
