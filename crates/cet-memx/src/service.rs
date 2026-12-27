//! The one place where a request is applied to a lender. The mesh handler and in-process
//! peers both call [`apply`], so the rules are the same whichever way a block travels.

use crate::lender::Lender;
use crate::wire::{self, Payload, Reply, Request};
use anyhow::{Result, anyhow};
use std::sync::Arc;
use std::time::Duration;

/// Apply one request from `peer`. Returns the reply header and the payload that follows it.
pub fn apply(lender: &Lender, peer: &str, request: &Request, payload: Vec<u8>) -> (Reply, Payload) {
    match request {
        Request::Put { id, len } => {
            let id = match wire::id_from_hex(id) {
                Ok(id) => id,
                Err(e) => return (Reply::failure(e.to_string()), Payload::default()),
            };
            if *len != payload.len() as u64 {
                return (Reply::failure("声明的长度与载荷不符"), Payload::default());
            }
            match lender.put(peer, id, payload) {
                Ok(()) => (stat_reply(lender, peer), Payload::default()),
                Err(message) => (Reply::failure(message), Payload::default()),
            }
        }
        Request::Get { id } => {
            let Ok(id) = wire::id_from_hex(id) else {
                return (Reply::failure("块编号无效"), Payload::default());
            };
            match lender.get(peer, id) {
                Some(data) => (
                    Reply {
                        ok: true,
                        len: data.len() as u64,
                        ..stat_reply(lender, peer)
                    },
                    Payload::Shared(data),
                ),
                None => (
                    Reply::failure("没有这个块（可能已被删除或借出方重启）"),
                    Payload::default(),
                ),
            }
        }
        Request::Delete { id } => {
            let Ok(id) = wire::id_from_hex(id) else {
                return (Reply::failure("块编号无效"), Payload::default());
            };
            let deleted = lender.delete(peer, id);
            (
                Reply {
                    deleted,
                    ..stat_reply(lender, peer)
                },
                Payload::default(),
            )
        }
        Request::Stat => (stat_reply(lender, peer), Payload::default()),
    }
}

fn stat_reply(lender: &Lender, peer: &str) -> Reply {
    Reply {
        ok: true,
        used: lender.used(peer),
        quota: lender.quota_per_peer(),
        ..Reply::default()
    }
}

/// The mesh service that lends memory. Admission (paired peers only) is enforced by
/// `cet-net` before this handler runs; the peer's identity comes from the connection.
pub fn lender_service(lender: Arc<Lender>) -> cet_net::ServiceHandler {
    Arc::new(
        move |connection: cet_net::Connection| -> cet_net::ServiceFuture {
            let lender = lender.clone();
            Box::pin(async move {
                let peer = connection.remote_id().to_string();
                let accepted =
                    tokio::time::timeout(Duration::from_secs(10), connection.accept_bi()).await;
                let Ok(Ok((mut send, mut recv))) = accepted else {
                    connection.close(0u32.into(), b"memx stream missing");
                    return;
                };
                let outcome: Result<(Reply, Payload)> = async {
                    let request: Request = wire::read_header(&mut recv).await?;
                    let payload = match &request {
                        Request::Put { len, .. } => wire::read_payload(&mut recv, *len).await?,
                        _ => Vec::new(),
                    };
                    // 借出方可能落盘，属于阻塞 IO：放到阻塞线程池，避免占住异步执行器。
                    let blocking_lender = Arc::clone(&lender);
                    let blocking_peer = peer.clone();
                    Ok(tokio::task::spawn_blocking(move || {
                        apply(&blocking_lender, &blocking_peer, &request, payload)
                    })
                    .await
                    .unwrap_or_else(|error| {
                        (
                            Reply::failure(format!("借出服务内部错误：{error}")),
                            Payload::default(),
                        )
                    }))
                }
                .await;
                let (reply, data) = outcome.unwrap_or_else(|e| {
                    (Reply::failure(format!("请求无效：{e}")), Payload::default())
                });
                let _ = wire::write_frame(&mut send, &reply, data.as_ref()).await;
                let _ = send.finish();
                let _ = tokio::time::timeout(Duration::from_secs(5), send.stopped()).await;
            })
        },
    )
}

const CONNECT_DEADLINE: Duration = Duration::from_secs(5);

/// One request to a lender over the mesh, bounded by the mesh deadline.
pub async fn mesh_call(
    endpoint: &cet_net::Endpoint,
    address: cet_net::EndpointAddr,
    request: &Request,
    payload: &[u8],
) -> Result<(Reply, Payload)> {
    tokio::time::timeout(cet_net::DEADLINE, async {
        // A lender that is off or unreachable should cost seconds, not the whole deadline:
        // the caller falls back to another copy.
        let connection = tokio::time::timeout(
            CONNECT_DEADLINE,
            endpoint.connect(address, cet_net::MEMX_ALPN),
        )
        .await
        .map_err(|_| anyhow!("连接借出方超时"))??;
        let (mut send, mut recv) = connection.open_bi().await?;
        wire::write_frame(&mut send, request, payload).await?;
        send.finish().map_err(|e| anyhow!("无法结束请求：{e}"))?;
        let reply: Reply = wire::read_header(&mut recv).await?;
        let data = if reply.ok && reply.len > 0 {
            wire::read_payload(&mut recv, reply.len).await?
        } else {
            Vec::new()
        };
        connection.close(0u32.into(), b"done");
        Ok((reply, Payload::Owned(data)))
    })
    .await
    .map_err(|_| anyhow!("借出方没有在时限内回应"))?
}
