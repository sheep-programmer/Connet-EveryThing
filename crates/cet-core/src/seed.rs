//! 模拟网格的初始数据：6 台设备、4 个 Pod、6 个任务、2 个待审批、10 条事件、3 个推理端点。
//! 与 Dart 端的 `MockMeshRepository` 保持同一份内容，方便对照两条路径的界面表现。

use std::collections::BTreeMap;

use cet_api::*;

pub struct Seed {
    pub nodes: Vec<Node>,
    pub jobs: Vec<Job>,
    pub approvals: Vec<Approval>,
    pub events: Vec<Event>,
    pub endpoints: Vec<Endpoint>,
}

fn path(kind: PathKind, rtt: Option<u32>) -> PathInfo {
    PathInfo {
        kind,
        rtt_ms: rtt,
        loss_pct: 0.0,
        bandwidth_mbps: None,
        via: None,
        standby: vec![],
        nat_self: "EIM".into(),
        nat_peer: "EIM".into(),
        switches_last_hour: 0,
        why_not_direct: None,
    }
}

fn node(
    id: &str,
    name: &str,
    os: OsKind,
    os_version: &str,
    kind: DeviceKind,
    hardware: &str,
    p: PathInfo,
) -> Node {
    use IsolationTier::*;
    let tiers = match os {
        OsKind::Ios | OsKind::Ipados => vec![T0, T1],
        OsKind::Android => vec![T0, T1, T3],
        _ => vec![T0, T1, T2, T3],
    };
    Node {
        id: id.into(),
        name: name.into(),
        os,
        os_version: os_version.into(),
        kind,
        online: true,
        path: p,
        hardware: hardware.into(),
        cpu_model: None,
        mem_total_gb: None,
        cpu: 0.0,
        mem: 0.0,
        gpu: None,
        gpu_mem_used_gb: None,
        gpu_mem_total_gb: None,
        temp_c: None,
        charging: None,
        battery: None,
        net_down_mbps: 0.0,
        net_up_mbps: 0.0,
        pods: vec![],
        last_seen_s: None,
        is_self: false,
        can_be_controlled: !matches!(os, OsKind::Ios | OsKind::Ipados),
        governor: None,
        isolation_tiers: tiers,
    }
}

fn tenant(
    name: &str,
    role: &str,
    expires_s: Option<u64>,
    last_active_s: Option<u64>,
    fp: &str,
) -> Tenant {
    Tenant {
        name: name.into(),
        role: role.into(),
        expires_s,
        last_active_s,
        token_fingerprint: Some(fp.into()),
        permissions: None,
        capsule: false,
    }
}

#[allow(clippy::too_many_arguments)]
fn pod(
    node_id: &str,
    name: &str,
    tier: IsolationTier,
    state: PodState,
    used_gb: f64,
    quota_gb: f64,
    cpu_cores: u32,
    mem_quota_gb: f64,
) -> Pod {
    Pod {
        id: format!("{node_id}/{name}"),
        node_id: node_id.into(),
        name: name.into(),
        tier,
        state,
        used_gb,
        quota_gb,
        cpu_cores,
        mem_quota_gb,
        gpu_mem_quota_gb: None,
        measured: false,
        cpu_pct: 0.0,
        mem_gb: 0.0,
        gpu_mem_gb: 0.0,
        net: NetPolicy::None,
        tenants: vec![],
        throttle_reason: None,
        snapshots: 0,
        file_count: 0,
        degraded: vec![],
        template: None,
        biggest: vec![],
        volume_mode: "image".into(),
        expires_at_ms: None,
    }
}

fn big(path: &str, gb: f64) -> BigFile {
    BigFile {
        path: path.into(),
        gb,
    }
}

#[allow(clippy::too_many_arguments)]
fn job(
    id: &str,
    name: &str,
    pod_id: &str,
    state: JobState,
    progress: Option<f64>,
    elapsed_s: u64,
    eta_s: Option<u64>,
    requester: &str,
    command: Option<&str>,
) -> Job {
    Job {
        id: id.into(),
        name: name.into(),
        pod_id: pod_id.into(),
        state,
        progress,
        elapsed_s,
        eta_s,
        requester: requester.into(),
        command: command.map(Into::into),
    }
}

#[allow(clippy::too_many_arguments)]
fn event(
    now_ms: i64,
    minutes_ago: i64,
    kind: EventKind,
    title: &str,
    subtitle: Option<&str>,
    severity: Severity,
    risk: Option<Risk>,
    node_id: Option<&str>,
) -> Event {
    Event {
        time_ms: now_ms - minutes_ago * 60_000,
        kind,
        title: title.into(),
        subtitle: subtitle.map(Into::into),
        severity,
        risk,
        node_id: node_id.map(Into::into),
    }
}

pub fn build(now_ms: i64) -> Seed {
    use IsolationTier::*;

    // ---- air（本机）
    let mut air = node(
        "air",
        "笔记本 air",
        OsKind::Macos,
        "macOS 26",
        DeviceKind::Laptop,
        "MacBook Air · M4 · 24 GB",
        path(PathKind::Lan, Some(1)),
    );
    air.is_self = true;
    air.cpu_model = Some("Apple M4 (10 核)".into());
    air.mem_total_gb = Some(24.0);
    air.cpu = 9.0;
    air.mem = 44.0;
    air.charging = Some(true);
    air.battery = Some(0.82);
    air.temp_c = Some(41.0);
    air.net_down_mbps = 1.2;
    air.net_up_mbps = 0.3;
    let mut agent_box = pod("air", "agent-box", T3, PodState::Busy, 12.4, 80.0, 4, 8.0);
    agent_box.measured = true;
    agent_box.cpu_pct = 180.0;
    agent_box.mem_gb = 3.2;
    agent_box.net = NetPolicy::Allowlist;
    agent_box.snapshots = 3;
    agent_box.file_count = 20_418;
    agent_box.template = Some("agent-box".into());
    agent_box.tenants = vec![tenant(
        "Claude Code",
        "算力租户",
        None,
        Some(12),
        "b1sc1f4a609e",
    )];
    agent_box.biggest = vec![big("repos/connet-everything", 4.8), big(".cache/uv", 3.1)];
    air.pods = vec![agent_box];

    // ---- desk
    let mut desk = node(
        "desk",
        "工作站 desk",
        OsKind::Windows,
        "Windows 11",
        DeviceKind::Desktop,
        "RTX 4090 · 24 GB 显存 · 64 GB 内存",
        PathInfo {
            kind: PathKind::Ipv6,
            rtt_ms: Some(18),
            loss_pct: 0.2,
            bandwidth_mbps: Some(412.0),
            via: None,
            standby: vec![
                StandbyPath {
                    kind: PathKind::PeerRelay,
                    rtt_ms: 31,
                    via: Some("nas".into()),
                },
                StandbyPath {
                    kind: PathKind::Relay,
                    rtt_ms: 46,
                    via: Some("relay-sh".into()),
                },
            ],
            nat_self: "EIM / APDF".into(),
            nat_peer: "EDM-顺序 / APDF".into(),
            switches_last_hour: 2,
            why_not_direct: None,
        },
    );
    desk.cpu_model = Some("AMD Ryzen 9 7950X (16 核)".into());
    desk.mem_total_gb = Some(64.0);
    desk.cpu = 52.0;
    desk.mem = 71.0;
    desk.gpu = Some(88.0);
    desk.gpu_mem_used_gb = Some(13.0);
    desk.gpu_mem_total_gb = Some(24.0);
    desk.temp_c = Some(67.0);
    desk.charging = Some(true);
    desk.net_down_mbps = 18.0;
    desk.net_up_mbps = 4.1;
    let mut ml = pod("desk", "ml", T2, PodState::Busy, 41.2, 200.0, 8, 24.0);
    ml.gpu_mem_quota_gb = Some(16.0);
    ml.measured = true;
    ml.cpu_pct = 612.0;
    ml.mem_gb = 14.1;
    ml.gpu_mem_gb = 13.0;
    ml.net = NetPolicy::Allowlist;
    ml.snapshots = 5;
    ml.file_count = 183_204;
    ml.template = Some("python-ml".into());
    ml.tenants = vec![tenant(
        "笔记本 air",
        "算力租户",
        Some(68 * 86_400),
        Some(60),
        "b1sc940e34",
    )];
    ml.biggest = vec![
        big("models/qwen3-32b.gguf", 19.8),
        big("data/train.jsonl", 8.4),
        big(".cache/hf", 6.7),
    ];
    let mut friend = pod("desk", "friend-tmp", T3, PodState::Ready, 6.4, 50.0, 4, 8.0);
    friend.snapshots = 1;
    friend.file_count = 2_210;
    friend.template = Some("ephemeral".into());
    friend.tenants = vec![tenant(
        "朋友 Lin",
        "一次性分享",
        Some(6_120),
        Some(540),
        "b1scfb985a",
    )];
    desk.pods = vec![ml, friend];

    // ---- nas
    let mut nas = node("nas", "存储 nas", OsKind::Linux, "Debian 13", DeviceKind::Nas, "Intel N100 · 16 GB · 4 × 8 TB", PathInfo {
        kind: PathKind::Relay,
        rtt_ms: Some(46),
        loss_pct: 0.6,
        bandwidth_mbps: Some(38.0),
        via: Some("relay-sh".into()),
        standby: vec![],
        nat_self: "EDM-随机 / ADF".into(),
        nat_peer: "EDM-随机 / APDF".into(),
        switches_last_hour: 0,
        why_not_direct: Some(
            "双方都在对称 NAT（地址相关映射）后面，打洞成功率接近 0。检查两端路由器是否开启了 IPv6，或者在这台 NAS 上开启 UPnP / 端口映射，通常就能升级为直连。".into(),
        ),
    });
    nas.cpu_model = Some("Intel N100 (4 核)".into());
    nas.mem_total_gb = Some(16.0);
    nas.cpu = 8.0;
    nas.mem = 32.0;
    nas.temp_c = Some(48.0);
    nas.charging = Some(true);
    nas.net_down_mbps = 2.2;
    nas.net_up_mbps = 11.6;
    let mut backup = pod("nas", "backup", T0, PodState::Busy, 364.0, 400.0, 1, 1.0);
    backup.measured = true;
    backup.cpu_pct = 14.0;
    backup.mem_gb = 0.3;
    backup.snapshots = 14;
    backup.file_count = 912_330;
    backup.template = Some("static-storage".into());
    backup.volume_mode = "dir".into();
    backup.tenants = vec![
        tenant("台式机 desk", "算力租户", None, Some(1_860), "b1scf9152f1"),
        tenant("手机 phone", "算力租户", None, Some(18_000), "b1sc11a156c"),
    ];
    backup.biggest = vec![
        big("photos/2025", 118.0),
        big("timemachine/air.sparsebundle", 96.5),
    ];
    nas.pods = vec![backup];

    // ---- phone / pad / mini
    let mut phone = node(
        "phone",
        "手机 phone",
        OsKind::Android,
        "Android 16",
        DeviceKind::Phone,
        "Pixel 10 Pro · 16 GB",
        PathInfo {
            kind: PathKind::Direct,
            rtt_ms: Some(38),
            loss_pct: 1.1,
            bandwidth_mbps: Some(92.0),
            nat_self: "EDM-顺序".into(),
            nat_peer: "EIM".into(),
            ..path(PathKind::Direct, Some(38))
        },
    );
    phone.cpu_model = Some("Tensor G5".into());
    phone.mem_total_gb = Some(16.0);
    phone.cpu = 14.0;
    phone.mem = 58.0;
    phone.temp_c = Some(36.0);
    phone.charging = Some(false);
    phone.battery = Some(0.64);
    phone.net_down_mbps = 0.8;
    phone.net_up_mbps = 0.2;

    let mut pad = node(
        "pad",
        "平板 pad",
        OsKind::Ipados,
        "iPadOS 27",
        DeviceKind::Tablet,
        "iPad Pro 13″ · M5",
        path(PathKind::Lan, Some(3)),
    );
    pad.cpu_model = Some("Apple M5".into());
    pad.mem_total_gb = Some(16.0);
    pad.cpu = 6.0;
    pad.mem = 39.0;
    pad.charging = Some(false);
    pad.battery = Some(0.41);
    pad.temp_c = Some(33.0);

    let mut mini = node(
        "mini",
        "Mac mini",
        OsKind::Macos,
        "macOS 26",
        DeviceKind::Desktop,
        "Mac mini · M4 Pro · 48 GB",
        path(PathKind::Offline, None),
    );
    mini.online = false;
    mini.last_seen_s = Some(3 * 3600);

    let nodes = vec![air, desk, nas, phone, pad, mini];

    let jobs = vec![
        job(
            "job-123",
            "finetune-lora",
            "desk/ml",
            JobState::Running,
            Some(0.62),
            2_470,
            Some(1_500),
            "笔记本 air",
            Some("python train.py --epochs 3"),
        ),
        job(
            "job-124",
            "embed-index",
            "desk/ml",
            JobState::Queued,
            None,
            0,
            None,
            "Claude Code",
            Some("python embed.py --src docs/"),
        ),
        job(
            "job-120",
            "nightly-backup",
            "nas/backup",
            JobState::Running,
            Some(0.4),
            720,
            Some(1_080),
            "本机调度",
            None,
        ),
        job(
            "job-125",
            "fix-failing-tests",
            "air/agent-box",
            JobState::Running,
            None,
            400,
            None,
            "Claude Code",
            Some("claude -p \"修复失败的测试\""),
        ),
        job(
            "job-118",
            "ffmpeg-transcode",
            "desk/ml",
            JobState::Succeeded,
            Some(1.0),
            542,
            None,
            "手机 phone",
            None,
        ),
        job(
            "job-117",
            "bench-llama-rpc",
            "desk/ml",
            JobState::Failed,
            None,
            72,
            None,
            "笔记本 air",
            None,
        ),
    ];

    let mut p1 = BTreeMap::new();
    p1.insert("element".to_string(), "e12".to_string());
    p1.insert("action".to_string(), "press".to_string());
    let mut p2 = BTreeMap::new();
    p2.insert("pod".to_string(), "backup".to_string());
    p2.insert("quota_gb".to_string(), "600".to_string());
    let approvals = vec![
        Approval {
            id: "req-77c1".into(),
            risk: Risk::L3,
            who: "Claude Code".into(),
            from_node: "笔记本 air".into(),
            target_node: "工作站 desk".into(),
            action: "点击按钮「删除」".into(),
            target: "系统设置 · 窗口「备份」".into(),
            reason: "清理过期备份".into(),
            impact: "可能不可逆".into(),
            expires_at_ms: now_ms + (4 * 60 + 52) * 1000,
            tool: "ui_act".into(),
            params: p1,
        },
        Approval {
            id: "req-77c2".into(),
            risk: Risk::L3,
            who: "Claude Code".into(),
            from_node: "笔记本 air".into(),
            target_node: "存储 nas".into(),
            action: "把 Pod「backup」的配额从 400 GB 扩大到 600 GB".into(),
            target: "nas · Pod backup".into(),
            reason: "空间已用 91%，夜间备份可能写满".into(),
            impact: "占用 nas 额外 200 GB".into(),
            expires_at_ms: now_ms + (9 * 60 + 10) * 1000,
            tool: "pod_resize".into(),
            params: p2,
        },
    ];

    use EventKind as K;
    use Severity as S;
    let events = vec![
        event(
            now_ms,
            1,
            K::Alert,
            "nas · Pod backup 空间已用 91%",
            Some("建议扩容或清理，接近 95% 将拒绝新任务"),
            S::Warning,
            None,
            Some("nas"),
        ),
        event(
            now_ms,
            3,
            K::Approval,
            "Claude Code 请求在 desk 上点击「删除」",
            Some("等待批准"),
            S::Info,
            Some(Risk::L3),
            Some("desk"),
        ),
        event(
            now_ms,
            18,
            K::Job,
            "desk · 任务 finetune-lora 开始",
            Some("请求方 笔记本 air"),
            S::Info,
            Some(Risk::L1),
            Some("desk"),
        ),
        event(
            now_ms,
            36,
            K::Connection,
            "phone 路径由中继升级为直连",
            Some("5G · 38 ms"),
            S::Good,
            None,
            Some("phone"),
        ),
        event(
            now_ms,
            52,
            K::Pod,
            "desk · 创建一次性分享舱 friend-tmp",
            Some("给 朋友 Lin · 2 小时 · 50 GB · 断网"),
            S::Info,
            Some(Risk::L3),
            Some("desk"),
        ),
        event(
            now_ms,
            95,
            K::Job,
            "desk · 任务 ffmpeg-transcode 完成",
            Some("用时 9 分 2 秒"),
            S::Good,
            None,
            Some("desk"),
        ),
        event(
            now_ms,
            121,
            K::Job,
            "desk · 任务 bench-llama-rpc 失败",
            Some("退出码 137（内存超限，仅影响 Pod 内）"),
            S::Critical,
            None,
            Some("desk"),
        ),
        event(
            now_ms,
            180,
            K::Connection,
            "Mac mini 离线",
            Some("最后在线 3 小时前"),
            S::Warning,
            None,
            Some("mini"),
        ),
        event(
            now_ms,
            245,
            K::Security,
            "拦截了一次对高危目录的访问",
            Some("Pod ml 内的进程尝试读取 ~/.ssh，已拒绝并记录"),
            S::Serious,
            Some(Risk::L3),
            Some("desk"),
        ),
        event(
            now_ms,
            60 * 20,
            K::Connection,
            "新设备「平板 pad」加入网格",
            Some("通过扫码配对 · SAS 已确认"),
            S::Good,
            None,
            Some("pad"),
        ),
    ];

    let endpoints = vec![
        Endpoint {
            model: "qwen3-32b".into(),
            node_id: "desk".into(),
            url: "http://qwen3-32b.ml.desk.cet:8080/v1".into(),
            load_pct: 64.0,
            latency_ms: 210,
            tokens_per_sec: 38.5,
            quant: "Q4_K_M".into(),
        },
        Endpoint {
            model: "qwen3-8b".into(),
            node_id: "air".into(),
            url: "http://qwen3-8b.agent-box.air.cet:8080/v1".into(),
            load_pct: 12.0,
            latency_ms: 90,
            tokens_per_sec: 54.2,
            quant: "MLX 4bit".into(),
        },
        Endpoint {
            model: "bge-m3".into(),
            node_id: "nas".into(),
            url: "http://bge-m3.backup.nas.cet:8081/v1".into(),
            load_pct: 3.0,
            latency_ms: 140,
            tokens_per_sec: 0.0,
            quant: "FP16 · 嵌入".into(),
        },
    ];

    Seed {
        nodes,
        jobs,
        approvals,
        events,
        endpoints,
    }
}
