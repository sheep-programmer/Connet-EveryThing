//! CET 核心引擎。
//!
//! 现在内置一张模拟网格（见 [`seed`]），对外接口与真实实现完全一致：
//! 以后把网络（iroh）、沙箱、指标采集一块块接进来，替换这里的内部状态，
//! 前端和 `cet-ffi` 都不用改。

use crate::{location, seed};

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use cet_api::*;
use serde::Deserialize;

pub use location::{LocationCheck, check_location};

/// 事件队列上限。前端长时间不取事件时丢弃最旧的，避免无限增长。
const MAX_QUEUED_EVENTS: usize = 512;
const MAX_LOG_EVENTS: usize = 500;

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct Config {
    /// 指标刷新间隔（毫秒）。0 表示不启动后台线程，由调用方手动 [`Engine::tick`]（测试用）。
    pub tick_ms: u64,
    /// 模拟数据的随机种子。
    pub seed: u64,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            tick_ms: 1000,
            seed: 7,
        }
    }
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// 很小的 xorshift 随机数，只用来生成模拟指标，不涉及任何安全用途。
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1)
    }
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    /// 0.0 ..< 1.0
    fn unit(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 / (1u64 << 53) as f64
    }
    /// 在 `v` 附近随机游走一步，并限制在 [lo, hi]。
    fn walk(&mut self, v: f64, step: f64, lo: f64, hi: f64) -> f64 {
        (v + (self.unit() - 0.5) * 2.0 * step).clamp(lo, hi)
    }
}

struct State {
    sharing: bool,
    nodes: Vec<Node>,
    jobs: Vec<Job>,
    approvals: Vec<Approval>,
    events: Vec<Event>, // 最新在前
    endpoints: Vec<Endpoint>,
    rtt_base: HashMap<String, u32>,
    rng: Rng,
}

struct Inner {
    state: Mutex<State>,
    queue: Mutex<VecDeque<CoreEvent>>,
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        // 锁中毒（某个线程在持锁时 panic）时仍然继续用里面的数据：状态是模拟数据，没有一致性风险。
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn push(&self, ev: CoreEvent) {
        let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        if q.len() >= MAX_QUEUED_EVENTS {
            q.pop_front();
        }
        q.push_back(ev);
    }
}

struct Ticker {
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

pub struct Engine {
    inner: Arc<Inner>,
    ticker: Option<Ticker>,
}

impl Engine {
    pub fn new(config: Config) -> Self {
        let now = now_ms();
        let seed = seed::build(now);
        let rtt_base = seed
            .nodes
            .iter()
            .filter_map(|n| n.path.rtt_ms.map(|r| (n.id.clone(), r)))
            .collect();
        let state = State {
            sharing: true,
            nodes: seed.nodes,
            jobs: seed.jobs,
            approvals: seed.approvals,
            events: seed.events,
            endpoints: seed.endpoints,
            rtt_base,
            rng: Rng::new(config.seed),
        };
        let inner = Arc::new(Inner {
            state: Mutex::new(state),
            queue: Mutex::new(VecDeque::new()),
        });

        let ticker = (config.tick_ms > 0).then(|| {
            let stop = Arc::new(AtomicBool::new(false));
            let stop2 = stop.clone();
            let inner2 = inner.clone();
            let period = Duration::from_millis(config.tick_ms);
            let handle = thread::Builder::new()
                .name("cet-core-tick".into())
                .spawn(move || {
                    while !stop2.load(Ordering::Relaxed) {
                        thread::park_timeout(period);
                        if stop2.load(Ordering::Relaxed) {
                            break;
                        }
                        tick_once(&inner2);
                    }
                })
                .expect("无法启动指标线程");
            Ticker {
                stop,
                handle: Some(handle),
            }
        });

        Engine { inner, ticker }
    }

    /// 推进一次指标（后台线程每个周期调用一次；`tick_ms = 0` 时由调用方驱动）。
    pub fn tick(&self) {
        tick_once(&self.inner);
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        if let Some(mut t) = self.ticker.take() {
            t.stop.store(true, Ordering::Relaxed);
            if let Some(h) = t.handle.take() {
                h.thread().unpark();
                let _ = h.join();
            }
        }
    }
}

// ---------------------------------------------------------------- 指标推进

fn tick_once(inner: &Inner) {
    let mut st = inner.state();
    let State {
        nodes,
        jobs,
        rng,
        rtt_base,
        ..
    } = &mut *st;

    let mut node_metrics = Vec::new();
    let mut pod_metrics = Vec::new();

    for n in nodes.iter_mut().filter(|n| n.online) {
        n.cpu = rng.walk(n.cpu, 2.5, 3.0, 97.0);
        n.mem = rng.walk(n.mem, 0.4, 10.0, 92.0);
        if let Some(g) = n.gpu {
            n.gpu = Some(rng.walk(g, 3.0, 20.0, 99.0));
        }
        if let (Some(used), Some(total)) = (n.gpu_mem_used_gb, n.gpu_mem_total_gb) {
            n.gpu_mem_used_gb = Some(rng.walk(used, 0.05, 1.0, total - 1.0));
        }
        if let Some(t) = n.temp_c {
            n.temp_c = Some(rng.walk(t, 0.4, 30.0, 90.0));
        }
        n.net_down_mbps = (n.net_down_mbps + (rng.unit() - 0.5) * 2.0).max(0.0);
        n.net_up_mbps = (n.net_up_mbps + (rng.unit() - 0.5)).max(0.0);
        if !n.is_self
            && let Some(base) = rtt_base.get(&n.id)
        {
            let jitter = (rng.next_u64() % 5) as i64 - 2;
            n.path.rtt_ms = Some((*base as i64 + jitter).max(1) as u32);
        }

        for p in n.pods.iter_mut() {
            if p.state == PodState::Busy {
                p.cpu_pct = (p.cpu_pct + (rng.unit() - 0.5) * 30.0).max(0.0);
                p.mem_gb = rng.walk(p.mem_gb, 0.1, 0.1, p.mem_quota_gb);
                if let Some(q) = p.gpu_mem_quota_gb {
                    p.gpu_mem_gb = rng.walk(p.gpu_mem_gb, 0.05, 0.5, q);
                }
            }
            pod_metrics.push(PodMetrics {
                id: p.id.clone(),
                cpu_pct: p.cpu_pct,
                mem_gb: p.mem_gb,
                gpu_mem_gb: p.gpu_mem_gb,
            });
        }

        node_metrics.push(NodeMetrics {
            id: n.id.clone(),
            cpu: n.cpu,
            mem: n.mem,
            gpu: n.gpu,
            gpu_mem_used_gb: n.gpu_mem_used_gb,
            temp_c: n.temp_c,
            net_down_mbps: n.net_down_mbps,
            net_up_mbps: n.net_up_mbps,
            rtt_ms: n.path.rtt_ms,
        });
    }

    let mut job_progress = Vec::new();
    for j in jobs.iter_mut() {
        if j.state == JobState::Running {
            j.elapsed_s += 1;
            if let Some(p) = j.progress
                && p < 0.99
            {
                j.progress = Some((p + 0.0004).min(0.99));
            }
            job_progress.push(JobProgress {
                id: j.id.clone(),
                elapsed_s: j.elapsed_s,
                progress: j.progress,
            });
        }
    }
    drop(st);

    inner.push(CoreEvent::Metrics {
        at_ms: now_ms(),
        nodes: node_metrics,
        pods: pod_metrics,
        jobs: job_progress,
    });
}

// ---------------------------------------------------------------- Core 实现

fn snapshot_of(st: &State) -> Snapshot {
    Snapshot {
        protocol_version: PROTOCOL_VERSION,
        generated_at_ms: now_ms(),
        sharing_enabled: st.sharing,
        nodes: st.nodes.clone(),
        jobs: st.jobs.clone(),
        approvals: st.approvals.clone(),
        events: st.events.clone(),
        endpoints: st.endpoints.clone(),
    }
}

fn log(
    st: &mut State,
    kind: EventKind,
    title: String,
    subtitle: Option<String>,
    severity: Severity,
    risk: Option<Risk>,
    node_id: Option<String>,
) {
    st.events.insert(
        0,
        Event {
            time_ms: now_ms(),
            kind,
            title,
            subtitle,
            severity,
            risk,
            node_id,
        },
    );
    st.events.truncate(MAX_LOG_EVENTS);
}

fn find_pod_mut<'a>(st: &'a mut State, id: &str) -> Option<&'a mut Pod> {
    st.nodes
        .iter_mut()
        .flat_map(|n| n.pods.iter_mut())
        .find(|p| p.id == id)
}

fn refresh_pod_states(st: &mut State) {
    if !st.sharing {
        return;
    }
    let active: Vec<String> = st
        .jobs
        .iter()
        .filter(|j| j.state.is_active())
        .map(|j| j.pod_id.clone())
        .collect();
    for n in st.nodes.iter_mut() {
        for p in n.pods.iter_mut() {
            if matches!(p.state, PodState::Busy | PodState::Ready) {
                p.state = if active.contains(&p.id) {
                    PodState::Busy
                } else {
                    PodState::Ready
                };
            }
        }
    }
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 40
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

impl Core for Engine {
    fn info(&self) -> CoreInfo {
        let os = std::env::consts::OS;
        let tiers = match os {
            "ios" => vec![IsolationTier::T0, IsolationTier::T1],
            "android" => vec![IsolationTier::T0, IsolationTier::T1, IsolationTier::T3],
            _ => vec![
                IsolationTier::T0,
                IsolationTier::T1,
                IsolationTier::T2,
                IsolationTier::T3,
            ],
        };
        CoreInfo {
            mode: "demo".into(),
            name: "cet-core".into(),
            version: env!("CARGO_PKG_VERSION").into(),
            protocol_version: PROTOCOL_VERSION,
            abi_version: ABI_VERSION,
            backend: "rust".into(),
            platform: os.into(),
            capabilities: Capabilities {
                screen_capture: true,
                input_injection: os != "ios",
                isolation_tiers: tiers,
                gpu: matches!(os, "macos" | "windows" | "linux"),
                pty: matches!(os, "windows" | "macos" | "linux"),
                clipboard: os != "ios",
                remote_desktop: true,
                semantic_control: matches!(os, "windows" | "macos" | "linux" | "android"),
                audio_capture: matches!(os, "windows" | "macos" | "linux" | "android"),
                background_host: matches!(os, "windows" | "macos" | "linux" | "android"),
            },
            note: Some("模拟网格：数据来自内置种子，指标由后台线程每秒生成".into()),
        }
    }

    fn snapshot(&self) -> Snapshot {
        snapshot_of(&self.inner.state())
    }

    fn poll_events(&self) -> Vec<CoreEvent> {
        let mut q = self.inner.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.drain(..).collect()
    }

    fn dispatch(&self, command: Command) -> CmdResult {
        let mut st = self.inner.state();
        let (result, changed) = apply(&mut st, command);
        if changed {
            let snap = snapshot_of(&st);
            drop(st);
            self.inner.push(CoreEvent::Snapshot { snapshot: snap });
        }
        result
    }
}

/// 执行一条命令。返回结果，以及是否改变了结构性状态（需要推送快照）。
fn apply(st: &mut State, command: Command) -> (CmdResult, bool) {
    match command {
        Command::Approve { id } => resolve_approval(st, &id, true),
        Command::Reject { id } => resolve_approval(st, &id, false),

        Command::RecallAll => {
            st.sharing = false;
            for n in st.nodes.iter_mut() {
                for p in n.pods.iter_mut() {
                    if matches!(p.state, PodState::Busy | PodState::Ready) {
                        p.state = PodState::Paused;
                    }
                }
            }
            for j in st.jobs.iter_mut() {
                if j.state == JobState::Running {
                    j.state = JobState::Throttled;
                }
            }
            log(
                st,
                EventKind::Security,
                "已收回全部算力".into(),
                Some("所有 Pod 已冻结，任务已暂停，可随时恢复".into()),
                Severity::Warning,
                Some(Risk::L2),
                None,
            );
            (CmdResult::ok(), true)
        }

        Command::ResumeSharing => {
            st.sharing = true;
            let active: Vec<String> = st
                .jobs
                .iter()
                .filter(|j| j.state.is_active())
                .map(|j| j.pod_id.clone())
                .collect();
            for n in st.nodes.iter_mut() {
                for p in n.pods.iter_mut() {
                    if p.state == PodState::Paused {
                        p.state = if active.contains(&p.id) {
                            PodState::Busy
                        } else {
                            PodState::Ready
                        };
                    }
                }
            }
            for j in st.jobs.iter_mut() {
                if j.state == JobState::Throttled {
                    j.state = JobState::Running;
                }
            }
            log(
                st,
                EventKind::Security,
                "已恢复共享算力".into(),
                None,
                Severity::Good,
                None,
                None,
            );
            (CmdResult::ok(), true)
        }

        Command::SetPodPaused { pod_id, paused } => {
            let Some(p) = find_pod_mut(st, &pod_id) else {
                return (not_found("Pod", &pod_id), false);
            };
            p.state = if paused {
                PodState::Paused
            } else {
                PodState::Ready
            };
            refresh_pod_states(st);
            (CmdResult::ok(), true)
        }

        Command::CreatePod {
            node_id,
            name,
            location,
            tier,
            quota_gb,
            net,
        } => create_pod(st, node_id, name, location, tier, quota_gb, net),

        Command::CancelJob { job_id } => {
            let Some(j) = st.jobs.iter_mut().find(|j| j.id == job_id) else {
                return (not_found("任务", &job_id), false);
            };
            if !j.state.is_active() {
                return (
                    CmdResult::err("conflict", format!("任务 {} 已经结束，不能取消", j.name)),
                    false,
                );
            }
            j.state = JobState::Cancelled;
            let (name, pod) = (j.name.clone(), j.pod_id.clone());
            let requester = j.requester.clone();
            refresh_pod_states(st);
            log(
                st,
                EventKind::Job,
                format!("已取消任务 {name}"),
                Some(format!("{pod} · 请求方 {requester}")),
                Severity::Warning,
                Some(Risk::L1),
                None,
            );
            (CmdResult::ok(), true)
        }

        Command::RevokeTenant { pod_id, tenant } => {
            let Some(p) = find_pod_mut(st, &pod_id) else {
                return (not_found("Pod", &pod_id), false);
            };
            let before = p.tenants.len();
            p.tenants.retain(|t| t.name != tenant);
            if p.tenants.len() == before {
                return (not_found("租户", &tenant), false);
            }
            log(
                st,
                EventKind::Security,
                format!("已撤销 {tenant} 对 {pod_id} 的授权"),
                Some("令牌已加入撤销列表，已断开该租户的会话".into()),
                Severity::Warning,
                Some(Risk::L3),
                None,
            );
            (CmdResult::ok(), true)
        }

        Command::ExtendTenant {
            pod_id,
            tenant,
            by_s,
        } => {
            let Some(p) = find_pod_mut(st, &pod_id) else {
                return (not_found("Pod", &pod_id), false);
            };
            let Some(t) = p.tenants.iter_mut().find(|t| t.name == tenant) else {
                return (not_found("租户", &tenant), false);
            };
            match t.expires_s {
                Some(e) => t.expires_s = Some(e + by_s),
                None => {
                    return (
                        CmdResult::err("conflict", format!("{tenant} 的授权长期有效，无需延期")),
                        false,
                    );
                }
            }
            (CmdResult::ok(), true)
        }

        Command::ResizePod { pod_id, quota_gb } => {
            let Some(p) = find_pod_mut(st, &pod_id) else {
                return (not_found("Pod", &pod_id), false);
            };
            if !quota_gb.is_finite() || quota_gb <= 0.0 || quota_gb > 4000.0 {
                return (
                    CmdResult::err("invalid_argument", "配额必须在 1 到 4000 GB 之间"),
                    false,
                );
            }
            if quota_gb < p.used_gb {
                return (
                    CmdResult::err(
                        "invalid_argument",
                        format!("配额不能小于已用的 {:.1} GB", p.used_gb),
                    ),
                    false,
                );
            }
            p.quota_gb = quota_gb;
            log(
                st,
                EventKind::Pod,
                format!("{pod_id} 配额调整为 {quota_gb:.0} GB"),
                None,
                Severity::Info,
                Some(Risk::L3),
                None,
            );
            (CmdResult::ok(), true)
        }

        Command::SnapshotPod { pod_id } => {
            let Some(p) = find_pod_mut(st, &pod_id) else {
                return (not_found("Pod", &pod_id), false);
            };
            p.snapshots += 1;
            let n = p.snapshots;
            log(
                st,
                EventKind::Pod,
                format!("{pod_id} 已创建快照 #{n}"),
                None,
                Severity::Good,
                Some(Risk::L1),
                None,
            );
            (CmdResult::ok(), true)
        }

        Command::DestroyPod { pod_id } => {
            let mut removed: Option<Pod> = None;
            for n in st.nodes.iter_mut() {
                if let Some(i) = n.pods.iter().position(|p| p.id == pod_id) {
                    removed = Some(n.pods.remove(i));
                    break;
                }
            }
            let Some(p) = removed else {
                return (not_found("Pod", &pod_id), false);
            };
            st.jobs.retain(|j| j.pod_id != pod_id);
            log(
                st,
                EventKind::Pod,
                format!("已销毁 Pod {pod_id}"),
                Some(format!("{:.1} GB 数据已清除", p.used_gb)),
                Severity::Serious,
                Some(Risk::L4),
                Some(p.node_id),
            );
            (CmdResult::ok(), true)
        }

        Command::CreateDirectory { .. }
        | Command::WriteFile { .. }
        | Command::DeleteFile { .. }
        | Command::RenameFile { .. }
        | Command::BeginUpload { .. }
        | Command::WriteUploadChunk { .. }
        | Command::WriteUploadChunks { .. }
        | Command::CompleteUpload { .. }
        | Command::AbortUpload { .. }
        | Command::SubmitJob { .. }
        | Command::SubmitNativeJob { .. }
        | Command::IssueToken { .. }
        | Command::IssueClusterToken { .. }
        | Command::SetTenantPermissions { .. }
        | Command::RevokeToken { .. }
        | Command::CreatePairInvite { .. }
        | Command::RevokePairInvite { .. }
        | Command::AppLaunch { .. }
        | Command::AppUiAct { .. }
        | Command::TerminalOpen { .. }
        | Command::TerminalWrite { .. }
        | Command::TerminalResize { .. }
        | Command::TerminalClose { .. }
        | Command::RemoteViewOpen
        | Command::RemoteViewClose { .. }
        | Command::RemoteInputEnable { .. }
        | Command::RemoteInput { .. }
        | Command::ModelImport { .. }
        | Command::ModelRemove { .. }
        | Command::ClusterPlan { .. }
        | Command::ClusterStart { .. }
        | Command::ClusterStop { .. }
        | Command::JoinCluster { .. }
        | Command::StagePrepare { .. }
        | Command::StageLoad { .. }
        | Command::StageWarm { .. }
        | Command::StageStop { .. }
        | Command::AlertSet { .. }
        | Command::AlertRemove { .. }
        | Command::CreateCapsule { .. } => (
            CmdResult::err("unsupported", "演示模式不执行真实后端操作"),
            false,
        ),
        Command::CheckLocation { path } => {
            let check = check_location(&path);
            let data = serde_json::to_value(&check).unwrap_or(serde_json::Value::Null);
            (CmdResult::ok_with(data), false)
        }
    }
}

fn not_found(what: &str, id: &str) -> CmdResult {
    CmdResult::err("not_found", format!("找不到{what}：{id}"))
}

fn resolve_approval(st: &mut State, id: &str, approve: bool) -> (CmdResult, bool) {
    let Some(i) = st.approvals.iter().position(|a| a.id == id) else {
        return (not_found("审批请求", id), false);
    };
    let a = st.approvals.remove(i);
    if a.expires_at_ms < now_ms() {
        // 已过期的请求不能再批准，只能被清理
        log(
            st,
            EventKind::Approval,
            format!(
                "审批请求已过期：{} 在 {} 上{}",
                a.who, a.target_node, a.action
            ),
            None,
            Severity::Warning,
            Some(a.risk),
            None,
        );
        let msg = if approve {
            "审批请求已过期，已自动拒绝"
        } else {
            "审批请求已过期"
        };
        return (
            if approve {
                CmdResult::err("expired", msg)
            } else {
                CmdResult::ok()
            },
            true,
        );
    }
    if approve {
        log(
            st,
            EventKind::Approval,
            format!("已批准：{} 在 {} 上{}", a.who, a.target_node, a.action),
            Some(format!("一次性授权 · {}", a.tool)),
            Severity::Good,
            Some(a.risk),
            None,
        );
    } else {
        log(
            st,
            EventKind::Approval,
            format!("已拒绝：{} 在 {} 上{}", a.who, a.target_node, a.action),
            Some("已通知调用方，AI 会改用其他方式".into()),
            Severity::Warning,
            Some(a.risk),
            None,
        );
    }
    (CmdResult::ok(), true)
}

fn create_pod(
    st: &mut State,
    node_id: String,
    name: String,
    location: String,
    tier: IsolationTier,
    quota_gb: f64,
    net: NetPolicy,
) -> (CmdResult, bool) {
    let Some(node) = st.nodes.iter().find(|n| n.id == node_id) else {
        return (not_found("设备", &node_id), false);
    };
    if !node.online {
        return (
            CmdResult::err(
                "conflict",
                format!("{} 当前离线，不能在上面创建 Pod", node.name),
            ),
            false,
        );
    }
    if !valid_name(&name) {
        return (
            CmdResult::err(
                "invalid_argument",
                "Pod 名称只能包含字母、数字、短横线和下划线，长度 1 到 40",
            ),
            false,
        );
    }
    if node.pods.iter().any(|p| p.name == name) {
        return (
            CmdResult::err(
                "conflict",
                format!("{} 上已经有名为 {name} 的 Pod", node.name),
            ),
            false,
        );
    }
    if !quota_gb.is_finite() || !(1.0..=4000.0).contains(&quota_gb) {
        return (
            CmdResult::err("invalid_argument", "配额必须在 1 到 4000 GB 之间"),
            false,
        );
    }
    if !node.isolation_tiers.contains(&tier) {
        return (
            CmdResult::err(
                "unsupported_tier",
                format!(
                    "{} 不支持隔离级别 {:?}；它支持：{:?}",
                    node.name, tier, node.isolation_tiers
                ),
            ),
            false,
        );
    }
    let check = check_location(&location);
    if !check.ok {
        let data = serde_json::to_value(&check).unwrap_or(serde_json::Value::Null);
        let mut r = CmdResult::err(
            "unsafe_location",
            format!("这个位置不能用来创建 Pod：{}", check.failure_summary()),
        );
        r.data = Some(data);
        return (r, false);
    }

    let node_name = node.name.clone();
    let pod = Pod {
        id: format!("{node_id}/{name}"),
        node_id: node_id.clone(),
        name: name.clone(),
        tier,
        state: PodState::Ready,
        used_gb: 0.0,
        quota_gb,
        cpu_cores: 2,
        mem_quota_gb: 4.0,
        gpu_mem_quota_gb: None,
        measured: true,
        cpu_pct: 0.0,
        mem_gb: 0.0,
        gpu_mem_gb: 0.0,
        net,
        tenants: vec![],
        throttle_reason: None,
        snapshots: 0,
        file_count: 0,
        degraded: vec![],
        template: None,
        biggest: vec![],
        volume_mode: "image".into(),
        expires_at_ms: None,
    };
    if let Some(n) = st.nodes.iter_mut().find(|n| n.id == node_id) {
        n.pods.push(pod);
    }
    log(
        st,
        EventKind::Pod,
        format!("{node_name} · 创建 Pod {name}"),
        Some(format!(
            "{tier:?} · {quota_gb:.0} GB · {net:?} · {location}"
        )),
        Severity::Info,
        Some(Risk::L3),
        Some(node_id),
    );
    (CmdResult::ok(), true)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn engine() -> Engine {
        Engine::new(Config {
            tick_ms: 0,
            seed: 1,
        })
    }

    fn ok(r: &CmdResult) {
        assert!(r.ok, "期望成功，实际: {:?}", r.error);
    }

    fn code(r: &CmdResult) -> &str {
        r.error.as_ref().map(|e| e.code.as_str()).unwrap_or("")
    }

    #[test]
    fn snapshot_has_the_seed_mesh() {
        let s = engine().snapshot();
        assert_eq!(s.protocol_version, PROTOCOL_VERSION);
        assert_eq!(s.nodes.len(), 6);
        assert_eq!(s.nodes.iter().flat_map(|n| &n.pods).count(), 4);
        assert_eq!(s.approvals.len(), 2);
        assert!(s.sharing_enabled);
        // 事件按时间倒序
        assert!(s.events.windows(2).all(|w| w[0].time_ms >= w[1].time_ms));
    }

    #[test]
    fn ios_nodes_are_not_controllable_and_have_fewer_tiers() {
        let s = engine().snapshot();
        let pad = s.nodes.iter().find(|n| n.id == "pad").unwrap();
        assert!(!pad.can_be_controlled);
        assert_eq!(
            pad.isolation_tiers,
            vec![IsolationTier::T0, IsolationTier::T1]
        );
    }

    #[test]
    fn tick_emits_metrics_and_moves_running_jobs() {
        let e = engine();
        let before = e
            .snapshot()
            .jobs
            .iter()
            .find(|j| j.id == "job-123")
            .unwrap()
            .elapsed_s;
        e.tick();
        e.tick();
        let events = e.poll_events();
        assert_eq!(events.len(), 2);
        match &events[1] {
            CoreEvent::Metrics {
                nodes, pods, jobs, ..
            } => {
                assert_eq!(nodes.len(), 5, "离线设备不上报指标");
                assert_eq!(pods.len(), 4);
                assert!(jobs.iter().any(|j| j.id == "job-123"));
            }
            other => panic!("不是指标事件: {other:?}"),
        }
        let after = e
            .snapshot()
            .jobs
            .iter()
            .find(|j| j.id == "job-123")
            .unwrap()
            .elapsed_s;
        assert_eq!(after, before + 2);
        assert!(e.poll_events().is_empty(), "事件取走后队列应为空");
    }

    #[test]
    fn metrics_stay_in_bounds_over_many_ticks() {
        let e = engine();
        for _ in 0..2000 {
            e.tick();
        }
        for n in e.snapshot().nodes.iter().filter(|n| n.online) {
            assert!((0.0..=100.0).contains(&n.cpu), "{} cpu {}", n.id, n.cpu);
            assert!((0.0..=100.0).contains(&n.mem));
            assert!(n.net_down_mbps >= 0.0 && n.net_up_mbps >= 0.0);
            for p in &n.pods {
                assert!(p.mem_gb <= p.mem_quota_gb + 1e-9);
            }
        }
    }

    #[test]
    fn event_queue_is_bounded() {
        let e = engine();
        for _ in 0..(MAX_QUEUED_EVENTS + 100) {
            e.tick();
        }
        assert_eq!(e.poll_events().len(), MAX_QUEUED_EVENTS);
    }

    #[test]
    fn approve_removes_request_logs_and_pushes_snapshot() {
        let e = engine();
        ok(&e.dispatch(Command::Approve {
            id: "req-77c1".into(),
        }));
        let s = e.snapshot();
        assert_eq!(s.approvals.len(), 1);
        assert!(s.events[0].title.contains("已批准"));
        let evs = e.poll_events();
        assert!(matches!(evs.last(), Some(CoreEvent::Snapshot { .. })));
        assert_eq!(
            code(&e.dispatch(Command::Approve {
                id: "req-77c1".into()
            })),
            "not_found"
        );
    }

    #[test]
    fn recall_all_freezes_everything_and_resume_restores() {
        let e = engine();
        ok(&e.dispatch(Command::RecallAll));
        let s = e.snapshot();
        assert!(!s.sharing_enabled);
        assert!(
            s.nodes
                .iter()
                .flat_map(|n| &n.pods)
                .all(|p| p.state == PodState::Paused)
        );
        assert!(s.jobs.iter().all(|j| j.state != JobState::Running));
        ok(&e.dispatch(Command::ResumeSharing));
        let s = e.snapshot();
        assert!(s.sharing_enabled);
        assert!(
            s.nodes
                .iter()
                .flat_map(|n| &n.pods)
                .all(|p| p.state != PodState::Paused)
        );
        assert!(s.jobs.iter().any(|j| j.state == JobState::Running));
    }

    #[test]
    fn create_pod_validates_everything() {
        let e = engine();
        let create = |node: &str, name: &str, loc: &str, tier, quota| {
            e.dispatch(Command::CreatePod {
                node_id: node.into(),
                name: name.into(),
                location: loc.into(),
                tier,
                quota_gb: quota,
                net: NetPolicy::None,
            })
        };
        assert_eq!(
            code(&create("ghost", "x", "~/CET-Pods", IsolationTier::T1, 10.0)),
            "not_found"
        );
        assert_eq!(
            code(&create("mini", "x", "~/CET-Pods", IsolationTier::T1, 10.0)),
            "conflict",
            "离线设备"
        );
        assert_eq!(
            code(&create(
                "desk",
                "bad name",
                "~/CET-Pods",
                IsolationTier::T1,
                10.0
            )),
            "invalid_argument"
        );
        assert_eq!(
            code(&create("desk", "ml", "~/CET-Pods", IsolationTier::T1, 10.0)),
            "conflict",
            "重名"
        );
        assert_eq!(
            code(&create("desk", "x", "~/CET-Pods", IsolationTier::T1, 0.0)),
            "invalid_argument"
        );
        assert_eq!(
            code(&create(
                "desk",
                "x",
                "~/CET-Pods",
                IsolationTier::T1,
                f64::NAN
            )),
            "invalid_argument"
        );
        assert_eq!(
            code(&create("pad", "x", "~/CET-Pods", IsolationTier::T2, 10.0)),
            "unsupported_tier"
        );

        let r = create("desk", "x", "/etc", IsolationTier::T1, 10.0);
        assert_eq!(code(&r), "unsafe_location");
        assert!(r.data.is_some(), "应带上逐项检查结果");

        ok(&create(
            "desk",
            "sandbox",
            "~/CET-Pods",
            IsolationTier::T1,
            10.0,
        ));
        let s = e.snapshot();
        assert!(
            s.nodes
                .iter()
                .find(|n| n.id == "desk")
                .unwrap()
                .pods
                .iter()
                .any(|p| p.id == "desk/sandbox")
        );
    }

    #[test]
    fn job_cancel_updates_pod_state() {
        let e = engine();
        ok(&e.dispatch(Command::CancelJob {
            job_id: "job-125".into(),
        }));
        let s = e.snapshot();
        let pod = s
            .nodes
            .iter()
            .flat_map(|n| &n.pods)
            .find(|p| p.id == "air/agent-box")
            .unwrap();
        assert_eq!(pod.state, PodState::Ready, "没有活动任务的 Pod 回到就绪");
        assert_eq!(
            code(&e.dispatch(Command::CancelJob {
                job_id: "job-125".into()
            })),
            "conflict"
        );
        assert_eq!(
            code(&e.dispatch(Command::CancelJob {
                job_id: "nope".into()
            })),
            "not_found"
        );
    }

    #[test]
    fn tenants_can_be_extended_and_revoked() {
        let e = engine();
        ok(&e.dispatch(Command::ExtendTenant {
            pod_id: "desk/friend-tmp".into(),
            tenant: "朋友 Lin".into(),
            by_s: 3600,
        }));
        let s = e.snapshot();
        let t = &s
            .nodes
            .iter()
            .flat_map(|n| &n.pods)
            .find(|p| p.id == "desk/friend-tmp")
            .unwrap()
            .tenants[0];
        assert_eq!(t.expires_s, Some(6_120 + 3_600));
        // 长期有效的授权不能延期
        assert_eq!(
            code(&e.dispatch(Command::ExtendTenant {
                pod_id: "nas/backup".into(),
                tenant: "台式机 desk".into(),
                by_s: 60
            })),
            "conflict"
        );

        ok(&e.dispatch(Command::RevokeTenant {
            pod_id: "desk/friend-tmp".into(),
            tenant: "朋友 Lin".into(),
        }));
        assert_eq!(
            code(&e.dispatch(Command::RevokeTenant {
                pod_id: "desk/friend-tmp".into(),
                tenant: "朋友 Lin".into()
            })),
            "not_found"
        );
    }

    #[test]
    fn resize_cannot_go_below_used() {
        let e = engine();
        assert_eq!(
            code(&e.dispatch(Command::ResizePod {
                pod_id: "nas/backup".into(),
                quota_gb: 100.0
            })),
            "invalid_argument"
        );
        ok(&e.dispatch(Command::ResizePod {
            pod_id: "nas/backup".into(),
            quota_gb: 600.0,
        }));
        let s = e.snapshot();
        assert_eq!(
            s.nodes
                .iter()
                .flat_map(|n| &n.pods)
                .find(|p| p.id == "nas/backup")
                .unwrap()
                .quota_gb,
            600.0
        );
    }

    #[test]
    fn destroy_removes_pod_and_its_jobs() {
        let e = engine();
        ok(&e.dispatch(Command::DestroyPod {
            pod_id: "desk/friend-tmp".into(),
        }));
        let s = e.snapshot();
        assert!(
            s.nodes
                .iter()
                .flat_map(|n| &n.pods)
                .all(|p| p.id != "desk/friend-tmp")
        );
        ok(&e.dispatch(Command::DestroyPod {
            pod_id: "nas/backup".into(),
        }));
        assert!(e.snapshot().jobs.iter().all(|j| j.pod_id != "nas/backup"));
        assert_eq!(
            code(&e.dispatch(Command::DestroyPod {
                pod_id: "nas/backup".into()
            })),
            "not_found"
        );
    }

    #[test]
    fn check_location_returns_items_without_changing_state() {
        let e = engine();
        let r = e.dispatch(Command::CheckLocation {
            path: "~/.ssh".into(),
        });
        ok(&r);
        let c: LocationCheck = serde_json::from_value(r.data.unwrap()).unwrap();
        assert!(!c.ok);
        assert!(e.poll_events().is_empty(), "只读命令不应推送快照");
    }

    #[test]
    fn snapshot_json_round_trips() {
        let s = engine().snapshot();
        let json = serde_json::to_string(&s).unwrap();
        let back: Snapshot = serde_json::from_str(&json).unwrap();
        assert_eq!(back.nodes.len(), s.nodes.len());
        assert_eq!(back.approvals, s.approvals);
    }

    #[test]
    fn background_ticker_runs_and_stops_cleanly() {
        let e = Engine::new(Config {
            tick_ms: 20,
            seed: 3,
        });
        thread::sleep(Duration::from_millis(120));
        assert!(!e.poll_events().is_empty(), "后台线程应当产生指标事件");
        drop(e); // join 不应卡住
    }
}
