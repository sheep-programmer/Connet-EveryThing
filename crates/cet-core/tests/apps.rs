use cet_api::*;
use cet_core::LocalRuntime;
use serde_json::Value;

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

#[test]
fn app_launch_waits_for_the_owner_and_a_refusal_starts_nothing() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();

    // Refused on purpose: the test must never start an app on the host.
    let pending = core.dispatch(Command::AppLaunch {
        bundle_id: "com.apple.TextEdit".into(),
    });
    assert!(pending.ok, "{pending:?}");
    let data = pending.data.unwrap();
    assert_eq!(data["status"], "pending_approval");
    let id = data["approval_id"].as_str().unwrap().to_owned();
    assert!(core.dispatch(Command::Reject { id }).ok);
}

#[test]
fn invalid_app_requests_are_refused_before_the_owner_is_asked() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();

    let launch = core.dispatch(Command::AppLaunch {
        bundle_id: "../../bin/sh".into(),
    });
    assert!(!launch.ok, "{launch:?}");

    let act = core.dispatch(Command::AppUiAct {
        request: AppUiActRequest {
            bundle_id: "com.apple.TextEdit".into(),
            element: "1.0".into(),
            expect_role: "AXButton".into(),
            expect_name: None,
            find: None,
            expect_window: None,
            action: AppUiAction::Press,
        },
    });
    assert!(!act.ok, "{act:?}");

    assert!(
        core.snapshot().approvals.is_empty(),
        "a malformed request must not reach the owner's approval queue"
    );
}

#[test]
fn app_inventory_is_owner_only_and_reports_support_honestly() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();

    let inventory = core.query(Query::AppList).data.unwrap();
    // macOS, Linux and Windows all have a real driver; anything else must say
    // why it cannot answer instead of pretending the machine has no apps.
    if cfg!(any(target_os = "macos", target_os = "linux", windows)) {
        assert_eq!(inventory["supported"], true);
        assert!(inventory["apps"].is_array());
        assert_eq!(inventory["reason"], "");
        if cfg!(target_os = "macos") {
            assert!(!inventory["apps"].as_array().unwrap().is_empty());
        }
    } else {
        assert_eq!(inventory["supported"], false);
        assert!(!inventory["reason"].as_str().unwrap().is_empty());
    }

    let node = core.snapshot().nodes[0].id.clone();
    let pod_id = approved(
        &core,
        Command::CreatePod {
            node_id: node,
            name: "apps".into(),
            location: "managed".into(),
            tier: IsolationTier::T1,
            quota_gb: 1.0,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "agent".into(),
            pod_id: Some(pod_id),
            expires_s: 600,
        },
    );
    let tenant_token = tenant["token"].as_str().unwrap().to_owned();
    let denied = api(
        &core,
        &tenant_token,
        "apps-as-tenant",
        ApiAction::Query {
            query: Query::AppList,
        },
    );
    assert!(!denied.ok, "{denied:?}");
}

#[test]
fn sensitive_apps_are_never_read_through_the_runtime() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let tree = core.query(Query::AppUiTree {
        bundle_id: "com.bitwarden.desktop".into(),
    });
    assert!(!tree.ok, "{tree:?}");
    assert!(tree.error.unwrap().message.contains("密码"));
}

#[test]
fn semantic_control_capability_follows_the_driver() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(
        core.info().capabilities.semantic_control,
        cet_apps::semantic_control_supported()
    );
}

fn pending_approval(core: &LocalRuntime, id: &str) -> cet_api::Approval {
    core.snapshot()
        .approvals
        .into_iter()
        .find(|approval| approval.id == id)
        .expect("approval is pending")
}

#[test]
fn an_app_launch_approval_names_the_app_the_owner_is_allowing() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pending = core.dispatch(Command::AppLaunch {
        bundle_id: "com.apple.TextEdit".into(),
    });
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let approval = pending_approval(&core, &id);
    assert_eq!(approval.target, "com.apple.TextEdit");
    assert!(
        approval.impact.contains("com.apple.TextEdit"),
        "{}",
        approval.impact
    );
    assert!(approval.impact.contains("启动"), "{}", approval.impact);
    assert!(core.dispatch(Command::Reject { id }).ok);
}

#[test]
fn an_ui_action_approval_shows_the_element_and_the_text_it_will_type() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let press = core.dispatch(Command::AppUiAct {
        request: AppUiActRequest {
            bundle_id: "com.apple.TextEdit".into(),
            element: "0.0".into(),
            expect_role: "AXButton".into(),
            expect_name: Some("删除全部".into()),
            find: None,
            expect_window: None,
            action: AppUiAction::Press,
        },
    });
    let press_id = press.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let press_approval = pending_approval(&core, &press_id);
    assert!(
        press_approval.impact.contains("删除全部"),
        "{}",
        press_approval.impact
    );
    assert!(
        press_approval.impact.contains("按下"),
        "{}",
        press_approval.impact
    );
    assert_eq!(press_approval.target, "com.apple.TextEdit");

    let type_text = core.dispatch(Command::AppUiAct {
        request: AppUiActRequest {
            bundle_id: "com.apple.TextEdit".into(),
            element: "0.1".into(),
            expect_role: "AXTextField".into(),
            expect_name: Some("标题".into()),
            find: None,
            expect_window: None,
            action: AppUiAction::SetText {
                text: "转账到账户 42".into(),
            },
        },
    });
    let text_id = type_text.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let text_approval = pending_approval(&core, &text_id);
    assert!(
        text_approval.impact.contains("转账到账户 42"),
        "{}",
        text_approval.impact
    );
    assert!(
        text_approval.impact.contains("标题"),
        "{}",
        text_approval.impact
    );
    assert!(core.dispatch(Command::Reject { id: press_id }).ok);
    assert!(core.dispatch(Command::Reject { id: text_id }).ok);
}

#[test]
fn a_find_by_name_approval_names_the_element_and_a_malformed_one_is_refused_first() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let find = |element: &str, expect_role: &str| AppUiActRequest {
        bundle_id: "com.apple.TextEdit".into(),
        element: element.into(),
        expect_role: expect_role.into(),
        expect_name: None,
        find: Some(AppUiFind {
            role: "AXButton".into(),
            name: "保存".into(),
        }),
        expect_window: None,
        action: AppUiAction::Press,
    };
    let pending = core.dispatch(Command::AppUiAct {
        request: find("", ""),
    });
    assert!(pending.ok, "{pending:?}");
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let approval = pending_approval(&core, &id);
    assert!(
        approval.impact.contains("「保存」（AXButton）"),
        "{}",
        approval.impact
    );
    assert!(core.dispatch(Command::Reject { id }).ok);

    // Mixing a path with a name is refused before the owner is asked.
    let mixed = core.dispatch(Command::AppUiAct {
        request: find("0.1", "AXButton"),
    });
    assert!(!mixed.ok, "{mixed:?}");
    assert!(core.snapshot().approvals.is_empty());
}

#[test]
fn an_unnamed_element_is_described_by_its_path_not_as_a_name() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let pending = core.dispatch(Command::AppUiAct {
        request: AppUiActRequest {
            bundle_id: "com.apple.TextEdit".into(),
            element: "0.0.0".into(),
            expect_role: "AXTextArea".into(),
            expect_name: None,
            find: None,
            expect_window: None,
            action: AppUiAction::SetText { text: "hi".into() },
        },
    });
    let id = pending.data.unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let approval = pending_approval(&core, &id);
    assert!(approval.impact.contains("无名称"), "{}", approval.impact);
    assert!(approval.impact.contains("0.0.0"), "{}", approval.impact);
    assert!(!approval.impact.contains("未命名"), "{}", approval.impact);
    assert!(core.dispatch(Command::Reject { id }).ok);
}

fn remote_api(core: &LocalRuntime, token: &str, id: &str, action: ApiAction) -> CmdResult {
    core.handle(
        ApiRequest {
            id: id.into(),
            token: token.into(),
            action,
        },
        true,
    )
    .result
}

#[test]
fn a_remote_caller_asks_and_the_host_owner_decides_every_time() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let node = core.snapshot().nodes[0].id.clone();
    let pod_id = approved(
        &core,
        Command::CreatePod {
            node_id: node,
            name: "remote-apps".into(),
            location: "managed".into(),
            tier: IsolationTier::T1,
            quota_gb: 1.0,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "remote-agent".into(),
            pod_id: Some(pod_id),
            expires_s: 600,
        },
    );
    let token = tenant["token"].as_str().unwrap().to_owned();

    // The remote caller may ask for a launch; the request waits for the host owner.
    let asked = remote_api(
        &core,
        &token,
        "remote-launch",
        ApiAction::Command {
            command: Command::AppLaunch {
                bundle_id: "com.apple.TextEdit".into(),
            },
        },
    );
    assert!(asked.ok, "{asked:?}");
    let data = asked.data.unwrap();
    assert_eq!(data["status"], "pending_approval");
    let id = data["approval_id"].as_str().unwrap().to_owned();
    let approval = pending_approval(&core, &id);
    assert_ne!(
        approval.who, "owner",
        "the remote request is attributed to the caller"
    );
    assert_eq!(approval.target, "com.apple.TextEdit");

    // It cannot read what is installed on the host, or what is on screen.
    let listed = remote_api(
        &core,
        &token,
        "remote-list",
        ApiAction::Query {
            query: Query::AppList,
        },
    );
    assert!(!listed.ok, "{listed:?}");

    // The owner says no: nothing was started and the request is gone.
    assert!(core.dispatch(Command::Reject { id: id.clone() }).ok);
    assert!(
        core.snapshot()
            .approvals
            .iter()
            .all(|approval| approval.id != id)
    );
}

#[test]
fn a_password_manager_cannot_even_be_asked_to_launch() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let asked = core.dispatch(Command::AppLaunch {
        bundle_id: "com.bitwarden.desktop".into(),
    });
    assert!(!asked.ok, "{asked:?}");
    assert!(asked.error.unwrap().message.contains("密码"));
    assert!(
        core.snapshot().approvals.is_empty(),
        "no approval should be created"
    );
}

#[test]
fn the_front_app_is_owner_only_and_never_invented() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();

    // The owner gets a real answer on macOS, or an honest refusal elsewhere. The front process can
    // also be one without an app bundle, which is an error too, never a made-up identifier.
    let owner = core.query(Query::AppFront);
    if owner.ok {
        let data = owner.data.unwrap();
        assert!(!data["bundle_id"].as_str().unwrap().is_empty(), "{data}");
        assert!(data["sensitive"].is_boolean());
    } else {
        assert!(!owner.error.unwrap().message.is_empty());
    }

    let node = core.snapshot().nodes[0].id.clone();
    let pod_id = approved(
        &core,
        Command::CreatePod {
            node_id: node,
            name: "front".into(),
            location: "managed".into(),
            tier: IsolationTier::T1,
            quota_gb: 1.0,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let tenant = approved(
        &core,
        Command::IssueToken {
            name: "agent".into(),
            pod_id: Some(pod_id),
            expires_s: 600,
        },
    );
    let denied = api(
        &core,
        tenant["token"].as_str().unwrap(),
        "front-as-tenant",
        ApiAction::Query {
            query: Query::AppFront,
        },
    );
    assert!(!denied.ok, "{denied:?}");
}
