use cet_fabric::{batch::SamplingParams, frame::RunId};
use cet_gateway::{
    BatchObservation, GatewayConfig, GatewayError, GenerationEvent, GenerationPipeline,
    GenerationRequest, GenerationStream, GenerationUsage, PipelineBatch, PipelineOutput, Scheduler,
    SelectedToken,
};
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

struct MockPipeline {
    gate: Option<Arc<Gate>>,
    calls: AtomicUsize,
    block_on: usize,
    batches: Arc<Mutex<Vec<BatchObservation>>>,
    released: Arc<Mutex<Vec<u64>>>,
}

impl MockPipeline {
    fn new(gate: Option<Arc<Gate>>) -> (Self, BatchLog, ReleaseLog) {
        (
            Self {
                gate,
                calls: AtomicUsize::new(0),
                block_on: 1,
                batches: Arc::new(Mutex::new(Vec::new())),
                released: Arc::new(Mutex::new(Vec::new())),
            },
            Arc::new(Mutex::new(Vec::new())),
            Arc::new(Mutex::new(Vec::new())),
        )
    }
}

impl GenerationPipeline for MockPipeline {
    fn forward(&self, batch: PipelineBatch) -> cet_gateway::Result<PipelineOutput> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
        if call == self.block_on
            && let Some(gate) = &self.gate
        {
            gate.enter_and_wait();
        }
        let observation = batch.observation();
        self.batches.lock().unwrap().push(observation);
        let tokens = batch
            .batch
            .sequences
            .iter()
            .map(|sequence| {
                let input = sequence.tokens.as_ref().unwrap();
                let last = *input.last().unwrap();
                SelectedToken {
                    sequence: sequence.id,
                    token: (last * 3 + sequence.start_position as u32 + 1) % 31,
                }
            })
            .collect();
        Ok(PipelineOutput {
            tokens,
            stage_ms: vec![1],
            hop_ms: vec![],
        })
    }

    fn prefix_available(&self, _tenant_id: &str, _hash: &str) -> cet_gateway::Result<bool> {
        Ok(false)
    }

    fn release(&self, sequence: u64) -> cet_gateway::Result<()> {
        self.released.lock().unwrap().push(sequence);
        Ok(())
    }

    fn close(&self) {}
}

fn mock_pipeline(gate: Option<Arc<Gate>>) -> (MockPipeline, BatchLog, ReleaseLog) {
    let (pipeline, _, _) = MockPipeline::new(gate);
    let batches = pipeline.batches.clone();
    let released = pipeline.released.clone();
    (pipeline, batches, released)
}

fn mock_pipeline_on(call: usize, gate: Option<Arc<Gate>>) -> (MockPipeline, BatchLog, ReleaseLog) {
    let (mut pipeline, _, _) = MockPipeline::new(gate);
    pipeline.block_on = call;
    let batches = pipeline.batches.clone();
    let released = pipeline.released.clone();
    (pipeline, batches, released)
}

fn request(run: RunId, prompt: Vec<u32>, max_output_tokens: u32) -> GenerationRequest {
    GenerationRequest {
        run,
        model_id: "tiny".into(),
        tenant_id: "tenant".into(),
        prompt,
        max_output_tokens,
        sampling: SamplingParams::Greedy,
        eos_token: u32::MAX,
    }
}

fn config() -> GatewayConfig {
    GatewayConfig {
        prefill_chunk_tokens: 2,
        max_output_tokens: 16,
        ..GatewayConfig::default()
    }
}

async fn collect(mut stream: GenerationStream) -> (u64, Vec<u32>, GenerationUsage) {
    let id = stream.request_id();
    let mut tokens = Vec::new();
    loop {
        match stream.next().await {
            Some(Ok(GenerationEvent::Token { token })) => tokens.push(token),
            Some(Ok(GenerationEvent::Finished(usage))) => return (id, tokens, usage),
            Some(Err(error)) => panic!("generation failed: {error}"),
            None => panic!("generation ended without a terminal result"),
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn two_ready_requests_reach_one_engine_batch_and_match_isolated_results() {
    let run = RunId([1; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, batches, _) = mock_pipeline(Some(gate.clone()));
    let scheduler = Scheduler::new(config(), Box::new(pipeline)).unwrap();
    let first = scheduler.submit(request(run, vec![1, 2, 3], 3)).unwrap();
    gate.wait_entered();
    let second = scheduler.submit(request(run, vec![4, 5, 6], 3)).unwrap();
    gate.release();
    let concurrent = tokio::join!(collect(first), collect(second));
    assert!(
        batches
            .lock()
            .unwrap()
            .iter()
            .any(|batch| batch.sequences.len() == 2)
    );
    assert!(
        batches
            .lock()
            .unwrap()
            .iter()
            .any(|batch| batch.prefill_tokens > 0 && batch.decode_tokens > 0)
    );

    let mut isolated = Vec::new();
    for prompt in [vec![1, 2, 3], vec![4, 5, 6]] {
        let (pipeline, _, _) = mock_pipeline(None);
        let scheduler = Scheduler::new(config(), Box::new(pipeline)).unwrap();
        isolated.push(
            collect(scheduler.submit(request(run, prompt, 3)).unwrap())
                .await
                .1,
        );
    }
    assert_eq!(concurrent.0.1, isolated[0]);
    assert_eq!(concurrent.1.1, isolated[1]);
    assert_eq!(concurrent.0.2.input_tokens, 3);
    assert_eq!(concurrent.0.2.output_tokens, 3);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn queue_overflow_and_wait_deadline_return_explicit_busy() {
    let run = RunId([2; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, batches, _) = mock_pipeline(Some(gate.clone()));
    let mut config = config();
    config.queue_capacity = 1;
    config.max_wait = Duration::from_millis(30);
    let scheduler = Scheduler::new(config, Box::new(pipeline)).unwrap();
    let first = scheduler.submit(request(run, vec![1], 1)).unwrap();
    gate.wait_entered();
    let mut waiting = scheduler.submit(request(run, vec![2], 1)).unwrap();
    let waiting_id = waiting.request_id();
    assert!(matches!(
        scheduler.submit(request(run, vec![3], 1)),
        Err(GatewayError::Busy { .. })
    ));
    let expired = tokio::time::timeout(Duration::from_secs(1), waiting.next())
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(expired, Err(GatewayError::Busy { .. })));
    gate.release();
    collect(first).await;
    drop(scheduler);
    let batches = batches.lock().unwrap();
    assert!(batches.flatten_sequences().all(|id| id != waiting_id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn started_generation_stream_returns_a_bounded_error() {
    let run = RunId([94; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, _, _) = mock_pipeline(Some(gate.clone()));
    let mut config = config();
    config.response_timeout = Duration::from_millis(30);
    let scheduler = Scheduler::new(config, Box::new(pipeline)).unwrap();
    let mut stream = scheduler.submit(request(run, vec![1], 1)).unwrap();
    gate.wait_entered();
    let result = tokio::time::timeout(Duration::from_millis(200), stream.next()).await;
    gate.release();
    let result = result
        .expect("started stream must not wait forever")
        .expect("stream should return an error");
    assert!(matches!(result, Err(GatewayError::Retryable(_))));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cancelled_or_disconnected_requests_never_enter_later_batches() {
    let run = RunId([3; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, batches, released) = mock_pipeline(Some(gate.clone()));
    let mut config = config();
    config.queue_capacity = 4;
    let scheduler = Scheduler::new(config, Box::new(pipeline)).unwrap();
    let mut active = scheduler.submit(request(run, vec![1], 2)).unwrap();
    let active_id = active.request_id();
    gate.wait_entered();
    let queued = scheduler.submit(request(run, vec![2], 2)).unwrap();
    let disconnected = scheduler.submit(request(run, vec![3], 2)).unwrap();
    let queued_id = queued.request_id();
    let disconnected_id = disconnected.request_id();
    drop(queued);
    drop(disconnected);
    active.cancel();
    gate.release();
    assert!(active.next().await.is_none());
    drop(scheduler);
    let batches = batches.lock().unwrap();
    let sequences = batches.flatten_sequences().collect::<Vec<_>>();
    assert!(!sequences.contains(&queued_id));
    assert!(!sequences.contains(&disconnected_id));
    assert_eq!(sequences, vec![active_id]);
    assert!(released.lock().unwrap().contains(&active_id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn drain_rejects_new_requests_and_stops_after_inflight() {
    let run = RunId([4; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, _, released) = mock_pipeline_on(2, Some(gate.clone()));
    let scheduler = Arc::new(Scheduler::new(config(), Box::new(pipeline)).unwrap());
    let mut stream = scheduler.submit(request(run, vec![1, 2], 3)).unwrap();
    let id = stream.request_id();
    assert!(matches!(
        stream.next().await,
        Some(Ok(GenerationEvent::Token { .. }))
    ));
    gate.wait_entered();
    let draining = {
        let scheduler = scheduler.clone();
        tokio::task::spawn_blocking(move || scheduler.drain(run, Duration::from_millis(20)))
    };
    tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            match scheduler.submit(request(run, vec![3], 1)) {
                Err(GatewayError::Retryable(_)) => break,
                Err(error) => panic!("unexpected admission error: {error}"),
                Ok(stream) => {
                    drop(stream);
                    tokio::task::yield_now().await;
                }
            }
        }
    })
    .await
    .unwrap();
    draining.await.unwrap().unwrap();
    gate.release();
    let terminal = tokio::time::timeout(Duration::from_secs(1), stream.next())
        .await
        .unwrap();
    assert!(matches!(terminal, Some(Err(GatewayError::Retryable(_)))));
    assert!(released.lock().unwrap().contains(&id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stats_report_queue_depth_active_and_recent_token_rate() {
    let run = RunId([7; 16]);
    let gate = Arc::new(Gate::default());
    let (pipeline, _, _) = mock_pipeline(Some(gate.clone()));
    let scheduler = Scheduler::new(config(), Box::new(pipeline)).unwrap();
    let first = scheduler.submit(request(run, vec![1, 2, 3], 3)).unwrap();
    gate.wait_entered();
    let second = scheduler.submit(request(run, vec![4, 5, 6], 3)).unwrap();
    let pending = scheduler.stats(run);
    assert_eq!(pending.active, 1);
    assert!(pending.queued >= 1);
    assert_eq!(pending.completed_tokens, 0);
    assert_eq!(pending.tokens_per_second, 0.0);
    gate.release();
    let (first_result, second_result) = tokio::join!(collect(first), collect(second));
    assert_eq!(first_result.1.len(), 3);
    assert_eq!(second_result.1.len(), 3);
    let done = scheduler.stats(run);
    assert_eq!(done.completed_tokens, 6);
    assert!(done.tokens_per_second > 0.0);
    assert_eq!(done.active, 0);
    assert_eq!(done.queued, 0);
    assert!(!done.stage_ms.is_empty());
    assert!(done.last_batch_sequences >= 1);
}

#[test]
fn stats_for_an_unknown_run_are_zero() {
    let (pipeline, _, _) = mock_pipeline(None);
    let scheduler = Scheduler::new(config(), Box::new(pipeline)).unwrap();
    let stats = scheduler.stats(RunId([3; 16]));
    assert_eq!(stats.queued, 0);
    assert_eq!(stats.active, 0);
    assert_eq!(stats.completed_tokens, 0);
    assert_eq!(stats.tokens_per_second, 0.0);
    assert!(stats.stage_ms.is_empty());
    assert!(stats.hop_ms.is_empty());
    assert_eq!(stats.last_batch_sequences, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stats_follow_the_replacement_run() {
    let old_run = RunId([9; 16]);
    let new_run = RunId([10; 16]);
    let (pipeline, _, _) = mock_pipeline(None);
    let scheduler = Scheduler::new(config(), Box::new(pipeline)).unwrap();
    let (_, _, usage) = collect(
        scheduler
            .submit(request(old_run, vec![1, 2, 3], 4))
            .unwrap(),
    )
    .await;
    assert_eq!(usage.output_tokens, 4);
    let before = scheduler.stats(old_run);
    assert_eq!(before.completed_tokens, 4);
    scheduler.pause_run(old_run).unwrap();
    scheduler.recover_current(old_run, new_run).unwrap();
    let carried = scheduler.stats(new_run);
    assert_eq!(carried.completed_tokens, 4);
    assert_eq!(scheduler.stats(old_run).completed_tokens, 0);
}

trait ObservationIds {
    fn flatten_sequences(&self) -> impl Iterator<Item = u64> + '_;
}

impl ObservationIds for Vec<BatchObservation> {
    fn flatten_sequences(&self) -> impl Iterator<Item = u64> + '_ {
        self.iter()
            .flat_map(|batch| batch.sequences.iter().copied())
    }
}
