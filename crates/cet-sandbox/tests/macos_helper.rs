#![cfg(target_os = "macos")]

#[path = "../src/native/macos_guard.rs"]
mod guard;

use guard::Supervisor;
use std::{
    io::{BufRead, BufReader, Read},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::process::CommandExt,
    },
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

const HELPER: &str = env!("CARGO_BIN_EXE_cet-native-helper");

fn command(program: &str, args: &[&str]) -> Command {
    let mut command = Command::new(HELPER);
    // These tests isolate supervision from Seatbelt policy, tested in native.rs.
    command.args([
        "--cet-supervise-v1",
        "1",
        "1048576",
        "(version 1)(allow default)",
        program,
    ]);
    command
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

fn spawn(mut command: Command) -> (Supervisor, Child) {
    let supervisor = Supervisor::new().unwrap();
    supervisor.configure(&mut command).unwrap();
    let child = command.spawn().unwrap();
    drop(command); // Release report-writer captures before waiting for EOF.
    (supervisor, child)
}

fn wait(child: &mut Child) -> std::process::ExitStatus {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            return status;
        }
        assert!(
            Instant::now() < deadline,
            "helper exceeded its independent deadline"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn anonymous_pipe() -> [OwnedFd; 2] {
    let mut fds = [-1; 2];
    assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
    for fd in fds {
        assert_eq!(
            unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) },
            0
        );
    }
    unsafe { [OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])] }
}

fn configure_raw_helper(command: &mut Command, life_read: &OwnedFd, report_write: &OwnedFd) {
    let copy = |fd: &OwnedFd| {
        let raw = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 10) };
        assert!(raw >= 0);
        unsafe { OwnedFd::from_raw_fd(raw) }
    };
    let life = copy(life_read);
    let report = copy(report_write);
    unsafe {
        command.pre_exec(move || {
            if libc::dup2(life.as_raw_fd(), 3) < 0 || libc::dup2(report.as_raw_fd(), 4) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
}

#[test]
fn helper_path_and_missing_or_partial_startup_reports() {
    assert!(guard::helper_path().unwrap().is_file());
    for script in [
        "exit 0",
        "printf CET >&4",
        "printf BAD!aaaa >&4",
        "printf 'CET1\\001\\000\\000\\000' >&4",
    ] {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", script]);
        let (mut supervisor, mut child) = spawn(command);
        let start = Instant::now();
        assert!(supervisor.payload_pid().is_err());
        assert!(start.elapsed() < Duration::from_secs(2));
        supervisor.stop_and_wait(&mut child).unwrap();
    }
    let (mut supervisor, mut child) = spawn(Command::new(HELPER));
    assert!(supervisor.payload_pid().is_err());
    assert_eq!(
        supervisor.stop_and_wait(&mut child).unwrap().code(),
        Some(125)
    );
}

#[test]
fn payload_spawn_failure_reports_eof_without_running_payload() {
    let marker = tempfile::NamedTempFile::new().unwrap();
    let script = format!("printf ran > '{}'", marker.path().display());
    let mut command = command("/bin/sh", &["-c", &script]);
    unsafe {
        command.pre_exec(|| {
            let limit = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            if libc::setrlimit(libc::RLIMIT_FSIZE, &limit) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let (mut supervisor, mut child) = spawn(command);
    assert!(supervisor.payload_pid().is_err());
    assert_eq!(
        supervisor.stop_and_wait(&mut child).unwrap().code(),
        Some(125)
    );
    assert!(std::fs::read(marker.path()).unwrap().is_empty());
}

#[test]
fn closed_report_reader_reaps_payload_before_helper_exit() {
    let marker = tempfile::NamedTempFile::new().unwrap();
    let marker = marker.path().to_str().unwrap().to_owned();
    let [life_read, life_write] = anonymous_pipe();
    let [report_read, report_write] = anonymous_pipe();
    let mut command = Command::new(HELPER);
    command.args([
        "--cet-supervise-v1",
        "1",
        "1048576",
        "(version 1)(allow default)",
        "/bin/sh",
        "-c",
        "printf '%s' \"$$\" > \"$1\"; sleep 30",
        "sh",
        &marker,
    ]);
    command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    configure_raw_helper(&mut command, &life_read, &report_write);
    let mut child = command.spawn().unwrap();
    drop(command);
    drop(life_read);
    drop(report_write);
    drop(report_read);
    let status = wait(&mut child);
    let payload = std::fs::read_to_string(&marker)
        .ok()
        .and_then(|pid| pid.parse().ok());
    let alive = payload.is_some_and(|pid| unsafe { libc::kill(pid, 0) == 0 });
    if alive {
        unsafe { libc::kill(payload.unwrap(), libc::SIGKILL) };
    }
    drop(life_write);
    assert_eq!(status.code(), Some(125));
    assert!(!alive, "payload survived report write failure");
}

#[test]
fn unresponsive_wrong_helper_cannot_make_cleanup_wait_forever() {
    let mut command = Command::new("/bin/sleep");
    command.arg("30");
    let (mut supervisor, mut child) = spawn(command);
    let start = Instant::now();
    assert!(
        supervisor
            .payload_pid()
            .unwrap_err()
            .to_string()
            .contains("timed out")
    );
    assert!(!supervisor.stop_and_wait(&mut child).unwrap().success());
    assert!(start.elapsed() < Duration::from_secs(8));
    // Teardown remains safe after wait has released the PID.
    assert!(!supervisor.stop_and_wait(&mut child).unwrap().success());
}

#[test]
fn ignores_inherited_sigchld_ignore_and_preserves_payload_exit_status() {
    let mut command = command("/bin/sh", &["-c", "exit 17"]);
    unsafe {
        command.pre_exec(|| {
            libc::signal(libc::SIGCHLD, libc::SIG_IGN);
            Ok(())
        });
    }
    let (mut supervisor, mut child) = spawn(command);
    assert!(supervisor.payload_pid().unwrap() > 1);
    assert_eq!(wait(&mut child).code(), Some(17));
    assert_eq!(
        supervisor.stop_and_wait(&mut child).unwrap().code(),
        Some(17)
    );
}

#[test]
fn payload_does_not_inherit_ambient_fds_above_its_descriptor_limit() {
    let sentinel = tempfile::NamedTempFile::new().unwrap();
    let inherited = sentinel.as_file().try_clone().unwrap();
    let mut command = command(
        "/bin/bash",
        &[
            "-c",
            "if printf escaped >&1024; then exit 97; fi; printf closed",
        ],
    );
    unsafe {
        command.pre_exec(move || {
            if libc::dup2(inherited.as_raw_fd(), 1024) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            // An inherited FD can remain open above a newly lowered limit.
            let limit = libc::rlimit {
                rlim_cur: 128,
                rlim_max: 128,
            };
            if libc::setrlimit(libc::RLIMIT_NOFILE, &limit) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let (mut supervisor, mut child) = spawn(command);
    supervisor.payload_pid().unwrap();
    assert!(wait(&mut child).success());
    let mut output = String::new();
    child
        .stdout
        .take()
        .unwrap()
        .read_to_string(&mut output)
        .unwrap();
    assert_eq!(output, "closed");
    assert!(std::fs::read(sentinel.path()).unwrap().is_empty());
}

#[test]
fn reversed_pipe_directions_fail_before_payload_spawn() {
    let mut command = command("/bin/sh", &["-c", "printf should-not-run"]);
    let mut supervisor = Supervisor::new().unwrap();
    supervisor.configure(&mut command).unwrap();
    unsafe {
        command.pre_exec(|| {
            let temporary = libc::fcntl(3, libc::F_DUPFD_CLOEXEC, 10);
            if temporary < 0 {
                return Err(std::io::Error::last_os_error());
            }
            let failed = libc::dup2(4, 3) < 0 || libc::dup2(temporary, 4) < 0;
            libc::close(temporary);
            if failed {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn().unwrap();
    drop(command);
    assert!(supervisor.payload_pid().is_err());
    assert_eq!(
        supervisor.stop_and_wait(&mut child).unwrap().code(),
        Some(125)
    );
    let mut output = String::new();
    child
        .stdout
        .take()
        .unwrap()
        .read_to_string(&mut output)
        .unwrap();
    assert!(output.is_empty());
}

#[test]
fn cancellation_still_reaps_payload_after_it_changes_session() {
    let (mut supervisor, mut child) = spawn(command(
        "/usr/bin/perl",
        &[
            "-MPOSIX=setsid",
            "-e",
            "setsid() >= 0 or die; $|=1; print qq(ready\\n); sleep 30;",
        ],
    ));
    let pid = supervisor.payload_pid().unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert_eq!(line, "ready\n");
    let start = Instant::now();
    assert_eq!(
        supervisor.stop_and_wait(&mut child).unwrap().code(),
        Some(125)
    );
    assert!(start.elapsed() < Duration::from_secs(1));
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(
        std::io::Error::last_os_error().raw_os_error(),
        Some(libc::ESRCH)
    );
}

#[test]
fn closed_stdin_and_default_sigpipe_do_not_break_supervision() {
    let status = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "closed_stdio_fixture",
            "--ignored",
            "--nocapture",
        ])
        .status()
        .unwrap();
    assert!(status.success());
}

#[test]
#[ignore = "runs in a dedicated process to change descriptors and signal disposition"]
fn closed_stdio_fixture() {
    unsafe {
        libc::close(0);
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }
    let (mut supervisor, mut child) = spawn(command("/usr/bin/true", &[]));
    supervisor.payload_pid().unwrap();
    assert!(wait(&mut child).success());
    // The helper and all life-pipe readers are gone. Writing cancellation must
    // not kill this embedding process even with SIGPIPE's default disposition.
    assert!(supervisor.stop_and_wait(&mut child).unwrap().success());
}
