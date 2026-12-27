use crate::{GatewayError, GenerationUsage, Result};
use serde_json::{Value, json};
use tokio::{io::AsyncWriteExt, net::TcpStream};

pub(crate) fn chat_delta(id: u64, content: &str) -> Vec<u8> {
    frame(json!({
        "id": format!("cet-{id}"),
        "object": "chat.completion.chunk",
        "choices": [{"index": 0, "delta": {"content": content}, "finish_reason": null}],
    }))
}

pub(crate) fn message_delta(content: &str) -> Vec<u8> {
    frame(json!({
        "type": "content_block_delta",
        "index": 0,
        "delta": {"type": "text_delta", "text": content},
    }))
}

pub(crate) fn chat_finished(id: u64, usage: GenerationUsage) -> Vec<u8> {
    frame(json!({
        "id": format!("cet-{id}"),
        "object": "chat.completion.chunk",
        "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
        "usage": usage_json(usage),
    }))
}

pub(crate) fn message_finished(usage: GenerationUsage) -> Vec<u8> {
    frame(json!({
        "type": "message_delta",
        "delta": {"stop_reason": "end_turn"},
        "usage": usage_json(usage),
    }))
}

pub(crate) async fn finish(stream: &mut TcpStream) -> Result<()> {
    stream
        .write_all(b"data: [DONE]\n\n")
        .await
        .map_err(|_| GatewayError::Retryable("客户端已断开".into()))?;
    Ok(())
}

pub(crate) fn error_event(error: &GatewayError) -> Vec<u8> {
    frame(json!({"type": "error", "error": {"message": error.to_string()}}))
}

fn frame(value: Value) -> Vec<u8> {
    let mut bytes = b"data: ".to_vec();
    bytes.extend_from_slice(&serde_json::to_vec(&value).expect("JSON values are serializable"));
    bytes.extend_from_slice(b"\n\n");
    bytes
}

fn usage_json(usage: GenerationUsage) -> Value {
    json!({"input_tokens": usage.input_tokens, "output_tokens": usage.output_tokens})
}
