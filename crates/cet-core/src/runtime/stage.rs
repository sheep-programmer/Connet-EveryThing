use crate::runtime::{now_ms, prefetch_stage};
use anyhow::{Context, Result, ensure};
use cet_engine::{Activations, Batch, Sequence, StageHandle, StageSpec};
use cet_fabric::frame::RunId;
use cet_fabric::grant::{FabricGrant, GrantTable};
use cet_model::{ModelStore, SignedManifest, StageSelection};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    sync::{Arc, Mutex, mpsc},
    thread,
};

pub const COORDINATOR_TIMEOUT_MS: i64 = 15_000;
const DEFAULT_PREFIX_BUDGET: u64 = 64 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PrefixKey {
    pub run: RunId,
    pub model: String,
    pub tenant: String,
    pub stage: u16,
    pub hash: String,
}

struct PrefixEntry {
    bytes: Vec<u8>,
    last_used_ms: i64,
}

#[derive(Default)]
struct PrefixState {
    entries: HashMap<PrefixKey, PrefixEntry>,
    bytes: u64,
}

#[derive(Clone)]
pub struct StagePrefixStore {
    budget_bytes: u64,
    state: Arc<Mutex<PrefixState>>,
}

impl StagePrefixStore {
    pub fn new(budget_bytes: u64) -> Self {
        Self {
            budget_bytes,
            state: Arc::new(Mutex::new(PrefixState::default())),
        }
    }

    pub fn put(&self, key: PrefixKey, bytes: Vec<u8>, now_ms: i64) -> Result<()> {
        ensure!(!bytes.is_empty(), "KV 快照不能为空");
        ensure!(
            bytes.len() as u64 <= self.budget_bytes,
            "KV 快照超过阶段预算"
        );
        let mut state = self
            .state
            .lock()
            .map_err(|_| anyhow::anyhow!("前缀锁已损坏"))?;
        let replaced = state
            .entries
            .get(&key)
            .map_or(0, |entry| entry.bytes.len() as u64);
        while state.bytes - replaced > self.budget_bytes - bytes.len() as u64 {
            let oldest = state
                .entries
                .iter()
                .filter(|(candidate, _)| **candidate != key)
                .min_by_key(|(candidate, entry)| (entry.last_used_ms, candidate.hash.clone()))
                .map(|(key, _)| key.clone())
                .context("KV 快照预算不足")?;
            if let Some(removed) = state.entries.remove(&oldest) {
                state.bytes -= removed.bytes.len() as u64;
            }
        }
        state.bytes = state.bytes - replaced + bytes.len() as u64;
        debug_assert!(state.bytes <= self.budget_bytes);
        state.entries.insert(
            key,
            PrefixEntry {
                bytes,
                last_used_ms: now_ms,
            },
        );
        Ok(())
    }

    pub fn get(&self, key: &PrefixKey, now_ms: i64) -> Option<Vec<u8>> {
        let mut state = self.state.lock().ok()?;
        let entry = state.entries.get_mut(key)?;
        entry.last_used_ms = now_ms;
        Some(entry.bytes.clone())
    }

    /// 只回答“在不在”，不复制 KV 数据。命中判断会在每个请求、每个候选
    /// 前缀上调用，复制几十 MiB 会阻塞阶段线程。
    pub fn contains(&self, key: &PrefixKey, now_ms: i64) -> bool {
        let Ok(mut state) = self.state.lock() else {
            return false;
        };
        let Some(entry) = state.entries.get_mut(key) else {
            return false;
        };
        entry.last_used_ms = now_ms;
        true
    }

    pub fn evict(&self, run: RunId) {
        if let Ok(mut state) = self.state.lock() {
            let removed = state
                .entries
                .iter()
                .filter(|(key, _)| key.run == run)
                .map(|(_, entry)| entry.bytes.len() as u64)
                .sum::<u64>();
            state.entries.retain(|key, _| key.run != run);
            state.bytes -= removed;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StageMetrics {
    pub loaded_bytes: u64,
    pub kv_bytes: u64,
    pub last_heartbeat_ms: i64,
    pub sequences: usize,
    /// Engine forwards including the warm-up pass.
    pub forwards: u64,
    /// Tokens pushed through `forward` (warm-up excluded).
    pub tokens: u64,
    pub last_forward_ms: u64,
    /// Sequences whose KV is currently held outside the stage.
    #[serde(default)]
    pub spilled: usize,
}

/// Where a sequence's KV goes when the stage is over its budget. Synchronous because the
/// stage worker runs on its own thread; an implementation may block on network I/O.
pub trait KvSpillStore: Send {
    /// Keep the exported bytes and return an opaque handle for them.
    fn store(&mut self, bytes: &[u8]) -> Result<Vec<u8>>;
    /// Return the bytes behind a handle. Fails if they are gone.
    fn load(&mut self, handle: &[u8]) -> Result<Vec<u8>>;
    /// Drop the bytes behind a handle. Best effort.
    fn forget(&mut self, handle: &[u8]);
}

struct SpilledKv {
    handle: Vec<u8>,
    bytes: u64,
}

struct LoadedStage {
    handle: StageHandle,
    loaded_bytes: u64,
    kv: BTreeMap<u64, usize>,
    spilled: BTreeMap<u64, SpilledKv>,
    /// Logical clock value of each sequence's last use; the least recent one spills first.
    last_used: BTreeMap<u64, u64>,
    tick: u64,
    last_heartbeat_ms: i64,
    forwards: u64,
    tokens: u64,
    last_forward_ms: u64,
}

struct StageWorker {
    store: ModelStore,
    grants: Arc<GrantTable>,
    clock: Arc<dyn Fn() -> i64 + Send + Sync>,
    engine: Box<dyn cet_engine::Engine>,
    /// 已通过一致性测试的后端名单（`cet_engine::conformance`）。
    /// 未入册的后端不得接管阶段；名单为空时退回参考引擎。
    engine_abi: String,
    sources: HashMap<(RunId, u16), String>,
    selections: HashMap<(RunId, u16), (String, cet_model::StageSelection)>,
    loaded: HashMap<(RunId, u16), LoadedStage>,
    prefixes: HashMap<(RunId, u16), StagePrefixStore>,
    kv_budget_bytes: u64,
    spill: Option<Box<dyn KvSpillStore>>,
    /// Reused for every layer exported to the spill store.
    spill_scratch: Vec<u8>,
}

impl StageWorker {
    fn grant(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
    ) -> Result<FabricGrant> {
        self.grants
            .active((self.clock)())
            .into_iter()
            .find(|grant| {
                grant.run == run && grant.stage == stage && grant.coordinator == coordinator
            })
            .context("本地 run/stage/coordinator grant 无效或已过期")
    }

    fn unload(&mut self, run: RunId, stage: u16) {
        let key = (run, stage);
        if let Some(loaded) = self.loaded.remove(&key) {
            if let Some(store) = self.spill.as_deref_mut() {
                for entry in loaded.spilled.values() {
                    store.forget(&entry.handle);
                }
            }
            self.engine.unload(loaded.handle);
        }
        if let Some(prefixes) = self.prefixes.remove(&key) {
            prefixes.evict(run);
        }
        self.sources.remove(&key);
        self.selections.remove(&key);
        self.grants.revoke_stage(&run, stage);
    }
}

type WorkerCall = Box<dyn FnOnce(&mut StageWorker) + Send + 'static>;

pub struct StageRuntime {
    calls: mpsc::Sender<WorkerCall>,
}

impl Clone for StageRuntime {
    fn clone(&self) -> Self {
        Self {
            calls: self.calls.clone(),
        }
    }
}

impl StageRuntime {
    pub fn new(store: ModelStore, grants: impl Into<Arc<GrantTable>>) -> Self {
        Self::with_clock(store, grants, now_ms)
    }

    pub fn with_clock(
        store: ModelStore,
        grants: impl Into<Arc<GrantTable>>,
        clock: impl Fn() -> i64 + Send + Sync + 'static,
    ) -> Self {
        let (calls, receiver) = mpsc::channel::<WorkerCall>();
        let mut worker = StageWorker {
            store,
            grants: grants.into(),
            clock: Arc::new(clock),
            engine: Box::new(cet_engine::ReferenceEngine::new()),
            engine_abi: cet_engine::REFERENCE_ENGINE_ABI.into(),
            sources: HashMap::new(),
            selections: HashMap::new(),
            loaded: HashMap::new(),
            prefixes: HashMap::new(),
            kv_budget_bytes: DEFAULT_PREFIX_BUDGET,
            spill: None,
            spill_scratch: Vec::new(),
        };
        thread::Builder::new()
            .name("cet-stage".into())
            .spawn(move || {
                while let Ok(call) = receiver.recv() {
                    call(&mut worker);
                }
            })
            .expect("failed to start the stage worker");
        Self { calls }
    }

    fn call<R: Send + 'static>(
        &self,
        operation: impl FnOnce(&mut StageWorker) -> Result<R> + Send + 'static,
    ) -> Result<R> {
        let (reply, result) = mpsc::sync_channel(1);
        self.calls
            .send(Box::new(move |worker| {
                let _ = reply.send(operation(worker));
            }))
            .map_err(|_| anyhow::anyhow!("阶段 worker 已停止"))?;
        result.recv().context("阶段 worker 未返回结果")?
    }

    /// Allow sequences to spill to `store` when a stage is over its KV budget. Without a store
    /// an over-budget batch is refused, as before.
    pub fn set_kv_spill(&self, store: Box<dyn KvSpillStore>) -> Result<()> {
        self.call(move |worker| {
            worker.spill = Some(store);
            Ok(())
        })
    }

    pub fn set_kv_budget_bytes(&self, budget_bytes: u64) -> Result<()> {
        ensure!(budget_bytes > 0, "KV 预算必须大于零");
        self.call(move |worker| {
            worker.kv_budget_bytes = budget_bytes;
            Ok(())
        })
    }

    /// 接管阶段使用的后端。`engine` 必须已经通过
    /// `cet_engine::check_conformance`（调用方持有证明，这里只能核对
    /// 名单），`engine_abi` 必须与集群其余段兼容。卸载已加载阶段后
    /// 生效；同一 worker 内后续 load/forward 全部走新后端。
    pub fn set_engine(
        &self,
        engine: Box<dyn cet_engine::Engine>,
        engine_abi: impl Into<String>,
    ) -> Result<()> {
        let engine_abi = engine_abi.into();
        ensure!(
            !engine_abi.is_empty() && engine_abi.len() <= 64,
            "engine_abi 必须是 1..=64 字符"
        );
        self.call(move |worker| {
            // 先卸载所有已加载阶段：跨后端的 KV/权重状态不可混用。
            let keys: Vec<_> = worker.loaded.keys().copied().collect();
            for key in keys {
                worker.unload(key.0, key.1);
            }
            worker.engine = engine;
            worker.engine_abi = engine_abi;
            Ok(())
        })
    }

    /// 当前后端的 ABI 标识（诊断与集群握手用）。
    pub fn engine_abi(&self) -> Result<String> {
        self.call(|worker| Ok(worker.engine_abi.clone()))
    }

    pub fn join(&self, grant: FabricGrant, source: &str) -> Result<()> {
        ensure!(
            !source.is_empty() && source.len() <= 128,
            "模型来源节点 ID 无效"
        );
        ensure!(grant.max_memory_bytes > 0, "阶段内存预算必须大于零");
        let source = source.to_owned();
        self.call(move |worker| {
            worker
                .grants
                .issue(grant.clone(), (worker.clock)())
                .map_err(|error| anyhow::anyhow!("本地阶段 grant 无效：{error:?}"))?;
            worker.sources.insert((grant.run, grant.stage), source);
            Ok(())
        })
    }

    pub fn remember_selection(
        &self,
        run: RunId,
        stage: u16,
        model_id: &str,
        selection: cet_model::StageSelection,
    ) -> Result<()> {
        let model_id = model_id.to_owned();
        self.call(move |worker| {
            ensure!(worker.sources.contains_key(&(run, stage)), "阶段尚未 join");
            worker
                .selections
                .insert((run, stage), (model_id, selection));
            Ok(())
        })
    }

    pub fn prepare_registered(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
        fetch: impl FnMut(&str, &str, &str, u64, u32) -> Result<crate::ShardChunk> + Send + 'static,
    ) -> Result<crate::StagePrefetch> {
        self.call(move |worker| {
            worker.grant(run, stage, coordinator)?;
            let (model_id, selection) = worker
                .selections
                .get(&(run, stage))
                .cloned()
                .context("阶段选择不存在")?;
            let source = worker
                .sources
                .get(&(run, stage))
                .cloned()
                .context("阶段来源不存在")?;
            let package = cet_model::ModelPackage::open(&worker.store, &model_id)?;
            prefetch_stage(
                &worker.store,
                &source,
                package.signed_manifest(),
                &selection,
                fetch,
            )
        })
    }

    pub fn load_registered(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
    ) -> Result<StageMetrics> {
        let spec = self.call(move |worker| {
            worker.grant(run, stage, coordinator)?;
            let (model_id, selection) = worker
                .selections
                .get(&(run, stage))
                .cloned()
                .context("阶段选择不存在")?;
            let package = cet_model::ModelPackage::open(&worker.store, &model_id)?;
            Ok(cet_engine::StageSpec {
                model_id,
                config: package.manifest().config.clone(),
                layer_lo: selection.layer_lo,
                layer_hi: selection.layer_hi,
                holds_embed: selection.holds_embed,
                holds_head: selection.holds_head,
                max_context: package.manifest().config.max_context,
            })
        })?;
        self.load(run, stage, coordinator, spec)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn prepare(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
        source: &str,
        signed: &SignedManifest,
        selection: &StageSelection,
        fetch: impl FnMut(&str, &str, &str, u64, u32) -> Result<crate::ShardChunk> + Send + 'static,
    ) -> Result<crate::StagePrefetch> {
        let signed = signed.clone();
        let selection = *selection;
        let source = source.to_owned();
        self.call(move |worker| {
            worker.grant(run, stage, coordinator)?;
            ensure!(
                worker.sources.get(&(run, stage)).map(String::as_str) == Some(source.as_str()),
                "阶段模型来源与本地 grant 不一致"
            );
            prefetch_stage(&worker.store, &source, &signed, &selection, fetch)
        })
    }

    pub fn load(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
        spec: StageSpec,
    ) -> Result<StageMetrics> {
        self.call(move |worker| {
            let grant = worker.grant(run, stage, coordinator)?;
            ensure!(!worker.loaded.contains_key(&(run, stage)), "阶段已加载");
            let package = cet_model::ModelPackage::open(&worker.store, &spec.model_id)?;
            let weight_bytes = package
                .manifest()
                .stage_shards(&spec.selection())?
                .iter()
                .try_fold(0_u64, |total, shard| total.checked_add(shard.bytes))
                .context("阶段权重字节数溢出")?;
            ensure!(
                weight_bytes <= grant.max_memory_bytes,
                "阶段权重超过 grant 内存预算"
            );
            drop(package);
            let handle = worker.engine.load(&worker.store, spec)?;
            let loaded_bytes = handle.loaded_bytes();
            if loaded_bytes > grant.max_memory_bytes {
                worker.engine.unload(handle);
                anyhow::bail!("实际阶段权重超过 grant 内存预算");
            }
            worker.prefixes.insert(
                (run, stage),
                StagePrefixStore::new(worker.kv_budget_bytes.min(grant.max_memory_bytes)),
            );
            worker.loaded.insert(
                (run, stage),
                LoadedStage {
                    handle,
                    loaded_bytes,
                    kv: BTreeMap::new(),
                    spilled: BTreeMap::new(),
                    last_used: BTreeMap::new(),
                    tick: 0,
                    last_heartbeat_ms: (worker.clock)(),
                    forwards: 0,
                    tokens: 0,
                    last_forward_ms: 0,
                },
            );
            metrics(worker, run, stage)
        })
    }

    pub fn warm(&self, run: RunId, stage: u16, coordinator: cet_net::EndpointId) -> Result<()> {
        self.call(move |worker| {
            worker.grant(run, stage, coordinator)?;
            let loaded = worker
                .loaded
                .get_mut(&(run, stage))
                .context("阶段尚未加载")?;
            let sequence = Sequence {
                id: u64::MAX,
                start_position: 0,
                tokens: loaded.handle.spec().holds_embed.then_some(vec![0]),
                activations: (!loaded.handle.spec().holds_embed).then_some(vec![
                    0.0;
                    loaded.handle.spec().config.hidden_size
                        as usize
                ]),
            };
            let started = std::time::Instant::now();
            worker.engine.forward(
                &mut loaded.handle,
                Batch {
                    sequences: vec![sequence],
                },
            )?;
            record_forward(loaded, started, 0);
            worker.engine.release_kv(&mut loaded.handle, u64::MAX);
            Ok(())
        })
    }

    pub fn forward(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
        batch: Batch,
    ) -> Result<Activations> {
        self.call(move |worker| {
            let grant = worker.grant(run, stage, coordinator)?;
            let loaded = worker
                .loaded
                .get_mut(&(run, stage))
                .context("阶段尚未加载")?;
            let new_tokens = batch
                .sequences
                .iter()
                .try_fold(0_u64, |total, sequence| {
                    let count = sequence.tokens.as_ref().map_or_else(
                        || {
                            sequence.activations.as_ref().map_or(0, |values| {
                                values.len() as u64
                                    / u64::from(loaded.handle.spec().config.hidden_size)
                            })
                        },
                        |tokens| tokens.len() as u64,
                    );
                    total.checked_add(count)
                })
                .context("批 token 数溢出")?;
            let config = &loaded.handle.spec().config;
            let kv_per_token =
                u64::from(loaded.handle.spec().layer_hi - loaded.handle.spec().layer_lo)
                    .checked_mul(2)
                    .and_then(|value| value.checked_mul(u64::from(config.kv_heads)))
                    .and_then(|value| value.checked_mul(u64::from(config.head_dim)))
                    .and_then(|value| value.checked_mul(4))
                    .context("KV 预算计算溢出")?;
            let budget = worker.kv_budget_bytes;
            let limit = budget.min(grant.max_memory_bytes.saturating_sub(loaded.loaded_bytes));
            loaded.tick = loaded.tick.saturating_add(1);
            let batch_ids: BTreeSet<u64> =
                batch.sequences.iter().map(|sequence| sequence.id).collect();
            // Sequences this batch continues must be on the stage, so bring spilled ones back
            // first, spilling others to make room if needed.
            for id in &batch_ids {
                if let Some(bytes) = loaded.spilled.get(id).map(|entry| entry.bytes) {
                    make_room(
                        &mut worker.spill,
                        &mut worker.spill_scratch,
                        &*worker.engine,
                        loaded,
                        &batch_ids,
                        bytes,
                        limit,
                    )?;
                    restore_one(&mut worker.spill, &*worker.engine, loaded, *id)?;
                }
            }
            make_room(
                &mut worker.spill,
                &mut worker.spill_scratch,
                &*worker.engine,
                loaded,
                &batch_ids,
                new_tokens.saturating_mul(kv_per_token),
                limit,
            )?;
            for id in &batch_ids {
                loaded.last_used.insert(*id, loaded.tick);
            }
            let current_kv = kv_bytes(loaded);
            ensure!(
                current_kv
                    .checked_add(new_tokens.saturating_mul(kv_per_token))
                    .is_some_and(|required| required <= budget),
                "阶段 KV 超过配置预算"
            );
            ensure!(
                loaded
                    .loaded_bytes
                    .checked_add(current_kv)
                    .and_then(|value| value.checked_add(new_tokens.saturating_mul(kv_per_token)))
                    .is_some_and(|required| required <= grant.max_memory_bytes),
                "阶段 KV 超过 grant 内存预算"
            );
            let started = std::time::Instant::now();
            let output = worker.engine.forward(&mut loaded.handle, batch)?;
            record_forward(loaded, started, new_tokens);
            for sequence in &output.sequences {
                let bytes = worker.engine.kv_exported_len(&loaded.handle, sequence.id)? as usize;
                loaded.kv.insert(sequence.id, bytes);
            }
            Ok(output)
        })
    }

    pub fn heartbeat(
        &self,
        run: RunId,
        stage: u16,
        coordinator: cet_net::EndpointId,
        at_ms: i64,
    ) -> Result<()> {
        self.call(move |worker| {
            worker.grant(run, stage, coordinator)?;
            let loaded = worker
                .loaded
                .get_mut(&(run, stage))
                .context("阶段尚未加载")?;
            loaded.last_heartbeat_ms = at_ms;
            Ok(())
        })
    }

    pub fn save_prefix(&self, key: &PrefixKey, sequence: u64, now_ms: i64) -> Result<()> {
        let key = key.clone();
        self.call(move |worker| {
            let loaded = worker
                .loaded
                .get_mut(&(key.run, key.stage))
                .context("阶段尚未加载")?;
            let bytes = worker.engine.export_kv(&loaded.handle, sequence)?;
            worker
                .prefixes
                .get(&(key.run, key.stage))
                .context("阶段前缀存储不存在")?
                .put(key, bytes, now_ms)
        })
    }

    pub fn save_prefix_at(
        &self,
        key: &PrefixKey,
        sequence: u64,
        expected_position: u64,
        now_ms: i64,
    ) -> Result<()> {
        let key = key.clone();
        self.call(move |worker| {
            let loaded = worker
                .loaded
                .get_mut(&(key.run, key.stage))
                .context("阶段尚未加载")?;
            let bytes = worker.engine.export_kv(&loaded.handle, sequence)?;
            let position = bytes
                .get(8..12)
                .map(|bytes| u32::from_le_bytes(bytes.try_into().expect("four bytes")))
                .context("KV 快照缺少位置")?;
            ensure!(
                u64::from(position) == expected_position,
                "KV 快照位置与前缀长度不一致"
            );
            worker
                .prefixes
                .get(&(key.run, key.stage))
                .context("阶段前缀存储不存在")?
                .put(key, bytes, now_ms)
        })
    }

    pub fn restore_prefix(&self, key: &PrefixKey, sequence: u64, now_ms: i64) -> Result<()> {
        let key = key.clone();
        self.call(move |worker| {
            let bytes = worker
                .prefixes
                .get(&(key.run, key.stage))
                .context("阶段前缀存储不存在")?
                .get(&key, now_ms)
                .context("阶段前缀未命中")?;
            let loaded = worker
                .loaded
                .get_mut(&(key.run, key.stage))
                .context("阶段尚未加载")?;
            worker
                .engine
                .import_kv(&mut loaded.handle, sequence, &bytes)?;
            loaded.kv.insert(sequence, bytes.len());
            Ok(())
        })
    }

    pub fn prefix_available(&self, key: &PrefixKey) -> bool {
        let key = key.clone();
        self.call(move |worker| {
            Ok(worker
                .prefixes
                .get(&(key.run, key.stage))
                .is_some_and(|store| store.contains(&key, (worker.clock)())))
        })
        .unwrap_or(false)
    }

    pub fn release(&self, run: RunId, stage: u16, sequence: u64) -> Result<()> {
        self.call(move |worker| {
            let loaded = worker
                .loaded
                .get_mut(&(run, stage))
                .context("阶段尚未加载")?;
            worker.engine.release_kv(&mut loaded.handle, sequence);
            loaded.kv.remove(&sequence);
            loaded.last_used.remove(&sequence);
            if let (Some(entry), Some(store)) = (
                loaded.spilled.remove(&sequence),
                worker.spill.as_deref_mut(),
            ) {
                store.forget(&entry.handle);
            }
            Ok(())
        })
    }

    pub fn spec(&self, run: RunId, stage: u16) -> Result<StageSpec> {
        self.call(move |worker| {
            Ok(worker
                .loaded
                .get(&(run, stage))
                .context("阶段尚未加载")?
                .handle
                .spec()
                .clone())
        })
    }

    pub fn export_kv(&self, run: RunId, stage: u16, sequence: u64) -> Result<Vec<u8>> {
        self.call(move |worker| {
            let loaded = worker.loaded.get(&(run, stage)).context("阶段尚未加载")?;
            Ok(worker.engine.export_kv(&loaded.handle, sequence)?)
        })
    }

    pub fn metrics(&self, run: RunId, stage: u16) -> Result<StageMetrics> {
        self.call(move |worker| metrics(worker, run, stage))
    }

    pub(crate) fn registered_status(
        &self,
        run: RunId,
        stage: u16,
    ) -> Result<(String, cet_model::StageSelection, StageMetrics)> {
        self.call(move |worker| {
            let (model, selection) = worker
                .selections
                .get(&(run, stage))
                .cloned()
                .context("阶段选择不存在")?;
            Ok((model, selection, metrics(worker, run, stage)?))
        })
    }

    pub fn maintain(&self, now_ms: i64) -> Result<usize> {
        self.call(move |worker| {
            let expired = worker
                .loaded
                .iter()
                .filter(|(_, stage)| {
                    now_ms.saturating_sub(stage.last_heartbeat_ms) >= COORDINATOR_TIMEOUT_MS
                })
                .map(|(key, _)| *key)
                .collect::<Vec<_>>();
            for (run, stage) in &expired {
                worker.unload(*run, *stage);
            }
            Ok(expired.len())
        })
    }

    pub fn shutdown_run(&self, run: RunId) -> Result<()> {
        self.call(move |worker| {
            let mut stages = worker
                .loaded
                .keys()
                .chain(worker.sources.keys())
                .filter(|(candidate, _)| *candidate == run)
                .copied()
                .collect::<Vec<_>>();
            stages.sort_unstable_by_key(|(_, stage)| *stage);
            stages.dedup();
            for (_, stage) in stages {
                worker.unload(run, stage);
            }
            worker.grants.revoke(&run);
            Ok(())
        })
    }

    pub fn shutdown_all(&self) -> Result<()> {
        self.call(move |worker| {
            let runs = worker
                .loaded
                .keys()
                .chain(worker.sources.keys())
                .map(|(run, _)| *run)
                .collect::<std::collections::HashSet<_>>();
            for run in runs {
                let stages = worker
                    .loaded
                    .keys()
                    .chain(worker.sources.keys())
                    .filter(|(candidate, _)| *candidate == run)
                    .map(|(_, stage)| *stage)
                    .collect::<std::collections::HashSet<_>>();
                for stage in stages {
                    worker.unload(run, stage);
                }
            }
            worker.grants.revoke_all();
            Ok(())
        })
    }

    pub fn stop(&self, run: RunId, stage: u16, coordinator: cet_net::EndpointId) -> Result<()> {
        self.call(move |worker| {
            worker.grant(run, stage, coordinator)?;
            worker.unload(run, stage);
            Ok(())
        })
    }
}

fn kv_bytes(loaded: &LoadedStage) -> u64 {
    loaded.kv.values().map(|bytes| *bytes as u64).sum()
}

/// Spill least-recently-used sequences that are not in the current batch until `extra` more
/// bytes fit under `limit`. With no spill store, or nothing left to spill, it does nothing and
/// the caller's budget check reports the overflow.
fn make_room(
    spill: &mut Option<Box<dyn KvSpillStore>>,
    scratch: &mut Vec<u8>,
    engine: &dyn cet_engine::Engine,
    loaded: &mut LoadedStage,
    keep: &BTreeSet<u64>,
    extra: u64,
    limit: u64,
) -> Result<()> {
    while kv_bytes(loaded).saturating_add(extra) > limit {
        let victim = loaded
            .kv
            .keys()
            .filter(|id| !keep.contains(id))
            .min_by_key(|id| loaded.last_used.get(id).copied().unwrap_or(0))
            .copied();
        let (Some(victim), Some(_)) = (victim, spill.as_deref()) else {
            break;
        };
        spill_one(spill, scratch, engine, loaded, victim)?;
    }
    Ok(())
}

/// Export one sequence a layer at a time, store each layer, and only then free the local copy.
/// Moving a layer at a time keeps every transfer, and the memory it holds, to one layer's size.
fn spill_one(
    spill: &mut Option<Box<dyn KvSpillStore>>,
    scratch: &mut Vec<u8>,
    engine: &dyn cet_engine::Engine,
    loaded: &mut LoadedStage,
    id: u64,
) -> Result<()> {
    let store = spill.as_deref_mut().context("没有配置 KV 外存")?;
    let total = engine.kv_exported_len(&loaded.handle, id)?;
    let layers = loaded.handle.spec().layer_hi - loaded.handle.spec().layer_lo;
    let mut handles: Vec<Vec<u8>> = Vec::with_capacity(layers as usize);
    for layer in 0..layers {
        let stored = engine
            .export_kv_layer(&loaded.handle, id, layer, scratch)
            .and_then(|()| {
                store
                    .store(scratch)
                    .map_err(|e| cet_engine::EngineError::invalid(format!("{e:#}")))
            });
        match stored {
            Ok(handle) => handles.push(handle),
            Err(error) => {
                for handle in &handles {
                    store.forget(handle);
                }
                return Err(error.into());
            }
        }
    }
    let handle = serde_json::to_vec(&handles)?;
    engine.release_kv(&mut loaded.handle, id);
    loaded.kv.remove(&id);
    loaded.spilled.insert(
        id,
        SpilledKv {
            handle,
            bytes: total,
        },
    );
    Ok(())
}

/// Import a spilled sequence back, one layer at a time. If any layer is gone the whole sequence
/// is dropped from the stage and the error says so: the caller must recompute, not continue.
fn restore_one(
    spill: &mut Option<Box<dyn KvSpillStore>>,
    engine: &dyn cet_engine::Engine,
    loaded: &mut LoadedStage,
    id: u64,
) -> Result<()> {
    let store = spill.as_deref_mut().context("没有配置 KV 外存")?;
    let entry = loaded.spilled.remove(&id).context("序列不在外存中")?;
    let handles: Vec<Vec<u8>> = serde_json::from_slice(&entry.handle)?;
    let mut failure = None;
    for (layer, handle) in handles.iter().enumerate() {
        let imported = store
            .load(handle)
            .map_err(|e| anyhow::anyhow!("序列 {id} 的 KV 已丢失，需要重新计算：{e:#}"))
            .and_then(|bytes| {
                engine
                    .import_kv_layer(&mut loaded.handle, id, layer as u32, &bytes)
                    .map_err(anyhow::Error::from)
            });
        if let Err(error) = imported {
            failure = Some(error);
            break;
        }
    }
    for handle in &handles {
        store.forget(handle);
    }
    if let Some(error) = failure {
        // A partly imported sequence must not stay on the stage.
        engine.release_kv(&mut loaded.handle, id);
        return Err(error);
    }
    loaded.kv.insert(id, entry.bytes as usize);
    Ok(())
}

fn record_forward(loaded: &mut LoadedStage, started: std::time::Instant, tokens: u64) {
    loaded.forwards = loaded.forwards.saturating_add(1);
    loaded.tokens = loaded.tokens.saturating_add(tokens);
    loaded.last_forward_ms = u64::try_from(started.elapsed().as_millis())
        .unwrap_or(u64::MAX)
        .max(1);
}

fn metrics(worker: &StageWorker, run: RunId, stage: u16) -> Result<StageMetrics> {
    let loaded = worker.loaded.get(&(run, stage)).context("阶段尚未加载")?;
    Ok(StageMetrics {
        loaded_bytes: loaded.loaded_bytes,
        kv_bytes: loaded.kv.values().map(|bytes| *bytes as u64).sum(),
        last_heartbeat_ms: loaded.last_heartbeat_ms,
        sequences: loaded.kv.len(),
        forwards: loaded.forwards,
        tokens: loaded.tokens,
        last_forward_ms: loaded.last_forward_ms,
        spilled: loaded.spilled.len(),
    })
}
