use crate::{
    ChatRequest, GatewayAuthenticator, GatewayConfig, GatewayError, GenerationEvent,
    GenerationRequest, GenerationStream, GenerationUsage, IncrementalDecoder, ReplicaGroup, Result,
    Scheduler, Tokenizer, sse,
};
use cet_auth::ClusterSensitivity;
use cet_fabric::frame::RunId;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, Mutex, RwLock},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

const MAX_HEADER_BYTES: usize = 16 * 1024;
const MAX_BODY_BYTES: usize = 1024 * 1024;
const IO_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Clone)]
pub struct ServingModel {
    pub run: RunId,
    pub model_id: String,
    pub quant: String,
    pub load_pct: u8,
    pub latency_ms: u64,
    pub tokens_per_sec: f64,
    pub sensitivity: ClusterSensitivity,
    pub tokenizer: Tokenizer,
    /// 副本组：同一模型可有多个 Serving 运行；单个副本时组里只有它自己。
    /// 调用方不必手工维护——publish/unpublish_run 会同步它。
    pub group: ReplicaGroup,
}

struct RateWindow {
    started: Instant,
    count: u32,
}

struct Inner {
    config: GatewayConfig,
    scheduler: Arc<Scheduler>,
    authenticator: Arc<dyn GatewayAuthenticator>,
    models: RwLock<BTreeMap<String, ServingModel>>,
    rates: Mutex<HashMap<String, RateWindow>>,
}

#[derive(Clone)]
pub struct HttpGateway {
    inner: Arc<Inner>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Style {
    Chat,
    Messages,
}

struct Request {
    method: String,
    path: String,
    credential: Option<String>,
    body: Vec<u8>,
}

impl HttpGateway {
    pub fn new(
        config: GatewayConfig,
        pipeline: Box<dyn crate::GenerationPipeline>,
        authenticator: Arc<dyn GatewayAuthenticator>,
    ) -> Result<Self> {
        let scheduler = Arc::new(Scheduler::new(config.clone(), pipeline)?);
        Ok(Self {
            inner: Arc::new(Inner {
                config,
                scheduler,
                authenticator,
                models: RwLock::new(BTreeMap::new()),
                rates: Mutex::new(HashMap::new()),
            }),
        })
    }

    pub fn scheduler(&self) -> &Arc<Scheduler> {
        &self.inner.scheduler
    }

    pub fn publish(&self, model: ServingModel) -> Result<()> {
        if model.model_id.is_empty() || model.tokens_per_sec.is_nan() {
            return Err(GatewayError::Invalid("Serving 模型元数据无效".into()));
        }
        let mut models = self
            .inner
            .models
            .write()
            .map_err(|_| GatewayError::Internal("模型目录锁已损坏".into()))?;
        match models.get_mut(&model.model_id) {
            // 同一模型的第二次 publish 是副本加入：不覆盖元数据（tokenizers
            // 等以先到的为准），只把运行加进副本组。重复加入是幂等的。
            Some(existing) => {
                existing.group.add_replica(model.run)?;
            }
            None => {
                models.insert(model.model_id.clone(), model);
            }
        }
        Ok(())
    }

    /// 目录里是否有这个模型（测试与运维诊断用；不暴露副本细节）。
    pub fn is_published(&self, model_id: &str) -> bool {
        self.inner
            .models
            .read()
            .map(|models| models.contains_key(model_id))
            .unwrap_or(false)
    }

    /// 目录里某个模型当前的副本数（含已掉线副本；用于诊断与测试）。
    pub fn replica_count(&self, model_id: &str) -> usize {
        self.inner
            .models
            .read()
            .ok()
            .and_then(|models| models.get(model_id).map(|model| model.group.len()))
            .unwrap_or(0)
    }

    /// 把一个副本标为掉线：新请求不再路由到它，其余副本继续服务。
    /// 返回是否找到该运行（找不到说明已经不在了，调用方可以忽略）。
    ///
    /// 这是「故障窗口」用的：重建需要时间，期间不能把新请求排到一个已经
    /// 确定的坏副本上。重建成功后新 run 会以新副本加入，旧 run 由
    /// `unpublish_run` 摘除。
    pub fn mark_replica_down(&self, run: RunId) -> Result<bool> {
        let mut models = self
            .inner
            .models
            .write()
            .map_err(|_| GatewayError::Internal("模型目录锁已损坏".into()))?;
        for model in models.values_mut() {
            if model.group.contains(&run) {
                model.group.mark_down(&run)?;
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// 把一个副本标回健康（重建失败但原运行恢复可用时）。
    pub fn mark_replica_up(&self, run: RunId) -> Result<bool> {
        let mut models = self
            .inner
            .models
            .write()
            .map_err(|_| GatewayError::Internal("模型目录锁已损坏".into()))?;
        for model in models.values_mut() {
            if model.group.contains(&run) {
                model.group.mark_up(&run)?;
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// 摘掉一个运行。**只有副本组空了，目录项才消失**——多副本时摘掉一个
    /// 不能让整个模型从 Serving 目录里消失（恢复路径会短暂同时存在新旧
    /// 两个运行，顺序上先加新再摘旧）。
    pub fn unpublish_run(&self, run: RunId) {
        if let Ok(mut models) = self.inner.models.write() {
            models.retain(|_, model| {
                if !model.group.contains(&run) {
                    return true;
                }
                // 组里还有别的副本 → 保留目录项。
                model.group.remove_replica(&run)
            });
        }
    }

    pub async fn bind(&self) -> Result<TcpListener> {
        TcpListener::bind(self.inner.config.bind)
            .await
            .map_err(|error| GatewayError::Internal(format!("无法监听回环网关：{error}")))
    }

    pub async fn serve(&self, listener: TcpListener) -> Result<()> {
        loop {
            let (stream, _) = listener.accept().await.map_err(|error| {
                GatewayError::Internal(format!("回环网关 accept 失败：{error}"))
            })?;
            let gateway = self.clone();
            tokio::spawn(async move {
                let _ = gateway.handle(stream).await;
            });
        }
    }

    async fn handle(&self, mut stream: TcpStream) -> Result<()> {
        let request = match tokio::time::timeout(IO_TIMEOUT, read_request(&mut stream)).await {
            Ok(Ok(request)) => request,
            Ok(Err(error)) => return reject_request(&mut stream, 400, &error.to_string()).await,
            Err(_) => return reject_request(&mut stream, 408, "请求读取超时").await,
        };
        let identity = match self.authenticate(request.credential.as_deref()) {
            Ok(identity) => identity,
            Err(error) => return write_gateway_error(&mut stream, &error).await,
        };
        if let Err(error) = self.rate_limit(&identity.caller_id, identity.rate) {
            return write_gateway_error(&mut stream, &error).await;
        }
        match (request.method.as_str(), request.path.as_str()) {
            ("GET", "/v1/models") => {
                let models = self.model_list(&identity)?;
                write_json(&mut stream, 200, &models).await
            }
            ("POST", "/v1/chat/completions") => {
                self.generate(&mut stream, &identity, Style::Chat, &request.body)
                    .await
            }
            ("POST", "/v1/messages") => {
                self.generate(&mut stream, &identity, Style::Messages, &request.body)
                    .await
            }
            _ => write_error(&mut stream, 404, "未知路由", None).await,
        }
    }

    fn authenticate(&self, credential: Option<&str>) -> Result<crate::GatewayIdentity> {
        let credential = credential.ok_or(GatewayError::Unauthorized)?;
        let identity = self.inner.authenticator.authenticate(credential)?;
        identity.validate()?;
        Ok(identity)
    }

    fn rate_limit(&self, caller: &str, limit: u32) -> Result<()> {
        let mut rates = self
            .inner
            .rates
            .lock()
            .map_err(|_| GatewayError::Internal("限流状态锁已损坏".into()))?;
        let now = Instant::now();
        rates.retain(|_, window| now.duration_since(window.started) < Duration::from_secs(60));
        let window = rates.entry(caller.to_owned()).or_insert(RateWindow {
            started: now,
            count: 0,
        });
        if window.count >= limit {
            return Err(GatewayError::Busy {
                retry_after_ms: 60_000u64
                    .saturating_sub(now.duration_since(window.started).as_millis() as u64),
            });
        }
        window.count += 1;
        Ok(())
    }

    fn model_list(&self, identity: &crate::GatewayIdentity) -> Result<Value> {
        let models = self
            .inner
            .models
            .read()
            .map_err(|_| GatewayError::Internal("模型目录锁已损坏".into()))?;
        Ok(json!({
            "object": "list",
            "data": models.values()
                .filter(|model| {
                    identity.allows_model(&model.model_id)
                        && model.sensitivity <= identity.sensitivity
                })
                .map(|model| json!({
                    "id": model.model_id,
                    "object": "model",
                    "owned_by": "cet",
                    "quant": model.quant,
                }))
                .collect::<Vec<_>>(),
        }))
    }

    async fn generate(
        &self,
        socket: &mut TcpStream,
        identity: &crate::GatewayIdentity,
        style: Style,
        body: &[u8],
    ) -> Result<()> {
        let request: ChatRequest = match serde_json::from_slice(body) {
            Ok(request) => request,
            Err(_) => {
                return write_error(socket, 400, "请求必须是严格 JSON 消息对象", None).await;
            }
        };
        let text = match request.text() {
            Ok(text) => text,
            Err(error) => return write_gateway_error(socket, &error).await,
        };
        let model = match self.serving_model(identity, &request.model) {
            Ok(model) => model,
            Err(error) => return write_gateway_error(socket, &error).await,
        };
        let prompt = match model.tokenizer.encode(&text) {
            Ok(prompt) => prompt,
            Err(error) => return write_gateway_error(socket, &error).await,
        };
        // 路由到一个健康副本；失败时把该副本摘出并让请求得到可重试错误。
        let mut group = model.group.clone();
        let run = match group.route() {
            Ok(run) => run,
            Err(error) => return write_gateway_error(socket, &error).await,
        };
        let generation = GenerationRequest {
            run,
            model_id: model.model_id.clone(),
            tenant_id: identity.caller_id.clone(),
            prompt,
            max_output_tokens: request
                .max_tokens
                .unwrap_or(self.inner.config.max_output_tokens),
            sampling: request.sampling,
            eos_token: model.tokenizer.eos_token(),
        };
        let mut stream = match self.inner.scheduler.submit(generation) {
            Ok(stream) => stream,
            Err(error) => return write_gateway_error(socket, &error).await,
        };
        if request.stream {
            self.stream(socket, style, &model.tokenizer, &mut stream)
                .await
        } else {
            match collect(style, &model.tokenizer, &mut stream).await {
                Ok(value) => write_json(socket, 200, &value).await,
                Err(error) => write_gateway_error(socket, &error).await,
            }
        }
    }

    fn serving_model(
        &self,
        identity: &crate::GatewayIdentity,
        model_id: &str,
    ) -> Result<ServingModel> {
        if !identity.allows_model(model_id) {
            return Err(GatewayError::Forbidden("模型不在允许范围内".into()));
        }
        let models = self
            .inner
            .models
            .read()
            .map_err(|_| GatewayError::Internal("模型目录锁已损坏".into()))?;
        let model = models
            .get(model_id)
            .cloned()
            .ok_or_else(|| GatewayError::Retryable("模型当前不在 Serving 状态".into()))?;
        if model.sensitivity > identity.sensitivity {
            return Err(GatewayError::Forbidden("敏感级别超出允许范围".into()));
        }
        Ok(model)
    }

    async fn stream(
        &self,
        socket: &mut TcpStream,
        style: Style,
        tokenizer: &Tokenizer,
        stream: &mut GenerationStream,
    ) -> Result<()> {
        socket
            .write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
            )
            .await
            .map_err(|_| GatewayError::Retryable("客户端已断开".into()))?;
        let id = stream.request_id();
        let mut decoder = IncrementalDecoder::default();
        while let Some(event) = stream.next().await {
            let bytes = match event {
                Ok(GenerationEvent::Token { token }) => {
                    let text = tokenizer.decode_incremental(&mut decoder, token)?;
                    if text.is_empty() {
                        continue;
                    }
                    match style {
                        Style::Chat => sse::chat_delta(id, &text),
                        Style::Messages => sse::message_delta(&text),
                    }
                }
                Ok(GenerationEvent::Finished(usage)) => {
                    let final_frame = match style {
                        Style::Chat => sse::chat_finished(id, usage),
                        Style::Messages => sse::message_finished(usage),
                    };
                    socket
                        .write_all(&final_frame)
                        .await
                        .map_err(|_| GatewayError::Retryable("客户端已断开".into()))?;
                    return sse::finish(socket).await;
                }
                Err(error) => sse::error_event(&error),
            };
            if socket.write_all(&bytes).await.is_err() {
                return Ok(());
            }
        }
        Ok(())
    }
}

async fn collect(
    style: Style,
    tokenizer: &Tokenizer,
    stream: &mut GenerationStream,
) -> Result<Value> {
    let id = stream.request_id();
    let mut decoder = IncrementalDecoder::default();
    let mut text = String::new();
    loop {
        match stream.next().await {
            Some(Ok(GenerationEvent::Token { token })) => {
                text.push_str(&tokenizer.decode_incremental(&mut decoder, token)?);
            }
            Some(Ok(GenerationEvent::Finished(usage))) => {
                return Ok(match style {
                    Style::Chat => json!({
                        "id": format!("cet-{id}"),
                        "object": "chat.completion",
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
                        "usage": usage_json(usage),
                    }),
                    Style::Messages => json!({
                        "id": format!("cet-{id}"),
                        "type": "message",
                        "role": "assistant",
                        "content": [{"type": "text", "text": text}],
                        "usage": usage_json(usage),
                    }),
                });
            }
            Some(Err(error)) => return Err(error),
            None => return Err(GatewayError::Internal("生成流缺少结束事件".into())),
        }
    }
}

fn usage_json(usage: GenerationUsage) -> Value {
    json!({"input_tokens": usage.input_tokens, "output_tokens": usage.output_tokens})
}

// Dropping a socket with unread input can reset the connection before the
// client sees the rejection. Send EOF first, then discard a bounded tail.
// Never parse another request or allocate from a rejected Content-Length.
async fn reject_request(stream: &mut TcpStream, status: u16, message: &str) -> Result<()> {
    write_error(stream, status, message, None).await?;
    let _ = tokio::time::timeout(Duration::from_millis(200), async {
        stream.shutdown().await?;
        let mut scratch = [0u8; 2048];
        let mut remaining = MAX_HEADER_BYTES;
        while remaining > 0 {
            let size = remaining.min(scratch.len());
            let read = stream.read(&mut scratch[..size]).await?;
            if read == 0 {
                break;
            }
            remaining -= read;
        }
        Ok::<_, std::io::Error>(())
    })
    .await;
    Ok(())
}

async fn read_request(stream: &mut TcpStream) -> Result<Request> {
    let mut bytes = Vec::with_capacity(1024);
    let header_end = loop {
        if let Some(index) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
            break index + 4;
        }
        if bytes.len() >= MAX_HEADER_BYTES {
            return Err(GatewayError::Invalid("HTTP header 超过 16 KiB".into()));
        }
        let mut buffer = [0u8; 1024];
        let read = stream
            .read(&mut buffer)
            .await
            .map_err(|error| GatewayError::Invalid(format!("HTTP 读取失败：{error}")))?;
        if read == 0 {
            return Err(GatewayError::Invalid("HTTP 请求不完整".into()));
        }
        bytes.extend_from_slice(&buffer[..read]);
    };
    if header_end > MAX_HEADER_BYTES {
        return Err(GatewayError::Invalid("HTTP header 超过 16 KiB".into()));
    }
    let header = std::str::from_utf8(&bytes[..header_end - 4])
        .ok()
        .filter(|header| header.is_ascii())
        .ok_or_else(|| GatewayError::Invalid("HTTP header 必须是 ASCII".into()))?;
    let mut lines = header.split("\r\n");
    let request_line = lines
        .next()
        .ok_or_else(|| GatewayError::Invalid("缺少 HTTP 请求行".into()))?;
    let mut parts = request_line.split(' ');
    let (Some(method), Some(path), Some("HTTP/1.1"), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return Err(GatewayError::Invalid("HTTP 请求行无效".into()));
    };
    let mut content_length = None;
    let mut credential = None;
    for line in lines {
        if line.starts_with([' ', '\t']) {
            return Err(GatewayError::Invalid("不接受折叠 HTTP header".into()));
        }
        let (name, value) = line
            .split_once(':')
            .ok_or_else(|| GatewayError::Invalid("HTTP header 格式无效".into()))?;
        let name = name.trim().to_ascii_lowercase();
        let value = value.trim();
        match name.as_str() {
            "content-length" => {
                if content_length.is_some()
                    || value.is_empty()
                    || !value.bytes().all(|byte| byte.is_ascii_digit())
                {
                    return Err(GatewayError::Invalid("Content-Length 有歧义".into()));
                }
                let length = value
                    .parse::<usize>()
                    .map_err(|_| GatewayError::Invalid("Content-Length 无效".into()))?;
                if length > MAX_BODY_BYTES {
                    return Err(GatewayError::Invalid("HTTP body 超过 1 MiB".into()));
                }
                content_length = Some(length);
            }
            "transfer-encoding" => {
                return Err(GatewayError::Unsupported(
                    "不接受 Transfer-Encoding 或 chunked 请求".into(),
                ));
            }
            "authorization" => {
                if credential.is_some() {
                    return Err(GatewayError::Invalid("Authorization 重复".into()));
                }
                credential = value.strip_prefix("Bearer ").map(str::to_owned);
            }
            _ => {}
        }
    }
    let length = content_length.unwrap_or(0);
    let mut body = bytes[header_end..].to_vec();
    if body.len() > length {
        return Err(GatewayError::Invalid("单个连接只接受一个 HTTP 请求".into()));
    }
    body.resize(length, 0);
    if bytes.len() < header_end + length {
        stream
            .read_exact(&mut body[bytes.len() - header_end..])
            .await
            .map_err(|_| GatewayError::Invalid("HTTP body 不完整".into()))?;
    }
    Ok(Request {
        method: method.to_owned(),
        path: path.to_owned(),
        credential,
        body,
    })
}

async fn write_gateway_error(stream: &mut TcpStream, error: &GatewayError) -> Result<()> {
    let (status, retry) = match error {
        GatewayError::Busy { retry_after_ms } => (429, Some(*retry_after_ms)),
        GatewayError::Unauthorized => (401, None),
        GatewayError::Forbidden(_) => (403, None),
        GatewayError::Invalid(_) | GatewayError::Unsupported(_) => (400, None),
        GatewayError::Retryable(_) | GatewayError::StageFailure { .. } => (503, None),
        GatewayError::Internal(_) => (500, None),
    };
    write_error(stream, status, &error.to_string(), retry).await
}

async fn write_json(stream: &mut TcpStream, status: u16, value: &Value) -> Result<()> {
    let body = serde_json::to_vec(value)
        .map_err(|error| GatewayError::Internal(format!("JSON 响应失败：{error}")))?;
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        408 => "Request Timeout",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Error",
    };
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let mut response = header.into_bytes();
    response.extend_from_slice(&body);
    stream
        .write_all(&response)
        .await
        .map_err(|_| GatewayError::Retryable("客户端已断开".into()))
}

async fn write_error(
    stream: &mut TcpStream,
    status: u16,
    message: &str,
    retry_after_ms: Option<u64>,
) -> Result<()> {
    let value = json!({"error": {"message": message}});
    write_json_with_retry(stream, status, &value, retry_after_ms).await
}

async fn write_json_with_retry(
    stream: &mut TcpStream,
    status: u16,
    value: &Value,
    retry_after_ms: Option<u64>,
) -> Result<()> {
    let body = serde_json::to_vec(value)
        .map_err(|error| GatewayError::Internal(format!("JSON 响应失败：{error}")))?;
    let retry = retry_after_ms
        .map(|milliseconds| format!("Retry-After: {}\r\n", milliseconds.div_ceil(1000).max(1)))
        .unwrap_or_default();
    let header = format!(
        "HTTP/1.1 {status} Error\r\nContent-Type: application/json\r\nContent-Length: {}\r\n{retry}Connection: close\r\n\r\n",
        body.len()
    );
    let mut response = header.into_bytes();
    response.extend_from_slice(&body);
    stream
        .write_all(&response)
        .await
        .map_err(|_| GatewayError::Retryable("客户端已断开".into()))
}
