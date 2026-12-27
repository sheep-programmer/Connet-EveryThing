//! Real emulator acceptance client. One endpoint is retained across pairing and
//! RPC, avoiding the emulator console's single UDP-forward peer handoff.
use anyhow::{Context, Result, ensure};
use base64::Engine as _;
use cet_api::*;
use cet_net::{EndpointAddr, MeshClient, PairTicket, SecretKey, bind_mesh, pair_call};
use serde_json::{Value, json};
use std::{
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

struct Client {
    mesh: MeshClient,
    address: EndpointAddr,
    token: String,
    next: AtomicU64,
}
impl Client {
    async fn call(&self, action: ApiAction) -> Result<Value> {
        let response = self
            .mesh
            .call(
                self.address.clone(),
                &ApiRequest {
                    id: format!("acceptance-{}", self.next.fetch_add(1, Ordering::Relaxed)),
                    token: self.token.clone(),
                    action,
                },
            )
            .await?;
        ensure!(response.result.ok, "{:?}", response.result.error);
        response.result.data.context("missing data")
    }
    async fn query(&self, query: Query) -> Result<Value> {
        self.call(ApiAction::Query { query }).await
    }
    async fn command(&self, command: Command) -> Result<Value> {
        self.call(ApiAction::Command { command }).await
    }
}
#[tokio::main]
async fn main() -> Result<()> {
    let args = std::env::args().collect::<Vec<_>>();
    ensure!(
        args.len() == 4,
        "usage: android_remote_acceptance <ticket> <key> <frame.jpg>"
    );
    let ticket: PairTicket = serde_json::from_slice(&std::fs::read(&args[1])?)?;
    let secret: SecretKey = std::fs::read_to_string(&args[2])?.trim().parse()?;
    let endpoint = bind_mesh(secret, None).await?;
    let token = cet_auth::secret()?;
    let paired = pair_call(
        &endpoint,
        ticket.server.clone(),
        &PairRequest {
            invitation_id: ticket.invitation.id,
            secret: ticket.invitation.secret,
            token: token.clone(),
            short_code: None,
        },
    )
    .await?;
    ensure!(paired.ok, "pairing denied: {:?}", paired.error);
    eprintln!("QUIC paired; endpoint retained");
    let client = Client {
        mesh: MeshClient::new(endpoint.clone()),
        address: ticket.server,
        token,
        next: AtomicU64::new(1),
    };
    let workspace = client.query(Query::Workspace).await?;
    let pod = workspace["access"]["pod_id"]
        .as_str()
        .context("missing pod")?
        .to_owned();
    let large = client
        .query(Query::ReadFile {
            pod_id: pod,
            path: "network-size-check.txt".into(),
        })
        .await?;
    ensure!(
        large["content"].as_str().is_some_and(|s| s.len() == 40000),
        "large reply mismatch"
    );
    eprintln!("QUIC 40 KB file verified");
    let pending = client.command(Command::RemoteViewOpen).await?;
    let approval = pending["approval_id"]
        .as_str()
        .context("missing approval")?;
    let mut session = None;
    for _ in 0..80 {
        let list = client.query(Query::RemoteViewList).await?;
        session = list["sessions"]
            .as_array()
            .context("missing sessions")?
            .iter()
            .find(|entry| entry["approval_id"] == approval)
            .and_then(|entry| entry["session_id"].as_str().map(str::to_owned));
        if session.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let session = session.context("view approval was not granted")?;
    let frame = client
        .query(Query::RemoteViewFrame {
            request: RemoteViewFrameRequest {
                display_id: None,
                session_id: session.clone(),
                max_bytes: 700000,
            },
        })
        .await?;
    let image = base64::prelude::BASE64_STANDARD
        .decode(frame["image_base64"].as_str().context("missing frame")?)?;
    ensure!(image.starts_with(&[0xff, 0xd8]), "expected real JPEG");
    std::fs::write(PathBuf::from(&args[3]), &image)?;
    eprintln!("QUIC frame received");
    client
        .command(Command::RemoteInputEnable {
            request: RemoteViewSessionRequest {
                session_id: session.clone(),
            },
        })
        .await?;
    let mut controlled = false;
    for _ in 0..80 {
        let list = client.query(Query::RemoteViewList).await?;
        controlled = list["sessions"]
            .as_array()
            .context("missing sessions")?
            .iter()
            .any(|entry| entry["session_id"] == session && entry["input_enabled"] == true);
        if controlled {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    ensure!(controlled, "input approval was not granted");
    let audio = client.query(Query::RemoteViewAudio {
        request: RemoteViewAudioRequest {
            session_id: session.clone(),
            seconds: 1,
        },
    });
    let input = async {
        tokio::time::sleep(Duration::from_millis(40)).await;
        let started = Instant::now();
        client
            .command(Command::RemoteInput {
                request: RemoteInputRequest {
                    session_id: session.clone(),
                    events: vec![InputEvent::Text {
                        text: "来自Mac的QUIC".into(),
                    }],
                },
            })
            .await?;
        Ok::<_, anyhow::Error>(started.elapsed().as_millis())
    };
    let (audio, input_ms) = tokio::try_join!(audio, input)?;
    ensure!(
        audio["pcm_base64"].as_str().is_some_and(|s| !s.is_empty()),
        "audio query did not finish"
    );
    ensure!(input_ms < 800, "input blocked behind audio: {input_ms} ms");
    client
        .command(Command::RemoteViewClose {
            request: RemoteViewSessionRequest {
                session_id: session,
            },
        })
        .await?;
    println!(
        "{}",
        json!({"ok": true, "transport": "authenticated QUIC UDP, relay disabled",
        "network": "emulator console UDP mapping; not public NAT punching",
        "endpoint_reused_for_pairing": true, "large_reply_bytes": 40000,
        "width": frame["width"], "height": frame["height"], "frame_bytes": image.len(),
        "input_while_audio_ms": input_ms})
    );
    client.mesh.disconnect().await;
    endpoint.close().await;
    Ok(())
}
