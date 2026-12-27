use cet_core::{RecoveryReport, ReplanInput, RunState, StageFailure, Supervisor};
use cet_fabric::{batch::SamplingParams, frame::RunId};
use cet_gateway::{
    BatchObservation, GatewayConfig, GatewayError, GenerationEvent, GenerationPipeline,
    GenerationRequest, GenerationStream, PipelineBatch, PipelineOutput, Scheduler, SelectedToken,
};
use cet_plan::plan::{Mode, Plan, Stage};
use cet_plan::{DeviceKind, Goal, ModelDescriptor, Objective, PlanDevice, Sensitivity, Trust};
use std::{
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

#[derive(Default)]
struct Gate {
    state: Mutex<(bool, bool)>,
    wake: Condvar,
}

impl Gate {
    fn wait_entered(&self) {
        let mut state = self.state.lock().unwrap();
        while !state.0 {
            state = self.wake.wait(state).unwrap();
        }
    }

    fn enter_and_wait(&self) {
        let mut state = self.state.lock().unwrap();
        state.0 = true;
        self.wake.notify_all();
        while !state.1 {
            state = self.wake.wait(state).unwrap();
        }
    }

    fn release(&self) {
        self.state.lock().unwrap().1 = true;
        self.wake.notify_all();
    }
}

type BatchLog = Arc<Mutex<Vec<BatchObservation>>>;
type ReleaseLog = Arc<Mutex<Vec<u64>>>;

struct RecoveryPipeline {
    calls: AtomicUsize,
    block_on: Option<(usize, Arc<Gate>)>,
    batches: Arc<Mutex<Vec<BatchObservation>>>,
    released: Arc<Mutex<Vec<u64>>>,
    closes: Arc<AtomicUsize>,
}

impl RecoveryPipeline {
    fn new(block_on: Option<(usize, Arc<Gate>)>) -> (Self, BatchLog, ReleaseLog) {
        let (pipeline, batches, released, _) = Self::with_close_log(block_on);
        (pipeline, batches, released)
    }

    fn with_close_log(
        block_on: Option<(usize, Arc<Gate>)>,
    ) -> (Self, BatchLog, ReleaseLog, Arc<AtomicUsize>) {
        let batches = Arc::new(Mutex::new(Vec::new()));
        let released = Arc::new(Mutex::new(Vec::new()));
        let closes = Arc::new(AtomicUsize::new(0));
        (
            Self {
                calls: AtomicUsize::new(0),
                block_on,
                batches: batches.clone(),
                released: released.clone(),
                closes: closes.clone(),
            },
            batches,
            released,
            closes,
        )
    }
}

impl GenerationPipeline for RecoveryPipeline {
    fn forward(&self, batch: PipelineBatch) -> cet_gateway::Result<PipelineOutput> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
        if self
            .block_on
            .as_ref()
            .is_some_and(|(target, _)| *target == call)
            && let Some((_, gate)) = &self.block_on
        {
            gate.enter_and_wait();
        }
        self.batches.lock().unwrap().push(batch.observation());
        Ok(PipelineOutput {
            tokens: batch
                .batch
                .sequences
                .iter()
                .map(|sequence| {
                    let input = sequence.tokens.as_ref().unwrap();
                    SelectedToken {
                        sequence: sequence.id,
                        token: (input.last().unwrap() * 3 + sequence.start_position as u32 + 1)
                            % 31,
                    }
                })
                .collect(),
            stage_ms: vec![1],
            hop_ms: vec![],
        })
    }

    fn prefix_available(&self, _tenant: &str, _hash: &str) -> cet_gateway::Result<bool> {
        Ok(false)
    }

    fn release(&self, sequence: u64) -> cet_gateway::Result<()> {
        self.released.lock().unwrap().push(sequence);
        Ok(())
    }

    fn close(&self) {
        self.closes.fetch_add(1, Ordering::SeqCst);
    }
}

fn scheduler(pipeline: RecoveryPipeline) -> Scheduler {
    Scheduler::new(
        GatewayConfig {
            prefill_chunk_tokens: 8,
            max_output_tokens: 8,
            max_wait: Duration::from_secs(2),
            ..GatewayConfig::default()
        },
        Box::new(pipeline),
    )
    .unwrap()
}

fn request(run: RunId) -> GenerationRequest {
    GenerationRequest {
        run,
        model_id: "tiny".into(),
        tenant_id: "tenant".into(),
        prompt: vec![1, 2],
        max_output_tokens: 3,
        sampling: SamplingParams::Greedy,
        eos_token: u32::MAX,
    }
}

async fn collect(mut stream: GenerationStream, mut tokens: Vec<u32>) -> Vec<u32> {
    loop {
        match stream.next().await {
            Some(Ok(GenerationEvent::Token { token })) => tokens.push(token),
            Some(Ok(GenerationEvent::Finished(_))) => return tokens,
            Some(Err(error)) => panic!("generation failed: {error}"),
            None => panic!("generation ended without a terminal result"),
        }
    }
}

async fn first_token(stream: &mut GenerationStream) -> u32 {
    match stream.next().await {
        Some(Ok(GenerationEvent::Token { token })) => token,
        other => panic!("expected first token, got {other:?}"),
    }
}

fn input(devices: Vec<PlanDevice>) -> ReplanInput {
    ReplanInput {
        model: ModelDescriptor {
            name: "recovery-test".into(),
            layers: 3,
            layer_bytes: vec![1024; 3],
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
    let plans = cet_plan::search::plan(
        &input.model,
        &input.devices,
        &input.links,
        &input.goal,
        &Default::default(),
    )
    .unwrap();
    let mut plan = plans
        .alternatives
        .into_iter()
        .next()
        .or(plans.baseline)
        .unwrap();
    plan.mode = Mode::Pipeline;
    plan.replicas = vec![
        input
            .devices
            .iter()
            .enumerate()
            .map(|(index, device)| Stage {
                device: device.id.clone(),
                layer_lo: index as u32,
                layer_hi: index as u32 + 1,
                holds_embed: index == 0,
                holds_head: index + 1 == input.devices.len(),
                weight_bytes: 1024,
                kv_bytes: 8192,
                ms_per_token: 1.0,
            })
            .collect(),
    ];
    plan
}

fn serving(run_input: &ReplanInput) -> (Supervisor, RunId) {
    let mut supervisor = Supervisor::default();
    let run = supervisor.begin(fitted_plan(run_input)).unwrap();
    for state in [
        RunState::Approving,
        RunState::Staging,
        RunState::Loading,
        RunState::Warm,
        RunState::Serving,
    ] {
        supervisor.transition(run, state).unwrap();
    }
    (supervisor, run)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn middle_stage_loss_rebuilds_and_replays_retained_history() {
    let run_input = input(vec![device("a"), device("b"), device("c")]);
    let (mut supervisor, old_run) = serving(&run_input);
    let gate = Arc::new(Gate::default());
    let (old_pipeline, _, old_releases) = RecoveryPipeline::new(Some((2, gate.clone())));
    let scheduler = scheduler(old_pipeline);
    let mut stream = scheduler.submit(request(old_run)).unwrap();
    let id = stream.request_id();
    let first = first_token(&mut stream).await;
    gate.wait_entered();
    scheduler.pause_run(old_run).unwrap();
    assert!(matches!(
        scheduler.submit(request(old_run)),
        Err(GatewayError::Retryable(_))
    ));
    let middle = supervisor.run(&old_run).unwrap().plan.replicas[0][1]
        .device
        .clone();
    supervisor
        .record_stage_failure(old_run, &middle, StageFailure::Forward, 1_000)
        .unwrap();
    let new_run = match supervisor.recover(old_run, run_input.clone(), 1_001) {
        Ok(RecoveryReport::Rebuilt {
            old_run: old,
            new_run,
        }) => {
            assert_eq!(old, old_run);
            new_run
        }
        Ok(other) => {
            gate.release();
            panic!("unexpected recovery: {other:?}");
        }
        Err(error) => {
            gate.release();
            panic!("recovery failed: {error}");
        }
    };
    let (new_pipeline, new_batches, _) = RecoveryPipeline::new(None);
    gate.release();
    scheduler
        .recover_pipeline(old_run, new_run, Box::new(new_pipeline))
        .unwrap();
    let tokens = collect(stream, vec![first]).await;
    assert_eq!(tokens.len(), 3);
    assert!(old_releases.lock().unwrap().contains(&id));
    assert_eq!(new_batches.lock().unwrap()[0].prefill_tokens, 3);
    assert!(matches!(
        scheduler.submit(request(old_run)),
        Err(GatewayError::Retryable(_))
    ));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn recover_current_replays_without_closing_the_reused_pipeline() {
    let old_run = RunId([21; 16]);
    let new_run = RunId([22; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, batches, releases, closes) =
        RecoveryPipeline::with_close_log(Some((2, gate.clone())));
    let scheduler = scheduler(pipeline);
    let mut stream = scheduler.submit(request(old_run)).unwrap();
    let id = stream.request_id();
    let first = first_token(&mut stream).await;
    gate.wait_entered();
    scheduler.pause_run(old_run).unwrap();
    gate.release();
    scheduler.recover_current(old_run, new_run).unwrap();
    assert_eq!(closes.load(Ordering::SeqCst), 0);
    let tokens = collect(stream, vec![first]).await;
    assert_eq!(
        tokens.len(),
        3,
        "tokens={tokens:?} batches={:?}",
        batches.lock().unwrap()
    );
    assert!(releases.lock().unwrap().contains(&id));
    assert!(
        batches
            .lock()
            .unwrap()
            .iter()
            .any(|batch| batch.prefill_tokens == 3)
    );
    assert!(matches!(
        scheduler.submit(request(old_run)),
        Err(GatewayError::Retryable(_))
    ));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cancellation_during_recovery_is_not_replayed() {
    let old_run = RunId([23; 16]);
    let new_run = RunId([24; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, batches, releases) = RecoveryPipeline::new(Some((2, gate.clone())));
    let scheduler = scheduler(pipeline);
    let mut stream = scheduler.submit(request(old_run)).unwrap();
    let id = stream.request_id();
    first_token(&mut stream).await;
    gate.wait_entered();
    scheduler.pause_run(old_run).unwrap();
    stream.cancel();
    gate.release();
    tokio::time::timeout(Duration::from_secs(1), async {
        while !releases.lock().unwrap().contains(&id) {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    })
    .await
    .unwrap();
    scheduler.recover_current(old_run, new_run).unwrap();
    assert!(
        tokio::time::timeout(Duration::from_secs(1), stream.next())
            .await
            .unwrap()
            .is_none()
    );
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert_eq!(batches.lock().unwrap().len(), 2);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn no_fit_fails_in_flight_requests_explicitly() {
    let run_input = input(vec![device("a"), device("b"), device("c")]);
    let (mut supervisor, run) = serving(&run_input);
    let gate = Arc::new(Gate::default());
    let (pipeline, _, _) = RecoveryPipeline::new(Some((2, gate.clone())));
    let scheduler = scheduler(pipeline);
    let mut stream = scheduler.submit(request(run)).unwrap();
    first_token(&mut stream).await;
    gate.wait_entered();
    scheduler.pause_run(run).unwrap();
    let middle = supervisor.run(&run).unwrap().plan.replicas[0][1]
        .device
        .clone();
    supervisor
        .record_stage_failure(run, &middle, StageFailure::Forward, 2_000)
        .unwrap();
    let report = supervisor
        .recover(
            run,
            ReplanInput {
                devices: vec![device(&middle)],
                ..run_input
            },
            2_001,
        )
        .unwrap();
    assert!(matches!(report, RecoveryReport::Failed { ref reason } if reason == "does_not_fit"));
    scheduler.fail_run(run).unwrap();
    gate.release();
    let event = tokio::time::timeout(Duration::from_secs(1), stream.next())
        .await
        .unwrap();
    assert!(matches!(event, Some(Err(GatewayError::Retryable(_)))));
}
