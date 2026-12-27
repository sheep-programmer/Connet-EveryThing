//! C ABI：把核心以「JSON 进、JSON 出」的方式暴露给任何能调用 C 函数的宿主。
//!
//! 选择 JSON + C ABI（而不是代码生成的桥）的原因：
//! - 五个平台（Windows / macOS / Linux / Android / iOS）都能用同一套导出函数，`dart:ffi` 直接加载；
//! - 协议由 `cet-api` 的 serde 类型定义，前后端可以独立演进和测试；
//! - 以后想换成 flutter_rust_bridge，只需要在 Dart 侧换一个 `CetCore` 实现。
//!
//! 约定：
//! - 所有返回 `*mut c_char` 的函数，调用方必须用 [`cet_string_free`] 释放；
//! - 所有函数都不会 panic 出去（`catch_unwind` 兜底），出错时返回 `{"ok":false,"error":{...}}`；
//! - 句柄由 [`cet_core_new`] 创建，由 [`cet_core_free`] 销毁，销毁后不得再使用；
//! - 句柄内部有锁，可以从多个线程调用，但同一个句柄上的 `poll` 只应有一个消费者。

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

use cet_api::{ABI_VERSION, CmdResult, Command, Core, Query};
use cet_core::{Config, Engine};

#[cfg(target_os = "android")]
mod android;
#[cfg(any(target_os = "android", target_os = "ios"))]
mod android_client;
#[cfg(target_os = "android")]
mod android_remote;
#[cfg(any(target_os = "android", target_os = "macos"))]
mod mesh_host;
#[cfg(any(target_os = "android", target_os = "macos", test))]
mod shared_runtime;
mod workspace_scope;

/// 不透明句柄。
///
/// 里面是**真实运行时**（`LocalRuntime`）还是演示引擎，由 `cet_core_new` 的
/// 配置决定。两者都实现 `Core`，所以导出函数只认 trait，不需要分叉。
pub struct CoreHandle {
    engine: HandleEngine,
}

enum HandleEngine {
    Normal(Engine),
    #[cfg(any(target_os = "android", target_os = "macos", test))]
    Shared(std::sync::Arc<cet_core::LocalRuntime>),
}
impl HandleEngine {
    fn open(config: Config) -> anyhow::Result<Self> {
        #[cfg(any(target_os = "android", target_os = "macos", test))]
        if matches!(config.mode, cet_core::Mode::Local) {
            return Ok(Self::Shared(shared_runtime::open(
                config
                    .data_dir
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("local mode requires a dedicated data_dir"))?,
                config.pod_root.as_deref(),
                config.tick_ms,
            )?));
        }
        Engine::open(config).map(Self::Normal)
    }
    fn tick(&self) {
        match self {
            Self::Normal(engine) => engine.tick(),
            #[cfg(any(target_os = "android", target_os = "macos", test))]
            Self::Shared(runtime) => runtime.tick(),
        }
    }
}
impl std::ops::Deref for HandleEngine {
    type Target = dyn Core;
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Normal(engine) => engine,
            #[cfg(any(target_os = "android", target_os = "macos", test))]
            Self::Shared(runtime) => runtime.as_ref(),
        }
    }
}
fn to_c(s: String) -> *mut c_char {
    // JSON 里不会出现 NUL；万一出现，替换掉而不是返回空指针
    let cleaned = if s.contains('\0') {
        s.replace('\0', "")
    } else {
        s
    };
    CString::new(cleaned)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

fn error_json(code: &str, message: &str) -> String {
    serde_json::to_string(&CmdResult::err(code, message)).unwrap_or_else(|_| {
        r#"{"ok":false,"error":{"code":"internal","message":"序列化失败"}}"#.to_string()
    })
}

/// 把 C 字符串读成 `&str`；空指针或非 UTF-8 返回 `None`。
///
/// # Safety
/// `p` 必须是空指针或指向以 NUL 结尾的有效内存。
unsafe fn read_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok()
}

fn guarded(f: impl FnOnce() -> String) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(s) => to_c(s),
        Err(_) => to_c(error_json("internal", "核心内部错误（panic）")),
    }
}

/// Start the in-process macOS QUIC host. UI and host must use the same data_dir.
/// Returned JSON is at most 64 KiB and must be released with cet_string_free.
///
/// # Safety
/// config_json must be null or readable through its NUL (at most 65537 bytes read).
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_host_start(config_json: *const c_char) -> *mut c_char {
    guarded(|| {
        if config_json.is_null() {
            return mesh_host::invalid_config_json("host config is null");
        }
        let mut length = 0;
        while length <= mesh_host::MAX_HOST_JSON && unsafe { *config_json.add(length) } != 0 {
            length += 1;
        }
        if length > mesh_host::MAX_HOST_JSON {
            return mesh_host::invalid_config_json("host config is too large");
        }
        let bytes = unsafe { std::slice::from_raw_parts(config_json.cast::<u8>(), length) };
        match std::str::from_utf8(bytes) {
            Ok(text) => mesh_host::start_json(text),
            Err(_) => mesh_host::invalid_config_json("host config is not UTF-8"),
        }
    })
}

/// Read bounded host status JSON. Does not start a host.
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub extern "C" fn cet_host_status() -> *mut c_char {
    guarded(mesh_host::status_json)
}

/// Close the QUIC endpoint and retire remote sessions; keep the UI runtime alive.
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub extern "C" fn cet_host_stop() -> *mut c_char {
    guarded(mesh_host::stop_json)
}

/// End peer-owned sessions and pending approvals while keeping the host running.
/// Local owner C ABI only; returned bounded JSON uses cet_string_free.
#[cfg(target_os = "macos")]
#[unsafe(no_mangle)]
pub extern "C" fn cet_host_end_sessions() -> *mut c_char {
    guarded(mesh_host::end_sessions_json)
}

/// ABI 版本。Dart 端加载后第一件事就是比较它。
#[unsafe(no_mangle)]
pub extern "C" fn cet_abi_version() -> u32 {
    ABI_VERSION
}

/// 创建核心。`config_json` 可以为空指针，表示使用默认配置：
/// 本机模式必须提供 `data_dir`；演示须显式传 `mode: demo`。返回空指针表示失败。
///
/// # Safety
/// `config_json` 必须是空指针或指向以 NUL 结尾的有效内存。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_new(config_json: *const c_char) -> *mut CoreHandle {
    set_last_error(None);
    let result = catch_unwind(AssertUnwindSafe(|| {
        let config = match unsafe { read_str(config_json) } {
            Some(s) if !s.trim().is_empty() => match serde_json::from_str::<Config>(s) {
                Ok(config) => config,
                Err(error) => {
                    set_last_error(Some(format!("配置无效：{error}")));
                    return None;
                }
            },
            _ => Config::default(),
        };
        match HandleEngine::open(config) {
            Ok(engine) => Some(Box::into_raw(Box::new(CoreHandle { engine }))),
            Err(error) => {
                // Without this the caller only learns "null", which is useless on a
                // phone where the cause is usually a permission or a path.
                set_last_error(Some(format!("{error:#}")));
                None
            }
        }
    }));
    match result {
        Ok(Some(handle)) => handle,
        Ok(None) => std::ptr::null_mut(),
        Err(_) => {
            set_last_error(Some("核心初始化时发生内部错误（panic）".into()));
            std::ptr::null_mut()
        }
    }
}

thread_local! {
    // Per thread: the failing call and the read that follows it happen on the same
    // thread, and concurrent cores in other threads must not clobber each other.
    static LAST_ERROR: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

fn set_last_error(message: Option<String>) {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = message);
}

/// Why the most recent [`cet_core_new`] failed, as a NUL-terminated string to be
/// released with [`cet_string_free`]; null if it did not fail. Per calling thread,
/// so read it right after the failing call.
#[unsafe(no_mangle)]
pub extern "C" fn cet_last_error() -> *mut c_char {
    match LAST_ERROR.with(|slot| slot.borrow().clone()) {
        Some(message) => to_c(message),
        None => std::ptr::null_mut(),
    }
}

/// 销毁核心并停止后台线程。
///
/// # Safety
/// `handle` 必须来自 [`cet_core_new`]，且只能释放一次。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_free(handle: *mut CoreHandle) {
    if !handle.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| drop(unsafe { Box::from_raw(handle) })));
    }
}

macro_rules! with_handle {
    ($handle:expr, $h:ident, $body:expr) => {{
        if $handle.is_null() {
            return to_c(error_json("invalid_argument", "句柄为空"));
        }
        let $h = unsafe { &*$handle };
        guarded(|| $body)
    }};
}

/// 核心信息（`CoreInfo` 的 JSON）。
///
/// # Safety
/// `handle` 必须有效。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_info(handle: *const CoreHandle) -> *mut c_char {
    with_handle!(
        handle,
        h,
        serde_json::to_string(&h.engine.info()).unwrap_or_default()
    )
}

/// 当前完整状态（`Snapshot` 的 JSON）。
///
/// # Safety
/// `handle` 必须有效。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_snapshot(handle: *const CoreHandle) -> *mut c_char {
    with_handle!(
        handle,
        h,
        serde_json::to_string(&h.engine.snapshot()).unwrap_or_default()
    )
}

/// 执行一条命令（`Command` 的 JSON），返回 `CmdResult` 的 JSON。
///
/// # Safety
/// `handle` 必须有效；`command_json` 必须是以 NUL 结尾的有效字符串。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_dispatch(
    handle: *const CoreHandle,
    command_json: *const c_char,
) -> *mut c_char {
    with_handle!(handle, h, {
        match unsafe { read_str(command_json) } {
            None => error_json("invalid_argument", "命令不是有效的 UTF-8 字符串"),
            Some(s) => match serde_json::from_str::<Command>(s) {
                Err(e) => error_json("invalid_argument", &format!("无法解析命令：{e}")),
                Ok(cmd) => serde_json::to_string(&h.engine.dispatch(cmd)).unwrap_or_default(),
            },
        }
    })
}

/// Additive v1 export: typed backend queries (files, telemetry, audit and job output).
///
/// # Safety
/// `handle` must be valid; `query_json` must point to a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_query(
    handle: *const CoreHandle,
    query_json: *const c_char,
) -> *mut c_char {
    with_handle!(handle, h, {
        match unsafe { read_str(query_json) } {
            Some(s) => match serde_json::from_str::<Query>(s) {
                Ok(query) => serde_json::to_string(&h.engine.query(query)).unwrap_or_default(),
                Err(_) => error_json("invalid_argument", "invalid query"),
            },
            None => error_json("invalid_argument", "invalid query string"),
        }
    })
}

/// 取走累积的事件（`CoreEvent` 的 JSON 数组，可能为空数组 `[]`）。非阻塞。
///
/// # Safety
/// `handle` 必须有效。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_poll(handle: *const CoreHandle) -> *mut c_char {
    with_handle!(
        handle,
        h,
        serde_json::to_string(&h.engine.poll_events()).unwrap_or_else(|_| "[]".into())
    )
}

/// 手动推进一次指标。仅在 `tick_ms = 0`（不启动后台线程）时有意义，主要给测试用。
///
/// # Safety
/// `handle` 必须有效。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_core_tick(handle: *const CoreHandle) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        let _ = catch_unwind(AssertUnwindSafe(|| h.engine.tick()));
    }
}

/// 释放本库返回的字符串。
///
/// # Safety
/// `s` 必须来自本库的返回值，且只能释放一次；空指针被忽略。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    fn take(p: *mut c_char) -> String {
        assert!(!p.is_null());
        let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_string();
        unsafe { cet_string_free(p) };
        s
    }

    #[test]
    fn a_failed_start_says_why_and_a_good_start_clears_it() {
        let bad = CString::new(r#"{"mode":"local"}"#).unwrap();
        let handle = unsafe { cet_core_new(bad.as_ptr()) };
        assert!(
            handle.is_null(),
            "local mode without data_dir must not start"
        );
        let reason = take(cet_last_error());
        assert!(!reason.is_empty(), "the failure needs a reason");

        let garbage = CString::new("{not json").unwrap();
        assert!(unsafe { cet_core_new(garbage.as_ptr()) }.is_null());
        assert!(take(cet_last_error()).contains("配置无效"));

        // A later success must not leave a stale error behind.
        let demo = CString::new(r#"{"mode":"demo","tick_ms":0}"#).unwrap();
        let ok = unsafe { cet_core_new(demo.as_ptr()) };
        assert!(!ok.is_null());
        assert!(cet_last_error().is_null());
        unsafe { cet_core_free(ok) };
    }

    fn manual_core() -> *mut CoreHandle {
        let cfg = CString::new(r#"{"mode":"demo","tick_ms":0,"seed":1}"#).unwrap();
        let h = unsafe { cet_core_new(cfg.as_ptr()) };
        assert!(!h.is_null());
        h
    }

    #[test]
    fn real_runtime_requires_config_and_serves_queries() {
        assert!(unsafe { cet_core_new(std::ptr::null()) }.is_null());
        let root = tempfile::tempdir().unwrap();
        let config = CString::new(
            serde_json::json!({"mode":"local","data_dir":root.path(),"tick_ms":0}).to_string(),
        )
        .unwrap();
        let h = unsafe { cet_core_new(config.as_ptr()) };
        assert!(!h.is_null());
        let query = CString::new(r#"{"type":"info"}"#).unwrap();
        let result: serde_json::Value =
            serde_json::from_str(&take(unsafe { cet_core_query(h, query.as_ptr()) })).unwrap();
        assert_eq!(result["ok"], true);
        // 屏幕采集是否可用由运行时的平台探测决定，这里只校验能力字段存在且为布尔值。
        assert!(
            result["data"]["core"]["capabilities"]["screen_capture"].is_boolean(),
            "capabilities.screen_capture 应为布尔值"
        );
        unsafe { cet_core_free(h) };
    }

    #[test]
    fn abi_version_matches_api() {
        assert_eq!(cet_abi_version(), ABI_VERSION);
    }

    #[test]
    fn info_snapshot_dispatch_poll_round_trip() {
        let h = manual_core();
        unsafe {
            let info: serde_json::Value = serde_json::from_str(&take(cet_core_info(h))).unwrap();
            assert_eq!(info["backend"], "rust");
            assert_eq!(info["abi_version"], ABI_VERSION);

            let snap: serde_json::Value =
                serde_json::from_str(&take(cet_core_snapshot(h))).unwrap();
            assert_eq!(snap["nodes"].as_array().unwrap().len(), 6);

            cet_core_tick(h);
            let evs: serde_json::Value = serde_json::from_str(&take(cet_core_poll(h))).unwrap();
            assert_eq!(evs[0]["type"], "metrics");

            let cmd = CString::new(r#"{"type":"approve","id":"req-77c1"}"#).unwrap();
            let r: serde_json::Value =
                serde_json::from_str(&take(cet_core_dispatch(h, cmd.as_ptr()))).unwrap();
            assert_eq!(r["ok"], true);
            let evs: serde_json::Value = serde_json::from_str(&take(cet_core_poll(h))).unwrap();
            assert_eq!(evs[0]["type"], "snapshot");

            cet_core_free(h);
        }
    }

    #[test]
    fn bad_input_returns_errors_instead_of_crashing() {
        let h = manual_core();
        unsafe {
            let junk = CString::new("not json").unwrap();
            let r: serde_json::Value =
                serde_json::from_str(&take(cet_core_dispatch(h, junk.as_ptr()))).unwrap();
            assert_eq!(r["ok"], false);
            assert_eq!(r["error"]["code"], "invalid_argument");

            let unknown = CString::new(r#"{"type":"format_disk"}"#).unwrap();
            let r: serde_json::Value =
                serde_json::from_str(&take(cet_core_dispatch(h, unknown.as_ptr()))).unwrap();
            assert_eq!(r["ok"], false);

            let r: serde_json::Value =
                serde_json::from_str(&take(cet_core_dispatch(h, std::ptr::null()))).unwrap();
            assert_eq!(r["ok"], false);

            let r: serde_json::Value =
                serde_json::from_str(&take(cet_core_snapshot(std::ptr::null()))).unwrap();
            assert_eq!(r["ok"], false);

            cet_core_free(h);
            cet_core_free(std::ptr::null_mut());
            cet_string_free(std::ptr::null_mut());
        }
    }

    #[test]
    fn invalid_config_yields_null_handle() {
        let cfg = CString::new("{broken").unwrap();
        assert!(unsafe { cet_core_new(cfg.as_ptr()) }.is_null());
    }

    #[test]
    fn default_config_starts_background_thread_and_frees_cleanly() {
        let config = CString::new(r#"{"mode":"demo"}"#).unwrap();
        let h = unsafe { cet_core_new(config.as_ptr()) };
        assert!(!h.is_null());
        std::thread::sleep(std::time::Duration::from_millis(50));
        unsafe { cet_core_free(h) };
    }
}
