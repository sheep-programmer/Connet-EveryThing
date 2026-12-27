//! 进程外算子提供者协议（docs/18 §6.3）。
//!
//! 加速后端在独立进程里运行，通过一条本机套接字与阶段运行时通信。协议是
//! 请求/响应：一行一个 JSON 消息（省略 f32 负载），激活与 KV 以 little-endian
//! F32 帧附在 JSON 行之后的定长块里传输。设计目标：
//!
//! - 稳定且窄小：只有 probe / load / forward / kv / unload 七个请求，没有
//!   任何规划或授权语义——引擎不做授权，授权只在 cet-core。
//! - 可测试：一致性测试框架（conformance 模块）用同一套断言检查进程内
//!   参考引擎与任何实现该协议的后端；本机无 GPU 时，回环上的提供者进程
//!   也走这条协议验证编解码与容差比较。
//! - 崩溃隔离：连接断开、超时或非零退出都返回 [`EngineError`]，不会把
//!   提供者进程的恐慌带进运行时。

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::{EngineError, Result};

/// 协议版本。提供者与运行时握手时必须一致，不一致时拒绝并说明双方版本。
pub const PROVIDER_PROTOCOL: u32 = 1;

/// 单条消息（含 f32 块之外的全部内容）的上限。负载走独立定长块。
pub const MAX_MESSAGE_BYTES: usize = 256 * 1024;
/// 一次 forward 的 f32 负载上限：64 序列 × 4096 token × 2048 维已是极端，
/// 实际小模型远小于此；超过即拒绝而不是分配。
pub const MAX_PAYLOAD_FLOATS: usize = 64 * 4096 * 2048;

/// 客户端 → 提供者 的全部请求。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum ProviderRequest {
    /// 握手。响应 `ProviderResponse::Hello`。
    Hello,
    /// 能力自述，对应 `Engine::probe`。
    Probe,
    /// 加载一段层。提供者从自己打开的内容寻址库读取权重；宿主不推送张量，
    /// 这样隔离边界与「提供者只读自己那份库」的权限模型都成立。
    Load {
        stage_id: u64,
        model_id: String,
        config: cet_model::ModelConfig,
        layer_lo: u32,
        layer_hi: u32,
        holds_embed: bool,
        holds_head: bool,
        max_context: u32,
    },
    /// 一次前向。`inputs` 携带每个序列的输入（token id 或上一段激活）。
    Forward { stage_id: u64, batch: BatchWire },
    /// 释放一个序列的段内 KV。
    ReleaseKv { stage_id: u64, sequence: u64 },
    /// 查询 KV 导出长度（导出前必须先问，避免猜长度）。
    KvLen { stage_id: u64, sequence: u64 },
    /// 导出 KV：JSON 行之后跟 `len_bytes` 定长块。
    ExportKv {
        stage_id: u64,
        sequence: u64,
        len_bytes: u64,
    },
    /// 导入 KV：请求行之后跟 `len_bytes` 定长块。
    ImportKv {
        stage_id: u64,
        sequence: u64,
        len_bytes: u64,
    },
    /// 卸载一段并释放全部段内状态。
    Unload { stage_id: u64 },
}

/// 提供者 → 客户端 的全部响应。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "ok", rename_all = "snake_case")]
pub enum ProviderResponse {
    /// 握手成功。
    Hello { protocol: u32 },
    /// 能力自述。
    Caps {
        architectures: Vec<String>,
        quantizations: Vec<String>,
        accelerated: bool,
        max_batch_sequences: u32,
        max_batch_tokens: u32,
    },
    /// load 的确认：提供者实际加载的权重字节数（宿主用它核对授权预算）。
    Loaded { loaded_bytes: u64 },
    /// feed/forward/release/unload 的确认。
    Done,
    /// forward 的输出：每个序列一段 F32 little-endian。
    Activations {
        /// (序列 id, 该段字节数)，按 id 升序；F32 块附在行后、依此拼接。
        shapes: Vec<(u64, u64)>,
    },
    /// KV 长度。
    KvLen { len_bytes: u64 },
    /// export_kv 的确认：JSON 行之后跟 `len_bytes` 定长块。
    Kv { len_bytes: u64 },
    /// 拒绝：原因必须是可读中文，运行时原样上抛给界面。
    Error { message: String },
}

/// forward 的线上批次。id 由运行时分配，提供者原样回填。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BatchWire {
    pub sequences: Vec<SequenceWire>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SequenceWire {
    pub id: u64,
    pub start_position: u64,
    /// token id 输入（预填充与解码）。
    pub tokens: Option<Vec<u32>>,
    /// 上一段激活输入；JSON 行内是长度，F32 块附在行后。
    pub activations_len: u64,
}

/// 校验一段 F32 块的合法性：长度 4 的倍数且不超过全局上限。
pub fn check_f32_blob(bytes: &[u8], what: &str) -> Result<usize> {
    if !bytes.len().is_multiple_of(4) {
        return Err(EngineError::invalid(format!(
            "{what} 的字节数不是 4 的倍数"
        )));
    }
    let floats = bytes.len() / 4;
    if floats > MAX_PAYLOAD_FLOATS {
        return Err(EngineError::invalid(format!(
            "{what} 超过单次负载上限（{floats} 个 f32）"
        )));
    }
    Ok(floats)
}

/// 从一条客户端消息的 JSON 行解析请求，并校验其声明的 blob 长度。
pub fn parse_request(line: &[u8], blob: &[u8]) -> Result<ProviderRequest> {
    if line.len() > MAX_MESSAGE_BYTES {
        return Err(EngineError::invalid("请求消息超过上限"));
    }
    let request: ProviderRequest = serde_json::from_slice(line)
        .map_err(|error| EngineError::invalid(format!("请求格式错误：{error}")))?;
    let declared = match &request {
        ProviderRequest::Forward { batch, .. } => batch
            .sequences
            .iter()
            .map(|sequence| sequence.activations_len as usize)
            .sum::<usize>(),
        ProviderRequest::ImportKv { len_bytes, .. } => *len_bytes as usize,
        _ => 0,
    };
    if declared != blob.len() {
        return Err(EngineError::invalid(format!(
            "负载长度不匹配：声明 {declared} 字节，实际 {}",
            blob.len()
        )));
    }
    // 负载统一按 F32 帧看待；提前把非 4 倍数与超上限挡在协议层。
    if !blob.is_empty() {
        check_f32_blob(blob, "负载")?;
    }
    Ok(request)
}

/// 从一条提供者消息的 JSON 行解析响应，并校验声明的 blob 长度。
pub fn parse_response(line: &[u8], blob: &[u8]) -> Result<ProviderResponse> {
    if line.len() > MAX_MESSAGE_BYTES {
        return Err(EngineError::invalid("响应消息超过上限"));
    }
    let response: ProviderResponse = serde_json::from_slice(line)
        .map_err(|error| EngineError::invalid(format!("响应格式错误：{error}")))?;
    let declared = match &response {
        ProviderResponse::Activations { shapes } => {
            shapes.iter().map(|(_, len)| *len as usize).sum()
        }
        ProviderResponse::Kv { len_bytes } => *len_bytes as usize,
        _ => 0,
    };
    if declared != blob.len() {
        return Err(EngineError::invalid(format!(
            "负载长度不匹配：声明 {declared} 字节，实际 {}",
            blob.len()
        )));
    }
    Ok(response)
}

/// 提供者套接字路径的约定：放在运行时给出的私有目录下，名字固定，
/// 权限由创建者目录（0700）保证。
pub fn socket_path(data_dir: &std::path::Path, stage_id: u64) -> PathBuf {
    data_dir.join(format!("cet-engine-{stage_id}.sock"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn round_trip(request: &ProviderRequest, blob: &[u8]) -> ProviderRequest {
        let line = serde_json::to_vec(request).unwrap();
        parse_request(&line, blob).unwrap()
    }

    #[test]
    fn requests_round_trip_and_keep_declared_lengths_honest() {
        let request = ProviderRequest::Unload { stage_id: 3 };
        assert_eq!(round_trip(&request, &[]), request);

        let batch = BatchWire {
            sequences: vec![SequenceWire {
                id: 7,
                start_position: 0,
                tokens: Some(vec![1, 2]),
                activations_len: 8,
            }],
        };
        let request = ProviderRequest::Forward { stage_id: 1, batch };
        assert_eq!(round_trip(&request, &[0u8; 8]), request);

        let request = ProviderRequest::ImportKv {
            stage_id: 1,
            sequence: 7,
            len_bytes: 4,
        };
        assert_eq!(round_trip(&request, &[0u8; 4]), request);

        let request = ProviderRequest::Hello;
        assert_eq!(round_trip(&request, &[]), request);
    }

    #[test]
    fn a_lie_about_blob_length_is_rejected() {
        let request = ProviderRequest::ImportKv {
            stage_id: 1,
            sequence: 7,
            len_bytes: 8,
        };
        let line = serde_json::to_vec(&request).unwrap();
        let error = parse_request(&line, &[0u8; 4]).unwrap_err();
        assert!(error.to_string().contains("负载长度不匹配"));

        let response = ProviderResponse::Kv { len_bytes: 8 };
        let line = serde_json::to_vec(&response).unwrap();
        let error = parse_response(&line, &[]).unwrap_err();
        assert!(error.to_string().contains("负载长度不匹配"));
    }

    #[test]
    fn blob_size_limits_are_enforced() {
        let request = ProviderRequest::ImportKv {
            stage_id: 1,
            sequence: 7,
            len_bytes: 3,
        };
        let line = serde_json::to_vec(&request).unwrap();
        let error = parse_request(&line, &[0u8; 3]).unwrap_err();
        assert!(error.to_string().contains("不是 4 的倍数"));
    }

    #[test]
    fn responses_round_trip() {
        let response = ProviderResponse::Activations {
            shapes: vec![(1u64, 12u64), (2, 6u64)],
        };
        let line = serde_json::to_vec(&response).unwrap();
        assert_eq!(parse_response(&line, &[0u8; 18]).unwrap(), response);

        let response = ProviderResponse::Caps {
            architectures: vec!["cet_decoder_v1".into()],
            quantizations: vec!["f32".into()],
            accelerated: true,
            max_batch_sequences: 64,
            max_batch_tokens: 4096,
        };
        let line = serde_json::to_vec(&response).unwrap();
        assert_eq!(parse_response(&line, &[]).unwrap(), response);

        let response = ProviderResponse::Error {
            message: "不支持这个架构".into(),
        };
        let line = serde_json::to_vec(&response).unwrap();
        assert_eq!(parse_response(&line, &[]).unwrap(), response);
    }

    #[test]
    fn socket_paths_live_inside_the_private_directory() {
        let path = socket_path(std::path::Path::new("/tmp/never-real"), 42);
        assert_eq!(
            path,
            std::path::Path::new("/tmp/never-real/cet-engine-42.sock")
        );
    }
}
