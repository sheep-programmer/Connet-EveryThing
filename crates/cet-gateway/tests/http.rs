use cet_auth::ClusterSensitivity;
use cet_fabric::{batch::SamplingParams, frame::RunId};
use cet_gateway::{
    GatewayAuthenticator, GatewayConfig, GatewayError, GatewayIdentity, GenerationPipeline,
    GenerationRequest, HttpGateway, PipelineBatch, PipelineOutput, ReplicaGroup, Result,
    RoutePolicy, SelectedToken, ServingModel, Tokenizer,
};
use cet_model::*;
use std::{
    collections::HashMap,
    sync::{Arc, Condvar, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    task::JoinHandle,
};

#[derive(Default)]
struct Gate {
    state: Mutex<(bool, bool)>,
    wake: Condvar,
}
impl Gate {
    fn enter_and_wait(&self) {
        let mut state = self.state.lock().unwrap();
        state.0 = true;
        self.wake.notify_all();
        while !state.1 {
            state = self.wake.wait(state).unwrap();
        }
    }
    fn wait_entered(&self) {
        let mut state = self.state.lock().unwrap();
        while !state.0 {
            state = self.wake.wait(state).unwrap();
        }
    }
    fn release(&self) {
        self.state.lock().unwrap().1 = true;
        self.wake.notify_all();
    }
}

struct Pipeline {
    gate: Option<Arc<Gate>>,
    released: Arc<Mutex<Vec<u64>>>,
}
impl GenerationPipeline for Pipeline {
    fn forward(&self, batch: PipelineBatch) -> Result<PipelineOutput> {
        if let Some(gate) = &self.gate {
            gate.enter_and_wait();
        }
        Ok(PipelineOutput {
            tokens: batch
                .batch
                .sequences
                .iter()
                .map(|sequence| {
                    let input = sequence.tokens.as_ref().unwrap();
                    SelectedToken {
                        sequence: sequence.id,
                        token: (input.last().unwrap() + 1) % 3,
                    }
                })
                .collect(),
            stage_ms: vec![1],
            hop_ms: vec![],
        })
    }
    fn prefix_available(&self, _tenant: &str, _hash: &str) -> Result<bool> {
        Ok(false)
    }
    fn release(&self, sequence: u64) -> Result<()> {
        self.released.lock().unwrap().push(sequence);
        Ok(())
    }
    fn close(&self) {}
}

#[derive(Clone)]
struct Auth;
impl GatewayAuthenticator for Auth {
    fn authenticate(&self, credential: &str) -> Result<GatewayIdentity> {
        match credential {
            "allowed" => Ok(GatewayIdentity {
                caller_id: "allowed-tenant".into(),
                models: vec!["tiny".into()],
                rate: 60,
                sensitivity: ClusterSensitivity::Private,
            }),
            "other-model" => Ok(GatewayIdentity {
                caller_id: "other-tenant".into(),
                models: vec!["other".into()],
                rate: 60,
                sensitivity: ClusterSensitivity::Public,
            }),
            "limited" => Ok(GatewayIdentity {
                caller_id: "limited-tenant".into(),
                models: vec!["tiny".into()],
                rate: 1,
                sensitivity: ClusterSensitivity::Private,
            }),
            "public" => Ok(GatewayIdentity {
                caller_id: "public-tenant".into(),
                models: vec!["tiny".into()],
                rate: 60,
                sensitivity: ClusterSensitivity::Public,
            }),
            "no-generation" => Err(GatewayError::Unauthorized),
            _ => Err(GatewayError::Unauthorized),
        }
    }
}

struct Server {
    gateway: HttpGateway,
    address: std::net::SocketAddr,
    task: JoinHandle<Result<()>>,
}
async fn start_server(gate: Option<Arc<Gate>>) -> (Server, Arc<Mutex<Vec<u64>>>) {
    let released = Arc::new(Mutex::new(Vec::new()));
    let mut config = GatewayConfig {
        max_output_tokens: 16,
        prefill_chunk_tokens: 8,
        ..GatewayConfig::default()
    };
    if gate.is_some() {
        config.queue_capacity = 1;
    }
    let gateway = HttpGateway::new(
        config,
        Box::new(Pipeline {
            gate,
            released: released.clone(),
        }),
        Arc::new(Auth),
    )
    .unwrap();
    let model = model();
    let tokenizer = Tokenizer::load(&model.store, model.package.manifest()).unwrap();
    gateway
        .publish(ServingModel {
            run: RunId([41; 16]),
            model_id: "tiny".into(),
            quant: "f32".into(),
            load_pct: 0,
            latency_ms: 1,
            tokens_per_sec: 1.0,
            sensitivity: ClusterSensitivity::Private,
            tokenizer,
            group: ReplicaGroup::new(vec![RunId([41; 16])], RoutePolicy::RoundRobin).unwrap(),
        })
        .unwrap();
    let listener = gateway.bind().await.unwrap();
    let address = listener.local_addr().unwrap();
    let serving = gateway.clone();
    let task = tokio::spawn(async move { serving.serve(listener).await });
    (
        Server {
            gateway,
            address,
            task,
        },
        released,
    )
}
impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn model() -> common::TinyModel {
    let root = tempfile::tempdir().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 1,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 4,
        max_context: 32,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let descriptions = [
        ("token_embedding", vec![4, 4], 16),
        ("output_head", vec![4, 4], 16),
        ("final_norm", vec![4], 4),
        ("layers.0.attn_norm", vec![4], 4),
        ("layers.0.q_proj", vec![4, 4], 16),
        ("layers.0.k_proj", vec![2, 4], 8),
        ("layers.0.v_proj", vec![2, 4], 8),
        ("layers.0.o_proj", vec![4, 4], 16),
        ("layers.0.ffn_norm", vec![4], 4),
        ("layers.0.gate_proj", vec![4, 4], 16),
        ("layers.0.up_proj", vec![4, 4], 16),
        ("layers.0.down_proj", vec![4, 4], 16),
    ];
    let mut shards = vec![];
    let mut tensors = vec![];
    let mut sources = HashMap::new();
    for (salt, (name, shape, count)) in descriptions.into_iter().enumerate() {
        let bytes = vec![salt as u8; count * 4];
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
        };
        tensors.push(TensorSpec {
            name: name.into(),
            shard: shard.id.clone(),
            offset: 0,
            len: shard.bytes,
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
    }
    let vocab = br#"["A","B","C","<eos>"]"#.to_vec();
    let hash = *blake3::hash(&vocab).as_bytes();
    let shard = ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: vocab.len() as u64,
        hash,
    };
    shards.push(shard.clone());
    sources.insert(shard.id.clone(), vocab);
    let package = import_package(
        &store,
        sign_manifest(
            UnsignedManifest {
                name: "http-test".into(),
                config,
                shards,
                tensors,
                tokenizer: Some(TokenizerSpec {
                    format: "cet-vocab-v1".into(),
                    shard: shard.id.clone(),
                    bytes: shard.bytes,
                    hash: shard.hash,
                    eos_token: 3,
                }),
            },
            &iroh_base::SecretKey::generate(),
        ),
        |spec| Ok(sources[spec.id.as_str()].clone()),
    )
    .unwrap();
    common::TinyModel {
        _root: root,
        store,
        package,
    }
}

async fn request(
    address: std::net::SocketAddr,
    credential: &str,
    path: &str,
    body: &str,
) -> (u16, HashMap<String, String>, Vec<u8>) {
    let mut stream = TcpStream::connect(address).await.unwrap();
    let method = if path == "/v1/models" { "GET" } else { "POST" };
    stream
        .write_all(
            format!(
                "{method} {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {credential}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
            .as_bytes(),
        )
        .await
        .unwrap();
    response(&mut stream).await
}
async fn response(stream: &mut TcpStream) -> (u16, HashMap<String, String>, Vec<u8>) {
    let mut bytes = Vec::new();
    let header_end = loop {
        if let Some(index) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
            break index + 4;
        }
        assert!(bytes.len() <= 64 * 1024, "unbounded response headers");
        let mut chunk = [0; 1024];
        let read = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut chunk))
            .await
            .unwrap()
            .unwrap();
        assert_ne!(read, 0, "connection closed before response headers");
        bytes.extend_from_slice(&chunk[..read]);
    };
    let header = String::from_utf8(bytes[..header_end].to_vec()).unwrap();
    let mut lines = header.split("\r\n");
    let status = lines
        .next()
        .unwrap()
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    let headers = lines
        .filter_map(|line| line.split_once(':'))
        .map(|(key, value)| (key.to_ascii_lowercase(), value.trim().to_owned()))
        .collect::<HashMap<_, _>>();
    let mut body = bytes[header_end..].to_vec();
    let length = headers
        .get("content-length")
        .and_then(|value| value.parse::<usize>().ok());
    if let Some(length) = length {
        while body.len() < length {
            let mut chunk = [0; 1024];
            let read = stream.read(&mut chunk).await.unwrap();
            assert_ne!(read, 0);
            body.extend_from_slice(&chunk[..read]);
        }
    } else {
        stream.read_to_end(&mut body).await.unwrap();
    }
    (status, headers, body)
}

fn chat(stream: bool) -> String {
    format!(
        r#"{{"model":"tiny","messages":[{{"role":"user","content":"ABC"}}],"max_tokens":3,"stream":{stream}}}"#
    )
}
fn messages(stream: bool) -> String {
    format!(
        r#"{{"model":"tiny","max_tokens":3,"stream":{stream},"messages":[{{"role":"user","content":"ABC"}}]}}"#
    )
}
fn json_body(body: &[u8]) -> serde_json::Value {
    let text = std::str::from_utf8(body).unwrap();
    if text.starts_with("data:") {
        let last = text
            .split("\n\n")
            .filter(|frame| frame.starts_with("data: {"))
            .last()
            .unwrap();
        serde_json::from_str(last.trim_start_matches("data: ")).unwrap()
    } else {
        serde_json::from_slice(body).unwrap()
    }
}
fn sse_deltas(body: &[u8]) -> Vec<String> {
    std::str::from_utf8(body)
        .unwrap()
        .split("\n\n")
        .filter_map(|frame| frame.strip_prefix("data: "))
        .filter(|frame| *frame != "[DONE]")
        .filter_map(|frame| serde_json::from_str::<serde_json::Value>(frame).ok())
        .filter_map(|event| {
            event["choices"][0]["delta"]["content"]
                .as_str()
                .map(str::to_owned)
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn both_message_styles_stream_equivalent_deltas_and_usage() {
    let (server, _) = start_server(None).await;
    let (status, _, body) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(true),
    )
    .await;
    assert_eq!(status, 200);
    assert!(
        std::str::from_utf8(&body)
            .unwrap()
            .ends_with("data: [DONE]\n\n")
    );
    let chat_deltas = sse_deltas(&body);
    let chat_json = json_body(&body);
    assert_eq!(chat_deltas, vec!["A", "B", "C"]);
    assert_eq!(chat_json["usage"]["input_tokens"], 3);
    assert_eq!(chat_json["usage"]["output_tokens"], 3);

    let (status, _, body) =
        request(server.address, "allowed", "/v1/messages", &messages(true)).await;
    assert_eq!(status, 200);
    let message_deltas = std::str::from_utf8(&body)
        .unwrap()
        .split("\n\n")
        .filter_map(|frame| frame.strip_prefix("data: "))
        .filter_map(|frame| serde_json::from_str::<serde_json::Value>(frame).ok())
        .filter(|event| event["type"] == "content_block_delta")
        .map(|event| event["delta"]["text"].as_str().unwrap().to_owned())
        .collect::<Vec<_>>();
    assert_eq!(message_deltas, chat_deltas);
    let message_json = json_body(&body);
    assert_eq!(message_json["usage"], chat_json["usage"]);

    let (_, _, chat_body) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    let (_, _, message_body) =
        request(server.address, "allowed", "/v1/messages", &messages(false)).await;
    let chat_json = json_body(&chat_body);
    let message_json = json_body(&message_body);
    assert_eq!(chat_json["choices"][0]["message"]["content"], "ABC");
    assert_eq!(message_json["content"][0]["text"], "ABC");
    assert_eq!(message_json["usage"], chat_json["usage"]);

    let (status, _, body) = request(server.address, "allowed", "/v1/models", "").await;
    assert_eq!(status, 200);
    assert_eq!(json_body(&body)["data"][0]["id"], "tiny");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn http_auth_model_scope_rate_and_sensitivity_are_enforced() {
    let (server, _) = start_server(None).await;
    let (status, _, _) = request(
        server.address,
        "wrong",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 401);
    let (status, _, _) = request(
        server.address,
        "no-generation",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 401);
    let (status, _, _) = request(
        server.address,
        "other-model",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 403);
    let (status, _, _) = request(
        server.address,
        "public",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 403);
    let (status, _, body) = request(server.address, "public", "/v1/models", "").await;
    assert_eq!(status, 200);
    assert!(json_body(&body)["data"].as_array().unwrap().is_empty());
    for (index, body) in [
        chat(false).replace("}", ",\"unknown\":true}"),
        chat(false).replace("\"stream\":false", "\"stream\":false,\"top_p\":0.5"),
        chat(false).replace("\"stream\":false", "\"stream\":false,\"tools\":[]"),
    ]
    .into_iter()
    .enumerate()
    {
        let _ = index;
        let (status, _, _) =
            request(server.address, "allowed", "/v1/chat/completions", &body).await;
        assert_eq!(status, 400);
    }
    let (status, _, _) = request(
        server.address,
        "limited",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 200);
    let (status, headers, _) = request(
        server.address,
        "limited",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 429);
    assert!(headers.contains_key("retry-after"));

    let gate = Arc::new(Gate::default());
    let (busy, _) = start_server(Some(gate.clone())).await;
    let first = TcpStream::connect(busy.address).await.unwrap();
    let mut first = first;
    let body = chat(false);
    first
        .write_all(format!("POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer allowed\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes())
        .await
        .unwrap();
    gate.wait_entered();
    let _waiting = busy
        .gateway
        .scheduler()
        .submit(GenerationRequest {
            run: RunId([41; 16]),
            model_id: "tiny".into(),
            tenant_id: "allowed-tenant".into(),
            prompt: vec![0],
            max_output_tokens: 1,
            sampling: SamplingParams::Greedy,
            eos_token: 3,
        })
        .unwrap();
    let (status, headers, _) = request(
        busy.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 429);
    assert!(headers.contains_key("retry-after"));
    gate.release();
    let (status, _, _) = response(&mut first).await;
    assert_eq!(status, 200);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn oversized_headers_bodies_and_disconnects_are_bounded() {
    let (server, _) = start_server(None).await;
    let mut large_header = TcpStream::connect(server.address).await.unwrap();
    large_header
        .write_all(format!("POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer allowed\r\nX-Filler: {}\r\n\r\n", "x".repeat(17 * 1024)).as_bytes())
        .await
        .unwrap();
    let (status, _, _) = response(&mut large_header).await;
    assert_eq!(status, 400);

    let mut large_body = TcpStream::connect(server.address).await.unwrap();
    large_body
        .write_all(b"POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer allowed\r\nContent-Length: 1048577\r\n\r\n")
        .await
        .unwrap();
    let (status, _, _) = response(&mut large_body).await;
    assert_eq!(status, 400);

    for headers in [
        "Transfer-Encoding: chunked\r\nContent-Length: 2",
        "Content-Length: 2\r\nContent-Length: 3",
        "Content-Length: nope",
    ] {
        let mut stream = TcpStream::connect(server.address).await.unwrap();
        stream
            .write_all(format!("POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer allowed\r\n{headers}\r\n\r\n{{}}").as_bytes())
            .await
            .unwrap();
        let (status, _, _) = response(&mut stream).await;
        assert_eq!(status, 400);
    }
    let mut invalid_json = TcpStream::connect(server.address).await.unwrap();
    invalid_json
        .write_all(b"POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer allowed\r\nContent-Length: 1\r\n\r\n{")
        .await
        .unwrap();
    let (status, _, _) = response(&mut invalid_json).await;
    assert_eq!(status, 400);

    let gate = Arc::new(Gate::default());
    let (disconnect, released) = start_server(Some(gate.clone())).await;
    let mut stream = TcpStream::connect(disconnect.address).await.unwrap();
    let body = chat(false);
    stream
        .write_all(format!("POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer allowed\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes())
        .await
        .unwrap();
    gate.wait_entered();
    drop(stream);
    gate.release();
    let deadline = Instant::now() + Duration::from_secs(2);
    while released.lock().unwrap().is_empty() && Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(released.lock().unwrap().len(), 1);
}

/// 副本掉线后新请求必须得到明确的可重试错误，而不是排进坏副本；
/// 标回健康后立即恢复服务。
#[tokio::test]
async fn a_downed_replica_refuses_new_requests_until_it_is_marked_up() {
    let (server, _released) = start_server(None).await;
    let run = RunId([41; 16]);

    let (status, _, _) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 200);

    assert!(server.gateway.mark_replica_down(run).unwrap());
    let (status, _, body) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 503, "没有健康副本时必须是可重试的 503");
    let text = String::from_utf8_lossy(&body);
    assert!(text.contains("副本"), "错误必须说明原因：{text}");

    assert!(server.gateway.mark_replica_up(run).unwrap());
    let (status, _, _) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 200, "标回健康后必须恢复");

    // 未发布的运行报告「没找到」，而不是静默成功。
    assert!(!server.gateway.mark_replica_down(RunId([9; 16])).unwrap());
}

/// 重建顺序：先加新副本再摘旧副本，中间任何时刻模型都不能从目录里消失。
/// 反过来的顺序会让单副本模型出现「不在 Serving」的窗口。
#[tokio::test]
async fn publishing_the_replacement_before_unpublishing_keeps_the_model_listed() {
    let (server, _released) = start_server(None).await;
    let old = RunId([41; 16]);
    let replacement = RunId([42; 16]);
    assert!(server.gateway.is_published("tiny"));
    assert_eq!(server.gateway.replica_count("tiny"), 1);

    // 模拟恢复路径的正确顺序。
    let mut serving = ServingModel {
        run: replacement,
        model_id: "tiny".into(),
        quant: "f32".into(),
        load_pct: 0,
        latency_ms: 1,
        tokens_per_sec: 1.0,
        sensitivity: ClusterSensitivity::Private,
        tokenizer: Tokenizer::load(&model().store, model().package.manifest()).unwrap(),
        group: ReplicaGroup::new(vec![replacement], RoutePolicy::RoundRobin).unwrap(),
    };
    serving.run = replacement;
    server.gateway.publish(serving).unwrap();
    // 这一步之前：目录里同时有两个副本，模型始终可见。
    assert!(server.gateway.is_published("tiny"));
    assert_eq!(server.gateway.replica_count("tiny"), 2);

    server.gateway.unpublish_run(old);
    assert!(server.gateway.is_published("tiny"), "摘掉旧副本后模型仍在");
    assert_eq!(server.gateway.replica_count("tiny"), 1);

    // 新副本可以正常服务。
    let (status, _, _) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 200);
}

/// 反例：先摘旧副本会让模型短暂消失——把错误顺序的后果钉死，避免以后改回去。
#[tokio::test]
async fn unpublishing_first_would_hide_the_model() {
    let (server, _released) = start_server(None).await;
    let old = RunId([41; 16]);
    server.gateway.unpublish_run(old);
    assert!(
        !server.gateway.is_published("tiny"),
        "先摘旧副本会让模型从目录里消失，这正是要避免的顺序"
    );
    let (status, _, _) = request(
        server.address,
        "allowed",
        "/v1/chat/completions",
        &chat(false),
    )
    .await;
    assert_eq!(status, 503, "消失期间客户端会收到「不在 Serving」");
}

#[path = "../../cet-engine/tests/common/mod.rs"]
mod common;
