use crate::{
    ModelError, ModelStore, Result, SignedManifest, package::read_manifest, store::atomic_write,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs::{self, File},
    io::Read,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CacheState {
    objects: BTreeMap<String, CacheEntry>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CacheEntry {
    references: u64,
    last_used: u64,
    bytes: u64,
}

pub struct StorePin {
    store: ModelStore,
    ids: Vec<String>,
}
impl StorePin {
    pub fn manifest_id(&self) -> &str {
        &self.ids[0]
    }
}
impl Drop for StorePin {
    fn drop(&mut self) {
        let _ = update_references(&self.store, &self.ids, -1);
    }
}

impl ModelStore {
    pub fn pin_manifest(&self, id: &str) -> Result<StorePin> {
        let _guard = self
            .cache_lock
            .lock()
            .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
        let signed = read_manifest(self, id)?;
        for shard in &signed.manifest.shards {
            let stored = self.open_verified(&shard.id)?;
            if stored.spec() != shard {
                return Err(ModelError::invalid("pinned shard does not match manifest"));
            }
        }
        let ids = object_ids(id, &signed);
        update_references_locked(self, &ids, 1)?;
        Ok(StorePin {
            store: self.clone(),
            ids,
        })
    }

    pub fn pin_stage(&self, id: &str, selection: &crate::StageSelection) -> Result<StorePin> {
        let _guard = self
            .cache_lock
            .lock()
            .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
        let signed = read_manifest(self, id)?;
        let shards = signed.manifest.stage_shards(selection)?;
        for shard in &shards {
            let stored = self.open_verified(&shard.id)?;
            if stored.spec() != shard {
                return Err(ModelError::invalid("pinned shard does not match manifest"));
            }
        }
        let mut ids = vec![format!("manifest:{id}")];
        ids.extend(
            shards
                .into_iter()
                .map(|shard| format!("shard:{}", shard.id)),
        );
        update_references_locked(self, &ids, 1)?;
        Ok(StorePin {
            store: self.clone(),
            ids,
        })
    }

    pub fn evict_to(&self, budget_bytes: u64) -> Result<()> {
        let candidates = {
            let _guard = self
                .cache_lock
                .lock()
                .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
            let state = read_state(self)?;
            if total_bytes(&state) <= budget_bytes {
                return Ok(());
            }
            let mut candidates: Vec<_> = state
                .objects
                .iter()
                .filter(|(_, entry)| entry.references == 0)
                .map(|(id, entry)| (entry.last_used, id.clone()))
                .collect();
            candidates.sort();
            candidates
        };
        for (_, key) in candidates {
            let _guard = self
                .cache_lock
                .lock()
                .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
            let state = read_state(self)?;
            if total_bytes(&state) <= budget_bytes {
                return Ok(());
            }
            if state
                .objects
                .get(&key)
                .is_none_or(|entry| entry.references != 0)
            {
                continue;
            }
            let ids = if let Some(id) = key.strip_prefix("manifest:") {
                match read_manifest(self, id) {
                    Ok(signed) => object_ids(id, &signed),
                    Err(_) => vec![key.clone()],
                }
            } else {
                vec![key.clone()]
            };
            if ids.iter().any(|id| {
                state
                    .objects
                    .get(id)
                    .is_some_and(|entry| entry.references != 0)
            }) {
                continue;
            }
            let mut bytes = 0_u64;
            for id in &ids {
                bytes = bytes.saturating_add(state.objects.get(id).map_or(0, |entry| entry.bytes));
                remove_object(self, id)?;
            }
            let mut state = read_state(self)?;
            for id in &ids {
                state.objects.remove(id);
            }
            write_state(self, &state)?;
            if total_bytes(&state).saturating_add(bytes) <= budget_bytes {
                return Ok(());
            }
        }
        let state = read_state(self)?;
        if total_bytes(&state) > budget_bytes {
            return Err(ModelError::CachePressure(format!(
                "pinned model data exceeds the {budget_bytes}-byte cache budget"
            )));
        }
        Ok(())
    }

    pub(crate) fn register_shard(&self, id: &str) -> Result<()> {
        update_references(self, &[format!("shard:{id}")], 0)
    }

    pub(crate) fn retain_manifest(&self, id: &str) -> Result<()> {
        let _guard = self
            .cache_lock
            .lock()
            .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
        let signed = read_manifest(self, id)?;
        update_references_locked(self, &object_ids(id, &signed), 1)
    }
    pub(crate) fn release_manifest(&self, id: &str) -> Result<()> {
        let _guard = self
            .cache_lock
            .lock()
            .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
        let signed = read_manifest(self, id)?;
        update_references_locked(self, &object_ids(id, &signed), -1)
    }

    pub fn remove_manifest(&self, id: &str) -> Result<()> {
        let _guard = self
            .cache_lock
            .lock()
            .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
        let signed = read_manifest(self, id)?;
        let ids = object_ids(id, &signed);
        let mut state = read_state(self)?;
        if ids.iter().any(|key| {
            state
                .objects
                .get(key)
                .is_some_and(|entry| entry.references != 0)
        }) {
            return Err(ModelError::invalid(
                "model is still pinned by a run or reader",
            ));
        }
        let key = format!("manifest:{id}");
        remove_object(self, &key)?;
        state.objects.remove(&key);
        write_state(self, &state)
    }
}

fn object_ids(id: &str, signed: &SignedManifest) -> Vec<String> {
    let mut ids = vec![format!("manifest:{id}")];
    ids.extend(
        signed
            .manifest
            .shards
            .iter()
            .map(|shard| format!("shard:{}", shard.id)),
    );
    ids
}

fn update_references(store: &ModelStore, ids: &[String], delta: i64) -> Result<()> {
    let _guard = store
        .cache_lock
        .lock()
        .map_err(|_| ModelError::invalid("cache lock poisoned"))?;
    update_references_locked(store, ids, delta)
}

fn update_references_locked(store: &ModelStore, ids: &[String], delta: i64) -> Result<()> {
    let mut state = read_state(store)?;
    let mut changed = Vec::new();
    for id in ids {
        let entry = state.objects.entry(id.clone()).or_insert_with(|| {
            let bytes = object_path(store, id)
                .ok()
                .and_then(|path| fs::symlink_metadata(path).ok())
                .map_or(0, |metadata| metadata.len());
            CacheEntry {
                references: 0,
                last_used: 0,
                bytes,
            }
        });
        if delta < 0 {
            if entry.references == 0 {
                for (id, previous) in changed {
                    state.objects.insert(id, previous);
                }
                return Err(ModelError::invalid("model reference count underflow"));
            }
            entry.references -= 1;
        } else {
            entry.references = entry
                .references
                .checked_add(delta as u64)
                .ok_or_else(|| ModelError::invalid("model reference count overflow"))?;
        }
        entry.last_used = timestamp()?;
        changed.push((
            id.clone(),
            CacheEntry {
                references: entry.references,
                last_used: entry.last_used,
                bytes: entry.bytes,
            },
        ));
    }
    write_state(store, &state)
}

fn read_state(store: &ModelStore) -> Result<CacheState> {
    let path = store.root().join("cache.json");
    if !path.exists() {
        return Ok(CacheState::default());
    }
    let mut bytes = Vec::new();
    File::open(path)
        .map_err(io_error)?
        .take(64 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)
        .map_err(io_error)?;
    if bytes.len() > 64 * 1024 * 1024 {
        return Err(ModelError::invalid("cache metadata is too large"));
    }
    serde_json::from_slice(&bytes)
        .map_err(|error| ModelError::invalid(format!("invalid cache metadata: {error}")))
}
fn write_state(store: &ModelStore, state: &CacheState) -> Result<()> {
    atomic_write(
        &store.root().join("cache.json"),
        &serde_json::to_vec(state).map_err(|error| ModelError::invalid(error.to_string()))?,
    )
    .map_err(io_error)
}
fn total_bytes(state: &CacheState) -> u64 {
    state
        .objects
        .values()
        .fold(0_u64, |total, entry| total.saturating_add(entry.bytes))
}
fn timestamp() -> Result<u64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| ModelError::invalid(error.to_string()))
        .map(|duration| duration.as_secs())
}
fn object_path(store: &ModelStore, id: &str) -> Result<PathBuf> {
    if let Some(id) = id.strip_prefix("manifest:") {
        crate::store::validate_id(id)?;
        Ok(store.root().join("manifests").join(format!("{id}.json")))
    } else if let Some(id) = id.strip_prefix("shard:") {
        crate::store::validate_id(id)?;
        Ok(store.object_path(id))
    } else {
        Err(ModelError::invalid("invalid cache object key"))
    }
}
fn remove_object(store: &ModelStore, id: &str) -> Result<()> {
    let path = object_path(store, id)?;
    let metadata = match fs::symlink_metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(io_error(error)),
    };
    if !metadata.file_type().is_file() && !metadata.file_type().is_symlink() {
        return Err(ModelError::invalid(
            "refusing to evict a non-file cache entry",
        ));
    }
    fs::remove_file(path).map_err(io_error)
}
fn io_error(error: std::io::Error) -> ModelError {
    ModelError::invalid(format!("cache I/O failed: {error}"))
}

#[allow(dead_code)]
fn _path_is_local(_path: &Path) {}
