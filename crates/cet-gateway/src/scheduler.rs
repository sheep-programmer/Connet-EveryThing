use crate::{GatewayConfig, GatewayError, PrefixDirective, PrefixIndex, PrefixKey, Result};
use cet_engine::{Batch, Sequence};
use cet_fabric::{batch::SamplingParams, frame::RunId};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque},
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::JoinHandle,
    time::Instant,
};
use tokio::sync::mpsc;

const MAX_ACTIVE: usize = 64;
const MAX_TOKENS: usize = 4096;

#[derive(Debug, Clone)]
pub struct GenerationRequest {
    pub run: RunId,
    pub model_id: String,
    pub tenant_id: String,
    pub prompt: Vec<u32>,
    pub max_output_tokens: u32,
    pub sampling: SamplingParams,
    pub eos_token: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GenerationUsage {
    pub input_tokens: u32,
    pub output_tokens: u32,
}

#[derive(Debug, Clone)]
pub struct UsageMetadata {
    pub request_id: String,
    pub run: RunId,
    pub model_id: String,
    pub tenant_id: String,
    pub input_tokens: u32,
    pub output_tokens: u32,
    pub stage_ms: Vec<u64>,
}

pub trait UsageObserver: Send + Sync + 'static {
    fn record_usage(&self, usage: UsageMetadata) -> Result<()>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GenerationEvent {
    Token { token: u32 },
    Finished(GenerationUsage),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectedToken {
    pub sequence: u64,
    pub token: u32,
}

#[derive(Debug, Default)]
pub struct PipelineOutput {
    pub tokens: Vec<SelectedToken>,
    pub stage_ms: Vec<u64>,
    pub hop_ms: Vec<u64>,
}

pub struct PipelineBatch {
    pub batch: Batch,
    pub sampling: SamplingParams,
    pub prefixes: Vec<Option<PrefixDirective>>,
    prefill: Vec<bool>,
    tenants: Vec<String>,
}

impl PipelineBatch {
    pub fn new(
        batch: Batch,
        sampling: SamplingParams,
        prefixes: Vec<Option<PrefixDirective>>,
        prefill: Vec<bool>,
    ) -> Self {
        Self {
            batch,
            sampling,
            prefixes,
            prefill,
            tenants: Vec::new(),
        }
    }

    pub fn with_tenants(mut self, tenants: Vec<String>) -> Self {
        self.tenants = tenants;
        self
    }

    pub fn tenant(&self, index: usize) -> Option<&str> {
        self.tenants.get(index).map(String::as_str)
    }

    pub fn is_prefill(&self, index: usize) -> Option<bool> {
        self.prefill.get(index).copied()
    }

    pub fn observation(&self) -> BatchObservation {
        let mut observation = BatchObservation {
            sequences: self
                .batch
                .sequences
                .iter()
                .map(|sequence| sequence.id)
                .collect(),
            prefill_tokens: 0,
            decode_tokens: 0,
        };
        for (sequence, prefill) in self.batch.sequences.iter().zip(&self.prefill) {
            let count = sequence.tokens.as_ref().map_or(0, Vec::len);
            if *prefill {
                observation.prefill_tokens += count;
            } else {
                observation.decode_tokens += count;
            }
        }
        observation
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BatchObservation {
    pub sequences: Vec<u64>,
    pub prefill_tokens: usize,
    pub decode_tokens: usize,
}

pub trait GenerationPipeline: Send + Sync + 'static {
    fn forward(&self, batch: PipelineBatch) -> Result<PipelineOutput>;
    fn prefix_available(&self, tenant_id: &str, hash: &str) -> Result<bool>;
    fn release(&self, sequence: u64) -> Result<()>;
    fn close(&self);
}

#[derive(Clone)]
struct Queued {
    id: u64,
    request: GenerationRequest,
    input_tokens: u32,
    submitted: Instant,
    started: Arc<AtomicBool>,
    cancelled: Arc<AtomicBool>,
    sender: mpsc::Sender<Result<GenerationEvent>>,
}

struct Active {
    queued: Queued,
    pipeline: Arc<dyn GenerationPipeline>,
    prefill_offset: usize,
    generated: Vec<u32>,
    revision: u64,
    prefix_checked: bool,
    restore: Option<PrefixKey>,
    save: Option<PrefixKey>,
    stage_ms: Vec<u64>,
    usage_recorded: bool,
}

const MAX_STAT_SAMPLES: usize = 256;
const STATS_WINDOW: std::time::Duration = std::time::Duration::from_secs(5);

/// Bounded counters for one cluster run, read by the run view.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SchedulerStats {
    pub queued: usize,
    pub active: usize,
    pub completed_tokens: u64,
    pub tokens_per_second: f64,
    pub stage_ms: Vec<u64>,
    pub hop_ms: Vec<u64>,
    pub last_batch_sequences: usize,
}

#[derive(Debug, Default)]
struct RunStats {
    completed_tokens: u64,
    samples: VecDeque<(Instant, u64)>,
    stage_ms: Vec<u64>,
    hop_ms: Vec<u64>,
    last_batch_sequences: usize,
}

impl RunStats {
    fn record(&mut self, at: Instant) {
        self.completed_tokens = self.completed_tokens.saturating_add(1);
        self.samples.push_back((at, self.completed_tokens));
        while self.samples.len() > MAX_STAT_SAMPLES {
            self.samples.pop_front();
        }
    }

    /// Tokens per second over the last [`STATS_WINDOW`]; stale samples are dropped.
    fn rate(&mut self, now: Instant) -> f64 {
        while self
            .samples
            .front()
            .is_some_and(|(at, _)| now.saturating_duration_since(*at) > STATS_WINDOW)
        {
            self.samples.pop_front();
        }
        let (Some((first_at, first)), Some((last_at, last))) =
            (self.samples.front(), self.samples.back())
        else {
            return 0.0;
        };
        let elapsed = last_at.saturating_duration_since(*first_at).as_secs_f64();
        if elapsed <= 0.0 || last < first {
            return 0.0;
        }
        (last - first) as f64 / elapsed
    }
}

struct State {
    queue: VecDeque<Queued>,
    suspended: BTreeMap<u64, Active>,
    active_runs: HashMap<RunId, usize>,
    failed_runs: HashSet<RunId>,
    paused_runs: HashSet<RunId>,
    draining_runs: HashMap<RunId, Instant>,
    replacements: HashMap<RunId, RunId>,
    stats: HashMap<RunId, RunStats>,
    revision: u64,
    shutdown: bool,
}

struct Shared {
    config: GatewayConfig,
    state: Mutex<State>,
    wake: Condvar,
    next_id: AtomicU64,
    pipeline: Mutex<Arc<dyn GenerationPipeline>>,
    usage_observer: Mutex<Option<Arc<dyn UsageObserver>>>,
    prefixes: PrefixIndex,
}

pub struct Scheduler {
    shared: Arc<Shared>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

pub struct GenerationStream {
    id: u64,
    receiver: mpsc::Receiver<Result<GenerationEvent>>,
    submitted: Instant,
    max_wait: std::time::Duration,
    response_timeout: std::time::Duration,
    started: Arc<AtomicBool>,
    started_deadline: Option<Instant>,
    cancelled: Arc<AtomicBool>,
    terminal: bool,
}

impl Scheduler {
    pub fn new(config: GatewayConfig, pipeline: Box<dyn GenerationPipeline>) -> Result<Self> {
        config.validate()?;
        let shared = Arc::new(Shared {
            config,
            state: Mutex::new(State {
                queue: VecDeque::new(),
                suspended: BTreeMap::new(),
                active_runs: HashMap::new(),
                failed_runs: HashSet::new(),
                paused_runs: HashSet::new(),
                draining_runs: HashMap::new(),
                replacements: HashMap::new(),
                stats: HashMap::new(),
                revision: 0,
                shutdown: false,
            }),
            wake: Condvar::new(),
            next_id: AtomicU64::new(1),
            pipeline: Mutex::new(Arc::from(pipeline)),
            usage_observer: Mutex::new(None),
            prefixes: PrefixIndex::new(1024)?,
        });
        let worker_shared = shared.clone();
        let worker = std::thread::Builder::new()
            .name("cet-gateway-scheduler".into())
            .spawn(move || run_worker(worker_shared))
            .map_err(|error| GatewayError::Internal(format!("无法启动调度线程：{error}")))?;
        Ok(Self {
            shared,
            worker: Mutex::new(Some(worker)),
        })
    }

    /// Counters for one run. Unknown runs report zeroes and create no state.
    pub fn stats(&self, run: RunId) -> SchedulerStats {
        let Ok(mut state) = self.shared.state.lock() else {
            return SchedulerStats::default();
        };
        let queued = state
            .queue
            .iter()
            .filter(|queued| queued.request.run == run)
            .count();
        let active = state.active_runs.get(&run).copied().unwrap_or(0);
        let now = Instant::now();
        let Some(stats) = state.stats.get_mut(&run) else {
            return SchedulerStats {
                queued,
                active,
                ..SchedulerStats::default()
            };
        };
        SchedulerStats {
            queued,
            active,
            completed_tokens: stats.completed_tokens,
            tokens_per_second: stats.rate(now),
            stage_ms: stats.stage_ms.clone(),
            hop_ms: stats.hop_ms.clone(),
            last_batch_sequences: stats.last_batch_sequences,
        }
    }

    pub fn set_usage_observer(&self, observer: Arc<dyn UsageObserver>) -> Result<()> {
        *self
            .shared
            .usage_observer
            .lock()
            .map_err(|_| GatewayError::Internal("用量观察者锁已损坏".into()))? = Some(observer);
        Ok(())
    }

    pub fn submit(&self, request: GenerationRequest) -> Result<GenerationStream> {
        if request.prompt.is_empty()
            || request.prompt.len() > u32::MAX as usize
            || request.model_id.is_empty()
            || request.tenant_id.is_empty()
            || request.max_output_tokens == 0
            || request.max_output_tokens > self.shared.config.max_output_tokens
            || matches!(
                request.sampling,
                SamplingParams::Temperature {
                    millicelsius: 0,
                    ..
                }
            )
        {
            return Err(GatewayError::Invalid("生成请求参数无效".into()));
        }
        let id = loop {
            let id = self.shared.next_id.load(Ordering::Relaxed);
            let next = id
                .checked_add(1)
                .ok_or_else(|| GatewayError::Internal("请求 ID 已耗尽".into()))?;
            if self
                .shared
                .next_id
                .compare_exchange_weak(id, next, Ordering::Relaxed, Ordering::Relaxed)
                .is_ok()
            {
                break id;
            }
        };
        let capacity = request.max_output_tokens as usize + 2;
        let (sender, receiver) = mpsc::channel(capacity);
        let started = Arc::new(AtomicBool::new(false));
        let cancelled = Arc::new(AtomicBool::new(false));
        let submitted = Instant::now();
        let mut state = self
            .shared
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
        if state.shutdown
            || state.failed_runs.contains(&request.run)
            || state.paused_runs.contains(&request.run)
            || state.draining_runs.contains_key(&request.run)
        {
            return Err(GatewayError::Retryable("当前运行不接受新请求".into()));
        }
        state
            .queue
            .retain(|queued| !queued.cancelled.load(Ordering::Relaxed));
        if state.queue.len() >= self.shared.config.queue_capacity {
            return Err(GatewayError::Busy {
                retry_after_ms: duration_ms(self.shared.config.max_wait),
            });
        }
        let input_tokens = u32::try_from(request.prompt.len())
            .map_err(|_| GatewayError::Invalid("生成请求参数无效".into()))?;
        state.queue.push_back(Queued {
            id,
            request,
            input_tokens,
            submitted,
            started: started.clone(),
            cancelled: cancelled.clone(),
            sender,
        });
        drop(state);
        self.shared.wake.notify_one();
        Ok(GenerationStream {
            id,
            receiver,
            submitted,
            max_wait: self.shared.config.max_wait,
            response_timeout: self.shared.config.response_timeout,
            started,
            started_deadline: None,
            cancelled,
            terminal: false,
        })
    }

    pub fn replace_pipeline(&self, pipeline: Box<dyn GenerationPipeline>) -> Result<()> {
        self.shared.prefixes.clear();
        let mut state = self
            .shared
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
        state.revision = next_revision(state.revision)?;
        state.failed_runs.clear();
        let previous = {
            let mut slot = self
                .shared
                .pipeline
                .lock()
                .map_err(|_| GatewayError::Internal("流水线锁已损坏".into()))?;
            std::mem::replace(&mut *slot, Arc::from(pipeline))
        };
        drop(state);
        previous.close();
        self.shared.wake.notify_all();
        Ok(())
    }

    pub fn pause_run(&self, run: RunId) -> Result<()> {
        self.shared.prefixes.invalidate_run(run);
        let mut state = self
            .shared
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
        if state.failed_runs.contains(&run) {
            return Err(GatewayError::Retryable("集群运行已失败".into()));
        }
        state.paused_runs.insert(run);
        drop(state);
        self.shared.wake.notify_all();
        Ok(())
    }

    pub fn recover_pipeline(
        &self,
        old_run: RunId,
        new_run: RunId,
        pipeline: Box<dyn GenerationPipeline>,
    ) -> Result<()> {
        self.recover(old_run, new_run, Some(pipeline))
    }

    pub fn recover_current(&self, old_run: RunId, new_run: RunId) -> Result<()> {
        self.recover(old_run, new_run, None)
    }

    fn recover(
        &self,
        old_run: RunId,
        new_run: RunId,
        pipeline: Option<Box<dyn GenerationPipeline>>,
    ) -> Result<()> {
        if old_run == new_run {
            return Err(GatewayError::Invalid("恢复必须更换 run ID".into()));
        }
        self.shared.prefixes.invalidate_run(old_run);
        let mut state = self
            .shared
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
        if !state.paused_runs.contains(&old_run) || state.failed_runs.contains(&new_run) {
            return Err(GatewayError::Invalid("恢复 run 状态无效".into()));
        }
        let previous = if let Some(pipeline) = pipeline {
            let mut slot = self
                .shared
                .pipeline
                .lock()
                .map_err(|_| GatewayError::Internal("流水线锁已损坏".into()))?;
            Some(std::mem::replace(&mut *slot, Arc::from(pipeline)))
        } else {
            None
        };
        state.replacements.insert(old_run, new_run);
        if let Some(stats) = state.stats.remove(&old_run) {
            state.stats.insert(new_run, stats);
        }
        state.failed_runs.remove(&new_run);
        state.paused_runs.remove(&new_run);
        state.draining_runs.remove(&new_run);
        for queued in &mut state.queue {
            if queued.request.run == old_run {
                queued.request.run = new_run;
            }
        }
        let suspended = std::mem::take(&mut state.suspended);
        for (_, active) in suspended {
            if active.queued.request.run == old_run {
                if !active.queued.cancelled.load(Ordering::Relaxed) {
                    state.queue.push_back(replay(&active, new_run)?);
                }
            } else {
                state.suspended.insert(active.queued.id, active);
            }
        }
        state.revision = next_revision(state.revision)?;
        drop(state);
        if let Some(previous) = previous {
            previous.close();
        }
        self.shared.wake.notify_all();
        Ok(())
    }

    pub fn drain(&self, run: RunId, timeout: std::time::Duration) -> Result<()> {
        self.shared.prefixes.invalidate_run(run);
        let deadline = Instant::now() + timeout;
        let mut state = self
            .shared
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
        state.draining_runs.insert(run, deadline);
        let mut retained = VecDeque::new();
        while let Some(queued) = state.queue.pop_front() {
            if queued.request.run == run {
                fail(
                    &self.shared,
                    &queued,
                    &[],
                    0,
                    GatewayError::Retryable("集群运行正在排空".into()),
                );
            } else {
                retained.push_back(queued);
            }
        }
        state.queue = retained;
        self.shared.wake.notify_all();
        while state.active_runs.get(&run).copied().unwrap_or(0) > 0 {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let (next, _) = self
                .shared
                .wake
                .wait_timeout(state, deadline.saturating_duration_since(now))
                .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
            state = next;
        }
        self.shared.wake.notify_all();
        Ok(())
    }

    pub fn fail_run(&self, run: RunId) -> Result<()> {
        self.shared.prefixes.invalidate_run(run);
        let mut state = self
            .shared
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("调度状态锁已损坏".into()))?;
        state.failed_runs.insert(run);
        drop(state);
        self.shared.wake.notify_all();
        Ok(())
    }
}

impl Drop for Scheduler {
    fn drop(&mut self) {
        if let Ok(mut state) = self.shared.state.lock() {
            state.shutdown = true;
            self.shared.wake.notify_all();
        }
        if let Ok(mut worker) = self.worker.lock()
            && let Some(worker) = worker.take()
        {
            let _ = worker.join();
        }
    }
}

impl GenerationStream {
    pub fn request_id(&self) -> u64 {
        self.id
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }

    pub async fn next(&mut self) -> Option<Result<GenerationEvent>> {
        if self.terminal {
            return None;
        }
        let deadline = if self.started.load(Ordering::Relaxed) {
            *self
                .started_deadline
                .get_or_insert_with(|| Instant::now() + self.response_timeout)
        } else {
            self.submitted + self.max_wait
        };
        let deadline = tokio::time::Instant::from_std(deadline);
        let event = match tokio::time::timeout_at(deadline, self.receiver.recv()).await {
            Ok(event) => {
                if self.started.load(Ordering::Relaxed) {
                    self.started_deadline = Some(Instant::now() + self.response_timeout);
                }
                event
            }
            Err(_) => {
                self.cancel();
                self.terminal = true;
                return Some(Err(if self.started.load(Ordering::Relaxed) {
                    GatewayError::Retryable("生成等待流水线响应超时".into())
                } else {
                    GatewayError::Busy {
                        retry_after_ms: duration_ms(self.max_wait),
                    }
                }));
            }
        };
        self.terminal = event.as_ref().is_none_or(|event| {
            event.is_err() || matches!(event, Ok(GenerationEvent::Finished(_)))
        });
        event
    }
}

impl Drop for GenerationStream {
    fn drop(&mut self) {
        self.cancel();
    }
}

fn run_worker(shared: Arc<Shared>) {
    let mut active = BTreeMap::<u64, Active>::new();
    loop {
        let Ok(mut state) = shared.state.lock() else {
            break;
        };
        if state.shutdown {
            for queued in state.queue.drain(..) {
                fail(
                    shared.as_ref(),
                    &queued,
                    &[],
                    0,
                    GatewayError::Retryable("网关正在关闭".into()),
                );
            }
            drop(state);
            fail_all(&shared, &mut active, "网关正在关闭");
            break;
        }
        let revision = state.revision;
        let failed_runs = state.failed_runs.clone();
        let paused_runs = state.paused_runs.clone();
        let draining_runs = state.draining_runs.clone();
        let pipeline = shared
            .pipeline
            .lock()
            .map_err(|_| GatewayError::Internal("流水线锁已损坏".into()))
            .map(|pipeline| Arc::clone(&pipeline));
        let Ok(pipeline) = pipeline else {
            break;
        };
        let now = Instant::now();
        let mut retained = VecDeque::new();
        while let Some(queued) = state.queue.pop_front() {
            if queued.cancelled.load(Ordering::Relaxed) {
                continue;
            }
            if failed_runs.contains(&queued.request.run) {
                fail(
                    shared.as_ref(),
                    &queued,
                    &[],
                    0,
                    GatewayError::Retryable("集群运行已失败".into()),
                );
            } else if draining_runs.contains_key(&queued.request.run) {
                fail(
                    shared.as_ref(),
                    &queued,
                    &[],
                    0,
                    GatewayError::Retryable("集群运行正在排空".into()),
                );
            } else if now.duration_since(queued.submitted) >= shared.config.max_wait {
                fail(
                    shared.as_ref(),
                    &queued,
                    &[],
                    0,
                    GatewayError::Busy {
                        retry_after_ms: duration_ms(shared.config.max_wait),
                    },
                );
            } else if paused_runs.contains(&queued.request.run) {
                retained.push_back(queued);
            } else if active.len() < MAX_ACTIVE {
                queued.started.store(true, Ordering::Relaxed);
                *state.active_runs.entry(queued.request.run).or_insert(0) += 1;
                active.insert(
                    queued.id,
                    Active {
                        queued,
                        pipeline: pipeline.clone(),
                        prefill_offset: 0,
                        generated: Vec::new(),
                        revision,
                        prefix_checked: false,
                        restore: None,
                        save: None,
                        stage_ms: Vec::new(),
                        usage_recorded: false,
                    },
                );
            } else {
                retained.push_back(queued);
            }
        }
        state.queue = retained;
        let should_wait = active.is_empty();
        if should_wait {
            let deadline = state
                .queue
                .iter()
                .map(|queued| queued.submitted + shared.config.max_wait)
                .min();
            let timeout = deadline.map_or(shared.config.max_wait, |deadline| {
                deadline.saturating_duration_since(Instant::now())
            });
            let _ = shared.wake.wait_timeout(state, timeout);
            continue;
        }
        drop(state);

        reconcile_active(&shared, &mut active, revision);
        if active.is_empty() {
            continue;
        }
        prepare_prefixes(&shared, &mut active);
        if active.is_empty() {
            continue;
        }

        let sampling = active
            .values()
            .next()
            .expect("active is nonempty")
            .queued
            .request
            .sampling;
        let mut sequences = Vec::new();
        let mut prefixes = Vec::new();
        let mut prefill = Vec::new();
        let mut tenants = Vec::new();
        let mut progress = Vec::new();
        let mut budget = MAX_TOKENS;
        for active in active
            .values_mut()
            .filter(|active| active.queued.request.sampling == sampling)
        {
            let request = &active.queued.request;
            let (tokens, position, is_prefill) = if active.prefill_offset < request.prompt.len() {
                let remaining = request.prompt.len() - active.prefill_offset;
                let count = remaining
                    .min(shared.config.prefill_chunk_tokens as usize)
                    .min(budget);
                if count == 0 {
                    break;
                }
                let start = active.prefill_offset;
                (
                    request.prompt[start..start + count].to_vec(),
                    start as u64,
                    true,
                )
            } else {
                let Some(token) = active.generated.last().copied() else {
                    continue;
                };
                let position = request.prompt.len() + active.generated.len() - 1;
                (vec![token], position as u64, false)
            };
            let id = active.queued.id;
            let input_len = tokens.len();
            let restoring = is_prefill && active.restore.is_some();
            let save = if is_prefill
                && !restoring
                && active.prefill_offset + input_len == request.prompt.len()
            {
                active.save.clone()
            } else {
                None
            };
            let directive = if restoring {
                active
                    .restore
                    .as_ref()
                    .map(|key| PrefixDirective::Restore(key.hash.clone()))
            } else {
                save.as_ref()
                    .map(|key| PrefixDirective::Save(key.hash.clone()))
            };
            sequences.push(Sequence {
                id,
                start_position: position,
                tokens: Some(tokens),
                activations: None,
            });
            prefixes.push(directive);
            prefill.push(is_prefill);
            tenants.push(request.tenant_id.clone());
            progress.push((id, is_prefill.then_some(input_len), restoring, save));
            budget -= input_len;
            if sequences.len() == MAX_ACTIVE || budget == 0 {
                break;
            }
        }
        if sequences.is_empty() {
            continue;
        }
        let batch = PipelineBatch {
            batch: Batch { sequences },
            sampling,
            prefixes,
            prefill,
            tenants,
        };
        let forward = pipeline.forward(batch);
        reconcile_active(&shared, &mut active, revision);
        progress.retain(|(id, _, _, _)| active.contains_key(id));
        if progress.is_empty() {
            continue;
        }
        let output = match forward {
            Ok(mut output) => {
                output
                    .tokens
                    .retain(|token| active.contains_key(&token.sequence));
                for (id, _, _, _) in &progress {
                    if let Some(active) = active.get_mut(id) {
                        active.stage_ms.extend(output.stage_ms.iter().copied());
                    }
                }
                output
            }
            Err(error) => {
                for (id, _, _, _) in progress {
                    if let Some(active) = remove_active(&shared, &mut active, id) {
                        fail(
                            shared.as_ref(),
                            &active.queued,
                            &active.stage_ms,
                            active.generated.len() as u32,
                            error.clone(),
                        );
                        release(&active);
                    }
                }
                continue;
            }
        };
        let expected = progress
            .iter()
            .map(|(id, _, _, _)| *id)
            .collect::<BTreeSet<_>>();
        let actual = output
            .tokens
            .iter()
            .map(|token| token.sequence)
            .collect::<BTreeSet<_>>();
        if expected != actual || actual.len() != output.tokens.len() {
            for (id, _, _, _) in progress {
                if let Some(active) = remove_active(&shared, &mut active, id) {
                    fail(
                        shared.as_ref(),
                        &active.queued,
                        &active.stage_ms,
                        active.generated.len() as u32,
                        GatewayError::Internal("流水线返回的 sequence 集合不完整".into()),
                    );
                    release(&active);
                }
            }
            continue;
        }
        record_batch_metrics(
            &shared,
            &active,
            progress.iter().map(|(id, _, _, _)| *id),
            &output,
        );
        let selected = output
            .tokens
            .into_iter()
            .map(|token| (token.sequence, token.token))
            .collect::<BTreeMap<_, _>>();
        for (id, prefill_tokens, restoring, save) in progress {
            if let Some(key) = save
                && let Err(error) = shared.prefixes.insert(key)
            {
                if let Some(active) = remove_active(&shared, &mut active, id) {
                    fail(
                        &shared,
                        &active.queued,
                        &active.stage_ms,
                        active.generated.len() as u32,
                        error,
                    );
                    release(&active);
                }
                continue;
            }
            let token = selected[&id];
            let should_remove = {
                let active = active.get_mut(&id).expect("progress sequence is active");
                if restoring {
                    active.restore = None;
                }
                if active.queued.cancelled.load(Ordering::Relaxed) {
                    true
                } else if let Some(count) = prefill_tokens {
                    active.prefill_offset += count;
                    if active.prefill_offset == active.queued.request.prompt.len() {
                        finish_token(&shared, active, token)
                    } else {
                        false
                    }
                } else {
                    finish_token(&shared, active, token)
                }
            };
            if should_remove && let Some(active) = remove_active(&shared, &mut active, id) {
                if !active.usage_recorded {
                    record_usage(
                        &shared,
                        &active.queued,
                        &active.stage_ms,
                        active.generated.len() as u32,
                    );
                }
                release(&active);
                drop(active);
            }
        }
    }
    if let Ok(pipeline) = shared.pipeline.lock() {
        pipeline.close();
    }
}

fn prepare_prefixes(shared: &Shared, active: &mut BTreeMap<u64, Active>) {
    let requests = active
        .values()
        .filter(|active| !active.prefix_checked)
        .map(|active| (active.queued.id, active.queued.request.clone()))
        .collect::<Vec<_>>();
    for (id, request) in requests {
        let matched = shared.prefixes.longest_match(
            request.run,
            &request.model_id,
            &request.tenant_id,
            &request.prompt,
            |hash| {
                shared
                    .pipeline
                    .lock()
                    .map_err(|_| GatewayError::Internal("流水线锁已损坏".into()))?
                    .prefix_available(&request.tenant_id, hash)
            },
        );
        let prepared = matched.and_then(|matched| {
            PrefixKey::new(
                request.run,
                &request.model_id,
                &request.tenant_id,
                &request.prompt,
                request.prompt.len(),
            )
            .map(|save| (matched, save))
        });
        match prepared {
            Ok((matched, save)) => {
                let active = active.get_mut(&id).expect("prepared request is active");
                active.prefill_offset = matched.as_ref().map_or(0, |key| key.token_count);
                active.restore = matched;
                active.save = Some(save);
                active.prefix_checked = true;
            }
            Err(error) => {
                if let Some(removed) = remove_active(shared, &mut *active, id) {
                    fail(
                        shared,
                        &removed.queued,
                        &removed.stage_ms,
                        removed.generated.len() as u32,
                        error,
                    );
                    release(&removed);
                }
            }
        }
    }
}

fn finish_token(shared: &Shared, active: &mut Active, token: u32) -> bool {
    record_run_token(shared, active.queued.request.run);
    let request = &active.queued.request;
    let finished = token == request.eos_token;
    if !finished {
        active.generated.push(token);
        if let Err(error) = active
            .queued
            .sender
            .try_send(Ok(GenerationEvent::Token { token }))
        {
            if matches!(error, tokio::sync::mpsc::error::TrySendError::Closed(_)) {
                active.queued.cancelled.store(true, Ordering::Relaxed);
            }
            return true;
        }
    }
    let complete = finished || active.generated.len() == request.max_output_tokens as usize;
    if complete {
        record_usage(
            shared,
            &active.queued,
            &active.stage_ms,
            active.generated.len() as u32,
        );
        active.usage_recorded = true;
        let _ = active
            .queued
            .sender
            .try_send(Ok(GenerationEvent::Finished(GenerationUsage {
                input_tokens: active.queued.input_tokens,
                output_tokens: active.generated.len() as u32,
            })));
    }
    complete
}

fn release(active: &Active) {
    let _ = active.pipeline.release(active.queued.id);
}

fn next_revision(revision: u64) -> Result<u64> {
    revision
        .checked_add(1)
        .ok_or_else(|| GatewayError::Internal("流水线 generation 已耗尽".into()))
}

fn replay(active: &Active, new_run: RunId) -> Result<Queued> {
    let generated = u32::try_from(active.generated.len())
        .map_err(|_| GatewayError::Internal("恢复历史长度无效".into()))?;
    let mut queued = active.queued.clone();
    queued.request.run = new_run;
    queued.submitted = Instant::now();
    queued
        .request
        .prompt
        .extend(active.generated.iter().copied());
    queued.request.max_output_tokens = queued
        .request
        .max_output_tokens
        .checked_sub(generated)
        .ok_or_else(|| GatewayError::Internal("恢复输出预算无效".into()))?;
    Ok(queued)
}

fn decrement_active(state: &mut State, run: RunId) {
    if let Some(count) = state.active_runs.get_mut(&run) {
        *count -= 1;
        if *count == 0 {
            state.active_runs.remove(&run);
        }
    }
}

fn remove_active(shared: &Shared, active: &mut BTreeMap<u64, Active>, id: u64) -> Option<Active> {
    let removed = active.remove(&id)?;
    if let Ok(mut state) = shared.state.lock() {
        decrement_active(&mut state, removed.queued.request.run);
        shared.wake.notify_all();
    }
    Some(removed)
}

fn reconcile_active(shared: &Shared, active: &mut BTreeMap<u64, Active>, revision: u64) {
    let Ok(mut state) = shared.state.lock() else {
        return;
    };
    let now = Instant::now();
    let ids = active.keys().copied().collect::<Vec<_>>();
    let mut removed = Vec::new();
    for id in ids {
        let Some(current) = active.get(&id) else {
            continue;
        };
        let run = current.queued.request.run;
        let replacement = state.replacements.get(&run).copied();
        let paused = state.paused_runs.contains(&run);
        let terminal = state.failed_runs.contains(&run)
            || state
                .draining_runs
                .get(&run)
                .is_some_and(|deadline| now >= *deadline)
            || (current.revision != revision && replacement.is_none());
        if !paused && !terminal && !current.queued.cancelled.load(Ordering::Relaxed) {
            continue;
        }
        let Some(current) = active.remove(&id) else {
            continue;
        };
        decrement_active(&mut state, run);
        if current.queued.cancelled.load(Ordering::Relaxed) {
            removed.push((current, None));
        } else if terminal {
            removed.push((
                current,
                Some(GatewayError::Retryable("流水线已更换或运行失败".into())),
            ));
        } else if let Some(new_run) = replacement {
            match replay(&current, new_run) {
                Ok(queued) => {
                    state.queue.push_back(queued);
                    removed.push((current, None));
                }
                Err(error) => removed.push((current, Some(error))),
            }
        } else {
            release(&current);
            let id = current.queued.id;
            state.suspended.insert(id, current);
        }
    }
    drop(state);
    for (active, error) in removed {
        // The caller may retry as soon as the terminal event is observed.
        // Finish releasing the old sequence before sending that event.
        release(&active);
        if let Some(error) = error {
            fail(
                shared,
                &active.queued,
                &active.stage_ms,
                active.generated.len() as u32,
                error,
            );
        } else if active.queued.cancelled.load(Ordering::Relaxed) {
            record_usage(
                shared,
                &active.queued,
                &active.stage_ms,
                active.generated.len() as u32,
            );
        }
    }
    shared.wake.notify_all();
}

fn send_error(queued: &Queued, error: GatewayError) {
    let _ = queued.sender.try_send(Err(error));
}

fn fail(
    shared: &Shared,
    queued: &Queued,
    stage_ms: &[u64],
    output_tokens: u32,
    error: GatewayError,
) {
    record_usage(shared, queued, stage_ms, output_tokens);
    send_error(queued, error);
}

fn record_run_token(shared: &Shared, run: RunId) {
    let Ok(mut state) = shared.state.lock() else {
        return;
    };
    state.stats.entry(run).or_default().record(Instant::now());
}

fn record_batch_metrics(
    shared: &Shared,
    active: &BTreeMap<u64, Active>,
    sequences: impl Iterator<Item = u64>,
    output: &PipelineOutput,
) {
    let runs = sequences
        .filter_map(|id| active.get(&id))
        .map(|active| active.queued.request.run)
        .collect::<HashSet<_>>();
    if runs.is_empty() {
        return;
    }
    let Ok(mut state) = shared.state.lock() else {
        return;
    };
    for run in runs {
        let stats = state.stats.entry(run).or_default();
        stats.stage_ms.clone_from(&output.stage_ms);
        stats.hop_ms.clone_from(&output.hop_ms);
        stats.last_batch_sequences = output.tokens.len();
    }
}

fn record_usage(shared: &Shared, queued: &Queued, stage_ms: &[u64], output_tokens: u32) {
    let observer = shared
        .usage_observer
        .lock()
        .ok()
        .and_then(|observer| observer.clone());
    if let Some(observer) = observer {
        let _ = observer.record_usage(UsageMetadata {
            request_id: queued.id.to_string(),
            run: queued.request.run,
            model_id: queued.request.model_id.clone(),
            tenant_id: queued.request.tenant_id.clone(),
            input_tokens: queued.input_tokens,
            output_tokens,
            stage_ms: stage_ms.to_vec(),
        });
    }
}

fn fail_all(shared: &Shared, active: &mut BTreeMap<u64, Active>, message: &str) {
    for (_, active) in std::mem::take(active) {
        fail(
            shared,
            &active.queued,
            &active.stage_ms,
            active.generated.len() as u32,
            GatewayError::Retryable(message.into()),
        );
        release(&active);
    }
}

fn duration_ms(duration: std::time::Duration) -> u64 {
    duration.as_millis().min(u128::from(u64::MAX)) as u64
}

#[cfg(test)]
mod stats {
    use super::{MAX_STAT_SAMPLES, RunStats};
    use std::time::{Duration, Instant};

    #[test]
    fn sample_history_is_bounded_and_rate_uses_the_recent_window() {
        let mut stats = RunStats::default();
        let start = Instant::now();
        let total = MAX_STAT_SAMPLES + 50;
        for index in 0..total {
            stats.record(start + Duration::from_millis(index as u64));
        }
        assert_eq!(stats.samples.len(), MAX_STAT_SAMPLES);
        assert_eq!(stats.completed_tokens, total as u64);
        let rate = stats.rate(start + Duration::from_millis(total as u64));
        assert!(rate > 0.0 && rate.is_finite(), "{rate}");
        assert_eq!(stats.rate(start + Duration::from_secs(60)), 0.0);
        assert!(stats.samples.len() <= MAX_STAT_SAMPLES);
    }

    #[test]
    fn a_single_sample_reports_no_rate() {
        let mut stats = RunStats::default();
        let now = Instant::now();
        stats.record(now);
        assert_eq!(stats.rate(now), 0.0);
    }
}
