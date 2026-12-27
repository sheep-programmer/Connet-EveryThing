//! Shared mobile QUIC client. JNI and the iOS C bridge run on background workers.

use std::{
    collections::{BTreeMap, HashSet},
    fs::File,
    io::Read,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use cet_api::{ApiAction, ApiRequest, ApiResponse};
use cet_net::{Endpoint, EndpointAddr, EndpointId, MAX_FRAME, MeshClient};
#[cfg(not(target_os = "ios"))]
use jni::{
    JNIEnv,
    objects::{JObject, JString},
    sys::{jlong, jstring},
};
use serde::Deserialize;
use serde_json::{Value, json};
#[cfg(not(target_os = "ios"))]
use std::panic::{AssertUnwindSafe, catch_unwind};
use tokio::{runtime::Runtime, sync::watch};

const MAX_CLIENTS: usize = 16;
const MAX_PENDING: usize = 16;
const CALL_DEADLINE: Duration = Duration::from_secs(35);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ClientConfig {
    private_dir: String,
    peer_file: String,
    mesh_key: String,
    token_file: String,
    #[serde(default)]
    relay: Option<String>,
    #[serde(default)]
    lan: bool,
}

struct Client {
    // Only JNI background callers hold an Arc. No task retains the client or
    // runtime, so removing a handle and cancelling calls bounds its lifetime.
    runtime: Option<Runtime>,
    slot: i64,
    endpoint: Endpoint,
    mesh: MeshClient,
    root: PathBuf,
    peer_file: String,
    token_file: String,
    peer_id: EndpointId,
    cancelled: watch::Sender<bool>,
    pending: Mutex<HashSet<String>>,
}

impl Client {
    fn runtime(&self) -> &Runtime {
        self.runtime.as_ref().expect("runtime exists until drop")
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        if let Some(runtime) = self.runtime.take() {
            runtime.shutdown_timeout(Duration::from_secs(1));
        }
        // Closing clients keep a tombstone until every in-flight borrower has
        // released its Arc. Rapid open/close cannot exceed endpoint capacity.
        let mut registry = registry();
        if registry
            .clients
            .get(&self.slot)
            .is_some_and(Option::is_none)
        {
            registry.clients.remove(&self.slot);
        }
    }
}

struct Registry {
    next: i64,
    // Empty slots reserve capacity while bind_mesh is still opening.
    clients: BTreeMap<i64, Option<Arc<Client>>>,
}

static CLIENTS: Mutex<Registry> = Mutex::new(Registry {
    next: 1,
    clients: BTreeMap::new(),
});

fn registry() -> std::sync::MutexGuard<'static, Registry> {
    CLIENTS.lock().unwrap_or_else(|error| error.into_inner())
}

struct Reservation(i64);

impl Reservation {
    fn new() -> Result<Self> {
        let mut registry = registry();
        ensure!(registry.clients.len() < MAX_CLIENTS, "clients busy");
        let handle = registry.next;
        registry.next = handle.checked_add(1).context("handle space exhausted")?;
        registry.clients.insert(handle, None);
        Ok(Self(handle))
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        let mut registry = registry();
        if registry.clients.get(&self.0).is_some_and(Option::is_none) {
            registry.clients.remove(&self.0);
        }
    }
}

fn lookup(handle: i64) -> Result<Arc<Client>> {
    registry()
        .clients
        .get(&handle)
        .and_then(Clone::clone)
        .context("closed")
}

/// Like the pairing CLI, only regular, owner-private, singly linked files are
/// read, with metadata checked across open and a byte limit even if they grow.
/// Context.filesDir is supplied by Kotlin, never taken from Dart arguments.
fn read_private(root: &Path, path: &str, limit: usize) -> Result<String> {
    let path = Path::new(path);
    ensure!(path.is_absolute(), "absolute private path required");
    let root = root.canonicalize()?;
    ensure!(
        path.canonicalize()?.starts_with(&root),
        "outside private directory"
    );
    let before = std::fs::symlink_metadata(path)?;
    ensure!(
        before.is_file() && !before.file_type().is_symlink(),
        "regular file required"
    );
    let file = File::open(path)?;
    let opened = file.metadata()?;
    let after = std::fs::symlink_metadata(path)?;
    ensure!(
        opened.is_file()
            && after.is_file()
            && !after.file_type().is_symlink()
            && opened.mode() & 0o077 == 0
            && opened.nlink() == 1
            && before.dev() == opened.dev()
            && before.ino() == opened.ino()
            && after.dev() == opened.dev()
            && after.ino() == opened.ino()
            && path.canonicalize()?.starts_with(root),
        "private file changed or has unsafe permissions"
    );
    ensure!(opened.len() <= limit as u64, "file too large");
    let mut text = String::new();
    file.take((limit + 1) as u64).read_to_string(&mut text)?;
    ensure!(text.len() <= limit, "file too large");
    Ok(text)
}

fn open_client(config: ClientConfig) -> Result<i64> {
    let slot = Reservation::new()?;
    let root = PathBuf::from(config.private_dir);
    ensure!(
        root.is_absolute() && root.is_dir(),
        "private directory required"
    );
    let root = root.canonicalize()?;
    let secret = read_private(&root, &config.mesh_key, 128)?.trim().parse()?;
    let address: EndpointAddr =
        serde_json::from_str(&read_private(&root, &config.peer_file, 65536)?)?;
    read_token(&root, &config.token_file)?;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    let endpoint = runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(10), async {
            if config.lan {
                cet_net::bind_mesh_with(
                    secret,
                    config.relay.as_deref(),
                    cet_net::LanDiscovery::Resolve,
                )
                .await
            } else {
                cet_net::bind_mesh(secret, config.relay.as_deref()).await
            }
        })
        .await?
    })?;
    let mesh = MeshClient::new(endpoint.clone());
    let (cancelled, _) = watch::channel(false);
    let client = Arc::new(Client {
        runtime: Some(runtime),
        slot: slot.0,
        endpoint,
        mesh,
        root,
        peer_file: config.peer_file,
        token_file: config.token_file,
        peer_id: address.id,
        cancelled,
        pending: Mutex::new(HashSet::new()),
    });
    let mut registry = registry();
    let entry = registry.clients.get_mut(&slot.0).context("closed")?;
    *entry = Some(client);
    Ok(slot.0)
}

fn read_token(root: &Path, path: &str) -> Result<String> {
    let token = read_private(root, path, 128)?.trim().to_owned();
    ensure!(
        token.len() == 64 && token.bytes().all(|byte| byte.is_ascii_hexdigit()),
        "invalid token"
    );
    Ok(token)
}

fn decode_request(text: &str, token: &str) -> Result<ApiRequest> {
    ensure!(!text.is_empty() && text.len() <= MAX_FRAME, "invalid frame");
    let mut value: Value = serde_json::from_str(text)?;
    let id = value["id"].as_str().context("missing id")?;
    ensure!(valid_id(id), "invalid id");
    let id = id.to_owned();
    // ApiAction denies unknown fields. The envelope's id/token are consumed
    // here just as ApiRequest's flattened serde envelope consumes them.
    let envelope = value.as_object_mut().context("object required")?;
    envelope.remove("id");
    envelope.remove("token");
    let action: ApiAction = serde_json::from_value(value)?;
    let request = ApiRequest {
        id,
        token: token.to_owned(),
        action,
    };
    ensure!(
        serde_json::to_vec(&request)?.len() <= MAX_FRAME,
        "request too large"
    );
    Ok(request)
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.:".contains(&byte))
}

fn rpc_error(id: &str, code: &str, message: &str) -> Value {
    json!({"id": id, "ok": false, "error": {"code": code, "message": message}})
}

struct Pending<'a> {
    client: &'a Client,
    id: String,
}

impl Drop for Pending<'_> {
    fn drop(&mut self) {
        self.client
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.id);
    }
}

fn call_client(handle: i64, text: &str) -> Value {
    let Ok(mut request) = decode_request(text, "") else {
        // Keep correlation for a valid envelope even when its typed action is
        // rejected. Never parse an oversized frame just to recover an id.
        let id = (text.len() <= MAX_FRAME)
            .then(|| serde_json::from_str::<Value>(text).ok())
            .flatten()
            .and_then(|value| {
                value["id"]
                    .as_str()
                    .filter(|id| valid_id(id))
                    .map(str::to_owned)
            });
        return rpc_error(
            id.as_deref().unwrap_or(""),
            "invalid_argument",
            "请求格式、ID 或大小无效",
        );
    };
    let Ok(client) = lookup(handle) else {
        return rpc_error(&request.id, "closed", "连接已关闭");
    };
    let mut cancelled = client.cancelled.subscribe();
    if *cancelled.borrow() {
        return rpc_error(&request.id, "closed", "连接已关闭");
    }
    {
        let mut pending = client.pending.lock().unwrap_or_else(|e| e.into_inner());
        if pending.len() >= MAX_PENDING || !pending.insert(request.id.clone()) {
            return rpc_error(&request.id, "busy", "请求过多或 ID 重复");
        }
    }
    let _pending = Pending {
        client: &client,
        id: request.id.clone(),
    };
    let config = (|| -> Result<EndpointAddr> {
        request.token = read_token(&client.root, &client.token_file)?;
        ensure!(
            serde_json::to_vec(&request)?.len() <= MAX_FRAME,
            "request too large"
        );
        let address: EndpointAddr =
            serde_json::from_str(&read_private(&client.root, &client.peer_file, 65536)?)?;
        ensure!(address.id == client.peer_id, "peer identity changed");
        Ok(address)
    })();
    let Ok(address) = config else {
        return rpc_error(&request.id, "transport", "请检查私有凭据文件与节点身份");
    };
    // Keep input and writes on the warm session without replaying them when
    // the connection dies after delivery.
    let write = matches!(request.action, ApiAction::Command { .. });
    let outcome = client.runtime().block_on(async {
        if *cancelled.borrow() {
            None
        } else {
            let call = async {
                if write {
                    client.mesh.call_once(address, &request).await
                } else {
                    client.mesh.call(address, &request).await
                }
            };
            tokio::select! {
                biased;
                _ = cancelled.changed() => None,
                result = tokio::time::timeout(CALL_DEADLINE, call) => Some(result),
            }
        }
    });
    match outcome {
        None => rpc_error(&request.id, "closed", "连接已关闭"),
        Some(Ok(Ok(response))) => bounded_response(&request.id, response),
        _ => rpc_error(
            &request.id,
            "transport",
            "QUIC 调用未完成；写操作不会自动重试",
        ),
    }
}

fn bounded_response(id: &str, response: ApiResponse) -> Value {
    if response.id != id {
        return rpc_error(id, "transport", "响应 ID 不匹配");
    }
    match serde_json::to_vec(&response) {
        Ok(bytes) if bytes.len() <= MAX_FRAME => serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| rpc_error(id, "transport", "响应格式无效")),
        _ => rpc_error(id, "too_large", "响应超过 2 MiB"),
    }
}

fn close_client(handle: i64) -> Result<()> {
    let client = registry().clients.get_mut(&handle).and_then(Option::take);
    if let Some(client) = client {
        // Taking the handle prevents new borrowers. Existing Arcs wake
        // immediately and are dropped by their JNI workers on completion.
        client.cancelled.send_replace(true);
        client.runtime().block_on(async {
            let _ = tokio::time::timeout(Duration::from_secs(3), async {
                client.mesh.disconnect().await;
                client.endpoint.close().await;
            })
            .await;
        });
    }
    Ok(())
}

#[cfg(not(target_os = "ios"))]
fn jni_reply(
    env: &mut JNIEnv<'_>,
    operation: impl FnOnce(&mut JNIEnv<'_>) -> Result<Value>,
) -> jstring {
    let value = match catch_unwind(AssertUnwindSafe(|| operation(env))) {
        Ok(Ok(value)) => value,
        _ => json!({"ok": false, "error": {"code": "transport", "message": "QUIC 客户端调用失败"}}),
    };
    env.new_string(value.to_string())
        .map(|text| text.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(not(target_os = "ios"))]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileClientChannel_nativeOpen(
    mut env: JNIEnv<'_>,
    _this: JObject<'_>,
    config: JString<'_>,
) -> jstring {
    jni_reply(&mut env, |env| {
        let text: String = env.get_string(&config)?.into();
        ensure!(text.len() <= 65536, "config too large");
        let handle = open_client(serde_json::from_str(&text)?)?;
        Ok(json!({"ok": true, "handle": handle}))
    })
}

#[cfg(not(target_os = "ios"))]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileClientChannel_nativeCall(
    mut env: JNIEnv<'_>,
    _this: JObject<'_>,
    handle: jlong,
    request: JString<'_>,
) -> jstring {
    jni_reply(&mut env, |env| {
        let text: String = env.get_string(&request)?.into();
        Ok(call_client(handle, &text))
    })
}

#[cfg(not(target_os = "ios"))]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileClientChannel_nativeClose(
    _env: JNIEnv<'_>,
    _this: JObject<'_>,
    handle: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| close_client(handle)));
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct KeyConfig {
    private_dir: String,
    #[serde(default)]
    key_file: Option<String>,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct PairCodeConfig {
    private_dir: String,
    #[serde(default)]
    key_file: Option<String>,
    #[serde(default)]
    output_dir: Option<String>,
    #[serde(default)]
    peer_file: Option<String>,
    #[serde(default)]
    peer_json: Option<String>,
    code: String,
    #[serde(default)]
    relay: Option<String>,
    #[serde(default)]
    lan: bool,
}

// Serialize identity/pairing mutations without blocking an unbounded queue of
// native callers. Mesh RPC uses its own independent concurrency budget.
static PAIRING: Mutex<()> = Mutex::new(());

/// Small openat wrapper: all pairing I/O is relative to pinned directory
/// descriptors, including after a directory is moved. Android obtains flags
/// from its own OsConstants: ARM and x86 Linux use different flag values.
mod pair_files {
    use super::*;
    use std::{
        ffi::{CString, c_char, c_int},
        io::{Error, ErrorKind, Write},
        os::{
            fd::{AsRawFd, FromRawFd},
            unix::ffi::OsStrExt,
        },
    };

    #[derive(Clone, Copy)]
    struct Flags {
        nofollow: c_int,
        cloexec: c_int,
        create_exclusive: c_int,
        nonblock: c_int,
        read_only: c_int,
        write_only: c_int,
    }

    #[cfg(target_os = "android")]
    static FLAGS: std::sync::OnceLock<Flags> = std::sync::OnceLock::new();

    #[cfg(target_os = "android")]
    pub(super) fn initialize(env: &mut JNIEnv<'_>) -> Result<()> {
        if FLAGS.get().is_some() {
            return Ok(());
        }
        let mut get = |name: &str| -> Result<c_int> {
            Ok(env
                .get_static_field("android/system/OsConstants", name, "I")?
                .i()?)
        };
        let flags = Flags {
            nofollow: get("O_NOFOLLOW")?,
            cloexec: get("O_CLOEXEC")?,
            create_exclusive: get("O_CREAT")? | get("O_EXCL")?,
            nonblock: get("O_NONBLOCK")?,
            read_only: get("O_RDONLY")?,
            write_only: get("O_WRONLY")?,
        };
        let _ = FLAGS.set(flags);
        Ok(())
    }

    #[cfg(all(target_os = "android", not(test)))]
    fn flags() -> Result<Flags> {
        FLAGS
            .get()
            .copied()
            .context("Android filesystem flags not initialized")
    }

    // The standalone Rust test runner has no JVM. Use the target's Bionic
    // constants without changing how the installed app reads OsConstants.
    #[cfg(all(target_os = "android", test))]
    fn flags() -> Result<Flags> {
        Ok(FLAGS.get().copied().unwrap_or(Flags {
            nofollow: libc::O_NOFOLLOW,
            cloexec: libc::O_CLOEXEC,
            create_exclusive: libc::O_CREAT | libc::O_EXCL,
            nonblock: libc::O_NONBLOCK,
            read_only: libc::O_RDONLY,
            write_only: libc::O_WRONLY,
        }))
    }

    #[cfg(not(target_os = "android"))]
    fn flags() -> Result<Flags> {
        #[cfg(target_vendor = "apple")]
        let flags = Flags {
            nofollow: 0x100,
            cloexec: 0x1000000,
            create_exclusive: 0x200 | 0x800,
            nonblock: 4,
            read_only: 0,
            write_only: 1,
        };
        #[cfg(not(target_vendor = "apple"))]
        let flags = Flags {
            nofollow: if cfg!(any(target_arch = "arm", target_arch = "aarch64")) {
                0x8000
            } else {
                0x20000
            },
            cloexec: 0x80000,
            create_exclusive: 0x40 | 0x80,
            nonblock: 0x800,
            read_only: 0,
            write_only: 1,
        };
        Ok(flags)
    }

    unsafe extern "C" {
        fn openat(fd: c_int, path: *const c_char, flags: c_int, ...) -> c_int;
        fn mkdirat(fd: c_int, path: *const c_char, mode: u32) -> c_int;
        fn unlinkat(fd: c_int, path: *const c_char, flags: c_int) -> c_int;
        fn renameat(from_fd: c_int, from: *const c_char, to_fd: c_int, to: *const c_char) -> c_int;
    }

    pub(super) struct Directory {
        file: File,
        pub path: PathBuf,
    }

    impl Directory {
        pub fn open(root: &Path, path: &Path, create: bool) -> Result<Self> {
            let os = flags()?;
            ensure!(path.is_absolute(), "absolute private directory required");
            ensure!(
                !path
                    .components()
                    .any(|c| matches!(c, std::path::Component::ParentDir)),
                "parent traversal"
            );
            let root = root.canonicalize()?;
            // Resolve aliases of filesDir (e.g. /data/user/0 vs /data/data), but
            // never follow a directory link that resolves outside app files.
            let mut ancestor = path;
            let mut missing = Vec::new();
            while !ancestor.try_exists()? {
                missing.push(
                    ancestor
                        .file_name()
                        .context("invalid directory")?
                        .to_owned(),
                );
                ancestor = ancestor.parent().context("invalid directory")?;
            }
            ensure!(
                !std::fs::symlink_metadata(ancestor)?
                    .file_type()
                    .is_symlink(),
                "directory symlink"
            );
            let mut resolved = ancestor.canonicalize()?;
            for name in missing.iter().rev() {
                resolved.push(name);
            }
            let relative = resolved.strip_prefix(&root).context("outside app files")?;
            let mut file = File::open(&root)?;
            for component in relative.components() {
                let std::path::Component::Normal(name) = component else {
                    anyhow::bail!("invalid private path");
                };
                let name = CString::new(name.as_bytes())?;
                // O_DIRECTORY is not part of Android's public OsConstants API.
                // O_NOFOLLOW + O_NONBLOCK avoids links/FIFO waits, and fstat
                // below verifies this descriptor is a directory before use.
                let flags = os.read_only | os.nofollow | os.cloexec | os.nonblock;
                let mut raw = unsafe { openat(file.as_raw_fd(), name.as_ptr(), flags) };
                if raw < 0 && Error::last_os_error().kind() == ErrorKind::NotFound && create {
                    if unsafe { mkdirat(file.as_raw_fd(), name.as_ptr(), 0o700) } != 0 {
                        let error = Error::last_os_error();
                        ensure!(
                            error.kind() == ErrorKind::AlreadyExists,
                            "private directory creation failed"
                        );
                    }
                    raw = unsafe { openat(file.as_raw_fd(), name.as_ptr(), flags) };
                    file.sync_all()?;
                }
                ensure!(raw >= 0, "private directory open failed");
                let next = unsafe { File::from_raw_fd(raw) };
                let metadata = next.metadata()?;
                ensure!(
                    metadata.is_dir() && metadata.mode() & 0o7777 == 0o700,
                    "private directory requires 0700"
                );
                file = next;
            }
            Ok(Self {
                file,
                path: resolved,
            })
        }

        pub fn for_file(root: &Path, path: &Path, create: bool) -> Result<(Self, String)> {
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .context("invalid file name")?
                .to_owned();
            Ok((
                Self::open(root, path.parent().context("missing parent")?, create)?,
                name,
            ))
        }

        pub fn child(&self, name: &str) -> Result<Self> {
            let encoded = Self::name(name)?;
            let os = flags()?;
            let flags = os.read_only | os.nofollow | os.cloexec | os.nonblock;
            let mut raw = unsafe { openat(self.file.as_raw_fd(), encoded.as_ptr(), flags) };
            if raw < 0 && Error::last_os_error().kind() == ErrorKind::NotFound {
                if unsafe { mkdirat(self.file.as_raw_fd(), encoded.as_ptr(), 0o700) } != 0 {
                    ensure!(
                        Error::last_os_error().kind() == ErrorKind::AlreadyExists,
                        "private directory creation failed"
                    );
                }
                raw = unsafe { openat(self.file.as_raw_fd(), encoded.as_ptr(), flags) };
                self.sync()?;
            }
            ensure!(raw >= 0, "private directory open failed");
            let file = unsafe { File::from_raw_fd(raw) };
            let metadata = file.metadata()?;
            ensure!(
                metadata.is_dir() && metadata.mode() & 0o7777 == 0o700,
                "private directory requires 0700"
            );
            Ok(Self {
                file,
                path: self.path.join(name),
            })
        }

        fn name(name: &str) -> Result<CString> {
            ensure!(
                !name.is_empty() && name != "." && name != ".." && !name.contains(['/', '\\']),
                "invalid file name"
            );
            Ok(CString::new(name)?)
        }

        pub fn read(&self, name: &str, limit: usize) -> Result<Option<String>> {
            let name = Self::name(name)?;
            let os = flags()?;
            let raw = unsafe {
                openat(
                    self.file.as_raw_fd(),
                    name.as_ptr(),
                    os.read_only | os.nofollow | os.cloexec | os.nonblock,
                )
            };
            if raw < 0 {
                let error = Error::last_os_error();
                if error.kind() == ErrorKind::NotFound {
                    return Ok(None);
                }
                return Err(error.into());
            }
            let file = unsafe { File::from_raw_fd(raw) };
            let metadata = file.metadata()?;
            ensure!(
                metadata.is_file() && metadata.mode() & 0o077 == 0 && metadata.nlink() == 1,
                "unsafe private file"
            );
            ensure!(metadata.len() <= limit as u64, "private file too large");
            let mut text = String::new();
            file.take((limit + 1) as u64).read_to_string(&mut text)?;
            ensure!(text.len() <= limit, "private file too large");
            Ok(Some(text))
        }

        pub fn write_new(&self, name: &str, text: &str) -> Result<()> {
            let name_c = Self::name(name)?;
            let os = flags()?;
            let raw = unsafe {
                openat(
                    self.file.as_raw_fd(),
                    name_c.as_ptr(),
                    os.write_only | os.create_exclusive | os.nofollow | os.cloexec,
                    0o600u32,
                )
            };
            ensure!(raw >= 0, "private file already exists or cannot be created");
            let mut file = unsafe { File::from_raw_fd(raw) };
            let result = file
                .write_all(text.as_bytes())
                .and_then(|_| file.sync_all());
            if let Err(error) = result {
                self.remove(name)?;
                return Err(error.into());
            }
            self.sync()
        }

        pub fn remove(&self, name: &str) -> Result<()> {
            let name = Self::name(name)?;
            if unsafe { unlinkat(self.file.as_raw_fd(), name.as_ptr(), 0) } != 0 {
                let error = Error::last_os_error();
                if error.kind() != ErrorKind::NotFound {
                    return Err(error.into());
                }
            }
            self.sync()
        }

        pub fn replace(&self, name: &str, text: &str) -> Result<()> {
            // Reject unsafe existing destinations, then publish a fully synced
            // private file atomically. renameat never follows the destination.
            self.read(name, MAX_FRAME)?;
            let destination = Self::name(name)?;
            let temporary = format!(".pair-{}", random_hex());
            self.write_new(&temporary, text)?;
            let encoded = Self::name(&temporary)?;
            if unsafe {
                renameat(
                    self.file.as_raw_fd(),
                    encoded.as_ptr(),
                    self.file.as_raw_fd(),
                    destination.as_ptr(),
                )
            } != 0
            {
                let error = Error::last_os_error();
                let _ = self.remove(&temporary);
                return Err(error.into());
            }
            self.sync()
        }

        pub fn empty(&self) -> Result<bool> {
            let opened = self.file.metadata()?;
            let before = std::fs::symlink_metadata(&self.path)?;
            ensure!(
                before.is_dir() && before.dev() == opened.dev() && before.ino() == opened.ino(),
                "directory changed"
            );
            let empty = std::fs::read_dir(&self.path)?.next().transpose()?.is_none();
            let after = std::fs::symlink_metadata(&self.path)?;
            ensure!(
                after.is_dir() && after.dev() == opened.dev() && after.ino() == opened.ino(),
                "directory changed"
            );
            Ok(empty)
        }

        pub fn sync(&self) -> Result<()> {
            Ok(self.file.sync_all()?)
        }
    }
}

fn random_hex() -> String {
    cet_net::SecretKey::generate()
        .to_bytes()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn identity_path(root: &Path, configured: Option<&str>) -> PathBuf {
    configured
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| root.join("cet/client/identity.key"))
}

fn generate_key(config: KeyConfig) -> Result<Value> {
    let _guard = PAIRING
        .try_lock()
        .map_err(|_| anyhow::anyhow!("pairing busy"))?;
    let root = Path::new(&config.private_dir);
    let path = identity_path(root, config.key_file.as_deref());
    let (directory, name) = pair_files::Directory::for_file(root, &path, true)?;
    let secret = if let Some(text) = directory.read(&name, 128)? {
        text.trim().parse::<cet_net::SecretKey>()?
    } else {
        let text = random_hex();
        directory.write_new(&name, &text)?;
        text.parse()?
    };
    Ok(
        json!({"ok": true, "public_key": secret.public().to_string(), "key_file": directory.path.join(name)}),
    )
}

fn pairing_code_tag(secret: &cet_net::SecretKey, server: EndpointId, code: &str) -> String {
    // Deterministic, domain-separated, keyed fingerprint using the existing
    // crypto implementation. Neither plaintext short codes nor invitation
    // secrets are persisted. The tag is bound to both device and server.
    secret
        .sign(format!("cet/pair-code/v2\0{server}\0{code}").as_bytes())
        .to_bytes()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn pairing_grant(result: &cet_api::CmdResult, peer_id: &str) -> Result<Value> {
    let data = result.data.as_ref().context("missing grant metadata")?;
    let id = data["grant_id"].as_str().context("missing grant id")?;
    ensure!(!id.is_empty() && id.len() <= 128, "invalid grant id");
    ensure!(
        data["peer_id"].as_str() == Some(peer_id),
        "grant bound to a different device"
    );
    let expires = data["expires_at_ms"]
        .as_i64()
        .context("missing grant expiry")?;
    ensure!(expires > 0, "invalid grant expiry");
    ensure!(
        data["pod_id"].is_null()
            || data["pod_id"]
                .as_str()
                .is_some_and(|id| !id.is_empty() && id.len() <= 128),
        "invalid grant scope"
    );
    Ok(
        json!({"grant_id": id, "peer_id": peer_id, "pod_id": data["pod_id"], "expires_at_ms": expires}),
    )
}

fn redeem_code(
    secret: cet_net::SecretKey,
    server: EndpointAddr,
    token: String,
    code: String,
    relay: Option<&str>,
    lan: bool,
) -> Result<cet_api::CmdResult> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    let response = runtime.block_on(async {
        let endpoint = tokio::time::timeout(Duration::from_secs(10), async {
            if lan {
                cet_net::bind_mesh_with(secret, relay, cet_net::LanDiscovery::Resolve).await
            } else {
                cet_net::bind_mesh(secret, relay).await
            }
        })
        .await??;
        let response = cet_net::pair_call(
            &endpoint,
            server,
            &cet_api::PairRequest {
                invitation_id: String::new(),
                secret: String::new(),
                token,
                short_code: Some(code),
            },
        )
        .await;
        let _ = tokio::time::timeout(Duration::from_secs(3), endpoint.close()).await;
        response
    });
    runtime.shutdown_timeout(Duration::from_secs(1));
    response
}

fn pair_code(config: PairCodeConfig) -> Result<Value> {
    let _guard = PAIRING
        .try_lock()
        .map_err(|_| anyhow::anyhow!("pairing busy"))?;
    let _capacity = Reservation::new()?;
    let code: String = config
        .code
        .chars()
        .filter(|c| *c != '-' && !c.is_whitespace())
        .flat_map(char::to_uppercase)
        .collect();
    ensure!(
        code.len() == 8
            && code
                .bytes()
                .all(|b| b"ABCDEFGHJKMNPQRSTUVWXYZ23456789".contains(&b)),
        "invalid short code"
    );
    let root = Path::new(&config.private_dir);
    let key_path = identity_path(root, config.key_file.as_deref());
    let (key_directory, key_name) = pair_files::Directory::for_file(root, &key_path, false)?;
    let key_path = key_directory.path.join(&key_name);
    let secret: cet_net::SecretKey = key_directory
        .read(&key_name, 128)?
        .context("generate identity first")?
        .trim()
        .parse()?;
    let peer_id = secret.public().to_string();
    let text = if let Some(text) = config.peer_json.as_deref().filter(|s| !s.trim().is_empty()) {
        ensure!(text.len() <= 65536, "address too large");
        text.to_owned()
    } else {
        read_private(
            root,
            config
                .peer_file
                .as_deref()
                .context("missing peer address")?,
            65536,
        )?
    };
    // A public EndpointAddr is the normal phone input. A full PairTicket is
    // also accepted, with its version, expiry and exact device binding checked.
    let server: EndpointAddr = match serde_json::from_str(&text) {
        Ok(address) => address,
        Err(_) => {
            let ticket: cet_net::PairTicket = serde_json::from_str(&text)?;
            ensure!(
                ticket.version == 1 && ticket.invitation.peer_id == peer_id,
                "ticket bound to a different device"
            );
            ensure!(
                !ticket.invitation.id.is_empty() && ticket.invitation.id.len() <= 64,
                "invalid invitation"
            );
            ensure!(
                ticket.invitation.secret.len() == 64
                    && ticket
                        .invitation
                        .secret
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit()),
                "invalid invitation secret"
            );
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)?
                .as_millis() as i64;
            ensure!(ticket.invitation.expires_at_ms > now, "invitation expired");
            ticket.server
        }
    };
    let output_path = config
        .output_dir
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| root.join("cet/client/pairings").join(server.id.to_string()));
    let directory = pair_files::Directory::open(root, &output_path, true)?;
    let pin = json!({"mode": "code", "server_id": server.id, "peer_id": peer_id});
    let previous = if let Some(text) = directory.read("pair-state.json", 4096)? {
        let state: Value = serde_json::from_str(&text)?;
        ensure!(
            matches!(state["version"].as_u64(), Some(1 | 2)),
            "unsupported pairing state"
        );
        for field in ["mode", "server_id", "peer_id"] {
            ensure!(
                state[field] == pin[field],
                "output belongs to another pairing"
            );
        }
        state
    } else {
        ensure!(directory.empty()?, "new pairing output must be empty");
        let state =
            json!({"version": 2, "mode": "code", "server_id": server.id, "peer_id": peer_id});
        directory.write_new("pair-state.json", &serde_json::to_string(&state)?)?;
        state
    };
    let mut connection = json!({
        "label": "已配对节点", "transport": "quic",
        "peer_file": directory.path.join("host-address.json"),
        "mesh_key": key_path, "token_file": directory.path.join("worker.token"),
    });
    if let Some(relay) = &config.relay {
        connection["relay"] = json!(relay);
    }
    if config.lan {
        connection["lan"] = json!(true);
    }
    let configs = [
        ("host-address.json", serde_json::to_value(&server)?),
        (
            "connections.json",
            json!({"version": 1, "connections": [connection]}),
        ),
    ];
    let has_config = directory.read("connections.json", 65536)?.is_some();
    let saved = directory
        .read("worker.token", 128)?
        .map(|text| text.trim().to_owned());
    ensure!(
        saved.is_some() || !has_config,
        "saved pairing credential missing"
    );
    if let Some(token) = &saved {
        ensure!(
            token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
            "invalid saved token"
        );
    }
    let tag = pairing_code_tag(&secret, server.id, &code);
    let attempt = directory.child("attempts")?.child(&tag)?;
    let mut state = if let Some(text) = attempt.read("pair-state.json", 8192)? {
        let state: Value = serde_json::from_str(&text)?;
        ensure!(
            state["version"] == 2
                && state["server_id"] == pin["server_id"]
                && state["peer_id"] == pin["peer_id"]
                && state["code_tag"] == tag,
            "attempt belongs to another invitation"
        );
        state
    } else {
        ensure!(attempt.empty()?, "unexpected attempt files");
        let state = json!({
            "version": 2, "server_id": server.id, "peer_id": peer_id,
            "code_tag": tag, "token": random_hex(), "legacy_fallback": false, "grant": null,
        });
        attempt.write_new("pair-state.json", &serde_json::to_string(&state)?)?;
        state
    };
    let mut token = state["token"]
        .as_str()
        .context("missing attempt nonce")?
        .to_owned();
    ensure!(
        token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid attempt nonce"
    );
    // Keep the initial uncommitted credential at the historical file path for
    // crash recovery. A renewal never replaces an active credential pre-RPC.
    if saved.is_none() {
        directory.write_new("worker.token", &token)?;
    }
    let result = || json!({"ok": true, "connections_file": directory.path.join("connections.json"), "public_key": peer_id, "server_id": server.id});
    // Always confirm with the server, even when a config already exists. This
    // detects a recalled/expired grant and prevents cached false success.
    let mut response = redeem_code(
        secret.clone(),
        server.clone(),
        token.clone(),
        code.clone(),
        config.relay.as_deref(),
        config.lan,
    )?;
    if !response.ok
        && response
            .error
            .as_ref()
            .is_some_and(|error| error.code == "pairing_denied")
        && previous["version"] == 1
        && state["legacy_fallback"] != true
        && let Some(legacy) = saved.as_ref().filter(|legacy| **legacy != token)
    {
        // v1 had no short-code fingerprint. Only after a definitive rejection
        // of the fresh nonce may its old credential recover the same consumed
        // invitation. An ambiguous response never rotates an attempt's nonce.
        token = legacy.clone();
        state["initial_token"] = state["token"].clone();
        state["token"] = json!(token);
        state["legacy_fallback"] = json!(true);
        attempt.replace("pair-state.json", &serde_json::to_string(&state)?)?;
        response = redeem_code(
            secret,
            server.clone(),
            token.clone(),
            code,
            config.relay.as_deref(),
            config.lan,
        )?;
    }
    if !response.ok {
        if !has_config
            && directory
                .read("worker.token", 128)?
                .is_some_and(|saved| saved.trim() == token)
        {
            directory.remove("worker.token")?;
        }
        // Retain the private nonce record so the same code can never silently
        // acquire a different credential after a failed/uncertain attempt.
        return Ok(json!({"ok": false, "error": {"code": "denied"}}));
    }
    let grant = pairing_grant(&response, &peer_id)?;
    state["grant"] = grant.clone();
    attempt.replace("pair-state.json", &serde_json::to_string(&state)?)?;
    // Publish only after successful redemption and durable attempt metadata.
    // Old active config/token stay intact if a new invitation's answer is lost.
    directory.replace("worker.token", &token)?;
    for (name, value) in &configs {
        directory.replace(name, &serde_json::to_string_pretty(value)?)?;
    }
    directory.replace(
        "pair-state.json",
        &serde_json::to_string(&json!({
            "version": 2, "mode": "code", "server_id": server.id, "peer_id": peer_id,
            "active_code_tag": tag, "grant": grant,
        }))?,
    )?;
    directory.sync()?;
    Ok(result())
}

#[cfg(not(target_os = "ios"))]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileClientChannel_nativeGenerateKey(
    mut env: JNIEnv<'_>,
    _this: JObject<'_>,
    config: JString<'_>,
) -> jstring {
    jni_reply(&mut env, |env| {
        #[cfg(target_os = "android")]
        pair_files::initialize(env)?;
        let text: String = env.get_string(&config)?.into();
        ensure!(text.len() <= 131072, "config too large");
        generate_key(serde_json::from_str(&text)?)
    })
}

#[cfg(not(target_os = "ios"))]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileClientChannel_nativePairCode(
    mut env: JNIEnv<'_>,
    _this: JObject<'_>,
    config: JString<'_>,
) -> jstring {
    jni_reply(&mut env, |env| {
        #[cfg(target_os = "android")]
        pair_files::initialize(env)?;
        let text: String = env.get_string(&config)?.into();
        ensure!(text.len() <= 131072, "config too large");
        pair_code(serde_json::from_str(&text)?)
    })
}

/// iOS supplies private_dir from the application container, never from Flutter.
/// The return value is owned by Swift and released via cet_string_free.
///
/// # Safety
/// Both pointers must be valid during the call and point to NUL-terminated UTF-8.
#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_ios_mesh(
    method: *const std::ffi::c_char,
    payload: *const std::ffi::c_char,
) -> *mut std::ffi::c_char {
    crate::guarded(|| {
        let run = || -> Result<Value> {
            let method = unsafe { crate::read_str(method) }.context("method")?;
            let text = unsafe { crate::read_str(payload) }.context("payload")?;
            ensure!(
                text.len()
                    <= if method == "call" {
                        MAX_FRAME * 2 + 256
                    } else {
                        65536
                    },
                "frame"
            );
            match method {
                "generateKey" => generate_key(serde_json::from_str(text)?),
                "pairCode" => pair_code(serde_json::from_str(text)?),
                "open" => Ok(json!({"handle":open_client(serde_json::from_str(text)?)?})),
                "close" | "call" => {
                    let args: Value = serde_json::from_str(text)?;
                    let handle = args["handle"].as_i64().context("handle")?;
                    if method == "close" {
                        close_client(handle)?;
                        Ok(json!({"ok":true}))
                    } else {
                        Ok(call_client(
                            handle,
                            args["request"].as_str().context("request")?,
                        ))
                    }
                }
                _ => anyhow::bail!("unsupported operation"),
            }
        };
        run()
            .unwrap_or_else(|_| json!({"ok":false, "error":{"code":"transport"}}))
            .to_string()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    static TEST_CLIENTS: Mutex<()> = Mutex::new(());

    fn private_file(root: &std::path::Path, name: &str, text: &str) -> String {
        let path = root.join(name);
        std::fs::write(&path, text).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        path.to_str().unwrap().to_owned()
    }

    #[test]
    fn private_reads_bound_bytes_and_reject_external_symlink_and_hardlink() {
        let root = tempfile::tempdir().unwrap();
        let elsewhere = tempfile::tempdir().unwrap();
        let inside = private_file(root.path(), "inside", "secret");
        assert_eq!(read_private(root.path(), &inside, 6).unwrap(), "secret");
        assert!(read_private(root.path(), &inside, 5).is_err());
        let outside = private_file(elsewhere.path(), "outside", "secret");
        assert!(read_private(root.path(), &outside, 128).is_err());
        let link = root.path().join("link");
        std::os::unix::fs::symlink(&inside, &link).unwrap();
        assert!(read_private(root.path(), link.to_str().unwrap(), 128).is_err());
        let hard = root.path().join("hard");
        match std::fs::hard_link(&inside, &hard) {
            Ok(()) => assert!(read_private(root.path(), &inside, 128).is_err()),
            // SELinux can deny creating the test hard link in an app's
            // files directory. Symlink and path checks above still run.
            #[cfg(target_os = "android")]
            Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {}
            Err(error) => panic!("could not create test hard link: {error}"),
        }
    }

    #[test]
    fn request_id_is_required_bounded_and_token_is_injected_from_private_file() {
        assert!(decode_request(r#"{"op":"query","query":{"type":"info"}}"#, "a").is_err());
        assert!(decode_request(r#"{"id":"","op":"query","query":{"type":"info"}}"#, "a").is_err());
        assert!(
            decode_request(
                r#"{"id":"bad\nid","op":"query","query":{"type":"info"}}"#,
                "a"
            )
            .is_err()
        );
        let request = decode_request(
            r#"{"id":"ui-1","token":"untrusted","op":"query","query":{"type":"info"}}"#,
            "private-token",
        )
        .unwrap();
        assert_eq!(request.token, "private-token");
        assert_eq!(request.id, "ui-1");
        let oversized = format!(
            r#"{{"id":"ui-1","op":"query","padding":"{}","query":{{"type":"info"}}}}"#,
            "x".repeat(cet_net::MAX_FRAME)
        );
        assert!(decode_request(&oversized, "a").is_err());
    }

    #[test]
    fn native_close_is_idempotent_and_invalid_handles_are_safe() {
        assert!(close_client(i64::MAX).is_ok());
        assert!(close_client(i64::MAX).is_ok());
        let response = call_client(
            i64::MAX,
            r#"{"id":"ui-1","op":"query","query":{"type":"info"}}"#,
        );
        assert_eq!(response["id"], "ui-1");
        assert_eq!(response["error"]["code"], "closed");
    }

    #[test]
    fn invalid_actions_keep_a_valid_envelope_id() {
        let response = call_client(
            i64::MAX,
            r#"{"id":"ui-invalid","op":"command","command":{"type":"unknown_command"}}"#,
        );
        assert_eq!(response["id"], "ui-invalid");
        assert_eq!(response["error"]["code"], "invalid_argument");
    }

    #[test]
    fn open_call_and_close_cancel_a_real_pending_quic_request() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let root = tempfile::tempdir().unwrap();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let host = runtime
            .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
            .unwrap();
        let config = ClientConfig {
            private_dir: root.path().to_str().unwrap().to_owned(),
            peer_file: private_file(
                root.path(),
                "peer.json",
                &serde_json::to_string(&host.addr()).unwrap(),
            ),
            mesh_key: private_file(
                root.path(),
                "mesh.key",
                &cet_net::SecretKey::generate()
                    .to_bytes()
                    .iter()
                    .map(|byte| format!("{byte:02x}"))
                    .collect::<String>(),
            ),
            token_file: private_file(root.path(), "owner.token", &"a".repeat(64)),
            relay: None,
            lan: false,
        };
        let handle = open_client(config).unwrap();
        let client = lookup(handle).unwrap();
        let weak = std::sync::Arc::downgrade(&client);
        drop(client);
        let pending = std::thread::spawn(move || {
            call_client(
                handle,
                r#"{"id":"pending","op":"query","query":{"type":"info"}}"#,
            )
        });
        // Wait until the request holds its slot, rather than guessing a sleep.
        let start = std::time::Instant::now();
        while lookup(handle).unwrap().pending.lock().unwrap().is_empty() {
            assert!(start.elapsed() < std::time::Duration::from_secs(3));
            std::thread::yield_now();
        }
        close_client(handle).unwrap();
        let response = pending.join().unwrap();
        assert_eq!(response["id"], "pending");
        assert_eq!(response["error"]["code"], "closed");
        close_client(handle).unwrap();
        assert!(
            weak.upgrade().is_none(),
            "closed handles must release their Arc"
        );
        runtime.block_on(host.close());
    }

    #[test]
    fn queries_reuse_quic_but_lost_write_responses_are_never_replayed() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        use std::collections::HashMap;
        let root = tempfile::tempdir().unwrap();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let host = runtime
            .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
            .unwrap();
        let observed = Arc::new(Mutex::new(Vec::new()));
        let records = observed.clone();
        let service: cet_net::ServiceHandler = Arc::new(move |connection| {
            let records = records.clone();
            Box::pin(async move {
                while let Ok((mut send, mut recv)) = connection.accept_bi().await {
                    let bytes = recv.read_to_end(MAX_FRAME).await.unwrap();
                    let request: ApiRequest = serde_json::from_slice(&bytes).unwrap();
                    records.lock().unwrap().push((
                        request.id.clone(),
                        connection.stable_id(),
                        request.token.clone(),
                    ));
                    if matches!(request.action, ApiAction::Command { .. }) {
                        // The command has been received; lose its answer. A
                        // retry here could repeat a write on an older server.
                        connection.close(1u32.into(), b"response lost");
                        break;
                    }
                    let response =
                        json!({"id": request.id, "ok": true, "data": {"received": true}});
                    send.write_all(&serde_json::to_vec(&response).unwrap())
                        .await
                        .unwrap();
                    send.finish().unwrap();
                }
            })
        });
        let server = runtime.spawn(cet_net::serve_mesh_with_services(
            host.clone(),
            Arc::new(|_| true),
            Arc::new(|_, _| unreachable!()),
            None,
            Arc::new(cet_net::PairRateLimiter::default_limits()),
            HashMap::from([(cet_net::ALPN, service)]),
        ));
        let peer_file = private_file(
            root.path(),
            "peer.json",
            &serde_json::to_string(&host.addr()).unwrap(),
        );
        let token_file = private_file(root.path(), "owner.token", &"a".repeat(64));
        let key = cet_net::SecretKey::generate()
            .to_bytes()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        let handle = open_client(ClientConfig {
            private_dir: root.path().to_str().unwrap().to_owned(),
            peer_file: peer_file.clone(),
            token_file: token_file.clone(),
            mesh_key: private_file(root.path(), "mesh.key", &key),
            relay: None,
            lan: false,
        })
        .unwrap();
        assert_eq!(
            call_client(
                handle,
                r#"{"id":"q1","op":"query","query":{"type":"info"}}"#
            )["ok"],
            true
        );
        std::fs::write(&token_file, "b".repeat(64)).unwrap();
        assert_eq!(
            call_client(
                handle,
                r#"{"id":"q2","op":"query","query":{"type":"info"}}"#
            )["ok"],
            true
        );
        let response = call_client(
            handle,
            r#"{"id":"write1","op":"command","command":{"type":"recall_all"}}"#,
        );
        assert_eq!(response["error"]["code"], "transport");
        let records = observed.lock().unwrap();
        assert_eq!(records.len(), 3, "the lost write must be sent exactly once");
        assert_eq!(records[0].1, records[1].1, "queries reuse their session");
        assert_eq!(
            records[1].1, records[2].1,
            "writes reuse the warm session without making them replayable"
        );
        assert_eq!(records[0].2, "a".repeat(64));
        assert_eq!(
            records[1].2,
            "b".repeat(64),
            "read credential rotation on each call"
        );
        drop(records);
        let impostor = EndpointAddr::new(cet_net::SecretKey::generate().public());
        std::fs::write(&peer_file, serde_json::to_vec(&impostor).unwrap()).unwrap();
        assert_eq!(
            call_client(
                handle,
                r#"{"id":"q3","op":"query","query":{"type":"info"}}"#
            )["error"]["code"],
            "transport"
        );
        assert_eq!(
            observed.lock().unwrap().len(),
            3,
            "a changed peer key must never be dialed"
        );
        close_client(handle).unwrap();
        server.abort();
        runtime.block_on(host.close());
    }

    #[test]
    fn responses_enforce_utf8_size_and_correlation() {
        let response = |id: &str, data: Value| ApiResponse {
            id: id.to_owned(),
            result: cet_api::CmdResult::ok_with(data),
        };
        assert_eq!(
            bounded_response("r", response("other", Value::Null))["error"]["code"],
            "transport"
        );
        assert_eq!(
            bounded_response("r", response("r", json!("中".repeat(MAX_FRAME / 3))))["error"]["code"],
            "too_large"
        );
        assert_eq!(
            bounded_response("r", response("r", json!({"value": 1})))["data"]["value"],
            1
        );
    }

    #[test]
    fn closing_handles_keep_capacity_until_the_last_arc_is_released() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let root = tempfile::tempdir().unwrap();
        let key = cet_net::SecretKey::generate()
            .to_bytes()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        let peer = EndpointAddr::new(cet_net::SecretKey::generate().public());
        let handle = open_client(ClientConfig {
            private_dir: root.path().to_str().unwrap().to_owned(),
            peer_file: private_file(
                root.path(),
                "peer.json",
                &serde_json::to_string(&peer).unwrap(),
            ),
            token_file: private_file(root.path(), "owner.token", &"a".repeat(64)),
            mesh_key: private_file(root.path(), "mesh.key", &key),
            relay: None,
            lan: false,
        })
        .unwrap();
        let held = lookup(handle).unwrap();
        let reserved: Vec<_> = (0..15).map(|_| Reservation::new().unwrap()).collect();
        assert!(Reservation::new().is_err());
        close_client(handle).unwrap();
        close_client(handle).unwrap();
        assert!(
            Reservation::new().is_err(),
            "closing Arcs still own endpoints and must count against capacity"
        );
        drop(held);
        let available = Reservation::new().unwrap();
        drop(available);
        drop(reserved);
    }

    #[test]
    fn generated_identity_is_private_stable_and_confined_to_app_files() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let root = tempfile::tempdir().unwrap();
        let key_file = root.path().join("mac-acceptance/identity.key");
        let config = KeyConfig {
            private_dir: root.path().to_str().unwrap().to_owned(),
            key_file: Some(key_file.to_str().unwrap().to_owned()),
        };
        let first = generate_key(config.clone()).unwrap();
        let again = generate_key(config).unwrap();
        assert_eq!(first["public_key"], again["public_key"]);
        assert_eq!(first["public_key"].as_str().unwrap().len(), 64);
        assert_eq!(std::fs::metadata(&key_file).unwrap().mode() & 0o777, 0o600);
        assert_eq!(
            std::fs::metadata(key_file.parent().unwrap())
                .unwrap()
                .mode()
                & 0o777,
            0o700
        );
        let external = tempfile::tempdir().unwrap();
        assert!(
            generate_key(KeyConfig {
                private_dir: root.path().to_str().unwrap().to_owned(),
                key_file: Some(
                    external
                        .path()
                        .join("escape.key")
                        .to_str()
                        .unwrap()
                        .to_owned()
                ),
            })
            .is_err()
        );
        let link = root.path().join("link");
        std::os::unix::fs::symlink(external.path(), &link).unwrap();
        assert!(
            generate_key(KeyConfig {
                private_dir: root.path().to_str().unwrap().to_owned(),
                key_file: Some(link.join("escape.key").to_str().unwrap().to_owned()),
            })
            .is_err()
        );
    }

    #[test]
    fn native_pairing_recovers_a_lost_answer_with_the_same_grant_and_token() {
        use cet_api::{Command, Core, PairRequest};
        let _serial = TEST_CLIENTS.lock().unwrap();
        let files = tempfile::tempdir().unwrap();
        let host_files = tempfile::tempdir().unwrap();
        let core = Arc::new(cet_core::LocalRuntime::open(host_files.path(), None, 0).unwrap());
        let identity = generate_key(KeyConfig {
            private_dir: files.path().to_str().unwrap().to_owned(),
            key_file: Some(
                files
                    .path()
                    .join("mac-acceptance/identity.key")
                    .to_str()
                    .unwrap()
                    .to_owned(),
            ),
        })
        .unwrap();
        let public_key = identity["public_key"].as_str().unwrap();
        let pending = core.dispatch(Command::CreatePairInvite {
            name: "android".into(),
            peer_id: public_key.into(),
            pod_id: None,
            expires_s: 300,
            grant_expires_s: 300,
        });
        assert!(pending.ok);
        let approval = pending.data.unwrap()["approval_id"]
            .as_str()
            .unwrap()
            .to_owned();
        let issued = core.dispatch(Command::Approve { id: approval });
        assert!(issued.ok);
        let code = issued.data.unwrap()["short_code"]
            .as_str()
            .unwrap()
            .to_owned();
        let runtime = Runtime::new().unwrap();
        let host = runtime
            .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
            .unwrap();
        let address = host.addr();
        let received = Arc::new(Mutex::new(Vec::new()));
        let records = received.clone();
        let server_host = host.clone();
        let server_core = core.clone();
        let server = runtime.spawn(async move {
            for attempt in 0..3 {
                let connection = server_host.accept().await.unwrap().await.unwrap();
                assert_eq!(connection.alpn(), cet_net::PAIR_ALPN);
                let (mut send, mut recv) = connection.accept_bi().await.unwrap();
                let bytes = recv.read_to_end(8192).await.unwrap();
                let request: PairRequest = serde_json::from_slice(&bytes).unwrap();
                records.lock().unwrap().push(request.token.clone());
                let result =
                    server_core.redeem_pairing(&connection.remote_id().to_string(), request);
                assert!(result.ok);
                if attempt == 0 {
                    connection.close(1u32.into(), b"lost answer");
                } else {
                    assert_eq!(result.data.as_ref().unwrap()["replayed"], true);
                    send.write_all(&serde_json::to_vec(&result).unwrap())
                        .await
                        .unwrap();
                    send.finish().unwrap();
                    let _ = send.stopped().await;
                }
            }
        });
        let output = files.path().join("mac-acceptance/paired");
        let config = PairCodeConfig {
            private_dir: files.path().to_str().unwrap().to_owned(),
            key_file: Some(identity["key_file"].as_str().unwrap().to_owned()),
            output_dir: Some(output.to_str().unwrap().to_owned()),
            peer_file: None,
            peer_json: Some(serde_json::to_string(&address).unwrap()),
            code,
            relay: None,
            lan: false,
        };
        assert!(
            pair_code(config.clone()).is_err(),
            "a lost answer must remain retryable"
        );
        let saved_token = std::fs::read_to_string(output.join("worker.token")).unwrap();
        let result = pair_code(config.clone()).unwrap();
        assert_eq!(result["ok"], true);
        assert!(Path::new(result["connections_file"].as_str().unwrap()).exists());
        assert_eq!(
            pair_code(config.clone()).unwrap()["ok"],
            true,
            "completed pairing confirms the same grant without creating another"
        );
        assert_eq!(
            received.lock().unwrap().as_slice(),
            &[saved_token.clone(), saved_token.clone(), saved_token]
        );
        let saved: Value = serde_json::from_str(
            &std::fs::read_to_string(output.join("connections.json")).unwrap(),
        )
        .unwrap();
        assert!(saved["connections"][0].get("executable").is_none());
        assert_eq!(std::fs::metadata(&output).unwrap().mode() & 0o777, 0o700);
        for name in [
            "worker.token",
            "pair-state.json",
            "host-address.json",
            "connections.json",
        ] {
            assert_eq!(
                std::fs::metadata(output.join(name)).unwrap().mode() & 0o777,
                0o600
            );
        }
        std::fs::remove_file(output.join("worker.token")).unwrap();
        assert!(
            pair_code(config).is_err(),
            "never mint a replacement token behind an existing config"
        );
        runtime.block_on(server).unwrap();
        runtime.block_on(host.close());
    }

    #[test]
    fn pairing_writes_stay_in_the_pinned_directory_after_a_path_is_replaced() {
        let root = tempfile::tempdir().unwrap();
        let output = root.path().join("paired");
        let directory = pair_files::Directory::open(root.path(), &output, true).unwrap();
        let moved = root.path().join("moved");
        std::fs::rename(&output, &moved).unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(outside.path(), &output).unwrap();
        directory
            .write_new("worker.token", &"a".repeat(64))
            .unwrap();
        assert!(moved.join("worker.token").is_file());
        assert!(!outside.path().join("worker.token").exists());
    }

    #[test]
    fn full_ticket_checks_the_exact_device_key_before_network_or_saving_output() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let root = tempfile::tempdir().unwrap();
        let identity = generate_key(KeyConfig {
            private_dir: root.path().to_str().unwrap().into(),
            key_file: None,
        })
        .unwrap();
        let ticket = cet_net::PairTicket {
            version: 1,
            server: EndpointAddr::new(cet_net::SecretKey::generate().public()),
            invitation: cet_api::PairOffer {
                id: "invite".into(),
                secret: "a".repeat(64),
                peer_id: cet_net::SecretKey::generate().public().to_string(),
                expires_at_ms: i64::MAX,
                pod_id: None,
            },
        };
        let output = root.path().join("paired");
        assert!(
            pair_code(PairCodeConfig {
                private_dir: root.path().to_str().unwrap().into(),
                key_file: Some(identity["key_file"].as_str().unwrap().into()),
                output_dir: Some(output.to_str().unwrap().into()),
                peer_file: None,
                peer_json: Some(serde_json::to_string(&ticket).unwrap()),
                code: "ABCDEFGH".into(),
                relay: None,
                lan: false,
            })
            .is_err()
        );
        assert!(!output.exists());
    }

    #[test]
    fn definitive_pairing_denial_preserves_nonce_but_publishes_no_active_credential() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let root = tempfile::tempdir().unwrap();
        let identity = generate_key(KeyConfig {
            private_dir: root.path().to_str().unwrap().into(),
            key_file: None,
        })
        .unwrap();
        let runtime = Runtime::new().unwrap();
        let host = runtime
            .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
            .unwrap();
        let server = runtime.spawn(cet_net::serve_mesh_with_pairing(
            host.clone(),
            Arc::new(|_| false),
            Arc::new(|_, _| unreachable!()),
            Some(Arc::new(|_, _| {
                cet_api::CmdResult::err("denied", "invalid invitation")
            })),
        ));
        let peer_file = private_file(
            root.path(),
            "endpoint.json",
            &serde_json::to_string(&host.addr()).unwrap(),
        );
        let output = root.path().join("paired");
        let result = pair_code(PairCodeConfig {
            private_dir: root.path().to_str().unwrap().into(),
            key_file: Some(identity["key_file"].as_str().unwrap().into()),
            output_dir: Some(output.to_str().unwrap().into()),
            peer_file: Some(peer_file),
            peer_json: None,
            code: "ABCDEFGH".into(),
            relay: None,
            lan: false,
        })
        .unwrap();
        assert_eq!(result["error"]["code"], "denied");
        assert!(!output.join("worker.token").exists());
        assert!(!output.join("connections.json").exists());
        let record = std::fs::read_dir(output.join("attempts"))
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path()
            .join("pair-state.json");
        let text = std::fs::read_to_string(&record).unwrap();
        assert!(
            !text.contains("ABCDEFGH"),
            "plaintext short codes must not be persisted"
        );
        assert_eq!(std::fs::metadata(record).unwrap().mode() & 0o777, 0o600);
        assert!(Path::new(identity["key_file"].as_str().unwrap()).is_file());
        server.abort();
        runtime.block_on(host.close());
    }

    struct PairTestHost {
        core: Arc<cet_core::LocalRuntime>,
        runtime: Runtime,
        endpoint: Endpoint,
        server: tokio::task::JoinHandle<()>,
        config: PairCodeConfig,
        records: Arc<Mutex<Vec<(String, cet_api::CmdResult)>>>,
        lose_next: Arc<std::sync::atomic::AtomicBool>,
        _files: tempfile::TempDir,
        _host_files: tempfile::TempDir,
    }

    impl PairTestHost {
        fn new() -> Self {
            let files = tempfile::tempdir().unwrap();
            let host_files = tempfile::tempdir().unwrap();
            let core = Arc::new(cet_core::LocalRuntime::open(host_files.path(), None, 0).unwrap());
            let key = generate_key(KeyConfig {
                private_dir: files.path().to_str().unwrap().into(),
                key_file: None,
            })
            .unwrap();
            let runtime = Runtime::new().unwrap();
            let endpoint = runtime
                .block_on(cet_net::bind_mesh(cet_net::SecretKey::generate(), None))
                .unwrap();
            let records = Arc::new(Mutex::new(Vec::new()));
            let lose_next = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let server_endpoint = endpoint.clone();
            let server_core = core.clone();
            let server_records = records.clone();
            let drop_response = lose_next.clone();
            let server = runtime.spawn(async move {
                while let Some(incoming) = server_endpoint.accept().await {
                    let core = server_core.clone();
                    let records = server_records.clone();
                    let lose_next = drop_response.clone();
                    tokio::spawn(async move {
                        let connection = incoming.await.unwrap();
                        assert_eq!(connection.alpn(), cet_net::PAIR_ALPN);
                        let (mut send, mut recv) = connection.accept_bi().await.unwrap();
                        let bytes = recv.read_to_end(8192).await.unwrap();
                        let request: cet_api::PairRequest = serde_json::from_slice(&bytes).unwrap();
                        let token = request.token.clone();
                        let result =
                            core.redeem_pairing(&connection.remote_id().to_string(), request);
                        records.lock().unwrap().push((token, result.clone()));
                        if lose_next.swap(false, std::sync::atomic::Ordering::SeqCst) {
                            connection.close(1u32.into(), b"lost answer");
                        } else {
                            send.write_all(&serde_json::to_vec(&result).unwrap())
                                .await
                                .unwrap();
                            send.finish().unwrap();
                            let _ = send.stopped().await;
                        }
                    });
                }
            });
            let config = PairCodeConfig {
                private_dir: files.path().to_str().unwrap().into(),
                key_file: Some(key["key_file"].as_str().unwrap().into()),
                output_dir: None,
                peer_file: None,
                peer_json: Some(serde_json::to_string(&endpoint.addr()).unwrap()),
                code: String::new(),
                relay: None,
                lan: false,
            };
            Self {
                core,
                runtime,
                endpoint,
                server,
                config,
                records,
                lose_next,
                _files: files,
                _host_files: host_files,
            }
        }

        fn invite(&self, ttl: u64) -> String {
            use cet_api::{Command, Core};
            let secret: cet_net::SecretKey =
                std::fs::read_to_string(self.config.key_file.as_ref().unwrap())
                    .unwrap()
                    .parse()
                    .unwrap();
            let pending = self.core.dispatch(Command::CreatePairInvite {
                name: "renewal".into(),
                peer_id: secret.public().to_string(),
                pod_id: None,
                expires_s: 300,
                grant_expires_s: ttl,
            });
            assert!(pending.ok);
            let id = pending.data.unwrap()["approval_id"]
                .as_str()
                .unwrap()
                .to_owned();
            let approved = self.core.dispatch(Command::Approve { id });
            assert!(approved.ok);
            approved.data.unwrap()["short_code"]
                .as_str()
                .unwrap()
                .into()
        }

        fn output(&self) -> PathBuf {
            Path::new(&self.config.private_dir)
                .join("cet/client/pairings")
                .join(self.endpoint.id().to_string())
        }

        fn revoke(&self) {
            use cet_api::{Command, Core};
            let id = self.records.lock().unwrap()[0].1.data.as_ref().unwrap()["grant_id"]
                .as_str()
                .unwrap()
                .to_owned();
            assert!(self.core.dispatch(Command::RevokeToken { id }).ok);
        }
    }

    impl Drop for PairTestHost {
        fn drop(&mut self) {
            self.server.abort();
            self.runtime.block_on(self.endpoint.close());
        }
    }

    fn assert_new_invitation_renews(revoke: bool) {
        let host = PairTestHost::new();
        let mut config = host.config.clone();
        config.code = host.invite(if revoke { 300 } else { 1 });
        assert_eq!(pair_code(config.clone()).unwrap()["ok"], true);
        let old_token = std::fs::read_to_string(host.output().join("worker.token")).unwrap();
        if revoke {
            host.revoke();
        } else {
            std::thread::sleep(Duration::from_millis(1100));
        }
        config.code = host.invite(300);
        let result = pair_code(config.clone()).unwrap();
        assert_eq!(result["ok"], true);
        let records = host.records.lock().unwrap();
        assert_eq!(
            records.len(),
            2,
            "a new short code must actually redeem a new invitation"
        );
        assert!(
            records[0].0 != records[1].0,
            "a renewed invitation needs a new credential"
        );
        assert_ne!(
            records[0].1.data.as_ref().unwrap()["grant_id"],
            records[1].1.data.as_ref().unwrap()["grant_id"]
        );
        drop(records);
        let token = std::fs::read_to_string(host.output().join("worker.token")).unwrap();
        assert!(token != old_token);
        assert_eq!(pair_code(config).unwrap()["ok"], true);
        let records = host.records.lock().unwrap();
        assert_eq!(records.len(), 3);
        assert!(
            records[1].0 == records[2].0,
            "same-code retries retain the nonce"
        );
        assert_eq!(records[2].1.data.as_ref().unwrap()["replayed"], true);
        assert!(std::fs::read_to_string(host.output().join("worker.token")).unwrap() == token);
    }

    #[test]
    fn i4_new_code_renews_a_revoked_grant_and_same_code_remains_idempotent() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        assert_new_invitation_renews(true);
    }

    #[test]
    fn i4_new_code_renews_an_expired_grant() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        assert_new_invitation_renews(false);
    }

    #[test]
    fn i4_completed_but_revoked_code_never_reports_cached_success() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let host = PairTestHost::new();
        let mut config = host.config.clone();
        config.code = host.invite(300);
        assert_eq!(pair_code(config.clone()).unwrap()["ok"], true);
        host.revoke();
        assert_eq!(pair_code(config).unwrap()["ok"], false);
    }

    #[test]
    fn i4_lost_renewal_keeps_old_config_and_retries_the_same_new_nonce() {
        let _serial = TEST_CLIENTS.lock().unwrap();
        let host = PairTestHost::new();
        let mut config = host.config.clone();
        config.code = host.invite(300);
        assert_eq!(pair_code(config.clone()).unwrap()["ok"], true);
        let old_token = std::fs::read_to_string(host.output().join("worker.token")).unwrap();
        let old_config = std::fs::read_to_string(host.output().join("connections.json")).unwrap();
        config.code = host.invite(300);
        host.lose_next
            .store(true, std::sync::atomic::Ordering::SeqCst);
        assert!(
            pair_code(config.clone()).is_err(),
            "renewal must reach QUIC, not return the old config"
        );
        assert!(std::fs::read_to_string(host.output().join("worker.token")).unwrap() == old_token);
        assert_eq!(
            std::fs::read_to_string(host.output().join("connections.json")).unwrap(),
            old_config
        );
        assert_eq!(pair_code(config).unwrap()["ok"], true);
        let records = host.records.lock().unwrap();
        assert_eq!(records.len(), 3);
        assert!(records[0].0 != records[1].0);
        assert!(records[1].0 == records[2].0);
        assert_eq!(records[2].1.data.as_ref().unwrap()["replayed"], true);
    }

    #[test]
    fn i4_v1_consumed_code_migrates_with_the_existing_grant_then_allows_renewal() {
        use cet_api::{Core, PairRequest};
        let _serial = TEST_CLIENTS.lock().unwrap();
        let host = PairTestHost::new();
        let mut config = host.config.clone();
        config.code = host.invite(300);
        let secret: cet_net::SecretKey = std::fs::read_to_string(config.key_file.as_ref().unwrap())
            .unwrap()
            .parse()
            .unwrap();
        let peer = secret.public().to_string();
        let legacy = random_hex();
        let old = host.core.redeem_pairing(
            &peer,
            PairRequest {
                invitation_id: String::new(),
                secret: String::new(),
                token: legacy.clone(),
                short_code: Some(config.code.clone()),
            },
        );
        assert!(old.ok);
        let directory =
            pair_files::Directory::open(Path::new(&config.private_dir), &host.output(), true)
                .unwrap();
        directory.write_new("worker.token", &legacy).unwrap();
        directory
            .write_new(
                "pair-state.json",
                &json!({
                    "version": 1, "mode": "code", "server_id": host.endpoint.id(), "peer_id": peer,
                })
                .to_string(),
            )
            .unwrap();
        directory
            .write_new(
                "host-address.json",
                &serde_json::to_string(&host.endpoint.addr()).unwrap(),
            )
            .unwrap();
        directory.write_new("connections.json", &json!({
            "version": 1, "connections": [{
                "transport": "quic", "peer_file": directory.path.join("host-address.json"),
                "mesh_key": config.key_file, "token_file": directory.path.join("worker.token"),
            }],
        }).to_string()).unwrap();
        assert_eq!(pair_code(config.clone()).unwrap()["ok"], true);
        let records = host.records.lock().unwrap();
        assert_eq!(
            records.len(),
            2,
            "legacy recovery first rules out a fresh invitation"
        );
        assert!(!records[0].1.ok);
        assert!(records[1].1.ok && records[1].0 == legacy);
        assert_eq!(
            records[1].1.data.as_ref().unwrap()["grant_id"],
            old.data.as_ref().unwrap()["grant_id"]
        );
        drop(records);
        let metadata: Value =
            serde_json::from_str(&directory.read("pair-state.json", 4096).unwrap().unwrap())
                .unwrap();
        assert_eq!(metadata["version"], 2);
        assert_eq!(
            metadata["grant"]["grant_id"],
            old.data.as_ref().unwrap()["grant_id"]
        );
        assert_eq!(metadata["active_code_tag"].as_str().unwrap().len(), 128);
        assert!(directory.read("worker.token", 128).unwrap().unwrap() == legacy);
        config.code = host.invite(300);
        assert_eq!(pair_code(config).unwrap()["ok"], true);
        assert!(directory.read("worker.token", 128).unwrap().unwrap() != legacy);
        assert_eq!(
            host.core.query(cet_api::Query::Pairings).data.unwrap()["invitations"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
    }
}
