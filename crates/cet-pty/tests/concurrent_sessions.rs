//! Terminals opened from several threads at once must not leak each other's descriptors.
//!
//! `forkpty` returns the new master descriptor without close-on-exec. If another thread forks
//! before the host marks it, that other child inherits the master for good, and the session can
//! no longer be torn down cleanly. Every shell here lists its own open descriptors; only the
//! terminal (0, 1, 2) and the listing's own directory handles (3 and 4 on macOS) may be there.

#![cfg(all(unix, not(any(target_os = "ios", target_os = "android"))))]

use cet_pty::{CommandSpec, HostConfig, OpenRequest, PtyHost};
use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

fn read_all(host: &PtyHost, id: cet_pty::SessionId, until: &str) -> String {
    let mut out = String::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        if let Ok(chunk) = host.read(id, 4096) {
            out.push_str(&String::from_utf8_lossy(&chunk.data));
        }
        if out.contains(until) {
            return out;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    out
}

#[test]
fn shells_started_concurrently_inherit_only_their_own_terminal() {
    // Reproduce a host inherited descriptor independently of the CI runner.
    // Keep it open in the parent until all child processes have exited.
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    let file = std::fs::File::open("/dev/null").unwrap();
    let fd = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_DUPFD, 142) };
    assert!(fd >= 142);
    let inherited = unsafe { OwnedFd::from_raw_fd(fd) };
    let host = Arc::new(PtyHost::new(HostConfig::default()).expect("PTY host"));
    let started = Instant::now();
    let workers: Vec<_> = (0..6)
        .map(|_| {
            let host = host.clone();
            std::thread::spawn(move || {
                let mut leaked = BTreeSet::new();
                for _ in 0..25 {
                    let id = host
                        .open(OpenRequest::new(
                            CommandSpec::new("/bin/sh")
                                .args(["-c", "ls /dev/fd; echo done-marker"]),
                        ))
                        .expect("open");
                    let text = read_all(&host, id, "done-marker");
                    assert!(
                        text.contains("done-marker"),
                        "shell never finished: {text:?}"
                    );
                    for token in text.split_whitespace() {
                        if let Ok(fd) = token.parse::<u32>()
                            && fd > 4
                        {
                            leaked.insert(fd);
                        }
                    }
                    let _ = host.close(id);
                }
                leaked
            })
        })
        .collect();
    let mut leaked = BTreeSet::new();
    for worker in workers {
        leaked.extend(worker.join().expect("worker panicked"));
    }
    assert!(
        leaked.is_empty(),
        "a shell inherited descriptors {leaked:?} from another session"
    );
    assert_eq!(
        unsafe { libc::fcntl(inherited.as_raw_fd(), libc::F_GETFD) },
        0
    );
    assert!(started.elapsed() < Duration::from_secs(120));
}
