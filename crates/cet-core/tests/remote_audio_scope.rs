use base64::Engine as _;
use cet_api::*;
use cet_core::LocalRuntime;
use cet_display::{
    AudioClip, AudioSupport, DisplaySupport, ScreenFrame, platform::PlatformCapture,
};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, AtomicUsize, Ordering},
    mpsc,
};

static TEST: Mutex<()> = Mutex::new(());
struct Capture {
    calls: AtomicUsize,
    epoch: AtomicU64,
    wait: Mutex<Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>>,
    releases: AtomicUsize,
}
impl cet_input::PlatformInput for Capture {
    fn support(&self) -> cet_input::InputSupport {
        cet_input::InputSupport {
            available: true,
            driver: "scope-test".into(),
            reason: "test".into(),
        }
    }
    fn inject(&self, _: &[InputEvent]) -> anyhow::Result<()> {
        Ok(())
    }
    fn release_all(&self) -> anyhow::Result<()> {
        self.releases.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}
impl PlatformCapture for Capture {
    fn authorization_epoch(&self) -> u64 {
        self.epoch.load(Ordering::SeqCst)
    }
    fn display_support(&self) -> DisplaySupport {
        DisplaySupport {
            available: true,
            driver: "scope-test".into(),
            reason: "test".into(),
        }
    }
    fn audio_support(&self) -> AudioSupport {
        AudioSupport {
            available: true,
            driver: "scope-test".into(),
            reason: "test".into(),
        }
    }
    fn capture_frame(&self, _: usize) -> anyhow::Result<ScreenFrame> {
        if let Some((started, resume)) = self.wait.lock().unwrap().take() {
            started.send(()).unwrap();
            resume
                .recv_timeout(std::time::Duration::from_secs(5))
                .unwrap();
        }
        Ok(ScreenFrame { width: 1, height: 1, mime_type: "image/png".into(), image: base64::prelude::BASE64_STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2Z3sAAAAASUVORK5CYII=").unwrap() })
    }
    fn capture_audio(&self, seconds: u32) -> anyhow::Result<AudioClip> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        if let Some((started, resume)) = self.wait.lock().unwrap().take() {
            started.send(()).unwrap();
            resume
                .recv_timeout(std::time::Duration::from_secs(5))
                .unwrap();
        }
        Ok(AudioClip {
            sample_rate: 8000,
            channels: 1,
            seconds,
            pcm: vec![1, 0],
        })
    }
}
fn approved(core: &LocalRuntime, command: Command) -> serde_json::Value {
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
fn fixture() -> (
    tempfile::TempDir,
    Arc<LocalRuntime>,
    Arc<Capture>,
    String,
    String,
) {
    let root = tempfile::tempdir().unwrap();
    let capture = Arc::new(Capture {
        calls: AtomicUsize::new(0),
        epoch: AtomicU64::new(0),
        wait: Mutex::new(None),
        releases: AtomicUsize::new(0),
    });
    cet_display::platform::install_capture(capture.clone());
    cet_input::install_input(capture.clone());
    let core = Arc::new(LocalRuntime::open(root.path(), None, 0).unwrap());
    let node = core.snapshot().nodes[0].id.clone();
    let pod = approved(
        &core,
        Command::CreatePod {
            node_id: node,
            name: "scope".into(),
            location: "managed".into(),
            tier: IsolationTier::T0,
            quota_gb: 1.0,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let token = approved(
        &core,
        Command::IssueToken {
            name: "audio".into(),
            pod_id: Some(pod),
            expires_s: 600,
        },
    )["token"]
        .as_str()
        .unwrap()
        .to_owned();
    let request = ApiRequest {
        id: "open".into(),
        token: token.clone(),
        action: ApiAction::Command {
            command: Command::RemoteViewOpen,
        },
    };
    let pending = core.handle_from_peer(request, &"a".repeat(64)).result;
    assert!(pending.ok, "{pending:?}");
    let view = core.dispatch(Command::Approve {
        id: pending.data.unwrap()["approval_id"]
            .as_str()
            .unwrap()
            .into(),
    });
    assert!(view.ok, "{view:?}");
    let session = view.data.unwrap()["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    (root, core, capture, token, session)
}
fn audio(core: &LocalRuntime, token: &str, id: &str) -> CmdResult {
    core.handle_from_peer(
        ApiRequest {
            id: "audio".into(),
            token: token.into(),
            action: ApiAction::Query {
                query: Query::RemoteViewAudio {
                    request: RemoteViewAudioRequest {
                        session_id: id.into(),
                        seconds: 1,
                    },
                },
            },
        },
        &"a".repeat(64),
    )
    .result
}
#[test]
fn network_audio_rejects_unknown_and_other_owners_sessions_before_capture() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let (_root, core, capture, token, session) = fixture();
    let denied = audio(&core, &token, "view-does-not-exist");
    assert!(!denied.ok, "unknown view must not authorize audio");
    let foreign = approved(&core, Command::RemoteViewOpen)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(
        !audio(&core, &token, &foreign).ok,
        "tenant cannot listen through an owner view"
    );
    assert_eq!(capture.calls.load(Ordering::SeqCst), 0);
    assert!(
        audio(&core, &token, &session).ok,
        "the approved owned view still works"
    );
    assert_eq!(capture.calls.load(Ordering::SeqCst), 1);
}
#[test]
fn network_audio_rejects_a_previously_closed_session() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let (_root, core, capture, token, session) = fixture();
    assert!(
        core.dispatch(Command::RemoteViewClose {
            request: RemoteViewSessionRequest {
                session_id: session.clone()
            }
        })
        .ok
    );
    assert!(!audio(&core, &token, &session).ok);
    assert_eq!(capture.calls.load(Ordering::SeqCst), 0);
}
#[test]
fn stopping_a_host_ends_peer_views_but_preserves_local_sharing_and_owner_views() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let (_root, core, _capture, token, session) = fixture();
    let owner = approved(&core, Command::RemoteViewOpen)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    core.end_remote_sessions().unwrap();
    assert!(!audio(&core, &token, &session).ok);
    let views = core.query(Query::RemoteViewList).data.unwrap();
    assert_eq!(views["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(views["sessions"][0]["session_id"], owner);
    assert!(core.snapshot().sharing_enabled);
}
#[test]
fn a_disappeared_controller_cannot_leave_a_modifier_held_until_the_view_expires() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let (_root, core, capture, token, session) = fixture();
    approved(
        &core,
        Command::RemoteInputEnable {
            request: RemoteViewSessionRequest {
                session_id: session.clone(),
            },
        },
    );
    let input = core
        .handle_from_peer(
            ApiRequest {
                id: "held".into(),
                token,
                action: ApiAction::Command {
                    command: Command::RemoteInput {
                        request: RemoteInputRequest {
                            session_id: session.clone(),
                            events: vec![InputEvent::Key {
                                key: "Control".into(),
                                pressed: true,
                            }],
                        },
                    },
                },
            },
            &"a".repeat(64),
        )
        .result;
    assert!(input.ok, "{input:?}");
    std::thread::sleep(std::time::Duration::from_millis(5100));
    core.tick();
    let sessions = core.query(Query::RemoteViewList).data.unwrap();
    assert_eq!(
        sessions["sessions"].as_array().unwrap().len(),
        1,
        "view is still resumable"
    );
    assert_eq!(
        sessions["sessions"][0]["input_enabled"], false,
        "stale held input must be retired promptly"
    );
    assert!(capture.releases.load(Ordering::SeqCst) > 0);
}
#[test]
fn network_audio_discards_data_when_the_view_is_closed_during_capture() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let (_root, core, capture, token, session) = fixture();
    let (started, begin) = mpsc::channel();
    let (resume, wait) = mpsc::channel();
    *capture.wait.lock().unwrap() = Some((started, wait));
    let remote = core.clone();
    let view = session.clone();
    let recording = std::thread::spawn(move || audio(&remote, &token, &view));
    begin
        .recv_timeout(std::time::Duration::from_secs(5))
        .unwrap();
    assert!(
        core.dispatch(Command::RemoteViewClose {
            request: RemoteViewSessionRequest {
                session_id: session
            }
        })
        .ok
    );
    resume.send(()).unwrap();
    assert!(
        !recording.join().unwrap().ok,
        "audio captured after withdrawal must not be returned"
    );
}
#[test]
fn frames_discard_data_if_projection_changes_during_capture() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    for local in [false, true] {
        let (_root, core, capture, token, session) = fixture();
        let (started, begin) = mpsc::channel();
        let (resume, wait) = mpsc::channel();
        *capture.wait.lock().unwrap() = Some((started, wait));
        let remote = core.clone();
        let pending = std::thread::spawn(move || {
            let query = Query::RemoteViewFrame {
                request: RemoteViewFrameRequest {
                    display_id: None,
                    session_id: session,
                    max_bytes: 1024,
                },
            };
            if local {
                remote.query(query)
            } else {
                remote
                    .handle_from_peer(
                        ApiRequest {
                            id: "frame".into(),
                            token,
                            action: ApiAction::Query { query },
                        },
                        &"a".repeat(64),
                    )
                    .result
            }
        });
        begin
            .recv_timeout(std::time::Duration::from_secs(5))
            .unwrap();
        capture.epoch.store(2, Ordering::SeqCst);
        resume.send(()).unwrap();
        assert!(
            !pending.join().unwrap().ok,
            "old projection frame must not escape (local={local})"
        );
    }
}
