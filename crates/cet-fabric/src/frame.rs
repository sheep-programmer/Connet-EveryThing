use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::fmt;
use std::str::FromStr;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAX_PAYLOAD: usize = 16 * 1024 * 1024;
pub const HEADER_LEN: usize = 62;

#[derive(Clone, Copy, Debug, Default, Eq, Hash, PartialEq)]
pub struct RunId(pub [u8; 16]);

impl RunId {
    pub fn random() -> Self {
        let mut id = Self([0; 16]);
        getrandom::fill(&mut id.0).expect("OS randomness is required for a run ID");
        id
    }
}

impl fmt::Display for RunId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for byte in self.0 {
            write!(f, "{byte:02x}")?;
        }
        Ok(())
    }
}

impl FromStr for RunId {
    type Err = &'static str;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        if text.len() != 32
            || !text
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err("a run ID must be 32 lowercase hexadecimal characters");
        }
        let mut id = [0; 16];
        for (i, byte) in id.iter_mut().enumerate() {
            *byte =
                u8::from_str_radix(&text[i * 2..i * 2 + 2], 16).map_err(|_| "invalid run ID")?;
        }
        Ok(Self(id))
    }
}

impl Serialize for RunId {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.to_string())
    }
}

impl<'de> Deserialize<'de> for RunId {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer)?
            .parse()
            .map_err(serde::de::Error::custom)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum FrameKind {
    Hello = 1,
    Prefill = 2,
    Decode = 3,
    Verify = 4,
    Result = 5,
    Abort = 6,
    Credit = 7,
    Heartbeat = 8,
    ProbePing = 9,
    ProbeBurst = 10,
    ProbeAck = 11,
    BatchHeader = 12,
}

impl TryFrom<u8> for FrameKind {
    type Error = FrameError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        Ok(match value {
            1 => Self::Hello,
            2 => Self::Prefill,
            3 => Self::Decode,
            4 => Self::Verify,
            5 => Self::Result,
            6 => Self::Abort,
            7 => Self::Credit,
            8 => Self::Heartbeat,
            9 => Self::ProbePing,
            10 => Self::ProbeBurst,
            11 => Self::ProbeAck,
            12 => Self::BatchHeader,
            other => return Err(FrameError::UnknownKind(other)),
        })
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Dtype {
    F32 = 1,
    F16 = 2,
    Bf16 = 3,
    I8 = 4,
    U32 = 5,
}

impl TryFrom<u8> for Dtype {
    type Error = FrameError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        Ok(match value {
            1 => Self::F32,
            2 => Self::F16,
            3 => Self::Bf16,
            4 => Self::I8,
            5 => Self::U32,
            other => return Err(FrameError::UnknownDtype(other)),
        })
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Frame {
    pub kind: FrameKind,
    pub run: RunId,
    pub seq: u32,
    pub step: u32,
    pub position: u32,
    pub dtype: Dtype,
    pub dims: [u32; 4],
    pub payload: Vec<u8>,
}

#[derive(Debug)]
pub enum FrameError {
    Io(std::io::Error),
    BadMagic,
    BadVersion(u8),
    UnknownKind(u8),
    UnknownDtype(u8),
    TooLarge { len: usize, max: usize },
    Checksum,
    Truncated,
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => write!(f, "fabric I/O: {error}"),
            Self::BadMagic => f.write_str("invalid fabric magic"),
            Self::BadVersion(version) => write!(f, "unsupported fabric version {version}"),
            Self::UnknownKind(kind) => write!(f, "unknown fabric frame kind {kind}"),
            Self::UnknownDtype(dtype) => write!(f, "unknown fabric dtype {dtype}"),
            Self::TooLarge { len, max } => write!(f, "fabric payload {len} exceeds limit {max}"),
            Self::Checksum => f.write_str("fabric payload checksum mismatch"),
            Self::Truncated => f.write_str("truncated fabric frame"),
        }
    }
}

impl std::error::Error for FrameError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            _ => None,
        }
    }
}

impl From<std::io::Error> for FrameError {
    fn from(value: std::io::Error) -> Self {
        Self::Io(value)
    }
}

impl PartialEq for FrameError {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Io(a), Self::Io(b)) => a.kind() == b.kind() && a.to_string() == b.to_string(),
            (Self::BadVersion(a), Self::BadVersion(b)) => a == b,
            (Self::UnknownKind(a), Self::UnknownKind(b)) => a == b,
            (Self::UnknownDtype(a), Self::UnknownDtype(b)) => a == b,
            (
                Self::TooLarge {
                    len: a_len,
                    max: a_max,
                },
                Self::TooLarge {
                    len: b_len,
                    max: b_max,
                },
            ) => a_len == b_len && a_max == b_max,
            _ => std::mem::discriminant(self) == std::mem::discriminant(other),
        }
    }
}

impl Eq for FrameError {}

fn payload_len(frame: &Frame) -> Result<u32, FrameError> {
    if frame.payload.len() > MAX_PAYLOAD {
        return Err(FrameError::TooLarge {
            len: frame.payload.len(),
            max: MAX_PAYLOAD,
        });
    }
    Ok(frame.payload.len() as u32)
}

fn header(frame: &Frame, len: u32) -> [u8; HEADER_LEN] {
    let mut bytes = [0u8; HEADER_LEN];
    let mut at = 0;
    let mut put = |slice: &[u8]| {
        bytes[at..at + slice.len()].copy_from_slice(slice);
        at += slice.len();
    };
    put(&0xCE7Fu16.to_be_bytes());
    put(&[1, frame.kind as u8, frame.dtype as u8, 0]);
    put(&frame.run.0);
    put(&frame.seq.to_be_bytes());
    put(&frame.step.to_be_bytes());
    put(&frame.position.to_be_bytes());
    for dim in frame.dims {
        put(&dim.to_be_bytes());
    }
    put(&len.to_be_bytes());
    put(&blake3::hash(&frame.payload).as_bytes()[..8]);
    debug_assert_eq!(at, HEADER_LEN);
    bytes
}

/// 仅用于需要连续缓冲区的调用方。网络写入走 [write_frame]，它不会复制 payload。
pub fn encode(frame: &Frame) -> Result<Vec<u8>, FrameError> {
    let len = payload_len(frame)?;
    let mut bytes = Vec::with_capacity(HEADER_LEN + frame.payload.len());
    bytes.extend_from_slice(&header(frame, len));
    bytes.extend_from_slice(&frame.payload);
    debug_assert_eq!(bytes.len(), HEADER_LEN + frame.payload.len());
    Ok(bytes)
}

pub async fn write_frame<W: AsyncWrite + Unpin>(w: &mut W, f: &Frame) -> Result<(), FrameError> {
    let len = payload_len(f)?;
    // 16 MiB 的激活帧不再先复制成一整块；头部和 payload 分两次写出。
    w.write_all(&header(f, len)).await?;
    w.write_all(&f.payload).await?;
    Ok(())
}

pub async fn read_frame<R: AsyncRead + Unpin>(
    r: &mut R,
    max_payload: usize,
) -> Result<Option<Frame>, FrameError> {
    let mut header = [0; HEADER_LEN];
    match r.read(&mut header[..1]).await {
        Ok(0) => return Ok(None),
        Ok(1) => {}
        Ok(_) => unreachable!("read buffer has length one"),
        Err(error) => return Err(FrameError::Io(error)),
    }
    read_exact_or_truncated(r, &mut header[1..]).await?;
    if u16::from_be_bytes([header[0], header[1]]) != 0xCE7F {
        return Err(FrameError::BadMagic);
    }
    if header[2] != 1 {
        return Err(FrameError::BadVersion(header[2]));
    }
    let kind = FrameKind::try_from(header[3])?;
    let dtype = Dtype::try_from(header[4])?;
    let len = u32::from_be_bytes(header[50..54].try_into().expect("fixed field length")) as usize;
    let max = max_payload.min(MAX_PAYLOAD);
    if len > max {
        return Err(FrameError::TooLarge { len, max });
    }
    let mut payload = vec![0; len];
    read_exact_or_truncated(r, &mut payload).await?;
    if blake3::hash(&payload).as_bytes()[..8] != header[54..62] {
        return Err(FrameError::Checksum);
    }
    let mut run = [0; 16];
    run.copy_from_slice(&header[6..22]);
    let mut dims = [0; 4];
    for (i, dim) in dims.iter_mut().enumerate() {
        let start = 34 + i * 4;
        *dim = u32::from_be_bytes(
            header[start..start + 4]
                .try_into()
                .expect("fixed field length"),
        );
    }
    Ok(Some(Frame {
        kind,
        run: RunId(run),
        seq: u32::from_be_bytes(header[22..26].try_into().expect("fixed field length")),
        step: u32::from_be_bytes(header[26..30].try_into().expect("fixed field length")),
        position: u32::from_be_bytes(header[30..34].try_into().expect("fixed field length")),
        dtype,
        dims,
        payload,
    }))
}

async fn read_exact_or_truncated<R: AsyncRead + Unpin>(
    r: &mut R,
    bytes: &mut [u8],
) -> Result<(), FrameError> {
    match r.read_exact(bytes).await {
        Ok(_) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => {
            Err(FrameError::Truncated)
        }
        Err(error) => Err(FrameError::Io(error)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;
    use tokio::time::{Duration, timeout};

    fn frame(kind: FrameKind, dtype: Dtype) -> Frame {
        Frame {
            kind,
            run: RunId([7; 16]),
            seq: 42,
            step: 9,
            position: 1234,
            dtype,
            dims: [1, 8, 32, 128],
            payload: vec![1, 2, 3, 4, 5],
        }
    }

    #[test]
    fn every_kind_and_dtype_round_trips() {
        let kinds = [
            FrameKind::Hello,
            FrameKind::Prefill,
            FrameKind::Decode,
            FrameKind::Verify,
            FrameKind::Result,
            FrameKind::Abort,
            FrameKind::Credit,
            FrameKind::Heartbeat,
            FrameKind::ProbePing,
            FrameKind::ProbeBurst,
            FrameKind::ProbeAck,
            FrameKind::BatchHeader,
        ];
        let dtypes = [Dtype::F32, Dtype::F16, Dtype::Bf16, Dtype::I8, Dtype::U32];
        for kind in kinds {
            for dtype in dtypes {
                let f = frame(kind, dtype);
                let encoded = encode(&f).unwrap();
                assert_eq!(&encoded[..2], &0xCE7Fu16.to_be_bytes());
                assert_eq!(encoded[2], 1);
                assert_eq!(encoded[3], kind as u8);
                assert_eq!(encoded[4], dtype as u8);
                let decoded = tokio::runtime::Runtime::new().unwrap().block_on(async {
                    read_frame(&mut encoded.as_slice(), MAX_PAYLOAD)
                        .await
                        .unwrap()
                        .unwrap()
                });
                assert_eq!(decoded, f);
            }
        }
    }

    #[test]
    fn header_len_constant_matches_the_encoding() {
        let mut f = frame(FrameKind::Heartbeat, Dtype::U32);
        f.payload.clear();
        assert_eq!(encode(&f).unwrap().len(), HEADER_LEN);
    }

    #[tokio::test]
    async fn clean_eof_at_a_boundary_is_none_but_mid_frame_eof_is_truncated() {
        assert!(
            read_frame(&mut [].as_slice(), MAX_PAYLOAD)
                .await
                .unwrap()
                .is_none()
        );
        let encoded = encode(&frame(FrameKind::Decode, Dtype::F32)).unwrap();
        let mut partial = &encoded[..encoded.len() - 1];
        assert!(matches!(
            read_frame(&mut partial, MAX_PAYLOAD).await,
            Err(FrameError::Truncated)
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn oversized_declared_length_is_rejected_before_allocating() {
        let (mut tx, mut rx) = tokio::io::duplex(128);
        let mut header = encode(&frame(FrameKind::Prefill, Dtype::F32)).unwrap();
        header.truncate(HEADER_LEN);
        header[50..54].copy_from_slice(&u32::MAX.to_be_bytes());
        tx.write_all(&header).await.unwrap();
        let result = timeout(Duration::from_millis(50), read_frame(&mut rx, MAX_PAYLOAD)).await;
        assert!(
            matches!(result, Ok(Err(FrameError::TooLarge { len, max: MAX_PAYLOAD })) if len == u32::MAX as usize)
        );
    }

    #[tokio::test]
    async fn declared_length_above_the_callers_limit_is_rejected() {
        let mut bytes = encode(&frame(FrameKind::Decode, Dtype::F32)).unwrap();
        bytes[50..54].copy_from_slice(&2048u32.to_be_bytes());
        assert!(matches!(
            read_frame(&mut bytes.as_slice(), 1024).await,
            Err(FrameError::TooLarge {
                len: 2048,
                max: 1024
            })
        ));
    }

    #[tokio::test]
    async fn wrong_checksum_unknown_kind_unknown_dtype_bad_magic_bad_version_are_distinct_errors() {
        let good = encode(&frame(FrameKind::Decode, Dtype::F32)).unwrap();
        let cases = [
            (0, FrameError::BadMagic),
            (2, FrameError::BadVersion(2)),
            (3, FrameError::UnknownKind(99)),
            (4, FrameError::UnknownDtype(99)),
        ];
        for (offset, expected) in cases {
            let mut bytes = good.clone();
            bytes[offset] = if offset == 0 {
                0
            } else if offset == 2 {
                2
            } else {
                99
            };
            assert_eq!(
                read_frame(&mut bytes.as_slice(), MAX_PAYLOAD)
                    .await
                    .unwrap_err(),
                expected
            );
        }
        let mut bytes = good;
        *bytes.last_mut().unwrap() ^= 1;
        assert_eq!(
            read_frame(&mut bytes.as_slice(), MAX_PAYLOAD)
                .await
                .unwrap_err(),
            FrameError::Checksum
        );
    }

    #[tokio::test(start_paused = true)]
    async fn random_bytes_never_panic() {
        let mut state = 0xCE7F_u64;
        for len in 0..2000 {
            let mut bytes = vec![0; len % 201];
            for byte in &mut bytes {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                *byte = state as u8;
            }
            let _ = timeout(
                Duration::from_millis(1),
                read_frame(&mut bytes.as_slice(), MAX_PAYLOAD),
            )
            .await;
        }
    }

    #[test]
    fn run_id_hex_round_trip_and_rejects_bad_hex() {
        let id = RunId::random();
        let hex = id.to_string();
        assert_eq!(hex.len(), 32);
        assert_eq!(hex.parse::<RunId>().unwrap(), id);
        assert_eq!(serde_json::to_string(&id).unwrap(), format!("\"{hex}\""));
        assert_eq!(
            serde_json::from_str::<RunId>(&format!("\"{hex}\"")).unwrap(),
            id
        );
        for invalid in [
            "",
            "abc",
            "gggggggggggggggggggggggggggggggg",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        ] {
            assert!(invalid.parse::<RunId>().is_err());
        }
    }
}
