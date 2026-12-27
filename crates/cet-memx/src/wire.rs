//! Framing for one request and one reply on a stream. Every frame is a length-prefixed
//! JSON header, optionally followed by a raw payload whose length the header declares.
//! Both sides cap header and payload sizes before allocating.

use anyhow::{Result, anyhow, ensure};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::ops::Deref;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAX_HEADER_BYTES: usize = 4096;
/// Largest payload a frame may carry: one sealed block, with room for the envelope.
pub const MAX_PAYLOAD_BYTES: usize = crate::lender::MAX_BLOCK_BYTES + 64;

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    /// The payload that follows is `len` bytes of sealed block.
    Put {
        id: String,
        len: u64,
    },
    Get {
        id: String,
    },
    Delete {
        id: String,
    },
    Stat,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq, Default)]
#[serde(deny_unknown_fields)]
pub struct Reply {
    pub ok: bool,
    #[serde(default)]
    pub error: Option<String>,
    /// Length of the payload that follows (non-zero only for a successful get).
    #[serde(default)]
    pub len: u64,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default)]
    pub used: u64,
    #[serde(default)]
    pub quota: u64,
}

/// 应答载荷。本地借出方可以直接共享缓冲区，省掉一次最多 8 MiB 的复制；
/// 网络借出方的字节刚从套接字读出，本来就是一个独占缓冲区。
#[derive(Clone, Debug, Default)]
pub enum Payload {
    #[default]
    Empty,
    Owned(Vec<u8>),
    Shared(Arc<[u8]>),
}

impl Payload {
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

impl Deref for Payload {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        match self {
            Self::Empty => &[],
            Self::Owned(data) => data,
            Self::Shared(data) => data,
        }
    }
}

impl AsRef<[u8]> for Payload {
    fn as_ref(&self) -> &[u8] {
        self
    }
}

impl From<Vec<u8>> for Payload {
    fn from(value: Vec<u8>) -> Self {
        Self::Owned(value)
    }
}

impl From<Arc<[u8]>> for Payload {
    fn from(value: Arc<[u8]>) -> Self {
        Self::Shared(value)
    }
}

impl Reply {
    pub fn failure(message: impl Into<String>) -> Self {
        Self {
            ok: false,
            error: Some(message.into()),
            ..Self::default()
        }
    }
}

pub fn id_to_hex(id: &[u8; 16]) -> String {
    id.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn id_from_hex(text: &str) -> Result<[u8; 16]> {
    ensure!(text.len() == 32, "块编号必须是 32 个十六进制字符");
    let mut id = [0u8; 16];
    for (index, byte) in id.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&text[index * 2..index * 2 + 2], 16)
            .map_err(|_| anyhow!("块编号包含非十六进制字符"))?;
    }
    Ok(id)
}

pub async fn write_frame<W, H>(writer: &mut W, header: &H, payload: &[u8]) -> Result<()>
where
    W: AsyncWrite + Unpin,
    H: Serialize,
{
    let head = serde_json::to_vec(header)?;
    ensure!(head.len() <= MAX_HEADER_BYTES, "帧头过大");
    ensure!(payload.len() <= MAX_PAYLOAD_BYTES, "载荷过大");
    writer.write_u32(head.len() as u32).await?;
    writer.write_all(&head).await?;
    writer.write_all(payload).await?;
    writer.flush().await?;
    Ok(())
}

pub async fn read_header<R, H>(reader: &mut R) -> Result<H>
where
    R: AsyncRead + Unpin,
    H: DeserializeOwned,
{
    let len = reader.read_u32().await? as usize;
    ensure!(len <= MAX_HEADER_BYTES, "帧头过大");
    let mut head = vec![0u8; len];
    reader.read_exact(&mut head).await?;
    Ok(serde_json::from_slice(&head)?)
}

pub async fn read_payload<R>(reader: &mut R, len: u64) -> Result<Vec<u8>>
where
    R: AsyncRead + Unpin,
{
    let len = usize::try_from(len).map_err(|_| anyhow!("载荷过大"))?;
    ensure!(len <= MAX_PAYLOAD_BYTES, "载荷过大");
    let mut payload = vec![0u8; len];
    reader.read_exact(&mut payload).await?;
    Ok(payload)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_request_and_its_payload_survive_a_round_trip() {
        let (mut a, mut b) = tokio::io::duplex(64 * 1024);
        let request = Request::Put {
            id: id_to_hex(&[7; 16]),
            len: 5,
        };
        write_frame(&mut a, &request, b"hello").await.unwrap();
        let read: Request = read_header(&mut b).await.unwrap();
        assert_eq!(read, request);
        assert_eq!(read_payload(&mut b, 5).await.unwrap(), b"hello");
    }

    #[tokio::test]
    async fn an_oversized_header_is_refused_before_it_is_allocated() {
        let (mut a, mut b) = tokio::io::duplex(64);
        a.write_u32((MAX_HEADER_BYTES + 1) as u32).await.unwrap();
        assert!(read_header::<_, Request>(&mut b).await.is_err());
    }

    #[tokio::test]
    async fn an_oversized_payload_is_refused() {
        let (_a, mut b) = tokio::io::duplex(64);
        assert!(
            read_payload(&mut b, (MAX_PAYLOAD_BYTES + 1) as u64)
                .await
                .is_err()
        );
    }

    #[test]
    fn ids_round_trip_and_bad_ids_are_refused() {
        let id = [0xab; 16];
        assert_eq!(id_from_hex(&id_to_hex(&id)).unwrap(), id);
        assert!(id_from_hex("short").is_err());
        assert!(id_from_hex(&"zz".repeat(16)).is_err());
    }

    #[test]
    fn unknown_fields_in_a_request_are_refused() {
        let text = r#"{"op":"get","id":"00000000000000000000000000000000","extra":1}"#;
        assert!(serde_json::from_str::<Request>(text).is_err());
    }
}
