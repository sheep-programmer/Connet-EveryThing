//! Entered only after a fresh exec, never inside the multithreaded FFI host.
use anyhow::{Context, Result, ensure};
use std::{
    io::Write,
    os::fd::{FromRawFd, OwnedFd},
    os::unix::process::{CommandExt, ExitStatusExt},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

struct Payload(Child);
impl Drop for Payload {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            // This helper owns wait rights. Until wait completes the payload PID
            // cannot be reused, even if it changes its session/process group.
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

fn prepare_process() -> Result<()> {
    let no_core = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    ensure!(
        unsafe { libc::setrlimit(libc::RLIMIT_CORE, &no_core) } == 0,
        "cannot disable core dumps"
    );
    // SIG_IGN survives exec. An FFI host ignoring SIGCHLD would otherwise cause
    // automatic child reaping and invalidate our PID ownership guarantee.
    let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
    action.sa_sigaction = libc::SIG_DFL;
    unsafe { libc::sigemptyset(&mut action.sa_mask) };
    ensure!(
        unsafe { libc::sigaction(libc::SIGCHLD, &action, std::ptr::null_mut()) } == 0,
        "cannot restore child wait ownership"
    );
    action.sa_sigaction = libc::SIG_IGN;
    ensure!(
        unsafe { libc::sigaction(libc::SIGPIPE, &action, std::ptr::null_mut()) } == 0,
        "cannot protect helper report writes"
    );
    let mut signals = unsafe { std::mem::zeroed() };
    unsafe {
        libc::sigemptyset(&mut signals);
        libc::sigaddset(&mut signals, libc::SIGCHLD);
        libc::sigaddset(&mut signals, libc::SIGPIPE);
    }
    ensure!(
        unsafe { libc::pthread_sigmask(libc::SIG_UNBLOCK, &signals, std::ptr::null_mut()) } == 0,
        "cannot unblock child exit notifications"
    );
    Ok(())
}

fn close_inherited_descriptors() -> Result<()> {
    // The freshly exec'd helper is single-threaded. Enumerate actual descriptors,
    // including inherited FDs above a lowered RLIMIT_NOFILE, before spawning.
    let needed = unsafe {
        libc::proc_pidinfo(
            libc::getpid(),
            libc::PROC_PIDLISTFDS,
            0,
            std::ptr::null_mut(),
            0,
        )
    };
    ensure!(
        (0..16 * 1024 * 1024).contains(&needed),
        "cannot enumerate helper descriptors"
    );
    let size = std::mem::size_of::<libc::proc_fdinfo>();
    let mut fds = vec![
        libc::proc_fdinfo {
            proc_fd: 0,
            proc_fdtype: 0
        };
        needed as usize / size + 16
    ];
    let capacity = (fds.len() * size) as i32;
    let read = unsafe {
        libc::proc_pidinfo(
            libc::getpid(),
            libc::PROC_PIDLISTFDS,
            0,
            fds.as_mut_ptr().cast(),
            capacity,
        )
    };
    ensure!(
        read > 0 && read < capacity && (read as usize).is_multiple_of(size),
        "cannot enumerate helper descriptors"
    );
    for fd in &fds[..read as usize / size] {
        if fd.proc_fd >= 5 {
            unsafe { libc::close(fd.proc_fd) };
        }
    }
    Ok(())
}

pub fn run() -> Result<i32> {
    prepare_process()?;
    let host = unsafe { libc::getppid() };
    ensure!(host > 1, "host already exited");
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    ensure!(!args.is_empty(), "internal invocation required");
    // 两种模式：
    //   --cet-supervise-v1 <timeout> <file_limit> <profile> <program> [args]
    //       限时任务：带 CPU 时间与单文件大小上限。
    //   --cet-engine-v1 <profile> <program> [args]
    //       长驻引擎：只做策略与生命周期管理，不设 CPU/文件上限（引擎要
    //       跨多次前向存活，并且会写 KV 外存）。
    let engine_mode = args[0] == "--cet-engine-v1";
    let (timeout, file_size) = if engine_mode {
        ensure!(
            args.len() >= 3,
            "engine invocation requires a profile and a program"
        );
        (None, None)
    } else {
        ensure!(
            args.len() >= 5 && args[0] == "--cet-supervise-v1",
            "internal invocation required"
        );
        let timeout: u64 = args[1].to_str().context("invalid timeout")?.parse()?;
        let file_size: u64 = args[2].to_str().context("invalid file limit")?.parse()?;
        ensure!(
            (1..=300).contains(&timeout) && (1..=64 * 1024 * 1024).contains(&file_size),
            "invalid supervisor limits"
        );
        (Some(timeout), Some(file_size))
    };
    let profile_at = if engine_mode { 1 } else { 3 };
    let program_at = if engine_mode { 2 } else { 4 };
    for (fd, direction) in [(3, libc::O_RDONLY), (4, libc::O_WRONLY)] {
        let mut stat = std::mem::MaybeUninit::<libc::stat>::zeroed();
        ensure!(
            unsafe { libc::fstat(fd, stat.as_mut_ptr()) } == 0,
            "missing supervisor pipe"
        );
        ensure!(
            unsafe { stat.assume_init() }.st_mode & libc::S_IFMT == libc::S_IFIFO,
            "supervisor requires pipes"
        );
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        ensure!(
            flags >= 0 && flags & libc::O_ACCMODE == direction,
            "invalid supervisor pipe direction"
        );
        ensure!(
            unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } == 0,
            "cannot protect supervisor pipe"
        );
    }
    let _lifetime = unsafe { OwnedFd::from_raw_fd(3) };
    let mut report = unsafe { std::fs::File::from_raw_fd(4) };
    close_inherited_descriptors()?;
    let mut event = libc::pollfd {
        fd: 3,
        events: libc::POLLIN,
        revents: 0,
    };
    ensure!(
        unsafe { libc::getppid() } == host && unsafe { libc::poll(&mut event, 1, 0) } == 0,
        "host already closed"
    );
    let mut command = Command::new("/usr/bin/sandbox-exec");
    command
        .arg("-p")
        .arg(&args[profile_at])
        .args(&args[program_at..])
        .stdin(Stdio::null())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());
    unsafe {
        command.pre_exec(move || {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = libc::SIG_DFL;
            libc::sigemptyset(&mut action.sa_mask);
            if libc::sigaction(libc::SIGPIPE, &action, std::ptr::null_mut()) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            let mut signals = std::mem::zeroed();
            libc::sigemptyset(&mut signals);
            libc::sigaddset(&mut signals, libc::SIGPIPE);
            if libc::pthread_sigmask(libc::SIG_UNBLOCK, &signals, std::ptr::null_mut()) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            let mut limits = vec![(libc::RLIMIT_NOFILE, if engine_mode { 4096 } else { 64 })];
            if let (Some(timeout), Some(file_size)) = (timeout, file_size) {
                limits.push((libc::RLIMIT_CPU, timeout));
                limits.push((libc::RLIMIT_FSIZE, file_size));
            }
            for (resource, value) in limits {
                let limit = libc::rlimit {
                    rlim_cur: value,
                    rlim_max: value,
                };
                if libc::setrlimit(resource, &limit) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
    let started = Instant::now();
    let mut payload = Payload(command.spawn().context("cannot spawn native payload")?);
    report.write_all(b"CET1")?;
    report.write_all(&(payload.0.id() as i32).to_ne_bytes())?;
    drop(report);
    loop {
        if let Some(status) = payload.0.try_wait()? {
            return Ok(status
                .code()
                .unwrap_or_else(|| 128 + status.signal().unwrap_or(0)));
        }
        if let Some(timeout) = timeout {
            ensure!(
                started.elapsed() < Duration::from_secs(timeout + 2),
                "native wall time exceeded"
            );
        }
        // Parent identity is stable until reparenting. This also detects a host
        // crash when some unrelated process accidentally inherited a pipe writer.
        ensure!(unsafe { libc::getppid() } == host, "host exited");
        let ready = unsafe { libc::poll(&mut event, 1, 20) };
        if ready < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error.into());
        }
        ensure!(ready == 0, "host closed or cancelled");
    }
}
