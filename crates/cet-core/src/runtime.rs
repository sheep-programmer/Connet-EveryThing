use anyhow::{Context, Result, bail, ensure};
#[cfg(not(unix))]
use cap_std::ambient_authority;
use cap_std::fs::Dir;
#[cfg(unix)]
use cap_std::fs::{OpenOptionsExt as CapOpenOptionsExt, PermissionsExt as CapPermissionsExt};
use cet_api::*;
use cet_audit::AuditLog;
use cet_auth::{Caller, Grant};
use cet_metrics::Collector;
use cet_pod::{PodSpec, Volume};
use cet_storage::Store;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, VecDeque},
    fs,
    io::{Read, Write},
    panic::{AssertUnwindSafe, catch_unwind},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, RwLock, mpsc},
    thread::{self, JoinHandle},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
mod cluster;
pub use cluster::{
    ClusterJob, ClusterPlanRecord, ClusterTopology, ClusterTopologyProvider, ClusterWorker,
    JoinStatus, LocalPeerAdapter, MeshPeerAdapter, MeshStageError, PeerAdapter, UnavailableHost,
    local_topology, unavailable_peer,
};
mod pairing;
use pairing::Invite;
mod models;
pub use models::{ModelRepository, ModelSummary, ShardChunk, StagePrefetch, prefetch_stage};
mod peers;
pub use peers::{PeerCatalog, PeerRoute, planner_sensitivity};
mod pipeline;
pub use pipeline::{
    ClusterPipeline, PipelineStage, StageAdapter, StageOutput, StageRuntimeAdapter,
};
mod stage;
pub use stage::{KvSpillStore, PrefixKey, StageMetrics, StagePrefixStore, StageRuntime};
mod supervisor;
pub use supervisor::{
    FailureBook, RecoveryReport, ReplanInput, ReplanOutcome, RunFailure, RunRecord, RunState,
    StageFailure, Supervisor,
};
mod permissions;
mod transfers;
use transfers::{Staging, Upload};
mod usage;
use usage::OwnedUsageReceipt;
pub use usage::{DeviceUsage, UsageLedger, UsageReceipt, UsageRequest};

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

/// Rules are configuration, so every bound is checked before the rule is
/// stored. A rule that could never be evaluated honestly is rejected instead.
fn validate_alert_rule(rule: &AlertRule) -> Result<()> {
    ensure!(
        rule.id == rule.id.trim(),
        "alert id must not have surrounding whitespace"
    );
    ensure!(
        (1..=48).contains(&rule.id.len())
            && rule
                .id
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_'),
        "alert id must be 1..48 chars of a-z, 0-9, '-' or '_'"
    );
    ensure!(
        !rule.name.trim().is_empty() && rule.name.chars().count() <= 120,
        "alert name must be 1..120 characters"
    );
    ensure!(
        rule.threshold.is_finite() && rule.threshold >= 0.0,
        "alert threshold must be a finite non-negative number"
    );
    ensure!(rule.for_s <= 3600, "alert for_s must be at most 3600");
    ensure!(
        rule.cooldown_s <= 86400,
        "alert cooldown_s must be at most 86400"
    );
    if let Some(target) = &rule.target {
        ensure!(
            !target.trim().is_empty() && target.len() <= 256,
            "alert target must be 1..256 bytes"
        );
    }
    Ok(())
}

/// 把审计操作名归到界面的事件分类里。拒绝和失败单独标成告警，让「出过
/// 问题」的记录不会被埋在普通成功记录中。
fn classify_event(operation: &str, outcome: &str) -> EventKind {
    if operation.starts_with("alert.") {
        return EventKind::Alert;
    }
    if matches!(outcome, "denied" | "error") {
        return EventKind::Alert;
    }
    if operation.starts_with("authorization")
        || operation.starts_with("approval")
        || operation == "approve"
        || operation == "reject"
        || operation.starts_with("create_pair")
        || operation.starts_with("revoke_pair")
        || operation.starts_with("pairing")
    {
        return EventKind::Approval;
    }
    if operation.starts_with("cluster")
        || operation.starts_with("job")
        || operation.starts_with("stage")
        || operation.starts_with("usage_receipt")
        || operation == "submit_native_job"
        || operation == "submit_job"
        || operation == "cancel_job"
    {
        return EventKind::Job;
    }
    if operation.starts_with("terminal")
        || operation.starts_with("remote_")
        || operation.starts_with("pair")
        || operation.starts_with("connection")
        || operation.starts_with("link")
    {
        return EventKind::Connection;
    }
    if operation.contains("pod")
        || operation.contains("file")
        || operation.contains("upload")
        || operation.contains("directory")
        || operation.contains("rename")
        || operation.starts_with("capsule")
    {
        return EventKind::Pod;
    }
    EventKind::Security
}

fn risk_of(level: &str) -> Option<Risk> {
    match level {
        "l0" => Some(Risk::L0),
        "l1" => Some(Risk::L1),
        "l2" => Some(Risk::L2),
        "l3" => Some(Risk::L3),
        "l4" => Some(Risk::L4),
        _ => None,
    }
}

/// 查询目标不在凭据范围内，或确实不存在。两种情况对外都是同一句话，
/// 不泄露资源是否存在。
#[derive(Debug)]
pub(crate) struct NotFound(pub String);

impl std::fmt::Display for NotFound {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for NotFound {}
#[derive(Clone, Serialize, Deserialize)]
struct Pending {
    approval: Approval,
    command: Command,
}
#[derive(Clone, Serialize, Deserialize)]
struct Task {
    job: Job,
    #[serde(default)]
    spec: Option<WasmJobSpec>,
    #[serde(default)]
    native: Option<NativeJobSpec>,
    output: Option<Value>,
}

/// "2 小时", "30 分钟", "1 天" — coarse on purpose, for approval prompts.
fn human_duration(seconds: u64) -> String {
    match seconds {
        s if s % 86400 == 0 => format!("{} 天", s / 86400),
        s if s % 3600 == 0 => format!("{} 小时", s / 3600),
        s if s % 60 == 0 => format!("{} 分钟", s / 60),
        s => format!("{s} 秒"),
    }
}

fn cancel_task(task: &mut Task, reason: &str) {
    let was_running = task.job.state == JobState::Running;
    task.job.state = JobState::Cancelled;
    // A running sandbox reports its final output after it observes cancellation.
    // Queued work has no worker to do that, so make its terminal state complete
    // in the same durable command transaction.
    if !was_running && task.output.is_none() {
        task.output = Some(json!({"termination":reason}));
    }
}

/// Stage only the declared Pod-relative files into memory owned by this job.
/// The initial and final size checks bound hashing work before it is performed;
/// every chunk is independently opened through `Volume`, which rejects paths,
/// traversal and symlink components.
fn stage_wasm_inputs(inner: &Inner, pod_id: &str, spec: &WasmJobSpec) -> Result<Vec<Vec<u8>>> {
    let volume = inner.volume(pod_id)?;
    let mut total = 0u64;
    let mut staged = Vec::with_capacity(spec.inputs.len());
    for declaration in &spec.inputs {
        let (size, _) = volume.read_chunk(&declaration.path, 0, 1)?;
        ensure!(
            size <= u64::from(declaration.max_bytes),
            "WASM input exceeds its declared max_bytes"
        );
        total = total
            .checked_add(size)
            .context("WASM input quota overflow")?;
        ensure!(
            total <= WASM_MAX_INPUT_TOTAL_BYTES,
            "WASM input total exceeds 4 MiB"
        );
        let mut bytes = Vec::with_capacity(size as usize);
        let mut offset = 0u64;
        while offset < size {
            let limit = (size - offset).min(u64::from(WASM_MAX_ABI_COPY_BYTES)) as u32;
            let (observed_size, chunk) = volume.read_chunk(&declaration.path, offset, limit)?;
            ensure!(
                observed_size == size && !chunk.is_empty(),
                "WASM input changed during staging"
            );
            offset = offset
                .checked_add(chunk.len() as u64)
                .context("WASM input offset overflow")?;
            bytes.extend_from_slice(&chunk);
        }
        let (observed_size, _) = volume.read_chunk(&declaration.path, 0, 1)?;
        ensure!(observed_size == size, "WASM input changed during staging");
        let (_, observed_hash) = volume.file_info(&declaration.path)?;
        ensure!(
            observed_hash == blake3::hash(&bytes).to_hex().to_string(),
            "WASM input changed during staging"
        );
        staged.push(bytes);
    }
    Ok(staged)
}
#[derive(Clone, Serialize, Deserialize)]
struct Receipt {
    key: String,
    hash: String,
    result: CmdResult,
}

struct CommandExecution {
    key: Option<String>,
    hash: String,
    op: String,
    /// 高频、无持久化副作用的命令（终端按键/缩放）跳过逐次落盘。
    durable: bool,
}

enum CommandBegin {
    Execute(CommandExecution),
    Return(CmdResult),
}
#[derive(Clone, Serialize, Deserialize)]
struct State {
    node_id: String,
    owner_digest: String,
    sharing: bool,
    pods: Vec<Pod>,
    tasks: Vec<Task>,
    grants: Vec<Grant>,
    #[serde(default)]
    permissions: BTreeMap<String, TenantPermissions>,
    #[serde(default)]
    invitations: Vec<Invite>,
    #[serde(default)]
    uploads: Vec<Upload>,
    #[serde(default)]
    capsules: Vec<Capsule>,
    pending: Vec<Pending>,
    receipts: VecDeque<Receipt>,
    #[serde(default)]
    supervisor: Supervisor,
    #[serde(default)]
    cluster_plans: Vec<ClusterPlanRecord>,
    #[serde(default)]
    usage_receipts: VecDeque<OwnedUsageReceipt>,
    /// Metric alert rules evaluated on this host. Survive restart.
    #[serde(default)]
    alerts: Vec<AlertRule>,
    pod_root: PathBuf,
}

/// Evaluation state for one alert rule. Kept out of `State`: only the durable
/// rule is persisted, not when it happened to cross a threshold.
#[derive(Default)]
struct AlertRuntime {
    /// First reading above the threshold in the current episode.
    since_ms: Option<i64>,
    last_fired_ms: i64,
}
/// A Pod that destroys itself. The Pod's own `expires_at_ms` is what clients see;
/// this record is what the runtime acts on and survives a restart.
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Capsule {
    pod_id: String,
    peer_id: String,
    expires_at_ms: i64,
}

struct RemoteViewSession {
    owner: String,
    approval_id: Option<String>,
    display_epoch: u64,
    input_epoch: Option<u64>,
    input_approval_id: Option<String>,
    held_keys: BTreeSet<String>,
    held_buttons: Vec<PointerButton>,
    sequence: u64,
    /// Set only by an approved `RemoteInputEnable`; viewing never implies control.
    input: bool,
    /// Counts only. What was typed is never stored: it may be a password.
    input_events: u64,
    input_text_chars: u64,
    input_rate: InputRate,
    /// 最近一次取帧或注入输入。崩溃的查看端不会永远占着会话名额。
    last_used: Instant,
}
impl RemoteViewSession {
    fn has_held_input(&self) -> bool {
        !self.held_keys.is_empty() || !self.held_buttons.is_empty()
    }
    fn track_input(&mut self, event: &InputEvent, confirmed: bool) {
        match event {
            InputEvent::Key { key, pressed: true } => {
                self.held_keys.insert(key.clone());
            }
            InputEvent::Key {
                key,
                pressed: false,
            } if confirmed => {
                self.held_keys.remove(key);
            }
            InputEvent::MouseButton {
                button,
                pressed: true,
            } => {
                if !self.held_buttons.contains(button) {
                    self.held_buttons.push(*button);
                }
            }
            InputEvent::MouseButton {
                button,
                pressed: false,
            } if confirmed => self.held_buttons.retain(|held| held != button),
            _ => {}
        }
    }
}

/// Input events a session may deliver per second. Enough for smooth pointer
/// movement and fast typing, far too few to flood the OS event queue.
const INPUT_EVENTS_PER_SECOND: u32 = 600;

/// The last second of admitted batches, never the events themselves. Each
/// accepted batch costs at least one unit, bounding the queue to 600 entries.
#[derive(Default)]
struct InputRate {
    batches: VecDeque<(Instant, u32)>,
    recent: u32,
}

impl InputRate {
    fn admit(&mut self, now: Instant, count: u32) -> bool {
        while let Some(&(at, size)) = self.batches.front() {
            if now.saturating_duration_since(at) < Duration::from_secs(1) {
                break;
            }
            self.batches.pop_front();
            self.recent -= size;
        }
        if count == 0 || count > INPUT_EVENTS_PER_SECOND - self.recent {
            return false;
        }
        self.batches.push_back((now, count));
        self.recent += count;
        true
    }
}

/// 查看端断开后，会话在这么久没有活动就回收。
const REMOTE_VIEW_IDLE: std::time::Duration = std::time::Duration::from_secs(300);
const REMOTE_HELD_INPUT_IDLE: Duration = Duration::from_secs(5);

const CAPSULE_MAX_TTL_S: u64 = 604_800;
const CAPSULE_MAX_QUOTA_GB: f64 = 100.0;

// A PTY and its approval have the same lifetime. Keep the association in
// the ownership record so recall, close and garbage collection remove both.
struct TerminalOwner {
    requester: String,
    approval_id: Option<String>,
}

struct ExecutingJob {
    id: String,
    pod: String,
    started: Instant,
}

pub(crate) struct Inner {
    state: State,
    store: Store,
    audit: AuditLog,
    metrics: Collector,
    events: VecDeque<CoreEvent>,
    fault: Option<String>,
    executing: Option<ExecutingJob>,
    staging: Staging,
    pty: Option<cet_pty::PtyHost>,
    terminal_owners: BTreeMap<String, TerminalOwner>,
    remote_views: BTreeMap<String, RemoteViewSession>,
    models: ModelRepository,
    topology: Arc<dyn ClusterTopologyProvider>,
    peer_adapter: Arc<RwLock<Arc<dyn PeerAdapter>>>,
    cluster_drainer: Arc<RwLock<Option<cet_gateway::HttpGateway>>>,
    cluster_jobs: mpsc::Sender<cluster::ClusterJob>,
    cluster_models: HashMap<cet_fabric::frame::RunId, cluster::ClusterJob>,
    fabric_grants: Arc<cet_fabric::grant::GrantTable>,
    stage_runtime: StageRuntime,
    cluster_clock: Arc<dyn Fn() -> i64 + Send + Sync>,
    gateway_endpoints: Vec<(cet_fabric::frame::RunId, Endpoint)>,
    usage_ledger: UsageLedger,
    /// 最近一次实测的 Pod 读数。只由正在运行的 native 任务写入，任务结束时
    /// 立即清除；快照读取它，远程轮询同一份快照即可看到实测值。
    pod_metrics: BTreeMap<String, PodMetrics>,
    alert_runtime: BTreeMap<String, AlertRuntime>,
}

fn pty_status_to_value(status: cet_pty::SessionStatus) -> Value {
    match status {
        cet_pty::SessionStatus::Running => json!({ "state": "running" }),
        cet_pty::SessionStatus::Exited { code, signal } => {
            json!({ "state": "exited", "exit_code": code, "signal": signal })
        }
        cet_pty::SessionStatus::Closed => json!({ "state": "closed" }),
        cet_pty::SessionStatus::Cancelled => json!({ "state": "cancelled" }),
        cet_pty::SessionStatus::TimedOut { idle } => json!({ "state": "timed_out", "idle": idle }),
        cet_pty::SessionStatus::InputLimitExceeded => json!({ "state": "input_limit_exceeded" }),
        cet_pty::SessionStatus::OutputLimitExceeded => json!({ "state": "output_limit_exceeded" }),
        cet_pty::SessionStatus::IoError => json!({ "state": "io_error" }),
    }
}
pub struct LocalRuntime {
    _probe_cache: cet_hw::ProbeCacheGuard,
    inner: Arc<Mutex<Inner>>,
    stop: Option<mpsc::Sender<()>>,
    worker: Option<JoinHandle<()>>,
}

fn private_dir(path: &Path) -> Result<()> {
    let _ = private_dir_handle(path)?;
    Ok(())
}

fn validate_private_path(path: &Path) -> Result<()> {
    #[cfg(windows)]
    if path.has_root() && !path.is_absolute() {
        bail!("private directory path requires a drive letter");
    }
    let mut normal = 0;
    for component in path.components() {
        match component {
            std::path::Component::RootDir | std::path::Component::CurDir => {}
            std::path::Component::Normal(name) => {
                #[cfg(windows)]
                ensure!(
                    !name.to_string_lossy().contains(':'),
                    "private directory cannot use an alternate data stream"
                );
                #[cfg(not(windows))]
                let _ = name;
                normal += 1;
            }
            std::path::Component::ParentDir => {
                bail!("private directory path cannot contain '..'")
            }
            #[cfg(windows)]
            std::path::Component::Prefix(prefix)
                if path.is_absolute()
                    && matches!(
                        prefix.kind(),
                        std::path::Prefix::Disk(_) | std::path::Prefix::VerbatimDisk(_)
                    ) => {}
            std::path::Component::Prefix(_) => {
                bail!("private directory path has an unsupported prefix")
            }
        }
    }
    ensure!(normal > 0, "private directory path must name a directory");
    Ok(())
}

#[cfg(all(test, windows))]
#[test]
fn windows_private_directory_accepts_local_drives_only() {
    for path in [
        r"C:\Users\CET 用户\AppData\cet",
        r"\\?\D:\CET\cache",
        "local",
    ] {
        assert!(validate_private_path(Path::new(path)).is_ok(), "{path}");
    }
    for path in [
        r"C:\",
        r"D:relative",
        r"\rooted",
        r"\\host\share\data",
        r"\\.\pipe\socket",
        r"C:\home\..\secret",
        r"C:\home\file:stream",
    ] {
        assert!(validate_private_path(Path::new(path)).is_err(), "{path}");
    }
}

/// Where the symlink-proof walk starts. Normally that is `/`. Some sandboxes —
/// Android's SELinux policy for apps — refuse to let a process open `/` or the
/// directories above its own data directory. Only then do we start at the
/// shallowest ancestor we are allowed to open; the kernel is already hiding
/// everything above it, so nothing an attacker controls sits in between.
/// A missing directory (ENOENT) or any other error is never papered over.
/// Returns the directory and how many leading components it already covers.
#[cfg(unix)]
fn open_private_anchor(
    components: &[std::ffi::OsString],
    flags: i32,
) -> Result<(std::os::fd::OwnedFd, usize)> {
    use std::{
        ffi::CString,
        io,
        os::{
            fd::{FromRawFd, OwnedFd},
            unix::ffi::OsStrExt,
        },
    };
    anchor_with(components, |path| {
        let c_path = CString::new(path.as_bytes())
            .map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
        let raw = unsafe { libc::open(c_path.as_ptr(), flags) };
        if raw >= 0 {
            Ok(unsafe { OwnedFd::from_raw_fd(raw) })
        } else {
            Err(io::Error::last_os_error())
        }
    })
}

/// The search itself, with the `open` call injected so the fallback can be tested
/// without a sandbox that denies `/`.
#[cfg(unix)]
fn anchor_with(
    components: &[std::ffi::OsString],
    mut open: impl FnMut(&std::ffi::OsStr) -> std::io::Result<std::os::fd::OwnedFd>,
) -> Result<(std::os::fd::OwnedFd, usize)> {
    let mut first_denied: Option<std::io::Error> = None;
    for covered in 0..=components.len() {
        let mut path = std::ffi::OsString::from("/");
        for (i, component) in components[..covered].iter().enumerate() {
            if i > 0 {
                path.push("/");
            }
            path.push(component);
        }
        match open(&path) {
            Ok(fd) => return Ok((fd, covered)),
            Err(error)
                if matches!(error.raw_os_error(), Some(libc::EACCES) | Some(libc::EPERM)) =>
            {
                first_denied.get_or_insert(error);
            }
            Err(error) => {
                return Err(anyhow::anyhow!(error).context("open private directory anchor"));
            }
        }
    }
    Err(anyhow::anyhow!(
        first_denied.unwrap_or_else(|| std::io::Error::from_raw_os_error(libc::EACCES))
    )
    .context("open private directory anchor"))
}

#[cfg(unix)]
fn private_dir_handle(path: &Path) -> Result<Dir> {
    use std::{
        ffi::CString,
        io,
        os::{
            fd::{AsRawFd, FromRawFd, OwnedFd},
            unix::ffi::OsStrExt,
        },
    };

    validate_private_path(path)?;
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()?.join(path)
    };
    match fs::symlink_metadata(&absolute) {
        Ok(metadata) => ensure!(
            !metadata.file_type().is_symlink(),
            "private directory cannot be a symlink"
        ),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    let mut ancestor = absolute.as_path();
    let mut missing = Vec::new();
    while !ancestor.exists() {
        missing.push(
            ancestor
                .file_name()
                .context("invalid private directory path")?,
        );
        ancestor = ancestor
            .parent()
            .context("private directory has no existing ancestor")?;
    }
    let mut resolved = fs::canonicalize(ancestor)?;
    for component in missing.iter().rev() {
        resolved.push(component);
    }
    validate_private_path(&resolved)?;
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let components = resolved
        .components()
        .filter_map(|component| match component {
            std::path::Component::Normal(name) => Some(name.to_owned()),
            _ => None,
        })
        .collect::<Vec<_>>();
    let (mut current, anchored) = open_private_anchor(&components, flags)?;

    for (index, component) in components.iter().enumerate().skip(anchored) {
        let name = CString::new(component.as_bytes())?;
        let is_final = index + 1 == components.len();
        let mut created = false;
        let next = loop {
            let raw = unsafe { libc::openat(current.as_raw_fd(), name.as_ptr(), flags) };
            if raw >= 0 {
                break unsafe { OwnedFd::from_raw_fd(raw) };
            }
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::ENOENT) {
                return Err(anyhow::anyhow!(error).context(format!(
                    "open private directory component {}",
                    component.to_string_lossy()
                )));
            }
            let result = unsafe { libc::mkdirat(current.as_raw_fd(), name.as_ptr(), 0o700) };
            if result == 0 {
                created = true;
            } else {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(libc::EEXIST) {
                    return Err(anyhow::anyhow!(error).context(format!(
                        "create private directory component {}",
                        component.to_string_lossy()
                    )));
                }
            }
        };
        if created || is_final {
            ensure!(
                unsafe { libc::fchmod(next.as_raw_fd(), 0o700) } == 0,
                "set private directory permissions: {}",
                io::Error::last_os_error()
            );
        }
        current = next;
    }

    let dir = Dir::from_std_file(std::fs::File::from(current));
    let metadata = dir.metadata(".")?;
    ensure!(
        metadata.is_dir() && !metadata.is_symlink(),
        "private path is not a directory"
    );
    ensure!(
        metadata.permissions().mode() & 0o7777 == 0o700,
        "private directory permissions must be 0700"
    );
    Ok(dir)
}

#[cfg(not(unix))]
fn private_dir_handle(path: &Path) -> Result<Dir> {
    validate_private_path(path)?;
    match fs::symlink_metadata(path) {
        Ok(metadata) => ensure!(
            metadata.is_dir() && !metadata.file_type().is_symlink(),
            "private path is not a directory"
        ),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => fs::create_dir_all(path)?,
        Err(error) => return Err(error.into()),
    }
    let dir = Dir::open_ambient_dir(path, ambient_authority())?;
    let metadata = dir.metadata(".")?;
    ensure!(
        metadata.is_dir() && !metadata.is_symlink(),
        "private path is not a directory"
    );
    Ok(dir)
}

fn validate_credential_name(name: &str) -> Result<()> {
    ensure!(
        !name.is_empty()
            && name.len() <= 128
            && name != "."
            && name != ".."
            && !name.contains(['/', '\\', ':', '\0'])
            && matches!(
                Path::new(name).components().next(),
                Some(std::path::Component::Normal(_))
            )
            && Path::new(name).components().count() == 1,
        "credential name must be one relative file name"
    );
    Ok(())
}

fn read_credential(dir: &Dir, name: &str) -> Result<Option<String>> {
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    options.custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    let file = match dir.open_with(name, &options) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let metadata = file.metadata()?;
    ensure!(
        metadata.is_file() && !metadata.file_type().is_symlink(),
        "invalid credential file"
    );
    #[cfg(unix)]
    ensure!(
        metadata.permissions().mode() & 0o7777 == 0o600,
        "credential file permissions must be 0600"
    );
    let mut bytes = Vec::new();
    file.take(129).read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= 128, "credential is too large");
    let value = std::str::from_utf8(&bytes)?.trim().to_owned();
    ensure!(
        value.len() == 64 && value.chars().all(|c| c.is_ascii_hexdigit()),
        "invalid credential"
    );
    Ok(Some(value))
}

#[cfg(unix)]
fn sync_private_dir(dir: &Dir) -> Result<()> {
    // cap-std directory handles are O_PATH on Linux, which fsync rejects (EBADF).
    dir.open(".")?.sync_all()?;
    Ok(())
}

/// Atomically rename `from` to `to` inside one directory, failing with EEXIST if
/// `to` exists. Linux and Android only; elsewhere hard links are always allowed
/// and this is never reached.
#[cfg(unix)]
fn rename_noreplace(
    dir_fd: std::os::fd::RawFd,
    from: &std::ffi::CStr,
    to: &std::ffi::CStr,
) -> std::io::Result<()> {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        const RENAME_NOREPLACE: libc::c_uint = 1;
        // SAFETY: both pointers are NUL-terminated and outlive the call.
        let result = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                dir_fd,
                from.as_ptr(),
                dir_fd,
                to.as_ptr(),
                RENAME_NOREPLACE,
            )
        };
        if result == 0 {
            Ok(())
        } else {
            Err(std::io::Error::last_os_error())
        }
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let _ = (dir_fd, from, to);
        Err(std::io::Error::from_raw_os_error(libc::ENOSYS))
    }
}

#[cfg(unix)]
fn create_credential(dir: &Dir, name: &str, value: &str) -> Result<String> {
    use std::{ffi::CString, io, os::fd::AsRawFd};

    let suffix = cet_auth::secret()?;
    let temporary = format!(".{name}.tmp-{}", &suffix[..16]);
    let mut options = cap_std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    options
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    let mut file = dir.open_with(&temporary, &options)?;
    if let Err(error) = file
        .write_all(value.as_bytes())
        .and_then(|_| file.sync_all())
    {
        drop(file);
        let _ = dir.remove_file(&temporary);
        return Err(error.into());
    }
    drop(file);

    let directory = dir.try_clone()?.into_std_file();
    let temporary = CString::new(temporary.as_bytes())?;
    let destination = CString::new(name.as_bytes())?;
    let published = unsafe {
        libc::linkat(
            directory.as_raw_fd(),
            temporary.as_ptr(),
            directory.as_raw_fd(),
            destination.as_ptr(),
            0,
        )
    };
    // Some platforms forbid hard links to apps (Android's SELinux policy). The
    // same guarantee — atomic, and never replacing an existing name — is
    // available from renameat2(RENAME_NOREPLACE), so fall back to it only then.
    let mut renamed = false;
    let mut failure = (published != 0).then(io::Error::last_os_error);
    if let Some(error) = &failure
        && matches!(
            error.raw_os_error(),
            Some(libc::EACCES) | Some(libc::EPERM) | Some(libc::ENOSYS) | Some(libc::EOPNOTSUPP)
        )
    {
        match rename_noreplace(directory.as_raw_fd(), &temporary, &destination) {
            Ok(()) => {
                renamed = true;
                failure = None;
            }
            Err(rename_error) => failure = Some(rename_error),
        }
    }
    if let Some(error) = failure {
        let temporary = temporary.to_string_lossy();
        let _ = dir.remove_file(temporary.as_ref());
        if error.raw_os_error() == Some(libc::EEXIST) {
            return Err(anyhow::anyhow!(io::Error::from(
                io::ErrorKind::AlreadyExists
            )));
        }
        return Err(anyhow::anyhow!(error).context("publish credential atomically"));
    }
    if !renamed {
        // Linked: the temporary name is now a second name for the same file.
        let temporary = temporary.to_string_lossy();
        dir.remove_file(temporary.as_ref())?;
    }
    sync_private_dir(dir)?;
    Ok(value.to_owned())
}

#[cfg(not(unix))]
fn create_credential(dir: &Dir, name: &str, value: &str) -> Result<String> {
    // Never expose an empty or partially written credential. Publish without
    // overwriting a concurrent winner, using the same directory handle.
    let suffix = cet_auth::secret()?;
    let temporary = format!(".{name}.tmp-{}", &suffix[..16]);
    let mut options = cap_std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    let mut file = dir.open_with(&temporary, &options)?;
    let written = file
        .write_all(value.as_bytes())
        .and_then(|_| file.sync_all());
    drop(file);
    let published = written.and_then(|_| dir.hard_link(&temporary, dir, name));
    let cleanup = dir.remove_file(&temporary);
    published.context("publish credential atomically")?;
    cleanup?;
    Ok(value.to_owned())
}

fn is_already_exists(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<std::io::Error>()
        .is_some_and(|error| error.kind() == std::io::ErrorKind::AlreadyExists)
}

/// Credentials are only written to a dedicated private runtime directory.
pub fn credential(root: &Path, name: &str) -> Result<String> {
    validate_credential_name(name)?;
    let dir = private_dir_handle(root)?;
    for _ in 0..4 {
        if let Some(value) = read_credential(&dir, name)? {
            return Ok(value);
        }
        let value = cet_auth::secret()?;
        match create_credential(&dir, name, &value) {
            Ok(value) => return Ok(value),
            Err(error) if is_already_exists(&error) => continue,
            Err(error) => return Err(error),
        }
    }
    bail!("credential creation raced repeatedly")
}
/// What the owner reads before approving a UI action: the app, the element as the
/// caller last saw it, and the exact text that would be typed (clipped).
fn describe_app_action(request: &AppUiActRequest) -> String {
    let what = match &request.action {
        AppUiAction::Press => "按下".to_owned(),
        AppUiAction::SetText { text } => {
            let shown: String = text.chars().take(200).collect();
            let more = if text.chars().count() > 200 {
                "…"
            } else {
                ""
            };
            format!("设置文本为「{shown}{more}」")
        }
    };
    // An element with no name is identified by its path: "未命名" would read like a real name.
    let element = match (&request.find, request.expect_name.as_deref()) {
        (Some(find), _) => format!("「{}」（{}）", find.name, find.role),
        (None, Some(name)) => format!("「{name}」（{}）", request.expect_role),
        (None, None) => format!(
            "无名称的{}（路径 {}）",
            request.expect_role, request.element
        ),
    };
    // Say which window the owner is approving the action in, when the caller bound one.
    let element = match &request.expect_window {
        Some(window) => format!("窗口「{window}」中的{element}"),
        None => element,
    };
    format!(
        "在应用「{}」中对{}执行{}。界面已变化时会拒绝。此批准 5 分钟后失效",
        request.bundle_id, element, what
    )
}

// An iOS update may move the same app data between container UUIDs. Only
// rebind the managed Pods folder, never a user-selected or redirected path.
#[cfg(any(target_os = "ios", test))]
fn relocated_ios_pods(old: &Path, new: &Path) -> bool {
    fn container(path: &Path) -> Option<&Path> {
        let suffix = Path::new("Library/Application Support/cet/core/pods");
        // Parse the original iOS path, even on a Windows test host.
        if !path.as_os_str().as_encoded_bytes().starts_with(b"/") || !path.ends_with(suffix) {
            return None;
        }
        let base = path.ancestors().nth(suffix.components().count())?;
        let id = base.file_name()?.to_str()?;
        if id.len() != 36
            || !id.bytes().enumerate().all(|(i, c)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    c == b'-'
                } else {
                    c.is_ascii_hexdigit()
                }
            })
        {
            return None;
        }
        base.parent().filter(|p| p.ends_with("Application"))
    }
    container(old).is_some_and(|base| Some(base) == container(new))
}

#[cfg(test)]
#[test]
fn only_relocate_managed_ios_pods() {
    let old = Path::new(
        "/Data/Application/00000000-1111-2222-3333-444444444444/Library/Application Support/cet/core/pods",
    );
    let next = Path::new(
        "/Data/Application/FFFFFFFF-1111-2222-3333-444444444444/Library/Application Support/cet/core/pods",
    );
    assert!(relocated_ios_pods(old, next));
    assert!(!relocated_ios_pods(old, &next.join("custom")));
    assert!(!relocated_ios_pods(old, Path::new("/tmp/pods")));
    assert!(!relocated_ios_pods(
        old,
        Path::new(
            "/other/Application/FFFFFFFF-1111-2222-3333-444444444444/Library/Application Support/cet/core/pods"
        )
    ));
}

impl LocalRuntime {
    pub fn open(root: &Path, pod_root: Option<&Path>, tick_ms: u64) -> Result<Self> {
        ensure!(
            root.components().count() > 1,
            "use a dedicated data directory"
        );
        if root.exists() {
            ensure!(
                root.read_dir()?.next().is_none() || root.join("runtime.lock").is_file(),
                "data_dir must be empty or an existing CET runtime directory"
            );
        }
        private_dir(root)?;
        // 在启动路径（不持核心锁）上预热能力探测：它含一次性受控进程与权限查询，
        // 高负载时可达秒级，第一条 `Query::Info` 不该为此把其他请求挡在锁外。
        let _ = info();
        let store = Store::open(root)?;
        let owner = credential(root, "owner.token")?;
        let usage_ledger = UsageLedger::new(usage::decode_key(&credential(root, "mesh.key")?)?);
        let mut audit = store.load_audit()?;
        let old = store.load::<State>()?;
        let configured = pod_root
            .map(Path::to_path_buf)
            .unwrap_or_else(|| root.join("pods"));
        #[cfg(target_os = "ios")]
        let old = if pod_root.is_none()
            && let Some(mut state) = old
        {
            let target = fs::canonicalize(&configured)?;
            if target == fs::canonicalize(root)?.join("pods")
                && relocated_ios_pods(&state.pod_root, &target)
            {
                state.pod_root = target;
            }
            Some(state)
        } else {
            old
        };
        if let Some(old) = &old {
            ensure!(
                fs::canonicalize(&configured)? == old.pod_root,
                "pod_root differs from persisted configuration"
            );
        }
        if pod_root.is_some() {
            let absolute = std::path::absolute(&configured)?;
            let mut ancestor = absolute.as_path();
            let mut tail = Vec::new();
            while !ancestor.exists() {
                tail.push(ancestor.file_name().context("invalid pod root")?.to_owned());
                ancestor = ancestor.parent().context("invalid pod root")?;
            }
            let mut resolved = fs::canonicalize(ancestor)?;
            for part in tail.into_iter().rev() {
                resolved.push(part);
            }
            let check = crate::check_location(&resolved.to_string_lossy());
            ensure!(check.ok, "unsafe pod root: {}", check.failure_summary());
        }
        // Custom locations must be empty on first use. Existing contents are never shared implicitly.
        if old.is_none() && configured.exists() {
            ensure!(
                configured.read_dir()?.next().is_none(),
                "new Pod root must be empty"
            );
        }
        private_dir(&configured)?;
        let configured = fs::canonicalize(configured)?;
        let mut state = old.unwrap_or(State {
            node_id: format!("local-{}", &cet_auth::secret()?[..12]),
            owner_digest: cet_auth::digest(&owner),
            sharing: true,
            pods: vec![],
            tasks: vec![],
            grants: vec![],
            permissions: BTreeMap::new(),
            invitations: vec![],
            uploads: vec![],
            capsules: vec![],
            pending: vec![],
            receipts: VecDeque::new(),
            supervisor: Supervisor::default(),
            cluster_plans: vec![],
            usage_receipts: VecDeque::new(),
            alerts: Vec::new(),
            pod_root: configured.clone(),
        });
        ensure!(
            state.owner_digest == cet_auth::digest(&owner),
            "owner token does not match database"
        );
        ensure!(
            state.pod_root == configured,
            "pod_root differs from persisted configuration"
        );
        state.supervisor.recover_interrupted();
        // Never automatically replay uncertain work after a crash.
        for task in &mut state.tasks {
            if task.job.state.is_active() {
                task.job.state = JobState::Failed;
                task.output = Some(json!({"error":"interrupted_by_restart"}));
            }
        }
        for pod in &mut state.pods {
            if pod.state == PodState::Busy {
                pod.state = PodState::Ready;
            }
        }
        state
            .pending
            .retain(|p| p.approval.expires_at_ms > now_ms());
        let staging = Staging::open(&configured)?;
        transfers::recover(&mut state, &staging)?;
        let record = audit
            .append(now_ms(), "runtime", "startup", "l0", "ok", json!({}))
            .clone();
        let mut store = store;
        store.commit(&state, &record)?;
        let mut metrics = Collector::default();
        metrics.sample(now_ms());
        let pty = cet_pty::PtyHost::new(cet_pty::HostConfig::default()).ok();
        let models = ModelRepository::new(cet_model::ModelStore::open(root.join("models"))?);
        let topology = local_topology(&state.node_id);
        let peer_adapter = Arc::new(RwLock::new(unavailable_peer()));
        let (cluster_jobs, cluster_rx) = mpsc::channel();
        let fabric_grants = Arc::new(cet_fabric::grant::GrantTable::new());
        let stage_runtime = StageRuntime::new(models.store().clone(), fabric_grants.clone());
        let inner = Arc::new(Mutex::new(Inner {
            state,
            store,
            audit,
            metrics,
            events: VecDeque::new(),
            fault: None,
            executing: None,
            staging,
            pty,
            terminal_owners: BTreeMap::new(),
            remote_views: BTreeMap::new(),
            models,
            topology,
            peer_adapter: peer_adapter.clone(),
            cluster_drainer: Arc::new(RwLock::new(None)),
            cluster_jobs,
            cluster_models: HashMap::new(),
            fabric_grants,
            stage_runtime,
            cluster_clock: Arc::new(now_ms),
            gateway_endpoints: Vec::new(),
            usage_ledger,
            pod_metrics: BTreeMap::new(),
            alert_runtime: BTreeMap::new(),
        }));
        ClusterWorker::spawn(Arc::downgrade(&inner), cluster_rx, peer_adapter)?;
        let (stop, worker) = if tick_ms > 0 {
            let (tx, rx) = mpsc::channel();
            let shared = inner.clone();
            let handle = thread::Builder::new()
                .name("cet-runtime".into())
                .spawn(move || {
                    while matches!(
                        rx.recv_timeout(Duration::from_millis(tick_ms.clamp(250, 60000))),
                        Err(mpsc::RecvTimeoutError::Timeout)
                    ) {
                        tick_inner(&shared);
                    }
                })?;
            (Some(tx), Some(handle))
        } else {
            (None, None)
        };
        Ok(Self {
            _probe_cache: cet_hw::start_scoped_probe(root.to_path_buf()),
            inner,
            stop,
            worker,
        })
    }
    pub fn handle(&self, request: ApiRequest, remote: bool) -> ApiResponse {
        self.handle_transport(request, remote, None)
    }
    /// Only call with the identity authenticated by the QUIC connection.
    pub fn handle_from_peer(&self, request: ApiRequest, peer_id: &str) -> ApiResponse {
        self.handle_transport(request, true, Some(peer_id))
    }
    /// Stop incoming interactive sessions without recalling Pods or local work.
    pub fn end_remote_sessions(&self) -> Result<()> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        inner.close_terminals_where(|owner| owner != "owner");
        inner.close_remote_views_where(|owner| owner != "owner");
        inner
            .state
            .pending
            .retain(|pending| pending.approval.who == "owner");
        inner.save(
            "owner",
            "remote_host.stop",
            "ok",
            json!({"peer_sessions_ended":true}),
        )
    }
    fn transport_caller(
        inner: &Inner,
        token: &str,
        remote: bool,
        peer_id: Option<&str>,
    ) -> std::result::Result<Caller, CmdResult> {
        let Some(caller) = cet_auth::authenticate(
            token,
            &inner.state.owner_digest,
            &inner.state.grants,
            now_ms(),
        ) else {
            return Err(CmdResult::err(
                "unauthorized",
                "invalid, expired or revoked credential",
            ));
        };
        if remote && caller.is_owner() {
            return Err(CmdResult::err(
                "forbidden",
                "owner credentials are local-only; use a scoped token",
            ));
        }
        if remote
            && inner.state.grants.iter().any(|grant| {
                grant.id == caller.id()
                    && grant.peer_id.as_deref().is_some_and(|p| Some(p) != peer_id)
            })
        {
            return Err(CmdResult::err(
                "forbidden",
                "credential is bound to a different device key",
            ));
        }
        Ok(caller)
    }
    /// Run a slow, read-only query without holding the runtime lock. The caller is resolved and
    /// authorised while the lock is held, exactly as `Inner::handle` does for any query, and the
    /// lock is released before `work` runs.
    fn query_off_lock(
        &self,
        resolve_caller: impl Fn(&Inner) -> std::result::Result<Caller, CmdResult>,
        query: &Query,
        work: impl FnOnce() -> Result<Value>,
    ) -> CmdResult {
        let authorize = |inner: &mut Inner| -> std::result::Result<Caller, CmdResult> {
            if let Some(result) = inner.prepare_action() {
                return Err(result);
            }
            let caller = resolve_caller(inner)?;
            if !caller.allows_query(query, None) || !inner.permits_query(&caller, query) {
                return Err(CmdResult::err(
                    "forbidden",
                    "query is outside credential scope",
                ));
            }
            if !inner.remote_view_query_in_scope(&caller, query) {
                return Err(CmdResult::err(
                    "forbidden",
                    "remote view session is outside credential scope",
                ));
            }
            if !caller.is_owner() && !inner.state.sharing {
                return Err(CmdResult::err("recalled", "sharing is disabled"));
            }
            Ok(caller)
        };
        {
            let mut inner = match self.inner.lock() {
                Ok(inner) => inner,
                Err(_) => return CmdResult::err("unavailable", "runtime lock poisoned"),
            };
            if let Err(result) = authorize(&mut inner) {
                return result;
            }
        }
        let result = work();
        // A recording can outlive a closed session, recalled share, expired
        // token or OS permission. Never release bytes under an old decision.
        {
            let mut inner = match self.inner.lock() {
                Ok(inner) => inner,
                Err(_) => return CmdResult::err("unavailable", "runtime lock poisoned"),
            };
            if let Err(result) = authorize(&mut inner) {
                return result;
            }
            if let Query::RemoteViewAudio { request } = query
                && let Some(session) = inner.remote_views.get_mut(&request.session_id)
            {
                session.last_used = Instant::now();
            }
        }
        match result {
            Ok(value) => CmdResult::ok_with(value),
            Err(error) => CmdResult::err("query_failed", error.to_string()),
        }
    }

    /// 在锁外截图并编码，只在递增序号时重新拿锁。
    fn remote_view_frame_off_lock(
        &self,
        request: &RemoteViewFrameRequest,
        caller: &Caller,
    ) -> CmdResult {
        if let Err(error) = request.validate() {
            return CmdResult::err("invalid_argument", error.to_string());
        }
        let support = cet_display::support();
        if !support.available {
            return CmdResult::err(
                "query_failed",
                format!("screen capture unavailable: {}", support.reason),
            );
        }
        let frame =
            match cet_display::capture_display(request.max_bytes as usize, request.display_id) {
                Ok(frame) => frame,
                Err(error) => return CmdResult::err("query_failed", format!("{error:#}")),
            };
        let sequence = match self.inner.lock() {
            Ok(mut inner) => {
                inner.refresh_remote_permissions();
                let active = caller.is_owner()
                    || inner.state.grants.iter().any(|grant| {
                        grant.id == caller.id() && !grant.revoked && grant.expires_at_ms > now_ms()
                    });
                if !active
                    || (!caller.is_owner() && !inner.state.sharing)
                    || !inner.remote_view_in_scope(caller, &request.session_id)
                {
                    return CmdResult::err(
                        "forbidden",
                        "remote view authorization changed during capture",
                    );
                }
                match inner.remote_views.get_mut(&request.session_id) {
                    Some(session) => {
                        session.sequence = session.sequence.saturating_add(1);
                        session.last_used = Instant::now();
                        session.sequence
                    }
                    None => {
                        return CmdResult::err("not_found", "remote view session not found");
                    }
                }
            }
            Err(_) => return CmdResult::err("unavailable", "runtime lock poisoned"),
        };
        use base64::Engine;
        CmdResult::ok_with(json!({
            "session_id": request.session_id,
            "sequence": sequence,
            "captured_at_ms": now_ms(),
            "display_id": request.display_id,
            "additional_displays": cet_display::extra_displays(),
            "width": frame.width,
            "height": frame.height,
            "driver": support.driver,
            "mime_type": frame.mime_type,
            "image_base64": base64::prelude::BASE64_STANDARD.encode(frame.image),
        }))
    }

    /// off-lock 路径用的静态版本：只做采集，不碰运行时状态。
    fn capture_audio(query: &Query) -> Result<Value> {
        let Query::RemoteViewAudio { request } = query else {
            anyhow::bail!("not an audio query");
        };
        request.validate().map_err(|error| anyhow::anyhow!(error))?;
        let support = cet_display::audio_support();
        ensure!(
            support.available,
            "audio capture unavailable: {}",
            support.reason
        );
        let clip = cet_display::capture_audio(request.seconds)?;
        use base64::Engine;
        Ok(json!({
            "session_id": request.session_id,
            "captured_at_ms": now_ms(),
            "sample_rate": clip.sample_rate,
            "channels": clip.channels,
            "seconds": clip.seconds,
            "frames": clip.frames(),
            "peak": clip.peak(),
            "driver": support.driver,
            "mime_type": "audio/pcm;bits=16;endian=little",
            "pcm_base64": base64::prelude::BASE64_STANDARD.encode(&clip.pcm),
        }))
    }

    fn read_app_logs(query: &Query) -> Result<Value> {
        let Query::AppLogs {
            bundle_id,
            minutes,
            limit,
            contains,
        } = query
        else {
            anyhow::bail!("not an app log query");
        };
        let options = cet_apps::LogOptions {
            minutes: *minutes,
            limit: *limit,
            contains: contains.clone(),
        };
        let logs = cet_apps::app_logs(bundle_id, &options)?;
        Ok(serde_json::to_value(logs)?)
    }

    fn handle_transport(
        &self,
        request: ApiRequest,
        remote: bool,
        peer_id: Option<&str>,
    ) -> ApiResponse {
        let id = request.id.clone();
        let deferred_command = matches!(
            &request.action,
            ApiAction::Command {
                command: Command::StagePrepare { .. }
                    | Command::StageLoad { .. }
                    | Command::StageWarm { .. }
                    | Command::StageStop { .. }
                    | Command::ClusterStop { .. }
            }
        );
        let result = if deferred_command {
            let prepared = match self.inner.lock() {
                Ok(mut inner) => {
                    if id.is_empty() || id.len() > 128 {
                        Err(CmdResult::err(
                            "invalid_argument",
                            "id must be 1..128 bytes",
                        ))
                    } else {
                        Self::transport_caller(&inner, &request.token, remote, peer_id).and_then(
                            |caller| {
                                let ApiAction::Command { command } = &request.action else {
                                    unreachable!()
                                };
                                let coordinator = match command {
                                    Command::StagePrepare { coordinator, .. }
                                    | Command::StageLoad { coordinator, .. }
                                    | Command::StageWarm { coordinator, .. }
                                    | Command::StageStop { coordinator, .. } => Some(coordinator),
                                    Command::ClusterStop { .. } => None,
                                    _ => unreachable!(),
                                };
                                if remote
                                    && coordinator.is_some_and(|coordinator| {
                                        peer_id != Some(coordinator.as_str())
                                    })
                                {
                                    let _ = inner.save(
                                        caller.id(),
                                        "authorization.denied",
                                        "denied",
                                        json!({}),
                                    );
                                    return Err(CmdResult::err(
                                        "forbidden",
                                        "stage coordinator differs from the authenticated peer",
                                    ));
                                }
                                if let Some(result) = inner.prepare_action() {
                                    return Err(result);
                                }
                                match inner.begin_command(&caller, command, Some(&id)) {
                                    Ok(begin) => Ok((caller, begin)),
                                    Err(result) => Err(result),
                                }
                            },
                        )
                    }
                }
                Err(_) => Err(CmdResult::err("unavailable", "runtime lock poisoned")),
            };
            match prepared {
                Err(result) => result,
                Ok((_, CommandBegin::Return(result))) => result,
                Ok((caller, CommandBegin::Execute(execution))) => {
                    let result = match if matches!(
                        &request.action,
                        ApiAction::Command {
                            command: Command::ClusterStop { .. }
                        }
                    ) {
                        self.execute_cluster_stop(request.action)
                    } else {
                        self.execute_cluster_worker(request.action)
                    } {
                        Ok(data) => CmdResult::ok_with(data),
                        Err(error) => CmdResult::err("operation_failed", format!("{error:#}")),
                    };
                    match self.inner.lock() {
                        Ok(mut inner) => inner.finish_command(&caller, execution, result),
                        Err(_) => CmdResult::err("unavailable", "runtime lock poisoned"),
                    }
                }
            }
        } else if let ApiAction::Query {
            query: query @ Query::RemoteViewFrame { .. },
        } = &request.action
        {
            // 截图要走外部命令链（macOS 上最多三次 sips），不能占着全局锁。
            if id.is_empty() || id.len() > 128 {
                CmdResult::err("invalid_argument", "id must be 1..128 bytes")
            } else {
                let Query::RemoteViewFrame { request: frame } = query else {
                    unreachable!()
                };
                let authorized = match self.inner.lock() {
                    Ok(mut inner) => {
                        if let Some(result) = inner.prepare_action() {
                            Err(result)
                        } else {
                            match Self::transport_caller(&inner, &request.token, remote, peer_id) {
                                Err(result) => Err(result),
                                Ok(caller)
                                    if !caller.allows_query(query, None)
                                        || !inner.permits_query(&caller, query)
                                        || !inner
                                            .remote_view_in_scope(&caller, &frame.session_id) =>
                                {
                                    Err(CmdResult::err(
                                        "forbidden",
                                        "remote view session is outside credential scope",
                                    ))
                                }
                                Ok(caller) if !caller.is_owner() && !inner.state.sharing => {
                                    Err(CmdResult::err("recalled", "sharing is disabled"))
                                }
                                Ok(caller) => Ok(caller),
                            }
                        }
                    }
                    Err(_) => Err(CmdResult::err("unavailable", "runtime lock poisoned")),
                };
                match authorized {
                    Err(result) => result,
                    Ok(caller) => self.remote_view_frame_off_lock(frame, &caller),
                }
            }
        } else if let ApiAction::Query {
            query: query @ Query::RemoteViewAudio { .. },
        } = &request.action
        {
            // 录音要 1..=30 秒，绝不能占着全局锁。
            if id.is_empty() || id.len() > 128 {
                CmdResult::err("invalid_argument", "id must be 1..128 bytes")
            } else {
                self.query_off_lock(
                    |inner| Self::transport_caller(inner, &request.token, remote, peer_id),
                    query,
                    || Self::capture_audio(query),
                )
            }
        } else if let ApiAction::Query {
            query: query @ Query::AppLogs { .. },
        } = &request.action
        {
            // Reading logs can take many seconds. It is authorised under the lock and then run
            // without it, so one slow `log show` does not stall every other request.
            if id.is_empty() || id.len() > 128 {
                CmdResult::err("invalid_argument", "id must be 1..128 bytes")
            } else {
                self.query_off_lock(
                    |inner| Self::transport_caller(inner, &request.token, remote, peer_id),
                    query,
                    || Self::read_app_logs(query),
                )
            }
        } else {
            match self.inner.lock() {
                Ok(mut inner) => {
                    if id.is_empty() || id.len() > 128 {
                        CmdResult::err("invalid_argument", "id must be 1..128 bytes")
                    } else {
                        match Self::transport_caller(&inner, &request.token, remote, peer_id) {
                            Ok(caller) => inner.handle(caller, request.action, Some(&id)),
                            Err(result) => result,
                        }
                    }
                }
                Err(_) => CmdResult::err("unavailable", "runtime lock poisoned"),
            }
        };
        ApiResponse { id, result }
    }
    pub fn tick(&self) {
        tick_inner(&self.inner)
    }
    fn execute_cluster_stop(&self, action: ApiAction) -> Result<Value> {
        let ApiAction::Command {
            command:
                Command::ClusterStop {
                    run_id,
                    drain_seconds,
                },
        } = action
        else {
            bail!("集群停止请求无效")
        };
        ensure!(drain_seconds <= 86_400, "排空时间超出上限");
        let run = run_id
            .parse::<cet_fabric::frame::RunId>()
            .map_err(|error| anyhow::anyhow!(error))?;
        let (drainer, peers) = {
            let inner = self
                .inner
                .lock()
                .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
            (
                inner
                    .cluster_drainer
                    .read()
                    .map_err(|_| anyhow::anyhow!("cluster drainer lock poisoned"))?
                    .clone(),
                inner
                    .peer_adapter
                    .read()
                    .map_err(|_| anyhow::anyhow!("peer adapter lock poisoned"))?
                    .clone(),
            )
        };
        self.supervisor_transition(run, RunState::Draining)?;
        if let Some(ref drainer) = drainer {
            drainer
                .scheduler()
                .drain(run, Duration::from_secs(u64::from(drain_seconds)))
                .map_err(|error| anyhow::anyhow!(error.to_string()))?;
        }
        let stop_error = peers.stop(run).err();
        if let Some(drainer) = drainer {
            drainer.unpublish_run(run);
        }
        self.supervisor_transition(run, RunState::Stopped)?;
        if let Some(error) = stop_error {
            return Err(error.context("部分远端阶段停止失败"));
        }
        Ok(json!({"run_id":run_id,"state":"stopped","drain_seconds":drain_seconds}))
    }
    fn execute_cluster_worker(&self, action: ApiAction) -> Result<Value> {
        let is_stage = matches!(
            &action,
            ApiAction::Command {
                command: Command::StagePrepare { .. }
                    | Command::StageLoad { .. }
                    | Command::StageWarm { .. }
                    | Command::StageStop { .. }
            }
        );
        if !is_stage {
            return self
                .inner
                .lock()
                .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?
                .cluster_worker(action);
        }
        let (stage_runtime, peers) = {
            let inner = self
                .inner
                .lock()
                .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
            (
                inner.stage_runtime.clone(),
                inner
                    .peer_adapter
                    .read()
                    .expect("peer lock poisoned")
                    .clone(),
            )
        };
        let ApiAction::Command { command } = action else {
            bail!("集群 worker 请求无效")
        };
        let parse = |run_id: &str, stage: u32, coordinator: &str| -> Result<_> {
            Ok((
                run_id
                    .parse::<cet_fabric::frame::RunId>()
                    .map_err(|error| anyhow::anyhow!(error))?,
                u16::try_from(stage).context("阶段索引超出范围")?,
                coordinator.parse().context("协调者 endpoint 无效")?,
            ))
        };
        match command {
            Command::StagePrepare {
                run_id,
                stage,
                coordinator,
            } => {
                let (run, stage, coordinator) = parse(&run_id, stage, &coordinator)?;
                serde_json::to_value(stage_runtime.prepare_registered(
                    run,
                    stage,
                    coordinator,
                    move |source, model, shard, offset, limit| {
                        peers.fetch(source, model, shard, offset, limit)
                    },
                )?)
                .context("阶段准备结果无效")
            }
            Command::StageLoad {
                run_id,
                stage,
                coordinator,
            } => {
                let (run, stage, coordinator) = parse(&run_id, stage, &coordinator)?;
                serde_json::to_value(stage_runtime.load_registered(run, stage, coordinator)?)
                    .context("阶段加载结果无效")
            }
            Command::StageWarm {
                run_id,
                stage,
                coordinator,
            } => {
                let (run, stage, coordinator) = parse(&run_id, stage, &coordinator)?;
                stage_runtime.warm(run, stage, coordinator)?;
                Ok(json!({"status":"warm"}))
            }
            Command::StageStop {
                run_id,
                stage,
                coordinator,
            } => {
                let (run, stage, coordinator) = parse(&run_id, stage, &coordinator)?;
                stage_runtime.stop(run, stage, coordinator)?;
                Ok(json!({"status":"stopped"}))
            }
            _ => bail!("集群 worker 命令无效"),
        }
    }
    pub(crate) fn handle_cluster_worker(&self, id: String, action: ApiAction) -> ApiResponse {
        let result = match self.execute_cluster_worker(action) {
            Ok(data) => CmdResult::ok_with(data),
            Err(error) => CmdResult::err("cluster_worker", format!("{error:#}")),
        };
        ApiResponse { id, result }
    }
    pub fn supervisor_begin(&self, plan: cet_plan::plan::Plan) -> Result<cet_fabric::frame::RunId> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        let run = inner.state.supervisor.begin(plan)?;
        inner.save(
            "owner",
            "cluster_supervisor_begin",
            "ok",
            json!({"run_id": run.to_string()}),
        )?;
        Ok(run)
    }
    pub fn supervisor_transition(
        &self,
        run: cet_fabric::frame::RunId,
        state: RunState,
    ) -> Result<()> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        inner.state.supervisor.transition(run, state)?;
        if state != RunState::Serving {
            inner.remove_gateway_endpoints(run);
        }
        inner.save(
            "owner",
            "cluster_supervisor_transition",
            "ok",
            json!({"run_id": run.to_string(), "state": state}),
        )
    }
    pub fn supervisor_record_stage_failure(
        &self,
        run: cet_fabric::frame::RunId,
        device: &str,
        failure: StageFailure,
        at_ms: i64,
    ) -> Result<()> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        inner
            .state
            .supervisor
            .record_stage_failure(run, device, failure, at_ms)?;
        inner.remove_gateway_endpoints(run);
        inner.save(
            "owner",
            "cluster_stage_failure",
            "ok",
            json!({"run_id": run.to_string(), "device": device, "kind": failure}),
        )
    }
    pub fn supervisor_replan(
        &self,
        run: cet_fabric::frame::RunId,
        input: ReplanInput,
        at_ms: i64,
    ) -> Result<ReplanOutcome> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        let outcome = inner.state.supervisor.replan(run, input, at_ms)?;
        inner.remove_gateway_endpoints(run);
        inner.save(
            "owner",
            "cluster_supervisor_replan",
            "ok",
            json!({"run_id": run.to_string(), "replanned": matches!(outcome, ReplanOutcome::Replanned { .. })}),
        )?;
        Ok(outcome)
    }
    pub fn cluster_job(&self, run: cet_fabric::frame::RunId) -> Option<ClusterJob> {
        self.inner.lock().ok()?.cluster_models.get(&run).cloned()
    }
    pub fn replan_cluster(
        &self,
        run: cet_fabric::frame::RunId,
        model_id: &str,
        sensitivity: &str,
    ) -> Result<ReplanOutcome> {
        self.inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?
            .cluster_replan(run, model_id, sensitivity)
    }
    pub fn observe_pipeline_warm(
        &self,
        run: cet_fabric::frame::RunId,
        output: &cet_gateway::PipelineOutput,
    ) -> Result<()> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        let stages = inner
            .state
            .supervisor
            .run(&run)
            .context("集群 run 不存在")?
            .plan
            .replicas[0]
            .clone();
        let topology = if stages.len() > 1 {
            Some(inner.topology.topology()?)
        } else {
            None
        };
        let predicted_hops = stages
            .windows(2)
            .map(|pair| {
                topology
                    .as_ref()
                    .and_then(|topology| {
                        topology.links.iter().find(|link| {
                            (link.a == pair[0].device && link.b == pair[1].device)
                                || (link.a == pair[1].device && link.b == pair[0].device)
                        })
                    })
                    .map_or(1.0, |link| link.rtt_ms)
            })
            .collect::<Vec<_>>();
        inner
            .state
            .supervisor
            .observe_warm(run, output, &predicted_hops)
    }
    pub fn cluster_calibration(&self) -> cet_plan::calibrate::Calibration {
        self.inner
            .lock()
            .map(|inner| inner.state.supervisor.calibration.clone())
            .unwrap_or_default()
    }
    pub fn stop_cluster_stages(&self, run: cet_fabric::frame::RunId) -> Result<()> {
        let adapter = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?
            .peer_adapter
            .read()
            .map_err(|_| anyhow::anyhow!("peer adapter lock poisoned"))?
            .clone();
        adapter.stop(run)
    }
    pub fn supervisor_drain(&self, run: cet_fabric::frame::RunId) -> Result<()> {
        self.supervisor_transition(run, RunState::Draining)
    }
    pub fn supervisor_snapshot(&self) -> Supervisor {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .state
            .supervisor
            .clone()
    }
    pub fn publish_gateway_endpoint(
        &self,
        run: cet_fabric::frame::RunId,
        endpoint: Endpoint,
    ) -> Result<()> {
        let address = endpoint
            .url
            .strip_prefix("http://")
            .and_then(|address| address.parse::<std::net::SocketAddr>().ok())
            .context("gateway endpoint must be an explicit loopback HTTP socket")?;
        ensure!(
            address.ip().is_loopback(),
            "gateway endpoint must be loopback"
        );
        ensure!(
            !endpoint.model.is_empty()
                && endpoint.load_pct.is_finite()
                && (0.0..=100.0).contains(&endpoint.load_pct)
                && endpoint.tokens_per_sec.is_finite()
                && endpoint.tokens_per_sec >= 0.0,
            "invalid gateway endpoint metadata"
        );
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        ensure!(
            inner
                .state
                .supervisor
                .run(&run)
                .context("unknown gateway run")?
                .state
                == RunState::Serving,
            "gateway endpoint requires a Serving run"
        );
        inner.remove_gateway_endpoints(run);
        inner.gateway_endpoints.push((run, endpoint));
        Ok(())
    }
    pub fn remove_gateway_endpoint(&self, run: cet_fabric::frame::RunId) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.remove_gateway_endpoints(run);
        }
    }
    pub fn model_store(&self) -> cet_model::ModelStore {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .models
            .store()
            .clone()
    }
    pub fn stage_runtime(&self) -> StageRuntime {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .stage_runtime
            .clone()
    }
    pub fn fabric_grants(&self) -> Arc<cet_fabric::grant::GrantTable> {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .fabric_grants
            .clone()
    }
    pub fn set_cluster_topology_provider(&self, provider: Arc<dyn ClusterTopologyProvider>) {
        self.inner.lock().expect("runtime lock poisoned").topology = provider;
    }
    /// Same planner-facing payload as `Query::ClusterDeviceProfile`, for the
    /// local half of a merged topology.
    pub fn cluster_device_profile(&self) -> Result<Value> {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .cluster_device_profile()
    }
    pub fn set_cluster_clock(&self, clock: Arc<dyn Fn() -> i64 + Send + Sync>) {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .cluster_clock = clock;
    }
    pub fn node_id(&self) -> String {
        self.inner
            .lock()
            .expect("runtime lock poisoned")
            .state
            .node_id
            .clone()
    }
    pub fn set_peer_adapter(&self, adapter: Arc<dyn PeerAdapter>) {
        let peer_adapter = self
            .inner
            .lock()
            .expect("runtime lock poisoned")
            .peer_adapter
            .clone();
        *peer_adapter.write().expect("peer adapter lock poisoned") = adapter;
    }
    pub fn set_cluster_drainer(&self, drainer: cet_gateway::HttpGateway) {
        let slot = self
            .inner
            .lock()
            .expect("runtime lock poisoned")
            .cluster_drainer
            .clone();
        *slot.write().expect("cluster drainer lock poisoned") = Some(drainer);
    }
    pub fn issue_usage(&self, caller_id: &str, request: UsageRequest) -> Result<UsageReceipt> {
        ensure!(!caller_id.is_empty(), "用量收据 caller 不能为空");
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))?;
        inner.issue_usage(caller_id, request)
    }
    pub fn credential(root: &Path, name: &str) -> Result<String> {
        credential(root, name)
    }
}
impl cet_gateway::GatewayAuthenticator for LocalRuntime {
    fn authenticate(&self, credential: &str) -> cet_gateway::Result<cet_gateway::GatewayIdentity> {
        let inner = self
            .inner
            .lock()
            .map_err(|_| cet_gateway::GatewayError::Internal("runtime lock poisoned".into()))?;
        let caller = cet_auth::authenticate(
            credential,
            &inner.state.owner_digest,
            &inner.state.grants,
            now_ms(),
        );
        let Caller::Cluster { id, scope, .. } =
            caller.ok_or(cet_gateway::GatewayError::Unauthorized)?
        else {
            return Err(cet_gateway::GatewayError::Unauthorized);
        };
        if !scope.may_generate {
            return Err(cet_gateway::GatewayError::Unauthorized);
        }
        Ok(cet_gateway::GatewayIdentity {
            caller_id: id,
            models: scope.models,
            rate: scope.max_requests_per_minute,
            sensitivity: scope.max_sensitivity,
        })
    }
}

impl cet_gateway::UsageObserver for LocalRuntime {
    fn record_usage(&self, usage: cet_gateway::UsageMetadata) -> cet_gateway::Result<()> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| cet_gateway::GatewayError::Internal("runtime lock poisoned".into()))?;
        let run = inner
            .state
            .supervisor
            .run(&usage.run)
            .cloned()
            .ok_or_else(|| cet_gateway::GatewayError::Internal("用量收据 run 不存在".into()))?;
        let stages = run.plan.replicas.first().map_or(&[][..], Vec::as_slice);
        if stages.is_empty() && !usage.stage_ms.is_empty() {
            return Err(cet_gateway::GatewayError::Internal(
                "用量收据缺少阶段计划".into(),
            ));
        }
        let mut totals = vec![0u64; stages.len()];
        let stage_count = totals.len();
        for (index, milliseconds) in usage.stage_ms.iter().enumerate() {
            let total = totals.get_mut(index % stage_count).ok_or_else(|| {
                cet_gateway::GatewayError::Internal("用量收据阶段索引无效".into())
            })?;
            *total = total.checked_add(*milliseconds).ok_or_else(|| {
                cet_gateway::GatewayError::Internal("用量收据阶段耗时溢出".into())
            })?;
        }
        let devices = stages
            .iter()
            .zip(totals)
            .enumerate()
            .map(|(index, (stage, compute_ms))| {
                DeviceUsage::new(&stage.device, index as u16, compute_ms)
            })
            .collect();
        inner
            .issue_usage(
                &usage.tenant_id,
                UsageRequest {
                    request_id: usage.request_id,
                    run_id: usage.run.to_string(),
                    model_id: usage.model_id,
                    input_tokens: usage.input_tokens,
                    output_tokens: usage.output_tokens,
                    devices,
                    issued_at_ms: now_ms(),
                },
            )
            .map_err(|error| cet_gateway::GatewayError::Internal(error.to_string()))
            .map(|_| ())
    }
}

impl Drop for LocalRuntime {
    fn drop(&mut self) {
        if let Ok(mut inner) = self.inner.lock() {
            let _ = inner.stage_runtime.shutdown_all();
            inner.fabric_grants.revoke_all();
            for task in &mut inner.state.tasks {
                if task.job.state == JobState::Running {
                    task.job.state = JobState::Cancelled;
                }
            }
            if inner.remote_views.values().any(|v| v.input_events > 0) {
                let _ = cet_input::release_all();
            }
        }
        if let Some(tx) = self.stop.take() {
            let _ = tx.send(());
        }
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}
/// 缓存沙箱等昂贵的静态探测；系统授权与异步硬件探测结果按当前状态刷新。
fn info() -> CoreInfo {
    static INFO: std::sync::OnceLock<CoreInfo> = std::sync::OnceLock::new();
    #[allow(unused_mut)]
    let mut info = INFO.get_or_init(probe_info).clone();
    info.capabilities.gpu = cet_hw::gpu_available();
    #[cfg(any(target_os = "android", target_os = "macos"))]
    {
        info.capabilities.screen_capture = cet_display::support().available;
        info.capabilities.input_injection = cet_input::support().available;
        info.capabilities.audio_capture = cet_display::audio_support().available;
        info.capabilities.background_host = true;
        let state = |available| if available { "可用" } else { "未就绪" };
        info.note = Some(format!(
            "真实本机 · 屏幕{} · 控制{} · 系统声音{} · 远端逐次授权",
            state(info.capabilities.screen_capture),
            state(info.capabilities.input_injection),
            state(info.capabilities.audio_capture)
        ));
    }
    info
}

fn probe_info() -> CoreInfo {
    let display = cet_display::support();
    let input = cet_input::support();
    let audio = cet_display::audio_support();
    let tiers = cet_sandbox::isolation_tiers();
    let gpu = cet_hw::gpu_available();
    let pty = cet_pty::PtyHost::is_supported();
    let semantic = cet_apps::semantic_control_supported();
    CoreInfo {
        mode: "local".into(),
        name: "CET local runtime".into(),
        version: env!("CARGO_PKG_VERSION").into(),
        protocol_version: PROTOCOL_VERSION,
        abi_version: ABI_VERSION,
        backend: "rust".into(),
        platform: std::env::consts::OS.into(),
        capabilities: Capabilities {
            screen_capture: display.available,
            input_injection: input.available,
            audio_capture: audio.available,
            isolation_tiers: tiers,
            gpu,
            pty,
            clipboard: false,
            remote_desktop: false,
            semantic_control: semantic,
            background_host: false,
        },
        note: Some(format!(
            "真实本机 · T0 文件 · T1 WASM · T2 {} · 屏幕帧 {} · 输入注入 {} · T3 不可用",
            cet_sandbox::native_support().reason,
            display.reason,
            input.reason
        )),
    }
}
impl Core for LocalRuntime {
    fn info(&self) -> CoreInfo {
        // The hardware probe starts in the background so opening the runtime is
        // not blocked by GPU/benchmark commands. `probe_info` may therefore run
        // before the profile exists; re-read the GPU result here so a GPU found
        // a moment later is not hidden from the UI for the whole process.
        let mut info = info();
        info.capabilities.gpu = cet_hw::gpu_available();

        info
    }
    fn snapshot(&self) -> Snapshot {
        self.inner.lock().expect("runtime lock poisoned").snapshot()
    }
    fn dispatch(&self, command: Command) -> CmdResult {
        let deferred = matches!(
            &command,
            Command::StagePrepare { .. }
                | Command::StageLoad { .. }
                | Command::StageWarm { .. }
                | Command::StageStop { .. }
                | Command::ClusterStop { .. }
        );
        if !deferred {
            return match self.inner.lock() {
                Ok(mut i) => i.handle(Caller::Owner, ApiAction::Command { command }, None),
                Err(_) => CmdResult::err("unavailable", "runtime lock poisoned"),
            };
        }
        let caller = Caller::Owner;
        let execution = match self.inner.lock() {
            Ok(mut inner) => {
                if let Some(result) = inner.prepare_action() {
                    return result;
                }
                match inner.begin_command(&caller, &command, None) {
                    Ok(CommandBegin::Execute(execution)) => execution,
                    Ok(CommandBegin::Return(result)) => return result,
                    Err(result) => return result,
                }
            }
            Err(_) => return CmdResult::err("unavailable", "runtime lock poisoned"),
        };
        let stop = matches!(&command, Command::ClusterStop { .. });
        let action = ApiAction::Command { command };
        let result = match if stop {
            self.execute_cluster_stop(action)
        } else {
            self.execute_cluster_worker(action)
        } {
            Ok(data) => CmdResult::ok_with(data),
            Err(error) => CmdResult::err("operation_failed", format!("{error:#}")),
        };
        match self.inner.lock() {
            Ok(mut inner) => inner.finish_command(&caller, execution, result),
            Err(_) => CmdResult::err("unavailable", "runtime lock poisoned"),
        }
    }
    fn query(&self, query: Query) -> CmdResult {
        if let Query::RemoteViewFrame { request } = &query {
            {
                let mut inner = match self.inner.lock() {
                    Ok(inner) => inner,
                    Err(_) => return CmdResult::err("unavailable", "runtime lock poisoned"),
                };
                if let Some(result) = inner.prepare_action() {
                    return result;
                }
                if !inner.remote_view_in_scope(&Caller::Owner, &request.session_id) {
                    return CmdResult::err(
                        "forbidden",
                        "remote view session is outside credential scope",
                    );
                }
            }
            return self.remote_view_frame_off_lock(request, &Caller::Owner);
        }
        if matches!(query, Query::AppLogs { .. } | Query::RemoteViewAudio { .. }) {
            return self.query_off_lock(
                |_| Ok(Caller::Owner),
                &query,
                || match &query {
                    Query::RemoteViewAudio { .. } => Self::capture_audio(&query),
                    _ => Self::read_app_logs(&query),
                },
            );
        }
        match self.inner.lock() {
            Ok(mut i) => i.handle(Caller::Owner, ApiAction::Query { query }, None),
            Err(_) => CmdResult::err("unavailable", "runtime lock poisoned"),
        }
    }
    fn poll_events(&self) -> Vec<CoreEvent> {
        self.inner
            .lock()
            .map(|mut i| i.events.drain(..).collect())
            .unwrap_or_default()
    }
}
impl Inner {
    fn snapshot(&self) -> Snapshot {
        let mut node = self.metrics.node(&self.state.node_id);
        node.isolation_tiers = cet_sandbox::isolation_tiers();
        node.pods = self.state.pods.clone();
        for pod in &mut node.pods {
            if let Some(m) = self.pod_metrics.get(&pod.id) {
                pod.measured = true;
                pod.cpu_pct = m.cpu_pct;
                pod.mem_gb = m.mem_gb;
                pod.gpu_mem_gb = m.gpu_mem_gb;
            }
            pod.tenants = self
                .state
                .grants
                .iter()
                .filter(|g| {
                    !g.revoked && g.expires_at_ms > now_ms() && g.pod_id.as_deref() == Some(&pod.id)
                })
                .map(|g| Tenant {
                    name: g.name.clone(),
                    permissions: g
                        .cluster
                        .is_none()
                        .then(|| self.permissions(&g.id, &pod.id)),
                    capsule: self.is_capsule(&pod.id),
                    role: if g.cluster.is_some() {
                        "cluster"
                    } else if self.permissions(&g.id, &pod.id) == TenantPermissions::read_only() {
                        "只读"
                    } else if self.state.permissions.contains_key(&g.id) || self.is_capsule(&pod.id)
                    {
                        "自定义权限"
                    } else {
                        "pod operator"
                    }
                    .into(),
                    expires_s: Some(((g.expires_at_ms - now_ms()).max(0) / 1000) as u64),
                    last_active_s: None,
                    token_fingerprint: Some(g.id.clone()),
                })
                .collect();
        }
        Snapshot {
            protocol_version: PROTOCOL_VERSION,
            generated_at_ms: now_ms(),
            sharing_enabled: self.state.sharing,
            nodes: vec![node],
            jobs: self.state.tasks.iter().map(|t| t.job.clone()).collect(),
            approvals: self
                .state
                .pending
                .iter()
                .filter(|p| p.approval.expires_at_ms > now_ms())
                .map(|p| p.approval.clone())
                .collect(),
            events: self
                .audit
                .records()
                .iter()
                .rev()
                .take(100)
                .map(|r| Event {
                    time_ms: r.at_ms,
                    kind: classify_event(&r.operation, &r.outcome),
                    title: format!("{} · {}", r.operation, r.outcome),
                    subtitle: Some(r.actor.clone()),
                    severity: match r.outcome.as_str() {
                        "ok" => Severity::Info,
                        "denied" => Severity::Serious,
                        "error" => Severity::Warning,
                        _ => Severity::Info,
                    },
                    risk: risk_of(&r.risk),
                    node_id: Some(self.state.node_id.clone()),
                })
                .collect(),
            endpoints: self
                .gateway_endpoints
                .iter()
                .map(|(_, endpoint)| endpoint.clone())
                .collect(),
        }
    }
    fn remove_gateway_endpoints(&mut self, run: cet_fabric::frame::RunId) {
        self.gateway_endpoints.retain(|(owner, _)| *owner != run);
    }

    fn issue_usage(&mut self, caller_id: &str, request: UsageRequest) -> Result<UsageReceipt> {
        ensure!(
            !self.state.usage_receipts.iter().any(|owned| {
                owned.receipt.request_id == request.request_id
                    && owned.receipt.run_id == request.run_id
            }),
            "该请求已经存在终态用量收据"
        );
        let receipt = self.usage_ledger.issue(request)?;
        receipt.verify(&self.usage_ledger.public_key())?;
        if self.state.usage_receipts.len() == 1024 {
            self.state.usage_receipts.pop_front();
        }
        self.state.usage_receipts.push_back(OwnedUsageReceipt {
            caller_id: caller_id.into(),
            receipt: receipt.clone(),
        });
        self.save(
            caller_id,
            "usage_receipt",
            "ok",
            json!({
                "receipt_id": receipt.receipt_id,
                "request_id": receipt.request_id,
                "run_id": receipt.run_id,
                "model_id": receipt.model_id,
                "input_tokens": receipt.input_tokens,
                "output_tokens": receipt.output_tokens,
            }),
        )?;
        Ok(receipt)
    }

    fn usage_receipt(&self, caller: &Caller, request_id: &str) -> Result<Value> {
        let owned = self
            .state
            .usage_receipts
            .iter()
            .rev()
            .find(|owned| {
                owned.receipt.request_id == request_id
                    && (caller.is_owner() || owned.caller_id == caller.id())
            })
            .context("用量收据不存在")?;
        Ok(serde_json::to_value(&owned.receipt)?)
    }

    fn save(&mut self, actor: &str, operation: &str, outcome: &str, details: Value) -> Result<()> {
        let risk = match operation {
            "set_tenant_permissions" | "authorization.permissions" => "l2",
            "create_pod" | "resize_pod" | "submit_native_job" | "terminal_open" | "app_launch"
            | "app_ui_act" => "l3",
            "destroy_pod"
            | "approve"
            | "reject"
            | "issue_token"
            | "revoke_token"
            | "revoke_tenant"
            | "create_pair_invite"
            | "revoke_pair_invite"
            | "pairing.redeem"
            | "remote_view_open"
            | "remote_input_enable"
            | "create_capsule" => "l4",
            "recall_all" | "resume_sharing" | "alert_set" | "alert_remove" => "l2",
            "write_file"
            | "create_directory"
            | "delete_file"
            | "rename_file"
            | "submit_job"
            | "cancel_job"
            | "set_pod_paused"
            | "begin_upload"
            | "write_upload_chunk"
            | "write_upload_chunks"
            | "complete_upload"
            | "abort_upload"
            | "terminal_write"
            | "terminal_resize"
            | "terminal_close"
            | "remote_view_close"
            | "remote_input" => "l1",
            _ => "l0",
        };
        let rec = self
            .audit
            .append(now_ms(), actor, operation, risk, outcome, details);
        if let Err(e) = self.store.commit(&self.state, rec) {
            self.audit.rollback_last();
            self.fault = Some(e.to_string());
            return Err(e);
        }
        Ok(())
    }
    /// Rules plus the most recent fired alerts. Audit hashes stay owner-only;
    /// this view deliberately carries only the alert fields.
    fn alert_view(&self) -> Value {
        let fired: Vec<Value> = self
            .audit
            .records()
            .iter()
            .rev()
            .filter(|r| r.operation.starts_with("alert.") && r.outcome == "fired")
            .take(50)
            .map(|r| {
                json!({
                    "seq": r.seq + 1,
                    "at_ms": r.at_ms,
                    "rule_id": r.details.get("rule_id"),
                    "name": r.details.get("name"),
                    "metric": r.details.get("metric"),
                    "target": r.details.get("target"),
                    "value": r.details.get("value"),
                    "threshold": r.details.get("threshold"),
                })
            })
            .collect();
        json!({"rules": self.state.alerts, "fired": fired})
    }
    /// Compare one metrics frame against every enabled rule. Returns true when
    /// a rule fired, so the caller can publish a snapshot (and the audit event
    /// that goes with it) without waiting for the next structural change.
    fn evaluate_alerts(&mut self, readings: &[(AlertMetric, String, f64)], now: i64) -> bool {
        let rules = self.state.alerts.clone();
        let mut fired = Vec::new();
        for rule in rules.into_iter().filter(|r| r.enabled) {
            let reading = readings.iter().find(|(metric, target, _)| {
                *metric == rule.metric && rule.target.as_ref().is_none_or(|want| want == target)
            });
            let Some((_, target, value)) = reading else {
                // No honest reading for this rule in this frame (idle Pod or no
                // measurement): the episode ends, nothing is assumed.
                if let Some(runtime) = self.alert_runtime.get_mut(&rule.id) {
                    runtime.since_ms = None;
                }
                continue;
            };
            let runtime = self.alert_runtime.entry(rule.id.clone()).or_default();
            Self::check_alert(rule, target, *value, now, runtime, &mut fired);
        }
        let any = !fired.is_empty();
        for (rule, target, value) in fired {
            let _ = self.save(
                "alerts",
                &format!("alert.{}", rule.id),
                "fired",
                json!({
                    "rule_id": rule.id,
                    "name": rule.name,
                    "metric": rule.metric,
                    "target": target,
                    "value": value,
                    "threshold": rule.threshold,
                }),
            );
        }
        any
    }
    fn check_alert(
        rule: AlertRule,
        target: &str,
        value: f64,
        now: i64,
        runtime: &mut AlertRuntime,
        fired: &mut Vec<(AlertRule, String, f64)>,
    ) {
        if value <= rule.threshold {
            runtime.since_ms = None;
            return;
        }
        let since = *runtime.since_ms.get_or_insert(now);
        if now.saturating_sub(since) < (rule.for_s as i64).saturating_mul(1000) {
            return;
        }
        if runtime.last_fired_ms != 0
            && now.saturating_sub(runtime.last_fired_ms)
                < (rule.cooldown_s as i64).saturating_mul(1000)
        {
            return;
        }
        runtime.last_fired_ms = now;
        fired.push((rule, target.to_owned(), value));
    }
    fn push(&mut self, event: CoreEvent) {
        if self.events.len() == 64 {
            self.events.pop_front();
        }
        self.events.push_back(event);
    }
    fn volume(&self, id: &str) -> Result<Volume> {
        let pod = self.pod(id)?;
        Volume::open(&self.state.pod_root.join(&pod.name))
    }
    fn pod(&self, id: &str) -> Result<&Pod> {
        self.state
            .pods
            .iter()
            .find(|p| p.id == id)
            .context("pod not found")
    }
    fn usable(&self, id: &str) -> Result<&Pod> {
        ensure!(self.state.sharing, "sharing is recalled");
        let p = self.pod(id)?;
        ensure!(p.state != PodState::Paused, "pod is paused");
        ensure!(
            p.expires_at_ms.is_none_or(|at| at > now_ms()),
            "capsule has expired"
        );
        Ok(p)
    }
    fn remote_view_frame(
        &mut self,
        request: &RemoteViewFrameRequest,
        _caller: &Caller,
    ) -> Result<Value> {
        request.validate().map_err(|error| anyhow::anyhow!(error))?;
        ensure!(
            self.remote_views.contains_key(&request.session_id),
            "remote view session not found"
        );
        let support = cet_display::support();
        ensure!(
            support.available,
            "screen capture unavailable: {}",
            support.reason
        );
        let frame = cet_display::capture_display(request.max_bytes as usize, request.display_id)?;
        let session = self
            .remote_views
            .get_mut(&request.session_id)
            .context("remote view session not found")?;
        session.sequence = session.sequence.saturating_add(1);
        session.last_used = Instant::now();
        use base64::Engine;
        Ok(json!({
            "session_id": request.session_id,
            "sequence": session.sequence,
            "captured_at_ms": now_ms(),
            "display_id": request.display_id,
            "additional_displays": cet_display::extra_displays(),
            "width": frame.width,
            "height": frame.height,
            "driver": support.driver,
            "mime_type": frame.mime_type,
            "image_base64": base64::prelude::BASE64_STANDARD.encode(frame.image),
        }))
    }

    /// 采一段设备声音。与截图同构：同一个 remote-view 会话、同一份授权，
    /// 区别只是采的是音频；会话不在就直接失败，不会给一段静音。
    fn remote_view_audio(
        &mut self,
        request: &RemoteViewAudioRequest,
        _caller: &Caller,
    ) -> Result<Value> {
        request.validate().map_err(|error| anyhow::anyhow!(error))?;
        ensure!(
            self.remote_views.contains_key(&request.session_id),
            "remote view session not found"
        );
        let support = cet_display::audio_support();
        ensure!(
            support.available,
            "audio capture unavailable: {}",
            support.reason
        );
        let clip = cet_display::capture_audio(request.seconds)?;
        let session = self
            .remote_views
            .get_mut(&request.session_id)
            .context("remote view session not found")?;
        session.sequence = session.sequence.saturating_add(1);
        session.last_used = Instant::now();
        use base64::Engine;
        Ok(json!({
            "session_id": request.session_id,
            "sequence": session.sequence,
            "captured_at_ms": now_ms(),
            "sample_rate": clip.sample_rate,
            "channels": clip.channels,
            "seconds": clip.seconds,
            "frames": clip.frames(),
            "peak": clip.peak(),
            "driver": support.driver,
            // 16 bit little-endian 交错 PCM；调用方按 sample_rate/channels 解码。
            "mime_type": "audio/pcm;bits=16;endian=little",
            "pcm_base64": base64::prelude::BASE64_STANDARD.encode(&clip.pcm),
        }))
    }

    fn remote_view_in_scope(&self, caller: &Caller, session_id: &str) -> bool {
        self.remote_views
            .get(session_id)
            .is_some_and(|session| caller.is_owner() || session.owner == caller.id())
    }
    fn remote_view_query_in_scope(&self, caller: &Caller, query: &Query) -> bool {
        let session_id = match query {
            Query::RemoteViewFrame { request } => Some(request.session_id.as_str()),
            Query::RemoteViewAudio { request } => Some(request.session_id.as_str()),
            _ => None,
        };
        session_id.is_none_or(|id| self.remote_view_in_scope(caller, id))
    }
    fn remote_view_command_in_scope(&self, caller: &Caller, command: &Command) -> bool {
        let session_id = match command {
            Command::RemoteViewClose { request } | Command::RemoteInputEnable { request } => {
                Some(request.session_id.as_str())
            }
            Command::RemoteInput { request } => Some(request.session_id.as_str()),
            _ => None,
        };
        session_id.is_none_or(|id| self.remote_view_in_scope(caller, id))
    }
    fn refresh_remote_permissions(&mut self) {
        if self.remote_views.is_empty() {
            return;
        }
        let display = cet_display::support().available;
        let display_epoch = cet_display::platform::authorization_epoch();
        let input = cet_input::support().available;
        let input_epoch = cet_input::authorization_epoch();
        let mut release = false;
        self.remote_views.retain(|_, session| {
            // A vanished controller must not keep modifiers/buttons held for
            // the full view-resume lease. Ordinary idle views with no held input
            // keep their grant, and regular frame/audio traffic is a heartbeat.
            if session.input
                && session.has_held_input()
                && session.last_used.elapsed() >= REMOTE_HELD_INPUT_IDLE
            {
                release = true;
                session.input = false;
                session.input_epoch = None;
                session.input_approval_id = None;
                session.held_keys.clear();
                session.held_buttons.clear();
            }
            if !display || session.display_epoch != display_epoch {
                release |= session.input;
                return false;
            }
            if session.input && (!input || session.input_epoch != Some(input_epoch)) {
                release = true;
                session.input = false;
                session.input_epoch = None;
                session.input_approval_id = None;
                session.held_keys.clear();
                session.held_buttons.clear();
            }
            true
        });
        if release {
            let _ = cet_input::release_all();
        }
    }
    fn remote_view_list(&mut self, caller: &Caller) -> Value {
        self.refresh_remote_permissions();
        let sessions = self
            .remote_views
            .iter()
            .filter(|(_, session)| caller.is_owner() || session.owner == caller.id())
            .map(|(session_id, session)| {
                json!({
                    "session_id": session_id,
                    "approval_id": session.approval_id,
                    "sequence": session.sequence,
                    "driver": cet_display::support().driver,
                    "input_enabled": session.input,
                    "input_approval_id": session.input_approval_id,
                    "is_local": session.owner == "owner",
                })
            })
            .collect::<Vec<_>>();
        let pending = self
            .state
            .pending
            .iter()
            .filter(|p| {
                (caller.is_owner() || p.approval.who == caller.id())
                    && p.approval.expires_at_ms > now_ms()
                    && matches!(
                        p.command,
                        Command::RemoteViewOpen | Command::RemoteInputEnable { .. }
                    )
            })
            .map(|p| p.approval.id.clone())
            .collect::<Vec<_>>();
        json!({"sessions":sessions, "pending_approvals":pending})
    }
    /// 回收长时间没有取帧/输入的会话，避免崩溃或刷新的查看端把 32 个名额占满。
    fn expire_remote_views(&mut self) {
        self.refresh_remote_permissions();
        let mut had_input = false;
        self.remote_views.retain(|_, session| {
            let idle = session.last_used.elapsed() >= REMOTE_VIEW_IDLE;
            had_input |= idle && session.input_events > 0;
            !idle
        });
        if had_input {
            let _ = cet_input::release_all();
        }
    }
    fn close_remote_views_where(&mut self, predicate: impl Fn(&str) -> bool) {
        let mut had_input = false;
        self.remote_views.retain(|_, session| {
            let close = predicate(&session.owner);
            had_input |= close && session.input_events > 0;
            !close
        });
        // A revoked or dropped controller must not leave Shift or a button held.
        if had_input {
            let _ = cet_input::release_all();
        }
    }
    /// Fast path for `RemoteInput`: it is authorised and scoped like any command
    /// but skips the per-command durable audit, which would turn every mouse move
    /// into two synchronous database commits. Audit records only the first
    /// delivery and, on close, the totals.
    fn remote_input(&mut self, request: &RemoteInputRequest, caller: &Caller) -> CmdResult {
        if let Err(message) = request.validate() {
            return CmdResult::err("invalid_request", message);
        }
        let Some(session) = self.remote_views.get_mut(&request.session_id) else {
            return CmdResult::err("operation_failed", "remote view session not found");
        };
        session.last_used = Instant::now();
        if !session.input {
            return CmdResult::err(
                "forbidden",
                "input is not enabled for this session; request remote_input_enable",
            );
        }
        let count = request.events.len() as u32;
        if !session.input_rate.admit(session.last_used, count) {
            return CmdResult::err("rate_limited", "too many input events per second");
        }
        let first = session.input_events == 0;
        let text_chars: u64 = request
            .events
            .iter()
            .map(|event| match event {
                InputEvent::Text { text } => text.chars().count() as u64,
                _ => 0,
            })
            .sum();
        session.input_events = session.input_events.saturating_add(u64::from(count));
        session.input_text_chars = session.input_text_chars.saturating_add(text_chars);
        let session_id = request.session_id.clone();
        if first
            && let Err(error) = self.save(
                caller.id(),
                "remote_input",
                "started",
                json!({"session_id":session_id}),
            )
        {
            return CmdResult::err("storage", error.to_string());
        }
        if let Some(session) = self.remote_views.get_mut(&request.session_id) {
            // On partial platform failure keep possible presses until a
            // confirmed release or liveness cleanup; never retain typed text.
            for event in &request.events {
                session.track_input(event, false);
            }
        }
        match cet_input::inject(&request.events) {
            Ok(()) => {
                if let Some(session) = self.remote_views.get_mut(&request.session_id) {
                    for event in &request.events {
                        session.track_input(event, true);
                    }
                }
                CmdResult::ok_with(json!({"delivered": count}))
            }
            Err(error) => CmdResult::err("operation_failed", error.to_string()),
        }
    }
    fn terminal_list(&self, caller: &Caller) -> Result<Value> {
        let host = self
            .pty
            .as_ref()
            .context("PTY host unavailable on this platform")?;
        let sessions = self
            .terminal_owners
            .iter()
            .filter(|(_, owner)| caller.is_owner() || owner.requester == caller.id())
            .map(|(session_id, owner)| {
                let status = session_id
                    .parse()
                    .ok()
                    .and_then(|id| host.status(id).ok())
                    .map(pty_status_to_value)
                    .unwrap_or_else(|| json!({"state":"unavailable"}));
                json!({"session_id":session_id,"status":status,"approval_id":owner.approval_id})
            })
            .collect::<Vec<_>>();
        let now = now_ms();
        let pending = self
            .state
            .pending
            .iter()
            .filter(|p| {
                p.approval.who == caller.id()
                    && p.approval.expires_at_ms > now
                    && matches!(p.command, Command::TerminalOpen { .. })
            })
            .map(|p| p.approval.id.as_str())
            .collect::<Vec<_>>();
        Ok(json!({"sessions":sessions, "pending_approval_ids":pending}))
    }
    fn terminal_session_in_scope(&self, caller: &Caller, session_id: Option<&str>) -> bool {
        let Some(session_id) = session_id else {
            return true;
        };
        self.terminal_owners
            .get(session_id)
            .is_some_and(|owner| caller.is_owner() || owner.requester == caller.id())
    }
    fn terminal_query_in_scope(&self, caller: &Caller, query: &Query) -> bool {
        let session_id = match query {
            Query::TerminalRead { request } => Some(request.session_id.as_str()),
            Query::TerminalStatus { request } => Some(request.session_id.as_str()),
            _ => None,
        };
        self.terminal_session_in_scope(caller, session_id)
    }
    fn terminal_command_in_scope(&self, caller: &Caller, command: &Command) -> bool {
        let session_id = match command {
            Command::TerminalWrite { request } => Some(request.session_id.as_str()),
            Command::TerminalResize { request } => Some(request.session_id.as_str()),
            Command::TerminalClose { request } => Some(request.session_id.as_str()),
            _ => None,
        };
        self.terminal_session_in_scope(caller, session_id)
    }
    fn maintain_terminals(&mut self) {
        let active = self
            .state
            .grants
            .iter()
            .filter(|grant| !grant.revoked && grant.expires_at_ms > now_ms())
            .map(|grant| grant.id.clone())
            .collect::<Vec<_>>();
        self.close_terminals_where(|owner| {
            owner != "owner" && !active.iter().any(|id| id == owner)
        });
        self.close_remote_views_where(|owner| {
            owner != "owner" && !active.iter().any(|id| id == owner)
        });
        self.expire_remote_views();
        // PTY 宿主会回收已退出的会话；这里同步丢掉对应的归属记录，避免
        // 归属表无限增长，也让“已结束”的终端不再算在配额里。
        if let Some(host) = &self.pty {
            self.terminal_owners.retain(|session, _| {
                session
                    .parse()
                    .map(|id| host.status(id).is_ok())
                    .unwrap_or(false)
            });
        }
    }
    fn close_terminals_where(&mut self, predicate: impl Fn(&str) -> bool) {
        let session_ids = self
            .terminal_owners
            .iter()
            .filter(|(_, owner)| predicate(&owner.requester))
            .map(|(session, _)| session.clone())
            .collect::<Vec<_>>();
        if let Some(host) = &self.pty {
            for session in &session_ids {
                if let Ok(id) = session.parse() {
                    // 不在这里等待子进程退出：这里持有全局运行时锁。
                    let _ = host.close_background(id);
                }
            }
        }
        for session in session_ids {
            self.terminal_owners.remove(&session);
        }
    }
    fn prepare_action(&mut self) -> Option<CmdResult> {
        self.refresh_remote_permissions();
        if self.fault.is_some() {
            return Some(CmdResult::err(
                "unavailable",
                "persistence failed; restart and inspect the data directory",
            ));
        }
        if let Err(error) = self.maintain_capsules() {
            self.fault = Some(error.to_string());
            return Some(CmdResult::err(
                "storage",
                "capsule cleanup failed; restart for recovery",
            ));
        }
        if let Err(error) = self.maintain_uploads() {
            return Some(CmdResult::err("storage", error.to_string()));
        }
        None
    }
    fn begin_command(
        &mut self,
        caller: &Caller,
        command: &Command,
        request_id: Option<&str>,
    ) -> std::result::Result<CommandBegin, CmdResult> {
        if !self.permits_command(caller, command) {
            if self
                .save(caller.id(), "authorization.denied", "denied", json!({}))
                .is_err()
            {
                return Err(CmdResult::err("storage", "failed to record denial"));
            }
            return Err(CmdResult::err(
                "forbidden",
                "command is outside credential scope",
            ));
        }
        if !self.terminal_command_in_scope(caller, command)
            || !self.remote_view_command_in_scope(caller, command)
        {
            return Err(CmdResult::err(
                "forbidden",
                "session is outside credential scope",
            ));
        }
        if !caller.is_owner() && !self.state.sharing {
            return Err(CmdResult::err("recalled", "sharing is disabled"));
        }
        if let (Caller::Cluster { scope, .. }, Command::ClusterStop { run_id, .. }) =
            (caller, command)
        {
            let allowed = run_id
                .parse::<cet_fabric::frame::RunId>()
                .ok()
                .and_then(|run| self.cluster_models.get(&run))
                .is_some_and(|job| scope.models.contains(&job.model_id));
            if !allowed {
                let _ = self.save(caller.id(), "authorization.denied", "denied", json!({}));
                return Err(CmdResult::err(
                    "forbidden",
                    "cluster run is outside credential model scope",
                ));
            }
        }
        let encoded = serde_json::to_vec(command).expect("command JSON");
        let hash = cet_auth::digest(std::str::from_utf8(&encoded).expect("JSON UTF8"));
        // 按键与窗口缩放每秒可达数十次。它们没有需要跨重启保留的意图，
        // 逐次提交会让每个字符都等待两次 fsync。
        let hot = matches!(
            command,
            Command::TerminalWrite { .. } | Command::TerminalResize { .. }
        );
        let key = if hot {
            None
        } else {
            request_id.map(|id| format!("{}:{id}", caller.id()))
        };
        if let Some(receipt) = key
            .as_ref()
            .and_then(|key| self.state.receipts.iter().find(|r| r.key == *key))
        {
            return Ok(CommandBegin::Return(if receipt.hash == hash {
                receipt.result.clone()
            } else {
                CmdResult::err("conflict", "request id was used with different parameters")
            }));
        }
        if let Some(key) = &key {
            if self.state.receipts.len() == 1024 {
                self.state.receipts.pop_front();
            }
            self.state.receipts.push_back(Receipt {
                key: key.clone(),
                hash: hash.clone(),
                result: CmdResult::err(
                    "indeterminate",
                    "request began but has no durable completion; inspect state before retrying",
                ),
            });
        }
        let op = serde_json::to_value(command).unwrap()["type"]
            .as_str()
            .unwrap()
            .to_owned();
        if hot {
            return Ok(CommandBegin::Execute(CommandExecution {
                key,
                hash,
                op,
                durable: false,
            }));
        }
        // Durable intent precedes filesystem side effects. Never claim cross-resource atomicity.
        if let Err(error) = self.save(caller.id(), &op, "started", json!({"params_hash":hash})) {
            return Err(CmdResult::err("storage", error.to_string()));
        }
        Ok(CommandBegin::Execute(CommandExecution {
            key,
            hash,
            op,
            durable: true,
        }))
    }
    fn finish_command(
        &mut self,
        caller: &Caller,
        execution: CommandExecution,
        result: CmdResult,
    ) -> CmdResult {
        self.expire_uploads();
        if let Some(key) = execution.key
            && let Some(receipt) = self.state.receipts.iter_mut().find(|r| r.key == key)
        {
            receipt.result = if result.data.as_ref().is_some_and(|value| {
                value.get("token").is_some() || value.get("invitation").is_some()
            }) {
                CmdResult::err(
                    "already_delivered",
                    "credential was delivered once; revoke and issue a new one if lost",
                )
            } else {
                result.clone()
            };
        }
        if !execution.durable {
            return result;
        }
        if let Err(error) = self.save(
            caller.id(),
            &execution.op,
            if result.ok { "ok" } else { "error" },
            json!({"params_hash":execution.hash}),
        ) {
            return CmdResult::err("storage", error.to_string());
        }
        if let Err(error) = self.cleanup_uploads() {
            self.fault = Some(error.to_string());
            return CmdResult::err("storage", "transfer cleanup failed; restart for recovery");
        }
        self.push(CoreEvent::Snapshot {
            snapshot: self.snapshot(),
        });
        result
    }
    fn handle(&mut self, caller: Caller, action: ApiAction, request_id: Option<&str>) -> CmdResult {
        if let Some(result) = self.prepare_action() {
            return result;
        }
        match action {
            ApiAction::Query { query } => {
                let job_pod = if let Query::JobOutput { job_id } = &query {
                    self.state
                        .tasks
                        .iter()
                        .find(|t| t.job.id == *job_id)
                        .map(|t| t.job.pod_id.as_str())
                } else {
                    None
                };
                if !caller.allows_query(&query, job_pod)
                    || !self.permits_query(&caller, &query)
                    || !self.terminal_query_in_scope(&caller, &query)
                    || !self.remote_view_query_in_scope(&caller, &query)
                {
                    return CmdResult::err("forbidden", "query is outside credential scope");
                }
                if !caller.is_owner() && !self.state.sharing {
                    return CmdResult::err("recalled", "sharing is disabled");
                }
                let value = if matches!(query, Query::Transfers { .. } | Query::Transfer { .. }) {
                    self.query_transfers(&query, caller.id())
                } else if matches!(query, Query::Workspace) {
                    Ok(self.workspace(&caller))
                } else if matches!(query, Query::Snapshot) && !caller.is_owner() {
                    Ok(self.workspace(&caller)["snapshot"].clone())
                } else if matches!(query, Query::Info) && !caller.is_owner() {
                    Ok(json!({"core": info(), "node_id": self.state.node_id}))
                } else if matches!(query, Query::TerminalList) {
                    self.terminal_list(&caller)
                } else if matches!(query, Query::RemoteViewList) {
                    Ok(self.remote_view_list(&caller))
                } else if let Query::UsageReceipt { request_id } = &query {
                    self.usage_receipt(&caller, request_id)
                } else if matches!(query, Query::ModelList) {
                    self.models.list().map(|mut models| {
                        if let Some(scope) = caller.cluster_scope() {
                            models.retain(|model| scope.models.contains(&model.id));
                        }
                        json!({"models":models})
                    })
                } else if let Query::ClusterStatus { run_id } = &query {
                    self.cluster_status_scoped(
                        run_id.as_deref(),
                        caller.cluster_scope().map(|scope| scope.models.as_slice()),
                    )
                } else if matches!(query, Query::ClusterDevices) {
                    self.cluster_devices()
                } else if matches!(query, Query::ClusterDeviceProfile) {
                    self.cluster_device_profile()
                } else if matches!(query, Query::AppList) {
                    serde_json::to_value(cet_apps::inventory()).map_err(Into::into)
                } else if matches!(query, Query::AppFront) {
                    cet_apps::front_app()
                        .and_then(|front| serde_json::to_value(front).map_err(Into::into))
                } else if let Query::AppUiTree { bundle_id } = &query {
                    cet_apps::ui_tree(bundle_id)
                        .and_then(|tree| serde_json::to_value(tree).map_err(Into::into))
                } else if let Query::AppLogs {
                    bundle_id,
                    minutes,
                    limit,
                    contains,
                } = &query
                {
                    let options = cet_apps::LogOptions {
                        minutes: *minutes,
                        limit: *limit,
                        contains: contains.clone(),
                    };
                    cet_apps::app_logs(bundle_id, &options)
                        .and_then(|logs| serde_json::to_value(logs).map_err(Into::into))
                } else if let Query::ClusterPreview {
                    model_id,
                    devices,
                    cuts,
                    sensitivity,
                } = &query
                {
                    self.cluster_preview(
                        model_id,
                        devices,
                        cuts.as_deref(),
                        sensitivity,
                        caller.cluster_scope().map(|scope| scope.models.as_slice()),
                    )
                } else if let Query::ClusterPlanRecord { plan_id } = &query {
                    self.cluster_plan_record(
                        plan_id,
                        caller.cluster_scope().map(|scope| scope.models.as_slice()),
                    )
                } else if let Query::ClusterMetrics { run_id } = &query {
                    self.cluster_metrics(
                        run_id,
                        caller.cluster_scope().map(|scope| scope.models.as_slice()),
                    )
                } else if let Query::StageStatus { run_id, stage } = &query {
                    self.stage_status(
                        run_id,
                        *stage,
                        caller.cluster_scope().map(|scope| scope.models.as_slice()),
                    )
                } else if let Query::RemoteViewFrame { request } = &query {
                    self.remote_view_frame(request, &caller)
                } else if let Query::RemoteViewAudio { request } = &query {
                    self.remote_view_audio(request, &caller)
                } else {
                    self.query_value(&query)
                };
                let result = match value {
                    Ok(v) => CmdResult::ok_with(v),
                    Err(e) => match e.downcast_ref::<NotFound>() {
                        Some(not_found) => CmdResult::err("not_found", not_found.0.clone()),
                        None => CmdResult::err("query_failed", e.to_string()),
                    },
                };
                if matches!(
                    query,
                    Query::Files { .. }
                        | Query::ReadFile { .. }
                        | Query::JobOutput { .. }
                        | Query::FileInfo { .. }
                ) {
                    let hash =
                        cet_auth::digest(&serde_json::to_string(&query).expect("query JSON"));
                    if let Err(error) = self.save(
                        caller.id(),
                        "query.data",
                        if result.ok { "ok" } else { "error" },
                        json!({"params_hash":hash}),
                    ) {
                        return CmdResult::err("storage", error.to_string());
                    }
                }
                result
            }
            ApiAction::Command { command } => {
                if let Command::RemoteInput { request } = &command {
                    if !self.permits_command(&caller, &command)
                        || !self.remote_view_command_in_scope(&caller, &command)
                    {
                        return CmdResult::err("forbidden", "command is outside credential scope");
                    }
                    if !caller.is_owner() && !self.state.sharing {
                        return CmdResult::err("recalled", "sharing is disabled");
                    }
                    return self.remote_input(request, &caller);
                }
                let execution = match self.begin_command(&caller, &command, request_id) {
                    Ok(CommandBegin::Execute(execution)) => execution,
                    Ok(CommandBegin::Return(result)) => return result,
                    Err(result) => return result,
                };
                let result = match self.command(command, false, caller.id()) {
                    Ok(value) => CmdResult::ok_with(value),
                    Err(error) => CmdResult::err("operation_failed", error.to_string()),
                };
                self.finish_command(&caller, execution, result)
            }
        }
    }
    fn workspace(&self, caller: &Caller) -> Value {
        let mut snapshot = self.snapshot();
        let (role, scope) = match caller {
            Caller::Owner => ("owner", None),
            Caller::Viewer(_) => ("viewer", None),
            Caller::Tenant { pod_id, .. } => ("tenant", Some(pod_id.as_str())),
            Caller::Cluster { pod_id, .. } => (
                if pod_id.is_some() { "tenant" } else { "viewer" },
                pod_id.as_deref(),
            ),
        };
        if !caller.is_owner() {
            snapshot.approvals.clear();
            snapshot.events.clear();
            for node in &mut snapshot.nodes {
                if let Some(id) = scope {
                    node.pods.retain(|p| p.id == id);
                }
                for pod in &mut node.pods {
                    pod.tenants.clear();
                    pod.biggest.clear();
                }
            }
            if let Some(id) = scope {
                snapshot.jobs.retain(|j| j.pod_id == id);
            }
            for job in &mut snapshot.jobs {
                job.requester.clear();
            }
        }
        let mut access = json!({"role":role,"pod_id":scope});
        if let Caller::Tenant { id, pod_id } = caller {
            let policy = self.permissions(id, pod_id);
            if policy != TenantPermissions::operator() {
                access["permissions"] = json!(policy);
            }
        }
        json!({"core":info(),"node_id":self.state.node_id,"access":access,"snapshot":snapshot})
    }
    fn cluster_worker(&mut self, action: ApiAction) -> Result<Value> {
        match action {
            ApiAction::Query {
                query:
                    Query::ModelShard {
                        model_id,
                        shard_id,
                        offset,
                        limit,
                    },
            } => serde_json::to_value(
                self.models
                    .read_chunk(&model_id, &shard_id, offset, limit)?,
            )
            .context("模型分片响应无效"),
            ApiAction::Command { command } => match command {
                Command::JoinCluster {
                    run_id,
                    model_id,
                    stage,
                    coordinator,
                    source,
                    ttl_seconds,
                    sensitivity: _,
                } => self.join_cluster(
                    &run_id,
                    &model_id,
                    stage,
                    &coordinator,
                    &source,
                    ttl_seconds,
                ),
                Command::StagePrepare {
                    run_id,
                    stage,
                    coordinator,
                } => {
                    let run = run_id
                        .parse::<cet_fabric::frame::RunId>()
                        .map_err(|error| anyhow::anyhow!(error))?;
                    let stage = u16::try_from(stage).context("阶段索引超出范围")?;
                    let coordinator = coordinator.parse().context("协调者 endpoint 无效")?;
                    let peers = self
                        .peer_adapter
                        .read()
                        .expect("peer lock poisoned")
                        .clone();
                    serde_json::to_value(self.stage_runtime.prepare_registered(
                        run,
                        stage,
                        coordinator,
                        move |source, model, shard, offset, limit| {
                            peers.fetch(source, model, shard, offset, limit)
                        },
                    )?)
                    .context("阶段准备结果无效")
                }
                Command::StageLoad {
                    run_id,
                    stage,
                    coordinator,
                } => {
                    let run = run_id
                        .parse::<cet_fabric::frame::RunId>()
                        .map_err(|error| anyhow::anyhow!(error))?;
                    let stage = u16::try_from(stage).context("阶段索引超出范围")?;
                    let coordinator = coordinator.parse().context("协调者 endpoint 无效")?;
                    serde_json::to_value(self.stage_runtime.load_registered(
                        run,
                        stage,
                        coordinator,
                    )?)
                    .context("阶段加载结果无效")
                }
                Command::StageWarm {
                    run_id,
                    stage,
                    coordinator,
                } => {
                    let run = run_id
                        .parse::<cet_fabric::frame::RunId>()
                        .map_err(|error| anyhow::anyhow!(error))?;
                    let stage = u16::try_from(stage).context("阶段索引超出范围")?;
                    let coordinator = coordinator.parse().context("协调者 endpoint 无效")?;
                    self.stage_runtime.warm(run, stage, coordinator)?;
                    Ok(json!({"status":"warm"}))
                }
                Command::StageStop {
                    run_id,
                    stage,
                    coordinator,
                } => {
                    let run = run_id
                        .parse::<cet_fabric::frame::RunId>()
                        .map_err(|error| anyhow::anyhow!(error))?;
                    let stage = u16::try_from(stage).context("阶段索引超出范围")?;
                    let coordinator = coordinator.parse().context("协调者 endpoint 无效")?;
                    self.stage_runtime.stop(run, stage, coordinator)?;
                    Ok(json!({"status":"stopped"}))
                }
                _ => bail!("集群 worker 命令无效"),
            },
            _ => bail!("集群 worker 请求无效"),
        }
    }
    fn query_value(&self, q: &Query) -> Result<Value> {
        Ok(match q {
            Query::Workspace => anyhow::bail!("workspace requires caller context"),
            Query::TerminalList => anyhow::bail!("terminal list requires caller context"),
            Query::RemoteViewList | Query::RemoteViewFrame { .. } => {
                anyhow::bail!("remote view query requires caller context")
            }
            Query::ModelList => json!({"models": self.models.list()?}),
            Query::ModelManifest { model_id } => {
                serde_json::to_value(self.models.manifest(model_id)?)?
            }
            Query::ModelShard {
                model_id,
                shard_id,
                offset,
                limit,
            } => serde_json::to_value(
                self.models
                    .read_chunk(model_id, shard_id, *offset, *limit)?,
            )?,
            Query::ClusterStatus { run_id } => self.cluster_status(run_id.as_deref())?,
            Query::StageStatus { .. }
            | Query::StagePrefix { .. }
            | Query::ClusterDevices
            | Query::ClusterDeviceProfile
            | Query::ClusterPreview { .. }
            | Query::ClusterPlanRecord { .. }
            | Query::AppList
            | Query::AppFront
            | Query::AppUiTree { .. }
            | Query::AppLogs { .. }
            | Query::RemoteViewAudio { .. }
            | Query::ClusterMetrics { .. } => {
                anyhow::bail!("集群查询需要 caller context")
            }
            Query::UsageReceipt { .. } => anyhow::bail!("用量收据查询需要 caller context"),
            Query::Info => {
                json!({"core":info(),"node_id":self.state.node_id,"pod_root":self.state.pod_root,"file_write_mode":"create_only","api_file_limit_bytes":cet_pod::MAX_FILE_BYTES,"transfer_chunk_bytes":cet_pod::TRANSFER_CHUNK_BYTES,"transfer_max_file_bytes":cet_pod::MAX_TRANSFER_BYTES,"sandbox":cet_sandbox::native_support(),"metrics_available":self.metrics.history(1),"fault":self.fault})
            }
            Query::Snapshot => serde_json::to_value(self.snapshot())?,
            Query::HwProfile => match cet_hw::try_profile() {
                Some(profile) => json!({"state":"ready","profile":profile}),
                None => json!({"state":"probing"}),
            },
            Query::Pairings => self.pairing_status(),
            Query::Metrics { limit } => json!(self.metrics.history(*limit)),
            Query::Events { after } => {
                json!({"events":self.audit.records().iter().filter(|r|r.seq+1>*after).take(100).map(|r|json!({"cursor":r.seq+1,"at_ms":r.at_ms,"operation":r.operation,"outcome":r.outcome})).collect::<Vec<_>>() })
            }
            Query::Audit { after, limit } => {
                json!({"verified":self.audit.verify(),"head":self.audit.last_hash(),"records":self.audit.records().iter().filter(|r|r.seq+1>*after).take((*limit).min(1000)).collect::<Vec<_>>() })
            }
            Query::AlertList => self.alert_view(),
            Query::Files { pod_id, path } => {
                self.usable(pod_id)?;
                json!({"entries":self.volume(pod_id)?.list(path)?,"usage":self.volume(pod_id)?.usage()?})
            }
            Query::ReadFile { pod_id, path } => {
                self.usable(pod_id)?;
                json!({"content":self.volume(pod_id)?.read(path)?})
            }
            Query::FileInfo { pod_id, path } => {
                self.usable(pod_id)?;
                let (size_bytes, blake3) = self.volume(pod_id)?.file_info(path)?;
                json!({"path":path,"size_bytes":size_bytes,"blake3":blake3})
            }
            Query::ReadFileChunk {
                pod_id,
                path,
                offset,
                limit,
            } => {
                use base64::Engine;
                self.usable(pod_id)?;
                let (size, bytes) = self.volume(pod_id)?.read_chunk(path, *offset, *limit)?;
                json!({"offset":offset,"size_bytes":size,"eof":offset + bytes.len() as u64 == size,"data_base64":base64::prelude::BASE64_STANDARD.encode(bytes)})
            }
            Query::ReadFileChunks {
                pod_id,
                path,
                offset,
                limit,
                count,
            } => {
                use base64::Engine;
                self.usable(pod_id)?;
                // The volume enforces both bounds, which is what keeps one answer inside a
                // transport frame: the client asks for no more than the peer advertised.
                let (size, parts) = self
                    .volume(pod_id)?
                    .read_span(path, *offset, *limit, *count)?;
                let read: u64 = parts.iter().map(|part| part.len() as u64).sum();
                json!({"offset":offset,"size_bytes":size,"eof":offset + read == size,
                    "data_base64":parts.into_iter()
                        .map(|part| base64::prelude::BASE64_STANDARD.encode(part))
                        .collect::<Vec<_>>()})
            }
            Query::Transfers { .. } | Query::Transfer { .. } => {
                bail!("transfer query requires caller context")
            }
            Query::JobOutput { job_id } => {
                let t = self
                    .state
                    .tasks
                    .iter()
                    .find(|t| t.job.id == *job_id)
                    .context("job not found")?;
                json!({"job":t.job,"output":t.output})
            }
            Query::TerminalRead { request } => {
                request.validate().map_err(|e| anyhow::anyhow!("{e}"))?;
                let host = self
                    .pty
                    .as_ref()
                    .context("PTY host unavailable on this platform")?;
                let id: cet_pty::SessionId = request
                    .session_id
                    .parse()
                    .map_err(|_| anyhow::anyhow!("invalid session_id"))?;
                let chunk = host
                    .read(id, request.max_bytes as usize)
                    .map_err(|e| anyhow::anyhow!("{e}"))?;
                use base64::Engine;
                json!({
                    "session_id": request.session_id,
                    "bytes": chunk.data.len(),
                    "data_base64": base64::prelude::BASE64_STANDARD.encode(&chunk.data),
                    "status": pty_status_to_value(chunk.status),
                })
            }
            Query::TerminalStatus { request } => {
                let host = self
                    .pty
                    .as_ref()
                    .context("PTY host unavailable on this platform")?;
                let id: cet_pty::SessionId = request
                    .session_id
                    .parse()
                    .map_err(|_| anyhow::anyhow!("invalid session_id"))?;
                let status = host.status(id).map_err(|e| anyhow::anyhow!("{e}"))?;
                json!({
                    "session_id": request.session_id,
                    "status": pty_status_to_value(status),
                })
            }
        })
    }
    fn command(&mut self, command: Command, approved: bool, requester: &str) -> Result<Value> {
        if matches!(
            command,
            Command::ClusterStart { .. } | Command::IssueClusterToken { .. }
        ) {
            ensure!(requester == "owner", "只有本机所有者可以执行此操作");
        }
        if let Command::ClusterStart { plan_id, .. } = &command {
            self.validate_cluster_start(plan_id)?;
        }
        // Unsupported drivers fail before approval, never appear as successful no-ops.
        ensure!(
            !matches!(
                command,
                Command::SnapshotPod { .. } | Command::ExtendTenant { .. }
            ),
            "unsupported: snapshots and lease extension drivers are not implemented"
        );
        if let Command::CreatePod {
            node_id,
            location,
            tier,
            net,
            ..
        } = &command
        {
            ensure!(
                *node_id == self.state.node_id,
                "only this node is managed by this runtime"
            );
            ensure!(
                cet_sandbox::isolation_tiers().contains(tier),
                "unsupported_tier: requested isolation driver is unavailable"
            );
            ensure!(
                *net == NetPolicy::None,
                "unsupported network policy: use none"
            );
            self.check_location(location)?;
        }
        if let Command::SubmitNativeJob { pod_id, name, spec } = &command {
            ensure!(
                self.usable(pod_id)?.tier == IsolationTier::T2,
                "native compute requires a T2 Pod"
            );
            cet_sandbox::validate_native(spec)?;
            ensure!(
                cet_sandbox::native_support().available,
                "native sandbox unavailable: {}",
                cet_sandbox::native_support().reason
            );
            ensure!(
                !name.trim().is_empty() && name.len() <= 80,
                "invalid job name"
            );
        }
        if let Command::RemoteInputEnable { request } = &command {
            // Refuse before asking the owner to approve something impossible.
            ensure!(
                self.remote_views.contains_key(&request.session_id),
                "remote view session not found"
            );
            let support = cet_input::support();
            ensure!(
                support.available,
                "input injection unavailable: {}",
                support.reason
            );
        }
        if let Command::CreateCapsule {
            name,
            peer_id,
            ttl_s,
            quota_gb,
        } = &command
        {
            self.validate_capsule(name, peer_id, *ttl_s, *quota_gb)?;
        }
        if let Command::CreatePairInvite {
            name,
            peer_id,
            pod_id,
            expires_s,
            grant_expires_s,
        } = &command
        {
            self.validate_invite(
                name,
                peer_id,
                pod_id.as_deref(),
                *expires_s,
                *grant_expires_s,
            )?;
        }
        if let Command::JoinCluster {
            run_id,
            stage,
            coordinator,
            ..
        } = &command
            && !approved
            && self
                .fabric_grants
                .active(now_ms())
                .into_iter()
                .any(|grant| {
                    grant.run.to_string() == *run_id
                        && u32::from(grant.stage) == stage.index
                        && grant.coordinator.to_string() == *coordinator
                })
        {
            return self.join_cluster(
                run_id,
                match &command {
                    Command::JoinCluster { model_id, .. } => model_id,
                    _ => unreachable!(),
                },
                stage.clone(),
                coordinator,
                match &command {
                    Command::JoinCluster { source, .. } => source,
                    _ => unreachable!(),
                },
                match &command {
                    Command::JoinCluster { ttl_seconds, .. } => *ttl_seconds,
                    _ => unreachable!(),
                },
            );
        }
        if let Command::AppLaunch { bundle_id } = &command {
            cet_apps::check_launch(bundle_id)?;
        }
        if let Command::AppUiAct { request } = &command {
            request.validate().map_err(|e| anyhow::anyhow!("{e}"))?;
        }
        if !approved
            && let Command::RemoteInputEnable { request } = &command
            && let Some(session) = self.remote_views.get_mut(&request.session_id)
        {
            if session.input || session.has_held_input() {
                let _ = cet_input::release_all();
            }
            session.input = false;
            session.input_epoch = None;
            session.input_approval_id = None;
            session.held_keys.clear();
            session.held_buttons.clear();
        }
        if !approved
            && cet_auth::risk(&command) >= Risk::L3
            && !matches!(
                command,
                Command::Approve { .. }
                    | Command::Reject { .. }
                    | Command::RevokeToken { .. }
                    | Command::RevokeTenant { .. }
                    | Command::RevokePairInvite { .. }
            )
        {
            self.state
                .pending
                .retain(|p| p.approval.expires_at_ms > now_ms());
            if matches!(
                command,
                Command::JoinCluster { .. } | Command::RemoteInputEnable { .. }
            ) && let Some(existing) = self
                .state
                .pending
                .iter()
                .find(|pending| pending.approval.who == requester && pending.command == command)
            {
                return Ok(json!({"status":"pending_approval","approval_id":existing.approval.id}));
            }
            ensure!(self.state.pending.len() < 100, "approval queue full");
            let id = format!("approval-{}", &cet_auth::secret()?[..16]);
            let value = serde_json::to_value(&command)?;
            let approval = Approval {
                id: id.clone(),
                risk: cet_auth::risk(&command),
                who: requester.into(),
                from_node: self.state.node_id.clone(),
                target_node: self.state.node_id.clone(),
                action: value["type"].as_str().unwrap().into(),
                target: match &command {
                    Command::CreateCapsule { name, .. } => name.clone(),
                    Command::AppLaunch { bundle_id } => bundle_id.clone(),
                    Command::AppUiAct { request } => request.bundle_id.clone(),
                    _ => value
                        .get("pod_id")
                        .and_then(Value::as_str)
                        .unwrap_or("local")
                        .into(),
                },
                reason: "需要本机所有者确认".into(),
                impact: match &command {
                    Command::RemoteViewOpen =>
                        "仅本次查看屏幕与系统播放声音；键鼠操作仍需单独批准，可随时结束会话。此请求 5 分钟后失效".into(),
                    Command::RemoteInputEnable { .. } =>
                        "允许本次会话发送点击、按键和文字；关闭会话或撤销系统权限后结束控制。此请求 5 分钟后失效".into(),
                    // The owner must be able to see exactly what a capsule grants.
                    Command::CreateCapsule {
                        name,
                        peer_id,
                        ttl_s,
                        quota_gb,
                    } => format!(
                        "创建仅 WASM 的分享舱「{name}」（{quota_gb} GB），授予公钥 {}… 的设备访问；{} 后自动销毁舱内全部文件与该设备的访问。此批准 5 分钟后失效",
                        &peer_id[..peer_id.len().min(12)],
                        human_duration(*ttl_s),
                    ),
                    Command::AppLaunch { bundle_id } => {
                        format!("启动应用「{bundle_id}」。此批准 5 分钟后失效")
                    }
                    Command::AppUiAct { request } => describe_app_action(request),
                    _ => "执行此请求绑定的原始参数；5 分钟后失效".into(),
                },
                expires_at_ms: now_ms() + 300000,
                tool: value["type"].as_str().unwrap().into(),
                params: {
                    let mut params = BTreeMap::from([("command".into(), serde_json::to_string(&command)?)]);
                    if requester == "owner" {
                        params.insert("requester_name".into(), "本机".into());
                    } else if let Some(grant) = self.state.grants.iter().find(|grant| grant.id == requester) {
                        params.insert("requester_name".into(), grant.name.clone());
                        if let Some(peer) = &grant.peer_id { params.insert("requester_peer".into(), peer.clone()); }
                    }
                    params
                },
            };
            self.state.pending.push(Pending { approval, command });
            return Ok(json!({"status":"pending_approval","approval_id":id}));
        }
        match command {
            Command::Approve { id } => {
                let index = self
                    .state
                    .pending
                    .iter()
                    .position(|p| p.approval.id == id)
                    .context("approval not found or consumed")?;
                let pending = self.state.pending.remove(index);
                ensure!(
                    pending.approval.expires_at_ms > now_ms(),
                    "approval expired"
                );
                self.save("owner", "approval.consume", "ok", json!({"approval_id":id}))?;
                if pending.approval.who != "owner" {
                    ensure!(self.state.sharing, "sharing is disabled");
                    let grant = self
                        .state
                        .grants
                        .iter()
                        .find(|g| {
                            g.id == pending.approval.who && !g.revoked && g.expires_at_ms > now_ms()
                        })
                        .context("requester credential expired or revoked")?;
                    let caller = if let Some(scope) = &grant.cluster {
                        Caller::Cluster {
                            id: grant.id.clone(),
                            pod_id: grant.pod_id.clone(),
                            scope: scope.clone(),
                        }
                    } else {
                        Caller::Tenant {
                            id: grant.id.clone(),
                            pod_id: grant.pod_id.clone().context("requester is not a tenant")?,
                        }
                    };
                    ensure!(
                        self.permits_command(&caller, &pending.command),
                        "requester scope changed"
                    );
                }
                let enabling_input = matches!(&pending.command, Command::RemoteInputEnable { .. });
                let opening_terminal = matches!(&pending.command, Command::TerminalOpen { .. });
                let result = self.command(pending.command, true, &pending.approval.who)?;
                if opening_terminal {
                    if let Some(owner) = result["session_id"]
                        .as_str()
                        .and_then(|session| self.terminal_owners.get_mut(session))
                    {
                        owner.approval_id = Some(id);
                    }
                } else if let Some(session_id) = result["session_id"].as_str()
                    && let Some(session) = self.remote_views.get_mut(session_id)
                {
                    if enabling_input {
                        session.input_approval_id = Some(id);
                    } else if session.approval_id.is_none() {
                        session.approval_id = Some(id);
                    }
                }
                Ok(result)
            }
            Command::Reject { id } => {
                let index = self
                    .state
                    .pending
                    .iter()
                    .position(|p| p.approval.id == id)
                    .context("approval not found")?;
                self.state.pending.remove(index);
                Ok(json!({"rejected":id}))
            }
            Command::RecallAll => {
                self.state.sharing = false;
                let _ = self.stage_runtime.shutdown_all();
                self.fabric_grants.revoke_all();
                for t in &mut self.state.tasks {
                    if t.job.state.is_active() {
                        cancel_task(t, "cancelled");
                    }
                }
                self.close_terminals_where(|owner| owner != "owner");
                self.close_remote_views_where(|owner| owner != "owner");
                Ok(json!({"sharing":false}))
            }
            Command::ResumeSharing => {
                self.state.sharing = true;
                Ok(json!({"sharing":true}))
            }
            Command::AlertSet { rule } => {
                validate_alert_rule(&rule)?;
                if let Some(existing) = self.state.alerts.iter_mut().find(|r| r.id == rule.id) {
                    *existing = rule.clone();
                } else {
                    ensure!(self.state.alerts.len() < 64, "alert rule limit reached");
                    self.state.alerts.push(rule.clone());
                }
                // A changed threshold starts a new episode instead of inheriting
                // the previous rule's sustained-since or cooldown timestamps.
                self.alert_runtime.remove(&rule.id);
                self.save(
                    "alerts",
                    "alert_set",
                    "ok",
                    json!({"rule_id": rule.id, "metric": rule.metric, "threshold": rule.threshold}),
                )?;
                Ok(json!({"rule_id": rule.id}))
            }
            Command::AlertRemove { id } => {
                let before = self.state.alerts.len();
                self.state.alerts.retain(|r| r.id != id);
                ensure!(self.state.alerts.len() != before, "alert rule not found");
                self.alert_runtime.remove(&id);
                self.save("alerts", "alert_remove", "ok", json!({"rule_id": id}))?;
                Ok(json!({"removed": id}))
            }
            Command::CheckLocation { path } => Ok(
                json!({"ok":self.check_location(&path).is_ok(),"managed_root":self.state.pod_root}),
            ),
            Command::CreatePod {
                node_id,
                name,
                location: _,
                tier,
                quota_gb,
                net,
            } => {
                PodSpec {
                    name: name.clone(),
                    tier,
                    quota_gb,
                    cpu_cores: 1,
                    mem_quota_gb: if tier == IsolationTier::T2 {
                        1.073741824
                    } else {
                        0.067108864
                    },
                    net,
                }
                .validate()
                .map_err(|e| anyhow::anyhow!("invalid Pod: {e:?}"))?;
                ensure!(self.state.pods.len() < 64, "maximum 64 Pods");
                ensure!(
                    !self
                        .state
                        .pods
                        .iter()
                        .any(|p| p.name.eq_ignore_ascii_case(&name)),
                    "Pod name already exists"
                );
                let path = self.state.pod_root.join(&name);
                fs::create_dir(&path)?;
                let id = format!("{node_id}/{name}");
                let degraded = if tier == IsolationTier::T2 {
                    cet_sandbox::native_support().limitations.clone()
                } else {
                    vec![
                        "API storage quota only; no filesystem hard quota".into(),
                        "No host/WASI imports; pure WASM computations only".into(),
                    ]
                };
                let pod: Pod = serde_json::from_value(
                    json!({"id":id,"node_id":node_id,"name":name,"tier":tier,"state":"ready","used_gb":0.0,"quota_gb":quota_gb,"cpu_cores":1,"mem_quota_gb":if tier == IsolationTier::T2 {1.073741824} else {0.067108864},"net":net,"volume_mode":"dir","degraded":degraded}),
                )?;
                self.state.pods.push(pod);
                Ok(json!({"pod_id":id}))
            }
            Command::SetPodPaused { pod_id, paused } => {
                let p = self
                    .state
                    .pods
                    .iter_mut()
                    .find(|p| p.id == pod_id)
                    .context("pod not found")?;
                p.state = if paused {
                    PodState::Paused
                } else {
                    PodState::Ready
                };
                if paused {
                    for t in &mut self.state.tasks {
                        if t.job.pod_id == pod_id && t.job.state.is_active() {
                            cancel_task(t, "cancelled");
                        }
                    }
                }
                Ok(json!({"paused":paused}))
            }
            Command::ResizePod { pod_id, quota_gb } => {
                ensure!(
                    quota_gb.is_finite() && (1.0..=4000.0).contains(&quota_gb),
                    "quota must be 1..4000 GB"
                );
                ensure!(
                    self.volume(&pod_id)?
                        .usage()?
                        .0
                        .saturating_add(self.reserved_bytes(&pod_id, None))
                        as f64
                        <= quota_gb * 1e9,
                    "quota below usage and upload reservations"
                );
                self.state
                    .pods
                    .iter_mut()
                    .find(|p| p.id == pod_id)
                    .context("pod not found")?
                    .quota_gb = quota_gb;
                Ok(json!({"quota_gb":quota_gb}))
            }
            Command::DestroyPod { pod_id } => {
                self.destroy_pod(&pod_id)?;
                Ok(json!({"destroyed":pod_id}))
            }
            Command::CreateCapsule {
                name,
                peer_id,
                ttl_s,
                quota_gb,
            } => self.create_capsule(name, peer_id, ttl_s, quota_gb, requester),
            Command::CreateDirectory { pod_id, path } => {
                self.usable(&pod_id)?;
                self.check_file_creation(&pod_id, &path)?;
                self.volume(&pod_id)?.mkdir(&path)?;
                self.refresh_usage(&pod_id)?;
                Ok(json!({"created":path}))
            }
            Command::WriteFile {
                pod_id,
                path,
                content,
            } => {
                let quota = self.usable(&pod_id)?.quota_gb;
                self.check_file_creation(&pod_id, &path)?;
                self.volume(&pod_id)?.write(
                    &path,
                    &content,
                    ((quota * 1e9) as u64).saturating_sub(self.reserved_bytes(&pod_id, None)),
                )?;
                self.refresh_usage(&pod_id)?;
                Ok(json!({"created":path,"bytes":content.len()}))
            }
            Command::DeleteFile { pod_id, path } => {
                self.usable(&pod_id)?;
                self.check_file_removal(&pod_id, &path)?;
                self.volume(&pod_id)?.remove(&path)?;
                self.refresh_usage(&pod_id)?;
                Ok(json!({"removed":path}))
            }
            Command::RenameFile { pod_id, from, to } => {
                self.usable(&pod_id)?;
                self.check_file_removal(&pod_id, &from)?;
                self.check_file_creation(&pod_id, &to)?;
                self.volume(&pod_id)?.rename(&from, &to)?;
                self.refresh_usage(&pod_id)?;
                Ok(json!({"renamed":from,"to":to}))
            }
            Command::BeginUpload {
                pod_id,
                path,
                size_bytes,
                blake3,
                expires_s,
            } => self.begin_upload(&pod_id, path, size_bytes, blake3, expires_s, requester),
            Command::WriteUploadChunk {
                pod_id,
                transfer_id,
                offset,
                data_base64,
            } => self.write_upload_chunk(&pod_id, &transfer_id, offset, &data_base64, requester),
            Command::WriteUploadChunks {
                pod_id,
                transfer_id,
                offset,
                data_base64,
            } => self.write_upload_chunks(&pod_id, &transfer_id, offset, &data_base64, requester),
            Command::CompleteUpload {
                pod_id,
                transfer_id,
            } => self.complete_upload(&pod_id, &transfer_id, requester),
            Command::AbortUpload {
                pod_id,
                transfer_id,
            } => self.abort_upload(&pod_id, &transfer_id, requester),
            Command::SubmitJob { pod_id, name, spec } => {
                ensure!(
                    self.usable(&pod_id)?.tier == IsolationTier::T1,
                    "compute requires a T1 Pod"
                );
                cet_sandbox::validate(&spec)?;
                ensure!(!name.is_empty() && name.len() <= 80, "invalid job name");
                ensure!(
                    self.state.tasks.len() < 1000,
                    "job history full; export and rotate runtime before adding jobs"
                );
                ensure!(
                    self.state
                        .tasks
                        .iter()
                        .filter(|t| t.job.state.is_active())
                        .count()
                        < 32,
                    "job queue full"
                );
                let id = format!("job-{}", &cet_auth::secret()?[..16]);
                self.state.tasks.push(Task {
                    job: Job {
                        id: id.clone(),
                        name,
                        pod_id,
                        state: JobState::Queued,
                        progress: None,
                        elapsed_s: 0,
                        eta_s: None,
                        requester: requester.into(),
                        command: Some(format!("wasm:{}", spec.export)),
                    },
                    spec: Some(spec),
                    native: None,
                    output: None,
                });
                Ok(json!({"job_id":id}))
            }
            Command::SubmitNativeJob { pod_id, name, spec } => {
                ensure!(self.state.tasks.len() < 1000, "job history full");
                ensure!(
                    self.state
                        .tasks
                        .iter()
                        .filter(|t| t.job.state.is_active())
                        .count()
                        < 32,
                    "job queue full"
                );
                let pod = self.usable(&pod_id)?;
                ensure!(
                    f64::from(spec.memory_mb) * 1048576.0 <= pod.mem_quota_gb * 1e9,
                    "memory exceeds Pod budget"
                );
                let id = format!("job-{}", &cet_auth::secret()?[..16]);
                self.state.tasks.push(Task {
                    job: Job {
                        id: id.clone(),
                        name,
                        pod_id,
                        state: JobState::Queued,
                        progress: None,
                        elapsed_s: 0,
                        eta_s: None,
                        requester: requester.into(),
                        command: Some(format!("native:{}", spec.program)),
                    },
                    spec: None,
                    native: Some(spec),
                    output: None,
                });
                Ok(json!({"job_id":id}))
            }
            Command::CancelJob { job_id } => {
                let t = self
                    .state
                    .tasks
                    .iter_mut()
                    .find(|t| t.job.id == job_id)
                    .context("job not found")?;
                ensure!(t.job.state.is_active(), "job already terminal");
                cancel_task(t, "cancelled");
                Ok(json!({"cancelled":job_id}))
            }
            Command::IssueToken {
                name,
                pod_id,
                expires_s,
            } => {
                if let Some(id) = &pod_id {
                    self.pod(id)?;
                }
                ensure!(self.state.grants.len() < 1000, "credential limit reached");
                let (grant, token) = cet_auth::issue(name, pod_id, expires_s, now_ms())?;
                let id = grant.id.clone();
                self.state.grants.push(grant);
                Ok(json!({"token":token,"id":id,"delivery":"once"}))
            }
            Command::IssueClusterToken {
                name,
                pod_id,
                expires_s,
                models,
                max_requests_per_minute,
                max_sensitivity,
                may_host,
                may_generate,
            } => {
                ensure!(pod_id.is_some(), "集群凭据必须绑定节点或 Pod 范围");
                ensure!(!models.is_empty(), "集群凭据至少允许一个模型");
                ensure!(max_requests_per_minute > 0, "请求速率上限必须大于零");
                let max_sensitivity = cet_auth::ClusterSensitivity::parse(&max_sensitivity)
                    .context("无效集群敏感级别")?;
                ensure!(self.state.grants.len() < 1000, "credential limit reached");
                let (mut grant, token) = cet_auth::issue(name, pod_id, expires_s, now_ms())?;
                grant.cluster = Some(cet_auth::ClusterScope {
                    models,
                    max_requests_per_minute,
                    max_sensitivity,
                    may_host,
                    may_generate,
                });
                let id = grant.id.clone();
                self.state.grants.push(grant);
                Ok(json!({"token":token,"id":id,"delivery":"once"}))
            }
            Command::CreatePairInvite {
                name,
                peer_id,
                pod_id,
                expires_s,
                grant_expires_s,
            } => self.create_invite(name, peer_id, pod_id, expires_s, grant_expires_s),
            Command::RevokePairInvite { id } => self.revoke_invite(&id),
            Command::SetTenantPermissions {
                pod_id,
                grant_id,
                permissions,
                expected,
            } => {
                ensure!(requester == "owner", "owner required");
                self.set_permissions(&pod_id, &grant_id, permissions, expected)
            }
            Command::RevokeToken { id } => {
                let g = self
                    .state
                    .grants
                    .iter_mut()
                    .find(|g| g.id == id)
                    .context("token not found")?;
                g.revoked = true;
                for t in &mut self.state.tasks {
                    if t.job.requester == id && t.job.state.is_active() {
                        cancel_task(t, "cancelled");
                    }
                }
                self.close_terminals_where(|owner| owner == id);
                self.close_remote_views_where(|owner| owner == id);
                Ok(json!({"revoked":id}))
            }
            Command::RevokeTenant { pod_id, tenant } => {
                let mut revoked = Vec::new();
                for g in &mut self.state.grants {
                    if g.pod_id.as_deref() == Some(&pod_id) && (g.name == tenant || g.id == tenant)
                    {
                        g.revoked = true;
                        revoked.push(g.id.clone());
                    }
                }
                ensure!(!revoked.is_empty(), "tenant not found");
                for task in &mut self.state.tasks {
                    if task.job.state.is_active()
                        && revoked.iter().any(|id| id == &task.job.requester)
                    {
                        cancel_task(task, "cancelled");
                    }
                }
                self.close_terminals_where(|owner| revoked.iter().any(|id| id == owner));
                self.close_remote_views_where(|owner| revoked.iter().any(|id| id == owner));
                Ok(json!({"revoked":revoked.len()}))
            }
            Command::AppLaunch { bundle_id } => {
                cet_apps::launch(&bundle_id)?;
                Ok(json!({ "bundle_id": bundle_id, "launched": true }))
            }
            Command::AppUiAct { request } => {
                let action = match request.action {
                    AppUiAction::Press => cet_apps::UiAction::Press,
                    AppUiAction::SetText { text } => cet_apps::UiAction::SetText { text },
                };
                if let Some(find) = request.find {
                    let find = cet_apps::UiFind {
                        role: find.role,
                        name: find.name,
                    };
                    let element = cet_apps::ui_act_named(
                        &request.bundle_id,
                        &find,
                        &action,
                        request.expect_window.as_deref(),
                    )?;
                    Ok(json!({ "element": element, "done": true }))
                } else {
                    let target = cet_apps::UiTarget {
                        bundle_id: request.bundle_id,
                        element: request.element,
                        expect_role: request.expect_role,
                        expect_name: request.expect_name,
                        expect_window: request.expect_window,
                    };
                    cet_apps::ui_act(&target, &action)?;
                    Ok(json!({ "element": target.element, "done": true }))
                }
            }
            Command::TerminalOpen { spec } => {
                spec.validate().map_err(|e| anyhow::anyhow!("{e}"))?;
                let host = self
                    .pty
                    .as_ref()
                    .context("PTY host unavailable on this platform")?;
                let program = cet_pty::resolve_program(&spec.program);
                let mut cmd_spec = cet_pty::CommandSpec::new(program);
                for arg in &spec.args {
                    cmd_spec = cmd_spec.arg(arg);
                }
                if let Some(cwd) = &spec.cwd {
                    cmd_spec = cmd_spec.current_dir(cwd);
                }
                let req = cet_pty::OpenRequest::new(cmd_spec).size(cet_pty::TerminalSize {
                    cols: spec.cols,
                    rows: spec.rows,
                });
                let session_id = host.open(req).map_err(|e| anyhow::anyhow!("{e}"))?;
                self.terminal_owners.insert(
                    session_id.to_string(),
                    TerminalOwner {
                        requester: requester.to_owned(),
                        approval_id: None,
                    },
                );
                Ok(json!({ "session_id": session_id.to_string() }))
            }
            Command::TerminalWrite { request } => {
                let host = self
                    .pty
                    .as_ref()
                    .context("PTY host unavailable on this platform")?;
                let id: cet_pty::SessionId = request
                    .session_id
                    .parse()
                    .map_err(|_| anyhow::anyhow!("invalid session_id"))?;
                use base64::Engine;
                let data = base64::prelude::BASE64_STANDARD
                    .decode(&request.data_base64)
                    .context("invalid base64 in data_base64")?;
                let written = host.write(id, &data).map_err(|e| anyhow::anyhow!("{e}"))?;
                Ok(json!({ "session_id": request.session_id, "written_bytes": written }))
            }
            Command::TerminalResize { request } => {
                request.validate().map_err(|e| anyhow::anyhow!("{e}"))?;
                let host = self
                    .pty
                    .as_ref()
                    .context("PTY host unavailable on this platform")?;
                let id: cet_pty::SessionId = request
                    .session_id
                    .parse()
                    .map_err(|_| anyhow::anyhow!("invalid session_id"))?;
                host.resize(
                    id,
                    cet_pty::TerminalSize {
                        cols: request.cols,
                        rows: request.rows,
                    },
                )
                .map_err(|e| anyhow::anyhow!("{e}"))?;
                Ok(
                    json!({ "session_id": request.session_id, "cols": request.cols, "rows": request.rows }),
                )
            }
            Command::TerminalClose { request } => {
                let host = self
                    .pty
                    .as_ref()
                    .context("PTY host unavailable on this platform")?;
                let id: cet_pty::SessionId = request
                    .session_id
                    .parse()
                    .map_err(|_| anyhow::anyhow!("invalid session_id"))?;
                let info = host.close(id).map_err(|e| anyhow::anyhow!("{e}"))?;
                self.terminal_owners.remove(&request.session_id);
                Ok(
                    json!({ "session_id": request.session_id, "status": pty_status_to_value(info.status) }),
                )
            }
            Command::RemoteViewOpen => {
                let support = cet_display::support();
                ensure!(
                    support.available,
                    "screen capture unavailable: {}",
                    support.reason
                );
                ensure!(
                    self.remote_views.len() < 32,
                    "remote view session capacity exceeded"
                );
                let session_id = format!("view-{}", &cet_auth::secret()?[..16]);
                self.remote_views.insert(
                    session_id.clone(),
                    RemoteViewSession {
                        owner: requester.to_owned(),
                        approval_id: None,
                        display_epoch: cet_display::platform::authorization_epoch(),
                        input_epoch: None,
                        input_approval_id: None,
                        held_keys: BTreeSet::new(),
                        held_buttons: Vec::new(),
                        sequence: 0,
                        input: false,
                        input_events: 0,
                        input_text_chars: 0,
                        input_rate: InputRate::default(),
                        last_used: Instant::now(),
                    },
                );
                Ok(json!({
                    "session_id": session_id,
                    "driver": support.driver,
                    "mode": "png-frame",
                }))
            }
            Command::RemoteInputEnable { request } => {
                let support = cet_input::support();
                ensure!(
                    support.available,
                    "input injection unavailable: {}",
                    support.reason
                );
                let session = self
                    .remote_views
                    .get_mut(&request.session_id)
                    .context("remote view session not found")?;
                cet_input::release_all()?;
                session.held_keys.clear();
                session.held_buttons.clear();
                session.input = true;
                session.input_epoch = Some(cet_input::authorization_epoch());
                Ok(json!({
                    "session_id": request.session_id,
                    "input_enabled": true,
                    "driver": support.driver,
                }))
            }
            Command::RemoteViewClose { request } => {
                let session = self
                    .remote_views
                    .remove(&request.session_id)
                    .context("remote view session not found")?;
                if session.input {
                    let _ = cet_input::release_all();
                    if session.input_events > 0 {
                        // Totals only; the content of what was typed is never kept.
                        self.save(
                            requester,
                            "remote_input",
                            "closed",
                            json!({
                                "session_id": request.session_id,
                                "events": session.input_events,
                                "text_chars": session.input_text_chars,
                            }),
                        )?;
                    }
                }
                Ok(json!({"session_id": request.session_id, "closed": true}))
            }
            Command::ModelImport {
                manifest,
                object_root,
            } => {
                let signed: cet_model::SignedManifest =
                    serde_json::from_slice(&manifest).context("模型清单格式无效")?;
                let package = self.models.import_local(signed, Path::new(&object_root))?;
                Ok(json!({"model_id": package.id()}))
            }
            Command::ModelRemove { model_id } => {
                self.models.remove(&model_id)?;
                Ok(json!({"model_id": model_id, "removed": true}))
            }
            Command::ClusterPlan {
                model_id,
                sensitivity,
                devices,
                cuts,
            } => self.cluster_plan(&model_id, &sensitivity, &devices, cuts.as_deref()),
            Command::ClusterStart {
                plan_id,
                alternative,
            } => self.cluster_start(&plan_id, alternative),
            Command::ClusterStop {
                run_id,
                drain_seconds,
            } => {
                ensure!(drain_seconds <= 86_400, "排空时间超出上限");
                let run = run_id
                    .parse::<cet_fabric::frame::RunId>()
                    .map_err(|error| anyhow::anyhow!(error))?;
                self.state.supervisor.drain(run)?;
                Ok(json!({"run_id":run_id,"state":"draining","drain_seconds":drain_seconds}))
            }
            Command::JoinCluster {
                run_id,
                model_id,
                stage,
                coordinator,
                source,
                sensitivity: _,
                ttl_seconds,
            } => self.join_cluster(
                &run_id,
                &model_id,
                stage,
                &coordinator,
                &source,
                ttl_seconds,
            ),
            command @ (Command::StagePrepare { .. }
            | Command::StageLoad { .. }
            | Command::StageWarm { .. }
            | Command::StageStop { .. }) => self.cluster_worker(ApiAction::Command { command }),
            _ => bail!("unsupported command"),
        }
    }
    /// Remove a Pod and everything that could still reach it. Shared by the
    /// explicit command and by capsule expiry, so both leave the same state.
    fn destroy_pod(&mut self, pod_id: &str) -> Result<()> {
        let pod = self.pod(pod_id)?.clone();
        ensure!(
            !self.executing.as_ref().is_some_and(|job| job.pod == pod_id),
            "wait for native process termination before destroying Pod"
        );
        ensure!(
            !self
                .state
                .tasks
                .iter()
                .any(|t| t.job.pod_id == pod_id && t.job.state.is_active()),
            "cancel active jobs first"
        );
        match fs::remove_dir_all(self.state.pod_root.join(pod.name)) {
            Ok(()) => {}
            // Already gone is the state we wanted.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        self.state.pods.retain(|p| p.id != pod_id);
        self.pod_metrics.remove(pod_id);
        self.state.capsules.retain(|c| c.pod_id != pod_id);
        // Names may be reused. A new Pod must not inherit the previous
        // Pod's task outputs through the same human-readable id.
        self.state.tasks.retain(|t| t.job.pod_id != pod_id);
        let mut revoked = Vec::new();
        for g in &mut self.state.grants {
            if g.pod_id.as_deref() == Some(pod_id) {
                g.revoked = true;
                revoked.push(g.id.clone());
            }
        }
        self.close_terminals_where(|owner| revoked.iter().any(|id| id == owner));
        self.close_remote_views_where(|owner| revoked.iter().any(|id| id == owner));
        self.revoke_pod_invites(pod_id);
        for upload in &mut self.state.uploads {
            if upload.pod_id == pod_id {
                upload.status = transfers::UploadStatus::Aborted;
            }
        }
        Ok(())
    }
    /// Everything that can be checked without side effects, so the owner is never
    /// asked to approve a capsule that is bound to fail.
    fn validate_capsule(&self, name: &str, peer_id: &str, ttl_s: u64, quota_gb: f64) -> Result<()> {
        ensure!(
            (1..=CAPSULE_MAX_TTL_S).contains(&ttl_s),
            "capsule lifetime must be 1..604800 seconds"
        );
        ensure!(
            quota_gb.is_finite() && quota_gb <= CAPSULE_MAX_QUOTA_GB,
            "capsule quota must be at most 100 GB"
        );
        // Same rules as any other Pod, so the two paths cannot drift apart.
        PodSpec {
            name: name.to_owned(),
            tier: IsolationTier::T1,
            quota_gb,
            cpu_cores: 1,
            mem_quota_gb: 0.067108864,
            net: NetPolicy::None,
        }
        .validate()
        .map_err(|e| anyhow::anyhow!("invalid Pod: {e:?}"))?;
        self.validate_invite(name, peer_id, None, ttl_s.min(600), ttl_s)?;
        // A link handed to someone else is WASM-only so it cannot run native code;
        // stronger tiers stay a deliberate, separate choice (CreatePod).
        ensure!(
            cet_sandbox::isolation_tiers().contains(&IsolationTier::T1),
            "unsupported_tier: the WASM driver is unavailable"
        );
        ensure!(self.state.pods.len() < 64, "maximum 64 Pods");
        ensure!(
            !self
                .state
                .pods
                .iter()
                .any(|p| p.name.eq_ignore_ascii_case(name)),
            "Pod name already exists"
        );
        Ok(())
    }
    /// One approval, one self-destructing Pod and one device-bound invitation.
    fn create_capsule(
        &mut self,
        name: String,
        peer_id: String,
        ttl_s: u64,
        quota_gb: f64,
        requester: &str,
    ) -> Result<Value> {
        self.validate_capsule(&name, &peer_id, ttl_s, quota_gb)?;
        let tier = IsolationTier::T1;
        let created = self.command(
            Command::CreatePod {
                node_id: self.state.node_id.clone(),
                name: name.clone(),
                location: "managed".into(),
                tier,
                quota_gb,
                net: NetPolicy::None,
            },
            true,
            requester,
        )?;
        let pod_id = created["pod_id"]
            .as_str()
            .context("Pod creation returned no id")?
            .to_owned();
        let expires_at_ms = now_ms() + (ttl_s as i64) * 1000;
        let invite = match self.create_invite(
            name,
            peer_id.clone(),
            Some(pod_id.clone()),
            ttl_s.min(600),
            ttl_s,
        ) {
            Ok(invite) => invite,
            Err(error) => {
                // No half-made capsule: a Pod nobody can reach would linger forever.
                let _ = self.destroy_pod(&pod_id);
                return Err(error);
            }
        };
        if let Some(pod) = self.state.pods.iter_mut().find(|p| p.id == pod_id) {
            pod.expires_at_ms = Some(expires_at_ms);
        }
        self.state.capsules.push(Capsule {
            pod_id: pod_id.clone(),
            peer_id,
            expires_at_ms,
        });
        // The invitation file secret is deliberately not returned: the short code
        // is the credential, bound to the peer, one-time, and redeemed with
        // `cet pair --code`. Returning both would double the places to leak.
        Ok(json!({
            "pod_id": pod_id,
            "short_code": invite["short_code"],
            "expires_at_ms": expires_at_ms,
            "redeem_before_ms": now_ms() + (ttl_s.min(600) as i64) * 1000,
        }))
    }
    /// Destroy capsules whose time is up. An in-flight job is cancelled first;
    /// if its process is still being reaped the capsule waits for the next pass.
    fn maintain_capsules(&mut self) -> Result<()> {
        let now = now_ms();
        let due: Vec<Capsule> = self
            .state
            .capsules
            .iter()
            .filter(|c| c.expires_at_ms <= now)
            .cloned()
            .collect();
        for capsule in due {
            if !self.state.pods.iter().any(|p| p.id == capsule.pod_id) {
                self.state.capsules.retain(|c| c.pod_id != capsule.pod_id);
                continue;
            }
            if self
                .executing
                .as_ref()
                .is_some_and(|job| job.pod == capsule.pod_id)
            {
                continue;
            }
            for task in &mut self.state.tasks {
                if task.job.pod_id == capsule.pod_id && task.job.state.is_active() {
                    cancel_task(task, "capsule_expired");
                }
            }
            // A failed removal must not wedge the whole runtime: the Pod is already
            // unusable (`usable` checks the deadline), so just try again next pass.
            if self.destroy_pod(&capsule.pod_id).is_err() {
                continue;
            }
            self.save(
                "scheduler",
                "capsule.expired",
                "ok",
                json!({"pod_id": capsule.pod_id}),
            )?;
            let snapshot = self.snapshot();
            self.push(CoreEvent::Snapshot { snapshot });
        }
        Ok(())
    }
    fn check_location(&self, path: &str) -> Result<()> {
        ensure!(
            path == "managed"
                || (!path.is_empty() && fs::canonicalize(path)? == self.state.pod_root),
            "location must be managed or the configured pod_root; arbitrary host folders are not exported"
        );
        Ok(())
    }
    fn refresh_usage(&mut self, id: &str) -> Result<()> {
        let (bytes, count) = self.volume(id)?.usage()?;
        let p = self
            .state
            .pods
            .iter_mut()
            .find(|p| p.id == id)
            .context("pod not found")?;
        p.used_gb = bytes as f64 / 1e9;
        p.file_count = count;
        Ok(())
    }
}
/// Build the lightweight metrics event. `pods` stays empty unless a running
/// job can actually be measured: this function never estimates a Pod reading.
fn metrics_event(i: &mut Inner, pods: Vec<PodMetrics>) -> CoreEvent {
    let sample = i.metrics.sample(now_ms());
    let node = i.metrics.node(&i.state.node_id);
    // Every frame is also an alert evaluation point. Only values that were
    // actually measured appear here; an absent Pod reading ends its episode.
    let mut readings = vec![
        (AlertMetric::NodeCpuPct, node.id.clone(), node.cpu),
        (AlertMetric::NodeMemPct, node.id.clone(), node.mem),
    ];
    for pod in &pods {
        readings.push((AlertMetric::PodCpuPct, pod.id.clone(), pod.cpu_pct));
        readings.push((AlertMetric::PodMemGb, pod.id.clone(), pod.mem_gb));
    }
    if i.evaluate_alerts(&readings, sample.at_ms) {
        let snapshot = i.snapshot();
        i.push(CoreEvent::Snapshot { snapshot });
    }
    // Measure on the metrics tick, independently of the native sampler. The
    // job may have crossed a second boundary since its last resource reading.
    let jobs: Vec<JobProgress> = i
        .state
        .tasks
        .iter()
        .filter(|t| t.job.state.is_active())
        .map(|t| JobProgress {
            id: t.job.id.clone(),
            elapsed_s: i
                .executing
                .as_ref()
                .filter(|job| job.id == t.job.id && t.job.state == JobState::Running)
                .map_or(t.job.elapsed_s, |job| job.started.elapsed().as_secs()),
            progress: t.job.progress,
        })
        .collect();
    CoreEvent::Metrics {
        at_ms: sample.at_ms,
        nodes: vec![NodeMetrics {
            id: node.id,
            cpu: node.cpu,
            mem: node.mem,
            gpu: None,
            gpu_mem_used_gb: None,
            temp_c: None,
            net_down_mbps: node.net_down_mbps,
            net_up_mbps: node.net_up_mbps,
            rtt_ms: None,
        }],
        pods,
        jobs,
    }
}

fn tick_inner(shared: &Arc<Mutex<Inner>>) {
    let stages = match shared.lock() {
        Ok(inner) => inner.stage_runtime.clone(),
        Err(_) => return,
    };
    let _ = stages.maintain(now_ms());
    let work = {
        let Ok(mut i) = shared.lock() else {
            return;
        };
        if i.fault.is_some() {
            return;
        }
        if i.maintain_capsules().is_err() || i.maintain_uploads().is_err() {
            return;
        }
        i.maintain_terminals();
        let event = metrics_event(&mut i, vec![]);
        i.push(event);
        if !i.state.sharing || i.executing.is_some() {
            return;
        }
        let grants = i.state.grants.clone();
        let mut expired = Vec::new();
        for task in &mut i.state.tasks {
            if task.job.state == JobState::Queued
                && task.job.requester != "owner"
                && !grants
                    .iter()
                    .any(|g| g.id == task.job.requester && !g.revoked && g.expires_at_ms > now_ms())
            {
                task.job.state = JobState::Cancelled;
                task.output = Some(json!({"error":"credential_expired_or_revoked"}));
                expired.push(task.job.id.clone());
            }
        }
        if !expired.is_empty() {
            if i.save("scheduler", "job.expire", "ok", json!({"jobs":expired}))
                .is_err()
            {
                return;
            }
            let snapshot = i.snapshot();
            i.push(CoreEvent::Snapshot { snapshot });
        }
        let task = i
            .state
            .tasks
            .iter_mut()
            .find(|t| t.job.state == JobState::Queued);
        match task {
            Some(t) => {
                t.job.state = JobState::Running;
                let work = (
                    t.job.id.clone(),
                    t.job.pod_id.clone(),
                    t.spec.clone(),
                    t.native.clone(),
                );
                let started = Instant::now();
                i.executing = Some(ExecutingJob {
                    id: work.0.clone(),
                    pod: work.1.clone(),
                    started,
                });
                if let Some(pod) = i.state.pods.iter_mut().find(|p| p.id == work.1) {
                    pod.state = PodState::Busy;
                }
                if i.save("scheduler", "job.start", "ok", json!({"job_id":work.0}))
                    .is_err()
                {
                    // `save` marks the runtime unavailable and rolls back the
                    // audit tail. Repair volatile scheduler state as well so a
                    // caller that is already holding a snapshot never sees a
                    // permanently Busy Pod or an occupied executor slot.
                    i.executing = None;
                    if let Some(pod) = i.state.pods.iter_mut().find(|p| p.id == work.1)
                        && pod.state == PodState::Busy
                    {
                        pod.state = PodState::Ready;
                    }
                    if let Some(task) = i.state.tasks.iter_mut().find(|t| t.job.id == work.0)
                        && task.job.state == JobState::Running
                    {
                        task.job.state = JobState::Failed;
                        task.output = Some(json!({"error":"scheduler_persist_failed"}));
                    }
                    return;
                }
                let snapshot = i.snapshot();
                i.push(CoreEvent::Snapshot { snapshot });
                Some((work, started))
            }
            None => None,
        }
    };
    if let Some(((id, pod_id, spec, native), started)) = work {
        let result: Result<(bool, Value)> = catch_unwind(AssertUnwindSafe(|| {
            if let Some(spec) = native {
                let setup = shared
                    .lock()
                    .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))
                    .and_then(|i| {
                        let pod = i.usable(&pod_id)?;
                        let used = i.volume(&pod_id)?.usage()?.0;
                        let quota = (pod.quota_gb * 1e9) as u64;
                        ensure!(used < quota, "storage quota exhausted");
                        Ok((i.state.pod_root.join(&pod.name), quota - used))
                    });
                setup.and_then(|(path, remaining)| {
                    let mut checked = std::time::Instant::now() - Duration::from_secs(1);
                    let mut last_cpu: Option<(u64, u64)> = None;
                    let output =
                        cet_sandbox::execute_native(&spec, &path, remaining, |progress| {
                            let Ok(mut i) = shared.lock() else {
                                return Some("runtime_unavailable".into());
                            };
                            if i.fault.is_some() || !i.state.sharing {
                                return Some("sharing_unavailable".into());
                            }
                            let Some(task) = i.state.tasks.iter().find(|t| t.job.id == id) else {
                                return Some("cancelled".into());
                            };
                            if task.job.state != JobState::Running {
                                return Some("cancelled".into());
                            }
                            if task.job.requester != "owner"
                                && !i.state.grants.iter().any(|g| {
                                    g.id == task.job.requester
                                        && !g.revoked
                                        && g.expires_at_ms > now_ms()
                                })
                            {
                                return Some("credential_expired_or_revoked".into());
                            }
                            if checked.elapsed() >= Duration::from_millis(250) {
                                checked = std::time::Instant::now();
                                let usage = i.refresh_usage(&pod_id);
                                if usage.is_err() {
                                    return Some("volume_integrity_or_entry_limit".into());
                                }
                                if i.pod(&pod_id).is_ok_and(|p| p.used_gb > p.quota_gb) {
                                    return Some("storage_quota".into());
                                }
                                if let Some(task) =
                                    i.state.tasks.iter_mut().find(|t| t.job.id == id)
                                {
                                    task.job.elapsed_s = started.elapsed().as_secs();
                                }
                                // Report only what the sandbox measured: the payload
                                // tree's RSS and accumulated CPU time. Idle Pods and
                                // in-process WASM jobs stay out of the event.
                                if let Some(rss) = progress.rss_bytes {
                                    let (prev_elapsed, prev_cpu) = last_cpu.unwrap_or((0, 0));
                                    let window = progress.elapsed_ms.saturating_sub(prev_elapsed);
                                    let cpu_delta = progress.cpu_ms.saturating_sub(prev_cpu);
                                    last_cpu = Some((progress.elapsed_ms, progress.cpu_ms));
                                    let cpu_pct = if window == 0 {
                                        0.0
                                    } else {
                                        cpu_delta as f64 * 100.0 / window as f64
                                    };
                                    let metrics = PodMetrics {
                                        id: pod_id.clone(),
                                        cpu_pct,
                                        mem_gb: rss as f64 / 1e9,
                                        gpu_mem_gb: 0.0,
                                    };
                                    // Also keep the reading in the snapshot, so a
                                    // remote workspace poll sees the same numbers.
                                    i.pod_metrics.insert(pod_id.clone(), metrics.clone());
                                    let event = metrics_event(&mut i, vec![metrics]);
                                    i.push(event);
                                }
                            }
                            None
                        })?;
                    Ok((output.success, serde_json::to_value(output)?))
                })
            } else if let Some(spec) = spec {
                let inputs = shared
                    .lock()
                    .map_err(|_| anyhow::anyhow!("runtime lock poisoned"))
                    .and_then(|i| stage_wasm_inputs(&i, &pod_id, &spec))?;
                let execution = cet_sandbox::execute_with_inputs(&spec, inputs)?;
                let mut value = json!({"value":execution.value});
                if spec.artifact_limit_bytes > 0 {
                    use base64::Engine;
                    value["artifact"] = json!({
                        "size_bytes": execution.artifact.len(),
                        "data_base64": base64::prelude::BASE64_STANDARD.encode(execution.artifact),
                    });
                }
                Ok((true, value))
            } else {
                Err(anyhow::anyhow!("missing task specification"))
            }
        }))
        .unwrap_or_else(|_| Err(anyhow::anyhow!("sandbox execution panicked")));
        let Ok(mut i) = shared.lock() else {
            return;
        };
        i.executing = None;
        // The payload tree is gone, so the last sample is history, not a live
        // reading. Do not let it linger in later snapshots.
        i.pod_metrics.remove(&pod_id);
        if i.fault.is_some() {
            return;
        }
        let valid_requesters: Vec<_> = i
            .state
            .grants
            .iter()
            .filter(|g| !g.revoked && g.expires_at_ms > now_ms())
            .map(|g| g.id.clone())
            .collect();
        let usage_ok = i.refresh_usage(&pod_id).is_ok()
            && i.pod(&pod_id).is_ok_and(|p| p.used_gb <= p.quota_gb);
        if let Some(pod) = i.state.pods.iter_mut().find(|p| p.id == pod_id) {
            if !usage_ok {
                pod.state = PodState::Paused;
                pod.throttle_reason = Some(
                    "Volume integrity or storage quota violation; owner inspection required".into(),
                );
            } else if pod.state == PodState::Busy {
                pod.state = PodState::Ready;
            }
        }
        let Some(t) = i.state.tasks.iter_mut().find(|t| t.job.id == id) else {
            return;
        };
        if t.job.state == JobState::Running
            && t.job.requester != "owner"
            && !valid_requesters.contains(&t.job.requester)
        {
            t.job.state = JobState::Cancelled;
            t.output = Some(json!({"error":"credential_expired_or_revoked"}));
        }
        if t.job.state == JobState::Running {
            t.job.elapsed_s = started.elapsed().as_secs();
            match result {
                Ok((success, mut value)) => {
                    let completed = success && usage_ok;
                    t.job.state = if completed {
                        JobState::Succeeded
                    } else {
                        JobState::Failed
                    };
                    if completed {
                        t.job.progress = Some(1.0);
                    }
                    if !usage_ok {
                        value["error"] = json!("volume_integrity_or_storage_quota");
                    }
                    if !completed && let Some(object) = value.as_object_mut() {
                        object.remove("artifact");
                    }
                    t.output = Some(value);
                }
                Err(e) => {
                    t.job.state = JobState::Failed;
                    t.output = Some(json!({"error":e.to_string()}));
                }
            }
        } else if t.output.is_none() {
            t.output = Some(match result {
                Ok((_, mut value)) => {
                    value["termination"] = json!("cancelled");
                    if let Some(object) = value.as_object_mut() {
                        object.remove("artifact");
                    }
                    value
                }
                Err(e) => json!({"error":e.to_string(),"termination":"cancelled"}),
            });
        }
        let outcome = if t.job.state == JobState::Succeeded {
            "ok"
        } else {
            "error"
        };
        let state = t.job.state;
        if i.save(
            "scheduler",
            "job.finish",
            outcome,
            json!({"job_id":id,"state":state}),
        )
        .is_ok()
        {
            let snapshot = i.snapshot();
            i.push(CoreEvent::Snapshot { snapshot });
        }
    }
}

#[cfg(test)]
mod input_rate_tests {
    use super::{Duration, InputRate, Instant};

    #[test]
    fn crossing_a_second_does_not_restore_an_entire_burst() {
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let mut rate = InputRate::default();
        assert!(rate.admit(start, 1));
        for _ in 0..9 {
            assert!(rate.admit(at(990), 64));
        }
        assert!(rate.admit(at(999), 23));
        assert!(!rate.admit(at(1000), 64));
        assert!(rate.admit(at(1000), 1));
        assert!(!rate.admit(at(1989), 1));
        for _ in 0..9 {
            assert!(rate.admit(at(1990), 64));
        }
        assert!(!rate.admit(at(1990), 1));
        assert!(rate.admit(at(2990), 1));
        assert_eq!(rate.recent, 1);
    }
}

#[cfg(test)]
mod duration_tests {
    use super::human_duration;

    #[test]
    fn prompts_use_the_coarsest_exact_unit() {
        assert_eq!(human_duration(172800), "2 天");
        assert_eq!(human_duration(7200), "2 小时");
        assert_eq!(human_duration(5400), "90 分钟");
        assert_eq!(human_duration(90), "90 秒");
        assert_eq!(human_duration(1), "1 秒");
    }
}

#[cfg(all(test, unix))]
mod anchor_tests {
    use super::anchor_with;
    use std::{ffi::OsString, fs::File, io, os::fd::OwnedFd};

    fn parts(path: &str) -> Vec<OsString> {
        path.split('/')
            .filter(|p| !p.is_empty())
            .map(OsString::from)
            .collect()
    }
    fn any_fd() -> OwnedFd {
        OwnedFd::from(File::open("/dev/null").unwrap())
    }
    fn denied() -> io::Error {
        io::Error::from_raw_os_error(libc::EACCES)
    }

    #[test]
    fn root_is_used_whenever_it_can_be_opened() {
        let mut tried = Vec::new();
        let (_, covered) = anchor_with(&parts("/data/data/app/files"), |p| {
            tried.push(p.to_owned());
            Ok(any_fd())
        })
        .unwrap();
        assert_eq!(covered, 0);
        assert_eq!(tried, vec![OsString::from("/")]);
    }

    #[test]
    fn a_sandbox_that_hides_the_ancestors_anchors_at_the_first_openable_one() {
        let mut tried = Vec::new();
        let (_, covered) = anchor_with(&parts("/data/data/app/files/cet"), |p| {
            tried.push(p.to_string_lossy().into_owned());
            if p.to_string_lossy().matches('/').count() < 3 && p != "/data/data/app" {
                Err(denied())
            } else {
                Ok(any_fd())
            }
        })
        .unwrap();
        // "/", "/data", "/data/data" are hidden; "/data/data/app" is ours.
        assert_eq!(covered, 3);
        assert_eq!(tried, ["/", "/data", "/data/data", "/data/data/app"]);
    }

    #[test]
    fn only_permission_errors_trigger_the_fallback() {
        for errno in [libc::ENOENT, libc::ELOOP, libc::ENOTDIR, libc::EIO] {
            let mut calls = 0;
            let result = anchor_with(&parts("/a/b/c"), |_| {
                calls += 1;
                Err(io::Error::from_raw_os_error(errno))
            });
            assert!(result.is_err(), "errno {errno}");
            assert_eq!(calls, 1, "errno {errno} must not be retried deeper");
        }
    }

    #[test]
    fn if_nothing_is_openable_the_denial_is_reported() {
        let error = anchor_with(&parts("/a/b"), |_| Err(denied())).unwrap_err();
        let text = format!("{error:#}");
        assert!(text.contains("anchor"), "{text}");
        assert!(
            text.contains("Permission denied") || text.contains("denied"),
            "{text}"
        );
    }
}

#[cfg(all(test, any(target_os = "linux", target_os = "android")))]
mod rename_tests {
    use super::rename_noreplace;
    use std::{ffi::CString, os::fd::AsRawFd};

    #[test]
    fn renames_atomically_and_never_replaces() {
        let dir = tempfile::tempdir().unwrap();
        let handle = std::fs::File::open(dir.path()).unwrap();
        std::fs::write(dir.path().join("a"), "first").unwrap();
        std::fs::write(dir.path().join("b"), "second").unwrap();
        let (a, b, c) = (
            CString::new("a").unwrap(),
            CString::new("b").unwrap(),
            CString::new("c").unwrap(),
        );
        let refused = rename_noreplace(handle.as_raw_fd(), &a, &b).unwrap_err();
        assert_eq!(refused.raw_os_error(), Some(libc::EEXIST));
        assert_eq!(
            std::fs::read_to_string(dir.path().join("b")).unwrap(),
            "second"
        );
        assert!(
            dir.path().join("a").exists(),
            "a failed rename keeps the source"
        );
        rename_noreplace(handle.as_raw_fd(), &a, &c).unwrap();
        assert!(!dir.path().join("a").exists());
        assert_eq!(
            std::fs::read_to_string(dir.path().join("c")).unwrap(),
            "first"
        );
    }
}

#[cfg(test)]
mod off_lock_tests {
    use super::*;
    use std::time::{Duration, Instant};

    fn logs_query() -> Query {
        Query::AppLogs {
            bundle_id: "com.apple.TextEdit".into(),
            minutes: 5,
            limit: 10,
            contains: None,
        }
    }

    #[test]
    fn a_slow_log_read_does_not_stall_other_requests() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let query = logs_query();
        std::thread::scope(|scope| {
            let slow = scope.spawn(|| {
                core.query_off_lock(
                    |_| Ok(Caller::Owner),
                    &query,
                    || {
                        std::thread::sleep(Duration::from_millis(1500));
                        Ok(json!({"lines": []}))
                    },
                )
            });
            std::thread::sleep(Duration::from_millis(200)); // the slow read is under way
            let started = Instant::now();
            let other = core.query(Query::Info);
            assert!(other.ok, "{other:?}");
            assert!(
                started.elapsed() < Duration::from_millis(700),
                "another query waited {:?} behind the log read",
                started.elapsed()
            );
            assert!(slow.join().unwrap().ok);
        });
    }

    #[test]
    fn the_work_never_runs_for_a_caller_who_is_not_allowed() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let ran = std::sync::atomic::AtomicBool::new(false);
        let tenant = Caller::Viewer("viewer".into());
        let result = core.query_off_lock(
            |_| Ok(tenant.clone()),
            &logs_query(),
            || {
                ran.store(true, std::sync::atomic::Ordering::SeqCst);
                Ok(json!({}))
            },
        );
        assert!(!result.ok);
        assert_eq!(result.error.unwrap().code, "forbidden");
        assert!(!ran.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[test]
    fn an_error_from_the_work_is_reported_as_a_failed_query() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let result = core.query_off_lock(
            |_| Ok(Caller::Owner),
            &logs_query(),
            || anyhow::bail!("读取日志超过时限"),
        );
        assert_eq!(result.error.unwrap().code, "query_failed");
    }
}
