use crate::{GatewayError, Result};
use cet_fabric::frame::RunId;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

const PREFIX_DOMAIN: &[u8] = b"cet-gateway-prefix-v1\0";

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PrefixKey {
    pub run: RunId,
    pub model: String,
    pub tenant: String,
    pub token_count: usize,
    pub hash: String,
}

impl PrefixKey {
    pub fn new(
        run: RunId,
        model: &str,
        tenant: &str,
        tokens: &[u32],
        token_count: usize,
    ) -> Result<Self> {
        if model.is_empty() || tenant.is_empty() || token_count == 0 || token_count > tokens.len() {
            return Err(GatewayError::Invalid("前缀身份或长度无效".into()));
        }
        let mut bytes = Vec::with_capacity(PREFIX_DOMAIN.len() + token_count * 4);
        bytes.extend_from_slice(PREFIX_DOMAIN);
        for token in &tokens[..token_count] {
            bytes.extend_from_slice(&token.to_le_bytes());
        }
        Ok(Self {
            run,
            model: model.into(),
            tenant: tenant.into(),
            token_count,
            hash: blake3::hash(&bytes).to_hex().to_string(),
        })
    }
}

#[derive(Default)]
struct State {
    entries: HashMap<PrefixKey, u64>,
    clock: u64,
}

#[derive(Clone)]
pub struct PrefixIndex {
    capacity: usize,
    state: Arc<Mutex<State>>,
}

impl PrefixIndex {
    pub fn new(capacity: usize) -> Result<Self> {
        if capacity == 0 || capacity > 4096 {
            return Err(GatewayError::Invalid("前缀索引容量必须为 1 至 4096".into()));
        }
        Ok(Self {
            capacity,
            state: Arc::new(Mutex::new(State::default())),
        })
    }

    pub fn longest_match(
        &self,
        run: RunId,
        model: &str,
        tenant: &str,
        tokens: &[u32],
        mut available: impl FnMut(&str) -> Result<bool>,
    ) -> Result<Option<PrefixKey>> {
        let mut candidates = self
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("前缀索引锁已损坏".into()))?
            .entries
            .keys()
            .filter(|key| {
                key.run == run
                    && key.model == model
                    && key.tenant == tenant
                    && key.token_count < tokens.len()
            })
            .cloned()
            .collect::<Vec<_>>();
        candidates.sort_unstable_by_key(|key| std::cmp::Reverse(key.token_count));
        for candidate in candidates {
            let expected = PrefixKey::new(run, model, tenant, tokens, candidate.token_count)?;
            if candidate.hash == expected.hash && available(&candidate.hash)? {
                let mut state = self
                    .state
                    .lock()
                    .map_err(|_| GatewayError::Internal("前缀索引锁已损坏".into()))?;
                if state.entries.contains_key(&candidate) {
                    state.clock = state
                        .clock
                        .checked_add(1)
                        .ok_or_else(|| GatewayError::Internal("前缀索引时钟已耗尽".into()))?;
                    let now = state.clock;
                    *state
                        .entries
                        .get_mut(&candidate)
                        .expect("prefix entry was checked") = now;
                    return Ok(Some(candidate));
                }
            }
        }
        Ok(None)
    }

    pub fn insert(&self, key: PrefixKey) -> Result<()> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| GatewayError::Internal("前缀索引锁已损坏".into()))?;
        state.clock = state
            .clock
            .checked_add(1)
            .ok_or_else(|| GatewayError::Internal("前缀索引时钟已耗尽".into()))?;
        let now = state.clock;
        if !state.entries.contains_key(&key) && state.entries.len() == self.capacity {
            let oldest = state
                .entries
                .iter()
                .min_by_key(|(key, last_used)| (**last_used, key.hash.clone()))
                .map(|(key, _)| key.clone())
                .ok_or_else(|| GatewayError::Internal("前缀索引容量状态无效".into()))?;
            state.entries.remove(&oldest);
        }
        state.entries.insert(key, now);
        Ok(())
    }

    pub fn invalidate_run(&self, run: RunId) {
        if let Ok(mut state) = self.state.lock() {
            state.entries.retain(|key, _| key.run != run);
        }
    }

    pub fn clear(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.entries.clear();
        }
    }
}
