use cet_api::*;
use cet_core::LocalRuntime;
use serde_json::{Value, json};

fn approved(core: &LocalRuntime, command: Command) -> Value {
    let pending = core.dispatch(command);
    assert!(pending.ok, "{pending:?}");
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let result = core.dispatch(Command::Approve { id });
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}
fn pod(core: &LocalRuntime, name: &str, tier: IsolationTier) -> String {
    approved(
        core,
        Command::CreatePod {
            node_id: core.snapshot().nodes[0].id.clone(),
            name: name.into(),
            location: "managed".into(),
            tier,
            quota_gb: 1.0,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .into()
}
fn api(core: &LocalRuntime, token: &str, id: &str, action: ApiAction) -> CmdResult {
    core.handle(
        ApiRequest {
            id: id.into(),
            token: token.into(),
            action,
        },
        false,
    )
    .result
}
fn spec() -> WasmJobSpec {
    WasmJobSpec {
        module: "(module (func (export \"run\") (result i64) i64.const 42))".into(),
        export: "run".into(),
        fuel: 10000,
        memory_mb: 1,
        inputs: vec![],
        artifact_limit_bytes: 0,
    }
}

#[test]
fn workspace_and_legacy_snapshot_enforce_scope_and_redaction() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let a = pod(&core, "shared", IsolationTier::T1);
    let b = pod(&core, "private", IsolationTier::T0);
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "private-tenant-name".into(),
            pod_id: Some(a.clone()),
            expires_s: 600,
        },
    );
    let viewer = approved(
        &core,
        Command::IssueToken {
            name: "observer".into(),
            pod_id: None,
            expires_s: 600,
        },
    );
    let pending = core.dispatch(Command::ResizePod {
        pod_id: b.clone(),
        quota_gb: 2.0,
    });
    assert!(pending.ok);
    let request = ApiAction::Query {
        query: Query::Workspace,
    };
    let view = api(
        &core,
        tenant["token"].as_str().unwrap(),
        "tenant-workspace",
        request.clone(),
    )
    .data
    .unwrap();
    assert_eq!(view["access"]["role"], "tenant");
    assert_eq!(view["access"]["pod_id"], a);
    let snapshot = &view["snapshot"];
    assert_eq!(snapshot["nodes"][0]["pods"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["nodes"][0]["pods"][0]["id"], a);
    assert!(snapshot["approvals"].as_array().unwrap().is_empty());
    assert!(snapshot["events"].as_array().unwrap().is_empty());
    assert!(
        snapshot["nodes"][0]["pods"][0]["tenants"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(!view.to_string().contains("private-tenant-name"));
    assert!(!view.to_string().contains(&b));
    for query in [Query::Workspace, Query::Snapshot] {
        let value = api(
            &core,
            viewer["token"].as_str().unwrap(),
            "viewer",
            ApiAction::Query { query },
        )
        .data
        .unwrap();
        let value = value.get("snapshot").unwrap_or(&value);
        assert_eq!(value["nodes"][0]["pods"].as_array().unwrap().len(), 2);
        assert!(value["approvals"].as_array().unwrap().is_empty());
        assert!(!value.to_string().contains("private-tenant-name"));
    }
    let info = api(
        &core,
        viewer["token"].as_str().unwrap(),
        "info",
        ApiAction::Query { query: Query::Info },
    )
    .data
    .unwrap();
    assert!(info.get("pod_root").is_none());
    let owner = std::fs::read_to_string(root.path().join("owner.token")).unwrap();
    let view = api(&core, owner.trim(), "owner", request.clone())
        .data
        .unwrap();
    assert_eq!(view["access"]["role"], "owner");
    assert!(!view["snapshot"]["approvals"].as_array().unwrap().is_empty());
    assert!(core.dispatch(Command::RecallAll).ok);
    assert_eq!(
        api(
            &core,
            tenant["token"].as_str().unwrap(),
            "recalled",
            request.clone()
        )
        .error
        .unwrap()
        .code,
        "recalled"
    );
    assert!(core.dispatch(Command::ResumeSharing).ok);
    assert!(
        core.dispatch(Command::RevokeToken {
            id: tenant["id"].as_str().unwrap().into()
        })
        .ok
    );
    assert_eq!(
        api(&core, tenant["token"].as_str().unwrap(), "revoked", request)
            .error
            .unwrap()
            .code,
        "unauthorized"
    );
}
#[test]
fn real_storage_compute_approval_scope_and_restart() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(core.snapshot().nodes.len(), 1);
    // 屏幕采集能力取决于本机是否探测到真实驱动，不能写死平台假设。
    assert_eq!(
        core.info().capabilities.screen_capture,
        cet_display::support().available
    );
    let a = pod(&core, "compute", IsolationTier::T1);
    let b = pod(&core, "storage", IsolationTier::T0);
    let grant = approved(
        &core,
        Command::IssueToken {
            name: "agent".into(),
            pod_id: Some(a.clone()),
            expires_s: 600,
        },
    );
    let token = grant["token"].as_str().unwrap();
    let write = ApiAction::Command {
        command: Command::WriteFile {
            pod_id: a.clone(),
            path: "hello.txt".into(),
            content: "persistent contents".into(),
        },
    };
    assert!(api(&core, token, "write", write.clone()).ok);
    assert!(api(&core, token, "write", write).ok); // same id does not run create_new twice
    assert_eq!(
        api(
            &core,
            token,
            "write",
            ApiAction::Command {
                command: Command::CreateDirectory {
                    pod_id: a.clone(),
                    path: "different".into()
                }
            }
        )
        .error
        .unwrap()
        .code,
        "conflict"
    );
    let denied = api(
        &core,
        token,
        "other-pod",
        ApiAction::Command {
            command: Command::WriteFile {
                pod_id: b,
                path: "leak".into(),
                content: "x".into(),
            },
        },
    );
    assert_eq!(denied.error.unwrap().code, "forbidden");
    assert_eq!(
        api(
            &core,
            token,
            "approval-bypass",
            ApiAction::Command {
                command: Command::Approve { id: "any".into() }
            }
        )
        .error
        .unwrap()
        .code,
        "forbidden"
    );
    assert!(
        !api(
            &core,
            token,
            "escape",
            ApiAction::Query {
                query: Query::ReadFile {
                    pod_id: a.clone(),
                    path: "../owner.token".into()
                }
            }
        )
        .ok
    );
    let job = api(
        &core,
        token,
        "job",
        ApiAction::Command {
            command: Command::SubmitJob {
                pod_id: a.clone(),
                name: "answer".into(),
                spec: spec(),
            },
        },
    );
    assert!(job.ok);
    let job = job.data.unwrap()["job_id"].as_str().unwrap().to_owned();
    core.tick();
    let output = api(
        &core,
        token,
        "output",
        ApiAction::Query {
            query: Query::JobOutput {
                job_id: job.clone(),
            },
        },
    );
    assert_eq!(output.data.unwrap()["output"]["value"], 42);
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(core.snapshot().nodes[0].pods.len(), 2);
    assert_eq!(
        api(
            &core,
            token,
            "read",
            ApiAction::Query {
                query: Query::ReadFile {
                    pod_id: a,
                    path: "hello.txt".into()
                }
            }
        )
        .data
        .unwrap()["content"],
        "persistent contents"
    );
    assert!(
        core.query(Query::Audit {
            after: 0,
            limit: 1000
        })
        .data
        .unwrap()["verified"]
            .as_bool()
            .unwrap()
    );
    let audit = core.query(Query::Audit {
        after: 0,
        limit: 1000,
    });
    assert!(!serde_json::to_string(&audit).unwrap().contains(token));
    assert!(
        !serde_json::to_string(&audit)
            .unwrap()
            .contains("persistent contents")
    );
    assert!(
        core.dispatch(Command::RevokeToken {
            id: grant["id"].as_str().unwrap().into()
        })
        .ok
    );
    assert_eq!(
        api(
            &core,
            token,
            "revoked",
            ApiAction::Query {
                query: Query::JobOutput { job_id: job }
            }
        )
        .error
        .unwrap()
        .code,
        "unauthorized"
    );
}
#[test]
fn pending_commands_are_bound_single_use_and_owner_is_not_remote() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let command = Command::CreatePod {
        node_id: core.snapshot().nodes[0].id.clone(),
        name: "bound".into(),
        location: "managed".into(),
        tier: IsolationTier::T0,
        quota_gb: 1.0,
        net: NetPolicy::None,
    };
    let pending = core.dispatch(command);
    assert!(core.snapshot().nodes[0].pods.is_empty());
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(core.dispatch(Command::Approve { id: id.clone() }).ok);
    assert!(!core.dispatch(Command::Approve { id }).ok);
    let token = std::fs::read_to_string(root.path().join("owner.token")).unwrap();
    let response = core.handle(
        ApiRequest {
            id: "remote-owner".into(),
            token,
            action: ApiAction::Query { query: Query::Info },
        },
        true,
    );
    assert_eq!(response.result.error.unwrap().code, "forbidden");
}
#[test]
fn restart_recall_and_pause_never_replay_work() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let p = pod(&core, "work", IsolationTier::T1);
    assert!(
        core.dispatch(Command::SubmitJob {
            pod_id: p.clone(),
            name: "queued".into(),
            spec: spec()
        })
        .ok
    );
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(core.snapshot().jobs[0].state, JobState::Failed);
    assert!(
        core.dispatch(Command::SubmitJob {
            pod_id: p.clone(),
            name: "cancelled".into(),
            spec: spec()
        })
        .ok
    );
    core.dispatch(Command::RecallAll);
    core.tick();
    assert_eq!(core.snapshot().jobs[1].state, JobState::Cancelled);
    assert!(
        !core
            .dispatch(Command::WriteFile {
                pod_id: p.clone(),
                path: "no".into(),
                content: "no".into()
            })
            .ok
    );
    core.dispatch(Command::ResumeSharing);
    core.dispatch(Command::SetPodPaused {
        pod_id: p.clone(),
        paused: true,
    });
    assert!(
        !core
            .dispatch(Command::SubmitJob {
                pod_id: p,
                name: "paused".into(),
                spec: spec()
            })
            .ok
    );
}

#[test]
fn queued_cancellation_is_terminal_and_queue_capacity_recovers() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "queue", IsolationTier::T1);
    let mut jobs = Vec::new();
    for index in 0..32 {
        let result = core.dispatch(Command::SubmitJob {
            pod_id: pod_id.clone(),
            name: format!("queued-{index}"),
            spec: spec(),
        });
        assert!(result.ok, "{result:?}");
        jobs.push(result.data.unwrap()["job_id"].as_str().unwrap().to_owned());
    }
    assert!(
        !core
            .dispatch(Command::SubmitJob {
                pod_id: pod_id.clone(),
                name: "over-capacity".into(),
                spec: spec(),
            })
            .ok
    );

    assert!(
        core.dispatch(Command::CancelJob {
            job_id: jobs[0].clone(),
        })
        .ok
    );
    let cancelled = core
        .query(Query::JobOutput {
            job_id: jobs[0].clone(),
        })
        .data
        .unwrap();
    assert_eq!(cancelled["job"]["state"], "cancelled");
    assert_eq!(cancelled["output"]["termination"], "cancelled");

    let accepted = core.dispatch(Command::SubmitJob {
        pod_id: pod_id.clone(),
        name: "after-cancel".into(),
        spec: spec(),
    });
    assert!(accepted.ok, "{accepted:?}");
    drop(core);

    let restarted = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(
        restarted
            .query(Query::JobOutput {
                job_id: jobs[0].clone()
            })
            .data
            .unwrap()["output"]["termination"],
        "cancelled"
    );
    assert_eq!(
        restarted
            .snapshot()
            .jobs
            .iter()
            .filter(|job| job.state.is_active())
            .count(),
        0
    );
}

#[test]
fn wasm_resource_failure_finishes_job_and_releases_pod() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "wasm-limits", IsolationTier::T1);
    let mut limited = spec();
    limited.module = "(module
        (memory 16 17)
        (func (export \"run\") (result i64)
            i32.const 1
            memory.grow
            drop
            i64.const 1))"
        .into();
    let submitted = core.dispatch(Command::SubmitJob {
        pod_id: pod_id.clone(),
        name: "memory-grow".into(),
        spec: limited,
    });
    assert!(submitted.ok, "{submitted:?}");
    let job_id = submitted.data.unwrap()["job_id"]
        .as_str()
        .unwrap()
        .to_owned();

    core.tick();
    let output = core.query(Query::JobOutput { job_id }).data.unwrap();
    assert_eq!(output["job"]["state"], "failed");
    assert!(output["output"]["error"].is_string());
    assert_eq!(core.snapshot().nodes[0].pods[0].state, PodState::Ready);

    let next = core.dispatch(Command::SubmitJob {
        pod_id,
        name: "after-trap".into(),
        spec: spec(),
    });
    assert!(next.ok, "{next:?}");
    core.tick();
    assert_eq!(core.snapshot().jobs[1].state, JobState::Succeeded);
}

#[test]
fn wasm_file_input_and_artifact_are_bounded_and_durable() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "wasm-io", IsolationTier::T1);
    assert!(
        core.dispatch(Command::WriteFile {
            pod_id: pod_id.clone(),
            path: "input.bin".into(),
            content: "abc".into(),
        })
        .ok
    );
    let mut io = spec();
    io.inputs = vec![WasmInputSpec {
        path: "input.bin".into(),
        max_bytes: 3,
    }];
    io.artifact_limit_bytes = 3;
    io.module = r#"
        (module
            (import "cet" "input_read" (func $read (param i32 i32 i32 i32) (result i32)))
            (import "cet" "artifact_write" (func $write (param i32 i32) (result i32)))
            (memory (export "memory") 1)
            (func (export "run") (result i64)
                i32.const 0 i32.const 0 i32.const 0 i32.const 3 call $read drop
                i32.const 0 i32.const 3 call $write drop
                i64.const 42))
    "#
    .into();
    let submitted = core.dispatch(Command::SubmitJob {
        pod_id: pod_id.clone(),
        name: "wasm-io".into(),
        spec: io,
    });
    assert!(submitted.ok, "{submitted:?}");
    let job_id = submitted.data.unwrap()["job_id"]
        .as_str()
        .unwrap()
        .to_owned();
    core.tick();
    let output = core.query(Query::JobOutput {
        job_id: job_id.clone(),
    });
    assert_eq!(output.data.as_ref().unwrap()["job"]["state"], "succeeded");
    assert_eq!(output.data.as_ref().unwrap()["output"]["value"], 42);
    assert_eq!(
        output.data.as_ref().unwrap()["output"]["artifact"]["size_bytes"],
        3
    );
    assert_eq!(
        output.data.as_ref().unwrap()["output"]["artifact"]["data_base64"],
        "YWJj"
    );
    assert_eq!(core.snapshot().nodes[0].pods[0].state, PodState::Ready);
    drop(core);
    let restarted = LocalRuntime::open(root.path(), None, 0).unwrap();
    let durable = restarted.query(Query::JobOutput { job_id }).data.unwrap();
    assert_eq!(durable["job"]["state"], "succeeded");
    assert_eq!(durable["output"]["artifact"]["data_base64"], "YWJj");
}

#[test]
fn wasm_input_and_artifact_failures_release_pod_without_partial_output() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "wasm-io-fail", IsolationTier::T1);
    assert!(
        core.dispatch(Command::WriteFile {
            pod_id: pod_id.clone(),
            path: "input.bin".into(),
            content: "abc".into(),
        })
        .ok
    );
    let mut input_too_small = spec();
    input_too_small.inputs = vec![WasmInputSpec {
        path: "input.bin".into(),
        max_bytes: 2,
    }];
    let submitted = core.dispatch(Command::SubmitJob {
        pod_id: pod_id.clone(),
        name: "input-too-large".into(),
        spec: input_too_small,
    });
    assert!(submitted.ok);
    let input_job = submitted.data.unwrap()["job_id"]
        .as_str()
        .unwrap()
        .to_owned();
    core.tick();
    let input_output = core
        .query(Query::JobOutput { job_id: input_job })
        .data
        .unwrap();
    assert_eq!(input_output["job"]["state"], "failed");
    assert!(input_output["output"]["artifact"].is_null());
    assert_eq!(core.snapshot().nodes[0].pods[0].state, PodState::Ready);

    let mut output_too_large = spec();
    output_too_large.artifact_limit_bytes = 2;
    output_too_large.inputs = vec![WasmInputSpec {
        path: "input.bin".into(),
        max_bytes: 3,
    }];
    output_too_large.module = r#"
        (module
            (import "cet" "artifact_write" (func $write (param i32 i32) (result i32)))
            (memory (export "memory") 1)
            (data (i32.const 0) "abc")
            (func (export "run") (result i64)
                i32.const 0 i32.const 3 call $write drop i64.const 1))
    "#
    .into();
    let submitted = core.dispatch(Command::SubmitJob {
        pod_id: pod_id.clone(),
        name: "artifact-too-large".into(),
        spec: output_too_large,
    });
    assert!(submitted.ok);
    let output_job = submitted.data.unwrap()["job_id"]
        .as_str()
        .unwrap()
        .to_owned();
    core.tick();
    let output = core
        .query(Query::JobOutput { job_id: output_job })
        .data
        .unwrap();
    assert_eq!(output["job"]["state"], "failed");
    assert!(output["output"]["artifact"].is_null());
    assert_eq!(core.snapshot().nodes[0].pods[0].state, PodState::Ready);
}

#[test]
fn unsupported_capabilities_and_unsafe_roots_fail_closed() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    for tier in [IsolationTier::T2, IsolationTier::T3] {
        if core.info().capabilities.isolation_tiers.contains(&tier) {
            continue;
        }
        assert!(
            !core
                .dispatch(Command::CreatePod {
                    node_id: core.snapshot().nodes[0].id.clone(),
                    name: "fake".into(),
                    location: "managed".into(),
                    tier,
                    quota_gb: 1.0,
                    net: NetPolicy::None
                })
                .ok
        );
    }
    assert!(
        !core
            .dispatch(Command::SnapshotPod {
                pod_id: "any".into()
            })
            .ok
    );
    assert!(LocalRuntime::open(root.path(), None, 0).is_err());
    let other = tempfile::tempdir().unwrap();
    std::fs::write(other.path().join("personal"), "not CET").unwrap();
    assert!(LocalRuntime::open(other.path(), None, 0).is_err());
    let result = core.query(Query::Info);
    assert_eq!(
        result.data.unwrap()["file_write_mode"],
        json!("create_only")
    );
}

fn native(program: &str, args: &[&str]) -> NativeJobSpec {
    NativeJobSpec {
        program: program.into(),
        args: args.iter().map(|s| (*s).into()).collect(),
        env: Default::default(),
        timeout_s: 10,
        memory_mb: 128,
        network: NetPolicy::None,
    }
}

#[test]
fn native_approval_scope_output_revocation_and_recovery() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    if !core
        .info()
        .capabilities
        .isolation_tiers
        .contains(&IsolationTier::T2)
    {
        return;
    }
    let id = pod(&core, "native", IsolationTier::T2);
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "compute-tenant".into(),
            pod_id: Some(id.clone()),
            expires_s: 600,
        },
    );
    let command = Command::SubmitNativeJob {
        pod_id: id.clone(),
        name: "echo".into(),
        spec: native("/bin/echo", &["native-result"]),
    };
    let pending = api(
        &core,
        tenant["token"].as_str().unwrap(),
        "native-1",
        ApiAction::Command {
            command: command.clone(),
        },
    );
    assert!(pending.ok, "{pending:?}");
    assert!(core.snapshot().jobs.is_empty());
    let approval = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        core.snapshot()
            .approvals
            .iter()
            .find(|a| a.id == approval)
            .unwrap()
            .who,
        tenant["id"].as_str().unwrap()
    );
    assert!(
        !api(
            &core,
            tenant["token"].as_str().unwrap(),
            "self-approve",
            ApiAction::Command {
                command: Command::Approve {
                    id: approval.clone()
                }
            }
        )
        .ok
    );
    let result = core.dispatch(Command::Approve { id: approval });
    assert!(result.ok, "{result:?}");
    let job_id = result.data.unwrap()["job_id"].as_str().unwrap().to_owned();
    assert_eq!(
        core.snapshot().jobs[0].requester,
        tenant["id"].as_str().unwrap()
    );
    core.tick();
    let output = core
        .query(Query::JobOutput {
            job_id: job_id.clone(),
        })
        .data
        .unwrap();
    assert_eq!(output["job"]["state"], "succeeded", "{output}");
    assert_eq!(output["output"]["stdout"], "native-result\n");
    let pending = api(
        &core,
        tenant["token"].as_str().unwrap(),
        "native-2",
        ApiAction::Command { command },
    );
    let approval = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(
        core.dispatch(Command::RevokeToken {
            id: tenant["id"].as_str().unwrap().into()
        })
        .ok
    );
    assert!(!core.dispatch(Command::Approve { id: approval }).ok);
    assert_eq!(core.snapshot().jobs.len(), 1);
    let queued = approved(
        &core,
        Command::SubmitNativeJob {
            pod_id: id,
            name: "never-replay".into(),
            spec: native("/bin/echo", &["do-not-replay"]),
        },
    );
    drop(core);
    let restarted = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(
        restarted.query(Query::JobOutput { job_id }).data.unwrap()["output"]["stdout"],
        "native-result\n"
    );
    assert_eq!(
        restarted
            .query(Query::JobOutput {
                job_id: queued["job_id"].as_str().unwrap().into()
            })
            .data
            .unwrap()["output"]["error"],
        "interrupted_by_restart"
    );
    assert_eq!(
        restarted
            .query(Query::Audit {
                after: 0,
                limit: 1000
            })
            .data
            .unwrap()["verified"],
        true
    );
}

#[test]
fn metrics_report_elapsed_for_running_jobs() {
    use std::{
        sync::Arc,
        time::{Duration, Instant},
    };
    let root = tempfile::tempdir().unwrap();
    let core = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    if !core
        .info()
        .capabilities
        .isolation_tiers
        .contains(&IsolationTier::T2)
    {
        return;
    }
    let id = pod(&core, "metrics", IsolationTier::T2);
    let job = approved(
        &core,
        Command::SubmitNativeJob {
            pod_id: id,
            name: "sleep".into(),
            spec: native("/bin/sleep", &["2"]),
        },
    );
    let job_id = job["job_id"].as_str().unwrap().to_owned();
    let shared = core.clone();
    let worker = std::thread::spawn(move || shared.tick());
    let started = Instant::now();
    while !core
        .snapshot()
        .jobs
        .iter()
        .any(|j| j.id == job_id && j.state == JobState::Running)
    {
        assert!(started.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(10));
    }
    std::thread::sleep(Duration::from_millis(1200));
    // While the worker thread blocks on the job, a metrics tick still runs and
    // must carry the live elapsed time rather than an empty job list.
    core.tick();
    let metrics = core
        .poll_events()
        .into_iter()
        .rev()
        .find_map(|event| match event {
            CoreEvent::Metrics { jobs, .. } => Some(jobs),
            _ => None,
        })
        .expect("a metrics event should have been emitted");
    let running = metrics
        .into_iter()
        .find(|j| j.id == job_id)
        .expect("metrics event should include the running job");
    assert!(running.elapsed_s >= 1, "{running:?}");
    assert_eq!(running.progress, None);
    worker.join().unwrap();
    assert_eq!(
        core.query(Query::JobOutput { job_id }).data.unwrap()["job"]["state"],
        "succeeded"
    );
}

#[test]
fn metrics_report_live_pod_usage_for_running_native_jobs() {
    use std::{
        sync::Arc,
        time::{Duration, Instant},
    };
    let root = tempfile::tempdir().unwrap();
    let core = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    if !core
        .info()
        .capabilities
        .isolation_tiers
        .contains(&IsolationTier::T2)
    {
        return;
    }
    let id = pod(&core, "live-metrics", IsolationTier::T2);
    let job = approved(
        &core,
        Command::SubmitNativeJob {
            pod_id: id.clone(),
            name: "sleep".into(),
            spec: native("/bin/sleep", &["2"]),
        },
    );
    let job_id = job["job_id"].as_str().unwrap().to_owned();
    let shared = core.clone();
    let worker = std::thread::spawn(move || shared.tick());
    let started = Instant::now();
    while !core
        .snapshot()
        .jobs
        .iter()
        .any(|j| j.id == job_id && j.state == JobState::Running)
    {
        assert!(started.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(10));
    }
    // The executor pushes measurements from inside the sandbox progress hook;
    // these are the only Pod readings that exist, so they must be real.
    let sample = 'outer: loop {
        for event in core.poll_events() {
            if let CoreEvent::Metrics { pods, .. } = event
                && let Some(sample) = pods.into_iter().find(|p| p.id == id)
            {
                break 'outer sample;
            }
        }
        assert!(started.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(20));
    };
    assert!(sample.mem_gb > 0.0, "{sample:?}");
    assert!(
        sample.cpu_pct.is_finite() && sample.cpu_pct >= 0.0,
        "{sample:?}"
    );
    assert_eq!(sample.gpu_mem_gb, 0.0);
    // A snapshot poll (which is what a remote viewer receives) must expose the
    // same live reading instead of an unmeasured zero.
    let view = core.snapshot().nodes[0]
        .pods
        .iter()
        .find(|p| p.id == id)
        .cloned()
        .expect("pod in snapshot");
    assert!(view.measured, "{view:?}");
    assert!(view.mem_gb > 0.0, "{view:?}");
    worker.join().unwrap();
    // Once the payload tree is gone the reading is history: the Pod must not
    // keep claiming a live sample.
    let ended = core.snapshot().nodes[0]
        .pods
        .iter()
        .find(|p| p.id == id)
        .cloned()
        .expect("pod in snapshot");
    assert!(!ended.measured, "{ended:?}");
    assert_eq!(
        core.query(Query::JobOutput { job_id }).data.unwrap()["job"]["state"],
        "succeeded"
    );
}

#[test]
fn native_cancel_terminates_worker_and_retains_terminal_state() {
    use std::{
        sync::Arc,
        time::{Duration, Instant},
    };
    let root = tempfile::tempdir().unwrap();
    let core = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    if !core
        .info()
        .capabilities
        .isolation_tiers
        .contains(&IsolationTier::T2)
    {
        return;
    }
    let id = pod(&core, "cancel", IsolationTier::T2);
    let job = approved(
        &core,
        Command::SubmitNativeJob {
            pod_id: id,
            name: "sleep".into(),
            spec: native("/bin/sleep", &["9"]),
        },
    );
    let job_id = job["job_id"].as_str().unwrap().to_owned();
    let shared = core.clone();
    let worker = std::thread::spawn(move || shared.tick());
    let started = Instant::now();
    while core.snapshot().jobs[0].state == JobState::Queued {
        assert!(started.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(
        core.dispatch(Command::CancelJob {
            job_id: job_id.clone()
        })
        .ok
    );
    worker.join().unwrap();
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "cancel must terminate process, not merely hide its result"
    );
    let result = core.query(Query::JobOutput { job_id }).data.unwrap();
    assert_eq!(result["job"]["state"], "cancelled");
    assert_eq!(result["output"]["termination"], "cancelled");
    assert_eq!(core.snapshot().nodes[0].pods[0].state, PodState::Ready);
}

#[test]
fn expired_jobs_are_durable_and_recreated_pods_do_not_inherit_outputs() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let p = pod(&core, "reusable", IsolationTier::T1);
    let grant = approved(
        &core,
        Command::IssueToken {
            name: "short-lived".into(),
            pod_id: Some(p.clone()),
            expires_s: 1,
        },
    );
    let submitted = api(
        &core,
        grant["token"].as_str().unwrap(),
        "expire",
        ApiAction::Command {
            command: Command::SubmitJob {
                pod_id: p.clone(),
                name: "expire".into(),
                spec: spec(),
            },
        },
    );
    assert!(submitted.ok);
    let id = submitted.data.unwrap()["job_id"]
        .as_str()
        .unwrap()
        .to_owned();
    std::thread::sleep(std::time::Duration::from_millis(1100));
    core.tick();
    assert_eq!(core.snapshot().jobs[0].state, JobState::Cancelled);
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(core.snapshot().jobs[0].state, JobState::Cancelled);
    approved(&core, Command::DestroyPod { pod_id: p.clone() });
    let recreated = pod(&core, "reusable", IsolationTier::T1);
    assert_eq!(p, recreated);
    assert!(!core.query(Query::JobOutput { job_id: id }).ok);
    assert!(core.snapshot().jobs.is_empty());
}

#[test]
fn credentials_reject_escape_symlinks_and_insecure_permissions() {
    let root = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    let outside = tempfile::tempdir().unwrap();

    assert!(LocalRuntime::credential(root.path(), "../outside.token").is_err());
    assert!(LocalRuntime::credential(root.path(), "nested/name.token").is_err());

    #[cfg(unix)]
    {
        use std::os::unix::fs::{PermissionsExt, symlink};

        symlink(outside.path(), root.path().join("linked-root")).unwrap();
        assert!(LocalRuntime::credential(&root.path().join("linked-root"), "owner.token").is_err());
        let open_target = tempfile::tempdir().unwrap();
        let open_parent = tempfile::tempdir().unwrap();
        let open_link = open_parent.path().join("runtime-link");
        symlink(open_target.path(), &open_link).unwrap();
        assert!(LocalRuntime::open(&open_link, None, 0).is_err());

        let token = "outside credential contents";
        let outside_file = outside.path().join("outside.token");
        std::fs::write(&outside_file, token).unwrap();
        std::fs::set_permissions(&outside_file, std::fs::Permissions::from_mode(0o600)).unwrap();
        symlink(&outside_file, root.path().join("linked.token")).unwrap();
        assert!(LocalRuntime::credential(root.path(), "linked.token").is_err());
        assert_eq!(std::fs::read_to_string(outside_file).unwrap(), token);
    }

    let credential = LocalRuntime::credential(root.path(), "owner.token").unwrap();
    assert_eq!(credential.len(), 64);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        assert_eq!(
            std::fs::metadata(root.path()).unwrap().permissions().mode() & 0o7777,
            0o700
        );
        let path = root.path().join("owner.token");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o640)).unwrap();
        assert!(LocalRuntime::credential(root.path(), "owner.token").is_err());
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(
            LocalRuntime::credential(root.path(), "owner.token").unwrap(),
            credential
        );
    }
}

#[test]
fn concurrent_credential_creation_publishes_one_complete_value() {
    let root = tempfile::tempdir().unwrap();
    let root = std::sync::Arc::new(root.path().to_path_buf());
    let workers = (0..8)
        .map(|_| {
            let root = root.clone();
            std::thread::spawn(move || LocalRuntime::credential(&root, "mesh.key").unwrap())
        })
        .collect::<Vec<_>>();
    let values = workers
        .into_iter()
        .map(|worker| worker.join().unwrap())
        .collect::<Vec<_>>();
    assert!(values.windows(2).all(|pair| pair[0] == pair[1]));

    let contents = std::fs::read_to_string(root.join("mesh.key")).unwrap();
    assert_eq!(contents, values[0]);
    assert_eq!(contents.len(), 64);
    assert!(
        root.read_dir()
            .unwrap()
            .filter_map(Result::ok)
            .all(|entry| !entry
                .file_name()
                .to_string_lossy()
                .starts_with(".mesh.key.tmp-"))
    );
}

#[test]
fn terminal_pty_lifecycle_approval_and_scope() {
    use base64::Engine;

    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let p_id = pod(&core, "tpod", IsolationTier::T1);
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "tenant1".into(),
            pod_id: Some(p_id.clone()),
            expires_s: 600,
        },
    );
    let other = approved(
        &core,
        Command::IssueToken {
            name: "tenant2".into(),
            pod_id: Some(p_id),
            expires_s: 600,
        },
    );
    let viewer = approved(
        &core,
        Command::IssueToken {
            name: "viewer".into(),
            pod_id: None,
            expires_s: 600,
        },
    );
    let tenant_token = tenant["token"].as_str().unwrap();
    let other_token = other["token"].as_str().unwrap();
    let remote = |token: &str, id: &str, action: ApiAction| {
        core.handle(
            ApiRequest {
                id: id.into(),
                token: token.into(),
                action,
            },
            true,
        )
        .result
    };
    let spec = TerminalOpenSpec {
        program: if cfg!(windows) { "cmd.exe" } else { "/bin/sh" }.into(),
        args: vec![],
        cwd: None,
        cols: 80,
        rows: 24,
    };

    let viewer_open = remote(
        viewer["token"].as_str().unwrap(),
        "terminal-viewer-open",
        ApiAction::Command {
            command: Command::TerminalOpen { spec: spec.clone() },
        },
    );
    assert_eq!(viewer_open.error.unwrap().code, "forbidden");

    let pending = remote(
        tenant_token,
        "terminal-tenant-open",
        ApiAction::Command {
            command: Command::TerminalOpen { spec: spec.clone() },
        },
    );
    assert!(pending.ok, "{pending:?}");
    assert_eq!(pending.data.as_ref().unwrap()["status"], "pending_approval");
    let approval_id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let opened = core.dispatch(Command::Approve { id: approval_id });
    assert!(opened.ok, "{opened:?}");
    let session_id = opened.data.unwrap()["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let own_sessions = remote(
        tenant_token,
        "terminal-own-list",
        ApiAction::Query {
            query: Query::TerminalList,
        },
    );
    assert_eq!(
        own_sessions.data.unwrap()["sessions"][0]["session_id"],
        session_id
    );
    let other_sessions = remote(
        other_token,
        "terminal-other-list",
        ApiAction::Query {
            query: Query::TerminalList,
        },
    );
    assert!(
        other_sessions.data.unwrap()["sessions"]
            .as_array()
            .unwrap()
            .is_empty()
    );

    for action in [
        ApiAction::Query {
            query: Query::TerminalRead {
                request: TerminalReadRequest {
                    session_id: session_id.clone(),
                    max_bytes: 4096,
                },
            },
        },
        ApiAction::Query {
            query: Query::TerminalStatus {
                request: TerminalSessionRequest {
                    session_id: session_id.clone(),
                },
            },
        },
        ApiAction::Command {
            command: Command::TerminalClose {
                request: TerminalSessionRequest {
                    session_id: session_id.clone(),
                },
            },
        },
    ] {
        let denied = remote(other_token, "terminal-other-denied", action);
        assert_eq!(denied.error.unwrap().code, "forbidden");
    }

    let written = remote(
        tenant_token,
        "terminal-tenant-write",
        ApiAction::Command {
            command: Command::TerminalWrite {
                request: TerminalWriteRequest {
                    session_id: session_id.clone(),
                    data_base64: base64::prelude::BASE64_STANDARD.encode(if cfg!(windows) {
                        "echo tenant-^ok\r"
                    } else {
                        "printf 'tenant-%s\\n' ok\n"
                    }),
                },
            },
        },
    );
    assert!(written.ok, "{written:?}");
    let mut output = Vec::new();
    for attempt in 0..40 {
        let read = remote(
            tenant_token,
            &format!("terminal-tenant-read-{attempt}"),
            ApiAction::Query {
                query: Query::TerminalRead {
                    request: TerminalReadRequest {
                        session_id: session_id.clone(),
                        max_bytes: 4096,
                    },
                },
            },
        );
        assert!(read.ok, "{read:?}");
        let data = read.data.unwrap();
        output.extend(
            base64::prelude::BASE64_STANDARD
                .decode(data["data_base64"].as_str().unwrap())
                .unwrap(),
        );
        if String::from_utf8_lossy(&output).contains("tenant-ok") {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
    assert!(String::from_utf8_lossy(&output).contains("tenant-ok"));

    let status = core.query(Query::TerminalStatus {
        request: TerminalSessionRequest {
            session_id: session_id.clone(),
        },
    });
    assert!(status.ok, "{status:?}");
    let resized = core.dispatch(Command::TerminalResize {
        request: TerminalResizeRequest {
            session_id: session_id.clone(),
            cols: 120,
            rows: 40,
        },
    });
    assert!(resized.ok, "{resized:?}");

    let revoked = core.dispatch(Command::RevokeToken {
        id: tenant["id"].as_str().unwrap().into(),
    });
    assert!(revoked.ok, "{revoked:?}");
    let after_revoke = remote(
        tenant_token,
        "terminal-after-revoke",
        ApiAction::Query {
            query: Query::TerminalRead {
                request: TerminalReadRequest {
                    session_id: session_id.clone(),
                    max_bytes: 4096,
                },
            },
        },
    );
    assert_eq!(after_revoke.error.unwrap().code, "unauthorized");
    let removed = core.query(Query::TerminalStatus {
        request: TerminalSessionRequest {
            session_id: session_id.clone(),
        },
    });
    assert_eq!(removed.error.unwrap().code, "forbidden");

    let pending_other = remote(
        other_token,
        "terminal-other-open",
        ApiAction::Command {
            command: Command::TerminalOpen { spec: spec.clone() },
        },
    );
    let other_approval = pending_other.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let other_session = core
        .dispatch(Command::Approve { id: other_approval })
        .data
        .unwrap()["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let recalled = core.dispatch(Command::RecallAll);
    assert!(recalled.ok);
    let removed_other = core.query(Query::TerminalStatus {
        request: TerminalSessionRequest {
            session_id: other_session,
        },
    });
    assert_eq!(removed_other.error.unwrap().code, "forbidden");

    let owner_pending = core.dispatch(Command::TerminalOpen { spec });
    let owner_approval = owner_pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let owner_session = core
        .dispatch(Command::Approve { id: owner_approval })
        .data
        .unwrap()["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let closed = core.dispatch(Command::TerminalClose {
        request: TerminalSessionRequest {
            session_id: owner_session,
        },
    });
    assert!(closed.ok, "{closed:?}");
}

#[test]
fn remote_view_requires_approval_and_isolates_sessions() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "view", IsolationTier::T0);
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "viewer".into(),
            pod_id: Some(pod_id.clone()),
            expires_s: 600,
        },
    );
    let other = approved(
        &core,
        Command::IssueToken {
            name: "other".into(),
            pod_id: Some(pod_id),
            expires_s: 600,
        },
    );
    let remote = |token: &str, id: &str, action: ApiAction| {
        core.handle(
            ApiRequest {
                id: id.into(),
                token: token.into(),
                action,
            },
            true,
        )
        .result
    };
    let pending = remote(
        tenant["token"].as_str().unwrap(),
        "view-open",
        ApiAction::Command {
            command: Command::RemoteViewOpen,
        },
    );
    assert!(pending.ok, "{pending:?}");
    let approval = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let approved_view = core.dispatch(Command::Approve {
        id: approval.clone(),
    });
    let screen_available =
        core.query(Query::Info).data.unwrap()["core"]["capabilities"]["screen_capture"]
            .as_bool()
            .unwrap();
    if !screen_available {
        assert!(!approved_view.ok);
        return;
    }
    assert!(approved_view.ok, "{approved_view:?}");
    let session_id = approved_view.data.unwrap()["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let own = remote(
        tenant["token"].as_str().unwrap(),
        "view-own",
        ApiAction::Query {
            query: Query::RemoteViewList,
        },
    );
    let own = own.data.unwrap();
    assert_eq!(own["sessions"][0]["session_id"], session_id);
    assert_eq!(own["sessions"][0]["approval_id"], approval);
    let other_list = remote(
        other["token"].as_str().unwrap(),
        "view-other",
        ApiAction::Query {
            query: Query::RemoteViewList,
        },
    );
    assert!(
        other_list.data.unwrap()["sessions"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let denied = remote(
        other["token"].as_str().unwrap(),
        "view-other-frame",
        ApiAction::Query {
            query: Query::RemoteViewFrame {
                request: RemoteViewFrameRequest {
                    display_id: None,
                    session_id: session_id.clone(),
                    max_bytes: 1000,
                },
            },
        },
    );
    assert_eq!(denied.error.unwrap().code, "forbidden");

    let revoked = core.dispatch(Command::RevokeToken {
        id: tenant["id"].as_str().unwrap().into(),
    });
    assert!(revoked.ok);
    assert!(
        remote(
            tenant["token"].as_str().unwrap(),
            "view-after-revoke",
            ApiAction::Query {
                query: Query::RemoteViewList,
            },
        )
        .error
        .unwrap()
        .code
            == "unauthorized"
    );
    let removed = core.query(Query::RemoteViewFrame {
        request: RemoteViewFrameRequest {
            display_id: None,
            session_id,
            max_bytes: 1000,
        },
    });
    assert_eq!(removed.error.unwrap().code, "forbidden");
}

/// Controlling a machine is a separate decision from watching it. Only harmless
/// events (a zero scroll, which injects nothing on X11 and nothing visible
/// elsewhere) are delivered, so this test never moves a developer's pointer.
#[test]
fn remote_input_needs_its_own_approval_and_never_outlives_the_session() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "ctl", IsolationTier::T0);
    let issue = |name: &str, pod: Option<String>| {
        approved(
            &core,
            Command::IssueToken {
                name: name.into(),
                pod_id: pod,
                expires_s: 600,
            },
        )
    };
    let tenant = issue("controller", Some(pod_id.clone()));
    let other = issue("other", Some(pod_id));
    let viewer = issue("viewer", None);
    let call = |token: &str, id: &str, command: Command| {
        core.handle(
            ApiRequest {
                id: id.into(),
                token: token.into(),
                action: ApiAction::Command { command },
            },
            true,
        )
        .result
    };
    let caps = &core.query(Query::Info).data.unwrap()["core"]["capabilities"];
    let (screen, input) = (
        caps["screen_capture"].as_bool().unwrap(),
        caps["input_injection"].as_bool().unwrap(),
    );
    if !screen {
        return; // No session can be opened here; remote_view_* tests cover that.
    }
    let tenant_token = tenant["token"].as_str().unwrap();

    let pending = call(tenant_token, "open", Command::RemoteViewOpen);
    let session_id = approved_id(&core, pending)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let scroll = |count: usize| RemoteInputRequest {
        session_id: session_id.clone(),
        events: vec![InputEvent::Scroll { dx: 0, dy: 0 }; count],
    };

    // Watching a screen never grants control.
    let early = call(
        tenant_token,
        "early",
        Command::RemoteInput { request: scroll(1) },
    );
    assert_eq!(early.error.as_ref().unwrap().code, "forbidden", "{early:?}");

    // A viewer cannot even ask.
    let viewer_enable = call(
        viewer["token"].as_str().unwrap(),
        "viewer-enable",
        Command::RemoteInputEnable {
            request: RemoteViewSessionRequest {
                session_id: session_id.clone(),
            },
        },
    );
    assert_eq!(viewer_enable.error.unwrap().code, "forbidden");

    let enable = |id: &str| {
        call(
            tenant_token,
            id,
            Command::RemoteInputEnable {
                request: RemoteViewSessionRequest {
                    session_id: session_id.clone(),
                },
            },
        )
    };
    if !input {
        // Refused up front: the owner is never asked to approve the impossible.
        let refused = enable("enable-unavailable");
        assert!(!refused.ok);
        assert!(
            refused.error.unwrap().message.contains("unavailable"),
            "must say why"
        );
        return;
    }

    let pending = enable("enable");
    assert!(pending.ok, "{pending:?}");
    // Still forbidden until the host approves.
    let before = call(
        tenant_token,
        "before-approval",
        Command::RemoteInput { request: scroll(1) },
    );
    assert_eq!(before.error.unwrap().code, "forbidden");
    let enabled = approved_id(&core, pending);
    assert_eq!(enabled["input_enabled"], true);

    // Another credential cannot drive someone else's session.
    let hijack = call(
        other["token"].as_str().unwrap(),
        "hijack",
        Command::RemoteInput { request: scroll(1) },
    );
    assert_eq!(hijack.error.unwrap().code, "forbidden");

    // Bounds: too many events, and a key outside the allowlist.
    let too_many = call(
        tenant_token,
        "too-many",
        Command::RemoteInput {
            request: scroll(65),
        },
    );
    assert_eq!(too_many.error.unwrap().code, "invalid_request");
    let bad_key = call(
        tenant_token,
        "bad-key",
        Command::RemoteInput {
            request: RemoteInputRequest {
                session_id: session_id.clone(),
                events: vec![InputEvent::Key {
                    key: "F13".into(),
                    pressed: true,
                }],
            },
        },
    );
    assert_eq!(bad_key.error.unwrap().code, "invalid_request");

    let ok = call(
        tenant_token,
        "ok",
        Command::RemoteInput { request: scroll(1) },
    );
    assert!(ok.ok, "{ok:?}");
    assert_eq!(ok.data.unwrap()["delivered"], 1);

    // Flooding is rate limited per session.
    let mut limited = false;
    for n in 0..14 {
        let r = call(
            tenant_token,
            &format!("flood-{n}"),
            Command::RemoteInput {
                request: scroll(64),
            },
        );
        if let Some(error) = r.error {
            assert_eq!(error.code, "rate_limited", "{error:?}");
            limited = true;
            break;
        }
    }
    assert!(limited, "600 events/second must be enforced");

    // Closing records totals, never content, and the audit chain stays valid.
    let close = call(
        tenant_token,
        "close",
        Command::RemoteViewClose {
            request: RemoteViewSessionRequest {
                session_id: session_id.clone(),
            },
        },
    );
    assert!(close.ok, "{close:?}");
    let audit = core.query(Query::Audit {
        after: 0,
        limit: 1000,
    });
    let text = serde_json::to_string(&audit).unwrap();
    assert!(text.contains("\"remote_input\""), "{text}");
    assert!(text.contains("\"closed\""));
    assert!(audit.data.unwrap()["verified"].as_bool().unwrap());
    let after = call(
        tenant_token,
        "after-close",
        Command::RemoteInput { request: scroll(1) },
    );
    assert!(!after.ok, "a closed session accepts nothing");
}

fn approved_id(core: &LocalRuntime, pending: CmdResult) -> Value {
    assert!(pending.ok, "{pending:?}");
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let result = core.dispatch(Command::Approve { id });
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}

fn capsule_command(name: &str, peer: &str, ttl_s: u64) -> Command {
    Command::CreateCapsule {
        name: name.into(),
        peer_id: peer.into(),
        ttl_s,
        quota_gb: 1.0,
    }
}

/// Redeem a capsule's short code the way a friend's device would and return the
/// bearer token they now hold.
fn join_capsule(core: &LocalRuntime, peer: &str, code: &str) -> String {
    let token = cet_auth::secret().unwrap();
    let redeemed = core.redeem_pairing(
        peer,
        PairRequest {
            invitation_id: String::new(),
            secret: String::new(),
            token: token.clone(),
            short_code: Some(code.into()),
        },
    );
    assert!(redeemed.ok, "{redeemed:?}");
    token
}

#[test]
fn a_capsule_is_one_approval_and_destroys_itself_with_everything_in_it() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);

    // One approval makes the Pod, the invitation and the deadline.
    // The prompt says exactly what is being granted, for how long, and to whom.
    let pending = core.dispatch(capsule_command("gift", &peer, 7200));
    let approval_id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let shown = core
        .snapshot()
        .approvals
        .into_iter()
        .find(|a| a.id == approval_id)
        .unwrap();
    assert_eq!(shown.target, "gift");
    assert!(shown.impact.contains("2 小时"), "{}", shown.impact);
    assert!(shown.impact.contains(&peer[..12]), "{}", shown.impact);
    assert!(shown.impact.contains("自动销毁"), "{}", shown.impact);
    assert!(core.dispatch(Command::Reject { id: approval_id }).ok);

    let made = approved(&core, capsule_command("gift", &peer, 2));
    let pod_id = made["pod_id"].as_str().unwrap().to_owned();
    let code = made["short_code"].as_str().unwrap().to_owned();
    assert!(
        made.get("invitation").is_none(),
        "only the short code is handed out: {made}"
    );
    let snapshot = core.snapshot();
    let pod = snapshot.nodes[0]
        .pods
        .iter()
        .find(|p| p.id == pod_id)
        .unwrap();
    assert_eq!(
        pod.tier,
        IsolationTier::T1,
        "a shared link never gets native code"
    );
    assert!(pod.expires_at_ms.unwrap() > 0);
    assert!(
        !core.admits_peer(&peer),
        "no access before the friend redeems"
    );

    // The friend redeems and works inside the Pod.
    let token = join_capsule(&core, &peer, &code);
    assert!(core.admits_peer(&peer));
    let wrote = api(
        &core,
        &token,
        "write",
        ApiAction::Command {
            command: Command::WriteFile {
                pod_id: pod_id.clone(),
                path: "hello.txt".into(),
                content: "from a friend".into(),
            },
        },
    );
    assert!(wrote.ok, "{wrote:?}");
    let queued = api(
        &core,
        &token,
        "job",
        ApiAction::Command {
            command: Command::SubmitJob {
                pod_id: pod_id.clone(),
                name: "pending".into(),
                spec: spec(),
            },
        },
    );
    assert!(queued.ok, "{queued:?}");
    let dir = core.snapshot().nodes[0]
        .pods
        .iter()
        .find(|p| p.id == pod_id)
        .map(|p| p.name.clone())
        .unwrap();
    let pod_dir = root.path().join("pods").join(&dir);
    let pod_dir = if pod_dir.exists() {
        pod_dir
    } else {
        // The managed root is chosen by the runtime; find the directory by name.
        std::fs::read_dir(root.path())
            .unwrap()
            .flatten()
            .map(|e| e.path().join(&dir))
            .find(|p| p.exists())
            .expect("pod directory")
    };
    assert!(pod_dir.join("hello.txt").exists());

    // Time runs out: everything goes, including access and the queued job.
    std::thread::sleep(std::time::Duration::from_millis(2300));
    core.tick();
    let after = core.snapshot();
    assert!(
        after.nodes[0].pods.iter().all(|p| p.id != pod_id),
        "Pod gone"
    );
    assert!(after.jobs.iter().all(|j| j.pod_id != pod_id), "jobs gone");
    assert!(!pod_dir.exists(), "files gone from disk");
    assert!(!core.admits_peer(&peer), "friend's access revoked");
    let denied = api(
        &core,
        &token,
        "after",
        ApiAction::Query {
            query: Query::Workspace,
        },
    );
    assert!(!denied.ok, "the token no longer works: {denied:?}");

    // The destruction is on the record, and the chain is still valid.
    let audit = core.query(Query::Audit {
        after: 0,
        limit: 1000,
    });
    let text = serde_json::to_string(&audit).unwrap();
    assert!(text.contains("capsule.expired"), "{text}");
    assert!(audit.data.unwrap()["verified"].as_bool().unwrap());
}

#[test]
fn an_expired_capsule_is_unusable_even_before_the_next_tick() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "cd".repeat(32);
    let made = approved(&core, capsule_command("brief", &peer, 1));
    let token = join_capsule(&core, &peer, made["short_code"].as_str().unwrap());
    std::thread::sleep(std::time::Duration::from_millis(1300));
    // No tick: the request itself must observe the deadline.
    let late = api(
        &core,
        &token,
        "late",
        ApiAction::Command {
            command: Command::WriteFile {
                pod_id: made["pod_id"].as_str().unwrap().into(),
                path: "late.txt".into(),
                content: "too late".into(),
            },
        },
    );
    assert!(!late.ok, "{late:?}");
    // The owner's next request also sweeps expired capsules; no tick is needed.
    assert!(core.query(Query::Info).ok);
    assert!(
        core.snapshot().nodes[0]
            .pods
            .iter()
            .all(|p| p.name != "brief")
    );
}

#[test]
fn capsule_parameters_are_checked_before_the_owner_is_asked() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ef".repeat(32);
    pod(&core, "taken", IsolationTier::T0);
    for (label, command) in [
        ("zero lifetime", capsule_command("a", &peer, 0)),
        ("eight days", capsule_command("a", &peer, 8 * 86400)),
        ("bad peer", capsule_command("a", "not-hex", 60)),
        (
            "uppercase peer",
            capsule_command("a", &peer.to_uppercase(), 60),
        ),
        ("empty name", capsule_command(" ", &peer, 60)),
        ("name in use", capsule_command("taken", &peer, 60)),
        (
            "negative quota",
            Command::CreateCapsule {
                name: "q".into(),
                peer_id: peer.clone(),
                ttl_s: 60,
                quota_gb: -1.0,
            },
        ),
        (
            "huge quota",
            Command::CreateCapsule {
                name: "q".into(),
                peer_id: peer.clone(),
                ttl_s: 60,
                quota_gb: 1000.0,
            },
        ),
    ] {
        let result = core.dispatch(command);
        assert!(!result.ok, "{label} must be refused: {result:?}");
        assert!(
            result.data.is_none_or(|d| d.get("approval_id").is_none()),
            "{label}: no approval may be created for an impossible request"
        );
    }
    assert!(core.snapshot().approvals.is_empty());
}

#[test]
fn capsules_survive_a_restart_and_expire_while_the_node_was_off() {
    let root = tempfile::tempdir().unwrap();
    let peer = "12".repeat(32);
    let (kept, short_lived) = {
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let kept = approved(&core, capsule_command("long", &peer, 3600))["pod_id"]
            .as_str()
            .unwrap()
            .to_owned();
        let short = approved(&core, capsule_command("short", &"34".repeat(32), 1))["pod_id"]
            .as_str()
            .unwrap()
            .to_owned();
        (kept, short)
    };
    std::thread::sleep(std::time::Duration::from_millis(1300));
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    core.tick();
    let pods: Vec<String> = core.snapshot().nodes[0]
        .pods
        .iter()
        .map(|p| p.id.clone())
        .collect();
    assert!(pods.contains(&kept), "the long capsule is still there");
    assert!(
        !pods.contains(&short_lived),
        "expiry caught up after the restart"
    );
    let long = core.snapshot().nodes[0]
        .pods
        .iter()
        .find(|p| p.id == kept)
        .cloned()
        .unwrap();
    assert!(long.expires_at_ms.is_some(), "the deadline is persisted");
}

#[test]
fn only_the_owner_can_make_a_capsule() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pod_id = pod(&core, "base", IsolationTier::T1);
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "t".into(),
            pod_id: Some(pod_id),
            expires_s: 600,
        },
    );
    let attempt = api(
        &core,
        tenant["token"].as_str().unwrap(),
        "capsule",
        ApiAction::Command {
            command: capsule_command("sneaky", &"56".repeat(32), 60),
        },
    );
    assert_eq!(attempt.error.unwrap().code, "forbidden");
}

fn ready_hw_profile(core: &LocalRuntime) -> Value {
    let query: Query = serde_json::from_value(json!({"type":"hw_profile"})).unwrap();
    let started = std::time::Instant::now();
    loop {
        let result = core.query(query.clone());
        assert!(result.ok, "{result:?}");
        let data = result.data.unwrap();
        if data["state"] == "ready" {
            return data;
        }
        assert_eq!(data["state"], "probing");
        assert!(started.elapsed() < std::time::Duration::from_secs(10));
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

#[test]
fn hw_profile_query_reports_real_cpu_and_memory() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let data = ready_hw_profile(&core);
    assert!(data["profile"]["cpu"]["logical_threads"].as_u64().unwrap() >= 1);
    assert!(data["profile"]["mem"]["total_bytes"].as_u64().unwrap() > 0);
}

#[test]
fn capabilities_gpu_matches_the_probe() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let data = ready_hw_profile(&core);
    let has_gpu = !data["profile"]["gpus"].as_array().unwrap().is_empty();
    assert_eq!(core.info().capabilities.gpu, has_gpu);
    assert_eq!(
        core.query(Query::Workspace).data.unwrap()["core"]["capabilities"]["gpu"],
        has_gpu
    );
    assert_eq!(
        core.query(Query::Info).data.unwrap()["core"]["capabilities"]["gpu"],
        has_gpu
    );
    let expected_total = data["profile"]["gpus"][0]["memory_total_bytes"]["value"]
        .as_f64()
        .map(|bytes| bytes / 1e9);
    assert_eq!(core.snapshot().nodes[0].gpu_mem_total_gb, expected_total);
}

#[test]
fn demo_mode_is_not_affected() {
    let demo = cet_core::demo::Engine::new(cet_core::demo::Config {
        tick_ms: 0,
        seed: 7,
    });
    let before = demo.info().capabilities.gpu;
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let _ = ready_hw_profile(&core);
    assert_eq!(demo.info().capabilities.gpu, before);
}

#[test]
fn peer_catalog_rejects_owner_credentials_and_duplicate_nodes() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("peers.json");
    let address = cet_net::EndpointAddr::new(cet_net::SecretKey::generate().public());
    let token = "22".repeat(32);
    let entry = json!({
        "node_id": "node-a",
        "address": address,
        "credential": {"kind": "scoped", "token": token}
    });
    std::fs::write(
        &path,
        serde_json::to_vec(&json!({"peers": [entry.clone()]})).unwrap(),
    )
    .unwrap();
    let catalog = cet_core::PeerCatalog::load(&path).unwrap();
    let route = catalog.resolve("node-a").unwrap();
    assert_eq!(route.scoped_token(), "22".repeat(32));
    assert!(!format!("{route:?}").contains(&"22".repeat(32)));
    assert!(catalog.resolve("missing").is_err());

    std::fs::write(
        &path,
        serde_json::to_vec(&json!({"peers": [entry.clone(), entry.clone()]})).unwrap(),
    )
    .unwrap();
    assert!(cet_core::PeerCatalog::load(&path).is_err());

    let mut owner = entry;
    owner["credential"]["kind"] = json!("owner");
    std::fs::write(
        &path,
        serde_json::to_vec(&json!({"peers": [owner]})).unwrap(),
    )
    .unwrap();
    assert!(cet_core::PeerCatalog::load(&path).is_err());
}

#[test]
fn cluster_dtos_reject_content_fields_and_bound_shard_reads() {
    let with_prompt = json!({
        "type": "cluster_plan",
        "model_id": "model",
        "sensitivity": "private",
        "prompt": "CONTENT-MARKER"
    });
    assert!(serde_json::from_value::<Command>(with_prompt).is_err());
    let command = Command::ClusterPlan {
        model_id: "model".into(),
        sensitivity: "private".into(),
        devices: Vec::new(),
        cuts: None,
    };
    let encoded = serde_json::to_string(&command).unwrap();
    assert!(!encoded.contains("prompt"));
    assert!(!encoded.contains("messages"));
    assert!(!encoded.contains("token_history"));
    assert!(
        serde_json::from_value::<Query>(json!({
            "type": "model_shard",
            "model_id": "model",
            "shard_id": "01",
            "offset": 0,
            "limit": 1048577
        }))
        .is_err()
    );
}

#[test]
fn demo_cluster_commands_are_explicitly_unsupported() {
    let demo = cet_core::demo::Engine::new(cet_core::demo::Config {
        tick_ms: 0,
        seed: 7,
    });
    for command in [
        Command::ClusterPlan {
            model_id: "model".into(),
            sensitivity: "private".into(),
            devices: Vec::new(),
            cuts: None,
        },
        Command::ClusterStart {
            plan_id: "plan".into(),
            alternative: None,
        },
        Command::ClusterStop {
            run_id: "run".into(),
            drain_seconds: 0,
        },
    ] {
        let result = demo.dispatch(command);
        assert_eq!(result.error.unwrap().code, "unsupported");
    }
}

#[test]
fn tenant_permissions_are_scoped_durable_and_invalidate_pending_work() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let a = pod(&core, "access", IsolationTier::T1);
    let b = pod(&core, "other", IsolationTier::T0);
    let issue = || {
        approved(
            &core,
            Command::IssueToken {
                name: "same".into(),
                pod_id: Some(a.clone()),
                expires_s: 600,
            },
        )
    };
    let first = issue();
    let second = issue();
    let token = first["token"].as_str().unwrap();
    let set = |pod_id: &str, permissions: TenantPermissions| Command::SetTenantPermissions {
        grant_id: first["id"].as_str().unwrap().into(),
        pod_id: pod_id.into(),
        permissions,
        expected: Some(TenantPermissions::operator()),
    };
    let readonly = TenantPermissions::read_only();
    let cmd = |command| ApiAction::Command { command };
    let query = |query| ApiAction::Query { query };
    let write = cmd(Command::WriteFile {
        pod_id: a.clone(),
        path: "from-second".into(),
        content: "OK".into(),
    });
    assert!(!api(&core, token, "self-change", cmd(set(&a, readonly.clone()))).ok);
    assert!(!core.dispatch(set(&b, readonly.clone())).ok);
    assert!(
        !core
            .dispatch(set(
                &a,
                TenantPermissions {
                    input: true,
                    ..readonly.clone()
                }
            ))
            .ok
    );
    let terminal = cmd(Command::TerminalOpen {
        spec: TerminalOpenSpec {
            program: "/bin/sh".into(),
            args: vec![],
            cwd: None,
            cols: 80,
            rows: 24,
        },
    });
    let pending = api(&core, token, "before", terminal.clone());
    assert!(core.dispatch(set(&a, readonly.clone())).ok);
    assert!(!core.dispatch(set(&a, TenantPermissions::operator())).ok);
    if pending.ok {
        assert!(
            !core
                .dispatch(Command::Approve {
                    id: pending.data.unwrap()["approval_id"]
                        .as_str()
                        .unwrap()
                        .into()
                })
                .ok
        );
    }
    assert!(!api(&core, token, "open", terminal).ok);
    assert!(!api(&core, token, "ls", query(Query::TerminalList)).ok);
    assert!(!api(&core, token, "screen", cmd(Command::RemoteViewOpen)).ok);
    assert!(
        !api(
            &core,
            token,
            "app",
            cmd(Command::AppLaunch {
                bundle_id: "org.example.test".into()
            })
        )
        .ok
    );
    assert!(
        !api(
            &core,
            token,
            "job",
            cmd(Command::SubmitJob {
                pod_id: a.clone(),
                name: "no".into(),
                spec: spec()
            })
        )
        .ok
    );
    assert!(!api(&core, token, "denied", write.clone()).ok);
    assert!(
        api(
            &core,
            second["token"].as_str().unwrap(),
            "allowed",
            write.clone()
        )
        .ok
    );
    let read = query(Query::ReadFile {
        pod_id: a.clone(),
        path: "from-second".into(),
    });
    assert!(api(&core, token, "read", read.clone()).ok);
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(
        api(&core, token, "workspace", query(Query::Workspace))
            .data
            .unwrap()["access"]["permissions"],
        json!(readonly)
    );
    assert_eq!(
        api(&core, token, "again", write).error.unwrap().code,
        "forbidden"
    );
    assert!(api(&core, token, "read-again", read).ok);
}
