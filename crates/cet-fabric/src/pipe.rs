use crate::frame::{Frame, FrameError, FrameKind, MAX_PAYLOAD, read_frame, write_frame};
use std::fmt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Mutex, Notify, Semaphore, mpsc};
use tokio::task::JoinHandle;

pub const DEFAULT_WINDOW: usize = 8 * 1024 * 1024;
const MAX_INCOMING_FRAMES: usize = 64;

#[derive(Debug)]
pub enum PipeError {
    FrameExceedsWindow { len: usize, window: usize },
    Closed,
    Frame(FrameError),
    InvalidRateLimit,
    RateLimitBusy,
}

impl fmt::Display for PipeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::FrameExceedsWindow { len, window } => {
                write!(f, "frame payload {len} exceeds credit window {window}")
            }
            Self::Closed => f.write_str("activation pipe is closed"),
            Self::Frame(error) => error.fmt(f),
            Self::InvalidRateLimit => {
                f.write_str("activation rate limit must be greater than zero")
            }
            Self::RateLimitBusy => f.write_str("activation rate limit is currently in use"),
        }
    }
}

impl std::error::Error for PipeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Frame(error) => Some(error),
            _ => None,
        }
    }
}

impl From<FrameError> for PipeError {
    fn from(value: FrameError) -> Self {
        Self::Frame(value)
    }
}

pub struct ActivationTx {
    data: mpsc::Sender<Frame>,
    control: mpsc::UnboundedSender<Frame>,
    credits: Arc<Semaphore>,
    in_flight: Arc<AtomicUsize>,
    window: usize,
    closed: Arc<AtomicBool>,
    close_writer: Arc<Notify>,
    writer: Mutex<Option<JoinHandle<()>>>,
    rate: Mutex<RateState>,
}

struct RateState {
    max_bytes_per_s: Option<u64>,
    available: f64,
    updated: tokio::time::Instant,
}

pub struct ActivationRx {
    incoming: mpsc::Receiver<Result<Frame, PipeError>>,
    control: mpsc::UnboundedSender<Frame>,
}

pub fn activation_pipe<S: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
    io: S,
    window: usize,
) -> (ActivationTx, ActivationRx) {
    let (reader, writer) = tokio::io::split(io);
    activation_pipe_split(reader, writer, window)
}

pub fn activation_pipe_split<R, W>(
    reader: R,
    writer: W,
    window: usize,
) -> (ActivationTx, ActivationRx)
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    // 有界队列：即使调用方连续发送零长度数据帧（不消耗信用额度），
    // 待写队列也不会无限增长；写入端一停，发送端立刻被反压。
    let (data_tx, data_rx) = mpsc::channel(MAX_INCOMING_FRAMES);
    let (control_tx, control_rx) = mpsc::unbounded_channel();
    let (incoming_tx, incoming_rx) = mpsc::channel(MAX_INCOMING_FRAMES);
    let credits = Arc::new(Semaphore::new(window));
    let in_flight = Arc::new(AtomicUsize::new(0));
    let closed = Arc::new(AtomicBool::new(false));
    let close_writer = Arc::new(Notify::new());
    let writer_handle = tokio::spawn(write_loop(
        writer,
        data_rx,
        control_rx,
        Arc::clone(&credits),
        Arc::clone(&closed),
        Arc::clone(&close_writer),
    ));
    tokio::spawn(read_loop(
        reader,
        incoming_tx,
        Arc::clone(&credits),
        Arc::clone(&in_flight),
        Arc::clone(&closed),
    ));
    (
        ActivationTx {
            data: data_tx,
            control: control_tx.clone(),
            credits,
            in_flight,
            window,
            closed,
            close_writer,
            writer: Mutex::new(Some(writer_handle)),
            rate: Mutex::new(RateState {
                max_bytes_per_s: None,
                available: 0.0,
                updated: tokio::time::Instant::now(),
            }),
        },
        ActivationRx {
            incoming: incoming_rx,
            control: control_tx,
        },
    )
}

impl ActivationTx {
    pub async fn send(&self, f: Frame) -> Result<(), PipeError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(PipeError::Closed);
        }
        if !is_control(&f) {
            if f.payload.len() > self.window {
                return Err(PipeError::FrameExceedsWindow {
                    len: f.payload.len(),
                    window: self.window,
                });
            }
            let count =
                u32::try_from(f.payload.len()).map_err(|_| PipeError::FrameExceedsWindow {
                    len: f.payload.len(),
                    window: self.window,
                })?;
            throttle(&self.rate, f.payload.len()).await?;
            let permits = self
                .credits
                .acquire_many(count)
                .await
                .map_err(|_| PipeError::Closed)?;
            permits.forget();
            self.in_flight.fetch_add(count as usize, Ordering::AcqRel);
            if self.data.send(f).await.is_err() {
                self.in_flight.fetch_sub(count as usize, Ordering::AcqRel);
                self.credits.add_permits(count as usize);
                return Err(PipeError::Closed);
            }
            Ok(())
        } else {
            self.control.send(f).map_err(|_| PipeError::Closed)
        }
    }

    pub fn set_max_bytes_per_s(&self, maximum: Option<u64>) -> Result<(), PipeError> {
        if maximum == Some(0) {
            return Err(PipeError::InvalidRateLimit);
        }
        let mut rate = self.rate.try_lock().map_err(|_| PipeError::RateLimitBusy)?;
        rate.max_bytes_per_s = maximum;
        rate.available = maximum.map_or(0.0, |value| value as f64);
        rate.updated = tokio::time::Instant::now();
        Ok(())
    }

    pub fn in_flight(&self) -> usize {
        self.in_flight.load(Ordering::Acquire)
    }

    pub async fn close(self) {
        self.close_writer.notify_one();
        let mut writer = self.writer.lock().await;
        if let Some(handle) = writer.take() {
            let _ = handle.await;
        }
    }
}

impl ActivationRx {
    pub async fn recv(&mut self) -> Option<Result<Frame, PipeError>> {
        let result = self.incoming.recv().await?;
        if let Ok(frame) = &result
            && !is_control(frame)
        {
            // 只复制头部字段；payload 可能有 16 MiB，复制它只为合成 4 字节信用帧。
            let credit = Frame {
                kind: FrameKind::Credit,
                run: frame.run,
                seq: frame.seq,
                step: frame.step,
                position: frame.position,
                dtype: frame.dtype,
                dims: frame.dims,
                payload: (frame.payload.len() as u32).to_le_bytes().to_vec(),
            };
            if self.control.send(credit).is_err() {
                return Some(Err(PipeError::Closed));
            }
        }
        Some(result)
    }
}

async fn throttle(rate: &Mutex<RateState>, bytes: usize) -> Result<(), PipeError> {
    let mut state = rate.lock().await;
    let Some(maximum) = state.max_bytes_per_s else {
        return Ok(());
    };
    if maximum == 0 {
        return Err(PipeError::InvalidRateLimit);
    }
    let maximum = maximum as f64;
    let now = tokio::time::Instant::now();
    state.available =
        (state.available + now.duration_since(state.updated).as_secs_f64() * maximum).min(maximum);
    state.updated = now;
    let required = bytes as f64;
    if state.available < required {
        let wait = Duration::from_secs_f64((required - state.available) / maximum);
        tokio::time::sleep(wait).await;
        let now = tokio::time::Instant::now();
        state.available = (state.available
            + now.duration_since(state.updated).as_secs_f64() * maximum)
            .min(maximum);
        state.updated = now;
    }
    state.available = (state.available - required).max(0.0);
    Ok(())
}

fn is_control(frame: &Frame) -> bool {
    matches!(
        frame.kind,
        FrameKind::Credit | FrameKind::Heartbeat | FrameKind::Abort | FrameKind::BatchHeader
    )
}

async fn write_loop<W: AsyncWrite + Unpin>(
    mut writer: W,
    mut data: mpsc::Receiver<Frame>,
    mut control: mpsc::UnboundedReceiver<Frame>,
    credits: Arc<Semaphore>,
    closed: Arc<AtomicBool>,
    close_writer: Arc<Notify>,
) {
    let mut data_open = true;
    let mut control_open = true;
    while data_open || control_open {
        let frame = tokio::select! {
            biased;
            _ = close_writer.notified() => break,
            frame = control.recv(), if control_open => {
                match frame {
                    Some(frame) => frame,
                    None => {
                        control_open = false;
                        continue;
                    }
                }
            }
            frame = data.recv(), if data_open => {
                match frame {
                    Some(frame) => frame,
                    None => {
                        data_open = false;
                        continue;
                    }
                }
            }
            else => break,
        };
        if let Err(error) = write_frame(&mut writer, &frame).await {
            let _ = error;
            closed.store(true, Ordering::Release);
            credits.close();
            break;
        }
    }
    let _ = writer.shutdown().await;
}

async fn read_loop<R: AsyncRead + Unpin>(
    mut reader: R,
    incoming: mpsc::Sender<Result<Frame, PipeError>>,
    credits: Arc<Semaphore>,
    in_flight: Arc<AtomicUsize>,
    closed: Arc<AtomicBool>,
) {
    loop {
        match read_frame(&mut reader, MAX_PAYLOAD).await {
            Ok(Some(frame)) if frame.kind == FrameKind::Credit => {
                if frame.payload.len() == 4 {
                    let count = u32::from_le_bytes(
                        frame
                            .payload
                            .as_slice()
                            .try_into()
                            .expect("four byte credit"),
                    );
                    return_credit(&credits, &in_flight, count as usize);
                }
            }
            Ok(Some(frame)) => {
                // Backpressure the peer when the local consumer falls behind.
                // A dropped receiver still leaves credit processing available.
                let _ = incoming.send(Ok(frame)).await;
            }
            Ok(None) => {
                closed.store(true, Ordering::Release);
                credits.close();
                let _ = incoming.try_send(Err(PipeError::Closed));
                break;
            }
            Err(error) => {
                closed.store(true, Ordering::Release);
                credits.close();
                let _ = incoming.try_send(Err(PipeError::Frame(error)));
                break;
            }
        }
    }
}

fn return_credit(credits: &Semaphore, in_flight: &AtomicUsize, count: usize) {
    let mut outstanding = in_flight.load(Ordering::Acquire);
    loop {
        let accepted = count.min(outstanding);
        match in_flight.compare_exchange_weak(
            outstanding,
            outstanding - accepted,
            Ordering::AcqRel,
            Ordering::Acquire,
        ) {
            Ok(_) => {
                credits.add_permits(accepted);
                return;
            }
            Err(actual) => outstanding = actual,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::frame::{Dtype, FrameKind, RunId};
    use crate::shaper::{LinkShape, shaped_pair};
    use std::time::Duration;
    use tokio::time::timeout;

    fn frame(seq: u32, len: usize) -> Frame {
        Frame {
            kind: FrameKind::Decode,
            run: RunId([9; 16]),
            seq,
            step: 0,
            position: 0,
            dtype: Dtype::F32,
            dims: [1, 1, 1, len as u32],
            payload: vec![seq as u8; len],
        }
    }

    #[tokio::test(start_paused = true)]
    async fn sender_blocks_when_the_window_is_full_and_resumes_after_the_receiver_drains() {
        let (left, right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let (tx, _rx_a) = activation_pipe(left, 1024);
        let (_tx_b, mut rx) = activation_pipe(right, 1024);
        tx.send(frame(1, 1024)).await.unwrap();
        assert!(
            timeout(Duration::from_millis(20), tx.send(frame(2, 1)))
                .await
                .is_err()
        );
        assert_eq!(rx.recv().await.unwrap().unwrap().seq, 1);
        timeout(Duration::from_millis(100), tx.send(frame(2, 1)))
            .await
            .unwrap()
            .unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn in_flight_never_exceeds_the_window() {
        let (left, right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let (tx, _rx_a) = activation_pipe(left, 16 * 1024);
        let (_tx_b, mut rx) = activation_pipe(right, 16 * 1024);
        let consumer = tokio::spawn(async move {
            for _ in 0..200 {
                rx.recv().await.unwrap().unwrap();
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        });
        let mut maximum = 0;
        for seq in 0..200 {
            tx.send(frame(seq, 1024)).await.unwrap();
            maximum = maximum.max(tx.in_flight());
            assert!(tx.in_flight() <= 16 * 1024);
        }
        consumer.await.unwrap();
        assert!(maximum > 0);
    }

    #[tokio::test(start_paused = true)]
    async fn a_frame_larger_than_the_window_is_rejected_immediately() {
        let (left, _right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let (tx, _rx) = activation_pipe(left, 1024);
        assert!(matches!(
            tx.send(frame(1, 1025)).await,
            Err(PipeError::FrameExceedsWindow {
                len: 1025,
                window: 1024
            })
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn control_frames_are_not_blocked_by_a_full_activation_window() {
        let (left, right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let (tx, _rx_a) = activation_pipe(left, 1024);
        let (_tx_b, mut rx) = activation_pipe(right, 1024);
        tx.send(frame(1, 1024)).await.unwrap();
        let mut heartbeat = frame(2, 0);
        heartbeat.kind = FrameKind::Heartbeat;
        tx.send(heartbeat).await.unwrap();
        let control = timeout(Duration::from_millis(100), rx.recv())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(control.kind, FrameKind::Heartbeat);
        assert_eq!(rx.recv().await.unwrap().unwrap().seq, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn unsolicited_credit_cannot_expand_the_send_window() {
        let (left, mut right) = tokio::io::duplex(64 * 1024);
        let (tx, _rx) = activation_pipe(left, 1024);
        let mut credit = frame(99, 0);
        credit.kind = FrameKind::Credit;
        credit.payload = 2048_u32.to_le_bytes().to_vec();
        write_frame(&mut right, &credit).await.unwrap();
        tokio::task::yield_now().await;

        tx.send(frame(1, 1024)).await.unwrap();
        assert!(
            timeout(Duration::from_millis(20), tx.send(frame(2, 1)))
                .await
                .is_err()
        );
        assert_eq!(tx.in_flight(), 1024);
    }

    #[tokio::test(start_paused = true)]
    async fn an_unread_peer_is_backpressured_by_a_bounded_incoming_queue() {
        let (left, mut right) = tokio::io::duplex(1024);
        let (_tx, _rx) = activation_pipe(left, 1024);
        let mut peer = tokio::spawn(async move {
            for seq in 0..256 {
                write_frame(&mut right, &frame(seq, 0)).await.unwrap();
            }
        });
        assert!(timeout(Duration::from_millis(50), &mut peer).await.is_err());
        peer.abort();
        let _ = peer.await;
    }

    #[tokio::test(start_paused = true)]
    async fn zero_length_frames_cannot_grow_an_unbounded_send_queue() {
        // 零长度帧不消耗信用额度，必须仍然受队列上界约束。
        let (left, _right) = tokio::io::duplex(64);
        let (tx, _rx) = activation_pipe(left, 1024);
        let mut sender = tokio::spawn(async move {
            for seq in 0..4096 {
                tx.send(frame(seq, 0)).await.unwrap();
            }
            tx
        });
        assert!(
            timeout(Duration::from_millis(50), &mut sender)
                .await
                .is_err()
        );
        sender.abort();
    }

    #[tokio::test(start_paused = true)]
    async fn peer_close_makes_send_and_recv_report_closed() {
        let (left, right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let (tx_a, _rx_a) = activation_pipe(left, 1024);
        let (tx_b, mut rx_b) = activation_pipe(right, 1024);
        tx_a.close().await;
        assert!(matches!(rx_b.recv().await, Some(Err(PipeError::Closed))));
        assert!(matches!(
            tx_b.send(frame(1, 1)).await,
            Err(PipeError::Closed)
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn a_slow_link_does_not_lose_or_reorder_frames() {
        let (left, right) = shaped_pair(LinkShape {
            one_way_delay: Duration::from_millis(20),
            bytes_per_sec: Some(1024 * 1024),
        });
        let (tx, _rx_a) = activation_pipe(left, 8 * 1024);
        let (_tx_b, mut rx) = activation_pipe(right, 8 * 1024);
        let receiver = tokio::spawn(async move {
            let mut frames = Vec::new();
            for _ in 0..50 {
                frames.push(rx.recv().await.unwrap().unwrap());
            }
            frames
        });
        for seq in 0..50 {
            tx.send(frame(seq, 1024)).await.unwrap();
        }
        let frames = receiver.await.unwrap();
        for (seq, frame) in frames.iter().enumerate() {
            assert_eq!(frame.seq, seq as u32);
            assert_eq!(frame.payload, vec![seq as u8; 1024]);
        }
    }
}
