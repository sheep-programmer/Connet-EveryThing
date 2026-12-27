use cet_auth::ClusterSensitivity;
use cet_fabric::batch::SamplingParams;
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    fmt,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    time::Duration,
};

pub const MAX_QUEUE_CAPACITY: usize = 64;
pub const MAX_WAIT: Duration = Duration::from_secs(30);
pub const MAX_RESPONSE_TIMEOUT: Duration = Duration::from_secs(300);
pub const MAX_BATCH_TOKENS: u32 = 4096;
pub const MAX_KV_BUDGET_BYTES: u64 = 1024 * 1024 * 1024 * 1024;

pub type Result<T> = std::result::Result<T, GatewayError>;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum PrefixDirective {
    Restore(String),
    Save(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GatewayError {
    Busy { retry_after_ms: u64 },
    Invalid(String),
    Unauthorized,
    Forbidden(String),
    Unsupported(String),
    Retryable(String),
    StageFailure { device: String, message: String },
    Internal(String),
}

impl fmt::Display for GatewayError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Busy { retry_after_ms } => {
                write!(f, "服务繁忙，请至少等待 {retry_after_ms} 毫秒后重试")
            }
            Self::Invalid(message) => write!(f, "请求无效：{message}"),
            Self::Unauthorized => f.write_str("凭据无效或没有所需权限"),
            Self::Forbidden(message) => write!(f, "请求超出凭据范围：{message}"),
            Self::Unsupported(message) => write!(f, "不支持该功能：{message}"),
            Self::Retryable(message) => write!(f, "暂时无法完成请求，请重试：{message}"),
            Self::StageFailure { message, .. } => write!(f, "暂时无法完成请求，请重试：{message}"),
            Self::Internal(message) => write!(f, "网关内部错误：{message}"),
        }
    }
}

impl std::error::Error for GatewayError {}

#[derive(Debug, Clone)]
pub struct GatewayConfig {
    pub bind: SocketAddr,
    pub queue_capacity: usize,
    pub max_wait: Duration,
    pub response_timeout: Duration,
    pub kv_budget_bytes: u64,
    pub prefill_chunk_tokens: u32,
    pub max_output_tokens: u32,
}

impl Default for GatewayConfig {
    fn default() -> Self {
        Self {
            bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            queue_capacity: MAX_QUEUE_CAPACITY,
            max_wait: MAX_WAIT,
            response_timeout: MAX_RESPONSE_TIMEOUT,
            kv_budget_bytes: 1024 * 1024 * 1024,
            prefill_chunk_tokens: 512,
            max_output_tokens: 512,
        }
    }
}

impl GatewayConfig {
    pub fn validate(&self) -> Result<()> {
        if !self.bind.ip().is_loopback() {
            return Err(GatewayError::Invalid("网关只能监听回环地址".into()));
        }
        if !(1..=MAX_QUEUE_CAPACITY).contains(&self.queue_capacity) {
            return Err(GatewayError::Invalid("等待队列容量必须为 1 至 64".into()));
        }
        if self.max_wait.is_zero() || self.max_wait > MAX_WAIT {
            return Err(GatewayError::Invalid(
                "等待上限必须大于零且不超过 30 秒".into(),
            ));
        }
        if self.response_timeout.is_zero() || self.response_timeout > MAX_RESPONSE_TIMEOUT {
            return Err(GatewayError::Invalid(
                "流水线响应上限必须大于零且不超过 5 分钟".into(),
            ));
        }
        if self.kv_budget_bytes == 0 || self.kv_budget_bytes > MAX_KV_BUDGET_BYTES {
            return Err(GatewayError::Invalid("KV 预算必须为 1 字节至 1 TiB".into()));
        }
        if !(1..=MAX_BATCH_TOKENS).contains(&self.prefill_chunk_tokens) {
            return Err(GatewayError::Invalid(
                "预填充块必须为 1 至 4096 token".into(),
            ));
        }
        if !(1..=MAX_BATCH_TOKENS).contains(&self.max_output_tokens) {
            return Err(GatewayError::Invalid(
                "输出上限必须为 1 至 4096 token".into(),
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GatewayIdentity {
    pub caller_id: String,
    pub models: Vec<String>,
    pub rate: u32,
    pub sensitivity: ClusterSensitivity,
}

impl GatewayIdentity {
    pub fn validate(&self) -> Result<()> {
        let unique = self.models.iter().collect::<BTreeSet<_>>();
        if self.caller_id.is_empty()
            || self.caller_id.len() > 256
            || self.models.is_empty()
            || self.models.len() > 128
            || unique.len() != self.models.len()
            || self
                .models
                .iter()
                .any(|model| model.is_empty() || model.len() > 128)
            || self.rate == 0
        {
            return Err(GatewayError::Unauthorized);
        }
        Ok(())
    }

    pub fn allows_model(&self, model: &str) -> bool {
        self.models.iter().any(|allowed| allowed == model)
    }
}

pub trait GatewayAuthenticator: Send + Sync + 'static {
    fn authenticate(&self, credential: &str) -> Result<GatewayIdentity>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MessageRole {
    System,
    User,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChatMessage {
    pub role: MessageRole,
    pub content: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChatRequest {
    pub model: String,
    pub messages: Vec<ChatMessage>,
    #[serde(default)]
    pub max_tokens: Option<u32>,
    #[serde(default = "greedy")]
    pub sampling: SamplingParams,
    #[serde(default)]
    pub stream: bool,
}

fn greedy() -> SamplingParams {
    SamplingParams::Greedy
}

impl ChatRequest {
    pub fn validate(&self) -> Result<()> {
        if self.model.is_empty() || self.model.len() > 128 {
            return Err(GatewayError::Invalid(
                "模型 ID 不能为空或超过 128 字节".into(),
            ));
        }
        let valid_messages = match self.messages.as_slice() {
            [
                ChatMessage {
                    role: MessageRole::User,
                    content,
                },
            ] => !content.is_empty(),
            [
                ChatMessage {
                    role: MessageRole::System,
                    content: system,
                },
                ChatMessage {
                    role: MessageRole::User,
                    content,
                },
            ] => !system.is_empty() && !content.is_empty(),
            _ => false,
        };
        if !valid_messages {
            return Err(GatewayError::Invalid(
                "消息只能是可选 system 文本加一条非空 user 文本".into(),
            ));
        }
        if self
            .max_tokens
            .is_some_and(|tokens| !(1..=MAX_BATCH_TOKENS).contains(&tokens))
        {
            return Err(GatewayError::Invalid("max_tokens 必须为 1 至 4096".into()));
        }
        if matches!(
            self.sampling,
            SamplingParams::Temperature {
                millicelsius: 0,
                ..
            }
        ) {
            return Err(GatewayError::Invalid("temperature 必须大于零".into()));
        }
        Ok(())
    }

    pub fn text(&self) -> Result<String> {
        self.validate()?;
        match self.messages.as_slice() {
            [user] => Ok(user.content.clone()),
            [system, user] => Ok(format!("{}\n{}", system.content, user.content)),
            _ => unreachable!("message shape was validated"),
        }
    }
}
