use super::{
    CancellationToken, CloseInfo, HostConfig, OpenRequest, PtyError, ReadChunk, SessionId,
    SessionStatus, TerminalSize,
};
use std::collections::{HashMap, VecDeque};
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::Instant;

#[cfg(all(unix, not(target_os = "ios")))]
use crate::unix as platform;
#[cfg(not(any(all(unix, not(target_os = "ios")), windows)))]
use crate::unsupported as platform;
#[cfg(windows)]
use crate::windows as platform;

pub(crate) struct SpawnedPty {
    pub master: platform::Master,
    /// What the platform needs to stop the process again (Unix: nothing beyond
    /// the pid; Windows: the process and job handles).
    pub control: platform::Control,
    pub pid: i32,
}

#[derive(Debug, Clone, Copy)]
#[allow(dead_code)]
pub(crate) enum StopReason {
    Closed,
    Cancelled,
    TimedOut { idle: bool },
    OutputLimitExceeded,
}

#[allow(dead_code)]
pub(crate) struct SessionInner {
    pub master: Mutex<Option<platform::Master>>,
    pub control: platform::Control,
    pub pid: i32,
    pub output: Mutex<VecDeque<u8>>,
    pub output_space: Condvar,
    pub status: Mutex<SessionStatus>,
    pub stop: AtomicBool,
    pub stop_reason: Mutex<Option<StopReason>>,
    pub last_activity: Mutex<Instant>,
    pub started: Instant,
    pub cancellation: CancellationToken,
    pub max_output_bytes: usize,
    pub max_total_input_bytes: u64,
    pub max_total_output_bytes: u64,
    pub input_used: AtomicU64,
    pub output_used: AtomicU64,
    pub write_lock: Mutex<()>,
    pub idle_timeout: Option<std::time::Duration>,
    pub total_timeout: Option<std::time::Duration>,
    pub reader: Mutex<Option<JoinHandle<()>>>,
}

#[allow(dead_code)]
impl SessionInner {
    pub(crate) fn request_stop(&self, reason: StopReason) {
        self.stop.store(true, Ordering::Release);
        let mut current = self.stop_reason.lock().unwrap_or_else(|e| e.into_inner());
        if current.is_none() {
            *current = Some(reason);
        }
    }

    pub(crate) fn take_stop_reason(&self) -> Option<StopReason> {
        self.stop_reason
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
    }

    pub(crate) fn mark_activity(&self) {
        *self.last_activity.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
    }

    pub(crate) fn expired(&self) -> Option<StopReason> {
        let now = Instant::now();
        if self
            .total_timeout
            .is_some_and(|timeout| now.duration_since(self.started) >= timeout)
        {
            return Some(StopReason::TimedOut { idle: false });
        }
        if self.idle_timeout.is_some_and(|timeout| {
            now.duration_since(*self.last_activity.lock().unwrap_or_else(|e| e.into_inner()))
                >= timeout
        }) {
            return Some(StopReason::TimedOut { idle: true });
        }
        None
    }

    pub(crate) fn append_output(&self, bytes: &[u8]) -> bool {
        let total_used = self.output_used.load(Ordering::Acquire);
        let total_remaining = self.max_total_output_bytes.saturating_sub(total_used);
        let mut output = self.output.lock().unwrap_or_else(|e| e.into_inner());
        let buffer_remaining = self.max_output_bytes.saturating_sub(output.len());
        let allowed = bytes
            .len()
            .min(total_remaining as usize)
            .min(buffer_remaining);
        output.extend(bytes[..allowed].iter().copied());
        self.output_used.fetch_add(allowed as u64, Ordering::AcqRel);
        self.output_space.notify_all();
        drop(output);
        if allowed > 0 {
            self.mark_activity();
        }
        allowed == bytes.len()
    }

    pub(crate) fn status(&self) -> SessionStatus {
        *self.status.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(crate) fn set_status(&self, status: SessionStatus) {
        *self.status.lock().unwrap_or_else(|e| e.into_inner()) = status;
        self.output_space.notify_all();
    }
}

struct HostInner {
    config: HostConfig,
    sessions: Mutex<HashMap<SessionId, Arc<SessionInner>>>,
    next_id: AtomicU64,
}

impl Drop for HostInner {
    fn drop(&mut self) {
        let sessions = self.sessions.get_mut().unwrap_or_else(|e| e.into_inner());
        for session in sessions.values() {
            session.request_stop(StopReason::Closed);
            platform::signal_terminate(session);
        }
    }
}

pub struct PtyHost {
    inner: Arc<HostInner>,
}

impl PtyHost {
    pub fn new(config: HostConfig) -> Result<Self, PtyError> {
        platform::ensure_supported()?;
        config.validate()?;
        Ok(Self {
            inner: Arc::new(HostInner {
                config,
                sessions: Mutex::new(HashMap::new()),
                next_id: AtomicU64::new(1),
            }),
        })
    }

    pub const fn is_supported() -> bool {
        // Android 的 bionic 自 API 23 起提供 forkpty，且 /system/bin/sh 一定存在，
        // 所以它和 Linux/macOS 走同一个 Unix 实现；iOS 仍然不支持（系统禁止
        // 应用 fork 子进程）。
        cfg!(any(all(unix, not(target_os = "ios")), windows))
    }

    pub fn open(&self, request: OpenRequest) -> Result<SessionId, PtyError> {
        request.command.validate()?;
        request.size.validate()?;
        if request
            .cancellation
            .as_ref()
            .is_some_and(CancellationToken::is_cancelled)
        {
            return Err(PtyError::Cancelled);
        }

        let mut sessions = self
            .inner
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        // 子进程退出后阅读线程会结束，但会话仍留在表里；不清理的话，跑满
        // max_sessions 个短命令后新的终端会永久报容量不足。
        sessions.retain(|_, session| {
            !(session.status().is_terminal()
                && session
                    .output
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .is_empty())
        });
        if sessions.len() >= self.inner.config.max_sessions {
            return Err(PtyError::CapacityExceeded);
        }
        let spawned = platform::spawn(&request.command, request.size)?;
        let pid = spawned.pid;
        let id = SessionId(self.inner.next_id.fetch_add(1, Ordering::Relaxed));
        let session = Arc::new(SessionInner {
            master: Mutex::new(Some(spawned.master)),
            control: spawned.control,
            pid,
            output: Mutex::new(VecDeque::new()),
            output_space: Condvar::new(),
            status: Mutex::new(SessionStatus::Running),
            stop: AtomicBool::new(false),
            stop_reason: Mutex::new(None),
            last_activity: Mutex::new(Instant::now()),
            started: Instant::now(),
            cancellation: request.cancellation.unwrap_or_default(),
            max_output_bytes: self.inner.config.max_output_bytes,
            max_total_input_bytes: self.inner.config.max_total_input_bytes,
            max_total_output_bytes: self.inner.config.max_total_output_bytes,
            input_used: AtomicU64::new(0),
            output_used: AtomicU64::new(0),
            write_lock: Mutex::new(()),
            idle_timeout: self.inner.config.idle_timeout,
            total_timeout: self.inner.config.total_timeout,
            reader: Mutex::new(None),
        });
        let reader_session = Arc::clone(&session);
        let reader = match std::thread::Builder::new()
            .name(format!("cet-pty-{id}"))
            .spawn(move || platform::reader_loop(reader_session))
        {
            Ok(reader) => reader,
            Err(error) => {
                platform::terminate_and_reap(&session);
                return Err(PtyError::Io(error));
            }
        };
        *session.reader.lock().unwrap_or_else(|e| e.into_inner()) = Some(reader);
        sessions.insert(id, session);
        Ok(id)
    }

    pub fn write(&self, id: SessionId, input: &[u8]) -> Result<usize, PtyError> {
        let session = self.session(id)?;
        if input.len() > self.inner.config.max_input_bytes {
            return Err(PtyError::InputTooLarge {
                max: self.inner.config.max_input_bytes,
                actual: input.len(),
            });
        }
        if input.is_empty() {
            return Ok(0);
        }
        self.ensure_running(&session)?;
        let _write_lock = session.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let used = session.input_used.load(Ordering::Acquire);
        if (input.len() as u64) > session.max_total_input_bytes.saturating_sub(used) {
            return Err(PtyError::InputLimitExceeded);
        }
        let mut master = session.master.lock().unwrap_or_else(|e| e.into_inner());
        let file = master
            .as_mut()
            .ok_or(PtyError::SessionClosed(session.status()))?;
        match std::io::Write::write(file, input) {
            Ok(bytes) => {
                session.input_used.fetch_add(bytes as u64, Ordering::AcqRel);
                if bytes > 0 {
                    session.mark_activity();
                }
                Ok(bytes)
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => Err(PtyError::WouldBlock),
            Err(error) if platform::is_closed_error(&error) => {
                Err(PtyError::SessionClosed(session.status()))
            }
            Err(error) => Err(PtyError::Io(error)),
        }
    }

    pub fn resize(&self, id: SessionId, size: TerminalSize) -> Result<(), PtyError> {
        size.validate()?;
        let session = self.session(id)?;
        self.ensure_running(&session)?;
        platform::resize(&session, size)?;
        session.mark_activity();
        Ok(())
    }

    pub fn read(&self, id: SessionId, max_bytes: usize) -> Result<ReadChunk, PtyError> {
        let session = self.session(id)?;
        if !(1..=self.inner.config.max_output_bytes).contains(&max_bytes) {
            return Err(PtyError::ReadTooLarge {
                max: self.inner.config.max_output_bytes,
                actual: max_bytes,
            });
        }
        let mut output = session.output.lock().unwrap_or_else(|e| e.into_inner());
        let amount = max_bytes.min(output.len());
        let data = output.drain(..amount).collect::<Vec<_>>();
        drop(output);
        if !data.is_empty() {
            session.mark_activity();
        }
        Ok(ReadChunk {
            data,
            status: session.status(),
        })
    }

    pub fn status(&self, id: SessionId) -> Result<SessionStatus, PtyError> {
        Ok(self.session(id)?.status())
    }

    pub fn close(&self, id: SessionId) -> Result<CloseInfo, PtyError> {
        let session = {
            let mut sessions = self
                .inner
                .sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            sessions.remove(&id).ok_or(PtyError::NotFound(id))?
        };
        session.request_stop(StopReason::Closed);
        platform::signal_terminate(&session);
        if let Some(reader) = session
            .reader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            // close() must return even if the reader is stuck on its child: wait briefly, then
            // stop the child and wait again. A reader that still has not finished is detached.
            if !wait_until_finished(&reader, std::time::Duration::from_secs(2)) {
                platform::terminate_and_reap(&session);
                wait_until_finished(&reader, std::time::Duration::from_secs(2));
            }
            if reader.is_finished() {
                let _ = reader.join();
            }
        }
        session.set_status(SessionStatus::Closed);
        *session.master.lock().unwrap_or_else(|e| e.into_inner()) = None;
        Ok(CloseInfo {
            status: SessionStatus::Closed,
        })
    }

    /// 只从会话表移除并发出停止信号，不等阅读线程结束。批量回收授权时使用：
    /// 一个卡住的子进程不能把所有 RPC 挡在运行时锁外。
    pub fn close_background(&self, id: SessionId) -> Result<(), PtyError> {
        let session = {
            let mut sessions = self
                .inner
                .sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            sessions.remove(&id).ok_or(PtyError::NotFound(id))?
        };
        session.request_stop(StopReason::Closed);
        platform::signal_terminate(&session);
        Ok(())
    }

    pub fn cancel(&self, id: SessionId) -> Result<(), PtyError> {
        let session = self.session(id)?;
        session.cancellation.cancel();
        session.request_stop(StopReason::Cancelled);
        platform::signal_terminate(&session);
        Ok(())
    }

    pub fn disconnect(&self, id: SessionId) -> Result<(), PtyError> {
        if self.inner.config.disconnect_policy == super::DisconnectPolicy::Close {
            self.close(id).map(|_| ())
        } else {
            let _ = self.session(id)?;
            Ok(())
        }
    }

    fn session(&self, id: SessionId) -> Result<Arc<SessionInner>, PtyError> {
        self.inner
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&id)
            .cloned()
            .ok_or(PtyError::NotFound(id))
    }

    fn ensure_running(&self, session: &SessionInner) -> Result<(), PtyError> {
        let status = session.status();
        if status.is_terminal() {
            Err(PtyError::SessionClosed(status))
        } else {
            Ok(())
        }
    }
}

/// Wait for a thread to finish without blocking indefinitely. Returns whether it finished.
fn wait_until_finished(thread: &std::thread::JoinHandle<()>, limit: std::time::Duration) -> bool {
    let deadline = std::time::Instant::now() + limit;
    while !thread.is_finished() {
        if std::time::Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    true
}
