use cet_core::LocalRuntime;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, Weak},
};

static RUNTIMES: Mutex<Option<HashMap<PathBuf, Weak<LocalRuntime>>>> = Mutex::new(None);

pub fn open(
    root: &Path,
    pod_root: Option<&Path>,
    tick_ms: u64,
) -> anyhow::Result<Arc<LocalRuntime>> {
    std::fs::create_dir_all(root)?;
    let root = root.canonicalize()?;
    let mut guard = RUNTIMES.lock().unwrap_or_else(|e| e.into_inner());
    let runtimes = guard.get_or_insert_with(HashMap::new);
    runtimes.retain(|_, runtime| runtime.strong_count() > 0);
    if let Some(runtime) = runtimes.get(&root).and_then(Weak::upgrade) {
        return Ok(runtime);
    }
    let runtime = Arc::new(LocalRuntime::open(&root, pod_root, tick_ms)?);
    runtimes.insert(root, Arc::downgrade(&runtime));
    Ok(runtime)
}

#[cfg(test)]
mod tests {
    use super::*;
    use cet_api::{Core, Query};
    #[test]
    fn ui_and_host_share_the_same_runtime_and_last_owner_releases_lock() {
        let root = tempfile::tempdir().unwrap();
        let config = std::ffi::CString::new(
            serde_json::json!({"mode":"local", "data_dir":root.path(), "tick_ms":0}).to_string(),
        )
        .unwrap();
        let ui = unsafe { crate::cet_core_new(config.as_ptr()) };
        assert!(!ui.is_null());
        let host = open(&root.path().join("."), None, 0).unwrap();
        unsafe { crate::cet_core_free(ui) };
        assert!(host.query(Query::Info).ok);
        drop(host);
        // No registry-owned strong reference survives the last user.
        assert!(LocalRuntime::open(root.path(), None, 0).is_ok());
    }
}
