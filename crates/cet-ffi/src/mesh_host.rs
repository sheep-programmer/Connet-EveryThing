//! In-process QUIC host. Android JNI and macOS C ABI share this lifecycle.
use std::{
    collections::HashSet,
    panic::{AssertUnwindSafe, catch_unwind},
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use cet_api::{ApiResponse, CmdResult};
#[cfg(target_os = "macos")]
use cet_api::{Core, Query};
use cet_core::LocalRuntime;
use serde::Deserialize;
use serde_json::{Value, json};

pub(crate) const MAX_HOST_JSON: usize = 64 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HostConfig {
    data_dir: String,
    #[serde(default)]
    relay: Option<String>,
    #[serde(default)]
    allow_peers: Vec<String>,
}

struct MeshHost {
    root: PathBuf,
    relay: Option<String>,
    allowed: HashSet<cet_net::EndpointId>,
    runtime: Arc<LocalRuntime>,
    tokio: tokio::runtime::Runtime,
    endpoint: cet_net::Endpoint,
    server: tokio::task::JoinHandle<anyhow::Result<()>>,
    live: Arc<AtomicBool>,
}

static HOST: Mutex<Option<MeshHost>> = Mutex::new(None);

fn host_lock() -> std::sync::MutexGuard<'static, Option<MeshHost>> {
    HOST.lock().unwrap_or_else(|error| error.into_inner())
}

fn failure(code: &str, message: &str) -> Value {
    json!({
        "ok": false, "state": "failed",
        "error": {"code": code, "message": message.chars().take(512).collect::<String>()},
    })
}

fn render(value: Value) -> String {
    match serde_json::to_string(&value) {
        Ok(text) if text.len() <= MAX_HOST_JSON => text,
        _ => r#"{"ok":false,"state":"failed","error":{"code":"host_response_too_large","message":"host response exceeds limit"}}"#.into(),
    }
}

pub(crate) fn invalid_config_json(message: &str) -> String {
    render(failure("invalid_argument", message))
}

fn guarded(code: &str, operation: impl FnOnce() -> anyhow::Result<Value>) -> String {
    let value = match catch_unwind(AssertUnwindSafe(operation)) {
        Ok(Ok(value)) => value,
        Ok(Err(error)) => failure(code, &format!("{error:#}")),
        Err(_) => failure("internal", "host operation panicked"),
    };
    render(value)
}

pub(crate) fn start_json(text: &str) -> String {
    guarded("mesh_start_failed", || {
        anyhow::ensure!(text.len() <= MAX_HOST_JSON, "host config is too large");
        let config: HostConfig = serde_json::from_str(text)?;
        start(config)
    })
}

pub(crate) fn status_json() -> String {
    guarded("mesh_status_failed", || {
        let active = host_lock();
        match active.as_ref() {
            Some(host) => host.status(),
            None => Ok(stopped_status()),
        }
    })
}

pub(crate) fn stop_json() -> String {
    guarded("mesh_stop_failed", || {
        let mut active = host_lock();
        let Some(host) = active.take() else {
            return Ok(stopped_status());
        };
        host.live.store(false, Ordering::Release);
        host.server.abort();
        let closed = host.tokio.block_on(async {
            tokio::time::timeout(Duration::from_secs(3), host.endpoint.close()).await
        });
        // Endpoint closure comes first. Retire only remote sessions, preserving
        // the UI runtime, local terminals, Pods, background jobs and sharing.
        let retired = host.runtime.end_remote_sessions();
        host.tokio.shutdown_timeout(Duration::from_secs(2));
        closed.map_err(|_| anyhow::anyhow!("QUIC endpoint close timed out"))?;
        retired?;
        Ok(stopped_status())
    })
}

fn stopped_status() -> Value {
    #[cfg(target_os = "macos")]
    {
        json!({"ok": true, "state": "stopped", "view_count": 0, "control_count": 0})
    }
    #[cfg(not(target_os = "macos"))]
    {
        json!({"ok": true, "state": "stopped"})
    }
}

/// Local owner action only; does not stop listening or recall Pod work.
#[cfg(target_os = "macos")]
pub(crate) fn end_sessions_json() -> String {
    guarded("mesh_end_sessions_failed", || {
        let active = host_lock();
        let Some(host) = active.as_ref() else {
            return Ok(stopped_status());
        };
        host.runtime.end_remote_sessions()?;
        host.status()
    })
}

#[cfg(target_os = "macos")]
fn peer_screen_counts(runtime: &LocalRuntime) -> anyhow::Result<(usize, usize)> {
    use anyhow::Context;
    // Core::query is the local Owner entry point. Never copy session/grant IDs
    // into host status, and never count owner-local self-view as a remote peer.
    let result = runtime.query(Query::RemoteViewList);
    anyhow::ensure!(result.ok, "owner screen-session query failed");
    let data = result.data.context("missing screen-session data")?;
    let sessions = data["sessions"]
        .as_array()
        .context("invalid screen-session list")?;
    let mut views = 0;
    let mut controls = 0;
    for session in sessions {
        let local = session["is_local"]
            .as_bool()
            .context("missing screen-session origin")?;
        if local {
            continue;
        }
        views += 1;
        if session["input_enabled"]
            .as_bool()
            .context("invalid screen-session control flag")?
        {
            controls += 1;
        }
    }
    Ok((views, controls))
}

impl MeshHost {
    fn status(&self) -> anyhow::Result<Value> {
        // Refresh the address: interface/NAT discovery can change after bind.
        let address = serde_json::to_value(self.endpoint.addr())?;
        let status = json!({
            "ok": true,
            "state": if self.server.is_finished() { "failed" } else { "running" },
            "peer_id": self.endpoint.id().to_string(),
            "address": address,
        });
        #[cfg(target_os = "macos")]
        {
            let (views, controls) = peer_screen_counts(&self.runtime)?;
            let mut status = status;
            status["view_count"] = json!(views);
            status["control_count"] = json!(controls);
            Ok(status)
        }
        #[cfg(not(target_os = "macos"))]
        {
            Ok(status)
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests;

fn start(config: HostConfig) -> anyhow::Result<Value> {
    anyhow::ensure!(
        config.data_dir.len() <= 4096 && PathBuf::from(&config.data_dir).is_absolute(),
        "data_dir must be an absolute path of at most 4096 bytes"
    );
    anyhow::ensure!(config.allow_peers.len() <= 256, "too many allowed peers");
    anyhow::ensure!(
        config
            .relay
            .as_ref()
            .is_none_or(|relay| relay.len() <= 2048),
        "relay URL is too long"
    );
    let allowed = config
        .allow_peers
        .iter()
        .map(|peer| peer.parse::<cet_net::EndpointId>())
        .collect::<Result<HashSet<_>, _>>()?;
    let mut active = host_lock();
    let root = PathBuf::from(&config.data_dir);
    std::fs::create_dir_all(&root)?;
    let root = root.canonicalize()?;
    if let Some(host) = active.as_ref() {
        anyhow::ensure!(
            host.root == root && host.relay == config.relay && host.allowed == allowed,
            "a host is already using another configuration; stop it first"
        );
        return host.status();
    }
    let runtime = crate::shared_runtime::open(&root, None, 1000)?;
    let secret = LocalRuntime::credential(&root, "mesh.key")?.parse()?;
    let tokio = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    let endpoint = tokio.block_on(async {
        tokio::time::timeout(
            Duration::from_secs(10),
            cet_net::bind_mesh(secret, config.relay.as_deref()),
        )
        .await
    })??;
    let live = Arc::new(AtomicBool::new(true));
    let admitted_runtime = runtime.clone();
    let handler_runtime = runtime.clone();
    let pairing_runtime = runtime.clone();
    let admitted_live = live.clone();
    let handler_live = live.clone();
    let pairing_live = live.clone();
    let admitted = allowed.clone();
    let server = tokio.spawn(cet_net::serve_mesh_with_pairing(
        endpoint.clone(),
        Arc::new(move |id| {
            admitted_live.load(Ordering::Acquire)
                && (admitted.contains(&id) || admitted_runtime.admits_peer(&id.to_string()))
        }),
        Arc::new(move |id, request| {
            if !handler_live.load(Ordering::Acquire) {
                return ApiResponse {
                    id: request.id,
                    result: CmdResult::err("host_stopped", "remote host is stopped"),
                };
            }
            handler_runtime.handle_from_peer(request, &id.to_string())
        }),
        Some(Arc::new(move |id, request| {
            if !pairing_live.load(Ordering::Acquire) {
                return CmdResult::err("host_stopped", "remote host is stopped");
            }
            pairing_runtime.redeem_pairing(&id.to_string(), request)
        })),
    ));
    let host = MeshHost {
        root,
        relay: config.relay,
        allowed,
        runtime,
        tokio,
        endpoint,
        server,
        live,
    };
    let result = host.status()?;
    *active = Some(host);
    Ok(result)
}
