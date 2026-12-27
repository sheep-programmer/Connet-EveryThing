use cet_api::{ApiAction, ApiRequest, ApiResponse, CmdResult};
use std::{
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    time::Duration,
};

struct TestDir(PathBuf);

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct TestChild(Child);

impl Drop for TestChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn private_file(path: &Path, bytes: &[u8]) {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path).unwrap().write_all(bytes).unwrap();
}

#[test]
fn lost_write_response_is_not_replayed_after_a_warm_stdio_query() {
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let server = runtime
        .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
        .unwrap();
    let mutations = Arc::new(AtomicUsize::new(0));
    let listener = server.clone();
    let calls = mutations.clone();
    let serving = runtime.spawn(async move {
        let mut sessions = tokio::task::JoinSet::new();
        while let Some(incoming) = listener.accept().await {
            let calls = calls.clone();
            sessions.spawn(async move {
                let connection = incoming.await.unwrap();
                while let Ok((mut send, mut recv)) = connection.accept_bi().await {
                    let bytes = recv.read_to_end(cet_net::MAX_FRAME).await.unwrap();
                    let request: ApiRequest = serde_json::from_slice(&bytes).unwrap();
                    if matches!(request.action, ApiAction::Command { .. })
                        && calls.fetch_add(1, Ordering::SeqCst) == 0
                    {
                        // The effect happened but its answer is lost. A retry
                        // would duplicate the terminal write on this test peer.
                        connection.close(0u32.into(), b"injected lost write answer");
                        break;
                    }
                    let response = ApiResponse {
                        id: request.id,
                        result: CmdResult::ok(),
                    };
                    send.write_all(&serde_json::to_vec(&response).unwrap())
                        .await
                        .unwrap();
                    send.finish().unwrap();
                }
            });
        }
        sessions.abort_all();
        while sessions.join_next().await.is_some() {}
    });
    let secret = cet_net::SecretKey::generate();
    let root = TestDir(std::env::temp_dir().join(format!("cet-stdio-{}", secret.public())));
    let directory = std::fs::DirBuilder::new();
    #[cfg(unix)]
    let directory = {
        use std::os::unix::fs::DirBuilderExt;
        let mut directory = directory;
        directory.mode(0o700);
        directory
    };
    directory.create(&root.0).unwrap();
    let peer = root.0.join("peer.json");
    let key = root.0.join("identity.key");
    let token = root.0.join("grant.token");
    private_file(&peer, &serde_json::to_vec(&server.addr()).unwrap());
    let secret_hex: String = secret
        .to_bytes()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    private_file(&key, secret_hex.as_bytes());
    private_file(&token, "0".repeat(64).as_bytes());
    let mut child = TestChild(
        Command::new(env!("CARGO_BIN_EXE_cet"))
            .args(["--peer"])
            .arg(&peer)
            .arg("--mesh-key")
            .arg(&key)
            .arg("--token-file")
            .arg(&token)
            .arg("rpc-stdio")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap(),
    );
    let stdout = child.0.stdout.take().unwrap();
    let (sent, responses) = mpsc::sync_channel(1);
    let reading = std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            let response = line.map(|line| serde_json::from_str::<ApiResponse>(&line).unwrap());
            if sent.send(response).is_err() {
                break;
            }
        }
    });
    let input = child.0.stdin.as_mut().unwrap();
    input
        .write_all(b"{\"id\":\"warm\",\"op\":\"query\",\"query\":{\"type\":\"workspace\"}}\n")
        .unwrap();
    input.flush().unwrap();
    let warm = responses
        .recv_timeout(Duration::from_secs(15))
        .unwrap()
        .unwrap();
    assert_eq!(warm.id, "warm");
    assert!(warm.result.ok);
    input.write_all(
        b"{\"id\":\"write\",\"op\":\"command\",\"command\":{\"type\":\"terminal_write\",\"request\":{\"session_id\":\"pty-1\",\"data_base64\":\"ZWNobyBvbmNlCg==\"}}}\n",
    ).unwrap();
    input.flush().unwrap();
    let written = responses
        .recv_timeout(Duration::from_secs(15))
        .unwrap()
        .unwrap();
    assert_eq!(written.id, "write");
    assert!(
        !written.result.ok,
        "a lost write result must be surfaced, not replayed"
    );
    assert_eq!(written.result.error.unwrap().code, "transport");
    assert_eq!(mutations.load(Ordering::SeqCst), 1);

    drop(child.0.stdin.take());
    assert!(child.0.wait().unwrap().success());
    reading.join().unwrap();
    runtime.block_on(server.close());
    runtime.block_on(serving).unwrap();
}
