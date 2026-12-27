//! 这些用例硬编码了 `/bin/sh`、`/bin/sleep` 等桌面路径；Android 的 shell 在
//! `/system/bin/`，设备端行为由 `tests/live_android.rs` 覆盖。
#![cfg(not(target_os = "android"))]

use super::*;
use std::time::{Duration, Instant};

#[cfg(all(unix, not(target_os = "ios")))]
fn host(config: HostConfig) -> PtyHost {
    PtyHost::new(config).expect("Unix PTY should be available")
}

#[cfg(all(unix, not(target_os = "ios")))]
fn command(program: &str, args: &[&str]) -> CommandSpec {
    CommandSpec::new(program).args(args.iter().copied())
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn a_child_that_closes_its_terminal_but_keeps_running_cannot_stall_close() {
    // The program closes stdin, stdout and stderr (the terminal) and then keeps running.
    // Closing the session must still return promptly and leave no live child behind.
    let pty_host = host(HostConfig::default());
    let id = pty_host
        .open(OpenRequest::new(command(
            "/bin/sh",
            // The child ignores the polite stop signals, so only the forced stop can end it.
            &["-c", "trap '' HUP TERM; exec 0<&- 1>&- 2>&-; sleep 30"],
        )))
        .unwrap();
    // Let the child drop its terminal first, so the reader sees end-of-file before close().
    std::thread::sleep(Duration::from_millis(1200));
    let started = Instant::now();
    pty_host.close(id).unwrap();
    assert!(
        started.elapsed() < Duration::from_secs(8),
        "close took {:?}",
        started.elapsed()
    );
}

#[cfg(all(unix, not(target_os = "ios")))]
fn wait_for_status(host: &PtyHost, id: SessionId, predicate: impl Fn(SessionStatus) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        if predicate(host.status(id).expect("session remains addressable")) {
            return;
        }
        assert!(Instant::now() < deadline, "PTY status did not converge");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn config_and_protocol_boundaries_are_rejected() {
    assert!(matches!(
        HostConfig {
            max_sessions: 0,
            ..HostConfig::default()
        }
        .validate(),
        Err(PtyError::InvalidConfig(_))
    ));
    assert!(matches!(
        CommandSpec::new("relative-program").validate(),
        Err(PtyError::InvalidCommand(_))
    ));
    assert!(matches!(
        TerminalSize { cols: 0, rows: 24 }.validate(),
        Err(PtyError::InvalidResize)
    ));
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn input_and_read_limits_are_enforced_without_partial_input() {
    let host = host(HostConfig {
        max_input_bytes: 3,
        max_output_bytes: 8,
        max_total_input_bytes: 3,
        max_total_output_bytes: 8,
        idle_timeout: None,
        total_timeout: None,
        ..HostConfig::default()
    });
    let id = host
        .open(OpenRequest::new(command("/bin/sleep", &["5"])))
        .unwrap();
    assert!(matches!(
        host.write(id, b"1234"),
        Err(PtyError::InputTooLarge { .. })
    ));
    assert_eq!(host.write(id, b"123").unwrap(), 3);
    assert!(matches!(
        host.write(id, b"x"),
        Err(PtyError::InputLimitExceeded)
    ));
    assert!(matches!(
        host.read(id, 0),
        Err(PtyError::ReadTooLarge { .. })
    ));
    assert!(matches!(
        host.read(id, 9),
        Err(PtyError::ReadTooLarge { .. })
    ));
    host.close(id).unwrap();
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn session_cap_and_close_lifecycle_are_bounded() {
    let pty_host = host(HostConfig {
        max_sessions: 1,
        idle_timeout: None,
        total_timeout: None,
        ..HostConfig::default()
    });
    let first = pty_host
        .open(OpenRequest::new(command("/bin/sleep", &["5"])))
        .unwrap();
    assert!(matches!(
        pty_host.open(OpenRequest::new(command("/bin/sleep", &["5"]))),
        Err(PtyError::CapacityExceeded)
    ));
    assert_eq!(pty_host.close(first).unwrap().status, SessionStatus::Closed);
    assert!(matches!(
        pty_host.write(first, b"x"),
        Err(PtyError::NotFound(_))
    ));
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn a_program_that_cannot_start_fails_with_a_readable_reason() {
    let pty_host = host(HostConfig::default());
    let error = pty_host
        .open(OpenRequest::new(command(
            "/definitely/not/a/program/here",
            &[],
        )))
        .expect_err("不存在的程序必须失败");
    let text = error.to_string();
    // 用户看到的必须是一句话，而不是 `Os { code: 2, kind: NotFound, ... }`。
    assert!(
        matches!(error, PtyError::SpawnFailed { .. }),
        "应当返回 SpawnFailed，实际：{error:?}"
    );
    assert!(text.contains("无法启动"), "错误必须说明无法启动：{text}");
    assert!(
        text.contains("程序不存在"),
        "错误必须说清原因（程序不存在）：{text}"
    );
    assert!(
        !text.contains("Os {"),
        "不能把裸 errno 调试串直接给用户：{text}"
    );
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn an_exited_session_releases_its_capacity_slot() {
    let pty_host = host(HostConfig {
        max_sessions: 1,
        idle_timeout: None,
        total_timeout: None,
        ..HostConfig::default()
    });
    let first = pty_host
        .open(OpenRequest::new(command("/usr/bin/true", &[])))
        .unwrap();
    wait_for_status(&pty_host, first, SessionStatus::is_terminal);
    // Drain the (empty) tail so the host knows nothing is left to deliver.
    assert!(pty_host.read(first, 64).unwrap().status.is_terminal());
    let second = pty_host
        .open(OpenRequest::new(command("/bin/sleep", &["1"])))
        .expect("an exited terminal must not hold the only session slot");
    pty_host.close(second).unwrap();
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn cancellation_and_disconnect_policy_terminate_sessions() {
    let host = host(HostConfig {
        idle_timeout: None,
        total_timeout: None,
        disconnect_policy: DisconnectPolicy::Close,
        ..HostConfig::default()
    });
    let token = CancellationToken::new();
    let cancelled = host
        .open(OpenRequest::new(command("/bin/sleep", &["5"])).cancellation(token.clone()))
        .unwrap();
    token.cancel();
    wait_for_status(&host, cancelled, |status| {
        status == SessionStatus::Cancelled
    });
    host.close(cancelled).unwrap();

    let disconnected = host
        .open(OpenRequest::new(command("/bin/sleep", &["5"])))
        .unwrap();
    host.disconnect(disconnected).unwrap();
    assert!(matches!(
        host.status(disconnected),
        Err(PtyError::NotFound(_))
    ));
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn output_limit_and_timeouts_converge_to_terminal_states() {
    let pty_host = host(HostConfig {
        max_output_bytes: 8,
        max_total_output_bytes: 8,
        idle_timeout: None,
        total_timeout: None,
        ..HostConfig::default()
    });
    let noisy = pty_host
        .open(OpenRequest::new(command(
            "/usr/bin/printf",
            &["0123456789"],
        )))
        .unwrap();
    wait_for_status(&pty_host, noisy, |status| {
        status == SessionStatus::OutputLimitExceeded
    });
    pty_host.close(noisy).unwrap();

    let timeout_host = host(HostConfig {
        idle_timeout: Some(Duration::from_millis(30)),
        total_timeout: None,
        ..HostConfig::default()
    });
    let idle = timeout_host
        .open(OpenRequest::new(command("/bin/sleep", &["5"])))
        .unwrap();
    wait_for_status(&timeout_host, idle, |status| {
        status == SessionStatus::TimedOut { idle: true }
    });
    timeout_host.close(idle).unwrap();
}

#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn real_pty_supports_resize_write_and_read() {
    let host = host(HostConfig {
        idle_timeout: None,
        total_timeout: None,
        ..HostConfig::default()
    });
    let id = host
        .open(
            OpenRequest::new(command("/bin/cat", &[])).size(TerminalSize {
                cols: 100,
                rows: 40,
            }),
        )
        .unwrap();
    host.resize(
        id,
        TerminalSize {
            cols: 120,
            rows: 50,
        },
    )
    .unwrap();
    host.write(id, b"pty-check\n").unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut output = Vec::new();
    while Instant::now() < deadline {
        output.extend(host.read(id, 128).unwrap().data);
        if output
            .windows(b"pty-check".len())
            .any(|part| part == b"pty-check")
        {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        output
            .windows(b"pty-check".len())
            .any(|part| part == b"pty-check")
    );
    host.close(id).unwrap();
}

/// The shell must be usable (HOME, PATH, UTF-8) without the child ever inheriting
/// this process's environment or anything the caller chose.
#[cfg(all(unix, not(target_os = "ios")))]
#[test]
fn the_child_gets_a_usable_fixed_environment_and_inherits_nothing() {
    let host = host(HostConfig {
        idle_timeout: None,
        total_timeout: None,
        ..HostConfig::default()
    });
    let id = host
        .open(OpenRequest::new(command("/usr/bin/env", &[])))
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut output = Vec::new();
    loop {
        output.extend(host.read(id, 8192).unwrap().data);
        let finished = !matches!(host.status(id).unwrap(), SessionStatus::Running);
        if finished || Instant::now() > deadline {
            output.extend(host.read(id, 8192).unwrap().data);
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let text = String::from_utf8_lossy(&output).replace('\r', "");
    let names: std::collections::BTreeSet<&str> = text
        .lines()
        .filter_map(|line| line.split_once('=').map(|(name, _)| name))
        .collect();
    // cargo itself exports CARGO_* and more into this process; none may appear.
    assert!(
        std::env::vars().any(|(name, _)| name.starts_with("CARGO")),
        "the test premise: the parent has variables to leak"
    );
    let allowed: std::collections::BTreeSet<&str> = [
        "TERM",
        "COLORTERM",
        "LANG",
        "PATH",
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "PWD",
        "SHLVL",
        "_",
        "OLDPWD",
    ]
    .into_iter()
    .collect();
    let unexpected: Vec<_> = names.difference(&allowed).collect();
    assert!(
        unexpected.is_empty(),
        "leaked variables {unexpected:?} in:\n{text}"
    );
    for required in ["TERM", "COLORTERM", "LANG", "PATH", "HOME", "USER"] {
        assert!(
            names.contains(required),
            "{required} missing from {names:?}"
        );
    }
    assert!(text.contains("TERM=xterm-256color"));
    assert!(
        text.lines()
            .any(|l| l.starts_with("LANG=") && l.ends_with("UTF-8")),
        "{text}"
    );
    let home = text.lines().find_map(|l| l.strip_prefix("HOME=")).unwrap();
    assert!(std::path::Path::new(home).is_absolute(), "HOME={home}");
    host.close(id).ok();
}

#[test]
fn only_named_system_shells_resolve_and_everything_else_is_left_alone() {
    // Absolute paths and unknown names are never rewritten, on any platform.
    assert_eq!(
        resolve_program("/bin/sh"),
        std::path::PathBuf::from("/bin/sh")
    );
    assert_eq!(
        resolve_program("definitely-not-a-shell"),
        std::path::PathBuf::from("definitely-not-a-shell")
    );
    assert!(matches!(
        CommandSpec::new(resolve_program("definitely-not-a-shell")).validate(),
        Err(PtyError::InvalidCommand(_))
    ));
}

#[cfg(not(any(all(unix, not(any(target_os = "ios", target_os = "android"))), windows)))]
#[test]
fn unsupported_targets_fail_closed() {
    assert!(!PtyHost::is_supported());
    assert!(matches!(
        PtyHost::new(HostConfig::default()),
        Err(PtyError::Unsupported)
    ));
}

// ConPTY can prepend cursor instructions and a title change to any line.
// Interpret those in the assertions only. Keep unknown sequences visible.
fn conpty_text(output: &str) -> String {
    let mut text = String::new();
    let mut rest = output;
    while let Some((prefix, tail)) = rest.split_once('\x1b') {
        text.push_str(prefix);
        if let Some(csi) = tail.strip_prefix('[')
            && let Some(end) = csi.find(|c: char| ('@'..='~').contains(&c))
        {
            rest = &csi[end + 1..];
            continue;
        }
        if let Some(title) = tail.strip_prefix("]0;")
            && let Some((_, after)) = title
                .split_once('\x07')
                .or_else(|| title.split_once("\x1b\\"))
        {
            rest = after;
            continue;
        }
        text.push('\x1b');
        rest = tail;
    }
    text.push_str(rest);
    text
}

#[test]
fn conpty_presentation_does_not_mask_environment_names_or_paths() {
    let output = "\x1b[?9001h\x1b[2J\x1b[HC:\\Users\\test\n\x1b]0;cmd.exe\x07\x1b[?25hPATH=bin\n\x1b[MCARGO_TEST=visible";
    assert_eq!(
        conpty_text(output),
        "C:\\Users\\test\nPATH=bin\nCARGO_TEST=visible"
    );
    assert_eq!(conpty_text("\x1b[?25"), "\x1b[?25");
}

/// Windows terminals on ConPTY. These need a real Windows host (CI runs them on
/// `windows-latest`); everything they depend on that is plain string logic is
/// tested everywhere in `winargs.rs`.
#[cfg(windows)]
mod conpty {
    use super::*;

    fn host() -> PtyHost {
        PtyHost::new(HostConfig {
            idle_timeout: None,
            total_timeout: None,
            ..HostConfig::default()
        })
        .expect("ConPTY should be available (Windows 10 1809 or later)")
    }

    fn shell(name: &str, args: &[&str]) -> OpenRequest {
        OpenRequest::new(CommandSpec::new(resolve_program(name)).args(args.iter().copied()))
    }

    /// Everything printed until the session ends (or `timeout` passes), with how it ended.
    fn run_to_end(host: &PtyHost, id: SessionId, timeout: Duration) -> (String, SessionStatus) {
        let deadline = Instant::now() + timeout;
        let mut output = Vec::new();
        loop {
            let chunk = host.read(id, 8192).unwrap();
            output.extend(chunk.data);
            if chunk.status.is_terminal() || Instant::now() > deadline {
                output.extend(host.read(id, 8192).unwrap().data);
                return (
                    String::from_utf8_lossy(&output).replace('\r', ""),
                    chunk.status,
                );
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// Read until `needle` shows up; the output so far is part of the failure message.
    fn read_until(host: &PtyHost, id: SessionId, needle: &str, timeout: Duration) -> String {
        let deadline = Instant::now() + timeout;
        let mut output = String::new();
        loop {
            output.push_str(&String::from_utf8_lossy(&host.read(id, 8192).unwrap().data));
            if output.contains(needle) {
                return output;
            }
            assert!(
                Instant::now() < deadline,
                "{needle:?} never appeared; got:\n{output}"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    const WAIT: Duration = Duration::from_secs(15);

    #[test]
    fn a_command_runs_and_its_exit_code_comes_back() {
        let host = host();
        let id = host
            .open(shell("cmd.exe", &["/c", "echo cet-conpty-ok & exit 7"]))
            .unwrap();
        let (text, status) = run_to_end(&host, id, WAIT);
        assert!(text.contains("cet-conpty-ok"), "{text}");
        assert_eq!(
            status,
            SessionStatus::Exited {
                code: Some(7),
                signal: None
            },
            "{text}"
        );
        host.close(id).unwrap();
    }

    #[test]
    fn typing_reaches_an_interactive_shell_and_exit_ends_it() {
        let host = host();
        let id = host.open(shell("cmd.exe", &[])).unwrap();
        // `6*7` is typed, `42` only appears if the shell really evaluated it.
        host.write(id, b"set /a 6*7\r").unwrap();
        read_until(&host, id, "42", WAIT);
        host.write(id, b"exit 3\r").unwrap();
        let (text, status) = run_to_end(&host, id, WAIT);
        assert_eq!(
            status,
            SessionStatus::Exited {
                code: Some(3),
                signal: None
            },
            "{text}"
        );
        host.close(id).unwrap();
    }

    #[test]
    fn a_resize_reaches_the_console() {
        let host = host();
        let id = host
            .open(shell("cmd.exe", &[]).size(TerminalSize { cols: 80, rows: 24 }))
            .unwrap();
        host.resize(
            id,
            TerminalSize {
                cols: 100,
                rows: 30,
            },
        )
        .unwrap();
        host.write(id, b"mode con\r").unwrap();
        let deadline = Instant::now() + WAIT;
        let mut text = String::new();
        loop {
            text.push_str(&String::from_utf8_lossy(&host.read(id, 8192).unwrap().data));
            let reported = |label: &str, value: &str| {
                text.replace('\r', "")
                    .lines()
                    .any(|l| l.contains(label) && l.trim_end().ends_with(value))
            };
            if reported("Columns:", "100") && reported("Lines:", "30") {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "size never changed; got:\n{text}"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
        host.close(id).unwrap();
    }

    #[test]
    fn the_shell_starts_in_the_profile_folder() {
        let host = host();
        let id = host.open(shell("cmd.exe", &["/c", "cd"])).unwrap();
        let (text, _) = run_to_end(&host, id, WAIT);
        let text = conpty_text(&text);
        let profile = std::env::var("USERPROFILE").unwrap();
        assert!(
            text.lines()
                .any(|l| l.trim().eq_ignore_ascii_case(&profile)),
            "expected {profile} in:\n{text}"
        );
        host.close(id).unwrap();
    }

    /// Account and machine variables and PATH come through; nothing else the
    /// parent has (cargo exports plenty) is allowed to.
    #[test]
    fn the_child_gets_the_account_environment_and_inherits_nothing_else() {
        let host = host();
        let id = host.open(shell("cmd.exe", &["/c", "set"])).unwrap();
        let (text, _) = run_to_end(&host, id, WAIT);
        let text = conpty_text(&text);
        let names: std::collections::BTreeSet<String> = text
            .lines()
            .filter_map(|line| line.split_once('=').map(|(name, _)| name.to_uppercase()))
            .collect();
        assert!(
            std::env::vars().any(|(name, _)| name.starts_with("CARGO")),
            "the test premise: the parent has variables to leak"
        );
        let mut allowed: std::collections::BTreeSet<String> = super::winargs::INHERITED_ENVIRONMENT
            .iter()
            .map(|name| name.to_uppercase())
            .collect();
        allowed.insert("COLORTERM".into());
        allowed.insert("PROMPT".into());
        let unexpected: Vec<_> = names.difference(&allowed).collect();
        assert!(unexpected.is_empty(), "unexpected names: {unexpected:?}");
        for required in ["SYSTEMROOT", "PATH", "COLORTERM", "USERPROFILE"] {
            assert!(
                names.contains(required),
                "{required} missing from {names:?}"
            );
        }
        host.close(id).unwrap();
    }

    #[test]
    fn closing_a_session_stops_the_shell_before_it_finishes_its_work() {
        let marker =
            std::env::temp_dir().join(format!("cet-pty-marker-{}.txt", std::process::id()));
        let _ = std::fs::remove_file(&marker);
        let host = host();
        let script = format!(
            "ping -n 6 127.0.0.1 >nul & echo late > \"{}\"",
            marker.display()
        );
        let id = host.open(shell("cmd.exe", &["/c", &script])).unwrap();
        let closed = Instant::now();
        host.close(id).unwrap();
        assert!(closed.elapsed() < Duration::from_secs(5), "close hung");
        std::thread::sleep(Duration::from_secs(8));
        assert!(!marker.exists(), "the shell kept running after close");
        let _ = std::fs::remove_file(&marker);
    }

    #[test]
    fn a_program_that_does_not_exist_fails_to_open() {
        let host = host();
        let missing = std::path::PathBuf::from(r"C:\definitely\missing\shell.exe");
        assert!(matches!(
            host.open(OpenRequest::new(CommandSpec::new(missing))),
            Err(PtyError::Io(_))
        ));
    }

    #[test]
    fn the_named_system_shells_resolve_to_real_files() {
        for name in ["cmd.exe", "powershell.exe"] {
            let path = resolve_program(name);
            assert!(path.is_absolute() && path.exists(), "{name} -> {path:?}");
        }
        assert!(
            CommandSpec::new(resolve_program("bash.exe"))
                .validate()
                .is_err(),
            "no PATH search for other names"
        );
    }
}
