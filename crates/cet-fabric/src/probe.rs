use crate::frame::{
    Dtype, Frame, FrameError, FrameKind, MAX_PAYLOAD, RunId, read_frame, write_frame,
};
use std::fmt;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::time::Instant;

const MAX_PINGS: u32 = 64;
/// 一次探测（尤其是应答端）的硬上限，防止对端只发一个帧就长期占用任务。
const PROBE_DEADLINE: Duration = Duration::from_secs(60);
/// Ping 只携带序号，不接受对端用超大 payload 触发等量回显。
const MAX_PING_PAYLOAD: usize = 64;
/// 应答端允许的最大突发大小；发起端默认 4 MiB，留出余量即可。
const MAX_RESPONDER_BURST: usize = 8 * 1024 * 1024;

/// Independent from the stage fabric ALPN: probing never carries model data.
/// Defined in `cet-net` because an endpoint's ALPN list is fixed at bind time.
pub use cet_net::PROBE_ALPN;

/// Answers one probe stream. Admission is enforced by `serve_mesh_with_services`
/// before this handler is reached, so only paired peers can open the ALPN.
pub fn probe_service() -> cet_net::ServiceHandler {
    use cet_net::{Connection, ServiceFuture};
    use std::sync::Arc;
    Arc::new(|connection: Connection| -> ServiceFuture {
        Box::pin(async move {
            let accepted =
                tokio::time::timeout(Duration::from_secs(5), connection.accept_bi()).await;
            let Ok(Ok((send, recv))) = accepted else {
                connection.close(0u32.into(), b"probe stream missing");
                return;
            };
            let mut io = tokio::io::join(recv, send);
            if let Err(error) = tokio::time::timeout(PROBE_DEADLINE, answer_probe(&mut io))
                .await
                .unwrap_or(Err(ProbeError::Timeout))
            {
                eprintln!("链路探测应答失败：{error}");
                connection.close(0u32.into(), b"probe failed");
                return;
            }
            // Let the final burst reach the peer before the connection closes.
            let (recv, mut send) = io.into_inner();
            let _ = send.finish();
            let _ = tokio::time::timeout(Duration::from_secs(2), send.stopped()).await;
            drop(recv);
        })
    })
}

#[derive(Clone, Debug)]
pub struct ProbeConfig {
    pub pings: u32,
    pub burst_bytes: usize,
}

impl Default for ProbeConfig {
    fn default() -> Self {
        Self {
            pings: 20,
            burst_bytes: 4 * 1024 * 1024,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct LinkProbe {
    pub rtt_p50_ms: f64,
    pub rtt_p95_ms: f64,
    pub up_mbps: f64,
    pub down_mbps: f64,
}

#[derive(Debug)]
pub enum ProbeError {
    Frame(FrameError),
    Protocol(&'static str),
    BurstTooLarge,
    Timeout,
}

impl fmt::Display for ProbeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Frame(error) => error.fmt(f),
            Self::Protocol(message) => f.write_str(message),
            Self::BurstTooLarge => f.write_str("probe burst exceeds the frame payload limit"),
            Self::Timeout => f.write_str("链路探测超时"),
        }
    }
}

impl std::error::Error for ProbeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Frame(error) => Some(error),
            _ => None,
        }
    }
}

impl From<FrameError> for ProbeError {
    fn from(value: FrameError) -> Self {
        Self::Frame(value)
    }
}

pub async fn run_probe<S: AsyncRead + AsyncWrite + Unpin>(
    io: &mut S,
    cfg: &ProbeConfig,
) -> Result<LinkProbe, ProbeError> {
    tokio::time::timeout(PROBE_DEADLINE, run_probe_within_deadline(io, cfg))
        .await
        .map_err(|_| ProbeError::Timeout)?
}

async fn run_probe_within_deadline<S: AsyncRead + AsyncWrite + Unpin>(
    io: &mut S,
    cfg: &ProbeConfig,
) -> Result<LinkProbe, ProbeError> {
    if cfg.pings == 0 {
        return Err(ProbeError::Protocol("at least one ping is required"));
    }
    if cfg.pings > MAX_PINGS {
        return Err(ProbeError::Protocol("ping count exceeds 64"));
    }
    if cfg.burst_bytes > MAX_PAYLOAD {
        return Err(ProbeError::BurstTooLarge);
    }
    let mut rtts = Vec::with_capacity(cfg.pings as usize);
    for seq in 0..cfg.pings {
        let mut ping = frame(FrameKind::ProbePing, seq.to_le_bytes().to_vec());
        ping.seq = seq;
        let started = Instant::now();
        write_frame(io, &ping).await?;
        let answer = read_expected(io, FrameKind::ProbePing).await?;
        if answer.payload != ping.payload {
            return Err(ProbeError::Protocol("probe ping sequence mismatch"));
        }
        rtts.push(started.elapsed().as_secs_f64() * 1000.0);
    }
    rtts.sort_by(f64::total_cmp);
    let rtt_p50_ms = percentile(&rtts, 0.50);
    let rtt_p95_ms = percentile(&rtts, 0.95);

    let started = Instant::now();
    write_frame(io, &frame(FrameKind::ProbeBurst, vec![0; cfg.burst_bytes])).await?;
    read_expected(io, FrameKind::ProbeAck).await?;
    let up_mbps = bandwidth_mbps(cfg.burst_bytes, started.elapsed(), rtt_p50_ms);

    let mut request = frame(FrameKind::ProbePing, cfg.pings.to_le_bytes().to_vec());
    request.position = 1;
    let started = Instant::now();
    write_frame(io, &request).await?;
    let download = read_expected(io, FrameKind::ProbeBurst).await?;
    if download.payload.len() != cfg.burst_bytes {
        return Err(ProbeError::Protocol("probe download size mismatch"));
    }
    let down_mbps = bandwidth_mbps(cfg.burst_bytes, started.elapsed(), rtt_p50_ms);
    Ok(LinkProbe {
        rtt_p50_ms,
        rtt_p95_ms,
        up_mbps,
        down_mbps,
    })
}

pub async fn answer_probe<S: AsyncRead + AsyncWrite + Unpin>(io: &mut S) -> Result<(), ProbeError> {
    let mut burst_bytes = None;
    loop {
        let frame = match read_frame(io, MAX_PAYLOAD).await {
            Ok(Some(frame)) => frame,
            Ok(None) => return Err(ProbeError::Protocol("probe peer closed early")),
            Err(FrameError::TooLarge { .. }) => return Err(ProbeError::BurstTooLarge),
            Err(error) => return Err(ProbeError::Frame(error)),
        };
        match frame.kind {
            FrameKind::ProbePing if frame.position == 0 => {
                if frame.payload.len() > MAX_PING_PAYLOAD {
                    return Err(ProbeError::Protocol("probe ping payload is too large"));
                }
                write_frame(io, &frame).await?;
            }
            FrameKind::ProbePing if frame.position == 1 => {
                if frame.payload.len() > MAX_PING_PAYLOAD {
                    return Err(ProbeError::Protocol("probe ping payload is too large"));
                }
                let bytes = burst_bytes.ok_or(ProbeError::Protocol(
                    "download requested before an upload burst",
                ))?;
                write_frame(io, &self::frame(FrameKind::ProbeBurst, vec![0; bytes])).await?;
                return Ok(());
            }
            FrameKind::ProbeBurst => {
                if frame.payload.len() > MAX_RESPONDER_BURST {
                    return Err(ProbeError::BurstTooLarge);
                }
                burst_bytes = Some(frame.payload.len());
                write_frame(io, &self::frame(FrameKind::ProbeAck, Vec::new())).await?;
            }
            _ => return Err(ProbeError::Protocol("unexpected frame during probe")),
        }
    }
}

fn frame(kind: FrameKind, payload: Vec<u8>) -> Frame {
    Frame {
        kind,
        run: RunId::default(),
        seq: 0,
        step: 0,
        position: 0,
        dtype: Dtype::U32,
        dims: [0; 4],
        payload,
    }
}

async fn read_expected<S: AsyncRead + AsyncWrite + Unpin>(
    io: &mut S,
    kind: FrameKind,
) -> Result<Frame, ProbeError> {
    let frame = read_frame(io, MAX_PAYLOAD)
        .await?
        .ok_or(ProbeError::Protocol("probe peer closed early"))?;
    if frame.kind != kind {
        return Err(ProbeError::Protocol("unexpected frame during probe"));
    }
    Ok(frame)
}

fn percentile(sorted: &[f64], quantile: f64) -> f64 {
    let index = ((sorted.len() as f64 * quantile).ceil() as usize).saturating_sub(1);
    sorted[index.min(sorted.len() - 1)]
}

fn bandwidth_mbps(bytes: usize, elapsed: Duration, rtt_ms: f64) -> f64 {
    let transfer = (elapsed.as_secs_f64() * 1000.0 - rtt_ms).max(1.0);
    bytes as f64 * 8.0 / transfer / 1000.0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::frame::{Dtype, FrameKind, RunId, write_frame};
    use crate::shaper::{LinkShape, shaped_pair};
    use std::time::Duration;
    use tokio::time::timeout;

    fn config() -> ProbeConfig {
        ProbeConfig {
            pings: 5,
            burst_bytes: 1024 * 1024,
        }
    }

    async fn measure(shape: LinkShape) -> LinkProbe {
        let (mut left, mut right) = shaped_pair(shape);
        let config = config();
        let (probe, answer) = tokio::join!(run_probe(&mut left, &config), answer_probe(&mut right));
        answer.unwrap();
        probe.unwrap()
    }

    #[tokio::test(start_paused = true)]
    async fn measures_rtt_on_a_shaped_link() {
        let probe = measure(LinkShape {
            one_way_delay: Duration::from_millis(20),
            bytes_per_sec: None,
        })
        .await;
        assert!(
            (36.0..=48.0).contains(&probe.rtt_p50_ms),
            "{}",
            probe.rtt_p50_ms
        );
    }

    #[tokio::test(start_paused = true)]
    async fn measures_bandwidth_in_both_directions() {
        let probe = measure(LinkShape {
            one_way_delay: Duration::from_millis(20),
            bytes_per_sec: Some(1_000_000),
        })
        .await;
        assert!((6.4..=9.6).contains(&probe.up_mbps), "up={}", probe.up_mbps);
        assert!(
            (6.4..=9.6).contains(&probe.down_mbps),
            "down={}",
            probe.down_mbps
        );
    }

    #[tokio::test(start_paused = true)]
    async fn an_unshaped_link_reports_a_high_bandwidth_and_tiny_rtt() {
        let probe = measure(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        })
        .await;
        assert!(probe.rtt_p50_ms < 1.0);
        assert!(probe.up_mbps > 100.0, "up={}", probe.up_mbps);
        assert!(probe.down_mbps > 100.0, "down={}", probe.down_mbps);
    }

    #[tokio::test(start_paused = true)]
    async fn a_peer_that_sends_the_wrong_frame_kind_is_a_protocol_error() {
        let (mut left, mut right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let peer = tokio::spawn(async move {
            let wrong = Frame {
                kind: FrameKind::Heartbeat,
                run: RunId::default(),
                seq: 0,
                step: 0,
                position: 0,
                dtype: Dtype::U32,
                dims: [0; 4],
                payload: vec![0; 8],
            };
            write_frame(&mut right, &wrong).await.unwrap();
        });
        let result = run_probe(&mut left, &config()).await;
        assert!(matches!(result, Err(ProbeError::Protocol(_))));
        peer.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn excessive_ping_counts_are_rejected_before_allocation_or_io() {
        let (mut left, _right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let config = ProbeConfig {
            pings: 1_000_000,
            burst_bytes: 0,
        };
        let result = timeout(Duration::from_millis(20), run_probe(&mut left, &config))
            .await
            .expect("invalid ping count must return immediately");
        assert!(matches!(result, Err(ProbeError::Protocol(_))));
    }

    #[tokio::test(start_paused = true)]
    async fn an_oversized_ping_is_refused_instead_of_echoed() {
        let (mut left, mut right) = tokio::io::duplex(1024);
        let answer = tokio::spawn(async move { answer_probe(&mut right).await });
        let ping = frame(FrameKind::ProbePing, vec![0; MAX_PING_PAYLOAD + 1]);
        write_frame(&mut left, &ping).await.unwrap();
        assert!(matches!(
            answer.await.unwrap(),
            Err(ProbeError::Protocol("probe ping payload is too large"))
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn an_oversized_upload_burst_is_not_mirrored_back() {
        let limit = MAX_RESPONDER_BURST + 1;
        let (mut left, mut right) = tokio::io::duplex(limit + 1024);
        let answer = tokio::spawn(async move { answer_probe(&mut right).await });
        let burst = frame(FrameKind::ProbeBurst, vec![0; limit]);
        write_frame(&mut left, &burst).await.unwrap();
        assert!(matches!(
            answer.await.unwrap(),
            Err(ProbeError::BurstTooLarge)
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn a_peer_that_never_answers_makes_the_probe_time_out() {
        let (mut left, _right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let result = timeout(Duration::from_secs(5), run_probe(&mut left, &config())).await;
        assert!(result.is_err());
    }
}
