//! LAN discovery resolves a bare public key to addresses; it must not widen trust.
use cet_api::{CmdResult, PairRequest};
use cet_net::{
    EndpointAddr, LanDiscovery, PairRateLimiter, SecretKey, bind_mesh_with, pair_call,
    serve_mesh_with_pairing_limited,
};
use std::sync::Arc;
use std::time::Duration;

/// Multicast is unavailable in some containers/CI, and macOS withholds LAN access
/// from a process until the user grants "Local Network" (every send then fails
/// with EHOSTUNREACH). Neither says anything about discovery itself, so those
/// environments skip, loudly. `CET_REQUIRE_LAN_TESTS=1` turns a skip into a failure.
fn skip() -> bool {
    if std::env::var_os("CET_SKIP_LAN_TESTS").is_some() {
        return true;
    }
    let blocked = std::net::UdpSocket::bind("0.0.0.0:0")
        .and_then(|socket| socket.send_to(&[0; 12], "224.0.0.251:5353"))
        .err();
    match blocked {
        Some(error) if std::env::var_os("CET_REQUIRE_LAN_TESTS").is_none() => {
            eprintln!(
                "skipped: multicast is not permitted here ({error}); on macOS grant Local Network access"
            );
            true
        }
        Some(error) => panic!("LAN access required but blocked: {error}"),
        None => false,
    }
}

fn request() -> PairRequest {
    PairRequest {
        invitation_id: "inv".into(),
        secret: "secret".into(),
        token: "a".repeat(64),
        short_code: None,
    }
}

async fn serve(lan: LanDiscovery) -> (cet_net::Endpoint, tokio::task::JoinHandle<()>) {
    let server = bind_mesh_with(SecretKey::generate(), None, lan)
        .await
        .unwrap();
    let handler: cet_net::PairHandler =
        Arc::new(|_, _| CmdResult::ok_with(serde_json::json!({"redeemed": true})));
    let task = tokio::spawn({
        let server = server.clone();
        async move {
            let _ = serve_mesh_with_pairing_limited(
                server,
                Arc::new(|_| true),
                Arc::new(|_, _| unreachable!("no business RPC in this test")),
                Some(handler),
                Arc::new(PairRateLimiter::new(Duration::from_secs(3600), 100)),
            )
            .await;
        }
    });
    (server, task)
}

/// Key only: no direct address, no relay. Only discovery can make this dialable.
fn bare(server: &cet_net::Endpoint) -> EndpointAddr {
    EndpointAddr::new(server.id())
}

#[tokio::test]
async fn resolver_finds_an_advertising_node_by_public_key_only() {
    if skip() {
        return;
    }
    let (server, task) = serve(LanDiscovery::Advertise).await;
    let client = bind_mesh_with(SecretKey::generate(), None, LanDiscovery::Resolve)
        .await
        .unwrap();
    let result = tokio::time::timeout(
        Duration::from_secs(20),
        pair_call(&client, bare(&server), &request()),
    )
    .await
    .expect("discovery timed out")
    .expect("pairing over discovered address");
    assert!(result.ok);
    client.close().await;
    task.abort();
}

#[tokio::test]
async fn nothing_is_resolvable_when_discovery_is_off_or_not_advertised() {
    if skip() {
        return;
    }
    // Not advertising: a resolver cannot find the node by key alone.
    let (quiet, quiet_task) = serve(LanDiscovery::Resolve).await;
    let client = bind_mesh_with(SecretKey::generate(), None, LanDiscovery::Resolve)
        .await
        .unwrap();
    let hidden = tokio::time::timeout(
        Duration::from_secs(6),
        pair_call(&client, bare(&quiet), &request()),
    )
    .await;
    assert!(
        !matches!(hidden, Ok(Ok(_))),
        "a node that never advertised must not be reachable by key"
    );

    // Advertising node, but this client has discovery off.
    let (loud, loud_task) = serve(LanDiscovery::Advertise).await;
    let blind = bind_mesh_with(SecretKey::generate(), None, LanDiscovery::Off)
        .await
        .unwrap();
    let off = tokio::time::timeout(
        Duration::from_secs(6),
        pair_call(&blind, bare(&loud), &request()),
    )
    .await;
    assert!(
        !matches!(off, Ok(Ok(_))),
        "discovery off means no multicast lookup"
    );
    client.close().await;
    blind.close().await;
    quiet_task.abort();
    loud_task.abort();
}
