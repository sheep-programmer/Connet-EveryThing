//! Host terminal sessions backed by a real Unix PTY.
//!
//! This crate deliberately owns only terminal session lifecycle. It has no
//! MCP, CLI, Flutter, or CET business-layer integration. Unix sessions use a
//! PTY master and execute an argv vector directly; no command string is ever
//! assembled or passed to a shell by this crate. Windows and mobile targets
//! fail closed with [`PtyError::Unsupported`]. The implemented Unix backends are
//! Linux and macOS; other targets also fail closed. This is a host terminal,
//! not a sandbox: the program runs with the host user's permissions.

use std::ffi::OsString;
use std::fmt;
use std::io;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

mod host;
#[cfg(all(unix, not(target_os = "ios")))]
mod unix;
#[cfg(not(any(all(unix, not(target_os = "ios")), windows)))]
mod unsupported;
mod winargs;
#[cfg(windows)]
mod windows;
pub use host::PtyHost;
#[allow(unused_imports)]
pub(crate) use host::{SessionInner, SpawnedPty, StopReason};

const MAX_CONFIG_SESSIONS: usize = 1024;
const MAX_CONFIG_INPUT_BYTES: usize = 1024 * 1024;
const MAX_CONFIG_OUTPUT_BYTES: usize = 64 * 1024 * 1024;
const MAX_ARG_COUNT: usize = 256;
const MAX_ARG_BYTES: usize = 1024 * 1024;

/// A host-wide policy for clients that lose their transport connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DisconnectPolicy {
    /// Close the PTY and terminate its process group as soon as the owner disconnects.
    Close,
    /// Keep the session alive. The owner can continue using its [`SessionId`].
    KeepAlive,
}

/// Resource and lifecycle limits applied to every session opened by a host.
#[derive(Debug, Clone)]
pub struct HostConfig {
    pub max_sessions: usize,
    /// Maximum bytes accepted by one [`PtyHost::write`] call.
    pub max_input_bytes: usize,
    /// Maximum bytes buffered for one session before it is terminated.
    pub max_output_bytes: usize,
    /// Cumulative input budget, counting only bytes successfully written.
    pub max_total_input_bytes: u64,
    /// Cumulative PTY output budget, even if the client drains the buffer.
    pub max_total_output_bytes: u64,
    /// Measured from actual PTY input/output, not status/read polling or resize.
    pub idle_timeout: Option<Duration>,
    pub total_timeout: Option<Duration>,
    pub disconnect_policy: DisconnectPolicy,
}

impl Default for HostConfig {
    fn default() -> Self {
        Self {
            max_sessions: 32,
            max_input_bytes: 64 * 1024,
            max_output_bytes: 1024 * 1024,
            max_total_input_bytes: 16 * 1024 * 1024,
            max_total_output_bytes: 64 * 1024 * 1024,
            idle_timeout: Some(Duration::from_secs(15 * 60)),
            total_timeout: Some(Duration::from_secs(4 * 60 * 60)),
            disconnect_policy: DisconnectPolicy::Close,
        }
    }
}

impl HostConfig {
    pub fn validate(&self) -> Result<(), PtyError> {
        if !(1..=MAX_CONFIG_SESSIONS).contains(&self.max_sessions) {
            return Err(PtyError::InvalidConfig("max_sessions must be 1..=1024"));
        }
        if !(1..=MAX_CONFIG_INPUT_BYTES).contains(&self.max_input_bytes) {
            return Err(PtyError::InvalidConfig(
                "max_input_bytes must be 1..=1048576",
            ));
        }
        if !(1..=MAX_CONFIG_OUTPUT_BYTES).contains(&self.max_output_bytes) {
            return Err(PtyError::InvalidConfig(
                "max_output_bytes must be 1..=67108864",
            ));
        }
        if self.max_total_input_bytes == 0 || self.max_total_output_bytes == 0 {
            return Err(PtyError::InvalidConfig(
                "total byte budgets must be positive",
            ));
        }
        if self.idle_timeout.is_some_and(|value| value.is_zero()) {
            return Err(PtyError::InvalidConfig("idle_timeout must be positive"));
        }
        if self.total_timeout.is_some_and(|value| value.is_zero()) {
            return Err(PtyError::InvalidConfig("total_timeout must be positive"));
        }
        Ok(())
    }
}

/// Turn the program a client asked for into the path to run.
///
/// On Windows `cmd.exe`, `powershell.exe` and `pwsh.exe` may be named without a
/// path and map to their fixed system locations; no other bare name is looked up
/// on `PATH`, so it stays relative and `CommandSpec::validate` rejects it.
/// Everywhere else, and for any absolute path, the name is used as given.
pub fn resolve_program(name: &str) -> PathBuf {
    #[cfg(windows)]
    {
        let root = std::env::var("SystemRoot").ok();
        let files = std::env::var("ProgramFiles").ok();
        if let Some(path) = winargs::windows_shell_path(name, root.as_deref(), files.as_deref()) {
            return path;
        }
    }
    PathBuf::from(name)
}

/// A program and its arguments. The program is executed directly with `execve`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandSpec {
    pub program: PathBuf,
    pub args: Vec<OsString>,
    /// Applied with `chdir` in the child before `execve`; it is never put in the environment.
    pub cwd: Option<PathBuf>,
}

impl CommandSpec {
    pub fn new(program: impl Into<PathBuf>) -> Self {
        Self {
            program: program.into(),
            args: Vec::new(),
            cwd: None,
        }
    }

    /// The fixed default shell. On Unix a login `/bin/sh` (`-l` is an argv
    /// element, not shell text); on Windows the system `cmd.exe`.
    pub fn default_shell() -> Self {
        if cfg!(windows) {
            Self::new(resolve_program("cmd.exe"))
        } else {
            Self::new("/bin/sh").arg("-l")
        }
    }

    pub fn arg(mut self, arg: impl Into<OsString>) -> Self {
        self.args.push(arg.into());
        self
    }

    pub fn args<I, S>(mut self, args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<OsString>,
    {
        self.args.extend(args.into_iter().map(Into::into));
        self
    }

    pub fn current_dir(mut self, cwd: impl Into<PathBuf>) -> Self {
        self.cwd = Some(cwd.into());
        self
    }

    pub fn validate(&self) -> Result<(), PtyError> {
        if !self.program.is_absolute() {
            return Err(PtyError::InvalidCommand("program must be an absolute path"));
        }
        if self.args.len() > MAX_ARG_COUNT {
            return Err(PtyError::InvalidCommand("too many argv elements"));
        }
        let program_len = self.program.as_os_str().as_encoded_bytes().len();
        if program_len == 0 || program_len > MAX_ARG_BYTES {
            return Err(PtyError::InvalidCommand("program path is too long"));
        }
        let mut bytes = program_len;
        for arg in &self.args {
            let arg_len = arg.as_encoded_bytes().len();
            bytes = bytes
                .checked_add(arg_len)
                .ok_or(PtyError::InvalidCommand("argv size overflow"))?;
            if bytes > MAX_ARG_BYTES {
                return Err(PtyError::InvalidCommand("argv is too large"));
            }
        }
        if self.cwd.as_ref().is_some_and(|cwd| !cwd.is_absolute()) {
            return Err(PtyError::InvalidCommand("cwd must be an absolute path"));
        }
        if self
            .cwd
            .as_ref()
            .is_some_and(|cwd| cwd.as_os_str().as_encoded_bytes().len() > MAX_ARG_BYTES)
        {
            return Err(PtyError::InvalidCommand("cwd is too long"));
        }
        if std::iter::once(self.program.as_os_str())
            .chain(self.args.iter().map(OsString::as_os_str))
            .chain(self.cwd.iter().map(|path| path.as_os_str()))
            .any(|value| value.as_encoded_bytes().contains(&0))
        {
            return Err(PtyError::InvalidCommand("command contains NUL"));
        }
        Ok(())
    }
}

/// Initial or resized terminal dimensions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TerminalSize {
    pub cols: u16,
    pub rows: u16,
}

impl Default for TerminalSize {
    fn default() -> Self {
        Self { cols: 80, rows: 24 }
    }
}

impl TerminalSize {
    pub fn validate(self) -> Result<(), PtyError> {
        if self.cols == 0 || self.rows == 0 {
            return Err(PtyError::InvalidResize);
        }
        Ok(())
    }
}

/// An optional caller-owned cancellation source for an opened session.
#[derive(Debug, Clone, Default)]
pub struct CancellationToken(Arc<AtomicBool>);

impl CancellationToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// Parameters supplied to [`PtyHost::open`].
#[derive(Debug, Clone)]
pub struct OpenRequest {
    pub command: CommandSpec,
    pub size: TerminalSize,
    pub cancellation: Option<CancellationToken>,
}

impl OpenRequest {
    pub fn new(command: CommandSpec) -> Self {
        Self {
            command,
            size: TerminalSize::default(),
            cancellation: None,
        }
    }

    pub fn size(mut self, size: TerminalSize) -> Self {
        self.size = size;
        self
    }

    pub fn cancellation(mut self, token: CancellationToken) -> Self {
        self.cancellation = Some(token);
        self
    }
}

impl Default for OpenRequest {
    fn default() -> Self {
        Self::new(CommandSpec::default_shell())
    }
}

/// Identifier scoped to one host instance. It is not an authorization token.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SessionId(pub(crate) u64);

impl SessionId {
    pub fn from_u64(id: u64) -> Self {
        Self(id)
    }

    pub fn get(self) -> u64 {
        self.0
    }
}

impl std::str::FromStr for SessionId {
    type Err = std::num::ParseIntError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        s.parse::<u64>().map(Self)
    }
}

impl fmt::Display for SessionId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(formatter)
    }
}

/// Terminal/process state. A terminal state remains readable until `close`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionStatus {
    Running,
    Exited {
        code: Option<i32>,
        signal: Option<i32>,
    },
    Closed,
    Cancelled,
    TimedOut {
        idle: bool,
    },
    InputLimitExceeded,
    OutputLimitExceeded,
    IoError,
}

impl SessionStatus {
    pub fn is_terminal(self) -> bool {
        !matches!(self, Self::Running)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadChunk {
    pub data: Vec<u8>,
    pub status: SessionStatus,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CloseInfo {
    pub status: SessionStatus,
}

#[derive(Debug)]
pub enum PtyError {
    Unsupported,
    InvalidConfig(&'static str),
    InvalidCommand(&'static str),
    InvalidResize,
    CapacityExceeded,
    InputTooLarge {
        max: usize,
        actual: usize,
    },
    InputLimitExceeded,
    ReadTooLarge {
        max: usize,
        actual: usize,
    },
    NotFound(SessionId),
    SessionClosed(SessionStatus),
    WouldBlock,
    Cancelled,
    /// 子进程没能启动：程序不存在、没有执行权限、工作目录无效等。
    /// 与 `Io` 分开是为了给用户一句能看懂的话——`Os { code: 2, ... }`
    /// 对终端用户没有任何意义。
    SpawnFailed {
        program: String,
        reason: String,
    },
    Io(io::Error),
}

impl fmt::Display for PtyError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unsupported => formatter.write_str("PTY is unsupported on this platform"),
            Self::InvalidConfig(message) | Self::InvalidCommand(message) => {
                formatter.write_str(message)
            }
            Self::InvalidResize => {
                formatter.write_str("terminal rows and columns must be non-zero")
            }
            Self::CapacityExceeded => formatter.write_str("PTY session capacity exceeded"),
            Self::InputTooLarge { max, actual } => {
                write!(formatter, "input is {actual} bytes, limit is {max}")
            }
            Self::InputLimitExceeded => formatter.write_str("session input budget exceeded"),
            Self::ReadTooLarge { max, actual } => {
                write!(formatter, "read request is {actual} bytes, limit is {max}")
            }
            Self::NotFound(id) => write!(formatter, "PTY session {id} was not found"),
            Self::SessionClosed(status) => write!(formatter, "PTY session is {status:?}"),
            Self::WouldBlock => formatter.write_str("PTY operation would block"),
            Self::Cancelled => formatter.write_str("operation was cancelled"),
            Self::SpawnFailed { program, reason } => {
                write!(formatter, "无法启动 {program}：{reason}")
            }
            Self::Io(error) => error.fmt(formatter),
        }
    }
}

impl std::error::Error for PtyError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            _ => None,
        }
    }
}

impl From<io::Error> for PtyError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

#[cfg(test)]
mod tests;
