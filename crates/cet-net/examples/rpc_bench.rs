//! Where does the control RPC spend its time? Mirrors the file-transfer shape (a base64 chunk in
//! the JSON response) and reports the round-trip floor, sequential throughput by chunk size,
//! whether overlapping requests on one session raise it, and the windowed batch the CLI download
//! uses. On loopback the link is the ceiling, so the window only buys a little; the gain scales with
//! round-trip time.
//!   cargo run --release -p cet-net --example rpc_bench
use cet_api::{ApiAction, ApiRequest, ApiResponse, CmdResult, Query};
use cet_net::{Endpoint, MeshClient, SecretKey, bind_mesh, serve_mesh};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

const TOTAL_BYTES: u64 = 32 * 1024 * 1024;

fn chunk_size(request: &ApiRequest) -> usize {
    request
        .id
        .rsplit('-')
        .next()
        .and_then(|size| size.parse().ok())
        .unwrap_or(0)
}

/// A response the size of a real chunk reply: base64 expands by 4/3 and JSON adds a little.
fn chunk_reply(request: ApiRequest) -> ApiResponse {
    let bytes = chunk_size(&request);
    let data = "A".repeat(bytes.div_ceil(3) * 4);
    ApiResponse {
        id: request.id,
        result: CmdResult::ok_with(serde_json::json!({
            "offset": 0,
            "size_bytes": bytes,
            "eof": false,
            "data_base64": data,
        })),
    }
}

fn request(id: String) -> ApiRequest {
    ApiRequest {
        id,
        token: "bench".into(),
        action: ApiAction::Query { query: Query::Info },
    }
}

fn serve(server: &Endpoint, client: &Endpoint) -> tokio::task::JoinHandle<anyhow::Result<()>> {
    tokio::spawn(serve_mesh(
        server.clone(),
        HashSet::from([client.id()]),
        Arc::new(chunk_reply),
    ))
}

async fn round_trip_floor(client: &MeshClient, addr: cet_net::EndpointAddr) -> Duration {
    for _ in 0..5 {
        client
            .call(addr.clone(), &request("warm-0".into()))
            .await
            .unwrap();
    }
    let runs = 200;
    let started = Instant::now();
    for index in 0..runs {
        client
            .call(addr.clone(), &request(format!("floor-{index}-16")))
            .await
            .unwrap();
    }
    started.elapsed() / runs
}

async fn sequential(client: Arc<MeshClient>, addr: cet_net::EndpointAddr, chunk: usize) -> f64 {
    let calls = TOTAL_BYTES.div_ceil(chunk as u64);
    let started = Instant::now();
    for index in 0..calls {
        client
            .call(addr.clone(), &request(format!("seq-{index}-{chunk}")))
            .await
            .unwrap();
    }
    let seconds = started.elapsed().as_secs_f64();
    TOTAL_BYTES as f64 / 1048576.0 / seconds
}

async fn concurrent(
    client: Arc<MeshClient>,
    addr: cet_net::EndpointAddr,
    chunk: usize,
    in_flight: usize,
) -> f64 {
    let calls = TOTAL_BYTES.div_ceil(chunk as u64);
    let started = Instant::now();
    let mut tasks = tokio::task::JoinSet::new();
    for index in 0..calls {
        let client = client.clone();
        let addr = addr.clone();
        tasks.spawn(async move {
            client
                .call(addr, &request(format!("par-{index}-{chunk}")))
                .await
        });
        if tasks.len() >= in_flight {
            tasks.join_next().await.unwrap().unwrap().unwrap();
        }
    }
    while let Some(result) = tasks.join_next().await {
        result.unwrap().unwrap();
    }
    let seconds = started.elapsed().as_secs_f64();
    TOTAL_BYTES as f64 / 1048576.0 / seconds
}

/// The download shape: a window of chunk reads per round trip, as the CLI now fetches them.
async fn windowed(
    client: &MeshClient,
    addr: cet_net::EndpointAddr,
    chunk: usize,
    window: usize,
) -> f64 {
    let calls = TOTAL_BYTES.div_ceil(chunk as u64);
    let started = Instant::now();
    let mut index = 0;
    while index < calls {
        let end = (index + window as u64).min(calls);
        let batch: Vec<ApiRequest> = (index..end)
            .map(|index| request(format!("win-{index}-{chunk}")))
            .collect();
        index = end;
        client.call_many(addr.clone(), &batch).await.unwrap();
    }
    TOTAL_BYTES as f64 / 1048576.0 / started.elapsed().as_secs_f64()
}

/// The same work the server and client do around the wire, without the wire.
fn local_breakdown(chunk: usize) {
    let request = request(format!("local-{chunk}"));
    let mut fastest_handler = f64::MAX;
    let mut fastest_encode = f64::MAX;
    let mut fastest_parse = f64::MAX;
    for _ in 0..5 {
        let started = Instant::now();
        let response = chunk_reply(request.clone());
        fastest_handler = fastest_handler.min(started.elapsed().as_secs_f64());

        let started = Instant::now();
        let bytes = serde_json::to_vec(&response).unwrap();
        fastest_encode = fastest_encode.min(started.elapsed().as_secs_f64());

        let started = Instant::now();
        let _: ApiResponse = serde_json::from_slice(&bytes).unwrap();
        fastest_parse = fastest_parse.min(started.elapsed().as_secs_f64());
    }
    let mib = chunk as f64 / 1048576.0;
    println!(
        "{:>8} local: handler {:7.1} MiB/s, encode {:7.1} MiB/s, parse {:7.1} MiB/s",
        format!("{} KiB", chunk / 1024),
        mib / fastest_handler,
        mib / fastest_encode,
        mib / fastest_parse,
    );
}

#[tokio::main]
async fn main() {
    let server = bind_mesh(SecretKey::generate(), None).await.unwrap();
    let client = bind_mesh(SecretKey::generate(), None).await.unwrap();
    let task = serve(&server, &client);
    let addr = server.addr();
    let shared = Arc::new(MeshClient::new(client.clone()));

    let floor = round_trip_floor(&shared, addr.clone()).await;
    println!("round trip floor (16 B payload): {floor:?}");

    for chunk in [64 * 1024, 256 * 1024, 1024 * 1024] {
        local_breakdown(chunk);
        let sequential = sequential(shared.clone(), addr.clone(), chunk).await;
        println!(
            "{:>8} chunk, sequential: {:7.1} MiB/s",
            format!("{} KiB", chunk / 1024),
            sequential
        );
        for in_flight in [2, 4, 8, 16] {
            let throughput = concurrent(shared.clone(), addr.clone(), chunk, in_flight).await;
            println!(
                "{:>8} chunk, {:>2} in flight: {:7.1} MiB/s  (x{:.1})",
                format!("{} KiB", chunk / 1024),
                in_flight,
                throughput,
                throughput / sequential
            );
        }
        for window in [4, 8] {
            let throughput = windowed(&shared, addr.clone(), chunk, window).await;
            println!(
                "{:>8} chunk, window {:>2} per round trip: {:7.1} MiB/s  (x{:.1})",
                format!("{} KiB", chunk / 1024),
                window,
                throughput,
                throughput / sequential
            );
        }
    }

    shared.disconnect().await;
    client.close().await;
    server.close().await;
    task.await.unwrap().unwrap();
}
