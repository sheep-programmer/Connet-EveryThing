//! The host execs a dedicated, single-threaded helper before it spawns a payload.
//! A pipe held only by the host gives the helper a reliable crash/cancel signal.
use anyhow::{Context, Result, ensure};
use std::{
    io::{Read, Write},
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    os::unix::{fs::MetadataExt, process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Command, ExitStatus},
    time::{Duration, Instant},
};

fn pipe() -> Result<[OwnedFd; 2]> {
    let mut fds = [-1; 2];
    ensure!(
        unsafe { libc::pipe(fds.as_mut_ptr()) } == 0,
        "cannot create supervisor pipe"
    );
    let fds = unsafe { [OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])] };
    for fd in &fds {
        ensure!(
            unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) } == 0,
            "cannot protect supervisor descriptor"
        );
    }
    Ok(fds)
}

/// Do not search PATH or the current directory for a security-critical helper.
/// FFI deployment may place it beside the library or the application executable.
pub(super) fn helper_path() -> Result<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(path) = std::env::var_os("CET_NATIVE_HELPER") {
        let path = PathBuf::from(path);
        ensure!(path.is_absolute(), "CET_NATIVE_HELPER must be absolute");
        candidates.push(path);
    } else {
        let exe = std::env::current_exe()?;
        if let Some(parent) = exe.parent() {
            candidates.push(parent.join("cet-native-helper"));
            // Cargo test binaries live in target/<profile>/deps.
            if cfg!(debug_assertions) && parent.file_name().is_some_and(|s| s == "deps") {
                candidates.push(
                    parent
                        .parent()
                        .context("invalid test executable path")?
                        .join("cet-native-helper"),
                );
            }
        }
        let mut info = std::mem::MaybeUninit::<libc::Dl_info>::zeroed();
        if unsafe { libc::dladdr(helper_path as *const () as *const _, info.as_mut_ptr()) } != 0 {
            let info = unsafe { info.assume_init() };
            if !info.dli_fname.is_null() {
                let name = unsafe { std::ffi::CStr::from_ptr(info.dli_fname) };
                use std::os::unix::ffi::OsStrExt;
                if let Some(parent) =
                    Path::new(std::ffi::OsStr::from_bytes(name.to_bytes())).parent()
                {
                    candidates.push(parent.join("cet-native-helper"));
                }
            }
        }
    }
    for path in candidates {
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        ensure!(
            meta.is_file()
                && !meta.file_type().is_symlink()
                && meta.mode() & 0o022 == 0
                && meta.mode() & 0o111 != 0
                && (meta.uid() == unsafe { libc::geteuid() } || meta.uid() == 0),
            "native helper must be an owned executable without group/other write permission"
        );
        return Ok(path);
    }
    anyhow::bail!("cet-native-helper is missing; install it beside cetd or the FFI library")
}

pub(super) struct Supervisor {
    lifetime_read: Option<OwnedFd>,
    lifetime_write: Option<OwnedFd>,
    report_read: OwnedFd,
    report_write: Option<OwnedFd>,
    stop_deadline: Option<Instant>,
}

impl Supervisor {
    pub(super) fn new() -> Result<Self> {
        let [lifetime_read, lifetime_write] = pipe()?;
        let [report_read, report_write] = pipe()?;
        // Cancellation sends a byte as well as closing the pipe. An unrelated
        // exec racing pipe()+CLOEXEC must not keep cancellation waiting for EOF.
        // Never let a closed helper pipe deliver SIGPIPE to an embedding host.
        let fd = lifetime_write.as_raw_fd();
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        ensure!(
            flags >= 0
                && unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } == 0
                && unsafe { libc::fcntl(fd, libc::F_SETNOSIGPIPE, 1) } == 0,
            "cannot protect supervisor cancellation pipe"
        );
        Ok(Self {
            lifetime_read: Some(lifetime_read),
            lifetime_write: Some(lifetime_write),
            report_read,
            report_write: Some(report_write),
            stop_deadline: None,
        })
    }

    pub(super) fn configure(&self, command: &mut Command) -> Result<()> {
        // High-numbered copies avoid dup2 source/destination collisions. OwnedFd
        // values remain alive in Command until spawn has finished (or failed).
        let copy = |fd: &OwnedFd| -> Result<OwnedFd> {
            let raw = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 10) };
            ensure!(raw >= 0, "cannot duplicate supervisor descriptor");
            Ok(unsafe { OwnedFd::from_raw_fd(raw) })
        };
        let lifetime = copy(
            self.lifetime_read
                .as_ref()
                .context("supervisor already started")?,
        )?;
        let report = copy(
            self.report_write
                .as_ref()
                .context("supervisor already started")?,
        )?;
        unsafe {
            command.pre_exec(move || {
                if libc::dup2(lifetime.as_raw_fd(), 3) < 0 || libc::dup2(report.as_raw_fd(), 4) < 0
                {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        Ok(())
    }

    pub(super) fn payload_pid(&mut self) -> Result<libc::pid_t> {
        self.lifetime_read.take();
        self.report_write.take();
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut bytes = [0; 8];
        let mut used = 0;
        let mut report = std::fs::File::from(self.report_read.try_clone()?);
        while used < bytes.len() {
            ensure!(Instant::now() < deadline, "native helper startup timed out");
            let mut event = libc::pollfd {
                fd: report.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut event, 1, 50) };
            if ready < 0 {
                let error = std::io::Error::last_os_error();
                if error.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error.into());
            }
            if ready > 0 {
                let count = match report.read(&mut bytes[used..]) {
                    Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                    result => result.context("cannot read helper report")?,
                };
                ensure!(count > 0, "native helper exited before payload startup");
                used += count;
            }
        }
        ensure!(&bytes[..4] == b"CET1", "unsupported native helper protocol");
        let pid = i32::from_ne_bytes(bytes[4..].try_into()?);
        ensure!(pid > 1, "invalid native payload identity");
        Ok(pid)
    }

    pub(super) fn stop(&mut self) {
        if let Some(fd) = self.lifetime_write.take() {
            let _ = std::fs::File::from(fd).write_all(&[1]);
        }
    }

    /// Bounds teardown even if an incorrectly configured helper ignores the pipe.
    /// Child owns wait rights; never signal a raw PID after reaping it.
    pub(super) fn stop_and_wait(&mut self, child: &mut Child) -> Result<ExitStatus> {
        self.stop();
        let deadline = *self
            .stop_deadline
            .get_or_insert_with(|| Instant::now() + Duration::from_secs(2));
        let mut killed = false;
        loop {
            if let Some(status) = child.try_wait().context("cannot wait for native helper")? {
                return Ok(status);
            }
            let now = Instant::now();
            ensure!(
                now < deadline,
                "native helper did not exit after cancellation and SIGKILL"
            );
            if !killed && now + Duration::from_secs(1) >= deadline {
                child
                    .kill()
                    .context("cannot terminate unresponsive native helper")?;
                killed = true;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Supervisor {
    fn drop(&mut self) {
        self.stop();
    }
}
