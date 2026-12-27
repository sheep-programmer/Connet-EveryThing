use cet_api::*;
use cet_core::LocalRuntime;
use serde_json::Value;

fn approved(core: &LocalRuntime, command: Command) -> Value {
    let pending = core.dispatch(command);
    assert!(pending.ok, "{pending:?}");
    let data = pending.data.expect("command data");
    // L2 owner commands may run directly; only an explicitly staged command
    // comes back with an approval ticket.
    let Some(id) = data["approval_id"].as_str().map(str::to_owned) else {
        return data;
    };
    let result = core.dispatch(Command::Approve { id });
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}

fn rule(id: &str, metric: AlertMetric, threshold: f64) -> AlertRule {
    AlertRule {
        id: id.into(),
        name: format!("{id} rule"),
        metric,
        target: None,
        threshold,
        for_s: 0,
        cooldown_s: 3600,
        enabled: true,
    }
}

fn alerts(core: &LocalRuntime) -> Value {
    let result = core.query(Query::AlertList);
    assert!(result.ok, "{result:?}");
    result.data.unwrap()
}

#[test]
fn alert_rules_fire_once_per_cooldown_and_stay_removable() {
    let root = tempfile::tempdir().unwrap();
    // No background worker: each explicit tick produces exactly one metrics frame.
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    approved(
        &core,
        Command::AlertSet {
            rule: rule("host-memory", AlertMetric::NodeMemPct, 0.0),
        },
    );
    let view = alerts(&core);
    assert_eq!(view["rules"].as_array().unwrap().len(), 1);
    assert_eq!(view["rules"][0]["id"], "host-memory");
    assert_eq!(view["fired"].as_array().unwrap().len(), 0);

    // Every real host reports non-zero memory usage, so the first frame fires.
    core.tick();
    // The firing frame is announced with a snapshot first, so UI state and the
    // audit record arrive together instead of waiting for the next change.
    assert!(
        core.poll_events()
            .iter()
            .any(|event| matches!(event, CoreEvent::Snapshot { .. }))
    );
    let view = alerts(&core);
    let fired = view["fired"].as_array().unwrap();
    assert_eq!(fired.len(), 1, "{view}");
    assert_eq!(fired[0]["rule_id"], "host-memory");
    assert_eq!(fired[0]["metric"], "node_mem_pct");
    assert!(fired[0]["value"].as_f64().unwrap() > 0.0);
    assert_eq!(fired[0]["threshold"], 0.0);

    // The cooldown keeps the same ongoing condition from spamming alert records.
    core.tick();
    core.tick();
    assert_eq!(alerts(&core)["fired"].as_array().unwrap().len(), 1);

    let removed = approved(
        &core,
        Command::AlertRemove {
            id: "host-memory".into(),
        },
    );
    assert_eq!(removed["removed"], "host-memory");
    assert!(alerts(&core)["rules"].as_array().unwrap().is_empty());

    let again = core.dispatch(Command::AlertRemove {
        id: "host-memory".into(),
    });
    assert!(!again.ok, "removing a missing rule must fail");
}

#[test]
fn sustained_window_holds_the_alert_until_condition_persists() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let mut pending = rule("sustained", AlertMetric::NodeMemPct, 0.0);
    pending.for_s = 3600;
    approved(&core, Command::AlertSet { rule: pending });
    // The condition is over threshold, but the sustained window has not elapsed.
    core.tick();
    assert_eq!(alerts(&core)["fired"].as_array().unwrap().len(), 0);

    // Persisted state keeps the rule across a reopen; runtime episode state does not.
    drop(core);
    let reopen = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert_eq!(alerts(&reopen)["rules"].as_array().unwrap().len(), 1);
    assert_eq!(alerts(&reopen)["rules"][0]["for_s"], 3600);
}

#[test]
fn alert_rules_reject_invalid_input_and_cap_the_list() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();

    let mut bad_id = rule("Host Memory", AlertMetric::NodeCpuPct, 10.0);
    bad_id.id = "Host Memory".into();
    assert!(!core.dispatch(Command::AlertSet { rule: bad_id }).ok);

    let mut bad_threshold = rule("negative", AlertMetric::NodeCpuPct, 10.0);
    bad_threshold.threshold = -1.0;
    assert!(
        !core
            .dispatch(Command::AlertSet {
                rule: bad_threshold
            })
            .ok
    );

    let mut bad_window = rule("window", AlertMetric::NodeCpuPct, 10.0);
    bad_window.for_s = 3601;
    assert!(!core.dispatch(Command::AlertSet { rule: bad_window }).ok);

    // Upsert semantics: the same id replaces the existing rule instead of growing.
    approved(
        &core,
        Command::AlertSet {
            rule: rule("host", AlertMetric::NodeCpuPct, 500.0),
        },
    );
    approved(
        &core,
        Command::AlertSet {
            rule: rule("host", AlertMetric::NodeCpuPct, 600.0),
        },
    );
    let view = alerts(&core);
    assert_eq!(view["rules"].as_array().unwrap().len(), 1);
    assert_eq!(view["rules"][0]["threshold"], 600.0);

    // Disabled rules are kept but never evaluated.
    let mut disabled = rule("paused", AlertMetric::NodeMemPct, 0.0);
    disabled.enabled = false;
    approved(&core, Command::AlertSet { rule: disabled });
    core.tick();
    assert_eq!(alerts(&core)["fired"].as_array().unwrap().len(), 0);
}

#[test]
fn viewers_can_read_alerts_but_not_change_them() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let issued = approved(
        &core,
        Command::IssueToken {
            name: "observer".into(),
            pod_id: None,
            expires_s: 600,
        },
    );
    let token = issued["token"].as_str().unwrap();
    let request = |action: ApiAction, id: &str| {
        core.handle(
            ApiRequest {
                id: id.into(),
                token: token.into(),
                action,
            },
            false,
        )
        .result
    };

    let read = request(
        ApiAction::Query {
            query: Query::AlertList,
        },
        "viewer-alerts",
    );
    assert!(read.ok, "{read:?}");
    assert_eq!(read.data.unwrap()["rules"].as_array().unwrap().len(), 0);

    let write = request(
        ApiAction::Command {
            command: Command::AlertSet {
                rule: rule("viewer", AlertMetric::NodeMemPct, 0.0),
            },
        },
        "viewer-set",
    );
    assert!(!write.ok, "a viewer must not create alert rules");
}
