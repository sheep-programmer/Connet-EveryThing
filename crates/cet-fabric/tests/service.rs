use cet_api::{ApiAction, ApiRequest, ApiResponse, CmdResult, PairRequest, Query};
use cet_fabric::frame::{Dtype, Frame, FrameKind, RunId, read_frame, write_frame};
use cet_fabric::grant::{FabricGrant, GrantTable, PeerRole};
use cet_fabric::service::{FabricService, NO_GRANT_CLOSE_CODE, RunHandler, RunSession};
use cet_net::{
    Connection, Endpoint, FABRIC_ALPN, PairRateLimiter, SecretKey, ServiceFuture, bind_mesh,
    mesh_call, pair_call, serve_mesh_with_services,
};
use iroh::endpoint::ConnectionError;
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

struct Handler {
    calls: AtomicUsize,
    sessions: Mutex<Vec<(PeerRole, u16)>>,
}

impl Handler {
    fn new() -> Self {
        Self {
            calls: AtomicUsize::new(0),
            sessions: Mutex::new(Vec::new()),
        }
    }
}

impl RunHandler for Handler {
    fn on_run(&self, session: RunSession) -> ServiceFuture {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.sessions
            .lock()
            .unwrap()
            .push((session.role, session.grant.stage));
        Box::pin(std::future::pending())
    }
}

struct Harness {
    server: Endpoint,
    client: Endpoint,
    grants: Arc<GrantTable>,
    handler: Arc<Handler>,
    task: tokio::task::JoinHandle<anyhow::Result<()>>,
}

impl Harness {
    async fn new(now_ms: i64, admitted: bool, pairing: bool) -> Self {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let grants = Arc::new(GrantTable::new());
        let handler = Arc::new(Handler::new());
        let client_id = client.id();
        let service = Arc::new(FabricService::new(
            grants.clone(),
            handler.clone(),
            Arc::new(move || now_ms),
        ));
        let mut services = HashMap::new();
        services.insert(FABRIC_ALPN, service.service_handler());
        let pair_handler =
            pairing.then(|| Arc::new(|_, _| CmdResult::ok()) as cet_net::PairHandler);
        let task = tokio::spawn(serve_mesh_with_services(
            server.clone(),
            Arc::new(move |id| admitted && id == client_id),
            Arc::new(|_, request| ApiResponse {
                id: request.id,
                result: CmdResult::ok(),
            }),
            pair_handler,
            Arc::new(PairRateLimiter::default_limits()),
            services,
        ));
        Self {
            server,
            client,
            grants,
            handler,
            task,
        }
    }

    fn grant(&self, role: PeerRole) -> FabricGrant {
        FabricGrant {
            run: RunId([3; 16]),
            stage: 7,
            coordinator: self.server.id(),
            upstream: (role == PeerRole::Upstream).then(|| self.client.id()),
            downstream: (role == PeerRole::Downstream).then(|| self.client.id()),
            issued_at_ms: 0,
            expires_at_ms: 10_000,
            max_bytes_per_s: None,
            max_memory_bytes: 64 * 1024 * 1024,
        }
    }

    async fn connect(&self) -> Connection {
        self.client
            .connect(self.server.addr(), FABRIC_ALPN)
            .await
            .unwrap()
    }

    async fn close(self) {
        self.client.close().await;
        self.server.close().await;
        self.task.await.unwrap().unwrap();
    }
}

fn hello(role: &str) -> Frame {
    Frame {
        kind: FrameKind::Hello,
        run: RunId([3; 16]),
        seq: 0,
        step: 0,
        position: 0,
        dtype: Dtype::U32,
        dims: [0; 4],
        payload: serde_json::to_vec(&serde_json::json!({"role": role})).unwrap(),
    }
}

async fn send_hello(connection: &Connection, role: &str) -> Frame {
    let (mut send, mut recv) = connection.open_bi().await.unwrap();
    write_frame(&mut send, &hello(role)).await.unwrap();
    read_frame(&mut recv, 1024).await.unwrap().unwrap()
}

async fn assert_closed_code(connection: &Connection, code: u32) {
    let close = tokio::time::timeout(Duration::from_secs(2), connection.closed())
        .await
        .unwrap();
    assert!(
        matches!(close, ConnectionError::ApplicationClosed(ref reason) if reason.error_code == code.into()),
        "{close:?}"
    );
}

#[tokio::test]
async fn an_authorized_upstream_reaches_the_handler() {
    let harness = Harness::new(1_000, true, false).await;
    harness
        .grants
        .issue(harness.grant(PeerRole::Upstream), 0)
        .unwrap();
    let connection = harness.connect().await;
    assert_eq!(
        send_hello(&connection, "upstream").await.kind,
        FrameKind::Hello
    );
    tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            if !harness.handler.sessions.lock().unwrap().is_empty() {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        harness.handler.sessions.lock().unwrap().as_slice(),
        &[(PeerRole::Upstream, 7)]
    );
    harness.close().await;
}

#[tokio::test]
async fn a_paired_peer_without_a_grant_is_closed_with_code_2_and_the_handler_never_runs() {
    let harness = Harness::new(1_000, true, false).await;
    let connection = harness.connect().await;
    let (mut send, _recv) = connection.open_bi().await.unwrap();
    let _ = write_frame(&mut send, &hello("upstream")).await;
    assert_closed_code(&connection, NO_GRANT_CLOSE_CODE).await;
    assert_eq!(harness.handler.calls.load(Ordering::SeqCst), 0);
    harness.close().await;
}

#[tokio::test]
async fn an_unpaired_peer_is_closed_before_any_grant_check() {
    let harness = Harness::new(1_000, false, false).await;
    harness
        .grants
        .issue(harness.grant(PeerRole::Upstream), 0)
        .unwrap();
    let connection = harness.connect().await;
    assert_closed_code(&connection, 1).await;
    assert_eq!(harness.handler.calls.load(Ordering::SeqCst), 0);
    harness.close().await;
}

#[tokio::test]
async fn an_expired_grant_is_refused() {
    let harness = Harness::new(10_000, true, false).await;
    harness
        .grants
        .issue(harness.grant(PeerRole::Upstream), 0)
        .unwrap();
    let connection = harness.connect().await;
    let (mut send, _recv) = connection.open_bi().await.unwrap();
    let _ = write_frame(&mut send, &hello("upstream")).await;
    assert_closed_code(&connection, NO_GRANT_CLOSE_CODE).await;
    harness.close().await;
}

#[tokio::test]
async fn a_wrong_role_for_the_peer_is_refused() {
    let harness = Harness::new(1_000, true, false).await;
    harness
        .grants
        .issue(harness.grant(PeerRole::Upstream), 0)
        .unwrap();
    let connection = harness.connect().await;
    let (mut send, _recv) = connection.open_bi().await.unwrap();
    let _ = write_frame(&mut send, &hello("coordinator")).await;
    assert_closed_code(&connection, NO_GRANT_CLOSE_CODE).await;
    harness.close().await;
}

#[tokio::test]
async fn revocation_interrupts_a_blocked_large_hello_acknowledgement() {
    let harness = Harness::new(1_000, true, false).await;
    let grant = harness.grant(PeerRole::Upstream);
    harness.grants.issue(grant.clone(), 0).unwrap();
    let connection = harness.connect().await;
    let (mut send, _recv) = connection.open_bi().await.unwrap();
    let mut large = hello("upstream");
    large
        .payload
        .extend(vec![b' '; 2 * 1024 * 1024 - large.payload.len()]);
    write_frame(&mut send, &large).await.unwrap();
    harness.grants.revoke(&grant.run);
    assert_closed_code(&connection, NO_GRANT_CLOSE_CODE).await;
    harness.close().await;
}

#[tokio::test]
async fn revoking_a_grant_closes_the_live_connection_within_two_seconds() {
    let harness = Harness::new(1_000, true, false).await;
    let grant = harness.grant(PeerRole::Upstream);
    harness.grants.issue(grant.clone(), 0).unwrap();
    let connection = harness.connect().await;
    send_hello(&connection, "upstream").await;
    harness.grants.revoke(&grant.run);
    assert_closed_code(&connection, NO_GRANT_CLOSE_CODE).await;
    harness.close().await;
}

#[tokio::test]
async fn existing_control_and_pairing_alpns_still_work() {
    let harness = Harness::new(1_000, true, true).await;
    let response = mesh_call(
        &harness.client,
        harness.server.addr(),
        &ApiRequest {
            id: "coexistence".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        },
    )
    .await
    .unwrap();
    assert!(response.result.ok);
    let pair = pair_call(
        &harness.client,
        harness.server.addr(),
        &PairRequest {
            invitation_id: "pair-test".into(),
            secret: "ab".repeat(32),
            token: "cd".repeat(32),
            short_code: None,
        },
    )
    .await
    .unwrap();
    assert!(pair.ok);
    harness.close().await;
}

#[tokio::test]
async fn a_malformed_hello_is_refused_without_panicking() {
    let harness = Harness::new(1_000, true, false).await;
    harness
        .grants
        .issue(harness.grant(PeerRole::Upstream), 0)
        .unwrap();
    let random = harness.connect().await;
    let (mut send, _recv) = random.open_bi().await.unwrap();
    send.write_all(&[0xde, 0xad, 0xbe, 0xef]).await.unwrap();
    send.finish().unwrap();
    assert_closed_code(&random, NO_GRANT_CLOSE_CODE).await;

    let unknown = harness.connect().await;
    let (mut send, _recv) = unknown.open_bi().await.unwrap();
    let _ = write_frame(&mut send, &hello("unknown")).await;
    assert_closed_code(&unknown, NO_GRANT_CLOSE_CODE).await;
    assert_eq!(harness.handler.calls.load(Ordering::SeqCst), 0);
    harness.close().await;
}
