//! Reopening a data directory right after dropping its owner must work even while other
//! threads in the same process are spawning child processes (fork), which briefly inherit
//! every open descriptor, including a just-released lock file.

#![cfg(unix)]

use cet_pty::{CommandSpec, HostConfig, OpenRequest, PtyHost};
use cet_storage::Store;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

#[test]
fn reopening_a_data_directory_survives_concurrent_forks() {
    let stop = Arc::new(AtomicBool::new(false));
    let spawners: Vec<_> = (0..3)
        .map(|_| {
            let stop = stop.clone();
            std::thread::spawn(move || {
                let host = PtyHost::new(HostConfig::default()).expect("PTY host");
                while !stop.load(Ordering::Relaxed) {
                    if let Ok(id) = host.open(OpenRequest::new(CommandSpec::new("/usr/bin/true"))) {
                        let _ = host.close(id);
                    }
                }
            })
        })
        .collect();
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut reopens = 0u32;
    let mut failures = Vec::new();
    while Instant::now() < deadline {
        let dir = tempfile::tempdir().unwrap();
        drop(Store::open(dir.path()).unwrap());
        match Store::open(dir.path()) {
            Ok(store) => drop(store),
            Err(error) => failures.push(format!("{error:#}")),
        }
        reopens += 1;
    }
    stop.store(true, Ordering::Relaxed);
    for spawner in spawners {
        spawner.join().unwrap();
    }
    assert!(reopens > 50, "only {reopens} reopen attempts ran");
    assert!(
        failures.is_empty(),
        "{} of {reopens} reopens failed: {:?}",
        failures.len(),
        failures.first()
    );
}
