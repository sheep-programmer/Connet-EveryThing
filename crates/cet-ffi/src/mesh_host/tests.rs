use super::*;
use cet_api::{
    ApiAction, ApiRequest, Command, Core, InputEvent, IsolationTier, NetPolicy, Query,
    RemoteInputRequest, RemoteViewSessionRequest,
};
use cet_display::{
    AudioClip, AudioSupport, DisplaySupport, ScreenFrame, platform::PlatformCapture,
};
use cet_input::{InputSupport, PlatformInput};
use std::sync::atomic::AtomicUsize;

struct TestPermissions {
    input: AtomicBool,
    releases: AtomicUsize,
    held: AtomicBool,
}
impl PlatformCapture for TestPermissions {
    fn display_support(&self) -> DisplaySupport {
        DisplaySupport {
            available: true,
            driver: "host-count-test".into(),
            reason: "test driver".into(),
        }
    }
    fn audio_support(&self) -> AudioSupport {
        AudioSupport {
            available: false,
            driver: "none".into(),
            reason: "not requested".into(),
        }
    }
    fn capture_frame(&self, _: usize) -> anyhow::Result<ScreenFrame> {
        anyhow::bail!("not requested")
    }
    fn capture_audio(&self, _: u32) -> anyhow::Result<AudioClip> {
        anyhow::bail!("not requested")
    }
}
impl PlatformInput for TestPermissions {
    fn support(&self) -> InputSupport {
        InputSupport {
            available: self.input.load(Ordering::SeqCst),
            driver: "host-count-test".into(),
            reason: "test driver".into(),
        }
    }
    fn inject(&self, events: &[InputEvent]) -> anyhow::Result<()> {
        for event in events {
            if let InputEvent::Key { pressed, .. } = event {
                self.held.store(*pressed, Ordering::SeqCst);
            }
        }
        Ok(())
    }
    fn release_all(&self) -> anyhow::Result<()> {
        self.releases.fetch_add(1, Ordering::SeqCst);
        self.held.store(false, Ordering::SeqCst);
        Ok(())
    }
}

fn approved(core: &LocalRuntime, command: Command) -> Value {
    let pending = core.dispatch(command);
    assert!(pending.ok, "{pending:?}");
    let result = core.dispatch(Command::Approve {
        id: pending.data.unwrap()["approval_id"]
            .as_str()
            .unwrap()
            .into(),
    });
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}

fn peer(core: &LocalRuntime, token: &str, command: Command) -> CmdResult {
    static REQUEST: AtomicUsize = AtomicUsize::new(0);
    core.handle(
        ApiRequest {
            id: format!("host-count-test-{}", REQUEST.fetch_add(1, Ordering::SeqCst)),
            token: token.into(),
            action: ApiAction::Command { command },
        },
        true,
    )
    .result
}

fn approve_peer(core: &LocalRuntime, pending: CmdResult) -> Value {
    assert!(pending.ok, "{pending:?}");
    let result = core.dispatch(Command::Approve {
        id: pending.data.unwrap()["approval_id"]
            .as_str()
            .unwrap()
            .into(),
    });
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}

fn counts() -> (u64, u64) {
    let status: Value = serde_json::from_str(&status_json()).unwrap();
    assert_eq!(status["ok"], true, "{status}");
    assert!(
        status.get("sessions").is_none(),
        "session identities stay out of local host summaries"
    );
    (
        status["view_count"].as_u64().unwrap(),
        status["control_count"].as_u64().unwrap(),
    )
}

#[test]
fn owner_host_counts_only_approved_peer_views_and_controls_and_releases_them() {
    let permissions = Arc::new(TestPermissions {
        input: AtomicBool::new(true),
        releases: AtomicUsize::new(0),
        held: AtomicBool::new(false),
    });
    cet_display::platform::install_capture(permissions.clone());
    cet_input::install_input(permissions.clone());
    let root = tempfile::tempdir().unwrap();
    let core = crate::shared_runtime::open(root.path(), None, 0).unwrap();
    let started: Value =
        serde_json::from_str(&start_json(&json!({"data_dir":root.path()}).to_string())).unwrap();
    assert_eq!(started["state"], "running");
    assert_eq!(counts(), (0, 0));

    // A real local owner view/control must never be described as a remote peer.
    let local = approved(&core, Command::RemoteViewOpen)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    approved(
        &core,
        Command::RemoteInputEnable {
            request: RemoteViewSessionRequest {
                session_id: local.clone(),
            },
        },
    );
    assert_eq!(counts(), (0, 0));

    let pod_id = approved(
        &core,
        Command::CreatePod {
            node_id: core.snapshot().nodes[0].id.clone(),
            name: "indicator".into(),
            location: "managed".into(),
            tier: IsolationTier::T0,
            quota_gb: 1.0,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let grant = approved(
        &core,
        Command::IssueToken {
            name: "indicator-peer".into(),
            pod_id: Some(pod_id.clone()),
            expires_s: 600,
        },
    );
    let token = grant["token"].as_str().unwrap();
    let pending = peer(&core, token, Command::RemoteViewOpen);
    assert_eq!(counts(), (0, 0), "pending approval is not a live view");
    let remote = approve_peer(&core, pending)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(counts(), (1, 0));
    let pending = peer(
        &core,
        token,
        Command::RemoteInputEnable {
            request: RemoteViewSessionRequest {
                session_id: remote.clone(),
            },
        },
    );
    assert_eq!(
        counts(),
        (1, 0),
        "pending input approval is still read-only"
    );
    approve_peer(&core, pending);
    assert_eq!(counts(), (1, 1));

    permissions.input.store(false, Ordering::SeqCst);
    assert_eq!(counts(), (1, 0), "status rechecks OS permission");
    permissions.input.store(true, Ordering::SeqCst);
    assert_eq!(
        counts(),
        (1, 0),
        "restored permission is not a new control approval"
    );
    approve_peer(
        &core,
        peer(
            &core,
            token,
            Command::RemoteInputEnable {
                request: RemoteViewSessionRequest {
                    session_id: remote.clone(),
                },
            },
        ),
    );
    let delivered = peer(
        &core,
        token,
        Command::RemoteInput {
            request: RemoteInputRequest {
                session_id: remote,
                events: vec![InputEvent::Key {
                    key: "a".into(),
                    pressed: true,
                }],
            },
        },
    );
    assert!(delivered.ok, "{delivered:?}");
    assert!(permissions.held.load(Ordering::SeqCst));
    let releases = permissions.releases.load(Ordering::SeqCst);
    let ended: Value = serde_json::from_str(&end_sessions_json()).unwrap();
    assert_eq!(
        ended["state"], "running",
        "ending sessions keeps the listener"
    );
    assert_eq!(counts(), (0, 0));
    assert!(permissions.releases.load(Ordering::SeqCst) > releases);
    assert!(
        !permissions.held.load(Ordering::SeqCst),
        "ending peer control releases its held input"
    );
    let list = core.query(Query::RemoteViewList).data.unwrap();
    assert_eq!(list["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(list["sessions"][0]["session_id"], local);
    assert_eq!(list["sessions"][0]["is_local"], true);
    let snapshot = core.snapshot();
    assert!(snapshot.sharing_enabled);
    assert!(
        snapshot
            .nodes
            .iter()
            .any(|node| node.pods.iter().any(|pod| pod.id == pod_id)),
        "local Pod survives ending remote sessions"
    );
    let stopped: Value = serde_json::from_str(&stop_json()).unwrap();
    assert_eq!(stopped["state"], "stopped");
    assert_eq!(counts(), (0, 0));
}
