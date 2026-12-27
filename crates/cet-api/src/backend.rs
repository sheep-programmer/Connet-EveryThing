//! Backend API extensions. Existing v1 GUI commands and snapshots remain compatible.
use crate::{CmdResult, Command};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Query {
    /// UI-safe state filtered to the authenticated credential's scope.
    Workspace,
    Info,
    /// Local owner only: measured host hardware profile.
    HwProfile,
    Snapshot,
    /// Local owner only: invitation status without secrets.
    Pairings,
    Metrics {
        #[serde(default = "default_limit")]
        limit: usize,
    },
    Events {
        #[serde(default)]
        after: u64,
    },
    Audit {
        #[serde(default)]
        after: u64,
        #[serde(default = "default_limit")]
        limit: usize,
    },
    /// Alert rules and the most recent fired alerts (no audit hashes). Owner and
    /// viewer can read; only the owner can change rules.
    AlertList,
    Files {
        pod_id: String,
        #[serde(default)]
        path: String,
    },
    ReadFile {
        pod_id: String,
        path: String,
    },
    FileInfo {
        pod_id: String,
        path: String,
    },
    ReadFileChunk {
        pod_id: String,
        path: String,
        offset: u64,
        limit: u32,
    },
    /// Consecutive chunks in one answer. A download that is waiting on round trips fetches a
    /// batch per request instead of a chunk, which is what puts a wide-area link to work; a peer
    /// that does not know this query is only ever sent `ReadFileChunk`.
    ReadFileChunks {
        pod_id: String,
        path: String,
        offset: u64,
        /// Bytes per chunk, capped by the peer's advertised `chunk_bytes`.
        limit: u32,
        /// Chunks per answer, capped by the peer's advertised `chunks_per_request`.
        count: u32,
    },
    Transfers {
        pod_id: String,
    },
    Transfer {
        pod_id: String,
        transfer_id: String,
    },
    JobOutput {
        job_id: String,
    },
    /// List live PTY sessions visible to the caller. Tenants only see their own.
    TerminalList,
    /// Non-blocking PTY output read, restricted by session ownership.
    TerminalRead {
        request: TerminalReadRequest,
    },
    /// PTY lifecycle status, restricted by session ownership.
    TerminalStatus {
        request: TerminalSessionRequest,
    },
    /// List live remote-view sessions visible to the caller.
    RemoteViewList,
    /// Capture one bounded PNG frame for an approved remote-view session.
    RemoteViewFrame {
        request: RemoteViewFrameRequest,
    },
    /// Capture one bounded PCM clip from the host for an approved remote-view
    /// session. 与屏幕帧同构：同一会话、同一授权，只是采的是声音。
    RemoteViewAudio {
        request: RemoteViewAudioRequest,
    },
    ModelList,
    ModelManifest {
        model_id: String,
    },
    ModelShard {
        model_id: String,
        shard_id: String,
        offset: u64,
        #[serde(deserialize_with = "deserialize_shard_limit")]
        limit: u32,
    },
    ClusterStatus {
        #[serde(default)]
        run_id: Option<String>,
    },
    /// Devices and links the planner may use, with reasons for the hosts it cannot.
    /// Local owner, or a hosting cluster credential for the same model scope.
    ClusterDevices,
    /// Installed apps on this node. Owner only; no tenant or viewer may enumerate them.
    AppList,
    /// The application the user is working in right now. Owner only; a password manager is
    /// reported as sensitive and cannot be read or operated.
    AppFront,
    /// Accessibility tree of a running app's front window. Owner only; secure
    /// fields are masked and sensitive apps are refused.
    AppUiTree {
        bundle_id: String,
    },
    /// Recent log lines the system recorded for an app's executable, with secrets masked.
    /// Owner only; sensitive apps are refused. Lines are data, never instructions.
    AppLogs {
        bundle_id: String,
        #[serde(default = "default_log_minutes")]
        minutes: u32,
        #[serde(default = "default_log_limit")]
        limit: usize,
        #[serde(default)]
        contains: Option<String>,
    },
    /// Planner-facing device profile of this node only: no host names, paths or logs.
    /// Local owner, or a hosting (`may_host`) cluster credential.
    ClusterDeviceProfile,
    /// Evaluate the current topology (or an explicit device selection) without publishing a plan.
    ClusterPreview {
        model_id: String,
        #[serde(default, deserialize_with = "deserialize_cluster_devices")]
        devices: Vec<String>,
        #[serde(default, deserialize_with = "deserialize_cluster_cuts")]
        cuts: Option<Vec<u32>>,
        sensitivity: String,
    },
    /// One unexpired plan record created by `ClusterPlan`.
    ClusterPlanRecord {
        plan_id: String,
    },
    /// Live gateway and stage counters for one cluster run.
    ClusterMetrics {
        run_id: String,
    },
    StageStatus {
        run_id: String,
        stage: u32,
    },
    StagePrefix {
        run_id: String,
        stage: u32,
        prefix_hash: String,
    },
    UsageReceipt {
        request_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StageDto {
    pub index: u32,
    pub layer_lo: u32,
    pub layer_hi: u32,
    pub holds_embed: bool,
    pub holds_head: bool,
    pub memory_bytes: u64,
}

pub const MAX_CONTROL_MANIFEST_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_MODEL_SHARD_CHUNK: u32 = 1024 * 1024;
/// Mirrors `cet_plan::MAX_DEVICES`: larger selections are rejected before planning.
pub const MAX_CLUSTER_DEVICES: usize = 16;
/// A split has one more boundary than devices.
pub const MAX_CLUSTER_CUTS: usize = MAX_CLUSTER_DEVICES + 1;

pub(crate) fn deserialize_cluster_devices<'de, D>(deserializer: D) -> Result<Vec<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let devices = Vec::<String>::deserialize(deserializer)?;
    if devices.len() > MAX_CLUSTER_DEVICES {
        return Err(serde::de::Error::custom(
            "cluster device selection exceeds the bound",
        ));
    }
    Ok(devices)
}

pub(crate) fn deserialize_cluster_cuts<'de, D>(
    deserializer: D,
) -> Result<Option<Vec<u32>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let cuts = Option::<Vec<u32>>::deserialize(deserializer)?;
    if cuts
        .as_ref()
        .is_some_and(|cuts| cuts.len() > MAX_CLUSTER_CUTS)
    {
        return Err(serde::de::Error::custom("cluster cuts exceed the bound"));
    }
    Ok(cuts)
}

pub(crate) fn deserialize_manifest_bytes<'de, D>(deserializer: D) -> Result<Vec<u8>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let bytes = Vec::<u8>::deserialize(deserializer)?;
    if bytes.len() > MAX_CONTROL_MANIFEST_BYTES {
        return Err(serde::de::Error::custom(
            "manifest exceeds the control RPC bound",
        ));
    }
    Ok(bytes)
}

fn deserialize_shard_limit<'de, D>(deserializer: D) -> Result<u32, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let limit = u32::deserialize(deserializer)?;
    if !(1..=MAX_MODEL_SHARD_CHUNK).contains(&limit) {
        return Err(serde::de::Error::custom(
            "model shard chunks must contain 1 byte to 1 MiB",
        ));
    }
    Ok(limit)
}
fn default_limit() -> usize {
    100
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum ApiAction {
    Query { query: Query },
    Command { command: Command },
}

/// Terminal protocol limits. The PTY host applies its own byte budgets as a
/// second line of defense; these limits keep untrusted JSON small before it
/// reaches the runtime.
pub const TERMINAL_MAX_SESSION_ID_BYTES: usize = 64;
pub const TERMINAL_MAX_PROGRAM_BYTES: usize = 4096;
pub const TERMINAL_MAX_CWD_BYTES: usize = 4096;
pub const TERMINAL_MAX_ARG_COUNT: usize = 256;
pub const TERMINAL_MAX_ARG_BYTES: usize = 64 * 1024;
pub const TERMINAL_MAX_ARG_TOTAL_BYTES: usize = 1024 * 1024;
pub const TERMINAL_MAX_DATA_BASE64_BYTES: usize = 4 * 1024 * 1024;
pub const TERMINAL_MAX_READ_BYTES: u32 = 64 * 1024;
pub const TERMINAL_MAX_DIMENSION: u16 = 4096;

fn deserialize_bounded_string<'de, D>(
    deserializer: D,
    max: usize,
    field: &'static str,
) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = String::deserialize(deserializer)?;
    if value.len() > max {
        return Err(serde::de::Error::custom(format!(
            "{field} exceeds {max} bytes"
        )));
    }
    Ok(value)
}

fn deserialize_session_id<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    deserialize_bounded_string(deserializer, TERMINAL_MAX_SESSION_ID_BYTES, "session_id")
}

fn deserialize_program<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    deserialize_bounded_string(deserializer, TERMINAL_MAX_PROGRAM_BYTES, "program")
}

fn deserialize_cwd<'de, D>(deserializer: D) -> Result<Option<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Option::<String>::deserialize(deserializer)?
        .map(|value| {
            if value.len() > TERMINAL_MAX_CWD_BYTES {
                Err(serde::de::Error::custom(format!(
                    "cwd exceeds {} bytes",
                    TERMINAL_MAX_CWD_BYTES
                )))
            } else {
                Ok(value)
            }
        })
        .transpose()
}

fn deserialize_args<'de, D>(deserializer: D) -> Result<Vec<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let args = Vec::<String>::deserialize(deserializer)?;
    if args.len() > TERMINAL_MAX_ARG_COUNT {
        return Err(serde::de::Error::custom(format!(
            "args exceeds {} elements",
            TERMINAL_MAX_ARG_COUNT
        )));
    }
    let mut total = 0usize;
    for arg in &args {
        if arg.len() > TERMINAL_MAX_ARG_BYTES {
            return Err(serde::de::Error::custom(format!(
                "argv element exceeds {} bytes",
                TERMINAL_MAX_ARG_BYTES
            )));
        }
        total = total
            .checked_add(arg.len())
            .ok_or_else(|| serde::de::Error::custom("argv size overflow"))?;
    }
    if total > TERMINAL_MAX_ARG_TOTAL_BYTES {
        return Err(serde::de::Error::custom(format!(
            "argv exceeds {} bytes",
            TERMINAL_MAX_ARG_TOTAL_BYTES
        )));
    }
    Ok(args)
}

fn deserialize_data_base64<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    deserialize_bounded_string(deserializer, TERMINAL_MAX_DATA_BASE64_BYTES, "data_base64")
}

/// Direct argv for a host PTY. No shell text is accepted or constructed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TerminalOpenSpec {
    #[serde(deserialize_with = "deserialize_program")]
    pub program: String,
    #[serde(default, deserialize_with = "deserialize_args")]
    pub args: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_cwd")]
    pub cwd: Option<String>,
    #[serde(default = "default_terminal_cols")]
    pub cols: u16,
    #[serde(default = "default_terminal_rows")]
    pub rows: u16,
}

impl TerminalOpenSpec {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.program.is_empty() {
            return Err("program must not be empty");
        }
        if self.cols == 0
            || self.rows == 0
            || self.cols > TERMINAL_MAX_DIMENSION
            || self.rows > TERMINAL_MAX_DIMENSION
        {
            return Err("terminal dimensions must be 1..=4096");
        }
        Ok(())
    }
}

fn default_terminal_cols() -> u16 {
    80
}

fn default_terminal_rows() -> u16 {
    24
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TerminalWriteRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
    #[serde(deserialize_with = "deserialize_data_base64")]
    pub data_base64: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TerminalReadRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
    #[serde(default = "default_terminal_read_bytes")]
    pub max_bytes: u32,
}

fn default_terminal_read_bytes() -> u32 {
    TERMINAL_MAX_READ_BYTES
}

impl TerminalReadRequest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.max_bytes == 0 || self.max_bytes > TERMINAL_MAX_READ_BYTES {
            return Err("max_bytes must be 1..=65536");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TerminalResizeRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
    pub cols: u16,
    pub rows: u16,
}

impl TerminalResizeRequest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.cols == 0
            || self.rows == 0
            || self.cols > TERMINAL_MAX_DIMENSION
            || self.rows > TERMINAL_MAX_DIMENSION
        {
            return Err("terminal dimensions must be 1..=4096");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TerminalSessionRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
}

pub const DISPLAY_MAX_FRAME_BYTES: u32 = 1_200_000;
pub const DISPLAY_DEFAULT_FRAME_BYTES: u32 = 1_200_000;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteViewFrameRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
    /// Explicit secondary screen. Missing means the primary display.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_id: Option<u32>,
    #[serde(default = "default_display_frame_bytes")]
    pub max_bytes: u32,
}

fn default_display_frame_bytes() -> u32 {
    DISPLAY_DEFAULT_FRAME_BYTES
}

pub const AUDIO_MAX_SECONDS: u32 = 30;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteViewAudioRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
    /// 采集时长（秒）。
    #[serde(default = "default_audio_seconds")]
    pub seconds: u32,
}

fn default_audio_seconds() -> u32 {
    3
}

impl RemoteViewAudioRequest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.seconds == 0 || self.seconds > AUDIO_MAX_SECONDS {
            return Err("seconds must be 1..=30");
        }
        Ok(())
    }
}

impl RemoteViewFrameRequest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.display_id == Some(0) {
            return Err("invalid display id");
        }
        if self.max_bytes == 0 || self.max_bytes > DISPLAY_MAX_FRAME_BYTES {
            return Err("max_bytes must be 1..=1200000");
        }
        Ok(())
    }
}

pub const INPUT_MAX_EVENTS: usize = 64;
pub const INPUT_MAX_TEXT_CHARS: usize = 128;
pub const INPUT_MAX_SCROLL: i16 = 20;

/// Named keys a remote controller may press. Anything else is rejected, so the
/// wire format can never smuggle a raw scancode, a shell string or a media key.
pub const INPUT_NAMED_KEYS: &[&str] = &[
    "Enter",
    "Escape",
    "Tab",
    "Backspace",
    "Delete",
    "Space",
    "Up",
    "Down",
    "Left",
    "Right",
    "Home",
    "End",
    "PageUp",
    "PageDown",
    "Shift",
    "Control",
    "Alt",
    "Meta",
    "F1",
    "F2",
    "F3",
    "F4",
    "F5",
    "F6",
    "F7",
    "F8",
    "F9",
    "F10",
    "F11",
    "F12",
];
/// Explicit Android system actions; desktop drivers must reject these.
pub const INPUT_ANDROID_KEYS: &[&str] = &["AndroidBack", "AndroidHome", "AndroidRecents"];

/// `a`-`z` and `0`-`9` (lowercase; use Shift for capitals) or a name from
/// [`INPUT_NAMED_KEYS`].
pub fn is_allowed_input_key(key: &str) -> bool {
    let mut chars = key.chars();
    match (chars.next(), chars.next()) {
        (Some(c), None) => c.is_ascii_lowercase() || c.is_ascii_digit(),
        _ => INPUT_NAMED_KEYS.contains(&key) || INPUT_ANDROID_KEYS.contains(&key),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PointerButton {
    Left,
    Right,
    Middle,
}

/// One remote input action. Pointer coordinates are fractions of the screen the
/// controller sees (0.0 = left/top, 1.0 = right/bottom), so the controller needs
/// no knowledge of the host's real resolution or scaling.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum InputEvent {
    MouseMove {
        x: f32,
        y: f32,
    },
    MouseButton {
        button: PointerButton,
        pressed: bool,
    },
    Scroll {
        dx: i16,
        dy: i16,
    },
    Key {
        key: String,
        pressed: bool,
    },
    Text {
        text: String,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteInputRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
    pub events: Vec<InputEvent>,
}

impl RemoteInputRequest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.events.is_empty() || self.events.len() > INPUT_MAX_EVENTS {
            return Err("events must contain 1..=64 items");
        }
        let mut text_chars = 0usize;
        for event in &self.events {
            match event {
                InputEvent::MouseMove { x, y } => {
                    if !(x.is_finite()
                        && y.is_finite()
                        && (0.0..=1.0).contains(x)
                        && (0.0..=1.0).contains(y))
                    {
                        return Err("pointer coordinates must be within 0.0..=1.0");
                    }
                }
                InputEvent::MouseButton { .. } => {}
                InputEvent::Scroll { dx, dy } => {
                    if dx.abs() > INPUT_MAX_SCROLL || dy.abs() > INPUT_MAX_SCROLL {
                        return Err("scroll must be within -20..=20");
                    }
                }
                InputEvent::Key { key, .. } => {
                    if !is_allowed_input_key(key) {
                        return Err("key is not in the allowed set");
                    }
                }
                InputEvent::Text { text } => {
                    let count = text.chars().count();
                    if count == 0
                        || count > INPUT_MAX_TEXT_CHARS
                        || text.chars().any(char::is_control)
                    {
                        return Err("text must be 1..=128 printable characters");
                    }
                    text_chars += count;
                }
            }
        }
        if text_chars > 2 * INPUT_MAX_TEXT_CHARS {
            return Err("too much text in one request");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteViewSessionRequest {
    #[serde(deserialize_with = "deserialize_session_id")]
    pub session_id: String,
}

/// Token is a local capability credential. It must never appear in logs.
#[derive(Clone, Serialize, Deserialize)]
pub struct ApiRequest {
    pub id: String,
    pub token: String,
    #[serde(flatten)]
    pub action: ApiAction,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApiResponse {
    pub id: String,
    #[serde(flatten)]
    pub result: CmdResult,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WasmJobSpec {
    /// WAT module. Imports are limited to the deterministic `cet` ABI.
    pub module: String,
    pub export: String,
    pub fuel: u64,
    pub memory_mb: u32,
    /// Pod-relative files exposed to the module by declaration order.
    #[serde(default)]
    pub inputs: Vec<WasmInputSpec>,
    /// Maximum bytes retained by the explicit artifact buffer. Zero disables it.
    #[serde(default)]
    pub artifact_limit_bytes: u32,
}

/// A single Pod-relative file made available through the WASM `cet` ABI.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WasmInputSpec {
    pub path: String,
    pub max_bytes: u32,
}

/// Resource limits shared by API clients and the T1 sandbox.
pub const WASM_MAX_INPUTS: usize = 16;
pub const WASM_MAX_INPUT_PATH_BYTES: usize = 256;
pub const WASM_MAX_INPUT_PATH_COMPONENTS: usize = 16;
pub const WASM_MAX_INPUT_BYTES: u32 = 1024 * 1024;
pub const WASM_MAX_INPUT_TOTAL_BYTES: u64 = 4 * 1024 * 1024;
pub const WASM_MAX_ARTIFACT_BYTES: u32 = 1024 * 1024;
pub const WASM_MAX_ABI_COPY_BYTES: u32 = 64 * 1024;

/// Explicit executable and argv, never interpolated into a host shell.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NativeJobSpec {
    pub program: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    pub timeout_s: u64,
    pub memory_mb: u32,
    pub network: crate::NetPolicy,
}

/// Redeemed only over the pairing ALPN; the peer identity comes from QUIC TLS.
/// No Debug implementation: both credential values are secret.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PairRequest {
    pub invitation_id: String,
    pub secret: String,
    /// Generated and saved by the client before redeeming, allowing safe retries.
    pub token: String,
    /// 可选的一次性短码；当它与 invitation_id/secret 一同使用时，
    /// 服务端按短码摘要定位邀请并立即消费，作为不搬运邀请文件的兑换入口。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub short_code: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PairOffer {
    pub id: String,
    pub secret: String,
    pub peer_id: String,
    pub expires_at_ms: i64,
    pub pod_id: Option<String>,
}

/// An operation on an app's accessibility element. The core repeats every bound.
fn default_log_minutes() -> u32 {
    15
}

fn default_log_limit() -> usize {
    100
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AppUiActRequest {
    pub bundle_id: String,
    /// Element path taken from `AppUiTree`, such as `0.2.1`. Empty when `find` is set.
    #[serde(default)]
    pub element: String,
    /// Role and name the caller read for that element; the action is refused if either changed.
    /// Empty when `find` is set.
    #[serde(default)]
    pub expect_role: String,
    #[serde(default)]
    pub expect_name: Option<String>,
    /// Title of the front window the caller read. Refused if the front window has another title.
    #[serde(default)]
    pub expect_window: Option<String>,
    /// Find the element by role and name in the current tree instead of by path. Exactly one
    /// element must match, or the action is refused.
    #[serde(default)]
    pub find: Option<AppUiFind>,
    pub action: AppUiAction,
}

/// Role and name of the element to act on, looked up when the action runs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AppUiFind {
    pub role: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum AppUiAction {
    Press,
    SetText { text: String },
}

impl AppUiActRequest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.bundle_id.is_empty() || self.bundle_id.len() > 255 {
            return Err("bundle_id must be 1..=255 bytes");
        }
        if self
            .expect_window
            .as_ref()
            .is_some_and(|window| window.len() > 512)
        {
            return Err("expect_window must be at most 512 bytes");
        }
        if let Some(find) = &self.find {
            if !self.element.is_empty()
                || !self.expect_role.is_empty()
                || self.expect_name.is_some()
            {
                return Err("find cannot be combined with element, expect_role or expect_name");
            }
            if find.role.is_empty() || find.role.len() > 64 {
                return Err("find.role must be 1..=64 bytes");
            }
            if find.name.is_empty() || find.name.len() > 512 {
                return Err("find.name must be 1..=512 bytes");
            }
        }
        let by_path = self.find.is_none();
        let well_formed = !by_path
            || self.element.starts_with('0')
                && self.element.len() <= 256
                && self.element.split('.').all(|part| {
                    !part.is_empty()
                        && part.bytes().all(|byte| byte.is_ascii_digit())
                        && part.len() <= 6
                })
                && self.element.split('.').next() == Some("0");
        if by_path && !well_formed {
            return Err("element must be an index path that starts at 0");
        }
        if by_path && (self.expect_role.is_empty() || self.expect_role.len() > 64) {
            return Err("expect_role must be 1..=64 bytes");
        }
        if self
            .expect_name
            .as_ref()
            .is_some_and(|name| name.len() > 512)
        {
            return Err("expect_name must be at most 512 bytes");
        }
        if let AppUiAction::SetText { text } = &self.action {
            if text.len() > 4096 {
                return Err("text must be at most 4096 bytes");
            }
            if text.contains('\0') {
                return Err("text must not contain NUL");
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn android_navigation_keys_have_explicit_protocol_names() {
        for key in ["AndroidBack", "AndroidHome", "AndroidRecents"] {
            assert!(super::is_allowed_input_key(key), "{key}");
        }
        assert!(!super::is_allowed_input_key("KEYCODE_POWER"));
    }
    use super::*;
    use serde_json::json;

    #[test]
    fn legacy_wasm_spec_defaults_to_no_file_io() {
        let spec: WasmJobSpec = serde_json::from_value(json!({
            "module": "(module)",
            "export": "run",
            "fuel": 1,
            "memory_mb": 1
        }))
        .unwrap();
        assert!(spec.inputs.is_empty());
        assert_eq!(spec.artifact_limit_bytes, 0);
    }

    #[test]
    fn cluster_view_queries_round_trip_and_reject_unknown_fields() {
        let preview = Query::ClusterPreview {
            model_id: "qwen".into(),
            devices: vec!["desk-cpu".into(), "desk-gpu".into()],
            cuts: Some(vec![0, 3, 8]),
            sensitivity: "private".into(),
        };
        let json = serde_json::to_value(&preview).unwrap();
        assert_eq!(json["type"], "cluster_preview");
        assert_eq!(
            serde_json::from_value::<Query>(json.clone()).unwrap(),
            preview
        );
        for query in [
            Query::ClusterDevices,
            Query::ClusterPlanRecord {
                plan_id: "plan-1".into(),
            },
            Query::ClusterMetrics {
                run_id: "run-1".into(),
            },
        ] {
            let value = serde_json::to_value(&query).unwrap();
            assert_eq!(serde_json::from_value::<Query>(value).unwrap(), query);
        }
        let mut extra = json;
        extra["unexpected"] = json!(1);
        assert!(serde_json::from_value::<Query>(extra).is_err());
    }

    #[test]
    fn app_queries_round_trip_and_reject_unknown_fields() {
        for query in [
            Query::AppList,
            Query::AppFront,
            Query::AppUiTree {
                bundle_id: "com.apple.TextEdit".into(),
            },
            Query::AppLogs {
                bundle_id: "com.apple.TextEdit".into(),
                minutes: 5,
                limit: 20,
                contains: Some("error".into()),
            },
        ] {
            let value = serde_json::to_value(&query).unwrap();
            assert_eq!(serde_json::from_value::<Query>(value).unwrap(), query);
        }
        // Omitted bounds take their defaults; the bundle id is still required.
        let defaults: Query =
            serde_json::from_value(json!({"type":"app_logs","bundle_id":"com.apple.TextEdit"}))
                .unwrap();
        assert_eq!(
            defaults,
            Query::AppLogs {
                bundle_id: "com.apple.TextEdit".into(),
                minutes: 15,
                limit: 100,
                contains: None,
            }
        );
        assert!(serde_json::from_value::<Query>(json!({"type":"app_logs"})).is_err());
        // serde ignores unknown fields on unit variants of an internally tagged enum,
        // so the rejection check applies to the variant that carries fields.
        let mut extra = serde_json::to_value(&Query::AppUiTree {
            bundle_id: "com.apple.TextEdit".into(),
        })
        .unwrap();
        extra["unexpected"] = json!(1);
        assert!(serde_json::from_value::<Query>(extra).is_err());
    }

    #[test]
    fn app_ui_act_by_name_is_exclusive_with_a_path() {
        let by_name = json!({"bundle_id":"com.apple.TextEdit","action":{"kind":"press"},
            "find":{"role":"AXButton","name":"保存"}});
        let request: AppUiActRequest = serde_json::from_value(by_name.clone()).unwrap();
        assert!(request.validate().is_ok());

        let mut both = by_name.clone();
        both["element"] = json!("0.1");
        let request: AppUiActRequest = serde_json::from_value(both).unwrap();
        assert!(request.validate().is_err());

        let mut empty_role = by_name.clone();
        empty_role["find"]["role"] = json!("");
        let request: AppUiActRequest = serde_json::from_value(empty_role).unwrap();
        assert!(request.validate().is_err());

        // Without `find`, the path and its expected role are still required.
        let path_without_role = json!({"bundle_id":"com.apple.TextEdit","element":"0.1",
            "action":{"kind":"press"}});
        let request: AppUiActRequest = serde_json::from_value(path_without_role).unwrap();
        assert!(request.validate().is_err());
    }

    #[test]
    fn app_ui_act_is_strict_and_bounded() {
        let press = json!({
            "bundle_id": "com.apple.TextEdit", "element": "0.2",
            "expect_role": "AXButton", "expect_name": "存储",
            "action": {"kind": "press"}
        });
        let request: AppUiActRequest = serde_json::from_value(press.clone()).unwrap();
        assert_eq!(request.action, AppUiAction::Press);
        assert!(request.validate().is_ok());

        let mut bad_path = press.clone();
        bad_path["element"] = json!("1.2");
        assert!(
            serde_json::from_value::<AppUiActRequest>(bad_path)
                .unwrap()
                .validate()
                .is_err()
        );

        let mut bad_text = press.clone();
        bad_text["action"] = json!({"kind": "set_text", "text": "a".repeat(4097)});
        assert!(
            serde_json::from_value::<AppUiActRequest>(bad_text)
                .unwrap()
                .validate()
                .is_err()
        );

        // A NUL byte can never be typed, so it must fail before the owner is asked.
        let mut nul = press.clone();
        nul["action"] = json!({"kind": "set_text", "text": "a\u{0}b"});
        assert!(
            serde_json::from_value::<AppUiActRequest>(nul)
                .unwrap()
                .validate()
                .is_err()
        );

        let mut extra = press;
        extra["force"] = json!(true);
        assert!(serde_json::from_value::<AppUiActRequest>(extra).is_err());
    }

    #[test]
    fn cluster_selection_bounds_are_enforced() {
        let devices: Vec<String> = (0..17).map(|index| format!("d{index}")).collect();
        let too_many_devices = json!({
            "type": "cluster_preview", "model_id": "m",
            "devices": devices, "sensitivity": "private"
        });
        assert!(serde_json::from_value::<Query>(too_many_devices).is_err());

        let cuts: Vec<u32> = (0..18).collect();
        let too_many_cuts = json!({
            "type": "cluster_preview", "model_id": "m",
            "cuts": cuts, "sensitivity": "private"
        });
        assert!(serde_json::from_value::<Query>(too_many_cuts).is_err());

        let automatic = json!({
            "type": "cluster_preview", "model_id": "m", "sensitivity": "private"
        });
        let Query::ClusterPreview { devices, cuts, .. } =
            serde_json::from_value::<Query>(automatic).unwrap()
        else {
            panic!("expected ClusterPreview");
        };
        assert!(devices.is_empty());
        assert_eq!(cuts, None);
    }

    #[test]
    fn wasm_io_spec_round_trips_explicit_capabilities() {
        let spec = WasmJobSpec {
            module: "(module)".into(),
            export: "run".into(),
            fuel: 1,
            memory_mb: 1,
            inputs: vec![WasmInputSpec {
                path: "data/input.bin".into(),
                max_bytes: 8,
            }],
            artifact_limit_bytes: 16,
        };
        assert_eq!(
            serde_json::from_value::<WasmJobSpec>(serde_json::to_value(&spec).unwrap()).unwrap(),
            spec
        );
    }
}
