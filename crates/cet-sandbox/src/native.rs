//! Native jobs have a separate, fail-closed OS boundary. No fallback to an
//! unsandboxed process is permitted, including when a driver stops working.
use anyhow::{Result, ensure};
use cet_api::{IsolationTier, NativeJobSpec, NetPolicy};
use serde::Serialize;
use std::{path::Path, sync::OnceLock};
#[cfg(target_os = "macos")]
mod macos_guard;

#[cfg(any(target_os = "macos", target_os = "linux", test))]
pub const OUTPUT_LIMIT: usize = 64 * 1024;

#[derive(Debug, Clone, Serialize)]
pub struct NativeSupport {
    pub available: bool,
    pub backend: String,
    pub reason: String,
    pub limitations: Vec<String>,
}

#[derive(Debug, Serialize)]
pub struct NativeOutput {
    pub exit_code: Option<i32>,
    pub success: bool,
    pub stdout: String,
    pub stderr: String,
    pub termination: Option<String>,
    pub elapsed_ms: u64,
    pub peak_rss_bytes: u64,
    /// Total CPU time consumed by the payload tree, in CPU-milliseconds.
    pub cpu_ms: u64,
}

/// One live measurement of a running native job. Only values the platform can
/// actually read are reported; nothing is estimated.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NativeProgress {
    /// Wall-clock time since the job started.
    pub elapsed_ms: u64,
    /// Resident memory of the payload process tree. `None` while the process is
    /// between exec and its first readable task info, or already gone.
    pub rss_bytes: Option<u64>,
    /// Total CPU time consumed so far, in CPU-milliseconds.
    pub cpu_ms: u64,
}

pub fn validate_native(spec: &NativeJobSpec) -> Result<()> {
    let program = Path::new(&spec.program);
    #[cfg(not(target_os = "windows"))]
    ensure!(
        spec.program.len() <= 1024
            && !spec.program.contains('\0')
            && program.is_absolute()
            && program.components().all(|p| matches!(
                p,
                std::path::Component::RootDir | std::path::Component::Normal(_)
            ))
            && matches!(
                program.parent().and_then(Path::to_str),
                Some("/bin" | "/usr/bin")
            ),
        "program must name an executable directly in /bin or /usr/bin"
    );
    #[cfg(target_os = "windows")]
    ensure!(
        spec.program.len() <= 1024
            && !spec.program.contains('\0')
            && program.is_absolute()
            && program.components().all(|p| matches!(
                p,
                std::path::Component::Prefix(_)
                    | std::path::Component::RootDir
                    | std::path::Component::Normal(_)
            ))
            && program
                .extension()
                .is_some_and(|extension| extension.eq_ignore_ascii_case("exe")),
        "program must name an absolute .exe without parent components"
    );
    ensure!(
        (1..=300).contains(&spec.timeout_s),
        "timeout must be 1..300 seconds"
    );
    ensure!(
        (64..=1024).contains(&spec.memory_mb),
        "memory must be 64..1024 MiB"
    );
    ensure!(
        spec.network == NetPolicy::None,
        "native jobs currently require network=none"
    );
    ensure!(spec.args.len() <= 128, "too many arguments");
    ensure!(
        spec.args
            .iter()
            .all(|s| s.len() <= 8192 && !s.contains('\0'))
            && spec.args.iter().map(String::len).sum::<usize>() <= 32768,
        "arguments exceed limits"
    );
    ensure!(spec.env.len() <= 32, "too many environment variables");
    for (key, value) in &spec.env {
        ensure!(
            key.len() <= 80
                && key
                    .bytes()
                    .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
                && (key.starts_with("CET_") || matches!(key.as_str(), "LANG" | "LC_ALL" | "TZ")),
            "environment keys must be CET_*, LANG, LC_ALL or TZ"
        );
        ensure!(
            value.len() <= 1024 && !value.contains('\0'),
            "invalid environment value"
        );
    }
    Ok(())
}

/// macOS 引擎沙箱的生命周期管理。引擎是长驻进程，不能沿用限时任务的
/// 监督模式（CPU 上限会在运行中途杀掉它），所以这里只保留「随宿主退出」
/// 的管道监督与清理。
#[cfg(target_os = "macos")]
pub(crate) fn helper_path() -> Result<std::path::PathBuf> {
    macos_guard::helper_path()
}

#[cfg(target_os = "macos")]
pub struct EngineGuard {
    supervisor: macos_guard::Supervisor,
    armed: bool,
}

#[cfg(target_os = "macos")]
impl EngineGuard {
    pub fn configure(command: &mut std::process::Command) -> Result<Self> {
        let supervisor = macos_guard::Supervisor::new()?;
        supervisor.configure(command)?;
        Ok(Self {
            supervisor,
            armed: false,
        })
    }

    /// 读取辅助进程报告的 payload pid；之后监督才真正生效。
    pub fn payload_pid(&mut self) -> Result<i32> {
        let pid = self.supervisor.payload_pid()?;
        self.armed = true;
        Ok(pid)
    }

    pub fn stop_and_wait(
        &mut self,
        child: &mut std::process::Child,
    ) -> Result<std::process::ExitStatus> {
        let status = self.supervisor.stop_and_wait(child)?;
        self.armed = false;
        Ok(status)
    }
}

#[cfg(target_os = "macos")]
impl Drop for EngineGuard {
    fn drop(&mut self) {
        if self.armed {
            self.supervisor.stop();
        }
    }
}

pub fn isolation_tiers() -> Vec<IsolationTier> {
    let mut tiers = vec![IsolationTier::T0, IsolationTier::T1];
    if native_support().available {
        tiers.push(IsolationTier::T2);
    }
    tiers
}

/// The startup probe executes in the same boundary as actual work. Executable
/// presence alone does not mean that namespaces/Seatbelt are permitted.
pub fn native_support() -> &'static NativeSupport {
    static SUPPORT: OnceLock<NativeSupport> = OnceLock::new();
    SUPPORT.get_or_init(|| {
        let backend = if cfg!(target_os = "macos") {
            "macos-seatbelt"
        } else if cfg!(target_os = "linux") {
            "linux-bubblewrap"
        } else {
            "unavailable"
        };
        let probe = || -> Result<()> {
            let dir = tempfile::tempdir()?;
            // Not every distribution merges /bin into /usr/bin (Alpine does not).
            let program = ["/usr/bin/true", "/bin/true"]
                .into_iter()
                .find(|p| Path::new(p).is_file())
                .ok_or_else(|| {
                    anyhow::anyhow!("no /usr/bin/true or /bin/true to probe the sandbox with")
                })?;
            let spec = NativeJobSpec {
                program: program.into(),
                args: vec![],
                env: Default::default(),
                timeout_s: 3,
                memory_mb: 128,
                network: NetPolicy::None,
            };
            let result = platform_execute(&spec, dir.path(), 1024 * 1024, |_| None)?;
            ensure!(
                result.success,
                "sandbox probe failed: {} {:?}",
                result.stderr,
                result.termination
            );
            Ok(())
        };
        let result = probe();
        NativeSupport {
            available: result.is_ok(),
            backend: backend.into(),
            reason: match result {
                Ok(()) => "isolated executable probe passed".into(),
                Err(e) => e.to_string(),
            },
            limitations: vec![
                "Single process: no subprocess workloads; Linux also denies thread creation".into(),
                "No network, GPU, host credentials or arbitrary host mounts".into(),
                "Storage total and RSS monitored; not a filesystem/cgroup hard quota".into(),
                "macOS Seatbelt is deprecated; not a VM or App Store execution backend".into(),
                #[cfg(target_os = "windows")]
                "Windows T2 is not implemented: a Job Object only limits resources and gives no filesystem or network isolation, so it stays unavailable until the restricted-token driver in docs/05 exists".into(),
            ],
        }
    })
}

pub fn execute_native(
    spec: &NativeJobSpec,
    root: &Path,
    max_file_bytes: u64,
    stop: impl FnMut(&NativeProgress) -> Option<String>,
) -> Result<NativeOutput> {
    validate_native(spec)?;
    ensure!(
        native_support().available,
        "native sandbox unavailable: {}",
        native_support().reason
    );
    platform_execute(spec, root, max_file_bytes, stop)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn platform_execute(
    _: &NativeJobSpec,
    _: &Path,
    _: u64,
    _: impl FnMut(&NativeProgress) -> Option<String>,
) -> Result<NativeOutput> {
    anyhow::bail!(
        "T2 driver is unavailable on this platform (Windows has no isolating driver yet); use a T1 WASM Pod"
    )
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn platform_execute(
    spec: &NativeJobSpec,
    root: &Path,
    max_file_bytes: u64,
    mut stop: impl FnMut(&NativeProgress) -> Option<String>,
) -> Result<NativeOutput> {
    use anyhow::Context;
    #[cfg(target_os = "linux")]
    use std::os::unix::process::ExitStatusExt;
    use std::{
        fs,
        io::Read,
        os::fd::AsRawFd,
        os::unix::process::CommandExt,
        process::{Command, Stdio},
        time::{Duration, Instant},
    };

    ensure!(max_file_bytes > 0, "no remaining storage budget");
    ensure!(
        !fs::symlink_metadata(root)?.file_type().is_symlink(),
        "Pod root cannot be a symlink"
    );
    let root = fs::canonicalize(root)?;
    ensure!(root.is_dir(), "Pod root is not a directory");

    #[cfg(target_os = "macos")]
    let mut command = {
        // Quoting is for the SBPL parser, never a shell. Avoid Unicode/control
        // ambiguity in profile strings; normal spaces and Unicode paths work.
        let path = root.to_str().context("Pod path must be UTF-8")?;
        ensure!(
            !path.chars().any(char::is_control),
            "control character in Pod path"
        );
        let quoted = path.replace('\\', "\\\\").replace('"', "\\\"");
        let profile = format!(
            r#"(version 1)
(deny default)
(allow process-exec)
(allow sysctl-read)
(allow file-read-metadata)
(allow file-read* (subpath "/System") (subpath "/usr/lib") (subpath "/usr/bin") (subpath "/bin") (subpath "/private/var/db/dyld") (subpath "{quoted}") (literal "/") (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random"))
(allow file-write* (subpath "{quoted}") (literal "/dev/null"))
"#
        );
        let mut command = Command::new(macos_guard::helper_path()?);
        command
            .arg("--cet-supervise-v1")
            .arg(spec.timeout_s.to_string())
            .arg(max_file_bytes.min(64 * 1024 * 1024).to_string())
            .args([&profile, &spec.program])
            .args(&spec.args)
            .current_dir(&root);
        command
    };
    #[cfg(target_os = "linux")]
    let filter = linux_filter()?;
    #[cfg(target_os = "linux")]
    let mut command = {
        let driver = ["/usr/bin/bwrap", "/bin/bwrap"]
            .iter()
            .find(|p| Path::new(p).is_file())
            .context("bubblewrap is not installed")?;
        let mut command = Command::new(driver);
        command.args([
            "--unshare-all",
            // --unshare-all only *tries* a user namespace; --disable-userns refuses
            // to run unless it is requested explicitly.
            "--unshare-user",
            "--die-with-parent",
            "--new-session",
            "--disable-userns",
            "--cap-drop",
            "ALL",
        ]);
        for path in [
            "/usr/bin",
            "/usr/lib",
            "/usr/lib64",
            "/bin",
            "/lib",
            "/lib64",
        ] {
            if Path::new(path).exists() {
                command.args(["--ro-bind", path, path]);
            }
        }
        command
            .args(["--proc", "/proc", "--dev", "/dev", "--bind"])
            .arg(&root)
            .args([
                "/workspace",
                "--chdir",
                "/workspace",
                "--seccomp",
                "3",
                "--",
                &spec.program,
            ])
            .args(&spec.args);
        command
    };
    let work_home = if cfg!(target_os = "linux") {
        Path::new("/workspace")
    } else {
        &root
    };
    command
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", work_home)
        .env("TMPDIR", work_home)
        .env("LANG", "C")
        .envs(&spec.env)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(target_os = "linux")]
    let cpu = spec.timeout_s;
    #[cfg(target_os = "macos")]
    let supervisor = macos_guard::Supervisor::new()?;
    #[cfg(target_os = "macos")]
    supervisor.configure(&mut command)?;
    #[cfg(target_os = "linux")]
    let file_size = max_file_bytes.min(64 * 1024 * 1024);
    #[cfg(target_os = "linux")]
    let memory = u64::from(spec.memory_mb) * 1024 * 1024;
    #[cfg(target_os = "linux")]
    let filter_fd = filter.as_raw_fd();
    // Only async-signal-safe syscalls after fork. Limits cannot be raised by
    // the workload. Never inherit ambient environment or input descriptors.
    unsafe {
        command.pre_exec(move || {
            if libc::setpgid(0, 0) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            #[cfg(target_os = "linux")]
            for (resource, value) in [
                (libc::RLIMIT_CORE, 0),
                (libc::RLIMIT_CPU, cpu),
                (libc::RLIMIT_FSIZE, file_size),
                (libc::RLIMIT_NOFILE, 64),
            ] {
                let limit = libc::rlimit {
                    rlim_cur: value as libc::rlim_t,
                    rlim_max: value as libc::rlim_t,
                };
                if libc::setrlimit(resource, &limit) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            #[cfg(target_os = "linux")]
            {
                let limit = libc::rlimit {
                    rlim_cur: memory as libc::rlim_t,
                    rlim_max: memory as libc::rlim_t,
                };
                if libc::setrlimit(libc::RLIMIT_AS, &limit) != 0
                    || libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0
                    || libc::dup2(filter_fd, 3) < 0
                    || libc::fcntl(3, libc::F_SETFD, 0) < 0
                {
                    return Err(std::io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
    let started = Instant::now();
    let child = command
        .spawn()
        .context("cannot start isolated executable")?;
    // Drop pre_exec captures, including the parent's copies of report writers.
    drop(command);
    struct Guard {
        process: std::process::Child,
        reaped: bool,
        #[cfg(target_os = "macos")]
        supervisor: macos_guard::Supervisor,
    }
    impl Guard {
        fn stop_and_wait(&mut self) -> Result<std::process::ExitStatus> {
            #[cfg(target_os = "macos")]
            let status = self.supervisor.stop_and_wait(&mut self.process)?;
            #[cfg(target_os = "linux")]
            let status = {
                self.terminate();
                self.process.wait()?
            };
            self.reaped = true;
            Ok(status)
        }
        #[cfg(target_os = "linux")]
        fn terminate(&mut self) {
            {
                unsafe {
                    libc::kill(-(self.process.id() as i32), libc::SIGKILL);
                }
                let _ = self.process.kill();
            }
        }
    }
    impl Drop for Guard {
        fn drop(&mut self) {
            if self.reaped {
                return;
            }
            let _ = self.stop_and_wait();
        }
    }
    let mut child = Guard {
        process: child,
        reaped: false,
        #[cfg(target_os = "macos")]
        supervisor,
    };
    #[cfg(target_os = "macos")]
    let payload_pid = child.supervisor.payload_pid()?;
    let mut stdout = child.process.stdout.take().context("missing stdout pipe")?;
    let mut stderr = child.process.stderr.take().context("missing stderr pipe")?;
    for fd in [stdout.as_raw_fd(), stderr.as_raw_fd()] {
        unsafe {
            let flags = libc::fcntl(fd, libc::F_GETFL);
            ensure!(
                flags >= 0 && libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) >= 0,
                "cannot set output pipe nonblocking"
            );
        }
    }
    fn drain(reader: &mut impl Read, out: &mut Vec<u8>) -> Result<bool> {
        let mut buffer = [0; 4096];
        // Bounded per iteration so output floods cannot starve cancellation.
        for _ in 0..32 {
            match reader.read(&mut buffer) {
                Ok(0) => break,
                Ok(n) => {
                    let remaining = OUTPUT_LIMIT.saturating_sub(out.len());
                    out.extend_from_slice(&buffer[..n.min(remaining)]);
                    if n > remaining {
                        return Ok(true);
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e.into()),
            }
        }
        Ok(false)
    }
    let (mut out, mut err) = (Vec::new(), Vec::new());
    #[cfg(target_os = "linux")]
    let mut system = sysinfo::System::new();
    #[cfg(target_os = "linux")]
    let pid = sysinfo::Pid::from_u32(child.process.id());
    let mut termination = None;
    let mut peak_rss_bytes = 0;
    let mut last_cpu_ms = 0;
    let mut missing_metrics_since: Option<Instant> = None;
    let status = loop {
        let overflow = drain(&mut stdout, &mut out)? | drain(&mut stderr, &mut err)?;
        if overflow {
            termination = Some("output_limit".into());
        }
        if termination.is_none() && started.elapsed() >= Duration::from_secs(spec.timeout_s) {
            termination = Some("timeout".into());
        }
        // RSS is a watchdog, not a hard aggregate memory quota. Linux also
        // enforces RLIMIT_AS; macOS does not promise a hard memory boundary.
        #[cfg(target_os = "linux")]
        let (rss, cpu_ms) = {
            system.refresh_processes_specifics(
                sysinfo::ProcessesToUpdate::All,
                true,
                sysinfo::ProcessRefreshKind::nothing()
                    .with_memory()
                    .with_cpu(),
            );
            let mut descendants = vec![pid];
            for _ in 0..4 {
                let extra: Vec<_> = system
                    .processes()
                    .iter()
                    .filter_map(|(id, p)| {
                        (p.parent()
                            .is_some_and(|parent| descendants.contains(&parent))
                            && !descendants.contains(id))
                        .then_some(*id)
                    })
                    .collect();
                if extra.is_empty() {
                    break;
                }
                descendants.extend(extra);
            }
            let mut rss = 0u64;
            let mut cpu_ms = 0u64;
            let live = system.process(pid).map(|_| {
                for process in descendants.iter().filter_map(|id| system.process(*id)) {
                    rss += process.memory();
                    cpu_ms = cpu_ms.saturating_add(process.accumulated_cpu_time());
                }
            });
            (live.map(|_| rss), cpu_ms)
        };
        #[cfg(target_os = "macos")]
        let (rss, cpu_ms) = {
            // sysinfo's apple-sandbox feature intentionally disables process
            // metrics. Query only our own child through libproc instead.
            let mut task = std::mem::MaybeUninit::<libc::proc_taskinfo>::zeroed();
            let size = std::mem::size_of::<libc::proc_taskinfo>() as i32;
            let read = unsafe {
                libc::proc_pidinfo(
                    payload_pid,
                    libc::PROC_PIDTASKINFO,
                    0,
                    task.as_mut_ptr().cast(),
                    size,
                )
            };
            if read == size {
                let task = unsafe { task.assume_init() };
                (
                    Some(task.pti_resident_size),
                    (task.pti_total_user.saturating_add(task.pti_total_system)) / 1_000_000,
                )
            } else {
                // Zombies have no RSS and may briefly precede the supervisor's
                // next wait. Do not turn successful short jobs into failures.
                let mut bsd = std::mem::MaybeUninit::<libc::proc_bsdinfo>::zeroed();
                let bsd_size = std::mem::size_of::<libc::proc_bsdinfo>() as i32;
                let read = unsafe {
                    libc::proc_pidinfo(
                        payload_pid,
                        libc::PROC_PIDTBSDINFO,
                        0,
                        bsd.as_mut_ptr().cast(),
                        bsd_size,
                    )
                };
                let gone = (read == bsd_size
                    && unsafe { bsd.assume_init() }.pbi_status == libc::SZOMB)
                    || (unsafe { libc::kill(payload_pid, 0) } != 0
                        && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH));
                (gone.then_some(0), 0)
            }
        };
        // Exec/exit can transiently hide task info while the helper still owns
        // a live child. Allow a bounded 100 ms grace, never an unlimited blind
        // interval. A persistently unreadable process is stopped fail-closed.
        if rss.is_none() {
            if let Some(status) = child.process.try_wait()? {
                break status;
            }
            if missing_metrics_since
                .get_or_insert_with(Instant::now)
                .elapsed()
                >= Duration::from_millis(100)
            {
                termination.get_or_insert_with(|| "process_metrics_unavailable".into());
            }
        } else {
            missing_metrics_since = None;
        }
        last_cpu_ms = cpu_ms;
        let rss_value = rss.unwrap_or(0);
        if let Some(rss) = rss {
            peak_rss_bytes = peak_rss_bytes.max(rss);
        }
        if termination.is_none() {
            termination = stop(&NativeProgress {
                elapsed_ms: started.elapsed().as_millis() as u64,
                rss_bytes: rss,
                cpu_ms,
            });
        }
        if termination.is_none() && rss_value > u64::from(spec.memory_mb) * 1024 * 1024 {
            termination = Some("memory_limit".into());
        }
        if termination.is_some() {
            break child.stop_and_wait()?;
        }
        if let Some(status) = child.process.try_wait()? {
            break status;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    child.reaped = true;
    #[cfg(target_os = "linux")]
    if termination.is_none() && status.signal() == Some(libc::SIGXCPU) {
        termination = Some("cpu_limit".into());
    }
    #[cfg(target_os = "macos")]
    if termination.is_none() && status.code() == Some(128 + libc::SIGXCPU) {
        termination = Some("cpu_limit".into());
    }
    if drain(&mut stdout, &mut out)? | drain(&mut stderr, &mut err)? {
        termination.get_or_insert_with(|| "output_limit".into());
    }
    Ok(NativeOutput {
        exit_code: status.code(),
        success: status.success() && termination.is_none(),
        stdout: String::from_utf8_lossy(&out).into_owned(),
        stderr: String::from_utf8_lossy(&err).into_owned(),
        termination,
        elapsed_ms: started.elapsed().as_millis() as u64,
        peak_rss_bytes,
        cpu_ms: last_cpu_ms,
    })
}

#[cfg(target_os = "linux")]
fn linux_filter() -> Result<std::fs::File> {
    use std::io::{Seek, Write};
    // BPF syscall filter is installed by bubblewrap on the payload, after its
    // own namespace setup. Forbid additional processes/threads and ABI swaps.
    let mut filter = vec![
        libc::sock_filter {
            code: 0x20,
            jt: 0,
            jf: 0,
            k: 4,
        }, // seccomp_data.arch
    ];
    #[cfg(target_arch = "x86_64")]
    let arch = 0xc000003e;
    #[cfg(target_arch = "aarch64")]
    let arch = 0xc00000b7;
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    anyhow::bail!("T2 seccomp supports x86_64 and aarch64 Linux only");
    #[cfg(any(target_arch = "x86_64", target_arch = "aarch64"))]
    filter.extend([
        libc::sock_filter {
            code: 0x15,
            jt: 1,
            jf: 0,
            k: arch,
        },
        libc::sock_filter {
            code: 0x06,
            jt: 0,
            jf: 0,
            k: 0x80000000,
        },
        libc::sock_filter {
            code: 0x20,
            jt: 0,
            jf: 0,
            k: 0,
        },
    ]);
    let denied = [
        libc::SYS_clone,
        libc::SYS_clone3,
        libc::SYS_unshare,
        libc::SYS_setns,
        libc::SYS_ptrace,
        libc::SYS_bpf,
        libc::SYS_io_uring_setup,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_fork,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_vfork,
    ];
    // Reject x32/invalid syscall numbers rather than allowing an alternate ABI.
    filter.extend([
        libc::sock_filter {
            code: 0x35,
            jt: 0,
            jf: 1,
            k: 0x40000000,
        },
        libc::sock_filter {
            code: 0x06,
            jt: 0,
            jf: 0,
            k: 0x80000000,
        },
    ]);
    for syscall in denied {
        filter.extend([
            libc::sock_filter {
                code: 0x15,
                jt: 0,
                jf: 1,
                k: syscall as u32,
            },
            libc::sock_filter {
                code: 0x06,
                jt: 0,
                jf: 0,
                k: 0x00050000 | libc::EPERM as u32,
            },
        ]);
    }
    filter.push(libc::sock_filter {
        code: 0x06,
        jt: 0,
        jf: 0,
        k: 0x7fff0000,
    });
    let mut file = tempfile::tempfile()?;
    for instruction in filter {
        file.write_all(&instruction.code.to_ne_bytes())?;
        file.write_all(&[instruction.jt, instruction.jf])?;
        file.write_all(&instruction.k.to_ne_bytes())?;
    }
    file.rewind()?;
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn spec(program: &str, args: &[&str]) -> NativeJobSpec {
        NativeJobSpec {
            program: program.into(),
            args: args.iter().map(|s| (*s).into()).collect(),
            env: Default::default(),
            timeout_s: 2,
            memory_mb: 128,
            network: NetPolicy::None,
        }
    }
    #[test]
    fn rejects_unsafe_shapes() {
        for program in ["sh", "/bin/../bin/sh", "/tmp/program", "/bin/sh\0"] {
            assert!(validate_native(&spec(program, &[])).is_err());
        }
        let mut s = spec("/bin/echo", &["hello"]);
        s.env
            .insert("DYLD_INSERT_LIBRARIES".into(), "/tmp/a".into());
        assert!(validate_native(&s).is_err());
        s.env.clear();
        s.network = NetPolicy::Full;
        assert!(validate_native(&s).is_err());
    }
    #[test]
    fn boundary_execution_denial_timeout_and_cancel() {
        if !native_support().available {
            eprintln!("T2 unavailable: {}", native_support().reason);
            assert!(
                std::env::var_os("CET_REQUIRE_NATIVE_TESTS").is_none(),
                "native sandbox is required by this test environment"
            );
            assert!(!isolation_tiers().contains(&IsolationTier::T2));
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(outside.path(), "private sentinel").unwrap();
        let run = |s: &NativeJobSpec| execute_native(s, dir.path(), 1024 * 1024, |_| None).unwrap();
        let echo = run(&spec("/bin/echo", &["native-42"]));
        assert!(echo.success, "{echo:?}");
        assert_eq!(echo.stdout.trim(), "native-42");
        // Live progress must carry a real RSS reading, never a fabricated one.
        let samples = std::sync::Mutex::new(Vec::new());
        let busy = execute_native(
            &spec(
                "/bin/sh",
                &["-c", "i=0; while [ $i -lt 50000 ]; do i=$((i+1)); done"],
            ),
            dir.path(),
            1024 * 1024,
            |progress| {
                samples.lock().unwrap().push(*progress);
                None
            },
        )
        .unwrap();
        assert!(busy.success, "{busy:?}");
        let samples = samples.into_inner().unwrap();
        assert!(
            samples
                .iter()
                .any(|s| s.rss_bytes.is_some_and(|rss| rss > 0)),
            "no live RSS sample: {samples:?}"
        );
        #[cfg(target_os = "macos")]
        for _ in 0..24 {
            // Regress the short-lived payload/metrics/supervisor exit race.
            let quick = run(&spec("/usr/bin/true", &[]));
            assert!(quick.success, "{quick:?}");
        }
        let denied = run(&spec("/bin/cat", &[outside.path().to_str().unwrap()]));
        assert!(!denied.success, "{denied:?}");
        assert!(!denied.stdout.contains("private sentinel"));
        let write = run(&spec("/bin/sh", &["-c", "printf isolated > artifact.txt"]));
        assert!(write.success, "{write:?}");
        assert_eq!(
            std::fs::read_to_string(dir.path().join("artifact.txt")).unwrap(),
            "isolated"
        );
        let timeout = run(&spec("/bin/sleep", &["10"]));
        assert_eq!(timeout.termination.as_deref(), Some("timeout"));
        let cancel = execute_native(&spec("/bin/sleep", &["10"]), dir.path(), 1000, |_| {
            Some("cancelled".into())
        })
        .unwrap();
        assert_eq!(cancel.termination.as_deref(), Some("cancelled"));
        assert!(execute_native(&spec("/bin/true", &[]), dir.path(), 0, |_| None).is_err());
        let flood = run(&spec("/usr/bin/yes", &[]));
        assert_eq!(flood.termination.as_deref(), Some("output_limit"));
        assert_eq!(flood.stdout.len(), OUTPUT_LIMIT);
        let write_outside = run(&spec(
            "/bin/sh",
            &[
                "-c",
                "printf overwrite > \"$1\"",
                "test",
                outside.path().to_str().unwrap(),
            ],
        ));
        assert!(!write_outside.success, "{write_outside:?}");
        assert_eq!(
            std::fs::read_to_string(outside.path()).unwrap(),
            "private sentinel"
        );
        let fork = run(&spec(
            "/bin/sh",
            &["-c", "(printf escaped > forked.txt) & wait"],
        ));
        assert!(
            !dir.path().join("forked.txt").exists(),
            "fork escaped boundary: {fork:?}"
        );
        let limited = execute_native(
            &spec("/bin/sh", &["-c", "printf '%8192s' x > limited.txt"]),
            dir.path(),
            1024,
            |_| None,
        )
        .unwrap();
        assert!(!limited.success, "{limited:?}");
        assert!(
            std::fs::metadata(dir.path().join("limited.txt"))
                .unwrap()
                .len()
                <= 1024
        );
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let address = format!(
            "printf blocked > /dev/tcp/127.0.0.1/{}",
            listener.local_addr().unwrap().port()
        );
        let network = run(&spec("/bin/bash", &["-c", &address]));
        assert!(!network.success, "{network:?}");
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
        #[cfg(target_os = "macos")]
        {
            let signal = run(&spec(
                "/bin/sh",
                &["-c", "kill -9 \"$PPID\"; printf supervisor-survived"],
            ));
            assert!(signal.success, "{signal:?}");
            assert_eq!(signal.stdout, "supervisor-survived");
            assert!(
                signal.stderr.contains("Operation not permitted"),
                "{signal:?}"
            );
            let mut memory = spec(
                "/usr/bin/awk",
                &["BEGIN { for(i=0;i<10000000;i++) a[i]=sprintf(\"%1024s\", i) }"],
            );
            memory.memory_mb = 64;
            memory.timeout_s = 10;
            let output = run(&memory);
            assert_eq!(
                output.termination.as_deref(),
                Some("memory_limit"),
                "{output:?}"
            );
            assert!(output.peak_rss_bytes >= 64 * 1024 * 1024);
        }
    }
}
