//! 在 Android 设备上跑真实 PTY。bionic 自 API 23 起提供 `forkpty`，shell 在
//! `/system/bin/sh`，所以 Android 与 Linux/macOS 走同一套 Unix 实现——但路径
//! 不同，桌面端的 `src/tests.rs` 在 Android 上被排除，由这里覆盖。
//!
//! 在设备上运行：
//!
//! ```text
//! cargo ndk -t arm64-v8a --platform 26 test -p cet-pty --no-run
//! adb push target/aarch64-linux-android/debug/deps/live_android-<hash> /data/local/tmp/
//! adb shell 'cd /data/local/tmp && ./live_android-<hash> --test-threads=1'
//! ```

#![cfg(target_os = "android")]

use cet_pty::{
    CommandSpec, HostConfig, OpenRequest, PtyError, PtyHost, ReadChunk, SessionId, SessionStatus,
    TerminalSize,
};
use std::time::{Duration, Instant};

const SH: &str = "/system/bin/sh";

fn host() -> PtyHost {
    PtyHost::new(HostConfig::default()).expect("Android 上 PTY 必须可用")
}

fn command(program: &str, args: &[&str]) -> CommandSpec {
    CommandSpec::new(program).args(args.iter().copied())
}

fn wait_for_status(host: &PtyHost, id: SessionId, predicate: impl Fn(SessionStatus) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if predicate(host.status(id).expect("session remains addressable")) {
            return;
        }
        assert!(Instant::now() < deadline, "PTY 状态没有收敛");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// 读到出现 `needle` 为止，返回累积的文本。
fn read_until(host: &PtyHost, id: SessionId, needle: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut text = String::new();
    loop {
        match host.read(id, 8192) {
            Ok(ReadChunk { data, .. }) => {
                text.push_str(&String::from_utf8_lossy(&data));
                if text.contains(needle) {
                    return text;
                }
            }
            Err(PtyError::SessionClosed(_)) => break,
            Err(error) => panic!("读取失败：{error}"),
        }
        assert!(
            Instant::now() < deadline,
            "等待 {needle:?} 超时，已收到：{text:?}"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    text
}

#[test]
fn the_platform_reports_pty_support() {
    assert!(
        PtyHost::is_supported(),
        "Android 自 API 23 起有 forkpty，必须报告支持"
    );
}

#[test]
fn a_real_shell_runs_and_returns_command_output() {
    let pty_host = host();
    let id = pty_host
        .open(OpenRequest::new(command(
            SH,
            &["-c", "echo CET-MARKER; uname -m"],
        )))
        .expect("打开 shell");
    // 一次读到底：`read_until` 是消费式的，分两次会丢掉前一段。
    let text = read_until(&pty_host, id, "aarch64");
    assert!(text.contains("CET-MARKER"), "必须看到命令回显：{text:?}");
    assert!(
        text.contains("aarch64") || text.contains("x86_64") || text.contains("arm"),
        "必须看到 uname 输出：{text:?}"
    );
    wait_for_status(&pty_host, id, |status| {
        matches!(status, SessionStatus::Exited { .. } | SessionStatus::Closed)
    });
    pty_host.close(id).expect("关闭会话");
}

#[test]
fn input_written_to_the_session_reaches_the_child() {
    let pty_host = host();
    let id = pty_host
        .open(OpenRequest::new(command(
            SH,
            &["-c", "read line; echo GOT-$line"],
        )))
        .expect("打开 shell");
    pty_host.write(id, b"hello\n").expect("写入");
    let text = read_until(&pty_host, id, "GOT-hello");
    assert!(text.contains("GOT-hello"), "子进程必须收到输入：{text:?}");
    pty_host.close(id).expect("关闭会话");
}

#[test]
fn resizing_reaches_the_childs_terminal() {
    let pty_host = host();
    // 子进程自己报告窗口尺寸：这比读宿主内部状态更能证明 ioctl 真的到达了。
    let id = pty_host
        .open(
            OpenRequest::new(command(SH, &["-c", "sleep 1; stty size"]))
                .size(TerminalSize { cols: 80, rows: 24 }),
        )
        .expect("打开 shell");
    pty_host
        .resize(
            id,
            TerminalSize {
                cols: 120,
                rows: 40,
            },
        )
        .expect("调整尺寸");
    // stty 输出 `行 列`。
    let text = read_until(&pty_host, id, "40 120");
    assert!(
        text.contains("40 120"),
        "子进程的终端尺寸必须是 40x120，实际：{text:?}"
    );
    pty_host.close(id).expect("关闭会话");
}

#[test]
fn closing_a_session_ends_the_child_promptly() {
    let pty_host = host();
    let id = pty_host
        .open(OpenRequest::new(command(SH, &["-c", "sleep 30"])))
        .expect("打开 shell");
    std::thread::sleep(Duration::from_millis(300));
    let started = Instant::now();
    pty_host.close(id).expect("关闭会话");
    assert!(
        started.elapsed() < Duration::from_secs(8),
        "关闭耗时 {:?}",
        started.elapsed()
    );
    // 会话关闭后不再可寻址。
    assert!(pty_host.status(id).is_err());
}

#[test]
fn a_missing_program_fails_without_leaving_a_session() {
    let pty_host = host();
    let error = pty_host
        .open(OpenRequest::new(command(
            "/system/bin/definitely-not-a-program",
            &[],
        )))
        .expect_err("不存在的程序必须失败");
    // 失败原因必须是用户能看懂的一句话，而不是裸 errno。
    let text = error.to_string();
    assert!(
        matches!(error, PtyError::SpawnFailed { .. }),
        "实际：{error:?}"
    );
    assert!(text.contains("无法启动"), "错误必须说明无法启动：{text}");
    assert!(text.contains("程序不存在"), "错误必须说清原因：{text}");
}
