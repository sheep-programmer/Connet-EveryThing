//! Bounded local RPC and authenticated iroh QUIC transport. No simulated dial success.
use anyhow::{Context, Result, ensure};
use cet_api::{ApiRequest, ApiResponse};
pub use iroh::endpoint::Connection;
use iroh::endpoint::{QuicTransportConfig, RecvStream, SendStream};
pub use iroh::{Endpoint, EndpointAddr, EndpointId, SecretKey};
use iroh::{RelayMode, endpoint::presets};
use std::{
    collections::{HashMap, HashSet},
    io::{Read, Write},
    net::{SocketAddr, TcpStream},
    sync::{Arc, Weak},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::{Mutex, OnceCell, Semaphore, mpsc},
};
pub const ALPN: &[u8] = b"cet/control/1";
pub const PAIR_ALPN: &[u8] = b"cet/pair/1";
pub const FABRIC_ALPN: &[u8] = b"cet/fabric/1";
/// Link measurement; carries no model data. Kept in cet-net because the
/// endpoint's ALPN list is fixed at bind time.
pub const PROBE_ALPN: &[u8] = b"cet/fabric/probe/1";
/// Lending memory to a paired peer: the peer stores encrypted blocks it cannot read.
/// Kept in cet-net because the endpoint's ALPN list is fixed at bind time.
pub const MEMX_ALPN: &[u8] = b"cet/memx/1";
pub const MAX_FRAME: usize = 2 * 1024 * 1024;
const MAX_PAIR_FRAME: usize = 8192;
const PAIR_DEADLINE: Duration = Duration::from_secs(5);
pub const DEADLINE: Duration = Duration::from_secs(30);
const CONNECT_DEADLINE: Duration = Duration::from_secs(10);
const TRANSPORT_IDLE: Duration = Duration::from_secs(15);
/// A session with no new stream for this long gives up its connection slot.
const IDLE_SESSION: Duration = Duration::from_secs(60);
/// How long a request waits for a free worker before the server sheds it.
const WORKER_QUEUE: Duration = Duration::from_secs(5);
/// Streams served at once on one session. Bounds the request frames a peer can buffer at once.
const MAX_SESSION_STREAMS: usize = 16;
/// Requests one client keeps on the wire at once; a burst above this queues.
const MAX_IN_FLIGHT: usize = 16;
/// Requests one batch call may carry. Kept at the in-flight limit so a batch never waits on itself.
pub const MAX_BATCH: usize = MAX_IN_FLIGHT;
const REJECTED_CLOSE_CODE: u32 = 1;
const MAX_PEER_CONNECTIONS: usize = 16;
/// 配对入口按来源公钥限流：窗口内最多 N 次，超限后指数退避。
pub const PAIR_RATE_WINDOW: Duration = Duration::from_secs(60);
pub const PAIR_RATE_LIMIT: u32 = 5;
const PAIR_RATE_MAX_ENTRIES: usize = 4096;
const PAIR_BACKOFF_BASE: Duration = Duration::from_secs(60);
const PAIR_BACKOFF_MAX: Duration = Duration::from_secs(3600);
pub type Handler = Arc<dyn Fn(ApiRequest) -> ApiResponse + Send + Sync>;
pub type PeerHandler = Arc<dyn Fn(EndpointId, ApiRequest) -> ApiResponse + Send + Sync>;
pub type PeerAdmission = Arc<dyn Fn(EndpointId) -> bool + Send + Sync>;
pub type ServiceFuture = std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>;
pub type ServiceHandler = Arc<dyn Fn(Connection) -> ServiceFuture + Send + Sync>;
pub type PairHandler =
    Arc<dyn Fn(EndpointId, cet_api::PairRequest) -> cet_api::CmdResult + Send + Sync>;

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PairTicket {
    pub version: u32,
    pub server: EndpointAddr,
    pub invitation: cet_api::PairOffer,
}

/// 按来源公钥限制配对尝试频率。配对是唯一可被未认证设备反复探测的入口，
/// 业务 RPC 已有公钥准入和令牌，不在此重复限流。
pub struct PairRateLimiter {
    window: Duration,
    limit: u32,
    max_entries: usize,
    entries: Mutex<HashMap<EndpointId, RateEntry>>,
}

#[derive(Clone, Copy)]
struct RateEntry {
    window_start: std::time::Instant,
    count: u32,
    blocked_until: Option<std::time::Instant>,
    strikes: u32,
}

impl PairRateLimiter {
    pub fn new(window: Duration, limit: u32) -> Self {
        Self::with_capacity(window, limit, PAIR_RATE_MAX_ENTRIES)
    }

    pub fn with_capacity(window: Duration, limit: u32, max_entries: usize) -> Self {
        Self {
            window,
            limit: limit.max(1),
            max_entries: max_entries.max(1),
            entries: Mutex::new(HashMap::new()),
        }
    }

    pub fn default_limits() -> Self {
        Self::new(PAIR_RATE_WINDOW, PAIR_RATE_LIMIT)
    }

    /// Entries worth remembering: still blocked, inside the counting window, or
    /// carrying strikes that must keep escalating the backoff for up to an hour.
    fn live(&self, entry: &RateEntry, now: std::time::Instant) -> bool {
        let age = now.duration_since(entry.window_start);
        entry.blocked_until.is_some_and(|until| until > now)
            || age < self.window
            || (entry.strikes > 0 && age < PAIR_BACKOFF_MAX)
    }

    /// Keeps the table bounded no matter how many throwaway keys a prober uses.
    /// Returns false (fail closed) only when every slot is an actively blocked
    /// abuser, so a new, unknown source cannot be tracked.
    fn make_room(
        &self,
        entries: &mut HashMap<EndpointId, RateEntry>,
        now: std::time::Instant,
    ) -> bool {
        entries.retain(|_, entry| self.live(entry, now));
        if entries.len() < self.max_entries {
            return true;
        }
        let oldest = entries
            .iter()
            .filter(|(_, e)| !e.blocked_until.is_some_and(|until| until > now))
            .min_by_key(|(_, e)| e.window_start)
            .map(|(id, _)| *id);
        match oldest {
            Some(id) => {
                entries.remove(&id);
                true
            }
            None => false,
        }
    }

    /// 记录一次配对尝试；允许返回 true，超限返回 false。
    pub async fn allow(&self, peer: EndpointId) -> bool {
        let mut entries = self.entries.lock().await;
        let now = std::time::Instant::now();
        if !entries.contains_key(&peer) && !self.make_room(&mut entries, now) {
            return false;
        }
        let entry = entries.entry(peer).or_insert(RateEntry {
            window_start: now,
            count: 0,
            blocked_until: None,
            strikes: 0,
        });
        if let Some(until) = entry.blocked_until {
            if now < until {
                return false;
            }
            // 退避结束，开新窗口。
            entry.blocked_until = None;
            entry.window_start = now;
            entry.count = 0;
        }
        if now.duration_since(entry.window_start) >= self.window {
            entry.window_start = now;
            entry.count = 0;
        }
        if entry.count >= self.limit {
            entry.strikes = entry.strikes.saturating_add(1);
            let backoff = PAIR_BACKOFF_BASE
                .saturating_mul(1u32 << (entry.strikes.min(8) - 1))
                .min(PAIR_BACKOFF_MAX);
            entry.blocked_until = Some(now + backoff);
            entry.window_start = now;
            entry.count = 0;
            return false;
        }
        entry.count += 1;
        true
    }
}

// A cancelled/expired RPC does not cancel spawn_blocking. Keep a second permit
// inside the closure so timed-out clients cannot accumulate unbounded workers.
async fn dispatch_bounded(
    workers: Arc<Semaphore>,
    handler: Handler,
    request: ApiRequest,
) -> Result<ApiResponse> {
    let permit = workers.try_acquire_owned().context("RPC workers busy")?;
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        handler(request)
    })
    .await
    .context("RPC worker failed")
}

/// Local-network address lookup. It only maps a known public key to LAN
/// addresses; every connection is still authenticated by the QUIC handshake, so
/// discovery adds no trust. Advertising reveals this device's presence to the
/// LAN, so it is opt-in and the default is `Off`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum LanDiscovery {
    /// No multicast traffic at all.
    #[default]
    Off,
    /// Query for peers but never announce this endpoint (clients).
    Resolve,
    /// Announce this endpoint and resolve peers (shared nodes).
    Advertise,
}

/// Dedicated service name: CET nodes never mix with other iroh applications.
const LAN_SERVICE: &str = "cet1";

pub async fn bind_mesh(secret: SecretKey, relay: Option<&str>) -> Result<Endpoint> {
    bind_mesh_with(secret, relay, LanDiscovery::Off).await
}

pub async fn bind_mesh_with(
    secret: SecretKey,
    relay: Option<&str>,
    lan: LanDiscovery,
) -> Result<Endpoint> {
    let mode = match relay {
        Some(url) => RelayMode::custom([url.parse()?]),
        None => RelayMode::Disabled,
    };
    let transport = QuicTransportConfig::builder().max_idle_timeout(Some(
        TRANSPORT_IDLE.try_into().expect("idle timeout fits QUIC"),
    ));
    // iroh 1.4.1 / noq 1.4.0 can stall on Android GSO batches even after a
    // successful handshake (upstream #4647, #4555).
    #[cfg(target_os = "android")]
    let transport = transport.enable_segmentation_offload(false);
    let builder = Endpoint::builder(presets::Minimal)
        .secret_key(secret)
        .relay_mode(mode)
        .transport_config(transport.build())
        .alpns(vec![
            ALPN.to_vec(),
            PAIR_ALPN.to_vec(),
            FABRIC_ALPN.to_vec(),
            PROBE_ALPN.to_vec(),
            MEMX_ALPN.to_vec(),
        ]);
    let endpoint = builder.bind().await?;
    if lan != LanDiscovery::Off {
        let mdns = iroh_mdns_address_lookup::MdnsAddressLookup::builder()
            .advertise(lan == LanDiscovery::Advertise)
            .service_name(LAN_SERVICE)
            .build(endpoint.id())?;
        endpoint.address_lookup()?.add(mdns);
    }
    Ok(endpoint)
}
pub async fn mesh_call(
    endpoint: &Endpoint,
    addr: EndpointAddr,
    request: &ApiRequest,
) -> Result<ApiResponse> {
    let client = MeshClient::new(endpoint.clone());
    let result = client.call(addr, request).await;
    client.disconnect().await;
    result
}

/// Reuses an authenticated QUIC session across RPC streams. A transport failure on a cached
/// session is retried once on a fresh one, but only for requests that are safe to repeat.
///
/// Clones share the session cache and the in-flight budget, so a batch spawned from a clone still
/// reuses the calling side's connection.
#[derive(Clone)]
pub struct MeshClient {
    endpoint: Endpoint,
    sessions: Arc<Mutex<SessionPool>>,
    requests: Arc<Semaphore>,
}

type PendingDial = OnceCell<Result<Connection, Arc<anyhow::Error>>>;

#[derive(Default)]
struct SessionPool {
    connections: HashMap<EndpointId, Connection>,
    dialing: HashMap<EndpointId, Weak<PendingDial>>,
}

impl MeshClient {
    pub fn new(endpoint: Endpoint) -> Self {
        Self {
            endpoint,
            sessions: Arc::new(Mutex::new(SessionPool::default())),
            requests: Arc::new(Semaphore::new(MAX_IN_FLIGHT)),
        }
    }
    pub async fn disconnect(&self) {
        let pool = std::mem::take(&mut *self.sessions.lock().await);
        for connection in pool.connections.into_values() {
            connection.close(0u32.into(), b"client disconnect");
        }
    }
    /// Close one peer session while retaining connections to other nodes.
    pub async fn disconnect_peer(&self, peer: EndpointId) {
        let mut pool = self.sessions.lock().await;
        pool.dialing.remove(&peer);
        if let Some(connection) = pool.connections.remove(&peer) {
            connection.close(0u32.into(), b"peer disconnect");
        }
    }
    /// Round-trip time on the live session for `peer`, if there is one and it has a measured path.
    /// A caller that wants to size its pipeline by latency asks after the first request, when the
    /// handshake no longer inflates the estimate. Nothing is dialed or cached here.
    pub async fn rtt(&self, peer: EndpointId) -> Option<Duration> {
        let connection = self.sessions.lock().await.connections.get(&peer).cloned()?;
        let paths = connection.paths();
        paths
            .iter()
            .find(|path| path.is_selected())
            .or_else(|| paths.iter().next())
            .map(|path| path.rtt())
    }
    pub async fn call(&self, addr: EndpointAddr, request: &ApiRequest) -> Result<ApiResponse> {
        self.call_with_retry(addr, request, replay_safe(request))
            .await
    }

    /// Reuse a session, but send the request at most once even if its response
    /// is lost. Interactive clients use this for writes and input.
    pub async fn call_once(&self, addr: EndpointAddr, request: &ApiRequest) -> Result<ApiResponse> {
        self.call_with_retry(addr, request, false).await
    }

    async fn call_with_retry(
        &self,
        addr: EndpointAddr,
        request: &ApiRequest,
        replayable: bool,
    ) -> Result<ApiResponse> {
        let data = serde_json::to_vec(request)?;
        ensure!(data.len() <= MAX_FRAME, "request too large");
        let peer = addr.id;
        let outcome = tokio::time::timeout(DEADLINE, async {
            // A short burst above the in-flight limit queues instead of failing; the deadline
            // bounds the wait.
            let _permit = self
                .requests
                .acquire()
                .await
                .map_err(|error| Attempt::new(error.into(), false, false, 0))?;
            match self.exchange(addr.clone(), &data, &request.id).await {
                // A cached session can die without this side knowing (the peer restarted, the
                // network changed). The first request on it then fails at the transport. Sending
                // the same request, with the same id, on a new session is safe: the core answers a
                // repeated id from its completion record instead of running the work twice. The
                // overall deadline still covers both attempts.
                Err(failure) if failure.transport && failure.reused && replayable => {
                    self.forget_session(peer, failure.session).await;
                    self.exchange(addr, &data, &request.id).await
                }
                other => other,
            }
        })
        .await;
        match outcome {
            Ok(Ok(response)) => Ok(response),
            Ok(Err(failure)) => {
                // Drop only the session that actually failed. A concurrent call may already have
                // replaced it with a healthy one, which must stay open.
                if failure.session != 0 {
                    self.forget_session(peer, failure.session).await;
                }
                Err(failure.error)
            }
            // A deadline that expired before any session was identified says nothing about the
            // peer's health, so the cached session is left alone.
            Err(_) => Err(anyhow::anyhow!("mesh RPC deadline exceeded")),
        }
    }

    /// Sends several independent requests over the peer's session at once and returns the
    /// responses in request order. Each request keeps its own id, deadline and safe-retry rule.
    ///
    /// This is what turns a chunked read into a pipeline: the round-trip cost is paid once for the
    /// whole batch instead of once per chunk.
    pub async fn call_many(
        &self,
        addr: EndpointAddr,
        requests: &[ApiRequest],
    ) -> Result<Vec<ApiResponse>> {
        ensure!(!requests.is_empty(), "empty request batch");
        ensure!(requests.len() <= MAX_BATCH, "request batch too large");
        let mut tasks = Vec::with_capacity(requests.len());
        for request in requests {
            let client = self.clone();
            let addr = addr.clone();
            let request = request.clone();
            tasks.push(tokio::spawn(
                async move { client.call(addr, &request).await },
            ));
        }
        // Await in submission order: a failed request reports its own error, and a caller that
        // indexes into the result does not have to care which one finished first.
        let mut responses = Vec::with_capacity(tasks.len());
        for task in tasks {
            let response = task.await.context("batch request task failed")??;
            responses.push(response);
        }
        Ok(responses)
    }

    /// Concurrent requests to the same peer share one handshake. Other peers
    /// can still dial while this handshake is pending.
    async fn session(&self, addr: EndpointAddr) -> Result<(Connection, bool)> {
        let peer = addr.id;
        let pending = {
            let mut pool = self.sessions.lock().await;
            if let Some(connection) = pool.connections.get(&peer)
                && connection.close_reason().is_none()
            {
                return Ok((connection.clone(), true));
            }
            pool.connections.remove(&peer);
            pool.dialing.retain(|_, dial| dial.strong_count() > 0);
            if let Some(pending) = pool.dialing.get(&peer).and_then(Weak::upgrade) {
                pending
            } else {
                let pending = Arc::new(OnceCell::new());
                pool.dialing.insert(peer, Arc::downgrade(&pending));
                pending
            }
        };
        let result = pending
            .get_or_init(|| async { self.dial(addr, &pending).await.map_err(Arc::new) })
            .await;
        result
            .as_ref()
            .map(|connection| (connection.clone(), false))
            .map_err(|error| anyhow::anyhow!("{error:#}"))
    }

    async fn dial(&self, addr: EndpointAddr, pending: &Arc<PendingDial>) -> Result<Connection> {
        let peer = addr.id;
        let dialed = tokio::time::timeout(CONNECT_DEADLINE, self.endpoint.connect(addr, ALPN))
            .await
            .context("mesh connection handshake timed out")??;
        let mut pool = self.sessions.lock().await;
        if !pool
            .dialing
            .get(&peer)
            .is_some_and(|active| active.as_ptr() == Arc::as_ptr(pending))
        {
            dialed.close(0u32.into(), b"dial cancelled");
            anyhow::bail!("mesh connection was disconnected during handshake");
        }
        pool.dialing.remove(&peer);
        let connections = &mut pool.connections;
        if connections.len() >= MAX_PEER_CONNECTIONS && !connections.contains_key(&peer) {
            let evicted = connections
                .keys()
                .next()
                .copied()
                .expect("connection pool is non-empty");
            if let Some(connection) = connections.remove(&evicted) {
                connection.close(0u32.into(), b"connection pool limit");
            }
        }
        connections.insert(peer, dialed.clone());
        Ok(dialed)
    }

    /// One request on the cached session for the peer, or on a new one.
    async fn exchange(
        &self,
        addr: EndpointAddr,
        data: &[u8],
        request_id: &str,
    ) -> std::result::Result<ApiResponse, Attempt> {
        let (connection, reused) = self
            .session(addr)
            .await
            .map_err(|error| Attempt::new(error, false, true, 0))?;
        let session = connection.stable_id();
        let fail =
            |error: anyhow::Error, transport: bool| Attempt::new(error, reused, transport, session);
        let (mut send, mut recv) = connection
            .open_bi()
            .await
            .map_err(|error| fail(error.into(), true))?;
        send.write_all(data)
            .await
            .map_err(|error| fail(error.into(), true))?;
        send.finish().map_err(|error| fail(error.into(), true))?;
        let bytes = recv
            .read_to_end(MAX_FRAME)
            .await
            .map_err(|error| fail(error.into(), true))?;
        let response: ApiResponse =
            serde_json::from_slice(&bytes).map_err(|error| fail(error.into(), false))?;
        if response.id != request_id {
            return Err(fail(anyhow::anyhow!("response id mismatch"), false));
        }
        Ok(response)
    }

    /// Drop the cached session for `peer`, but only if it is still the one that failed. Another
    /// call may already have replaced it, and that newer session must stay open.
    async fn forget_session(&self, peer: EndpointId, session: usize) {
        let mut pool = self.sessions.lock().await;
        let connections = &mut pool.connections;
        if connections
            .get(&peer)
            .is_some_and(|connection| connection.stable_id() == session)
            && let Some(connection) = connections.remove(&peer)
        {
            connection.close(0u32.into(), b"session lost");
        }
    }
}

/// Why one attempt to send a request failed, and whether sending it again could help.
struct Attempt {
    error: anyhow::Error,
    /// The attempt used an already cached session (a new one failing is not retried).
    reused: bool,
    /// The failure was in the connection (connect, stream, read), not in what the peer answered.
    transport: bool,
    session: usize,
}

impl Attempt {
    fn new(error: anyhow::Error, reused: bool, transport: bool, session: usize) -> Self {
        Self {
            error,
            reused,
            transport,
            session,
        }
    }
}

/// Whether a request can be sent a second time without a second effect. Queries only read. Commands
/// carry an id that the core records, and a repeat gets the recorded answer. Remote input is the
/// exception: it has no such record, so a repeat would click or type twice.
fn replay_safe(request: &ApiRequest) -> bool {
    match &request.action {
        cet_api::ApiAction::Query { .. } => true,
        cet_api::ApiAction::Command { command } => {
            !matches!(command, cet_api::Command::RemoteInput { .. })
        }
    }
}

async fn serve_connection(
    connection: &Connection,
    workers: Arc<Semaphore>,
    handler: Handler,
    admitted: PeerAdmission,
) -> Result<()> {
    // Each stream is served on its own task. A request that takes long in the handler must not hold
    // up the next one on the same session; the worker semaphore, not this loop, bounds concurrency.
    let mut streams = tokio::task::JoinSet::new();
    // A revoked or misbehaving peer ends the session; the failing stream alone cannot, because
    // unrelated requests may be in flight on the same connection.
    let (fatal_tx, mut fatal) = mpsc::channel::<anyhow::Error>(1);
    let inflight = Arc::new(Semaphore::new(MAX_SESSION_STREAMS));
    loop {
        let accepted = tokio::select! {
            Some(error) = fatal.recv() => return Err(error),
            finished = streams.join_next(), if !streams.is_empty() => {
                let _ = finished;
                continue;
            }
            // Idle peers release their connection slot; clients can explicitly dial again.
            accepted = tokio::time::timeout(IDLE_SESSION, connection.accept_bi()) => accepted,
        };
        match accepted {
            Ok(Ok((send, recv))) => {
                let workers = workers.clone();
                let handler = handler.clone();
                let admitted = admitted.clone();
                let notifier = fatal_tx.clone();
                let inflight = inflight.clone();
                let peer = connection.remote_id();
                streams.spawn(async move {
                    match tokio::time::timeout(
                        DEADLINE,
                        handle_stream(send, recv, workers, admitted, inflight, handler, peer),
                    )
                    .await
                    {
                        Ok(Ok(())) => {}
                        Ok(Err(failure)) if failure.fatal => {
                            let _ = notifier.send(failure.error).await;
                        }
                        Ok(Err(_)) => {}
                        // The deadline dropped the stream, which resets it for the peer.
                        Err(_) => {}
                    }
                });
            }
            Ok(Err(error)) => return Err(error.into()),
            Err(_) if streams.is_empty() => return Ok(()),
            Err(_) => continue,
        }
    }
}

/// A failure while serving one stream. `fatal` marks the cases where the peer must lose the whole
/// session (revocation, a frame that is not a request); the rest fail only this request.
struct StreamFailure {
    error: anyhow::Error,
    fatal: bool,
}

impl StreamFailure {
    fn fatal(error: impl Into<anyhow::Error>) -> Self {
        Self {
            error: error.into(),
            fatal: true,
        }
    }

    fn request(error: impl Into<anyhow::Error>) -> Self {
        Self {
            error: error.into(),
            fatal: false,
        }
    }
}

/// Serve one request stream. Bounded by the caller's deadline; a slow handler only delays its own
/// stream.
async fn handle_stream(
    mut send: SendStream,
    mut recv: RecvStream,
    workers: Arc<Semaphore>,
    admitted: PeerAdmission,
    inflight: Arc<Semaphore>,
    handler: Handler,
    peer: EndpointId,
) -> std::result::Result<(), StreamFailure> {
    // Bound the request and response frames this session buffers at once. The slot is held until
    // the response is written, so a peer that stops reading cannot pile up reply buffers either.
    let _slot = inflight
        .acquire_owned()
        .await
        .map_err(StreamFailure::request)?;
    let outcome: std::result::Result<Vec<u8>, StreamFailure> = async move {
        if !admitted(peer) {
            return Err(StreamFailure::fatal(anyhow::anyhow!(
                "peer authorization revoked"
            )));
        }
        let data = recv
            .read_to_end(MAX_FRAME)
            .await
            .map_err(StreamFailure::request)?;
        let request: ApiRequest = serde_json::from_slice(&data).map_err(StreamFailure::fatal)?;
        // A peer can stall a frame across revocation. Recheck inside the worker,
        // immediately before dispatch, as well as before accepting its bytes.
        // A short wait absorbs bursts; a sustained overload is still shed.
        let permit = tokio::time::timeout(WORKER_QUEUE, workers.clone().acquire_owned())
            .await
            .map_err(StreamFailure::request)?
            .map_err(StreamFailure::request)?;
        let response = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            if !admitted(peer) {
                return Err(StreamFailure::fatal(anyhow::anyhow!(
                    "peer authorization revoked"
                )));
            }
            Ok(handler(request))
        })
        .await
        .map_err(StreamFailure::request)??;
        let bytes = serde_json::to_vec(&response).map_err(StreamFailure::request)?;
        if bytes.len() > MAX_FRAME {
            return Err(StreamFailure::request(anyhow::anyhow!(
                "response too large"
            )));
        }
        Ok(bytes)
    }
    .await;
    let bytes = match outcome {
        Ok(bytes) => bytes,
        Err(failure) => {
            // A rejected request must not reach the peer as a clean, empty response.
            let _ = send.reset(REJECTED_CLOSE_CODE.into());
            return Err(failure);
        }
    };
    send.write_all(&bytes)
        .await
        .map_err(StreamFailure::request)?;
    send.finish().map_err(StreamFailure::request)?;
    Ok(())
}
pub async fn serve_mesh(
    endpoint: Endpoint,
    allowed: HashSet<EndpointId>,
    handler: Handler,
) -> Result<()> {
    serve_mesh_with_pairing(
        endpoint,
        Arc::new(move |id| allowed.contains(&id)),
        Arc::new(move |_, request| handler(request)),
        None,
    )
    .await
}

/// Admission is rechecked per stream, and caller identity is supplied by QUIC.
pub async fn serve_mesh_with_pairing(
    endpoint: Endpoint,
    admitted: PeerAdmission,
    handler: PeerHandler,
    pairing: Option<PairHandler>,
) -> Result<()> {
    serve_mesh_with_pairing_limited(
        endpoint,
        admitted,
        handler,
        pairing,
        Arc::new(PairRateLimiter::default_limits()),
    )
    .await
}

/// 与 [`serve_mesh_with_pairing`] 相同，但可注入配对限流器以便测试与调参。
pub async fn serve_mesh_with_pairing_limited(
    endpoint: Endpoint,
    admitted: PeerAdmission,
    handler: PeerHandler,
    pairing: Option<PairHandler>,
    pair_limiter: Arc<PairRateLimiter>,
) -> Result<()> {
    serve_mesh_with_services(
        endpoint,
        admitted,
        handler,
        pairing,
        pair_limiter,
        HashMap::new(),
    )
    .await
}

/// Extends mesh serving with authenticated, ALPN-specific connection handlers.
pub async fn serve_mesh_with_services(
    endpoint: Endpoint,
    admitted: PeerAdmission,
    handler: PeerHandler,
    pairing: Option<PairHandler>,
    pair_limiter: Arc<PairRateLimiter>,
    services: HashMap<&'static [u8], ServiceHandler>,
) -> Result<()> {
    let permits = Arc::new(Semaphore::new(32));
    let workers = Arc::new(Semaphore::new(32));
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            Some(_)=tasks.join_next(), if !tasks.is_empty()=>{},
            incoming=endpoint.accept()=>{let Some(incoming)=incoming else{break;};let Ok(permit)=permits.clone().try_acquire_owned() else{incoming.refuse();continue;};let admitted=admitted.clone();let handler=handler.clone();let workers=workers.clone();let pairing=pairing.clone();let limiter=pair_limiter.clone();let services=services.clone();
                tasks.spawn(async move {
                    let _permit=permit;
                    let Ok(Ok(connection)) = tokio::time::timeout(DEADLINE, incoming).await else {return;};
                    if connection.alpn() == PAIR_ALPN {
                        if let Some(pairing) = pairing {
                            // 配对尝试先过按来源限流，超限直接拒绝，不进入兑换逻辑。
                            if !limiter.allow(connection.remote_id()).await {
                                connection.close(REJECTED_CLOSE_CODE.into(), b"pairing rate limited");
                                return;
                            }
                            if serve_pairing(&connection, workers, pairing).await.is_err() {
                                connection.close(REJECTED_CLOSE_CODE.into(), b"pairing rejected");
                                return;
                            }
                        } else {
                            connection.close(REJECTED_CLOSE_CODE.into(), b"pairing disabled");
                            return;
                        }
                    } else if let Some(service) = services.get(connection.alpn()).cloned() {
                        if !admitted(connection.remote_id()) {
                            connection.close(REJECTED_CLOSE_CODE.into(), b"unpaired peer");
                            return;
                        }
                        service(connection.clone()).await;
                    } else if connection.alpn() == ALPN && admitted(connection.remote_id()) {
                        let peer = connection.remote_id();
                        if serve_connection(&connection, workers, Arc::new(move |r| handler(peer, r)), admitted).await.is_err() {
                            connection.close(REJECTED_CLOSE_CODE.into(), b"control request rejected");
                            return;
                        }
                    } else {
                        connection.close(REJECTED_CLOSE_CODE.into(), b"unpaired peer");
                        return;
                    }
                    connection.close(0u32.into(), b"session ended");
                });
            }
        }
    }
    tasks.abort_all();
    while tasks.join_next().await.is_some() {}
    Ok(())
}

async fn serve_pairing(
    connection: &Connection,
    workers: Arc<Semaphore>,
    handler: PairHandler,
) -> Result<()> {
    tokio::time::timeout(PAIR_DEADLINE, async {
        let (mut send, mut recv) = connection.accept_bi().await?;
        let bytes = recv.read_to_end(MAX_PAIR_FRAME).await?;
        let request = serde_json::from_slice(&bytes)?;
        let permit = workers.try_acquire_owned().context("pairing busy")?;
        let peer = connection.remote_id();
        let response = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            handler(peer, request)
        })
        .await?;
        let bytes = serde_json::to_vec(&response)?;
        ensure!(bytes.len() <= MAX_PAIR_FRAME, "pair response too large");
        send.write_all(&bytes).await?;
        send.finish()?;
        // Wait for transport acknowledgement before closing this one-shot session.
        send.stopped().await?;
        Ok::<_, anyhow::Error>(())
    })
    .await
    .context("pairing deadline exceeded")?
}

pub async fn pair_call(
    endpoint: &Endpoint,
    addr: EndpointAddr,
    request: &cet_api::PairRequest,
) -> Result<cet_api::CmdResult> {
    let bytes = serde_json::to_vec(request)?;
    ensure!(bytes.len() <= MAX_PAIR_FRAME, "pairing request too large");
    tokio::time::timeout(DEADLINE, async {
        let connection = endpoint.connect(addr, PAIR_ALPN).await?;
        // Close even when the outer deadline or caller cancels this future.
        struct ClosePairSession(Connection);
        impl Drop for ClosePairSession {
            fn drop(&mut self) {
                self.0.close(0u32.into(), b"pairing finished");
            }
        }
        let _session = ClosePairSession(connection.clone());
        let result = tokio::time::timeout(PAIR_DEADLINE, async {
            let (mut send, mut recv) = connection.open_bi().await?;
            send.write_all(&bytes).await?;
            send.finish()?;
            let bytes = recv.read_to_end(MAX_PAIR_FRAME).await?;
            Ok(serde_json::from_slice(&bytes)?)
        })
        .await
        .context("pairing stream deadline exceeded");
        result?
    })
    .await
    .context("pairing RPC deadline exceeded")?
}
/// Loopback only. LAN/WAN use authenticated encrypted QUIC instead of plaintext TCP.
pub async fn serve_local(listener: tokio::net::TcpListener, handler: Handler) -> Result<()> {
    ensure!(
        listener.local_addr()?.ip().is_loopback(),
        "local RPC must bind loopback"
    );
    let permits = Arc::new(Semaphore::new(32));
    let workers = Arc::new(Semaphore::new(32));
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            Some(_)=tasks.join_next(),if !tasks.is_empty()=>{},
            accepted=listener.accept()=>{let (mut stream,_)=accepted?;let Ok(permit)=permits.clone().try_acquire_owned() else{continue;};let handler=handler.clone();let workers=workers.clone();
                tasks.spawn(async move {let _permit=permit;let _=tokio::time::timeout(DEADLINE,async move {
                    let len=stream.read_u32().await? as usize;ensure!((1..=MAX_FRAME).contains(&len),"invalid frame size");
                    let mut buf=vec![0;len];stream.read_exact(&mut buf).await?;let request=serde_json::from_slice(&buf)?;
                    let response=dispatch_bounded(workers,handler,request).await?;let bytes=serde_json::to_vec(&response)?;ensure!(bytes.len()<=MAX_FRAME,"response too large");
                    stream.write_u32(bytes.len() as u32).await?;stream.write_all(&bytes).await?;stream.shutdown().await?;Ok::<_,anyhow::Error>(())
                }).await;});
            }
        }
    }
}
pub fn local_call(addr: SocketAddr, request: &ApiRequest) -> Result<ApiResponse> {
    ensure!(
        addr.ip().is_loopback(),
        "plaintext RPC is restricted to loopback"
    );
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(5))?;
    stream.set_read_timeout(Some(DEADLINE))?;
    stream.set_write_timeout(Some(DEADLINE))?;
    let bytes = serde_json::to_vec(request)?;
    ensure!(bytes.len() <= MAX_FRAME, "request too large");
    stream.write_all(&(bytes.len() as u32).to_be_bytes())?;
    stream.write_all(&bytes)?;
    let mut header = [0; 4];
    stream.read_exact(&mut header)?;
    let len = u32::from_be_bytes(header) as usize;
    ensure!((1..=MAX_FRAME).contains(&len), "invalid response length");
    let mut bytes = vec![0; len];
    stream.read_exact(&mut bytes)?;
    let response: ApiResponse = serde_json::from_slice(&bytes)?;
    ensure!(response.id == request.id, "response id mismatch");
    Ok(response)
}
#[cfg(test)]
mod tests {
    use super::*;
    use cet_api::{ApiAction, CmdResult, Query};
    #[tokio::test]
    async fn cancelled_rpc_does_not_release_running_worker_capacity() {
        let workers = Arc::new(Semaphore::new(1));
        let entered = Arc::new(tokio::sync::Notify::new());
        let signal = entered.clone();
        let (release, wait) = std::sync::mpsc::channel();
        let wait = std::sync::Mutex::new(wait);
        let handler: Handler = Arc::new(move |r| {
            signal.notify_one();
            wait.lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(5))
                .unwrap();
            ApiResponse {
                id: r.id,
                result: CmdResult::ok_with(serde_json::json!({})),
            }
        });
        let request = || ApiRequest {
            id: "capacity".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        };
        let task = tokio::spawn(dispatch_bounded(
            workers.clone(),
            handler.clone(),
            request(),
        ));
        tokio::time::timeout(Duration::from_secs(5), entered.notified())
            .await
            .unwrap();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        assert_eq!(workers.available_permits(), 0);
        assert!(
            dispatch_bounded(workers.clone(), handler, request())
                .await
                .is_err()
        );
        release.send(()).unwrap();
        let _permit = tokio::time::timeout(Duration::from_secs(5), workers.acquire())
            .await
            .unwrap()
            .unwrap();
    }
    #[tokio::test]
    async fn real_quic_roundtrip_and_unpaired_rejection() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let addr = server.addr();
        let handler: Handler = Arc::new(|r| ApiResponse {
            id: r.id,
            result: CmdResult::ok_with(serde_json::json!({"real_quic":true})),
        });
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            handler,
        ));
        let req = ApiRequest {
            id: "test".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        };
        let response = mesh_call(&client, addr.clone(), &req).await.unwrap();
        assert!(response.result.ok);
        let persistent = MeshClient::new(client.clone());
        assert!(persistent.call(addr.clone(), &req).await.unwrap().result.ok);
        let id = persistent
            .sessions
            .lock()
            .await
            .connections
            .get(&addr.id)
            .unwrap()
            .stable_id();
        assert!(persistent.call(addr.clone(), &req).await.unwrap().result.ok);
        assert_eq!(
            persistent
                .sessions
                .lock()
                .await
                .connections
                .get(&addr.id)
                .unwrap()
                .stable_id(),
            id
        );
        persistent.disconnect().await;
        assert!(persistent.call(addr.clone(), &req).await.unwrap().result.ok);
        assert_ne!(
            persistent
                .sessions
                .lock()
                .await
                .connections
                .get(&addr.id)
                .unwrap()
                .stable_id(),
            id
        );
        persistent.disconnect().await;
        let stranger = bind_mesh(SecretKey::generate(), None).await.unwrap();
        assert!(mesh_call(&stranger, addr, &req).await.is_err());
        stranger.close().await;
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    /// One connection carries many streams. A request that takes a long time in the handler must
    /// not hold up an unrelated request that arrives later on the same session.
    #[tokio::test]
    async fn a_slow_request_does_not_block_another_on_the_same_session() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(|r: ApiRequest| {
                if r.id.starts_with("slow") {
                    std::thread::sleep(Duration::from_millis(800));
                }
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
        ));
        let persistent = MeshClient::new(client.clone());
        let addr = server.addr();
        persistent
            .call(addr.clone(), &query_request("warm"))
            .await
            .unwrap();
        let slow_request = query_request("slow");
        let fast_request = query_request("fast");
        let slow = persistent.call(addr.clone(), &slow_request);
        let fast = async {
            tokio::time::sleep(Duration::from_millis(150)).await;
            let started = std::time::Instant::now();
            let answer = persistent.call(addr.clone(), &fast_request).await;
            (answer, started.elapsed())
        };
        let (slow, (fast, fast_elapsed)) = tokio::join!(slow, fast);
        slow.unwrap();
        fast.unwrap();
        assert!(
            fast_elapsed < Duration::from_millis(400),
            "the fast request waited {fast_elapsed:?} behind the slow one"
        );
        persistent.disconnect().await;
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    /// A brief burst above the client's in-flight limit must queue, not fail.
    #[tokio::test]
    async fn a_burst_above_the_client_limit_is_queued_not_rejected() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(|r: ApiRequest| {
                std::thread::sleep(Duration::from_millis(100));
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
        ));
        let persistent = Arc::new(MeshClient::new(client.clone()));
        let addr = server.addr();
        let mut calls = tokio::task::JoinSet::new();
        for index in 0..20 {
            let persistent = persistent.clone();
            let addr = addr.clone();
            calls.spawn(async move {
                let request = query_request(&format!("burst-{index}"));
                persistent.call(addr, &request).await
            });
        }
        while let Some(result) = calls.join_next().await {
            assert!(result.unwrap().is_ok(), "a queued request was rejected");
        }
        persistent.disconnect().await;
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    /// A batch is sent in one go: the client pays one round trip for the whole batch and gets the
    /// answers back in request order. Chunked reads depend on this.
    #[tokio::test]
    async fn a_batch_pays_one_round_trip_for_several_requests() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(|r: ApiRequest| {
                std::thread::sleep(Duration::from_millis(80));
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
        ));
        let persistent = MeshClient::new(client.clone());
        let addr = server.addr();
        let requests: Vec<ApiRequest> = (0..8)
            .map(|index| query_request(&format!("batch-{index}")))
            .collect();
        let started = std::time::Instant::now();
        let responses = persistent.call_many(addr.clone(), &requests).await.unwrap();
        let elapsed = started.elapsed();
        assert_eq!(responses.len(), requests.len());
        for (response, request) in responses.iter().zip(&requests) {
            assert_eq!(
                response.id, request.id,
                "batch results came back out of order"
            );
        }
        assert!(
            elapsed < Duration::from_millis(400),
            "the batch took {elapsed:?}; it did not pipeline"
        );
        persistent.disconnect().await;
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    /// One session serves several requests at once but never more than its stream bound, which is
    /// what keeps the request frames a single peer can buffer bounded.
    #[tokio::test]
    async fn one_session_serves_at_most_the_stream_limit_at_once() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let running = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let counter = running.clone();
        let highest = peak.clone();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(move |r: ApiRequest| {
                let now = counter.fetch_add(1, Ordering::SeqCst) + 1;
                highest.fetch_max(now, Ordering::SeqCst);
                std::thread::sleep(Duration::from_millis(150));
                counter.fetch_sub(1, Ordering::SeqCst);
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
        ));
        let connection = client.connect(server.addr(), ALPN).await.unwrap();
        let frame = serde_json::to_vec(&query_request("stream")).unwrap();
        let mut replies = Vec::new();
        for _ in 0..20 {
            let (mut send, recv) = connection.open_bi().await.unwrap();
            send.write_all(&frame).await.unwrap();
            send.finish().unwrap();
            replies.push(recv);
        }
        for mut recv in replies {
            recv.read_to_end(MAX_FRAME).await.unwrap();
        }
        let peak = peak.load(Ordering::SeqCst);
        assert!(peak <= MAX_SESSION_STREAMS, "session ran {peak} at once");
        assert!(
            peak > 1,
            "requests were serialized, so the bound was not exercised"
        );
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    /// An endpoint that accepts connections, reads the first request stream of each, and then drops
    /// the connection without answering: a peer whose session died while the client still holds it.
    /// Counts the connections and the request streams it saw.
    async fn dying_peer() -> (
        Endpoint,
        Arc<std::sync::atomic::AtomicUsize>,
        tokio::task::JoinHandle<()>,
    ) {
        let endpoint = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let streams = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let seen = streams.clone();
        let accepting = endpoint.clone();
        let task = tokio::spawn(async move {
            while let Some(incoming) = accepting.accept().await {
                let seen = seen.clone();
                tokio::spawn(async move {
                    let Ok(connection) = incoming.await else {
                        return;
                    };
                    if connection.accept_bi().await.is_ok() {
                        seen.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    }
                    connection.close(7u32.into(), b"gone");
                });
            }
        });
        (endpoint, streams, task)
    }

    fn query_request(id: &str) -> ApiRequest {
        ApiRequest {
            id: id.into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        }
    }

    #[tokio::test]
    async fn concurrent_first_calls_use_one_authenticated_handshake() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let endpoint = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = MeshClient::new(endpoint.clone());
        let peer = server.addr();
        let start = Arc::new(tokio::sync::Barrier::new(9));
        let mut callers = tokio::task::JoinSet::new();
        for _ in 0..8 {
            let (client, peer, start) = (client.clone(), peer.clone(), start.clone());
            callers.spawn(async move {
                start.wait().await;
                client.session(peer).await.unwrap().0
            });
        }
        start.wait().await;
        let first = tokio::time::timeout(Duration::from_secs(5), server.accept())
            .await
            .unwrap()
            .unwrap();
        // All callers enter the cold cache while the server is still waiting
        // to finish the first handshake.
        let incoming = first.await.unwrap();
        let duplicate = tokio::time::timeout(Duration::from_millis(150), server.accept())
            .await
            .ok()
            .flatten();
        assert!(
            duplicate.is_none(),
            "one peer received duplicate initial handshakes"
        );
        let mut id = None;
        while let Some(caller) = callers.join_next().await {
            let connection = caller.unwrap();
            assert_eq!(
                *id.get_or_insert(connection.stable_id()),
                connection.stable_id()
            );
        }
        client.disconnect().await;
        drop(incoming);
        endpoint.close().await;
        server.close().await;
    }

    #[tokio::test]
    async fn a_session_that_died_unnoticed_is_replaced_and_the_request_still_succeeds() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let (dying, streams, dying_task) = dying_peer().await;
        let served = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = served.clone();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(move |r| {
                counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
        ));
        let persistent = MeshClient::new(client.clone());
        // The cached session for `server` is really a connection to a peer that is gone.
        let doomed = client.connect(dying.addr(), ALPN).await.unwrap();
        persistent
            .sessions
            .lock()
            .await
            .connections
            .insert(server.id(), doomed);

        let response = persistent
            .call(server.addr(), &query_request("after-restart"))
            .await
            .expect("one stale session must not fail the call");
        assert!(response.result.ok);
        assert_eq!(
            streams.load(std::sync::atomic::Ordering::SeqCst),
            1,
            "the dead session was tried once"
        );
        assert_eq!(
            served.load(std::sync::atomic::Ordering::SeqCst),
            1,
            "and the real server got the request once"
        );

        persistent.disconnect().await;
        dying_task.abort();
        client.close().await;
        server.close().await;
        dying.close().await;
        task.abort();
    }

    #[tokio::test]
    async fn a_request_that_cannot_be_replayed_safely_is_not_retried() {
        use cet_api::{Command, InputEvent, RemoteInputRequest};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let (dying, _streams, dying_task) = dying_peer().await;
        let served = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = served.clone();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(move |r| {
                counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
        ));
        let persistent = MeshClient::new(client.clone());
        let doomed = client.connect(dying.addr(), ALPN).await.unwrap();
        persistent
            .sessions
            .lock()
            .await
            .connections
            .insert(server.id(), doomed);
        // Remote input has no completion record in the core, so a second send could click twice.
        let input = ApiRequest {
            id: "click".into(),
            token: "test".into(),
            action: ApiAction::Command {
                command: Command::RemoteInput {
                    request: RemoteInputRequest {
                        session_id: "session-1".into(),
                        events: vec![InputEvent::Key {
                            key: "a".into(),
                            pressed: true,
                        }],
                    },
                },
            },
        };
        assert!(persistent.call(server.addr(), &input).await.is_err());
        assert_eq!(
            served.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "nothing was replayed"
        );

        persistent.disconnect().await;
        dying_task.abort();
        client.close().await;
        server.close().await;
        dying.close().await;
        task.abort();
    }

    #[tokio::test]
    async fn a_failure_on_a_fresh_session_is_reported_without_a_second_attempt() {
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let (dying, streams, dying_task) = dying_peer().await;
        let persistent = MeshClient::new(client.clone());
        assert!(
            persistent
                .call(dying.addr(), &query_request("fresh"))
                .await
                .is_err()
        );
        assert_eq!(
            streams.load(std::sync::atomic::Ordering::SeqCst),
            1,
            "a new session is not retried"
        );
        persistent.disconnect().await;
        dying_task.abort();
        client.close().await;
        dying.close().await;
    }

    #[tokio::test]
    async fn an_error_answer_from_the_peer_is_returned_not_retried() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let served = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = served.clone();
        let task = tokio::spawn(serve_mesh(
            server.clone(),
            HashSet::from([client.id()]),
            Arc::new(move |r| {
                counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                ApiResponse {
                    id: r.id,
                    result: CmdResult::err("forbidden", "no"),
                }
            }),
        ));
        let persistent = MeshClient::new(client.clone());
        // Warm the session so a retry would be allowed if the answer were treated as a transport failure.
        persistent
            .call(server.addr(), &query_request("one"))
            .await
            .unwrap();
        let answer = persistent
            .call(server.addr(), &query_request("two"))
            .await
            .unwrap();
        assert!(!answer.result.ok);
        assert_eq!(served.load(std::sync::atomic::Ordering::SeqCst), 2);
        persistent.disconnect().await;
        client.close().await;
        server.close().await;
        task.abort();
    }

    #[tokio::test]
    async fn persistent_client_keeps_independent_sessions_for_multiple_peers() {
        let first = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let second = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let first_task = tokio::spawn(serve_mesh(
            first.clone(),
            HashSet::from([client.id()]),
            Arc::new(|r| ApiResponse {
                id: r.id,
                result: CmdResult::ok_with(serde_json::json!({"peer":"first"})),
            }),
        ));
        let second_task = tokio::spawn(serve_mesh(
            second.clone(),
            HashSet::from([client.id()]),
            Arc::new(|r| ApiResponse {
                id: r.id,
                result: CmdResult::ok_with(serde_json::json!({"peer":"second"})),
            }),
        ));
        let persistent = MeshClient::new(client.clone());
        let request = |id: &str| ApiRequest {
            id: id.into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        };
        assert_eq!(
            persistent
                .call(first.addr(), &request("first"))
                .await
                .unwrap()
                .result
                .data
                .unwrap()["peer"],
            "first"
        );
        assert_eq!(
            persistent
                .call(second.addr(), &request("second"))
                .await
                .unwrap()
                .result
                .data
                .unwrap()["peer"],
            "second"
        );
        assert_eq!(persistent.sessions.lock().await.connections.len(), 2);
        persistent.disconnect_peer(first.id()).await;
        assert!(
            !persistent
                .sessions
                .lock()
                .await
                .connections
                .contains_key(&first.id())
        );
        assert!(
            persistent
                .sessions
                .lock()
                .await
                .connections
                .contains_key(&second.id())
        );
        persistent.disconnect().await;
        client.close().await;
        first.close().await;
        second.close().await;
        first_task.await.unwrap().unwrap();
        second_task.await.unwrap().unwrap();
    }
    #[tokio::test]
    async fn dynamic_admission_revokes_existing_quic_session() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let allowed = Arc::new(AtomicBool::new(true));
        let check = allowed.clone();
        let client_id = client.id();
        let task = tokio::spawn(serve_mesh_with_pairing(
            server.clone(),
            Arc::new(move |id| id == client_id && check.load(Ordering::SeqCst)),
            Arc::new(move |id, r| {
                assert_eq!(id, client_id);
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
            None,
        ));
        let persistent = MeshClient::new(client.clone());
        let req = ApiRequest {
            id: "revocation".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        };
        assert!(
            persistent
                .call(server.addr(), &req)
                .await
                .unwrap()
                .result
                .ok
        );
        allowed.store(false, Ordering::SeqCst);
        assert!(persistent.call(server.addr(), &req).await.is_err());
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn revoked_existing_session_reports_rejection_close_code() {
        use iroh::endpoint::ConnectionError;
        use std::sync::atomic::{AtomicBool, Ordering};

        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let allowed = Arc::new(AtomicBool::new(true));
        let check = allowed.clone();
        let client_id = client.id();
        let task = tokio::spawn(serve_mesh_with_pairing(
            server.clone(),
            Arc::new(move |id| id == client_id && check.load(Ordering::SeqCst)),
            Arc::new(move |id, request| {
                assert_eq!(id, client_id);
                ApiResponse {
                    id: request.id,
                    result: CmdResult::ok(),
                }
            }),
            None,
        ));
        let connection = client.connect(server.addr(), ALPN).await.unwrap();
        let request = ApiRequest {
            id: "revocation-close".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        };
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        send.write_all(&serde_json::to_vec(&request).unwrap())
            .await
            .unwrap();
        send.finish().unwrap();
        let response = recv.read_to_end(MAX_FRAME).await.unwrap();
        assert!(
            serde_json::from_slice::<ApiResponse>(&response)
                .unwrap()
                .result
                .ok
        );

        allowed.store(false, Ordering::SeqCst);
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        send.write_all(&serde_json::to_vec(&request).unwrap())
            .await
            .unwrap();
        send.finish().unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(5), recv.read_to_end(MAX_FRAME))
                .await
                .unwrap()
                .is_err()
        );
        let close = tokio::time::timeout(Duration::from_secs(5), connection.closed())
            .await
            .unwrap();
        assert!(matches!(
            close,
            ConnectionError::ApplicationClosed(reason)
                if reason.error_code == REJECTED_CLOSE_CODE.into()
        ));

        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn revocation_while_reading_a_stream_prevents_handler_execution() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let allowed = Arc::new(AtomicBool::new(true));
        let check = allowed.clone();
        let checked_stream = Arc::new(tokio::sync::Notify::new());
        let signal = checked_stream.clone();
        let checks = AtomicUsize::new(0);
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let task = tokio::spawn(serve_mesh_with_pairing(
            server.clone(),
            Arc::new(move |_| {
                let result = check.load(Ordering::SeqCst);
                if checks.fetch_add(1, Ordering::SeqCst) == 1 {
                    signal.notify_one();
                }
                result
            }),
            Arc::new(move |_, r| {
                count.fetch_add(1, Ordering::SeqCst);
                ApiResponse {
                    id: r.id,
                    result: CmdResult::ok(),
                }
            }),
            None,
        ));
        let connection = client.connect(server.addr(), ALPN).await.unwrap();
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        let request = serde_json::to_vec(&ApiRequest {
            id: "stalled".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        })
        .unwrap();
        send.write_all(&request[..1]).await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), checked_stream.notified())
            .await
            .unwrap();
        allowed.store(false, Ordering::SeqCst);
        send.write_all(&request[1..]).await.unwrap();
        send.finish().unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(5), recv.read_to_end(MAX_FRAME))
                .await
                .unwrap()
                .is_err()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    fn pairing_request() -> cet_api::PairRequest {
        cet_api::PairRequest {
            invitation_id: "pair-test".into(),
            secret: "ab".repeat(32),
            token: "cd".repeat(32),
            short_code: None,
        }
    }

    #[tokio::test]
    async fn pairing_frames_are_bounded_strict_and_separate_from_control() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let client_id = client.id();
        // 本测试关注帧边界与 ALPN 隔离，注入宽松限流以排除限流干扰。
        let task = tokio::spawn(serve_mesh_with_pairing_limited(
            server.clone(),
            Arc::new(|_| false),
            Arc::new(|_, _| panic!("unpaired client reached control handler")),
            Some(Arc::new(move |peer, _| {
                assert_eq!(peer, client_id);
                count.fetch_add(1, Ordering::SeqCst);
                CmdResult::ok()
            })),
            Arc::new(PairRateLimiter::new(Duration::from_secs(60), 1000)),
        ));
        let valid = serde_json::to_vec(&pairing_request()).unwrap();
        let mut extra_field = serde_json::to_value(pairing_request()).unwrap();
        extra_field["action"] = serde_json::json!({"type":"recall_all"});
        let mut concatenated = valid.clone();
        concatenated.extend_from_slice(&valid);
        let mut duplicate = valid[..valid.len() - 1].to_vec();
        duplicate.extend_from_slice(b",\"token\":\"duplicate\"}");
        let control = ApiRequest {
            id: "wrong-protocol".into(),
            token: "test".into(),
            action: ApiAction::Query { query: Query::Info },
        };
        for bytes in [
            Vec::new(),
            b"{".to_vec(),
            vec![0xff],
            vec![b' '; MAX_PAIR_FRAME + 1],
            serde_json::to_vec(&extra_field).unwrap(),
            concatenated,
            duplicate,
            serde_json::to_vec(&control).unwrap(),
        ] {
            let connection = client.connect(server.addr(), PAIR_ALPN).await.unwrap();
            let (mut send, mut recv) = connection.open_bi().await.unwrap();
            send.write_all(&bytes).await.unwrap();
            send.finish().unwrap();
            assert!(
                tokio::time::timeout(Duration::from_secs(5), recv.read_to_end(MAX_PAIR_FRAME))
                    .await
                    .unwrap()
                    .is_err()
            );
            connection.close(0u32.into(), b"invalid frame test ended");
        }
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert!(mesh_call(&client, server.addr(), &control).await.is_err());
        assert!(
            pair_call(&client, server.addr(), &pairing_request())
                .await
                .unwrap()
                .ok
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn pairing_session_dispatches_only_one_stream() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let task = tokio::spawn(serve_mesh_with_pairing(
            server.clone(),
            Arc::new(|_| false),
            Arc::new(|_, _| panic!("unexpected control handler")),
            Some(Arc::new(move |_, _| {
                count.fetch_add(1, Ordering::SeqCst);
                CmdResult::ok()
            })),
        ));
        let connection = client.connect(server.addr(), PAIR_ALPN).await.unwrap();
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        let bytes = serde_json::to_vec(&pairing_request()).unwrap();
        send.write_all(&bytes).await.unwrap();
        let (mut second_send, mut second_recv) = connection.open_bi().await.unwrap();
        second_send.write_all(&bytes).await.unwrap();
        second_send.finish().unwrap();
        send.finish().unwrap();
        let response = recv.read_to_end(MAX_PAIR_FRAME).await.unwrap();
        assert!(serde_json::from_slice::<CmdResult>(&response).unwrap().ok);
        assert!(
            tokio::time::timeout(
                Duration::from_secs(5),
                second_recv.read_to_end(MAX_PAIR_FRAME)
            )
            .await
            .unwrap()
            .is_err()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn pairing_rejects_oversized_responses_and_times_out_stalled_frames() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let task = tokio::spawn(serve_mesh_with_pairing(
            server.clone(),
            Arc::new(|_| false),
            Arc::new(|_, _| panic!("unexpected control handler")),
            Some(Arc::new(move |_, _| {
                count.fetch_add(1, Ordering::SeqCst);
                CmdResult::ok_with(serde_json::json!({"oversized":"x".repeat(MAX_PAIR_FRAME)}))
            })),
        ));
        assert!(
            pair_call(&client, server.addr(), &pairing_request())
                .await
                .is_err()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let connection = client.connect(server.addr(), PAIR_ALPN).await.unwrap();
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        send.write_all(b"{").await.unwrap();
        assert!(
            tokio::time::timeout(
                PAIR_DEADLINE + Duration::from_secs(2),
                recv.read_to_end(MAX_PAIR_FRAME)
            )
            .await
            .unwrap()
            .is_err()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        client.close().await;
        server.close().await;
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn pairing_client_timeout_closes_the_connection() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let accept = server.clone();
        let task = tokio::spawn(async move {
            let connection = accept.accept().await.unwrap().await.unwrap();
            let (_send, mut recv) = connection.accept_bi().await.unwrap();
            recv.read_to_end(MAX_PAIR_FRAME).await.unwrap();
            tokio::time::timeout(PAIR_DEADLINE + Duration::from_secs(2), connection.closed())
                .await
                .unwrap();
        });
        assert!(
            pair_call(&client, server.addr(), &pairing_request())
                .await
                .is_err()
        );
        task.await.unwrap();
        client.close().await;
        server.close().await;
    }

    #[tokio::test]
    async fn cancelled_pairing_closes_the_connection_without_replaying() {
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let entered = Arc::new(tokio::sync::Notify::new());
        let signal = entered.clone();
        let accept = server.clone();
        let task = tokio::spawn(async move {
            let connection = accept.accept().await.unwrap().await.unwrap();
            let (_send, mut recv) = connection.accept_bi().await.unwrap();
            recv.read_to_end(MAX_PAIR_FRAME).await.unwrap();
            signal.notify_one();
            tokio::time::timeout(Duration::from_secs(2), connection.closed())
                .await
                .unwrap();
        });
        let endpoint = client.clone();
        let address = server.addr();
        let call =
            tokio::spawn(async move { pair_call(&endpoint, address, &pairing_request()).await });
        tokio::time::timeout(Duration::from_secs(5), entered.notified())
            .await
            .unwrap();
        call.abort();
        assert!(call.await.unwrap_err().is_cancelled());
        task.await.unwrap();
        client.close().await;
        server.close().await;
    }
    #[tokio::test]
    async fn lost_response_does_not_replay_request() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let endpoint = bind_mesh(SecretKey::generate(), None).await.unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let server_clone = server.clone();
        let task = tokio::spawn(async move {
            let connection = server_clone.accept().await.unwrap().await.unwrap();
            let (mut send, mut recv) = connection.accept_bi().await.unwrap();
            let warmup: ApiRequest =
                serde_json::from_slice(&recv.read_to_end(MAX_FRAME).await.unwrap()).unwrap();
            send.write_all(
                &serde_json::to_vec(&ApiResponse {
                    id: warmup.id,
                    result: CmdResult::ok(),
                })
                .unwrap(),
            )
            .await
            .unwrap();
            send.finish().unwrap();
            let (_, mut recv) = connection.accept_bi().await.unwrap();
            let bytes = recv.read_to_end(MAX_FRAME).await.unwrap();
            let request: ApiRequest = serde_json::from_slice(&bytes).unwrap();
            assert!(matches!(request.action, ApiAction::Command { .. }));
            count.fetch_add(1, Ordering::SeqCst);
            connection.close(1u32.into(), b"response lost after commit");
        });
        let client = MeshClient::new(endpoint.clone());
        let peer = server.addr();
        assert!(
            client
                .call(peer.clone(), &query_request("warmup"))
                .await
                .unwrap()
                .result
                .ok
        );
        let request = ApiRequest {
            id: "once".into(),
            token: "test".into(),
            action: ApiAction::Command {
                command: cet_api::Command::RecallAll,
            },
        };
        assert!(client.call_once(peer, &request).await.is_err());
        task.await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        assert!(client.sessions.lock().await.connections.is_empty());
        endpoint.close().await;
        server.close().await;
    }
    #[test]
    fn plaintext_client_rejects_non_loopback() {
        let req = ApiRequest {
            id: "x".into(),
            token: String::new(),
            action: ApiAction::Query { query: Query::Info },
        };
        assert!(local_call("192.0.2.1:7777".parse().unwrap(), &req).is_err());
    }

    fn peer() -> EndpointId {
        SecretKey::generate().public()
    }

    #[tokio::test]
    async fn pair_rate_limiter_allows_within_window_then_blocks() {
        // 极短窗口与低上限便于测试，不影响默认配置。
        let limiter = PairRateLimiter::new(Duration::from_millis(50), 3);
        let p = peer();
        for i in 0..3 {
            assert!(limiter.allow(p).await, "attempt {i} should pass");
        }
        // 第 4 次超限：被拒并进入退避。
        assert!(!limiter.allow(p).await);
        // 退避期内持续拒绝（基础退避 60s，远超测试时长）。
        assert!(!limiter.allow(p).await);
    }

    #[tokio::test]
    async fn pair_rate_limiter_is_per_source() {
        let limiter = PairRateLimiter::new(Duration::from_millis(50), 1);
        let a = peer();
        let b = peer();
        assert!(limiter.allow(a).await);
        assert!(!limiter.allow(a).await);
        // 另一个来源不受 a 的影响。
        assert!(limiter.allow(b).await);
    }

    #[tokio::test]
    async fn pair_rate_limiter_recovers_after_window() {
        // 窗口极短且退避由 strikes 决定，第一条 strikes 用到 1 → 60s；
        // 这里直接验证窗口内计数，不触发退避路径。
        let limiter = PairRateLimiter::new(Duration::from_millis(30), 2);
        let p = peer();
        assert!(limiter.allow(p).await);
        assert!(limiter.allow(p).await);
        tokio::time::sleep(Duration::from_millis(50)).await;
        // 新窗口重置计数，重新允许。
        assert!(limiter.allow(p).await);
    }

    #[tokio::test]
    async fn pair_rate_limiter_table_stays_bounded_under_throwaway_keys() {
        // A prober using a fresh key per attempt must not grow the table.
        let limiter = PairRateLimiter::with_capacity(Duration::from_millis(20), 5, 8);
        for _ in 0..200 {
            assert!(limiter.allow(peer()).await);
            assert!(limiter.entries.lock().await.len() <= 8);
        }
        // Expired, never-blocked entries are retired, not kept forever.
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(limiter.allow(peer()).await);
        assert_eq!(limiter.entries.lock().await.len(), 1);
    }

    #[tokio::test]
    async fn pair_rate_limiter_evicts_oldest_unblocked_when_full() {
        let limiter = PairRateLimiter::with_capacity(Duration::from_secs(3600), 5, 3);
        let first = peer();
        assert!(limiter.allow(first).await);
        for _ in 0..2 {
            assert!(limiter.allow(peer()).await);
        }
        // Full of live entries: the newest source is still admitted by evicting
        // the oldest one, and the table does not exceed its capacity.
        assert!(limiter.allow(peer()).await);
        let entries = limiter.entries.lock().await;
        assert_eq!(entries.len(), 3);
        assert!(!entries.contains_key(&first));
    }

    #[tokio::test]
    async fn pair_rate_limiter_fails_closed_when_every_slot_is_a_blocked_abuser() {
        let limiter = PairRateLimiter::with_capacity(Duration::from_secs(3600), 1, 2);
        let (a, b) = (peer(), peer());
        for p in [a, b] {
            assert!(limiter.allow(p).await);
            assert!(!limiter.allow(p).await); // now blocked
        }
        // Blocked abusers are never evicted to make room for a stranger.
        assert!(!limiter.allow(peer()).await);
        // The abusers stay blocked.
        assert!(!limiter.allow(a).await);
    }

    #[tokio::test]
    async fn pair_rate_limiter_keeps_blocked_sources_while_the_table_churns() {
        // Churn from throwaway keys must never push a blocked source out and
        // thereby reset its penalty.
        let limiter = PairRateLimiter::with_capacity(Duration::from_millis(20), 1, 4);
        let p = peer();
        assert!(limiter.allow(p).await);
        assert!(!limiter.allow(p).await);
        tokio::time::sleep(Duration::from_millis(40)).await;
        for _ in 0..4 {
            assert!(limiter.allow(peer()).await);
        }
        assert!(
            limiter
                .entries
                .lock()
                .await
                .get(&p)
                .is_some_and(|e| e.strikes == 1),
            "a blocked source must survive table churn"
        );
    }
}
