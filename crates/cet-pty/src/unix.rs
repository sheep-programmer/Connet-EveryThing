use super::{
    CommandSpec, PtyError, SessionInner, SessionStatus, SpawnedPty, StopReason, TerminalSize,
};
use std::ffi::CString;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// The child's whole environment. It is built from the host *account* (passwd),
/// never from the caller's request and never from this process's environment, so
/// tokens, credentials and anything a remote caller chose cannot leak in. Without
/// HOME, PATH and a UTF-8 locale an interactive shell is close to unusable
/// (no `~`, no tools, mangled non-ASCII text), which is why they are provided.
pub(super) fn terminal_environment() -> Vec<CString> {
    let mut vars: Vec<(&str, Vec<u8>)> = vec![
        ("TERM", b"xterm-256color".to_vec()),
        ("COLORTERM", b"truecolor".to_vec()),
        (
            "LANG",
            if cfg!(target_os = "macos") {
                b"en_US.UTF-8".to_vec()
            } else {
                b"C.UTF-8".to_vec()
            },
        ),
        (
            "PATH",
            if cfg!(target_os = "macos") {
                b"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin".to_vec()
            } else {
                b"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin".to_vec()
            },
        ),
    ];
    if let Some(account) = account() {
        if account.home.first() == Some(&b'/') {
            vars.push(("HOME", account.home));
        }
        if !account.name.is_empty() {
            vars.push(("USER", account.name.clone()));
            vars.push(("LOGNAME", account.name));
        }
        if account.shell.first() == Some(&b'/') {
            vars.push(("SHELL", account.shell));
        }
    }
    vars.into_iter()
        .filter_map(|(key, value)| {
            let mut entry = key.as_bytes().to_vec();
            entry.push(b'=');
            entry.extend(value);
            CString::new(entry).ok()
        })
        .collect()
}

struct Account {
    name: Vec<u8>,
    home: Vec<u8>,
    shell: Vec<u8>,
}

/// The effective user's passwd entry. Called before `fork`: `getpwuid_r` is not
/// async-signal-safe, so it must never run in the child.
fn account() -> Option<Account> {
    let mut entry: libc::passwd = unsafe { std::mem::zeroed() };
    let mut buffer = vec![0u8; 16 * 1024];
    let mut found: *mut libc::passwd = std::ptr::null_mut();
    let status = unsafe {
        libc::getpwuid_r(
            libc::geteuid(),
            &mut entry,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            &mut found,
        )
    };
    if status != 0 || found.is_null() {
        return None;
    }
    let text = |pointer: *const libc::c_char| -> Vec<u8> {
        if pointer.is_null() {
            return Vec::new();
        }
        let bytes = unsafe { std::ffi::CStr::from_ptr(pointer) }.to_bytes();
        // A passwd field longer than a path is corrupt, not something to pass on.
        if bytes.len() > 4096 {
            Vec::new()
        } else {
            bytes.to_vec()
        }
    };
    Some(Account {
        name: text(entry.pw_name),
        home: text(entry.pw_dir),
        shell: text(entry.pw_shell),
    })
}

/// Unix keeps the PTY master as a plain file descriptor and stops the process by pid.
pub(super) type Master = std::fs::File;
pub(super) type Control = ();

pub(super) fn ensure_supported() -> Result<(), PtyError> {
    Ok(())
}

/// Protect both the startup pipe and the PTY master until marked close-on-exec.
static SPAWN_GATE: std::sync::Mutex<()> = std::sync::Mutex::new(());

// Profilers and signal handlers in the embedding runtime can interrupt poll.
// Keep one deadline across interruptions so signals cannot extend startup.
fn wait_for_exec(
    timeout: Duration,
    mut poll: impl FnMut(i32) -> io::Result<bool>,
) -> io::Result<()> {
    let deadline = Instant::now() + timeout;
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        match poll(remaining.as_millis().clamp(1, i32::MAX as u128) as i32) {
            Ok(true) => return Ok(()),
            Ok(false) => break,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::TimedOut,
        "child exec timed out",
    ))
}

pub(super) fn spawn(command: &CommandSpec, size: TerminalSize) -> Result<SpawnedPty, PtyError> {
    let program = CString::new(command.program.as_os_str().as_bytes())
        .map_err(|_| PtyError::InvalidCommand("program contains NUL"))?;
    let args = command
        .args
        .iter()
        .map(|arg| {
            CString::new(arg.as_bytes()).map_err(|_| PtyError::InvalidCommand("argv contains NUL"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let cwd = command
        .cwd
        .as_ref()
        .map(|cwd| CString::new(cwd.as_os_str().as_bytes()))
        .transpose()
        .map_err(|_| PtyError::InvalidCommand("cwd contains NUL"))?;
    let mut argv = Vec::with_capacity(args.len() + 2);
    argv.push(program.as_ptr());
    argv.extend(args.iter().map(|arg| arg.as_ptr()));
    argv.push(std::ptr::null());
    let env = terminal_environment();
    let mut envp = env.iter().map(|value| value.as_ptr()).collect::<Vec<_>>();
    envp.push(std::ptr::null());
    let mut winsize = libc::winsize {
        ws_row: size.rows,
        ws_col: size.cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let _spawning = SPAWN_GATE.lock().unwrap_or_else(|e| e.into_inner());
    // A GUI host or build runner may itself have inherited non-CLOEXEC files.
    // List them before fork, without allocating or traversing directories in
    // the child. Linux normally marks the full range atomically instead.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let host_fds = {
        let dir = if cfg!(target_os = "linux") {
            "/proc/self/fd"
        } else {
            "/dev/fd"
        };
        let mut fds = Vec::new();
        for entry in std::fs::read_dir(dir).map_err(PtyError::Io)? {
            let name = entry.map_err(PtyError::Io)?.file_name();
            if let Some(fd) = name.to_str().and_then(|n| n.parse::<i32>().ok())
                && fd > libc::STDERR_FILENO
            {
                fds.push(fd);
            }
        }
        fds
    };
    // exec 状态管道：子进程写、父进程读。两端都在 fork 前创建，fork 后各自关掉
    // 不需要的一端；exec 成功会让写端自动关闭（CLOEXEC），父进程读到 EOF。
    let mut exec_error_pipe = [0i32; 2];
    // macOS 没有 pipe2；用 pipe + fcntl 给写端加 CLOEXEC（exec 成功时自动关闭，
    // 父进程因此读到 EOF 就知道 exec 成功了）。
    if unsafe { libc::pipe(exec_error_pipe.as_mut_ptr()) } != 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    for fd in exec_error_pipe {
        unsafe {
            let flags = libc::fcntl(fd, libc::F_GETFD);
            if flags < 0 || libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) < 0 {
                libc::close(exec_error_pipe[0]);
                libc::close(exec_error_pipe[1]);
                return Err(PtyError::Io(io::Error::last_os_error()));
            }
        }
    }
    let (exec_error_read, exec_error_write) = (exec_error_pipe[0], exec_error_pipe[1]);
    let mut master = -1;
    let pid = unsafe {
        libc::forkpty(
            &mut master,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            // Pointer type differs between libc targets (*mut on macOS, *const on Linux).
            std::ptr::addr_of_mut!(winsize),
        )
    };
    if pid < 0 {
        let error = io::Error::last_os_error();
        unsafe {
            libc::close(exec_error_read);
            libc::close(exec_error_write);
        }
        return Err(PtyError::Io(error));
    }
    if pid == 0 {
        // 子进程：exec 失败时通过管道把 errno 报给父进程，让 `open` 直接失败，
        // 而不是返回一个「会话存在但里面什么都没跑」的句柄。
        let report = |code: i32| -> ! {
            unsafe {
                let bytes = code.to_ne_bytes();
                while libc::write(exec_error_write, bytes.as_ptr().cast(), bytes.len()) < 0
                    && io::Error::last_os_error().raw_os_error() == Some(libc::EINTR)
                {
                }
                libc::_exit(127);
            }
        };
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            #[cfg(target_os = "linux")]
            let marked = unsafe {
                libc::syscall(
                    libc::SYS_close_range,
                    3u32,
                    u32::MAX,
                    libc::CLOSE_RANGE_CLOEXEC,
                ) == 0
            };
            #[cfg(target_os = "macos")]
            let marked = false;
            if !marked {
                for &fd in &host_fds {
                    if fd != exec_error_write {
                        unsafe { libc::close(fd) };
                    }
                }
            }
        }
        if let Some(cwd) = cwd.as_ref()
            && unsafe { libc::chdir(cwd.as_ptr()) } != 0
        {
            report(io::Error::last_os_error().raw_os_error().unwrap_or(0));
        }
        unsafe {
            // Reset inherited SIGPIPE behavior before entering an interactive process.
            libc::signal(libc::SIGPIPE, libc::SIG_DFL);
            libc::execve(program.as_ptr(), argv.as_ptr(), envp.as_ptr());
            report(io::Error::last_os_error().raw_os_error().unwrap_or(0));
        }
    }
    // EOF means exec closed the write end. A failed exec writes one atomic
    // errno record. Never hand out a live session after a broken handshake.
    unsafe { libc::close(exec_error_write) };
    let owned = unsafe { OwnedFd::from_raw_fd(master) };
    let mut pipe = unsafe { std::fs::File::from_raw_fd(exec_error_read) };
    let mut handshake = || -> Result<(), PtyError> {
        use std::io::Read;
        wait_for_exec(Duration::from_secs(5), |timeout| {
            let mut event = libc::pollfd {
                fd: pipe.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut event, 1, timeout) };
            if ready < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(ready > 0)
        })
        .map_err(PtyError::Io)?;
        let mut bytes = [0u8; 4];
        let count = loop {
            match pipe.read(&mut bytes) {
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                result => break result.map_err(PtyError::Io)?,
            }
        };
        if count == 0 {
            return set_nonblocking(&owned);
        }
        if count != bytes.len() {
            return Err(PtyError::Io(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "incomplete exec status",
            )));
        }
        Err(PtyError::SpawnFailed {
            program: command.program.to_string_lossy().into_owned(),
            reason: spawn_reason(i32::from_ne_bytes(bytes)),
        })
    };
    if let Err(error) = handshake() {
        unsafe { libc::kill(pid, libc::SIGKILL) };
        let _ = wait_for_child(pid);
        return Err(error);
    }
    Ok(SpawnedPty {
        master: owned.into(),
        control: (),
        pid,
    })
}

/// 把 exec 失败的 errno 翻成用户能看懂的原因。
fn spawn_reason(errno: i32) -> String {
    match errno {
        libc::ENOENT => "程序不存在".into(),
        libc::EACCES => "没有执行权限".into(),
        libc::ENOTDIR => "路径中有不是目录的部分".into(),
        libc::ENOEXEC => "不是可执行文件".into(),
        libc::ENOMEM => "内存不足".into(),
        libc::ELOOP => "符号链接层级过深".into(),
        libc::ETXTBSY => "文件正被写入".into(),
        other => io::Error::from_raw_os_error(other).to_string(),
    }
}

fn set_nonblocking(fd: &OwnedFd) -> Result<(), PtyError> {
    let raw = fd.as_raw_fd();
    let flags = unsafe { libc::fcntl(raw, libc::F_GETFL) };
    if flags < 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    if unsafe { libc::fcntl(raw, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    if unsafe { libc::fcntl(raw, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    Ok(())
}

pub(super) fn resize(session: &SessionInner, size: TerminalSize) -> Result<(), PtyError> {
    let master = session.master.lock().unwrap_or_else(|e| e.into_inner());
    let file = master
        .as_ref()
        .ok_or(PtyError::SessionClosed(session.status()))?;
    let winsize = libc::winsize {
        ws_row: size.rows,
        ws_col: size.cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let result = unsafe { libc::ioctl(file.as_raw_fd(), libc::TIOCSWINSZ, &winsize) };
    if result < 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    Ok(())
}

pub(super) fn is_closed_error(error: &io::Error) -> bool {
    matches!(error.raw_os_error(), Some(libc::EIO | libc::EBADF))
}

pub(super) fn reader_loop(session: Arc<SessionInner>) {
    let fd = match session
        .master
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .map(AsRawFd::as_raw_fd)
    {
        Some(fd) => fd,
        None => return,
    };
    let mut buffer = [0u8; 8192];
    loop {
        if session.cancellation.is_cancelled() {
            session.request_stop(StopReason::Cancelled);
        }
        if let Some(reason) = session.expired() {
            session.request_stop(reason);
        }
        if session.stop.load(std::sync::atomic::Ordering::Acquire) {
            terminate_and_reap_pid(session.pid);
            let status = match session.take_stop_reason() {
                Some(StopReason::Closed) => SessionStatus::Closed,
                Some(StopReason::Cancelled) => SessionStatus::Cancelled,
                Some(StopReason::TimedOut { idle }) => SessionStatus::TimedOut { idle },
                Some(StopReason::OutputLimitExceeded) => SessionStatus::OutputLimitExceeded,
                None => SessionStatus::Closed,
            };
            session.set_status(status);
            return;
        }

        let mut pollfd = libc::pollfd {
            fd,
            events: libc::POLLIN | libc::POLLHUP | libc::POLLERR,
            revents: 0,
        };
        let polled = unsafe { libc::poll(&mut pollfd, 1, 100) };
        if polled < 0 {
            if io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            session.set_status(SessionStatus::IoError);
            terminate_and_reap_pid(session.pid);
            return;
        }
        if polled == 0 || pollfd.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) == 0 {
            continue;
        }
        let result = {
            let mut master = session.master.lock().unwrap_or_else(|e| e.into_inner());
            match master.as_mut() {
                Some(file) => std::io::Read::read(file, &mut buffer),
                None => return,
            }
        };
        match result {
            Ok(0) => finish_after_eof(&session),
            Ok(bytes) => {
                if !session.append_output(&buffer[..bytes]) {
                    session.request_stop(StopReason::OutputLimitExceeded);
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {}
            Err(error) if error.raw_os_error() == Some(libc::EIO) => finish_after_eof(&session),
            Err(_) => {
                session.set_status(SessionStatus::IoError);
                terminate_and_reap_pid(session.pid);
                return;
            }
        }
        if session.status().is_terminal() {
            return;
        }
    }
}

fn finish_after_eof(session: &SessionInner) {
    // The terminal is gone. Give the child a moment to exit on its own, then stop it. A blocking
    // wait here would stall the reader thread, and with it close(), for as long as the child lives.
    let deadline = Instant::now() + Duration::from_millis(500);
    loop {
        let mut status = 0;
        let result = unsafe { libc::waitpid(session.pid, &mut status, libc::WNOHANG) };
        if result == session.pid {
            session.set_status(status_of(status));
            return;
        }
        if result < 0 {
            session.set_status(SessionStatus::IoError);
            return;
        }
        if Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    terminate_and_reap_pid(session.pid);
    session.set_status(SessionStatus::Exited {
        code: None,
        signal: Some(libc::SIGKILL),
    });
}

pub(super) fn signal_terminate(session: &SessionInner) {
    signal_terminate_pid(session.pid);
}

pub(super) fn terminate_and_reap(session: &SessionInner) {
    terminate_and_reap_pid(session.pid);
}

fn signal_terminate_pid(pid: i32) {
    if pid > 0 {
        unsafe {
            libc::kill(-pid, libc::SIGHUP);
            libc::kill(pid, libc::SIGTERM);
        }
    }
}

fn terminate_and_reap_pid(pid: i32) {
    if pid <= 0 {
        return;
    }
    signal_terminate_pid(pid);
    let deadline = Instant::now() + Duration::from_millis(200);
    loop {
        match waitpid_nohang(pid) {
            Some(_) => return,
            None if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            None => break,
        }
    }
    unsafe {
        libc::kill(-pid, libc::SIGKILL);
        libc::kill(pid, libc::SIGKILL);
    }
    let _ = wait_for_child(pid);
}

fn waitpid_nohang(pid: i32) -> Option<i32> {
    let mut status = 0;
    loop {
        let result = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
        if result < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        return (result != 0).then_some(status);
    }
}

fn wait_for_child(pid: i32) -> SessionStatus {
    let mut status = 0;
    loop {
        let result = unsafe { libc::waitpid(pid, &mut status, 0) };
        if result == pid {
            break;
        }
        if result < 0 && io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        return SessionStatus::IoError;
    }
    status_of(status)
}

fn status_of(status: i32) -> SessionStatus {
    if libc::WIFEXITED(status) {
        SessionStatus::Exited {
            code: Some(libc::WEXITSTATUS(status)),
            signal: None,
        }
    } else if libc::WIFSIGNALED(status) {
        SessionStatus::Exited {
            code: None,
            signal: Some(libc::WTERMSIG(status)),
        }
    } else {
        SessionStatus::IoError
    }
}

#[cfg(test)]
mod startup_tests {
    use super::*;

    #[test]
    fn exec_wait_retries_only_signals() {
        let mut calls = 0;
        wait_for_exec(Duration::from_secs(5), |ms| {
            assert!((1..=5000).contains(&ms));
            calls += 1;
            if calls == 1 {
                return Err(io::Error::from_raw_os_error(libc::EINTR));
            }
            Ok(true)
        })
        .unwrap();
        assert_eq!(calls, 2);
        let err = wait_for_exec(Duration::from_secs(5), |_| {
            Err(io::ErrorKind::BrokenPipe.into())
        })
        .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::BrokenPipe);
    }

    #[test]
    fn exec_wait_stops_at_original_deadline_after_interruption() {
        let mut calls = 0;
        let err = wait_for_exec(Duration::from_millis(10), |_| {
            calls += 1;
            assert_eq!(calls, 1);
            std::thread::sleep(Duration::from_millis(15));
            Err(io::ErrorKind::Interrupted.into())
        })
        .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::TimedOut);
    }
}
