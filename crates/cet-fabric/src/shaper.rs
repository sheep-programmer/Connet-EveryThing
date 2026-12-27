use std::io;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf};
use tokio::time::{Instant, sleep_until};

#[derive(Clone, Copy, Debug)]
pub struct LinkShape {
    pub one_way_delay: Duration,
    pub bytes_per_sec: Option<u64>,
}

#[derive(Debug)]
pub struct ShapedEnd {
    inner: DuplexStream,
}

pub fn shaped_pair(shape: LinkShape) -> (ShapedEnd, ShapedEnd) {
    let (left, left_pump) = tokio::io::duplex(16 * 1024);
    let (right_pump, right) = tokio::io::duplex(16 * 1024);
    let (left_read, left_write) = tokio::io::split(left_pump);
    let (right_read, right_write) = tokio::io::split(right_pump);
    tokio::spawn(pump(left_read, right_write, shape));
    tokio::spawn(pump(right_read, left_write, shape));
    (ShapedEnd { inner: left }, ShapedEnd { inner: right })
}

async fn pump<R, W>(mut source: R, mut destination: W, shape: LinkShape)
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let started = Instant::now();
    let mut transferred = 0_u64;
    let mut buffer = vec![0; 16 * 1024];
    while let Ok(count) = source.read(&mut buffer).await {
        if count == 0 {
            let _ = destination.shutdown().await;
            break;
        }
        transferred = transferred.saturating_add(count as u64);
        let received_at = Instant::now();
        let transfer_time = shape
            .bytes_per_sec
            .filter(|rate| *rate > 0)
            .map(|rate| Duration::from_secs_f64(transferred as f64 / rate as f64))
            .unwrap_or(Duration::ZERO);
        let ready_at = received_at.max(started + transfer_time) + shape.one_way_delay;
        sleep_until(ready_at).await;
        if destination.write_all(&buffer[..count]).await.is_err() {
            break;
        }
    }
}

impl AsyncRead for ShapedEnd {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buffer)
    }
}

impl AsyncWrite for ShapedEnd {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buffer: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buffer)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::time::Instant;

    #[tokio::test(start_paused = true)]
    async fn delay_is_applied_one_way() {
        let (mut left, mut right) = shaped_pair(LinkShape {
            one_way_delay: Duration::from_millis(50),
            bytes_per_sec: None,
        });
        let started = Instant::now();
        left.write_all(&[42]).await.unwrap();
        let mut byte = [0];
        right.read_exact(&mut byte).await.unwrap();
        assert_eq!(byte, [42]);
        let elapsed = started.elapsed();
        assert!(
            elapsed >= Duration::from_millis(50) && elapsed < Duration::from_millis(60),
            "{elapsed:?}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn bandwidth_cap_limits_throughput() {
        let (mut left, mut right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: Some(1_048_576),
        });
        let started = Instant::now();
        let bytes = vec![7; 1024 * 1024];
        let mut received = vec![0; bytes.len()];
        let (written, read) = tokio::join!(left.write_all(&bytes), right.read_exact(&mut received));
        written.unwrap();
        read.unwrap();
        let elapsed = started.elapsed();
        assert!(
            elapsed >= Duration::from_millis(950) && elapsed <= Duration::from_millis(1200),
            "{elapsed:?}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn order_and_content_are_preserved() {
        let (mut left, mut right) = shaped_pair(LinkShape {
            one_way_delay: Duration::from_millis(1),
            bytes_per_sec: Some(2 * 1024 * 1024),
        });
        let mut state = 123_u64;
        let bytes: Vec<u8> = (0..100 * 1024)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                state as u8
            })
            .collect();
        let mut received = vec![0; bytes.len()];
        let (written, read) = tokio::join!(left.write_all(&bytes), right.read_exact(&mut received));
        written.unwrap();
        read.unwrap();
        assert_eq!(received, bytes);
    }

    #[tokio::test(start_paused = true)]
    async fn no_shape_is_passthrough() {
        let (mut left, mut right) = shaped_pair(LinkShape {
            one_way_delay: Duration::ZERO,
            bytes_per_sec: None,
        });
        let started = Instant::now();
        left.write_all(&[1, 2, 3]).await.unwrap();
        let mut received = [0; 3];
        right.read_exact(&mut received).await.unwrap();
        assert_eq!(received, [1, 2, 3]);
        assert_eq!(started.elapsed(), Duration::ZERO);
    }
}
