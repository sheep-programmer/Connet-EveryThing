use crate::frame::{Frame, FrameKind, MAX_PAYLOAD, read_frame, write_frame};
use crate::grant::{FabricGrant, GrantTable, PeerRole};
pub use cet_net::FABRIC_ALPN;
use cet_net::{Connection, EndpointId, ServiceFuture, ServiceHandler};
use serde::Deserialize;
use std::sync::Arc;
use std::time::Duration;

pub const NO_GRANT_CLOSE_CODE: u32 = 2;

pub struct RunSession {
    pub grant: FabricGrant,
    pub role: PeerRole,
    pub peer: EndpointId,
    pub connection: Connection,
}

pub trait RunHandler: Send + Sync + 'static {
    fn on_run(&self, session: RunSession) -> ServiceFuture;
}

pub struct FabricService {
    grants: Arc<GrantTable>,
    handler: Arc<dyn RunHandler>,
    clock: Arc<dyn Fn() -> i64 + Send + Sync>,
}

impl FabricService {
    pub fn new(
        grants: Arc<GrantTable>,
        handler: Arc<dyn RunHandler>,
        clock: Arc<dyn Fn() -> i64 + Send + Sync>,
    ) -> Self {
        Self {
            grants,
            handler,
            clock,
        }
    }

    pub fn service_handler(self: Arc<Self>) -> ServiceHandler {
        Arc::new(move |connection| {
            let service = Arc::clone(&self);
            Box::pin(async move { service.serve(connection).await })
        })
    }

    async fn serve(self: Arc<Self>, connection: Connection) {
        let peer = connection.remote_id();
        let accepted = tokio::time::timeout(Duration::from_secs(5), async {
            let (send, mut recv) = connection.accept_bi().await?;
            let frame = read_frame(&mut recv, MAX_PAYLOAD).await?;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>((send, frame))
        })
        .await;
        let (mut send, hello) = match accepted {
            Ok(Ok((send, Some(frame)))) if frame.kind == FrameKind::Hello => (send, frame),
            _ => {
                connection.close(NO_GRANT_CLOSE_CODE.into(), b"invalid hello");
                return;
            }
        };
        let role = match parse_role(&hello) {
            Some(role) => role,
            None => {
                connection.close(NO_GRANT_CLOSE_CODE.into(), b"invalid hello role");
                return;
            }
        };
        let grant = match self
            .grants
            .authorize(&hello.run, &peer, role, (self.clock)())
        {
            Ok(grant) => grant,
            Err(_) => {
                connection.close(NO_GRANT_CLOSE_CODE.into(), b"grant refused");
                return;
            }
        };
        let recheck_grant = grant.clone();
        let service = Arc::clone(&self);
        let running_connection = connection.clone();
        let running = async move {
            if write_frame(&mut send, &hello).await.is_err() || send.finish().is_err() {
                running_connection
                    .close(NO_GRANT_CLOSE_CODE.into(), b"hello acknowledgement failed");
                return;
            }
            let session = RunSession {
                grant: grant.clone(),
                role,
                peer,
                connection: running_connection,
            };
            service.handler.on_run(session).await;
        };
        let recheck = async {
            loop {
                tokio::time::sleep(Duration::from_millis(500)).await;
                if self
                    .grants
                    .authorize(&recheck_grant.run, &peer, role, (self.clock)())
                    .is_err()
                {
                    connection.close(NO_GRANT_CLOSE_CODE.into(), b"grant revoked");
                    break;
                }
            }
        };
        tokio::select! {
            () = running => {}
            () = recheck => {}
        }
    }
}

fn parse_role(frame: &Frame) -> Option<PeerRole> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Hello<'a> {
        role: &'a str,
    }
    let hello: Hello<'_> = serde_json::from_slice(&frame.payload).ok()?;
    match hello.role {
        "coordinator" => Some(PeerRole::Coordinator),
        "upstream" => Some(PeerRole::Upstream),
        "downstream" => Some(PeerRole::Downstream),
        _ => None,
    }
}
