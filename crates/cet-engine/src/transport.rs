//! 提供者传输：本机套接字上的定长帧（docs/18 §6.3、§8.4）。
//!
//! 帧格式：`u32 line_len | u32 blob_len | JSON 行 | blob`。两个长度都是
//! little-endian，且都必须在上限内；读之前先校验，避免对端用一个巨大的
//! 长度把宿主拖进分配。Unix 域套接字文件放在运行时私有目录（0700），
//! 路径由 [`crate::socket_path`] 给出。

use std::io::{Read, Write};

use crate::{
    EngineError, ProviderRequest, ProviderResponse, Result, parse_request, parse_response,
    provider::{MAX_MESSAGE_BYTES, MAX_PAYLOAD_FLOATS},
};

/// 一帧的头部字节数。
pub const FRAME_HEADER_BYTES: usize = 8;
/// blob 的字节上限（f32 数 × 4），与协议层一致。
pub const MAX_BLOB_BYTES: usize = MAX_PAYLOAD_FLOATS * 4;

/// 写一帧：先写两个长度，再写 JSON 行与 blob。全部内容一次性组装，
/// 避免对端看到「长度已发、内容未发」的中间态。
pub fn write_frame<W: Write>(writer: &mut W, line: &[u8], blob: &[u8]) -> Result<()> {
    if line.len() > MAX_MESSAGE_BYTES {
        return Err(EngineError::invalid("消息超过上限"));
    }
    if blob.len() > MAX_BLOB_BYTES {
        return Err(EngineError::invalid("负载超过上限"));
    }
    let mut header = [0u8; FRAME_HEADER_BYTES];
    header[..4].copy_from_slice(&(line.len() as u32).to_le_bytes());
    header[4..].copy_from_slice(&(blob.len() as u32).to_le_bytes());
    writer
        .write_all(&header)
        .and_then(|()| writer.write_all(line))
        .and_then(|()| writer.write_all(blob))
        .and_then(|()| writer.flush())
        .map_err(|error| EngineError::invalid(format!("写入失败：{error}")))
}

/// 读一帧。对端关闭连接返回 `Ok(None)`（正常收尾）；读到一半断开是错误。
pub fn read_frame<R: Read>(reader: &mut R) -> Result<Option<(Vec<u8>, Vec<u8>)>> {
    let mut header = [0u8; FRAME_HEADER_BYTES];
    let mut filled = 0;
    while filled < FRAME_HEADER_BYTES {
        match reader.read(&mut header[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => return Err(EngineError::invalid("连接在帧头中途关闭")),
            Ok(count) => filled += count,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(EngineError::invalid(format!("读取失败：{error}"))),
        }
    }
    let line_len = u32::from_le_bytes(header[..4].try_into().expect("4 bytes")) as usize;
    let blob_len = u32::from_le_bytes(header[4..].try_into().expect("4 bytes")) as usize;
    if line_len > MAX_MESSAGE_BYTES {
        return Err(EngineError::invalid(format!(
            "消息长度 {line_len} 超过上限"
        )));
    }
    if blob_len > MAX_BLOB_BYTES {
        return Err(EngineError::invalid(format!(
            "负载长度 {blob_len} 超过上限"
        )));
    }
    let mut line = vec![0u8; line_len];
    let mut blob = vec![0u8; blob_len];
    reader
        .read_exact(&mut line)
        .and_then(|()| reader.read_exact(&mut blob))
        .map_err(|error| EngineError::invalid(format!("读取负载失败：{error}")))?;
    Ok(Some((line, blob)))
}

/// 一条连接上的请求/响应循环。`handle` 把一条请求变成一条响应；
/// 协议错误不会结束连接（返回可读错误后继续），I/O 错误才结束。
pub fn serve_connection<R: Read, W: Write>(
    reader: &mut R,
    writer: &mut W,
    mut handle: impl FnMut(ProviderRequest, &[u8]) -> (ProviderResponse, Vec<u8>),
) -> Result<()> {
    while let Some((line, blob)) = read_frame(reader)? {
        let (response, out_blob) = match parse_request(&line, &blob) {
            Ok(request) => handle(request, &blob),
            Err(error) => (
                ProviderResponse::Error {
                    message: error.to_string(),
                },
                Vec::new(),
            ),
        };
        let encoded = serde_json::to_vec(&response)
            .map_err(|error| EngineError::invalid(format!("响应编码失败：{error}")))?;
        write_frame(writer, &encoded, &out_blob)?;
    }
    Ok(())
}

/// 客户端：发一条请求并读回一条响应。
pub fn call<S: Read + Write>(
    stream: &mut S,
    request: &ProviderRequest,
    blob: &[u8],
) -> Result<(ProviderResponse, Vec<u8>)> {
    let line = serde_json::to_vec(request)
        .map_err(|error| EngineError::invalid(format!("请求编码失败：{error}")))?;
    write_frame(stream, &line, blob)?;
    let (line, blob) =
        read_frame(stream)?.ok_or_else(|| EngineError::invalid("提供者提前关闭连接"))?;
    Ok((parse_response(&line, &blob)?, blob))
}

#[cfg(unix)]
pub mod unix {
    use super::*;
    use std::{
        io::BufReader,
        os::unix::net::{UnixListener, UnixStream},
        path::{Path, PathBuf},
    };

    /// 监听套接字。绑定前删除陈旧文件；`Drop` 时删除自己的套接字文件。
    pub struct ProviderListener {
        listener: UnixListener,
        path: PathBuf,
    }

    impl ProviderListener {
        pub fn bind(path: impl AsRef<Path>) -> Result<Self> {
            let path = path.as_ref().to_path_buf();
            match std::fs::remove_file(&path) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(EngineError::invalid(format!("无法清理旧的套接字：{error}")));
                }
            }
            let listener = UnixListener::bind(&path)
                .map_err(|error| EngineError::invalid(format!("绑定套接字失败：{error}")))?;
            Ok(Self { listener, path })
        }

        pub fn path(&self) -> &Path {
            &self.path
        }

        /// 接受一条连接，交给调用方决定如何服务（进程主循环用）。
        pub fn accept(&self) -> Result<UnixStream> {
            self.listener
                .accept()
                .map(|(stream, _)| stream)
                .map_err(|error| EngineError::invalid(format!("接受连接失败：{error}")))
        }

        /// 接受一条连接并服务到对端关闭。
        pub fn serve_one(
            &self,
            handle: impl FnMut(ProviderRequest, &[u8]) -> (ProviderResponse, Vec<u8>),
        ) -> Result<()> {
            let stream = self.accept()?;
            Self::serve_stream(stream, handle)
        }

        /// 直接服务一条已建立的连接（测试与进程内宿主共用）。
        pub fn serve_stream(
            stream: UnixStream,
            handle: impl FnMut(ProviderRequest, &[u8]) -> (ProviderResponse, Vec<u8>),
        ) -> Result<()> {
            let mut reader = BufReader::new(
                stream
                    .try_clone()
                    .map_err(|error| EngineError::invalid(format!("复制连接失败：{error}")))?,
            );
            let mut writer = stream;
            serve_connection(&mut reader, &mut writer, handle)
        }
    }

    impl Drop for ProviderListener {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.path);
        }
    }

    /// 客户端连接。连接失败把原因带回给调用方，由运行时决定是否降级。
    pub fn connect(path: impl AsRef<Path>) -> Result<UnixStream> {
        UnixStream::connect(path.as_ref())
            .map_err(|error| EngineError::invalid(format!("连接提供者失败：{error}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{BatchWire, ProviderRequest, ProviderResponse, SequenceWire};

    #[test]
    fn frames_round_trip_through_a_buffer() {
        let request = ProviderRequest::Forward {
            stage_id: 4,
            batch: BatchWire {
                sequences: vec![SequenceWire {
                    id: 1,
                    start_position: 0,
                    tokens: Some(vec![2, 3]),
                    activations_len: 8,
                }],
            },
        };
        let line = serde_json::to_vec(&request).unwrap();
        let mut buffer = Vec::new();
        write_frame(&mut buffer, &line, &[7u8; 8]).unwrap();
        let mut reader = std::io::Cursor::new(buffer);
        let (line, blob) = read_frame(&mut reader).unwrap().unwrap();
        assert_eq!(parse_request(&line, &blob).unwrap(), request);
        assert!(read_frame(&mut reader).unwrap().is_none(), "关闭是正常收尾");
    }

    #[test]
    fn an_oversized_declared_length_is_refused_before_allocating() {
        let mut buffer = Vec::new();
        buffer.extend_from_slice(&(MAX_MESSAGE_BYTES as u32 + 1).to_le_bytes());
        buffer.extend_from_slice(&0u32.to_le_bytes());
        let mut reader = std::io::Cursor::new(buffer);
        let error = read_frame(&mut reader).unwrap_err();
        assert!(error.to_string().contains("超过上限"));
    }

    #[test]
    fn a_truncated_frame_is_an_error_not_a_hang() {
        let mut buffer = Vec::new();
        buffer.extend_from_slice(&4u32.to_le_bytes());
        buffer.extend_from_slice(&0u32.to_le_bytes());
        buffer.extend_from_slice(b"{\"o");
        let mut reader = std::io::Cursor::new(buffer);
        assert!(read_frame(&mut reader).is_err());
    }

    #[test]
    fn a_bad_request_gets_a_readable_error_and_the_connection_survives() {
        let mut input = Vec::new();
        write_frame(&mut input, b"{\"op\":\"nonsense\"}", &[]).unwrap();
        write_frame(&mut input, b"{\"op\":\"hello\"}", &[]).unwrap();
        let mut output = Vec::new();
        serve_connection(&mut std::io::Cursor::new(input), &mut output, |_, _| {
            (
                ProviderResponse::Hello {
                    protocol: crate::PROVIDER_PROTOCOL,
                },
                Vec::new(),
            )
        })
        .unwrap();
        let mut reader = std::io::Cursor::new(output);
        let (line, blob) = read_frame(&mut reader).unwrap().unwrap();
        let response = parse_response(&line, &blob).unwrap();
        match response {
            ProviderResponse::Error { message } => assert!(message.contains("请求格式错误")),
            other => panic!("expected an error response, got {other:?}"),
        }
        let (line, blob) = read_frame(&mut reader).unwrap().unwrap();
        assert_eq!(
            parse_response(&line, &blob).unwrap(),
            ProviderResponse::Hello {
                protocol: crate::PROVIDER_PROTOCOL
            }
        );
    }
}
