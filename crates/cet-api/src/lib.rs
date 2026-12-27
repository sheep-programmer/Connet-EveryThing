//! CET 前端与核心之间的协议。
//!
//! 约定：
//! - 所有类型都能序列化成 JSON，字段与枚举值一律 `snake_case`；
//! - 时长用「秒」（`*_s`），时间点用「Unix 毫秒」（`*_ms`）；
//! - 命令是带 `type` 标签的枚举，事件同理；
//! - 协议版本见 [`PROTOCOL_VERSION`]，不兼容的改动必须加一；新增可选字段不算不兼容。
//!
//! Dart 端对应 `app/lib/core/`，字段名保持一致。

mod backend;
pub use backend::*;

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// 协议版本。前端启动时与 [`CoreInfo::protocol_version`] 比较，不一致就拒绝连接。
pub const PROTOCOL_VERSION: u32 = 1;

/// C ABI 版本（见 `cet-ffi`）。导出函数的签名变化时加一。
pub const ABI_VERSION: u32 = 1;

// ---------------------------------------------------------------- 枚举

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OsKind {
    Windows,
    Macos,
    Linux,
    Android,
    Ios,
    Ipados,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceKind {
    Desktop,
    Laptop,
    Server,
    Nas,
    Phone,
    Tablet,
}

/// 连接路径类型（docs/03 的路径阶梯）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PathKind {
    Lan,
    Ipv6,
    Direct,
    PeerRelay,
    Relay,
    Pending,
    Offline,
}

/// 操作风险等级（docs/04 第 5 节）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Risk {
    L0,
    L1,
    L2,
    L3,
    L4,
}

impl Default for Risk {
    /// 没有显式策略时按最高等级处理，由调用方决定是否放宽。
    fn default() -> Self {
        Risk::L4
    }
}

/// 隔离级别（docs/05 第 3 节）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IsolationTier {
    T0,
    T1,
    T2,
    T3,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PodState {
    Ready,
    Busy,
    Throttled,
    Paused,
    Draining,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NetPolicy {
    None,
    MeshOnly,
    Allowlist,
    Full,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JobState {
    Queued,
    Staging,
    Running,
    Throttled,
    Uploading,
    Succeeded,
    Failed,
    Cancelled,
}

impl JobState {
    pub fn is_active(self) -> bool {
        matches!(
            self,
            JobState::Queued
                | JobState::Staging
                | JobState::Running
                | JobState::Throttled
                | JobState::Uploading
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventKind {
    Connection,
    Job,
    Alert,
    Approval,
    Security,
    Pod,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Severity {
    Info,
    Good,
    Warning,
    Serious,
    Critical,
}

// ---------------------------------------------------------------- 数据

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StandbyPath {
    pub kind: PathKind,
    pub rtt_ms: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub via: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PathInfo {
    pub kind: PathKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<u32>,
    #[serde(default)]
    pub loss_pct: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bandwidth_mbps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub via: Option<String>,
    #[serde(default)]
    pub standby: Vec<StandbyPath>,
    #[serde(default = "default_nat")]
    pub nat_self: String,
    #[serde(default = "default_nat")]
    pub nat_peer: String,
    #[serde(default)]
    pub switches_last_hour: u32,
    /// 没走直连时给用户的解释。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why_not_direct: Option<String>,
}

fn default_nat() -> String {
    "EIM".to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TenantPermissions {
    pub write: bool,
    pub jobs: bool,
    pub terminal: bool,
    pub screen: bool,
    pub input: bool,
    pub apps: bool,
}
impl TenantPermissions {
    pub const fn operator() -> Self {
        Self {
            write: true,
            jobs: true,
            terminal: true,
            screen: true,
            input: true,
            apps: true,
        }
    }
    pub const fn files_and_jobs() -> Self {
        Self {
            write: true,
            jobs: true,
            terminal: false,
            screen: false,
            input: false,
            apps: false,
        }
    }
    pub const fn read_only() -> Self {
        Self {
            write: false,
            jobs: false,
            ..Self::files_and_jobs()
        }
    }
    pub fn requests_host(&self) -> bool {
        self.terminal || self.screen || self.input || self.apps
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Tenant {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permissions: Option<TenantPermissions>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub capsule: bool,
    pub name: String,
    pub role: String,
    /// 距离到期还有多少秒；`None` 表示长期有效。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_s: Option<u64>,
    /// 距离上次使用多少秒；`None` 表示从未使用。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_active_s: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_fingerprint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BigFile {
    pub path: String,
    pub gb: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Pod {
    /// 形如 `desk/ml`。
    pub id: String,
    pub node_id: String,
    pub name: String,
    pub tier: IsolationTier,
    pub state: PodState,
    pub used_gb: f64,
    pub quota_gb: f64,
    pub cpu_cores: u32,
    pub mem_quota_gb: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu_mem_quota_gb: Option<f64>,
    /// 最近一次实测读数是否存在。`false` 时三个读数没有意义，界面不显示 0。
    #[serde(default)]
    pub measured: bool,
    #[serde(default)]
    pub cpu_pct: f64,
    #[serde(default)]
    pub mem_gb: f64,
    #[serde(default)]
    pub gpu_mem_gb: f64,
    pub net: NetPolicy,
    #[serde(default)]
    pub tenants: Vec<Tenant>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub throttle_reason: Option<String>,
    #[serde(default)]
    pub snapshots: u32,
    #[serde(default)]
    pub file_count: u64,
    /// 被降级的隔离项。隔离不足时不会静默降级，而是在这里列出。
    #[serde(default)]
    pub degraded: Vec<String>,
    /// Set for a share capsule: when this Pod and everything in it is destroyed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub template: Option<String>,
    #[serde(default)]
    pub biggest: Vec<BigFile>,
    /// `image`（磁盘镜像，硬上限）或 `dir`（目录模式）。
    #[serde(default = "default_volume_mode")]
    pub volume_mode: String,
}

fn default_volume_mode() -> String {
    "image".to_string()
}

/// 一条告警规则衡量的量。阈值单位随指标变化：CPU 为百分比（Pod 是单核
/// 百分比，可大于 100），内存分别为整机占比或 GB。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AlertMetric {
    NodeCpuPct,
    NodeMemPct,
    PodCpuPct,
    PodMemGb,
}

impl AlertMetric {
    pub fn unit(self) -> &'static str {
        match self {
            Self::NodeCpuPct | Self::NodeMemPct | Self::PodCpuPct => "%",
            Self::PodMemGb => "GB",
        }
    }
}

/// 在本机求值的告警规则。只有实测读数会参与判定：没有采样的设备或 Pod
/// 不会触发告警，也不会被当作 0。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AlertRule {
    /// 稳定标识；同一 id 再次设置即替换。
    pub id: String,
    pub name: String,
    pub metric: AlertMetric,
    /// 节点 id 或 Pod id；缺省表示所有同类目标。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    /// 严格大于该值才算超限。
    pub threshold: f64,
    /// 需要持续超限多少秒才触发；0 表示第一次读数即触发。
    #[serde(default)]
    pub for_s: u64,
    /// 触发后多久内不再重复触发同一条规则。
    #[serde(default = "default_alert_cooldown_s")]
    pub cooldown_s: u64,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_alert_cooldown_s() -> u64 {
    300
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Node {
    pub id: String,
    pub name: String,
    pub os: OsKind,
    pub os_version: String,
    pub kind: DeviceKind,
    pub online: bool,
    pub path: PathInfo,
    pub hardware: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mem_total_gb: Option<f64>,
    #[serde(default)]
    pub cpu: f64,
    #[serde(default)]
    pub mem: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu_mem_used_gb: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu_mem_total_gb: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub temp_c: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub charging: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub battery: Option<f64>,
    #[serde(default)]
    pub net_down_mbps: f64,
    #[serde(default)]
    pub net_up_mbps: f64,
    #[serde(default)]
    pub pods: Vec<Pod>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seen_s: Option<u64>,
    #[serde(default)]
    pub is_self: bool,
    /// iOS / iPadOS 不能被远程控制，界面据此隐藏相关入口。
    #[serde(default = "yes")]
    pub can_be_controlled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub governor: Option<String>,
    /// 这台设备支持的隔离级别，由各平台的沙箱后端探测得出（docs/05 3.1）。
    #[serde(default = "all_tiers")]
    pub isolation_tiers: Vec<IsolationTier>,
}

fn yes() -> bool {
    true
}

fn all_tiers() -> Vec<IsolationTier> {
    vec![
        IsolationTier::T0,
        IsolationTier::T1,
        IsolationTier::T2,
        IsolationTier::T3,
    ]
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Job {
    pub id: String,
    pub name: String,
    pub pod_id: String,
    pub state: JobState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<f64>,
    #[serde(default)]
    pub elapsed_s: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub eta_s: Option<u64>,
    pub requester: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Approval {
    pub id: String,
    pub risk: Risk,
    pub who: String,
    pub from_node: String,
    pub target_node: String,
    pub action: String,
    pub target: String,
    pub reason: String,
    pub impact: String,
    pub expires_at_ms: i64,
    pub tool: String,
    #[serde(default)]
    pub params: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Event {
    pub time_ms: i64,
    pub kind: EventKind,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    pub severity: Severity,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub risk: Option<Risk>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Endpoint {
    pub model: String,
    pub node_id: String,
    pub url: String,
    pub load_pct: f64,
    pub latency_ms: u32,
    pub tokens_per_sec: f64,
    pub quant: String,
}

/// 整个网格的当前状态。`events` 按时间倒序（最新在前）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Snapshot {
    pub protocol_version: u32,
    pub generated_at_ms: i64,
    pub sharing_enabled: bool,
    pub nodes: Vec<Node>,
    pub jobs: Vec<Job>,
    pub approvals: Vec<Approval>,
    pub events: Vec<Event>,
    pub endpoints: Vec<Endpoint>,
}

// ---------------------------------------------------------------- 核心信息

/// 核心能报告的平台能力。界面据此显示或隐藏功能，而不是在界面里写死平台判断。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Capabilities {
    /// 能采集屏幕（被查看）。
    pub screen_capture: bool,
    /// 能注入输入（被控制）。
    pub input_injection: bool,
    /// 本机支持的隔离级别。
    pub isolation_tiers: Vec<IsolationTier>,
    /// 本机有可用于共享的 GPU。
    pub gpu: bool,
    /// Host PTY is available and may be exposed only after an explicit L3 grant.
    #[serde(default)]
    pub pty: bool,
    /// Clipboard bridge is available; content still requires a separate grant.
    #[serde(default)]
    pub clipboard: bool,
    /// Screen capture is available on this host.
    #[serde(default)]
    pub remote_desktop: bool,
    /// Semantic accessibility tree and input actions are available.
    #[serde(default)]
    pub semantic_control: bool,
    /// 能采集设备声音（被听）。
    #[serde(default)]
    pub audio_capture: bool,
    /// The platform can keep a background host service alive.
    #[serde(default)]
    pub background_host: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CoreInfo {
    /// Explicitly distinguishes real devices from preview fixtures.
    #[serde(default)]
    pub mode: String,
    pub name: String,
    pub version: String,
    pub protocol_version: u32,
    pub abi_version: u32,
    /// `rust` 或 `mock`。
    pub backend: String,
    /// 编译目标平台，例如 `macos`、`linux`、`windows`、`android`、`ios`。
    pub platform: String,
    pub capabilities: Capabilities,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

// ---------------------------------------------------------------- 命令

/// 前端发给核心的全部操作。每一条都对应 docs/08 里的一个 MCP 工具或界面动作。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    Approve {
        id: String,
    },
    Reject {
        id: String,
    },
    RecallAll,
    ResumeSharing,
    /// Create or replace one metric alert rule. Evaluated on this host; L2.
    AlertSet {
        rule: AlertRule,
    },
    /// Delete one alert rule by id. L2.
    AlertRemove {
        id: String,
    },
    SetPodPaused {
        pod_id: String,
        paused: bool,
    },
    CreatePod {
        node_id: String,
        name: String,
        /// 放在哪里（父位置）；核心会做权威的高危目录判定。
        location: String,
        tier: IsolationTier,
        quota_gb: f64,
        net: NetPolicy,
    },
    CancelJob {
        job_id: String,
    },
    /// Owner only. "expected" guards against overwriting a newer policy from another client.
    SetTenantPermissions {
        pod_id: String,
        grant_id: String,
        permissions: TenantPermissions,
        #[serde(default)]
        expected: Option<TenantPermissions>,
    },
    RevokeTenant {
        pod_id: String,
        tenant: String,
    },
    ExtendTenant {
        pod_id: String,
        tenant: String,
        by_s: u64,
    },
    ResizePod {
        pod_id: String,
        quota_gb: f64,
    },
    SnapshotPod {
        pod_id: String,
    },
    /// One approval that creates a time-limited Pod and a device-bound invitation
    /// for `peer_id`. When `ttl_s` runs out the Pod, its files, jobs and the
    /// peer's access are destroyed automatically.
    CreateCapsule {
        name: String,
        peer_id: String,
        ttl_s: u64,
        quota_gb: f64,
    },
    DestroyPod {
        pod_id: String,
    },
    CreateDirectory {
        pod_id: String,
        path: String,
    },
    WriteFile {
        pod_id: String,
        path: String,
        content: String,
    },
    /// Remove one regular file or one empty directory inside a Pod.
    DeleteFile {
        pod_id: String,
        path: String,
    },
    /// Rename or move inside a Pod. Never replaces an existing destination.
    RenameFile {
        pod_id: String,
        from: String,
        to: String,
    },
    BeginUpload {
        pod_id: String,
        path: String,
        size_bytes: u64,
        blake3: String,
        expires_s: u64,
    },
    WriteUploadChunk {
        pod_id: String,
        transfer_id: String,
        offset: u64,
        data_base64: String,
    },
    /// Contiguous chunks appended in one request: one write, one flush, one acknowledged offset.
    /// A peer advertises how many it accepts through the `transfers` listing.
    WriteUploadChunks {
        pod_id: String,
        transfer_id: String,
        offset: u64,
        data_base64: Vec<String>,
    },
    CompleteUpload {
        pod_id: String,
        transfer_id: String,
    },
    AbortUpload {
        pod_id: String,
        transfer_id: String,
    },
    SubmitJob {
        pod_id: String,
        name: String,
        spec: WasmJobSpec,
    },
    SubmitNativeJob {
        pod_id: String,
        name: String,
        spec: NativeJobSpec,
    },
    IssueToken {
        name: String,
        pod_id: Option<String>,
        expires_s: u64,
    },
    IssueClusterToken {
        name: String,
        pod_id: Option<String>,
        expires_s: u64,
        models: Vec<String>,
        max_requests_per_minute: u32,
        max_sensitivity: String,
        may_host: bool,
        may_generate: bool,
    },
    RevokeToken {
        id: String,
    },
    CreatePairInvite {
        name: String,
        peer_id: String,
        pod_id: Option<String>,
        expires_s: u64,
        grant_expires_s: u64,
    },
    RevokePairInvite {
        id: String,
    },
    /// 只做位置检查，不创建。结果放在 [`CmdResult::data`]。
    CheckLocation {
        path: String,
    },
    /// Start an installed app by bundle id. L3: the owner approves the exact id.
    AppLaunch {
        bundle_id: String,
    },
    /// Press a button or set the text of a field in a running app. L3.
    AppUiAct {
        request: AppUiActRequest,
    },
    /// Open a local host PTY with the program and argv passed verbatim.
    TerminalOpen {
        spec: TerminalOpenSpec,
    },
    TerminalWrite {
        request: TerminalWriteRequest,
    },
    TerminalResize {
        request: TerminalResizeRequest,
    },
    TerminalClose {
        request: TerminalSessionRequest,
    },
    /// Open a remote screen-view session after explicit host approval.
    RemoteViewOpen,
    RemoteViewClose {
        request: RemoteViewSessionRequest,
    },
    /// Allow keyboard and pointer input on an open view session. Requires its own
    /// host approval: viewing a screen never implies controlling it.
    RemoteInputEnable {
        request: RemoteViewSessionRequest,
    },
    /// Deliver input to a session where input was enabled. Never recorded in the
    /// audit log beyond counts: typed text can be a password.
    RemoteInput {
        request: RemoteInputRequest,
    },
    ModelImport {
        #[serde(deserialize_with = "deserialize_manifest_bytes")]
        manifest: Vec<u8>,
        object_root: String,
    },
    ModelRemove {
        model_id: String,
    },
    ClusterPlan {
        model_id: String,
        sensitivity: String,
        /// Empty means the planner chooses the devices.
        #[serde(default, deserialize_with = "backend::deserialize_cluster_devices")]
        devices: Vec<String>,
        /// Manual split boundaries; must contain one more entry than `devices`.
        #[serde(default, deserialize_with = "backend::deserialize_cluster_cuts")]
        cuts: Option<Vec<u32>>,
    },
    ClusterStart {
        plan_id: String,
        #[serde(default)]
        alternative: Option<u32>,
    },
    ClusterStop {
        run_id: String,
        drain_seconds: u32,
    },
    JoinCluster {
        run_id: String,
        model_id: String,
        stage: StageDto,
        coordinator: String,
        source: String,
        sensitivity: String,
        ttl_seconds: u32,
    },
    StagePrepare {
        run_id: String,
        stage: u32,
        coordinator: String,
    },
    StageLoad {
        run_id: String,
        stage: u32,
        coordinator: String,
    },
    StageWarm {
        run_id: String,
        stage: u32,
        coordinator: String,
    },
    StageStop {
        run_id: String,
        stage: u32,
        coordinator: String,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ErrorInfo {
    /// 稳定的机器可读错误码：`not_found`、`invalid_argument`、`unsafe_location`、
    /// `unsupported_tier`、`conflict`、`internal` 等。
    pub code: String,
    /// 给用户看的说明。
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CmdResult {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ErrorInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<serde_json::Value>,
}

impl CmdResult {
    pub fn ok() -> Self {
        Self {
            ok: true,
            error: None,
            data: None,
        }
    }

    pub fn ok_with(data: serde_json::Value) -> Self {
        Self {
            ok: true,
            error: None,
            data: Some(data),
        }
    }

    pub fn err(code: &str, message: impl Into<String>) -> Self {
        Self {
            ok: false,
            error: Some(ErrorInfo {
                code: code.to_string(),
                message: message.into(),
            }),
            data: None,
        }
    }
}

// ---------------------------------------------------------------- 事件

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NodeMetrics {
    pub id: String,
    pub cpu: f64,
    pub mem: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu_mem_used_gb: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub temp_c: Option<f64>,
    pub net_down_mbps: f64,
    pub net_up_mbps: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PodMetrics {
    pub id: String,
    pub cpu_pct: f64,
    pub mem_gb: f64,
    pub gpu_mem_gb: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct JobProgress {
    pub id: String,
    pub elapsed_s: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<f64>,
}

/// 核心推给前端的事件。
///
/// 结构性变化（命令执行后、设备上下线等）整体推一份 `snapshot`；
/// 高频的指标走轻量的 `metrics`，前端据此更新曲线。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CoreEvent {
    Snapshot {
        snapshot: Snapshot,
    },
    Metrics {
        at_ms: i64,
        nodes: Vec<NodeMetrics>,
        pods: Vec<PodMetrics>,
        jobs: Vec<JobProgress>,
    },
    /// 不是由某条命令直接引起的错误（命令自己的错误走 [`CmdResult`]）。
    Error {
        code: String,
        message: String,
    },
}

// ---------------------------------------------------------------- 引擎接口

/// 前端看到的核心。真实实现、模拟实现、测试替身都实现它。
pub trait Core: Send + Sync {
    fn info(&self) -> CoreInfo;
    fn snapshot(&self) -> Snapshot;
    fn query(&self, _query: Query) -> CmdResult {
        CmdResult::err("unsupported", "此核心不支持后端查询")
    }
    fn dispatch(&self, command: Command) -> CmdResult;
    /// 取走自上次调用以来累积的事件（非阻塞）。
    fn poll_events(&self) -> Vec<CoreEvent>;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_json_is_tagged_and_snake_case() {
        let c = Command::SetPodPaused {
            pod_id: "desk/ml".into(),
            paused: true,
        };
        let v = serde_json::to_value(&c).unwrap();
        assert_eq!(v["type"], "set_pod_paused");
        assert_eq!(v["pod_id"], "desk/ml");
        let back: Command = serde_json::from_value(v).unwrap();
        assert_eq!(back, c);
    }

    #[test]
    fn cluster_plan_defaults_to_automatic_selection() {
        let automatic = serde_json::json!({
            "type": "cluster_plan", "model_id": "qwen", "sensitivity": "private"
        });
        let Command::ClusterPlan { devices, cuts, .. } =
            serde_json::from_value::<Command>(automatic).unwrap()
        else {
            panic!("expected ClusterPlan");
        };
        assert!(devices.is_empty());
        assert_eq!(cuts, None);

        let manual = serde_json::json!({
            "type": "cluster_plan", "model_id": "qwen", "sensitivity": "private",
            "devices": ["desk-cpu", "desk-gpu"], "cuts": [0, 3, 8]
        });
        let Command::ClusterPlan { devices, cuts, .. } =
            serde_json::from_value::<Command>(manual).unwrap()
        else {
            panic!("expected ClusterPlan");
        };
        assert_eq!(devices, ["desk-cpu", "desk-gpu"]);
        assert_eq!(cuts, Some(vec![0, 3, 8]));
    }

    #[test]
    fn cluster_plan_selection_is_bounded_and_strict() {
        let devices: Vec<String> = (0..17).map(|index| format!("d{index}")).collect();
        let too_many = serde_json::json!({
            "type": "cluster_plan", "model_id": "qwen", "sensitivity": "private",
            "devices": devices
        });
        assert!(serde_json::from_value::<Command>(too_many).is_err());

        let cuts: Vec<u32> = (0..18).collect();
        let too_many_cuts = serde_json::json!({
            "type": "cluster_plan", "model_id": "qwen", "sensitivity": "private",
            "cuts": cuts
        });
        assert!(serde_json::from_value::<Command>(too_many_cuts).is_err());

        let unknown = serde_json::json!({
            "type": "cluster_plan", "model_id": "qwen", "sensitivity": "private",
            "device": ["desk-cpu"]
        });
        assert!(serde_json::from_value::<Command>(unknown).is_err());
    }

    #[test]
    fn unit_commands_round_trip() {
        let v = serde_json::json!({"type": "recall_all"});
        assert_eq!(
            serde_json::from_value::<Command>(v).unwrap(),
            Command::RecallAll
        );
    }

    #[test]
    fn enums_use_snake_case_values() {
        assert_eq!(
            serde_json::to_string(&PathKind::PeerRelay).unwrap(),
            "\"peer_relay\""
        );
        assert_eq!(
            serde_json::to_string(&NetPolicy::MeshOnly).unwrap(),
            "\"mesh_only\""
        );
        assert_eq!(serde_json::to_string(&Risk::L3).unwrap(), "\"l3\"");
        assert_eq!(serde_json::to_string(&IsolationTier::T2).unwrap(), "\"t2\"");
    }

    #[test]
    fn optional_fields_may_be_missing() {
        let pod: Pod = serde_json::from_value(serde_json::json!({
            "id": "a/b", "node_id": "a", "name": "b", "tier": "t0", "state": "ready",
            "used_gb": 1.0, "quota_gb": 10.0, "cpu_cores": 1, "mem_quota_gb": 1.0, "net": "none"
        }))
        .unwrap();
        assert_eq!(pod.volume_mode, "image");
        assert!(pod.tenants.is_empty());
    }

    #[test]
    fn risk_is_ordered() {
        assert!(Risk::L3 > Risk::L1);
    }
}
