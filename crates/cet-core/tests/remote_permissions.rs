use cet_api::{Command, Core, InputEvent, Query, RemoteViewSessionRequest};
use cet_core::LocalRuntime;
use cet_display::{
    AudioClip, AudioSupport, DisplaySupport, ScreenFrame, platform::PlatformCapture,
};
use cet_input::{InputSupport, PlatformInput};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
};
static TEST: Mutex<()> = Mutex::new(());

struct Permissions {
    screen: AtomicBool,
    input: AtomicBool,
    screen_epoch: AtomicU64,
    input_epoch: AtomicU64,
    injected: AtomicUsize,
}
impl PlatformCapture for Permissions {
    fn authorization_epoch(&self) -> u64 {
        self.screen_epoch.load(Ordering::SeqCst)
    }
    fn display_support(&self) -> DisplaySupport {
        DisplaySupport {
            available: self.screen.load(Ordering::SeqCst),
            driver: "permission-test".into(),
            reason: "revocable".into(),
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
impl PlatformInput for Permissions {
    fn authorization_epoch(&self) -> u64 {
        self.input_epoch.load(Ordering::SeqCst)
    }
    fn support(&self) -> InputSupport {
        InputSupport {
            available: self.input.load(Ordering::SeqCst),
            driver: "permission-test".into(),
            reason: "revocable".into(),
        }
    }
    fn inject(&self, _: &[InputEvent]) -> anyhow::Result<()> {
        self.injected.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
    fn release_all(&self) -> anyhow::Result<()> {
        Ok(())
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
#[test]
fn revoking_os_permissions_ends_the_approved_access_without_silent_reactivation() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let permission = Arc::new(Permissions {
        screen: AtomicBool::new(true),
        input: AtomicBool::new(true),
        screen_epoch: AtomicU64::new(1),
        input_epoch: AtomicU64::new(1),
        injected: AtomicUsize::new(0),
    });
    cet_display::platform::install_capture(permission.clone());
    cet_input::install_input(permission.clone());
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let id = approved(&core, Command::RemoteViewOpen)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    approved(
        &core,
        Command::RemoteInputEnable {
            request: RemoteViewSessionRequest { session_id: id },
        },
    );
    let list = || {
        core.query(Query::RemoteViewList).data.unwrap()["sessions"]
            .as_array()
            .unwrap()
            .clone()
    };
    assert_eq!(list()[0]["input_enabled"], true);
    permission.input.store(false, Ordering::SeqCst);
    assert_eq!(list()[0]["input_enabled"], false);
    permission.input.store(true, Ordering::SeqCst);
    assert_eq!(
        list()[0]["input_enabled"],
        false,
        "restoring an OS permission must not revive a control grant"
    );
    permission.screen.store(false, Ordering::SeqCst);
    assert!(
        list().is_empty(),
        "revoking projection must clear every live view"
    );
    permission.screen.store(true, Ordering::SeqCst);
    assert!(list().is_empty());
}

#[test]
fn toggling_permission_between_requests_cannot_revive_an_old_control_grant() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let permission = Arc::new(Permissions {
        screen: AtomicBool::new(true),
        input: AtomicBool::new(true),
        screen_epoch: AtomicU64::new(1),
        input_epoch: AtomicU64::new(1),
        injected: AtomicUsize::new(0),
    });
    cet_display::platform::install_capture(permission.clone());
    cet_input::install_input(permission.clone());
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let id = approved(&core, Command::RemoteViewOpen)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    approved(
        &core,
        Command::RemoteInputEnable {
            request: RemoteViewSessionRequest {
                session_id: id.clone(),
            },
        },
    );
    // Native lifecycle advanced twice: off then on, with no client list call.
    permission.input_epoch.fetch_add(2, Ordering::SeqCst);
    let delivered = core.dispatch(Command::RemoteInput {
        request: cet_api::RemoteInputRequest {
            session_id: id,
            events: vec![InputEvent::Text {
                text: "should not arrive".into(),
            }],
        },
    });
    assert!(
        !delivered.ok,
        "restored OS capability is not a renewed owner approval"
    );
    assert_eq!(permission.injected.load(Ordering::SeqCst), 0);
    permission.screen_epoch.fetch_add(2, Ordering::SeqCst);
    assert!(
        core.query(Query::RemoteViewList).data.unwrap()["sessions"]
            .as_array()
            .unwrap()
            .is_empty()
    );
}
#[test]
fn requesting_fresh_control_suspends_the_old_grant_until_its_own_approval() {
    let _guard = TEST.lock().unwrap_or_else(|e| e.into_inner());
    let permission = Arc::new(Permissions {
        screen: AtomicBool::new(true),
        input: AtomicBool::new(true),
        screen_epoch: AtomicU64::new(1),
        input_epoch: AtomicU64::new(1),
        injected: AtomicUsize::new(0),
    });
    cet_display::platform::install_capture(permission.clone());
    cet_input::install_input(permission);
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let id = approved(&core, Command::RemoteViewOpen)["session_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let enable = || Command::RemoteInputEnable {
        request: RemoteViewSessionRequest {
            session_id: id.clone(),
        },
    };
    approved(&core, enable());
    let pending = core.dispatch(enable()).data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let before = core.query(Query::RemoteViewList).data.unwrap();
    assert_eq!(
        before["sessions"][0]["input_enabled"], false,
        "old grant cannot satisfy a new request"
    );
    assert!(
        core.dispatch(Command::Approve {
            id: pending.clone()
        })
        .ok
    );
    let after = core.query(Query::RemoteViewList).data.unwrap();
    assert_eq!(after["sessions"][0]["input_enabled"], true);
    assert_eq!(after["sessions"][0]["input_approval_id"], pending);
}
