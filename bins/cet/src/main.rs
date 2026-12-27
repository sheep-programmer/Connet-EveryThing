mod memx;

use anyhow::{Context, Result, bail, ensure};
use cet_api::*;
use clap::{Parser, Subcommand};
use serde_json::json;
use std::{
    io::Read,
    net::SocketAddr,
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};
mod audit_export;
mod bridge;
mod pairing;
mod transfers;

#[derive(Parser)]
#[command(version, about = "CET CLI and MCP stdio bridge")]
struct Args {
    #[arg(long, default_value = ".cet-state")]
    data_dir: PathBuf,
    #[arg(long)]
    token_file: Option<PathBuf>,
    #[arg(long)]
    addr: Option<SocketAddr>,
    /// Target public EndpointAddr JSON; uses encrypted QUIC instead of local TCP.
    #[arg(long)]
    peer: Option<PathBuf>,
    /// Persistent private endpoint key file. Required with --peer.
    #[arg(long, requires = "peer")]
    mesh_key: Option<PathBuf>,
    #[arg(long, requires = "peer")]
    relay: Option<String>,
    /// Resolve nodes on the local network by public key (mDNS). Queries only;
    /// this client never announces itself.
    #[arg(long, global = true)]
    lan: bool,
    #[command(subcommand)]
    command: Cli,
}
#[derive(Subcommand)]
enum MemxAction {
    /// Encrypt a file, store it on the lenders, and write the block references to --refs.
    Put {
        file: PathBuf,
        #[arg(long)]
        refs: PathBuf,
        /// Copies to keep, on distinct lenders.
        #[arg(long, default_value_t = 1)]
        replicas: usize,
        /// Plaintext bytes per block, in MiB (1 to 4).
        #[arg(long, default_value_t = 4)]
        chunk_mb: usize,
    },
    /// Read the blocks in --refs back and write the file to `out` (never overwrites).
    Get {
        #[arg(long)]
        refs: PathBuf,
        out: PathBuf,
    },
    /// Remove every copy of the blocks in --refs.
    Delete {
        #[arg(long)]
        refs: PathBuf,
    },
    /// Usage and reachability of each lender.
    Stat,
}

#[derive(Subcommand)]
enum Cli {
    /// Persistent bounded JSON-line bridge for native UI clients. No credentials on stdin.
    RpcStdio,
    /// Show caller permissions, live node metrics and scoped Pods/jobs.
    Workspace,
    Status,
    Info,
    Metrics,
    /// Send a typed ApiAction JSON file; stdin is used for '-'.
    Request {
        file: PathBuf,
        #[arg(long)]
        id: Option<String>,
    },
    CreatePod {
        name: String,
        #[arg(long, default_value = "t1")]
        tier: String,
        #[arg(long, default_value_t = 10.0)]
        quota_gb: f64,
    },
    Approve {
        id: String,
        #[arg(long)]
        save_token: Option<PathBuf>,
        #[arg(long, conflicts_with = "save_token")]
        save_invite: Option<PathBuf>,
    },
    Reject {
        id: String,
    },
    Recall,
    Resume,
    IssueToken {
        name: String,
        #[arg(long)]
        pod: Option<String>,
        #[arg(long, default_value_t = 3600)]
        expires_s: u64,
    },
    /// Set an active Pod grant's permissions. Unlisted capabilities are disabled.
    Permissions {
        pod_id: String,
        grant_id: String,
        #[arg(long)]
        write: bool,
        #[arg(long)]
        jobs: bool,
        #[arg(long)]
        terminal: bool,
        #[arg(long)]
        screen: bool,
        #[arg(long, requires = "screen")]
        input: bool,
        #[arg(long)]
        apps: bool,
    },
    RevokeToken {
        id: String,
    },
    /// Request a short-lived invitation bound to a specific device public key.
    Invite {
        name: String,
        #[arg(long)]
        peer_id: String,
        #[arg(long)]
        pod: Option<String>,
        #[arg(long, default_value_t = 300)]
        expires_s: u64,
        #[arg(long, default_value_t = 3600)]
        grant_expires_s: u64,
    },
    Pairings,
    RevokeInvite {
        id: String,
    },
    /// Lend memory to paired devices as encrypted blocks: put, get, delete or stat.
    Memx {
        /// The owner's mesh identity file (from `cet keygen`).
        #[arg(long)]
        identity: PathBuf,
        /// A lender's EndpointAddr JSON (repeatable).
        #[arg(long = "lender")]
        lenders: Vec<PathBuf>,
        /// The owner's encryption key. Created on first use; never leaves this machine.
        #[arg(long)]
        memx_key: PathBuf,
        #[command(subcommand)]
        action: MemxAction,
    },
    /// Redeem an invitation; saves credentials and a Flutter mesh configuration.
    Pair {
        /// 邀请文件路径；与 --code 二选一。
        invitation: Option<PathBuf>,
        /// 一次性短码（形如 ABCD-EFGH）；与邀请文件二选一，需配合 --peer。
        #[arg(long)]
        code: Option<String>,
        /// 服务器公共地址文件；短码模式必填。
        #[arg(long)]
        peer: Option<PathBuf>,
        /// 节点公钥（64 位十六进制），代替 --peer 地址文件；需要 --lan 在局域网内解析。
        #[arg(long, conflicts_with = "peer")]
        peer_id: Option<String>,
        #[arg(long)]
        key: PathBuf,
        #[arg(long)]
        output: PathBuf,
        #[arg(long)]
        relay_url: Option<String>,
    },
    Files {
        pod: String,
        #[arg(default_value = "")]
        path: String,
    },
    Read {
        pod: String,
        path: String,
    },
    Mkdir {
        pod: String,
        path: String,
    },
    Write {
        pod: String,
        path: String,
        file: PathBuf,
    },
    /// Stream a binary file to a Pod; prints the resumable transfer ID to stderr.
    Upload {
        pod: String,
        path: String,
        file: PathBuf,
        #[arg(long)]
        resume: Option<String>,
        #[arg(long, default_value_t = 86400, value_parser = clap::value_parser!(u64).range(60..=86400))]
        expires_s: u64,
    },
    /// Download and verify a binary file, publishing atomically without overwriting.
    Download {
        pod: String,
        path: String,
        file: PathBuf,
        /// Resume only a matching, private partial download.
        #[arg(long)]
        resume: bool,
    },
    Transfers {
        pod: String,
    },
    Transfer {
        pod: String,
        id: String,
    },
    AbortUpload {
        pod: String,
        id: String,
    },
    Job {
        pod: String,
        module: PathBuf,
        #[arg(long, default_value = "run")]
        export: String,
        #[arg(long, default_value_t = 1000000)]
        fuel: u64,
        #[arg(long, default_value_t = 16)]
        memory_mb: u32,
        /// Explicit Pod-relative input in the form PATH=MAX_BYTES; repeatable.
        #[arg(long = "input", value_name = "PATH=MAX_BYTES")]
        inputs: Vec<String>,
        /// Maximum retained artifact bytes returned by the cet ABI.
        #[arg(long, default_value_t = 0)]
        artifact_limit_bytes: u32,
    },
    /// Request an isolated T2 process; requires local owner approval.
    NativeJob {
        pod: String,
        /// Absolute executable directly in /bin or /usr/bin.
        program: String,
        #[arg(long, default_value = "native job")]
        name: String,
        #[arg(long, default_value_t = 30)]
        timeout_s: u64,
        #[arg(long, default_value_t = 128)]
        memory_mb: u32,
        /// Arguments after -- are passed verbatim, without host shell interpolation.
        #[arg(last = true)]
        args: Vec<String>,
    },
    Output {
        job: String,
    },
    Audit {
        #[arg(long, default_value_t = 0)]
        after: u64,
    },
    /// 查看本机告警规则与最近触发（owner 与 viewer 均可）。
    Alerts,
    /// 新增或替换一条告警规则（按 --id 替换；需 owner）。
    AlertSet {
        /// 稳定标识：小写字母、数字、- 和 _，最长 48 个字符。
        #[arg(long)]
        id: String,
        /// 规则名称，出现在告警面板和审计记录里。
        #[arg(long)]
        name: String,
        /// 指标：node_cpu_pct、node_mem_pct、pod_cpu_pct 或 pod_mem_gb。
        #[arg(long, value_parser = ["node_cpu_pct", "node_mem_pct", "pod_cpu_pct", "pod_mem_gb"])]
        metric: String,
        /// 触发阈值；严格大于该值才算超限。
        #[arg(long)]
        threshold: f64,
        /// 目标节点或 Pod id；缺省匹配所有同类目标。
        #[arg(long)]
        target: Option<String>,
        /// 需要持续超限的秒数；0 表示第一次读数即触发。
        #[arg(long, default_value_t = 0)]
        for_s: u64,
        /// 触发后多久内不再重复触发同一条规则（秒）。
        #[arg(long, default_value_t = 300)]
        cooldown_s: u64,
        /// 以停用状态创建规则（仍会保存，但不会评估）。
        #[arg(long)]
        disabled: bool,
    },
    /// 删除一条告警规则（需 owner）。
    AlertRemove {
        id: String,
    },
    /// 分页导出完整审计链到 JSONL 文件并复核链完整性（需 owner）。
    ExportAudit {
        file: std::path::PathBuf,
    },
    /// Read-only tool profile by default; requires an explicit scoped credential file.
    Mcp {
        /// 兼容旧脚本：等价于 --profile full。
        #[arg(long)]
        allow_writes: bool,
        /// 工具配置档：readonly 只读、agent 可写常规操作、full 全部写入工具。
        #[arg(long, value_parser = ["readonly", "agent", "full"])]
        profile: Option<String>,
        /// 允许的最高风险等级（0-4）；默认 readonly=0、agent=2、full=4。
        #[arg(long, value_parser = clap::value_parser!(u8).range(0..=4))]
        max_risk: Option<u8>,
    },
    /// List terminal sessions visible to the current credential.
    TerminalList,
    /// Request one approved remote screen-view session.
    ScreenOpen,
    /// List screen-view sessions visible to the current credential.
    ScreenList,
    /// Capture one bounded PNG frame, written as base64 JSON.
    ScreenFrame {
        session_id: String,
        #[arg(long)]
        display_id: Option<u32>,
        #[arg(long, default_value_t = 1200000)]
        max_bytes: u32,
    },
    /// Capture a bounded PCM clip of the host's sound for an approved
    /// screen-view session. Prints JSON with base64 PCM.
    ScreenAudio {
        session_id: String,
        /// 采集时长（秒），1..=30。
        #[arg(long, default_value_t = 3)]
        seconds: u32,
    },
    /// Close a remote screen-view session.
    ScreenClose {
        session_id: String,
    },
    /// Make a self-destructing Pod and a one-time code for a friend's device.
    /// After the owner approves, the friend runs `cet pair --code <CODE> ...`;
    /// when the time is up the Pod, its files and the friend's access are removed.
    Capsule {
        name: String,
        /// The friend's public key (`cet keygen` prints it).
        #[arg(long)]
        peer_id: String,
        /// Lifetime: seconds, or a number with s/m/h/d (e.g. 90m, 2h, 1d).
        #[arg(long, default_value = "2h")]
        ttl: String,
        #[arg(long, default_value_t = 1.0)]
        quota_gb: f64,
    },
    /// Ask to control a screen-view session (a separate host approval from viewing).
    InputEnable {
        session_id: String,
    },
    /// Send keyboard/pointer input to a session where input was enabled.
    /// Give a JSON array with --events, or shortcuts: --move X,Y (0..1), --click X,Y,
    /// --key NAME, --text TEXT, --scroll N (positive = down).
    Input {
        session_id: String,
        /// JSON array of events, or a file path, or '-' for stdin.
        #[arg(long)]
        events: Option<String>,
        #[arg(long, value_name = "X,Y")]
        r#move: Option<String>,
        #[arg(long, value_name = "X,Y")]
        click: Option<String>,
        #[arg(long, default_value = "left")]
        button: String,
        #[arg(long)]
        key: Option<String>,
        #[arg(long)]
        text: Option<String>,
        #[arg(long, allow_hyphen_values = true)]
        scroll: Option<i16>,
    },
    /// Open a host PTY session (requires owner approval).
    TerminalOpen {
        program: String,
        #[arg(long, default_value_t = 80)]
        cols: u16,
        #[arg(long, default_value_t = 24)]
        rows: u16,
        #[arg(long)]
        cwd: Option<String>,
        #[arg(last = true)]
        args: Vec<String>,
    },
    /// Write data to an active host PTY session.
    TerminalWrite {
        session_id: String,
        /// Raw UTF-8 string to send; newline is not appended automatically.
        #[arg(long)]
        data: Option<String>,
        /// Base64 encoded data to send.
        #[arg(long, conflicts_with = "data")]
        data_base64: Option<String>,
    },
    /// Resize an active host PTY session.
    TerminalResize {
        session_id: String,
        #[arg(long)]
        cols: u16,
        #[arg(long)]
        rows: u16,
    },
    /// Read recent output from an active host PTY session.
    TerminalRead {
        session_id: String,
        #[arg(long, default_value_t = 65536)]
        max_bytes: u32,
    },
    /// Query status of an active host PTY session.
    TerminalStatus {
        session_id: String,
    },
    /// Close an active host PTY session.
    TerminalClose {
        session_id: String,
    },
    /// Ask the target host to start an app. Each request waits for the host owner's approval.
    AppLaunch {
        bundle_id: String,
    },
    /// Ask the target host to press an element of a running app. The host owner approves each one.
    AppPress {
        bundle_id: String,
        /// Element path from the host owner's tree read, such as 0.2.1.
        element: String,
        /// Role the element had when it was read, such as AXButton.
        #[arg(long)]
        role: String,
        /// Name the element had when it was read; the press is refused if it changed.
        #[arg(long)]
        name: Option<String>,
    },
    /// Ask the target host to type text into a text field of a running app. The host owner approves each one.
    AppSetText {
        bundle_id: String,
        element: String,
        #[arg(long)]
        role: String,
        #[arg(long)]
        name: Option<String>,
        /// Text to type; the approval screen on the host shows it in full.
        text: String,
    },
    /// Generate a private endpoint key and print only its public key for allowlisting.
    Keygen {
        file: PathBuf,
    },
}
fn read_bounded(path: &std::path::Path, limit: usize) -> Result<String> {
    let mut text = String::new();
    if path == std::path::Path::new("-") {
        std::io::stdin()
            .take((limit + 1) as u64)
            .read_to_string(&mut text)?;
    } else {
        std::fs::File::open(path)?
            .take((limit + 1) as u64)
            .read_to_string(&mut text)?;
    }
    ensure!(text.len() <= limit, "input too large");
    Ok(text)
}
fn private_file(path: &std::path::Path, text: &str) -> Result<()> {
    use std::io::Write;
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path)?;
    file.write_all(text.as_bytes())?;
    file.sync_all()?;
    Ok(())
}

fn parse_wasm_input(value: &str) -> Result<WasmInputSpec> {
    let (path, max_bytes) = value
        .rsplit_once('=')
        .context("WASM input must use PATH=MAX_BYTES")?;
    ensure!(!path.is_empty(), "WASM input path cannot be empty");
    let max_bytes = max_bytes
        .parse::<u32>()
        .context("WASM input max bytes must be an unsigned integer")?;
    ensure!(max_bytes > 0, "WASM input max bytes must be positive");
    Ok(WasmInputSpec {
        path: path.into(),
        max_bytes,
    })
}
/// `90`, `90s`, `30m`, `2h`, `1d` -> seconds.
fn parse_duration_s(value: &str) -> Result<u64> {
    let value = value.trim();
    let (digits, unit) = match value.char_indices().last() {
        Some((i, c)) if c.is_ascii_alphabetic() => (&value[..i], c),
        _ => (value, 's'),
    };
    let amount: u64 = digits
        .parse()
        .context("duration must be a number with an optional s/m/h/d suffix")?;
    let factor = match unit {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        _ => anyhow::bail!("duration unit must be s, m, h or d"),
    };
    amount.checked_mul(factor).context("duration is too large")
}

fn parse_point(value: &str) -> Result<(f32, f32)> {
    let (x, y) = value
        .split_once(',')
        .context("coordinates must be X,Y between 0 and 1")?;
    Ok((x.trim().parse()?, y.trim().parse()?))
}

/// Build the event list from either raw JSON or the shortcut flags. Order:
/// move, click, key, text, scroll. The runtime re-validates everything.
fn input_events(
    events: Option<String>,
    move_to: Option<String>,
    click: Option<String>,
    button: &str,
    key: Option<String>,
    text: Option<String>,
    scroll: Option<i16>,
) -> Result<Vec<InputEvent>> {
    if let Some(raw) = events {
        let json = if raw == "-" || std::path::Path::new(&raw).is_file() {
            read_bounded(std::path::Path::new(&raw), cet_net::MAX_FRAME)?
        } else {
            raw
        };
        return Ok(serde_json::from_str(&json)?);
    }
    let button = match button {
        "left" => PointerButton::Left,
        "right" => PointerButton::Right,
        "middle" => PointerButton::Middle,
        _ => anyhow::bail!("--button must be left, right or middle"),
    };
    let mut out = Vec::new();
    if let Some(point) = move_to {
        let (x, y) = parse_point(&point)?;
        out.push(InputEvent::MouseMove { x, y });
    }
    if let Some(point) = click {
        let (x, y) = parse_point(&point)?;
        out.push(InputEvent::MouseMove { x, y });
        out.push(InputEvent::MouseButton {
            button,
            pressed: true,
        });
        out.push(InputEvent::MouseButton {
            button,
            pressed: false,
        });
    }
    if let Some(key) = key {
        out.push(InputEvent::Key {
            key: key.clone(),
            pressed: true,
        });
        out.push(InputEvent::Key {
            key,
            pressed: false,
        });
    }
    if let Some(text) = text {
        out.push(InputEvent::Text { text });
    }
    if let Some(dy) = scroll {
        out.push(InputEvent::Scroll { dx: 0, dy });
    }
    ensure!(
        !out.is_empty(),
        "give --events or at least one of --move/--click/--key/--text/--scroll"
    );
    Ok(out)
}

/// One authenticated request path for the whole CLI: local loopback, or a reused QUIC session.
struct Sender<'a> {
    runtime: &'a tokio::runtime::Runtime,
    token: &'a str,
    mesh: Option<&'a cet_net::MeshClient>,
    peer_file: Option<&'a std::path::Path>,
    peer: Option<&'a cet_net::EndpointAddr>,
    addr: Option<SocketAddr>,
    sequence: &'a AtomicU64,
}

impl Sender<'_> {
    fn request(&self, action: ApiAction, id: Option<String>) -> ApiRequest {
        let id = id.unwrap_or_else(|| {
            format!(
                "{}-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_nanos(),
                self.sequence.fetch_add(1, Ordering::Relaxed)
            )
        });
        ApiRequest {
            id,
            token: self.token.to_owned(),
            action,
        }
    }

    /// Reload advertised addresses on each call, but pin the initial endpoint key.
    fn address(&self) -> Result<cet_net::EndpointAddr> {
        let (file, peer) = (
            self.peer_file.context("missing peer address file")?,
            self.peer.context("missing peer identity")?,
        );
        let address: cet_net::EndpointAddr = serde_json::from_str(&read_bounded(file, 65536)?)?;
        ensure!(
            address.id == peer.id,
            "peer identity changed; refusing connection"
        );
        Ok(address)
    }

    fn send(&self, action: ApiAction, id: Option<String>) -> Result<CmdResult> {
        let client_write = id.is_some() && matches!(&action, ApiAction::Command { .. });
        let request = self.request(action, id);
        Ok(match (self.mesh, self.peer) {
            (Some(client), Some(_)) => {
                let address = self.address()?;
                if client_write {
                    self.runtime.block_on(client.call_once(address, &request))?
                } else {
                    self.runtime.block_on(client.call(address, &request))?
                }
            }
            _ => cet_net::local_call(self.addr.context("missing local address")?, &request)?,
        }
        .result)
    }

    /// Several independent requests in one round trip. The loopback transport has no pipeline, so
    /// it keeps the serial path.
    fn send_many(&self, actions: Vec<ApiAction>) -> Result<Vec<CmdResult>> {
        let Some(client) = self.mesh.filter(|_| self.peer.is_some()) else {
            return actions
                .into_iter()
                .map(|action| self.send(action, None))
                .collect();
        };
        if actions.len() < 2 {
            return actions
                .into_iter()
                .map(|action| self.send(action, None))
                .collect();
        }
        let address = self.address()?;
        let requests: Vec<ApiRequest> = actions
            .into_iter()
            .map(|action| self.request(action, None))
            .collect();
        let responses = self
            .runtime
            .block_on(client.call_many(address, &requests))?;
        Ok(responses
            .into_iter()
            .map(|response| response.result)
            .collect())
    }

    /// Round-trip time to the peer on the session the previous call already opened. The loopback
    /// transport has no measured latency, and the caller then keeps its conservative default.
    fn latency(&self) -> Option<Duration> {
        let client = self.mesh.filter(|_| self.peer.is_some())?;
        self.runtime.block_on(client.rtt(self.peer?.id))
    }
}

/// Hands the transfer engine a pipelined [`Sender`] through the `Invoke` trait.
struct Pipelined<'a>(&'a Sender<'a>);

impl transfers::Invoke for Pipelined<'_> {
    fn call(&mut self, action: ApiAction) -> Result<CmdResult> {
        self.0.send(action, None)
    }
    fn call_many(&mut self, actions: Vec<ApiAction>) -> Result<Vec<CmdResult>> {
        self.0.send_many(actions)
    }
    fn latency(&self) -> Option<Duration> {
        self.0.latency()
    }
}

fn main() -> Result<()> {
    let args = Args::parse();
    if let Cli::Memx {
        identity,
        lenders,
        memx_key,
        action,
    } = &args.command
    {
        return memx::run(
            &memx::Session {
                identity: identity.clone(),
                lenders: lenders.clone(),
                memx_key: memx_key.clone(),
                lan: args.lan,
            },
            action,
        );
    }
    if let Cli::Pair {
        invitation,
        code,
        peer,
        peer_id,
        key,
        output,
        relay_url,
    } = &args.command
    {
        return match (invitation.as_ref(), code.as_deref()) {
            (Some(path), None) => pairing::pair(path, key, output, relay_url.as_deref(), args.lan),
            (None, Some(code)) => {
                let server = match (peer.as_deref(), peer_id.as_deref()) {
                    (Some(path), None) => pairing::PeerSource::File(path),
                    (None, Some(id)) => {
                        anyhow::ensure!(
                            args.lan,
                            "--peer-id 只含公钥，需要 --lan 在局域网内解析地址"
                        );
                        pairing::PeerSource::Id(id)
                    }
                    _ => anyhow::bail!(
                        "--code 模式需要 --peer <公共地址文件> 或 --peer-id <公钥> --lan"
                    ),
                };
                pairing::pair_with_code(code, server, key, output, relay_url.as_deref(), args.lan)
            }
            _ => anyhow::bail!("请给出邀请文件，或使用 --code 配合 --peer"),
        };
    }
    if let Cli::Keygen { file } = &args.command {
        let secret = cet_net::SecretKey::generate();
        private_file(
            file,
            &secret
                .to_bytes()
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect::<String>(),
        )?;
        println!("{}", secret.public());
        return Ok(());
    }
    if matches!(args.command, Cli::Mcp { .. } | Cli::RpcStdio) {
        ensure!(
            args.token_file.is_some(),
            "stdio clients require an explicit --token-file"
        );
    }
    let token = read_bounded(
        args.token_file
            .as_deref()
            .unwrap_or(&args.data_dir.join("owner.token")),
        128,
    )?
    .trim()
    .to_owned();
    ensure!(token.len() == 64, "invalid token file");
    let async_rt = tokio::runtime::Runtime::new()?;
    let endpoint = if args.peer.is_some() {
        let key = args
            .mesh_key
            .as_ref()
            .context("--peer requires --mesh-key")?;
        let secret = read_bounded(key, 128)?.trim().parse()?;
        let lan = if args.lan {
            cet_net::LanDiscovery::Resolve
        } else {
            cet_net::LanDiscovery::Off
        };
        Some(async_rt.block_on(cet_net::bind_mesh_with(secret, args.relay.as_deref(), lan))?)
    } else {
        None
    };
    let peer = args
        .peer
        .as_ref()
        .map(|path| -> Result<cet_net::EndpointAddr> {
            Ok(serde_json::from_str(&read_bounded(path, 65536)?)?)
        })
        .transpose()?;
    let addr = if peer.is_some() {
        None
    } else if let Some(addr) = args.addr {
        Some(addr)
    } else {
        let v: serde_json::Value =
            serde_json::from_str(&read_bounded(&args.data_dir.join("daemon.json"), 4096)?)?;
        Some(
            v["listen"]
                .as_str()
                .context("invalid daemon address")?
                .parse()?,
        )
    };
    let sequence = AtomicU64::new(0);
    let mesh_client = endpoint
        .as_ref()
        .map(|endpoint| cet_net::MeshClient::new(endpoint.clone()));
    let sender = Sender {
        runtime: &async_rt,
        token: &token,
        mesh: mesh_client.as_ref(),
        peer_file: args.peer.as_deref(),
        peer: peer.as_ref(),
        addr,
        sequence: &sequence,
    };
    let invoke = |action: ApiAction, id: Option<String>| sender.send(action, id);
    if matches!(args.command, Cli::RpcStdio) {
        let result = bridge::serve(std::io::stdin().lock(), std::io::stdout(), |id, action| {
            invoke(action, Some(id)).unwrap_or_else(|e| CmdResult::err("transport", e.to_string()))
        });
        if let Some(endpoint) = endpoint {
            async_rt.block_on(endpoint.close());
        }
        return result;
    }
    if let Cli::Mcp {
        allow_writes,
        profile,
        max_risk,
    } = args.command
    {
        let profile =
            profile.unwrap_or_else(|| if allow_writes { "full" } else { "readonly" }.to_string());
        let max_risk = max_risk.unwrap_or(match profile.as_str() {
            "agent" => 2,
            "full" => 4,
            _ => 0,
        });
        let max_risk = [Risk::L0, Risk::L1, Risk::L2, Risk::L3, Risk::L4][max_risk as usize];
        let result = cet_mcp::serve_stdio(
            std::io::stdin().lock(),
            std::io::stdout().lock(),
            profile != "readonly",
            max_risk,
            |action| {
                invoke(action, None).unwrap_or_else(|e| CmdResult::err("transport", e.to_string()))
            },
        );
        if let Some(endpoint) = endpoint {
            async_rt.block_on(endpoint.close());
        }
        return Ok(result?);
    }
    let transfer_result = match &args.command {
        Cli::Upload {
            pod,
            path,
            file,
            resume,
            expires_s,
        } => Some(transfers::upload(
            pod,
            path,
            file,
            resume.as_deref(),
            *expires_s,
            Pipelined(&sender),
        )),
        Cli::Download {
            pod,
            path,
            file,
            resume,
        } => Some(transfers::download(
            pod,
            path,
            file,
            *resume,
            Pipelined(&sender),
        )),
        _ => None,
    };
    if let Cli::ExportAudit { file } = &args.command {
        let result = audit_export::export(file, |action| invoke(action, None));
        if let Some(endpoint) = endpoint {
            async_rt.block_on(endpoint.close());
        }
        let result =
            result.unwrap_or_else(|error| CmdResult::err("audit_export", format!("{error:#}")));
        println!("{}", serde_json::to_string_pretty(&result)?);
        ensure!(result.ok, "operation failed");
        return Ok(());
    }
    if let Some(result) = transfer_result {
        if let Some(endpoint) = endpoint {
            async_rt.block_on(endpoint.close());
        }
        let result =
            result.unwrap_or_else(|error| CmdResult::err("transfer", format!("{error:#}")));
        println!("{}", serde_json::to_string_pretty(&result)?);
        ensure!(result.ok, "operation failed");
        return Ok(());
    }
    let save_token = match &args.command {
        Cli::Approve { save_token, .. } => save_token.clone(),
        _ => None,
    };
    if let Some(path) = &save_token {
        ensure!(!path.exists(), "token destination already exists");
    }
    let save_invite = match &args.command {
        Cli::Approve { save_invite, .. } => save_invite.clone(),
        _ => None,
    };
    let invite_address = if let Some(path) = &save_invite {
        ensure!(!path.exists(), "invitation destination already exists");
        ensure!(
            args.peer.is_none() && args.addr.is_none(),
            "save-invite requires the local --data-dir"
        );
        Some(serde_json::from_str::<cet_net::EndpointAddr>(
            &read_bounded(&args.data_dir.join("mesh-address.json"), 65536)?,
        )?)
    } else {
        None
    };
    let mut request_id = None;
    let action = match args.command {
        Cli::Workspace => ApiAction::Query {
            query: Query::Workspace,
        },
        Cli::Status => ApiAction::Query {
            query: Query::Snapshot,
        },
        Cli::Info => ApiAction::Query { query: Query::Info },
        Cli::Metrics => ApiAction::Query {
            query: Query::Metrics { limit: 60 },
        },
        Cli::Request { file, id } => {
            request_id = id;
            serde_json::from_str(&read_bounded(&file, cet_net::MAX_FRAME)?)?
        }
        Cli::CreatePod {
            name,
            tier,
            quota_gb,
        } => {
            let info = invoke(ApiAction::Query { query: Query::Info }, None)?;
            ensure!(info.ok, "cannot read node identity");
            let id = info.data.context("missing info")?["node_id"]
                .as_str()
                .context("missing node_id")?
                .to_owned();
            let tier = serde_json::from_value(json!(tier))?;
            ApiAction::Command {
                command: Command::CreatePod {
                    node_id: id,
                    name,
                    location: "managed".into(),
                    tier,
                    quota_gb,
                    net: NetPolicy::None,
                },
            }
        }
        Cli::Approve { id, .. } => ApiAction::Command {
            command: Command::Approve { id },
        },
        Cli::Reject { id } => ApiAction::Command {
            command: Command::Reject { id },
        },
        Cli::Recall => ApiAction::Command {
            command: Command::RecallAll,
        },
        Cli::Resume => ApiAction::Command {
            command: Command::ResumeSharing,
        },
        Cli::IssueToken {
            name,
            pod,
            expires_s,
        } => ApiAction::Command {
            command: Command::IssueToken {
                name,
                pod_id: pod,
                expires_s,
            },
        },
        Cli::Permissions {
            pod_id,
            grant_id,
            write,
            jobs,
            terminal,
            screen,
            input,
            apps,
        } => ApiAction::Command {
            command: Command::SetTenantPermissions {
                pod_id,
                grant_id,
                permissions: TenantPermissions {
                    write,
                    jobs,
                    terminal,
                    screen,
                    input,
                    apps,
                },
                expected: None,
            },
        },
        Cli::RevokeToken { id } => ApiAction::Command {
            command: Command::RevokeToken { id },
        },
        Cli::Invite {
            name,
            peer_id,
            pod,
            expires_s,
            grant_expires_s,
        } => {
            let public: cet_net::EndpointId = peer_id.parse().context("invalid peer public key")?;
            ApiAction::Command {
                command: Command::CreatePairInvite {
                    name,
                    peer_id: public.to_string(),
                    pod_id: pod,
                    expires_s,
                    grant_expires_s,
                },
            }
        }
        Cli::Pairings => ApiAction::Query {
            query: Query::Pairings,
        },
        Cli::RevokeInvite { id } => ApiAction::Command {
            command: Command::RevokePairInvite { id },
        },
        Cli::Files { pod, path } => ApiAction::Query {
            query: Query::Files { pod_id: pod, path },
        },
        Cli::Read { pod, path } => ApiAction::Query {
            query: Query::ReadFile { pod_id: pod, path },
        },
        Cli::Mkdir { pod, path } => ApiAction::Command {
            command: Command::CreateDirectory { pod_id: pod, path },
        },
        Cli::Write { pod, path, file } => ApiAction::Command {
            command: Command::WriteFile {
                pod_id: pod,
                path,
                content: read_bounded(&file, 256 * 1024)?,
            },
        },
        Cli::Transfers { pod } => ApiAction::Query {
            query: Query::Transfers { pod_id: pod },
        },
        Cli::Transfer { pod, id } => ApiAction::Query {
            query: Query::Transfer {
                pod_id: pod,
                transfer_id: id,
            },
        },
        Cli::AbortUpload { pod, id } => ApiAction::Command {
            command: Command::AbortUpload {
                pod_id: pod,
                transfer_id: id,
            },
        },
        Cli::Job {
            pod,
            module,
            export,
            fuel,
            memory_mb,
            inputs,
            artifact_limit_bytes,
        } => ApiAction::Command {
            command: Command::SubmitJob {
                pod_id: pod,
                name: "wasm job".into(),
                spec: WasmJobSpec {
                    module: read_bounded(&module, 64 * 1024)?,
                    export,
                    fuel,
                    memory_mb,
                    inputs: inputs
                        .iter()
                        .map(|input| parse_wasm_input(input))
                        .collect::<Result<Vec<_>>>()?,
                    artifact_limit_bytes,
                },
            },
        },
        Cli::NativeJob {
            pod,
            program,
            name,
            timeout_s,
            memory_mb,
            args,
        } => ApiAction::Command {
            command: Command::SubmitNativeJob {
                pod_id: pod,
                name,
                spec: NativeJobSpec {
                    program,
                    args,
                    env: Default::default(),
                    timeout_s,
                    memory_mb,
                    network: NetPolicy::None,
                },
            },
        },
        Cli::Output { job } => ApiAction::Query {
            query: Query::JobOutput { job_id: job },
        },
        Cli::Audit { after } => ApiAction::Query {
            query: Query::Audit { after, limit: 100 },
        },
        Cli::Alerts => ApiAction::Query {
            query: Query::AlertList,
        },
        Cli::AlertSet {
            id,
            name,
            metric,
            threshold,
            target,
            for_s,
            cooldown_s,
            disabled,
        } => ApiAction::Command {
            command: Command::AlertSet {
                rule: AlertRule {
                    id,
                    name,
                    metric: serde_json::from_str(&format!("\"{metric}\"")).context(
                        "未知指标，应为 node_cpu_pct、node_mem_pct、pod_cpu_pct 或 pod_mem_gb",
                    )?,
                    target,
                    threshold,
                    for_s,
                    cooldown_s,
                    enabled: !disabled,
                },
            },
        },
        Cli::AlertRemove { id } => ApiAction::Command {
            command: Command::AlertRemove { id },
        },
        Cli::TerminalList => ApiAction::Query {
            query: Query::TerminalList,
        },
        Cli::ScreenOpen => ApiAction::Command {
            command: Command::RemoteViewOpen,
        },
        Cli::ScreenList => ApiAction::Query {
            query: Query::RemoteViewList,
        },
        Cli::ScreenFrame {
            session_id,
            display_id,
            max_bytes,
        } => ApiAction::Query {
            query: Query::RemoteViewFrame {
                request: RemoteViewFrameRequest {
                    session_id,
                    display_id,
                    max_bytes,
                },
            },
        },
        Cli::ScreenAudio {
            session_id,
            seconds,
        } => ApiAction::Query {
            query: Query::RemoteViewAudio {
                request: RemoteViewAudioRequest {
                    session_id,
                    seconds,
                },
            },
        },
        Cli::ScreenClose { session_id } => ApiAction::Command {
            command: Command::RemoteViewClose {
                request: RemoteViewSessionRequest { session_id },
            },
        },
        Cli::Capsule {
            name,
            peer_id,
            ttl,
            quota_gb,
        } => ApiAction::Command {
            command: Command::CreateCapsule {
                name,
                peer_id,
                ttl_s: parse_duration_s(&ttl)?,
                quota_gb,
            },
        },
        Cli::InputEnable { session_id } => ApiAction::Command {
            command: Command::RemoteInputEnable {
                request: RemoteViewSessionRequest { session_id },
            },
        },
        Cli::Input {
            session_id,
            events,
            r#move,
            click,
            button,
            key,
            text,
            scroll,
        } => ApiAction::Command {
            command: Command::RemoteInput {
                request: RemoteInputRequest {
                    session_id,
                    events: input_events(events, r#move, click, &button, key, text, scroll)?,
                },
            },
        },
        Cli::TerminalOpen {
            program,
            cols,
            rows,
            cwd,
            args,
        } => ApiAction::Command {
            command: Command::TerminalOpen {
                spec: TerminalOpenSpec {
                    program,
                    args,
                    cwd,
                    cols,
                    rows,
                },
            },
        },
        Cli::TerminalWrite {
            session_id,
            data,
            data_base64,
        } => {
            use base64::Engine;
            let b64 = if let Some(raw) = data {
                base64::prelude::BASE64_STANDARD.encode(raw.as_bytes())
            } else if let Some(b64) = data_base64 {
                b64
            } else {
                bail!("either --data or --data-base64 is required");
            };
            ApiAction::Command {
                command: Command::TerminalWrite {
                    request: TerminalWriteRequest {
                        session_id,
                        data_base64: b64,
                    },
                },
            }
        }
        Cli::TerminalResize {
            session_id,
            cols,
            rows,
        } => ApiAction::Command {
            command: Command::TerminalResize {
                request: TerminalResizeRequest {
                    session_id,
                    cols,
                    rows,
                },
            },
        },
        Cli::TerminalRead {
            session_id,
            max_bytes,
        } => ApiAction::Query {
            query: Query::TerminalRead {
                request: TerminalReadRequest {
                    session_id,
                    max_bytes,
                },
            },
        },
        Cli::TerminalStatus { session_id } => ApiAction::Query {
            query: Query::TerminalStatus {
                request: TerminalSessionRequest { session_id },
            },
        },
        Cli::TerminalClose { session_id } => ApiAction::Command {
            command: Command::TerminalClose {
                request: TerminalSessionRequest { session_id },
            },
        },
        Cli::AppLaunch { bundle_id } => ApiAction::Command {
            command: Command::AppLaunch { bundle_id },
        },
        Cli::AppPress {
            bundle_id,
            element,
            role,
            name,
        } => ApiAction::Command {
            command: Command::AppUiAct {
                request: AppUiActRequest {
                    bundle_id,
                    element,
                    expect_role: role,
                    expect_name: name,
                    find: None,
                    expect_window: None,
                    action: AppUiAction::Press,
                },
            },
        },
        Cli::AppSetText {
            bundle_id,
            element,
            role,
            name,
            text,
        } => ApiAction::Command {
            command: Command::AppUiAct {
                request: AppUiActRequest {
                    bundle_id,
                    element,
                    expect_role: role,
                    expect_name: name,
                    find: None,
                    expect_window: None,
                    action: AppUiAction::SetText { text },
                },
            },
        },
        Cli::Mcp { .. }
        | Cli::Keygen { .. }
        | Cli::RpcStdio
        | Cli::Pair { .. }
        | Cli::Memx { .. }
        | Cli::Upload { .. }
        | Cli::ExportAudit { .. }
        | Cli::Download { .. } => unreachable!(),
    };
    let result = invoke(action, request_id);
    if let Some(endpoint) = endpoint {
        async_rt.block_on(endpoint.close());
    }
    let mut result = result?;
    if let Some(path) = save_token
        && result.ok
    {
        let data = result.data.as_mut().context("approval returned no data")?;
        let token = data
            .get("token")
            .and_then(serde_json::Value::as_str)
            .context("approval did not issue a token")?;
        private_file(&path, token)?;
        data.as_object_mut()
            .context("invalid token response")?
            .remove("token");
        data["token_file"] = json!(path);
    }
    if let Some(path) = save_invite
        && result.ok
    {
        let data = result.data.as_mut().context("approval returned no data")?;
        let offer = data
            .as_object_mut()
            .context("invalid approval response")?
            .remove("invitation")
            .context("approval did not create an invitation")?;
        let invitation = serde_json::from_value(offer)?;
        let ticket = cet_net::PairTicket {
            version: 1,
            server: invite_address.context("missing mesh address")?,
            invitation,
        };
        private_file(&path, &serde_json::to_string_pretty(&ticket)?)?;
        data["invitation_file"] = json!(path);
    }
    println!("{}", serde_json::to_string_pretty(&result)?);
    ensure!(result.ok, "operation failed");
    Ok(())
}

#[cfg(test)]
mod input_tests {
    use super::*;

    #[test]
    fn shortcuts_expand_in_a_fixed_order() {
        let events = input_events(
            None,
            Some("0.1,0.2".into()),
            Some("0.5,0.5".into()),
            "right",
            Some("Enter".into()),
            Some("hi".into()),
            Some(-3),
        )
        .unwrap();
        assert_eq!(
            events,
            vec![
                InputEvent::MouseMove { x: 0.1, y: 0.2 },
                InputEvent::MouseMove { x: 0.5, y: 0.5 },
                InputEvent::MouseButton {
                    button: PointerButton::Right,
                    pressed: true
                },
                InputEvent::MouseButton {
                    button: PointerButton::Right,
                    pressed: false
                },
                InputEvent::Key {
                    key: "Enter".into(),
                    pressed: true
                },
                InputEvent::Key {
                    key: "Enter".into(),
                    pressed: false
                },
                InputEvent::Text { text: "hi".into() },
                InputEvent::Scroll { dx: 0, dy: -3 },
            ]
        );
    }

    #[test]
    fn bad_input_is_refused_locally() {
        assert!(input_events(None, None, None, "left", None, None, None).is_err());
        assert!(input_events(None, None, Some("0.5".into()), "left", None, None, None).is_err());
        assert!(input_events(None, None, Some("a,b".into()), "left", None, None, None).is_err());
        assert!(
            input_events(None, None, Some("0.5,0.5".into()), "back", None, None, None).is_err()
        );
    }

    #[test]
    fn raw_json_is_parsed_strictly() {
        let ok = input_events(
            Some(r#"[{"type":"mouse_move","x":0.5,"y":0.5},{"type":"text","text":"x"}]"#.into()),
            None,
            None,
            "left",
            None,
            None,
            None,
        )
        .unwrap();
        assert_eq!(ok.len(), 2);
        // Unknown fields and unknown event types are rejected, not ignored.
        assert!(
            input_events(
                Some(r#"[{"type":"mouse_move","x":0,"y":0,"z":1}]"#.into()),
                None,
                None,
                "left",
                None,
                None,
                None
            )
            .is_err()
        );
        assert!(
            input_events(
                Some(r#"[{"type":"shell","cmd":"id"}]"#.into()),
                None,
                None,
                "left",
                None,
                None,
                None
            )
            .is_err()
        );
    }
}

#[cfg(test)]
mod duration_tests {
    use super::parse_duration_s;

    #[test]
    fn units_and_bad_input() {
        assert_eq!(parse_duration_s("90").unwrap(), 90);
        assert_eq!(parse_duration_s("90s").unwrap(), 90);
        assert_eq!(parse_duration_s("30m").unwrap(), 1800);
        assert_eq!(parse_duration_s(" 2h ").unwrap(), 7200);
        assert_eq!(parse_duration_s("1d").unwrap(), 86400);
        for bad in ["", "h", "2x", "-5", "1.5h", "99999999999999999999d"] {
            assert!(parse_duration_s(bad).is_err(), "{bad}");
        }
    }
}

#[cfg(test)]
mod sender_tests {
    use super::*;
    use std::collections::HashSet;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    /// The download path must really put a window of chunk reads on the wire at once: with a slow
    /// backend, a serial loop would take one handler delay per request.
    #[test]
    fn a_chunk_window_is_fetched_in_one_round_trip() {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let server = runtime
            .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
            .unwrap();
        let client_endpoint = runtime
            .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
            .unwrap();
        let task = runtime.spawn(cet_net::serve_mesh(
            server.clone(),
            HashSet::from([client_endpoint.id()]),
            Arc::new(|request: ApiRequest| ApiResponse {
                result: {
                    std::thread::sleep(Duration::from_millis(60));
                    CmdResult::ok_with(json!({"offset": 0}))
                },
                id: request.id,
            }),
        ));
        let address = server.addr();
        // `Sender` re-reads the peer address file on every call, exactly like the CLI does.
        let peer_file = std::env::temp_dir().join(format!(
            "cet-sender-peer-{}",
            cet_net::SecretKey::generate().public()
        ));
        std::fs::write(&peer_file, serde_json::to_vec(&address).unwrap()).unwrap();
        let mesh = cet_net::MeshClient::new(client_endpoint.clone());
        let token = "0".repeat(64);
        let sequence = AtomicU64::new(0);
        let sender = Sender {
            runtime: &runtime,
            token: &token,
            mesh: Some(&mesh),
            peer_file: Some(&peer_file),
            peer: Some(&address),
            addr: None,
            sequence: &sequence,
        };

        let actions: Vec<ApiAction> = (0..8)
            .map(|index| ApiAction::Query {
                query: Query::ReadFileChunk {
                    pod_id: "p1".into(),
                    path: "binary".into(),
                    offset: index as u64 * 65536,
                    limit: 65536,
                },
            })
            .collect();
        // 先跑一轮把 QUIC 握手排除在计时之外：本测试只验证窗口在一次往返里取回，
        // 而在负载高的机器上冷握手本身就可能超过阈值。
        let warmup = sender.send_many(actions.clone()).unwrap();
        assert_eq!(warmup.len(), 8);
        let started = Instant::now();
        let results = sender.send_many(actions).unwrap();
        let elapsed = started.elapsed();
        assert_eq!(results.len(), 8);
        assert!(
            elapsed < Duration::from_millis(300),
            "the window took {elapsed:?}; it did not pipeline"
        );

        runtime.block_on(mesh.disconnect());
        runtime.block_on(client_endpoint.close());
        runtime.block_on(server.close());
        let _ = runtime.block_on(task);
        let _ = std::fs::remove_file(&peer_file);
    }
}
