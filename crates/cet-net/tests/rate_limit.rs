//! 真实 QUIC 配对入口限流：超限后连配对握手都不进入，直接拒绝连接。
use cet_api::{CmdResult, PairRequest};
use cet_net::{PairRateLimiter, SecretKey, bind_mesh, pair_call, serve_mesh_with_pairing_limited};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use std::time::Duration;

#[tokio::test]
async fn pairing_attempts_are_rate_limited_per_peer() {
    let server_key = SecretKey::generate();
    let server = bind_mesh(server_key.clone(), None).await.unwrap();
    let addr = server.addr();

    let hits = Arc::new(AtomicUsize::new(0));
    let counter = hits.clone();
    // 服务器端配对处理器：每次真正进入兑换就计数并返回成功。
    let handler: cet_net::PairHandler = Arc::new(move |_peer, _req| {
        counter.fetch_add(1, Ordering::SeqCst);
        CmdResult::ok_with(serde_json::json!({"redeemed": true}))
    });
    // 只允许 2 次，窗口很长以免测试期间重置。
    let limiter = Arc::new(PairRateLimiter::new(Duration::from_secs(3600), 2));
    let server_task = tokio::spawn(serve_mesh_with_pairing_limited(
        server,
        Arc::new(|_| true),
        Arc::new(|_, _| unreachable!("no business RPC in this test")),
        Some(handler),
        limiter,
    ));

    let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
    let request = || PairRequest {
        invitation_id: "inv".into(),
        secret: "secret".into(),
        token: "a".repeat(64),
        short_code: None,
    };

    // 前两次成功进入处理器。
    for _ in 0..2 {
        let result = pair_call(&client, addr.clone(), &request()).await;
        assert!(result.is_ok(), "pairing should succeed within limit");
    }
    assert_eq!(hits.load(Ordering::SeqCst), 2);

    // 第三次超限：连接被服务端拒绝，客户端拿不到响应。
    let blocked = pair_call(&client, addr.clone(), &request()).await;
    assert!(blocked.is_err(), "third pairing must be rate limited");
    assert_eq!(
        hits.load(Ordering::SeqCst),
        2,
        "rate-limited attempt must not reach the handler"
    );

    client.close().await;
    server_task.abort();
}
