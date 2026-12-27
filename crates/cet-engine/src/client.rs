//! 提供者客户端与监督者（docs/18 §6.3、§8.4）。
//!
//! [`ProviderSupervisor`] 负责按需拉起提供者进程：给它一个私有套接字目录，
//! 轮询到能握手为止；`Drop` 时杀掉进程并删除套接字。启动不依赖解析它的
//! stdout——就绪与否只看握手是否成功，这样提供者的任何日志都不会影响
//! 运行时。
//!
//! [`ProviderClient`] 在连接建立时做协议握手；版本不一致直接拒绝，而不是
//! 带着未知协议继续发请求。

use std::time::{Duration, Instant};

use crate::{
    Batch, EngineError, ProviderRequest, ProviderResponse, Result, StageSpec, call,
    host::{decode_activations, encode_batch},
};

/// 进程外提供者的 ABI 标识。由 `ProviderEngine` 接管阶段的运行时用它做
/// 版本握手（docs/18 §6.4）；协议本身另有 [`crate::PROVIDER_PROTOCOL`]。
pub const PROVIDER_ENGINE_ABI: &str = "cet-provider-abi1";

/// 等待提供者就绪的默认上限。提供者要在 10 秒内绑定套接字，否则视为启动失败。
pub const READY_TIMEOUT: Duration = Duration::from_secs(10);
/// 轮询间隔。
const READY_POLL: Duration = Duration::from_millis(25);

/// 已握手的一条提供者连接。
pub struct ProviderClient {
    stream: std::os::unix::net::UnixStream,
    protocol: u32,
}

impl ProviderClient {
    /// 连接到 `path` 并握手。协议版本不一致时返回可读错误。
    pub fn connect(path: impl AsRef<std::path::Path>) -> Result<Self> {
        let mut stream = crate::connect(path)?;
        let (response, _) = call(&mut stream, &ProviderRequest::Hello, &[])?;
        match response {
            ProviderResponse::Hello { protocol } if protocol == crate::PROVIDER_PROTOCOL => {
                Ok(Self { stream, protocol })
            }
            ProviderResponse::Hello { protocol } => Err(EngineError::invalid(format!(
                "提供者协议版本不兼容：对方 {protocol}，本机 {}",
                crate::PROVIDER_PROTOCOL
            ))),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!(
                "握手返回了意外的响应：{other:?}"
            ))),
        }
    }

    pub fn protocol(&self) -> u32 {
        self.protocol
    }

    /// 能力自述。
    pub fn probe(&mut self) -> Result<crate::EngineCaps> {
        let (response, _) = call(&mut self.stream, &ProviderRequest::Probe, &[])?;
        match response {
            ProviderResponse::Caps {
                architectures,
                quantizations,
                accelerated,
                max_batch_sequences,
                max_batch_tokens,
            } => Ok(crate::EngineCaps {
                architectures,
                quantizations: quantizations
                    .iter()
                    .filter_map(|name| match name.as_str() {
                        "f32" => Some(cet_model::Quantization::F32),
                        "q8" => Some(cet_model::Quantization::Q8),
                        "q4" => Some(cet_model::Quantization::Q4),
                        _ => None,
                    })
                    .collect(),
                accelerated,
                max_batch_sequences: max_batch_sequences as usize,
                max_batch_tokens: max_batch_tokens as usize,
            }),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!(
                "probe 返回了意外的响应：{other:?}"
            ))),
        }
    }

    /// 加载一段层；返回提供者报告的权重字节数。
    pub fn load(&mut self, stage_id: u64, spec: &StageSpec) -> Result<u64> {
        let request = ProviderRequest::Load {
            stage_id,
            model_id: spec.model_id.clone(),
            config: spec.config.clone(),
            layer_lo: spec.layer_lo,
            layer_hi: spec.layer_hi,
            holds_embed: spec.holds_embed,
            holds_head: spec.holds_head,
            max_context: spec.max_context,
        };
        let (response, _) = call(&mut self.stream, &request, &[])?;
        match response {
            ProviderResponse::Loaded { loaded_bytes } => Ok(loaded_bytes),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!(
                "load 返回了意外的响应：{other:?}"
            ))),
        }
    }

    /// 一次前向；返回每个序列的 (id, 激活)。
    pub fn forward(&mut self, stage_id: u64, batch: &Batch) -> Result<Vec<(u64, Vec<f32>)>> {
        let (wire, blob) = encode_batch(batch)?;
        let (response, out) = call(
            &mut self.stream,
            &ProviderRequest::Forward {
                stage_id,
                batch: wire,
            },
            &blob,
        )?;
        match response {
            ProviderResponse::Activations { shapes } => decode_activations(&shapes, &out),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!(
                "forward 返回了意外的响应：{other:?}"
            ))),
        }
    }

    pub fn release_kv(&mut self, stage_id: u64, sequence: u64) -> Result<()> {
        self.expect_done(ProviderRequest::ReleaseKv { stage_id, sequence }, &[])
    }

    /// 先查长度再导出；长度不符会被提供者拒绝，不会截断。
    pub fn export_kv(&mut self, stage_id: u64, sequence: u64) -> Result<Vec<u8>> {
        let len_bytes = self.kv_len(stage_id, sequence)?;
        self.export_kv_sized(stage_id, sequence, len_bytes)
    }

    pub fn kv_len(&mut self, stage_id: u64, sequence: u64) -> Result<u64> {
        let (response, _) = call(
            &mut self.stream,
            &ProviderRequest::KvLen { stage_id, sequence },
            &[],
        )?;
        match response {
            ProviderResponse::KvLen { len_bytes } => Ok(len_bytes),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!(
                "kv_len 返回了意外的响应：{other:?}"
            ))),
        }
    }

    /// 导出已声明的长度；主要给「长度由上一次查询得到」的路径用。
    pub fn export_kv_sized(
        &mut self,
        stage_id: u64,
        sequence: u64,
        len_bytes: u64,
    ) -> Result<Vec<u8>> {
        let (response, blob) = call(
            &mut self.stream,
            &ProviderRequest::ExportKv {
                stage_id,
                sequence,
                len_bytes,
            },
            &[],
        )?;
        match response {
            ProviderResponse::Kv { len_bytes } if blob.len() as u64 == len_bytes => Ok(blob),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!(
                "export_kv 返回了意外的响应：{other:?}"
            ))),
        }
    }

    pub fn import_kv(&mut self, stage_id: u64, sequence: u64, bytes: &[u8]) -> Result<()> {
        let request = ProviderRequest::ImportKv {
            stage_id,
            sequence,
            len_bytes: bytes.len() as u64,
        };
        self.expect_done(request, bytes)
    }

    pub fn unload(&mut self, stage_id: u64) -> Result<()> {
        self.expect_done(ProviderRequest::Unload { stage_id }, &[])
    }

    fn expect_done(&mut self, request: ProviderRequest, blob: &[u8]) -> Result<()> {
        let (response, _) = call(&mut self.stream, &request, blob)?;
        match response {
            ProviderResponse::Done => Ok(()),
            ProviderResponse::Error { message } => Err(EngineError::invalid(message)),
            other => Err(EngineError::invalid(format!("意外的响应：{other:?}"))),
        }
    }
}

/// 拉起并回收提供者进程。
pub struct ProviderSupervisor {
    child: std::process::Child,
    socket: std::path::PathBuf,
    _dir: tempfile::TempDir,
    binary: std::path::PathBuf,
    /// macOS 的 Seatbelt 监督必须与子进程同生共死。
    #[cfg(target_os = "macos")]
    guard: Option<cet_sandbox::EngineGuard>,
}

impl ProviderSupervisor {
    /// 用给定二进制与模型库启动一个提供者；套接字放在临时私有目录里。
    pub fn spawn(
        binary: impl AsRef<std::path::Path>,
        store: impl AsRef<std::path::Path>,
    ) -> Result<Self> {
        let binary = binary.as_ref().to_path_buf();
        let dir = tempfile::Builder::new()
            .prefix("cet-engine-")
            .tempdir()
            .map_err(|error| EngineError::invalid(format!("无法创建提供者目录：{error}")))?;
        let socket = dir.path().join("provider.sock");
        let child = std::process::Command::new(&binary)
            .arg("--store")
            .arg(store.as_ref())
            .arg("--socket")
            .arg(&socket)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map_err(|error| EngineError::invalid(format!("启动提供者失败：{error}")))?;
        Ok(Self {
            child,
            socket,
            _dir: dir,
            binary,
            #[cfg(target_os = "macos")]
            guard: None,
        })
    }

    /// 在 `T2-Engine` 沙箱里启动提供者：Linux 用 bubblewrap，macOS 用
    /// Seatbelt 辅助进程。两边都只在沙箱配置通过校验后才启动；配置不合法
    /// 时返回错误，**不会退回到无沙箱启动**。
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub fn spawn_sandboxed(
        binary: impl AsRef<std::path::Path>,
        store: impl AsRef<std::path::Path>,
        gpu: bool,
    ) -> Result<Self> {
        use std::os::unix::fs::PermissionsExt;
        let binary = binary.as_ref().to_path_buf();
        let store = store.as_ref().to_path_buf();
        let dir = tempfile::Builder::new()
            .prefix("cet-engine-")
            .tempdir()
            .map_err(|error| EngineError::invalid(format!("无法创建提供者目录：{error}")))?;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|error| EngineError::invalid(format!("无法收紧目录权限：{error}")))?;
        let work = dir.path().to_path_buf();
        let socket = work.join("provider.sock");
        let spec = cet_sandbox::EngineSandboxSpec {
            provider: binary.clone(),
            store: store.clone(),
            work,
            socket: socket.clone(),
            gpu,
        };
        // Linux：工作目录挂在固定路径，提供者监听沙箱内路径，宿主连接真实文件。
        // macOS：Seatbelt 按真实路径放行，提供者直接监听真实路径。
        #[cfg(target_os = "linux")]
        let provider_socket = spec
            .sandbox_socket()
            .map_err(|error| EngineError::invalid(format!("沙箱套接字路径无效：{error:#}")))?;
        #[cfg(target_os = "linux")]
        let mut command = {
            let mut command = cet_sandbox::bwrap_command(&spec)
                .map_err(|error| EngineError::invalid(format!("沙箱配置无效：{error:#}")))?;
            command
                .arg("--store")
                .arg(cet_sandbox::STORE_MOUNT)
                .arg("--socket")
                .arg(&provider_socket);
            command
        };
        #[cfg(target_os = "macos")]
        let (mut command, mut guard, resolved) = {
            let (command, guard, resolved) = cet_sandbox::macos_command(&spec)
                .map_err(|error| EngineError::invalid(format!("沙箱配置无效：{error:#}")))?;
            (command, guard, resolved)
        };
        // stdout 吞掉（就绪由握手判定）；stderr 保留——启动失败的中文原因
        // 要能被上层/运维看到。
        #[cfg(target_os = "macos")]
        {
            // SBPL 按真实路径判定：参数必须用 canonical 形式，与策略一致。
            command
                .arg("--store")
                .arg(&resolved.store)
                .arg("--socket")
                .arg(&resolved.socket);
        }
        command
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::inherit());
        let child = command
            .spawn()
            .map_err(|error| EngineError::invalid(format!("启动沙箱提供者失败：{error}")))?;
        #[cfg(target_os = "macos")]
        guard
            .payload_pid()
            .map_err(|error| EngineError::invalid(format!("沙箱监督失败：{error:#}")))?;
        Ok(Self {
            child,
            socket,
            _dir: dir,
            binary,
            #[cfg(target_os = "macos")]
            guard: Some(guard),
        })
    }

    /// 等到能握手为止。超时或进程提前退出都给出可读原因。
    pub fn connect(&mut self) -> Result<ProviderClient> {
        let deadline = Instant::now() + READY_TIMEOUT;
        loop {
            if let Some(status) = self
                .child
                .try_wait()
                .map_err(|error| EngineError::invalid(format!("无法查询提供者状态：{error}")))?
            {
                return Err(EngineError::invalid(format!(
                    "提供者在就绪前退出（{status}）：{}",
                    self.binary.display()
                )));
            }
            let last = match ProviderClient::connect(&self.socket) {
                Ok(client) => return Ok(client),
                Err(error) => error.to_string(),
            };
            if Instant::now() >= deadline {
                return Err(EngineError::invalid(format!(
                    "等待提供者就绪超时（{} 秒）：{last}",
                    READY_TIMEOUT.as_secs()
                )));
            }
            std::thread::sleep(READY_POLL);
        }
    }

    pub fn socket(&self) -> &std::path::Path {
        &self.socket
    }

    /// 显式停止；`Drop` 也会做同样的事。
    pub fn stop(mut self) -> Result<()> {
        self.stop_inner()
    }

    fn stop_inner(&mut self) -> Result<()> {
        let running = self
            .child
            .try_wait()
            .map_err(|error| EngineError::invalid(format!("无法查询提供者状态：{error}")))?
            .is_none();
        if !running {
            return Ok(());
        }
        #[cfg(target_os = "macos")]
        if let Some(mut guard) = self.guard.take() {
            // 由监督代为终止并回收；失败时再退回直接 kill。
            if guard.stop_and_wait(&mut self.child).is_ok() {
                return Ok(());
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        Ok(())
    }
}

impl Drop for ProviderSupervisor {
    fn drop(&mut self) {
        let _ = self.stop_inner();
    }
}

/// 把一条提供者连接包装成 `Engine`：阶段运行时和一致性检查都用同一套
/// 接口，不需要为「本地/远端」分叉。
///
/// 句柄里只有远端槽位号与权重字节数；权重始终留在提供者进程里。
/// `Engine` 的方法只有 `&self`，所以连接放在 `Mutex` 后面；同一段上的
/// 调用本就串行（阶段 worker 是单线程），锁不会成为瓶颈。
pub struct ProviderEngine {
    client: std::sync::Mutex<ProviderClient>,
    caps: crate::EngineCaps,
    next_slot: std::sync::atomic::AtomicU64,
}

impl ProviderEngine {
    pub fn new(mut client: ProviderClient) -> Result<Self> {
        let caps = client.probe()?;
        Ok(Self {
            client: std::sync::Mutex::new(client),
            caps,
            next_slot: std::sync::atomic::AtomicU64::new(1),
        })
    }

    fn with_client<T>(
        &self,
        operation: impl FnOnce(&mut ProviderClient) -> Result<T>,
    ) -> Result<T> {
        let mut guard = self
            .client
            .lock()
            .map_err(|_| EngineError::invalid("提供者连接已损坏（锁被污染）"))?;
        operation(&mut guard)
    }
}

impl crate::Engine for ProviderEngine {
    fn probe(&self) -> crate::EngineCaps {
        self.caps.clone()
    }

    fn load(
        &self,
        _store: &cet_model::ModelStore,
        spec: crate::StageSpec,
    ) -> Result<crate::StageHandle> {
        // 提供者读自己那份库，宿主的 store 参数在这里不参与传输。
        let slot = self
            .next_slot
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let loaded_bytes = self.with_client(|client| client.load(slot, &spec))?;
        Ok(crate::StageHandle::remote(spec, slot, loaded_bytes))
    }

    fn forward(
        &self,
        handle: &mut crate::StageHandle,
        batch: crate::Batch,
    ) -> Result<crate::Activations> {
        let slot = handle.remote_slot()?;
        let outputs = self.with_client(|client| client.forward(slot, &batch))?;
        let mut sequences = Vec::with_capacity(outputs.len());
        for (sequence, (id, values)) in batch.sequences.iter().zip(outputs) {
            if sequence.id != id {
                return Err(EngineError::invalid("提供者返回的序列 id 与请求不符"));
            }
            sequences.push(crate::SequenceActivations {
                id,
                start_position: sequence.start_position,
                values,
            });
        }
        Ok(crate::Activations { sequences })
    }

    fn release_kv(&self, handle: &mut crate::StageHandle, sequence: u64) {
        // 尽力而为：与本地后端一致，失败不改变调用方状态。
        if let Ok(slot) = handle.remote_slot() {
            let _ = self.with_client(|client| client.release_kv(slot, sequence));
        }
    }

    fn export_kv(&self, handle: &crate::StageHandle, sequence: u64) -> Result<Vec<u8>> {
        let slot = handle.remote_slot()?;
        self.with_client(|client| client.export_kv(slot, sequence))
    }

    fn import_kv(
        &self,
        handle: &mut crate::StageHandle,
        sequence: u64,
        bytes: &[u8],
    ) -> Result<()> {
        let slot = handle.remote_slot()?;
        self.with_client(|client| client.import_kv(slot, sequence, bytes))
    }

    fn kv_exported_len(&self, handle: &crate::StageHandle, sequence: u64) -> Result<u64> {
        let slot = handle.remote_slot()?;
        self.with_client(|client| client.kv_len(slot, sequence))
    }

    fn export_kv_layer(
        &self,
        _handle: &crate::StageHandle,
        _sequence: u64,
        _layer: u32,
        _out: &mut Vec<u8>,
    ) -> Result<()> {
        // 逐层导出是 KV 外存的本地优化；协议暂不支持，明确拒绝而不是假装成功。
        Err(EngineError::invalid(
            "进程外后端暂不支持逐层导出 KV；请使用整段导出",
        ))
    }

    fn import_kv_layer(
        &self,
        _handle: &mut crate::StageHandle,
        _sequence: u64,
        _layer: u32,
        _bytes: &[u8],
    ) -> Result<()> {
        Err(EngineError::invalid(
            "进程外后端暂不支持逐层导入 KV；请使用整段导入",
        ))
    }

    fn unload(&self, handle: crate::StageHandle) {
        if let Ok(slot) = handle.remote_slot() {
            let _ = self.with_client(|client| client.unload(slot));
        }
    }
}
