use cet_core::{LocalRuntime, ReplanInput, ReplanOutcome, RunState, StageFailure};
use cet_fabric::frame::RunId;
use cet_plan::plan::{Mode, Plan};
use cet_plan::search::plan;
use cet_plan::{DeviceKind, Goal, ModelDescriptor, Objective, PlanDevice, Sensitivity, Trust};
use std::path::Path;

fn input(devices: Vec<PlanDevice>) -> ReplanInput {
    ReplanInput {
        model: ModelDescriptor {
            name: "supervisor-test".into(),
            layers: 2,
            layer_bytes: vec![1024, 1024],
            embed_bytes: 512,
            head_bytes: 512,
            kv_bytes_per_token: 64,
            activation_bytes_per_token: 16,
            max_context: 128,
        },
        devices,
        links: vec![],
        goal: Goal {
            objective: Objective::Latency,
            concurrency: 1,
            context_tokens: 128,
            prompt_tokens: 8,
            sensitivity: Sensitivity::Private,
        },
    }
}

fn device(id: &str) -> PlanDevice {
    PlanDevice {
        id: id.into(),
        host: id.into(),
        kind: DeviceKind::Cpu,
        budget_bytes: 1024 * 1024 * 1024,
        read_gbps: Some(1.0),
        trust: Trust::Own,
    }
}

fn fitted_plan(input: &ReplanInput) -> Plan {
    let plans = plan(
        &input.model,
        &input.devices,
        &input.links,
        &input.goal,
        &Default::default(),
    )
    .unwrap();
    plans
        .alternatives
        .into_iter()
        .find(|plan| plan.mode == Mode::Pipeline)
        .or(plans.baseline)
        .unwrap()
}

fn reopen(root: &Path) -> LocalRuntime {
    LocalRuntime::open(root, None, 0).unwrap()
}

#[test]
fn state_machine_rejects_skips_and_persists_terminal_state() {
    let root = tempfile::tempdir().unwrap();
    let core = reopen(root.path());
    let input = input(vec![device("a")]);
    let run = core.supervisor_begin(fitted_plan(&input)).unwrap();
    for state in [
        RunState::Approving,
        RunState::Staging,
        RunState::Loading,
        RunState::Warm,
        RunState::Serving,
    ] {
        core.supervisor_transition(run, state).unwrap();
        let snapshot = core.supervisor_snapshot();
        assert_eq!(snapshot.run(&run).unwrap().state, state);
        assert_eq!(snapshot.run(&run).unwrap().generation, 0);
    }
    assert!(core.supervisor_transition(run, RunState::Loading).is_err());
    core.supervisor_drain(run).unwrap();
    assert_eq!(
        core.supervisor_snapshot().run(&run).unwrap().state,
        RunState::Draining
    );
    core.supervisor_transition(run, RunState::Stopped).unwrap();
    assert!(core.supervisor_transition(run, RunState::Serving).is_err());
    drop(core);
    let core = reopen(root.path());
    assert_eq!(
        core.supervisor_snapshot().run(&run).unwrap().state,
        RunState::Stopped
    );
}

#[test]
fn third_failure_cools_down_device_without_infinite_replan() {
    let root = tempfile::tempdir().unwrap();
    let core = reopen(root.path());
    let input = input(vec![device("a"), device("b")]);
    let original = core.supervisor_begin(fitted_plan(&input)).unwrap();
    core.supervisor_record_stage_failure(original, "a", StageFailure::Load, 1_000)
        .unwrap();
    assert_eq!(
        core.supervisor_snapshot().run(&original).unwrap().state,
        RunState::Failed
    );
    let replacement = match core
        .supervisor_replan(original, input.clone(), 1_001)
        .unwrap()
    {
        ReplanOutcome::Replanned { run } => run,
        other => panic!("unexpected replan outcome: {other:?}"),
    };
    assert_ne!(replacement, original);
    assert_eq!(
        core.supervisor_snapshot()
            .run(&replacement)
            .unwrap()
            .generation,
        1
    );
    core.supervisor_record_stage_failure(replacement, "b", StageFailure::Warm, 2_000)
        .unwrap();
    assert!(
        core.supervisor_replan(replacement, input.clone(), 2_001)
            .is_err()
    );

    let run = core.supervisor_begin(fitted_plan(&input)).unwrap();
    core.supervisor_record_stage_failure(run, "a", StageFailure::Timeout, 3_000)
        .unwrap();
    assert_eq!(core.supervisor_snapshot().failures.consecutive["a"], 2);
    let final_failure = core.supervisor_begin(fitted_plan(&input)).unwrap();
    core.supervisor_record_stage_failure(final_failure, "a", StageFailure::Forward, 5_000)
        .unwrap();
    let snapshot = core.supervisor_snapshot();
    assert_eq!(snapshot.failures.consecutive["a"], 3);
    assert_eq!(snapshot.failures.cooldown_until["a"], 65_000);
    assert_eq!(
        core.supervisor_replan(
            final_failure,
            ReplanInput {
                devices: vec![device("a")],
                ..input
            },
            5_001,
        )
        .unwrap(),
        ReplanOutcome::DoesNotFit
    );
    assert_eq!(
        core.supervisor_snapshot()
            .run(&final_failure)
            .unwrap()
            .failure
            .as_ref()
            .unwrap()
            .code,
        "does_not_fit"
    );
}

#[test]
fn no_remaining_fit_becomes_failed_does_not_fit() {
    let root = tempfile::tempdir().unwrap();
    let core = reopen(root.path());
    let input = input(vec![device("a")]);
    let run = core.supervisor_begin(fitted_plan(&input)).unwrap();
    core.supervisor_record_stage_failure(run, "a", StageFailure::Mesh, 10_000)
        .unwrap();
    assert_eq!(
        core.supervisor_replan(run, input, 10_001).unwrap(),
        ReplanOutcome::DoesNotFit
    );
    let snapshot = core.supervisor_snapshot();
    let record = snapshot.run(&run).unwrap();
    assert_eq!(record.state, RunState::Failed);
    assert_eq!(record.failure.as_ref().unwrap().code, "does_not_fit");
    assert_eq!(
        record.failure.as_ref().unwrap().message,
        "剩余设备无法容纳模型"
    );
    assert!(record.run != RunId([0; 16]));
}
