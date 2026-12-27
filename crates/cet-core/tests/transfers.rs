use base64::{Engine, prelude::BASE64_STANDARD};
use cet_api::*;
use cet_core::LocalRuntime;
use serde_json::Value;
use std::io::Write;
use std::time::Duration;

fn ok(result: CmdResult) -> Value {
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}
fn approved(core: &LocalRuntime, command: Command) -> Value {
    let pending = ok(core.dispatch(command));
    ok(core.dispatch(Command::Approve {
        id: pending["approval_id"].as_str().unwrap().into(),
    }))
}
fn pod(core: &LocalRuntime, name: &str, quota: f64) -> String {
    approved(
        core,
        Command::CreatePod {
            node_id: core.snapshot().nodes[0].id.clone(),
            name: name.into(),
            location: "managed".into(),
            tier: IsolationTier::T0,
            quota_gb: quota,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .into()
}
fn begin(pod: &str, path: &str, bytes: &[u8]) -> Command {
    Command::BeginUpload {
        pod_id: pod.into(),
        path: path.into(),
        size_bytes: bytes.len() as u64,
        blake3: blake3::hash(bytes).to_hex().to_string(),
        expires_s: 3600,
    }
}
fn chunk(pod: &str, id: &str, offset: u64, bytes: &[u8]) -> Command {
    Command::WriteUploadChunk {
        pod_id: pod.into(),
        transfer_id: id.into(),
        offset,
        data_base64: BASE64_STANDARD.encode(bytes),
    }
}
fn batch(pod: &str, id: &str, offset: u64, chunks: &[&[u8]]) -> Command {
    Command::WriteUploadChunks {
        pod_id: pod.into(),
        transfer_id: id.into(),
        offset,
        data_base64: chunks
            .iter()
            .map(|bytes| BASE64_STANDARD.encode(bytes))
            .collect(),
    }
}
fn complete(pod: &str, id: &str) -> Command {
    Command::CompleteUpload {
        pod_id: pod.into(),
        transfer_id: id.into(),
    }
}
fn transfer(core: &LocalRuntime, pod: &str, id: &str) -> Value {
    ok(core.query(Query::Transfer {
        pod_id: pod.into(),
        transfer_id: id.into(),
    }))
}
fn call(core: &LocalRuntime, token: &str, action: ApiAction) -> CmdResult {
    core.handle(
        ApiRequest {
            id: cet_auth::secret().unwrap(),
            token: token.into(),
            action,
        },
        false,
    )
    .result
}

#[test]
fn binary_resume_discards_unacknowledged_tail_and_publishes_verified_file() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "binary", 1.);
    let bytes: Vec<u8> = (0..(300 * 1024 + 17)).map(|n| (n % 256) as u8).collect();
    let upload = ok(core.dispatch(begin(&pod, "artifact.bin", &bytes)));
    let id = upload["id"].as_str().unwrap().to_owned();
    let first = &bytes[..65536];
    ok(core.dispatch(chunk(&pod, &id, 0, first)));
    assert_eq!(
        ok(core.dispatch(chunk(&pod, &id, 0, first)))["received_bytes"],
        65536
    );
    assert!(!core.dispatch(chunk(&pod, &id, 0, &[99])).ok);
    // A chunk past the acknowledged offset is a pipelining client, not a malformed request: it is
    // flushed and remembered, but the acknowledgement still stops at the gap.
    assert_eq!(
        ok(core.dispatch(chunk(&pod, &id, 65537, &[99])))["received_bytes"],
        65536
    );
    assert!(!core.dispatch(complete(&pod, &id)).ok);
    assert!(
        ok(core.query(Query::Files {
            pod_id: pod.clone(),
            path: "".into()
        }))["entries"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    drop(core);
    let stage = root
        .path()
        .join("pods/.cet-transfers")
        .join(format!("{id}.part"));
    let mut interrupted = std::fs::OpenOptions::new()
        .append(true)
        .open(&stage)
        .unwrap();
    interrupted.write_all(&bytes[65536..131072]).unwrap();
    interrupted.sync_all().unwrap();
    drop(interrupted);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(std::fs::metadata(&stage).unwrap().len(), 65536);
    assert_eq!(transfer(&core, &pod, &id)["received_bytes"], 65536);
    for (index, bytes) in bytes[65536..].chunks(65536).enumerate() {
        ok(core.dispatch(chunk(&pod, &id, ((index + 1) * 65536) as u64, bytes)));
    }
    assert_eq!(
        ok(core.dispatch(complete(&pod, &id)))["status"],
        "completed"
    );
    assert_eq!(
        std::fs::read(root.path().join("pods/binary/artifact.bin")).unwrap(),
        bytes
    );
    assert!(!stage.exists());
    let info = ok(core.query(Query::FileInfo {
        pod_id: pod.clone(),
        path: "artifact.bin".into(),
    }));
    assert_eq!(info["blake3"], upload["blake3"]);
    assert_eq!(info["size_bytes"], bytes.len());
    let tail = ok(core.query(Query::ReadFileChunk {
        pod_id: pod.clone(),
        path: "artifact.bin".into(),
        offset: bytes.len() as u64 - 17,
        limit: 65536,
    }));
    assert_eq!(
        BASE64_STANDARD
            .decode(tail["data_base64"].as_str().unwrap())
            .unwrap(),
        bytes[bytes.len() - 17..]
    );
    assert_eq!(tail["eof"], true);
    assert!(
        !core
            .query(Query::ReadFile {
                pod_id: pod.clone(),
                path: "artifact.bin".into()
            })
            .ok
    );
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(
        ok(core.dispatch(complete(&pod, &id)))["status"],
        "completed"
    );
    let audit = ok(core.query(Query::Audit {
        after: 0,
        limit: 1000,
    }));
    assert_eq!(audit["verified"], true);
    assert!(!audit.to_string().contains(&BASE64_STANDARD.encode(first)));
}

#[test]
fn a_chunk_span_is_answered_once_and_refuses_a_wider_one() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "spans", 1.);
    let size = cet_pod::TRANSFER_CHUNK_BYTES;
    let bytes: Vec<u8> = (0..size * 3 + 7).map(|n| (n % 251) as u8).collect();
    let upload = ok(core.dispatch(begin(&pod, "span.bin", &bytes)));
    let id = upload["id"].as_str().unwrap().to_owned();
    for (index, part) in bytes.chunks(size).enumerate() {
        ok(core.dispatch(chunk(&pod, &id, (index * size) as u64, part)));
    }
    ok(core.dispatch(complete(&pod, &id)));
    let read = |offset: u64, limit: u32, count: u32| {
        core.query(Query::ReadFileChunks {
            pod_id: pod.clone(),
            path: "span.bin".into(),
            offset,
            limit,
            count,
        })
    };
    let span = ok(read(0, size as u32, 4));
    assert_eq!(span["offset"], 0);
    assert_eq!(span["size_bytes"], bytes.len());
    assert_eq!(span["eof"], true);
    let parts = span["data_base64"].as_array().unwrap();
    assert_eq!(parts.len(), 4, "three full chunks and the short tail");
    for (part, expected) in parts.iter().zip(bytes.chunks(size)) {
        assert_eq!(
            BASE64_STANDARD.decode(part.as_str().unwrap()).unwrap(),
            expected
        );
    }
    let middle = ok(read(size as u64, size as u32, 2));
    assert_eq!(middle["eof"], false, "a span that stops short is not EOF");
    assert_eq!(middle["data_base64"].as_array().unwrap().len(), 2);
    // One answer must stay inside a transport frame, so the bounds are enforced, not clamped.
    assert!(
        !read(
            0,
            size as u32,
            cet_pod::TRANSFER_CHUNKS_PER_REQUEST as u32 + 1
        )
        .ok
    );
    assert!(!read(0, size as u32, 0).ok);
    assert!(!read(0, 0, 1).ok);
    assert!(!read(0, size as u32 + 1, 1).ok);
}

#[test]
fn tenants_negotiate_chunk_size_without_gaining_owner_queries() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "caps", 1.);
    let token = approved(
        &core,
        Command::IssueToken {
            name: "agent".into(),
            pod_id: Some(pod.clone()),
            expires_s: 3600,
        },
    );
    let token = token["token"].as_str().unwrap();
    // The listing is exactly what a chunk-capable caller may read, so it is where the CLI learns
    // the peer's limit without needing a capability query of its own.
    let listing = ok(call(
        &core,
        token,
        ApiAction::Query {
            query: Query::Transfers { pod_id: pod },
        },
    ));
    assert_eq!(listing["chunk_bytes"], cet_pod::TRANSFER_CHUNK_BYTES);
    assert_eq!(
        listing["chunks_per_request"],
        cet_pod::TRANSFER_CHUNKS_PER_REQUEST
    );
    assert_eq!(
        listing["write_ahead_bytes"],
        cet_pod::TRANSFER_WRITE_AHEAD_BYTES
    );
    assert_eq!(listing["max_file_bytes"], cet_pod::MAX_TRANSFER_BYTES);
    assert!(
        !call(&core, token, ApiAction::Query { query: Query::Info }).ok,
        "negotiation must not widen Info"
    );
}

#[test]
fn credentials_isolate_uploads_and_revocation_releases_staging() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "scope", 1.);
    let grant = |name: &str, scope: Option<String>| {
        approved(
            &core,
            Command::IssueToken {
                name: name.into(),
                pod_id: scope,
                expires_s: 3600,
            },
        )
    };
    let a = grant("a", Some(pod.clone()));
    let b = grant("b", Some(pod.clone()));
    let viewer = grant("viewer", None);
    let token = a["token"].as_str().unwrap();
    let upload = ok(call(
        &core,
        token,
        ApiAction::Command {
            command: begin(&pod, "private.bin", b"data"),
        },
    ));
    let id = upload["id"].as_str().unwrap();
    let query = Query::Transfer {
        pod_id: pod.clone(),
        transfer_id: id.into(),
    };
    for denied in [
        b["token"].as_str().unwrap(),
        viewer["token"].as_str().unwrap(),
    ] {
        assert!(
            !call(
                &core,
                denied,
                ApiAction::Query {
                    query: query.clone()
                }
            )
            .ok
        );
        assert!(
            !call(
                &core,
                denied,
                ApiAction::Command {
                    command: chunk(&pod, id, 0, b"data")
                }
            )
            .ok
        );
        assert!(
            !call(
                &core,
                denied,
                ApiAction::Command {
                    command: Command::AbortUpload {
                        pod_id: pod.clone(),
                        transfer_id: id.into()
                    }
                }
            )
            .ok
        );
    }
    let list = ok(call(
        &core,
        b["token"].as_str().unwrap(),
        ApiAction::Query {
            query: Query::Transfers {
                pod_id: pod.clone(),
            },
        },
    ));
    assert!(list["transfers"].as_array().unwrap().is_empty());
    assert!(
        core.dispatch(Command::SetPodPaused {
            pod_id: pod.clone(),
            paused: true
        })
        .ok
    );
    assert!(
        !call(
            &core,
            token,
            ApiAction::Command {
                command: chunk(&pod, id, 0, b"data")
            }
        )
        .ok
    );
    assert!(
        core.dispatch(Command::SetPodPaused {
            pod_id: pod.clone(),
            paused: false
        })
        .ok
    );
    assert!(core.dispatch(Command::RecallAll).ok);
    assert!(
        !call(
            &core,
            token,
            ApiAction::Command {
                command: chunk(&pod, id, 0, b"data")
            }
        )
        .ok
    );
    assert!(core.dispatch(Command::ResumeSharing).ok);
    ok(call(
        &core,
        token,
        ApiAction::Command {
            command: chunk(&pod, id, 0, b"data"),
        },
    ));
    ok(core.dispatch(Command::RevokeToken {
        id: a["id"].as_str().unwrap().into(),
    }));
    assert_eq!(transfer(&core, &pod, id)["status"], "aborted");
    assert!(
        !call(
            &core,
            token,
            ApiAction::Command {
                command: complete(&pod, id)
            }
        )
        .ok
    );
    assert_eq!(
        std::fs::read_dir(root.path().join("pods/.cet-transfers"))
            .unwrap()
            .count(),
        0
    );
}

#[test]
fn reservations_bound_disk_and_prevent_quota_shrink_or_conflicting_writes() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let quota_pod = pod(&core, "quota", 1.);
    let mut command = begin(&quota_pod, "large.bin", &[]);
    if let Command::BeginUpload { size_bytes, .. } = &mut command {
        *size_bytes = 999_999_999;
    }
    let upload = ok(core.dispatch(command));
    let id = upload["id"].as_str().unwrap();
    assert!(!core.dispatch(begin(&quota_pod, "other.bin", b"xx")).ok);
    assert!(
        !core
            .dispatch(Command::WriteFile {
                pod_id: quota_pod.clone(),
                path: "text.txt".into(),
                content: "xx".into()
            })
            .ok
    );
    assert!(
        !core
            .dispatch(Command::CreateDirectory {
                pod_id: quota_pod.clone(),
                path: "large.bin".into()
            })
            .ok
    );
    assert!(
        !core
            .dispatch(Command::WriteFile {
                pod_id: quota_pod.clone(),
                path: "large.bin".into(),
                content: "".into()
            })
            .ok
    );
    ok(core.dispatch(Command::AbortUpload {
        pod_id: quota_pod.clone(),
        transfer_id: id.into(),
    }));
    ok(core.dispatch(Command::WriteFile {
        pod_id: quota_pod,
        path: "text.txt".into(),
        content: "xx".into(),
    }));
    let pod2 = pod(&core, "shrink", 2.);
    let mut command = begin(&pod2, "reserved", &[]);
    if let Command::BeginUpload { size_bytes, .. } = &mut command {
        *size_bytes = 1_073_741_824;
    }
    ok(core.dispatch(command));
    let pending = ok(core.dispatch(Command::ResizePod {
        pod_id: pod2,
        quota_gb: 1.,
    }));
    assert!(
        !core
            .dispatch(Command::Approve {
                id: pending["approval_id"].as_str().unwrap().into()
            })
            .ok
    );
}

#[test]
fn publication_retry_recognizes_inode_but_never_overwrites_identical_file() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "publish", 1.);
    let upload = ok(core.dispatch(begin(&pod, "result.bin", b"payload")));
    let id = upload["id"].as_str().unwrap();
    ok(core.dispatch(chunk(&pod, id, 0, b"payload")));
    let stage = root
        .path()
        .join("pods/.cet-transfers")
        .join(format!("{id}.part"));
    let destination = root.path().join("pods/publish/result.bin");
    // Simulate crash after atomic publication but before SQLite completion.
    std::fs::hard_link(&stage, &destination).unwrap();
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(transfer(&core, &pod, id)["status"], "uploading");
    assert_eq!(ok(core.dispatch(complete(&pod, id)))["status"], "completed");
    assert_eq!(std::fs::read(&destination).unwrap(), b"payload");
    let second = ok(core.dispatch(begin(&pod, "collision.bin", b"same")));
    let second = second["id"].as_str().unwrap();
    ok(core.dispatch(chunk(&pod, second, 0, b"same")));
    std::fs::write(root.path().join("pods/publish/collision.bin"), b"same").unwrap();
    assert!(!core.dispatch(complete(&pod, second)).ok);
    let third = ok(core.dispatch(begin(&pod, "bad.bin", b"expected")));
    let third = third["id"].as_str().unwrap();
    ok(core.dispatch(chunk(&pod, third, 0, b"modified")));
    assert!(!core.dispatch(complete(&pod, third)).ok);
    assert!(!root.path().join("pods/publish/bad.bin").exists());
    let empty = ok(core.dispatch(begin(&pod, "empty.bin", &[])));
    assert_eq!(
        ok(core.dispatch(complete(&pod, empty["id"].as_str().unwrap())))["status"],
        "completed"
    );
}

#[test]
fn malformed_chunks_paths_and_limits_never_publish() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "bounds", 1.);
    for path in [
        "../outside",
        "/tmp/escape",
        "x/../escape",
        "x//y",
        "./escape",
        "C:/Windows",
        "x\\y",
    ] {
        assert!(!core.dispatch(begin(&pod, path, b"x")).ok, "{path}");
    }
    let upload = ok(core.dispatch(begin(&pod, "safe.bin", b"x")));
    let id = upload["id"].as_str().unwrap();
    for command in [
        chunk(&pod, id, u64::MAX, b"x"),
        chunk(&pod, id, 0, &[]),
        chunk(&pod, id, 0, &vec![0; cet_pod::TRANSFER_CHUNK_BYTES + 1]),
        Command::WriteUploadChunk {
            pod_id: pod.clone(),
            transfer_id: id.into(),
            offset: 0,
            data_base64: "%%%".into(),
        },
    ] {
        assert!(!core.dispatch(command).ok);
    }
    assert_eq!(transfer(&core, &pod, id)["received_bytes"], 0);
    #[cfg(unix)]
    {
        let outside = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(outside.path(), root.path().join("pods/bounds/link")).unwrap();
        assert!(!core.dispatch(begin(&pod, "link/escape", b"x")).ok);
        assert!(!outside.path().join("escape").exists());
    }
}

#[test]
fn batched_chunks_share_one_acknowledgement_and_keep_retries_safe() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "batch", 1.);
    let size = cet_pod::TRANSFER_CHUNK_BYTES;
    let bytes: Vec<u8> = (0..size * 3 + 7).map(|i| (i % 251) as u8).collect();
    let first = &bytes[..size];
    let second = &bytes[size..size * 2];
    let third = &bytes[size * 2..size * 3];
    let upload = ok(core.dispatch(begin(&pod, "batched.bin", &bytes)));
    let id = upload["id"].as_str().unwrap();
    // One request carries several chunks and one acknowledgement covers all of them.
    assert_eq!(
        ok(core.dispatch(batch(&pod, id, 0, &[first, second])))["received_bytes"],
        (size * 2) as u64
    );
    // A lost acknowledgement is retried as the same batch, which must match the flushed bytes
    // instead of rewriting them.
    assert_eq!(
        ok(core.dispatch(batch(&pod, id, 0, &[first, second])))["received_bytes"],
        (size * 2) as u64
    );
    assert!(!core.dispatch(batch(&pod, id, 0, &[second, first])).ok);
    // A batch may start inside acknowledged bytes as long as the overlap matches; only the tail
    // beyond the acknowledged offset is written and acknowledged.
    assert_eq!(
        ok(core.dispatch(batch(
            &pod,
            id,
            size as u64,
            &[second, third, &bytes[size * 3..]]
        )))["received_bytes"],
        bytes.len() as u64
    );
    assert_eq!(ok(core.dispatch(complete(&pod, id)))["status"], "completed");
    assert_eq!(
        std::fs::read(root.path().join("pods/batch/batched.bin")).unwrap(),
        bytes
    );
}

#[test]
fn malformed_batches_never_advance_or_publish() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "batch-bounds", 1.);
    let size = cet_pod::TRANSFER_CHUNK_BYTES;
    let bytes = vec![7u8; size * 2];
    let upload = ok(core.dispatch(begin(&pod, "bounds.bin", &bytes)));
    let id = upload["id"].as_str().unwrap();
    let one = &bytes[..size];
    for command in [
        batch(&pod, id, 0, &[]),
        batch(&pod, id, 0, &[one, one, one]),
        batch(&pod, id, 0, &[one, &vec![0; size + 1]]),
        batch(&pod, id, 0, &[&[]]),
    ] {
        assert!(!core.dispatch(command).ok);
    }
    let too_many = vec![one; cet_pod::TRANSFER_CHUNKS_PER_REQUEST + 1];
    assert!(!core.dispatch(batch(&pod, id, 0, &too_many)).ok);
    // Bytes far past the frontier are refused: a peer may pipeline, not scatter writes over the
    // whole reservation. The hash never has to match, because nothing is published here.
    let large = ok(core.dispatch(Command::BeginUpload {
        pod_id: pod.clone(),
        path: "sparse.bin".into(),
        size_bytes: 64 * 1024 * 1024,
        blake3: "0".repeat(64),
        expires_s: 3600,
    }));
    let large_id = large["id"].as_str().unwrap().to_owned();
    assert!(
        !core
            .dispatch(chunk(
                &pod,
                &large_id,
                cet_pod::TRANSFER_WRITE_AHEAD_BYTES + 1,
                &[1]
            ))
            .ok
    );
    assert_eq!(transfer(&core, &pod, id)["received_bytes"], 0);
    assert!(!core.dispatch(complete(&pod, id)).ok);
}

#[test]
fn pipelined_batches_are_acknowledged_only_over_a_gap_free_prefix() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "pipeline", 1.);
    let size = cet_pod::TRANSFER_CHUNK_BYTES;
    let bytes: Vec<u8> = (0..size * 3 + 9).map(|n| (n % 251) as u8).collect();
    let upload = ok(core.dispatch(begin(&pod, "pipelined.bin", &bytes)));
    let id = upload["id"].as_str().unwrap().to_owned();
    let parts: Vec<&[u8]> = bytes.chunks(size).collect();
    // Batches three and four are written first, in either order, and neither moves the frontier.
    assert_eq!(
        ok(core.dispatch(batch(&pod, &id, (size * 2) as u64, &[parts[2]])))["received_bytes"],
        0
    );
    assert_eq!(
        ok(core.dispatch(batch(&pod, &id, (size * 3) as u64, &[parts[3]])))["received_bytes"],
        0
    );
    assert!(!core.dispatch(complete(&pod, &id)).ok);
    // The gap closes: one acknowledgement now covers everything already flushed.
    assert_eq!(
        ok(core.dispatch(batch(&pod, &id, 0, &[parts[0], parts[1]])))["received_bytes"],
        bytes.len() as u64
    );
    assert_eq!(
        ok(core.dispatch(complete(&pod, &id)))["status"],
        "completed"
    );
    assert_eq!(
        std::fs::read(root.path().join("pods/pipeline/pipelined.bin")).unwrap(),
        bytes
    );
}

#[test]
fn restart_discards_flushed_bytes_past_the_acknowledged_frontier() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "restart-ahead", 1.);
    let size = cet_pod::TRANSFER_CHUNK_BYTES;
    let bytes: Vec<u8> = (0..size * 2).map(|n| (n % 239) as u8).collect();
    let upload = ok(core.dispatch(begin(&pod, "ahead.bin", &bytes)));
    let id = upload["id"].as_str().unwrap().to_owned();
    // Only the second chunk is written: it reaches the disk but no gap-free prefix covers it, so
    // nothing was ever acknowledged.
    assert_eq!(
        ok(core.dispatch(chunk(&pod, &id, size as u64, &bytes[size..])))["received_bytes"],
        0
    );
    let stage = root
        .path()
        .join("pods/.cet-transfers")
        .join(format!("{id}.part"));
    assert_eq!(std::fs::metadata(&stage).unwrap().len(), (size * 2) as u64);
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(transfer(&core, &pod, &id)["received_bytes"], 0);
    // Recovery truncates to the frontier, so the unacknowledged write is not mistaken for progress.
    assert_eq!(std::fs::metadata(&stage).unwrap().len(), 0);
    for (index, part) in bytes.chunks(size).enumerate() {
        ok(core.dispatch(chunk(&pod, &id, (index * size) as u64, part)));
    }
    assert_eq!(
        ok(core.dispatch(complete(&pod, &id)))["status"],
        "completed"
    );
    assert_eq!(
        std::fs::read(root.path().join("pods/restart-ahead/ahead.bin")).unwrap(),
        bytes
    );
}

#[test]
fn scattered_ahead_writes_are_bounded_but_writing_closer_still_closes_the_gap() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "scatter", 1.);
    let size = cet_pod::TRANSFER_CHUNK_BYTES;
    let bytes: Vec<u8> = (0..size).map(|n| (n % 233) as u8).collect();
    let upload = ok(core.dispatch(begin(&pod, "scattered.bin", &bytes)));
    let id = upload["id"].as_str().unwrap().to_owned();
    // Every other byte, so no two writes are adjacent and each one costs a remembered range.
    let mut refused = 0;
    for offset in (2..size as u64).step_by(2) {
        if !core.dispatch(chunk(&pod, &id, offset, &[7])).ok {
            refused += 1;
        }
        if refused > 0 {
            break;
        }
    }
    assert_eq!(
        refused, 1,
        "the range budget must eventually refuse scattered writes"
    );
    assert_eq!(transfer(&core, &pod, &id)["received_bytes"], 0);
    // Refusal is about distance, not about being ahead: writing next to a remembered range is still
    // accepted even at the budget, and once the frontier is reachable the whole run is acknowledged.
    assert_eq!(
        ok(core.dispatch(chunk(&pod, &id, 1, &[7])))["received_bytes"],
        0
    );
    assert_eq!(
        ok(core.dispatch(chunk(&pod, &id, 0, &[7])))["received_bytes"],
        3
    );
    assert!(!core.dispatch(complete(&pod, &id)).ok);
}

#[test]
fn expired_uploads_are_maintained_and_release_staging_and_reservation() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "ttl", 1.);
    let mut command = begin(&pod, "expires.bin", b"payload");
    if let Command::BeginUpload { expires_s, .. } = &mut command {
        *expires_s = 60;
    }
    let upload = ok(core.dispatch(command));
    let id = upload["id"].as_str().unwrap().to_owned();
    let stage = root
        .path()
        .join("pods/.cet-transfers")
        .join(format!("{id}.part"));
    assert!(stage.is_file());
    assert!(upload["expires_at_ms"].as_i64().unwrap() > upload["created_at_ms"].as_i64().unwrap());

    // 60 seconds is the protocol's minimum TTL. Use the real clock so this
    // covers the same maintenance path used by the daemon tick.
    std::thread::sleep(Duration::from_secs(61));
    core.tick();

    assert_eq!(transfer(&core, &pod, &id)["status"], "expired");
    assert!(!stage.exists());
    let replacement = ok(core.dispatch(begin(&pod, "expires.bin", b"replacement")));
    assert_ne!(replacement["id"], id);
}

#[test]
fn active_and_global_upload_reservations_have_independent_limits() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "limits", 10.);

    let mut active_ids = Vec::new();
    for index in 0..32 {
        let upload = ok(core.dispatch(begin(&pod, &format!("active-{index}.bin"), &[])));
        active_ids.push(upload["id"].as_str().unwrap().to_owned());
    }
    assert!(!core.dispatch(begin(&pod, "active-over-limit.bin", &[])).ok);
    for id in active_ids {
        ok(core.dispatch(Command::AbortUpload {
            pod_id: pod.clone(),
            transfer_id: id,
        }));
    }

    // Staging files are empty, so four 1 GiB reservations exercise the node
    // reservation limit without allocating 4 GiB in the test process.
    let mut large_ids = Vec::new();
    for index in 0..4 {
        let mut command = begin(&pod, &format!("reserved-{index}.bin"), &[]);
        if let Command::BeginUpload { size_bytes, .. } = &mut command {
            *size_bytes = 1_073_741_824;
        }
        let upload = ok(core.dispatch(command));
        large_ids.push(upload["id"].as_str().unwrap().to_owned());
    }
    assert!(
        !core
            .dispatch(begin(&pod, "reserved-over-limit.bin", b"x"))
            .ok
    );
    for id in large_ids {
        ok(core.dispatch(Command::AbortUpload {
            pod_id: pod.clone(),
            transfer_id: id,
        }));
    }
}

#[test]
fn destroying_a_pod_cleans_upload_staging_and_isolates_same_name_rebuild() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let old_pod = pod(&core, "recycled", 1.);
    let old_upload = ok(core.dispatch(begin(&old_pod, "same.bin", b"old")));
    let old_id = old_upload["id"].as_str().unwrap().to_owned();
    let old_stage = root
        .path()
        .join("pods/.cet-transfers")
        .join(format!("{old_id}.part"));
    assert!(old_stage.is_file());

    approved(
        &core,
        Command::DestroyPod {
            pod_id: old_pod.clone(),
        },
    );
    assert!(!old_stage.exists());
    assert!(
        !core
            .query(Query::Transfer {
                pod_id: old_pod.clone(),
                transfer_id: old_id.clone(),
            })
            .ok
    );

    let new_pod = pod(&core, "recycled", 1.);
    assert_eq!(new_pod, old_pod);
    assert_eq!(transfer(&core, &new_pod, &old_id)["status"], "aborted");
    let new_upload = ok(core.dispatch(begin(&new_pod, "same.bin", b"new")));
    let new_id = new_upload["id"].as_str().unwrap().to_owned();
    assert_ne!(new_id, old_id);
    assert!(
        root.path()
            .join("pods/.cet-transfers")
            .join(format!("{new_id}.part"))
            .is_file()
    );
    ok(core.dispatch(Command::AbortUpload {
        pod_id: new_pod,
        transfer_id: new_id,
    }));
}

#[test]
fn rename_and_delete_stay_inside_the_pod_and_never_overwrite() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod = pod(&core, "rename", 1.);
    ok(core.dispatch(Command::CreateDirectory {
        pod_id: pod.clone(),
        path: "docs".into(),
    }));
    for (path, content) in [("docs/a.txt", "a"), ("docs/b.txt", "b")] {
        ok(core.dispatch(Command::WriteFile {
            pod_id: pod.clone(),
            path: path.into(),
            content: content.into(),
        }));
    }
    ok(core.dispatch(Command::RenameFile {
        pod_id: pod.clone(),
        from: "docs/a.txt".into(),
        to: "docs/c.txt".into(),
    }));
    assert_eq!(
        ok(core.query(Query::ReadFile {
            pod_id: pod.clone(),
            path: "docs/c.txt".into(),
        }))["content"],
        "a"
    );
    assert!(
        !core
            .dispatch(Command::RenameFile {
                pod_id: pod.clone(),
                from: "docs/c.txt".into(),
                to: "docs/b.txt".into(),
            })
            .ok,
        "existing destination is refused"
    );
    assert!(
        !core
            .dispatch(Command::RenameFile {
                pod_id: pod.clone(),
                from: "docs/c.txt".into(),
                to: "../escape".into(),
            })
            .ok
    );
    ok(core.dispatch(Command::DeleteFile {
        pod_id: pod.clone(),
        path: "docs/c.txt".into(),
    }));
    assert!(
        !core
            .query(Query::ReadFile {
                pod_id: pod.clone(),
                path: "docs/c.txt".into(),
            })
            .ok
    );
    assert!(
        !core
            .dispatch(Command::DeleteFile {
                pod_id: pod.clone(),
                path: "docs".into(),
            })
            .ok,
        "non-empty directory is refused"
    );
    ok(core.dispatch(Command::DeleteFile {
        pod_id: pod.clone(),
        path: "docs/b.txt".into(),
    }));
    ok(core.dispatch(Command::DeleteFile {
        pod_id: pod,
        path: "docs".into(),
    }));
}
