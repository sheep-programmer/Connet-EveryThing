//! Bounded binary transfers over the CLI's existing authenticated invoke transport.
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use cet_api::{ApiAction, CmdResult, Command, Query};
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    time::Duration,
};

/// Publish in the same directory without an overwrite window. Android can
/// disallow hard links even in a writable, private directory.
fn publish_download(part: &Path, destination: &Path) -> Result<()> {
    #[cfg(any(target_os = "android", target_os = "linux", target_os = "macos"))]
    {
        use rustix::fs::{CWD, RenameFlags, renameat_with};
        renameat_with(CWD, part, CWD, destination, RenameFlags::NOREPLACE)?;
    }
    #[cfg(not(any(target_os = "android", target_os = "linux", target_os = "macos")))]
    {
        fs::hard_link(part, destination)?;
        if let Err(error) = fs::remove_file(part) {
            eprintln!(
                "download published; could not remove {}: {error}",
                part.display()
            );
        }
    }
    Ok(())
}

/// The most this client will ask for per chunk. The peer may cap it lower, and an older peer does
/// not advertise a cap at all.
const CHUNK_BYTES: usize = 256 * 1024;
const LEGACY_CHUNK_BYTES: usize = 64 * 1024;
const MAX_FILE_BYTES: u64 = 1073741824;
/// Chunks one request or answer may carry.
const CHUNKS_PER_REQUEST: usize = 4;
/// Upload batches kept in flight over a wide-area link. Each batch is a full request, so this is
/// what covers a round trip: one batch per round trip is all a local or LAN link needs, and a peer
/// that only accepts writes in order is never given more than one.
const UPLOAD_WINDOW: usize = 8;
/// Bytes a download keeps in flight. A request that carries several chunks makes the window a
/// matter of bytes rather than requests, which is what a wide-area link is actually waiting on.
/// A local or LAN peer answers fast enough that this is already the whole round trip; asking for
/// more there only queues work on the peer.
pub(crate) const FETCH_BYTES: u64 = 2 * 1024 * 1024;
pub(crate) const FETCH_BYTES_HIGH_LATENCY: u64 = 8 * 1024 * 1024;
/// Round trip above which a link counts as wide-area. Below it the peer's own processing is what
/// a bigger window would be waiting on, not the wire.
const HIGH_LATENCY: Duration = Duration::from_millis(35);

/// Requests that cover `budget` bytes of one-chunk-or-more answers, at most what the transport
/// will have in flight at once. Latency comes from the transport, so nothing is guessed: an
/// unmeasured link (loopback, or a transport without the metric) keeps the conservative budget.
fn fetch_window(latency: Option<Duration>, span: u64) -> usize {
    let budget = match latency {
        Some(rtt) if rtt >= HIGH_LATENCY => FETCH_BYTES_HIGH_LATENCY,
        _ => FETCH_BYTES,
    };
    ((budget / span.max(1)) as usize).clamp(1, cet_net::MAX_BATCH)
}

/// Upload batches to keep in flight. A peer that does not advertise its write-ahead window only
/// accepts writes at the acknowledged offset, so it is given one batch at a time; the window the
/// peer allows then decides how many of those batches fit on the wire.
fn upload_window(ahead: u64, batch: u64, latency: Option<Duration>) -> usize {
    let wide = matches!(latency, Some(rtt) if rtt >= HIGH_LATENCY);
    if ahead == 0 || batch == 0 || !wide {
        return 1;
    }
    ((ahead / batch) as usize).clamp(1, UPLOAD_WINDOW)
}

/// How the transfer engine reaches the backend. `call_many` is the pipelined form: a transport that
/// can have several requests in flight overrides it, anything else falls back to serial calls.
pub trait Invoke {
    fn call(&mut self, action: ApiAction) -> Result<CmdResult>;
    fn call_many(&mut self, actions: Vec<ApiAction>) -> Result<Vec<CmdResult>> {
        actions
            .into_iter()
            .map(|action| self.call(action))
            .collect()
    }
    /// Measured round-trip time to the peer, when the transport has one. A loopback transport
    /// reports none, and the caller then keeps its conservative default.
    fn latency(&self) -> Option<Duration> {
        None
    }
}

impl<F: FnMut(ApiAction) -> Result<CmdResult>> Invoke for F {
    fn call(&mut self, action: ApiAction) -> Result<CmdResult> {
        self(action)
    }
}

/// What the peer accepts in one transfer request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Caps {
    chunk_bytes: usize,
    /// Chunks one request or answer may carry.
    chunks_per_request: usize,
    /// Bytes the peer accepts past the acknowledged offset. Zero means writes must arrive in order.
    write_ahead_bytes: u64,
}

/// A peer without the listing fields: 64 KiB chunks, one per request, strictly in order.
const LEGACY_CAPS: Caps = Caps {
    chunk_bytes: LEGACY_CHUNK_BYTES,
    chunks_per_request: 1,
    write_ahead_bytes: 0,
};

/// Chunk size and batch size the peer accepts. The transfer listing carries both limits for this
/// Pod, and every caller allowed to read or write chunks there is allowed to list its transfers, so
/// negotiation never needs a new privilege. An older peer omits the fields, so the 64 KiB cap and
/// one chunk per request are assumed rather than guessed.
fn caps(invoke: &mut impl Invoke, pod: &str) -> Caps {
    let query = ApiAction::Query {
        query: Query::Transfers { pod_id: pod.into() },
    };
    let Ok(listing) = data(invoke.call(query)) else {
        return LEGACY_CAPS;
    };
    Caps {
        chunk_bytes: listing
            .get("chunk_bytes")
            .and_then(Value::as_u64)
            .map(|limit| (limit as usize).clamp(1, CHUNK_BYTES))
            .unwrap_or(LEGACY_CHUNK_BYTES),
        // Never send more than this build knows how to frame, whatever the peer advertises.
        chunks_per_request: listing
            .get("chunks_per_request")
            .and_then(Value::as_u64)
            .map(|count| (count as usize).clamp(1, CHUNKS_PER_REQUEST))
            .unwrap_or(1),
        // Absent on a peer that only accepts in-order writes, which is exactly what zero means.
        write_ahead_bytes: listing
            .get("write_ahead_bytes")
            .and_then(Value::as_u64)
            .unwrap_or(0),
    }
}

fn data(result: Result<CmdResult>) -> Result<Value> {
    let result = result?;
    if !result.ok {
        if let Some(error) = result.error {
            bail!("{}: {}", error.code, error.message);
        }
        bail!("transfer operation failed");
    }
    result.data.context("missing transfer response")
}

#[derive(Deserialize)]
struct Upload {
    id: String,
    pod_id: String,
    path: String,
    size_bytes: u64,
    received_bytes: u64,
    blake3: String,
    status: String,
}

impl Upload {
    fn matches(&self, pod: &str, path: &str, size: u64, hash: &str) -> Result<()> {
        ensure!(
            self.pod_id == pod
                && self.path == path
                && self.size_bytes == size
                && self.blake3 == hash,
            "upload does not match pod/path/size/BLAKE3; refusing to resume"
        );
        ensure!(!self.id.is_empty(), "missing transfer ID");
        ensure!(self.received_bytes <= size, "invalid upload offset");
        ensure!(
            self.status == "uploading" || self.status == "completed",
            "upload is {}; cannot resume",
            self.status
        );
        if self.status == "completed" {
            ensure!(self.received_bytes == size, "incomplete completed upload");
        }
        Ok(())
    }
}

pub fn upload(
    pod: &str,
    path: &str,
    source: &Path,
    resume: Option<&str>,
    expires_s: u64,
    mut invoke: impl Invoke,
) -> Result<CmdResult> {
    ensure!(
        (60..=86400).contains(&expires_s),
        "expires-s must be 60..86400"
    );
    let mut file = File::open(source).context("open upload source")?;
    let metadata = file.metadata()?;
    ensure!(metadata.is_file(), "upload source must be a regular file");
    let size = metadata.len();
    ensure!(size <= MAX_FILE_BYTES, "upload exceeds 1 GiB");
    let limits = caps(&mut invoke, pod);
    let chunk_limit = limits.chunk_bytes;
    let mut buffer = vec![0u8; chunk_limit];
    let mut hasher = blake3::Hasher::new();
    let mut hashed = 0u64;
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hashed += count as u64;
        ensure!(hashed <= size, "upload source changed while hashing");
        hasher.update(&buffer[..count]);
    }
    ensure!(hashed == size, "upload source changed while hashing");
    let hash = hasher.finalize().to_hex().to_string();
    let value = data(invoke.call(match resume {
        Some(id) => ApiAction::Query {
            query: Query::Transfer {
                pod_id: pod.into(),
                transfer_id: id.into(),
            },
        },
        None => ApiAction::Command {
            command: Command::BeginUpload {
                pod_id: pod.into(),
                path: path.into(),
                size_bytes: size,
                blake3: hash.clone(),
                expires_s,
            },
        },
    }))?;
    let transfer: Upload =
        serde_json::from_value(value.clone()).context("invalid upload response")?;
    transfer.matches(pod, path, size, &hash)?;
    if let Some(id) = resume {
        ensure!(transfer.id == id, "server returned a different transfer ID");
    }
    let id = transfer.id;
    eprintln!("transfer_id={id}");
    std::io::stderr().flush()?;
    let run = (|| -> Result<CmdResult> {
        if transfer.status == "completed" {
            return Ok(CmdResult::ok_with(value));
        }
        let mut offset = transfer.received_bytes;
        file.seek(SeekFrom::Start(offset))?;
        // One request per batch: the peer flushes and acknowledges the whole batch once, so a
        // wide-area link pays one round trip per batch instead of one per chunk. A peer that
        // accepts writes ahead of the acknowledged offset takes several batches at once, which is
        // what keeps that link busy for the whole round trip.
        let batch_bytes = (limits.chunks_per_request * chunk_limit) as u64;
        let window = upload_window(limits.write_ahead_bytes, batch_bytes, invoke.latency());
        // Every acknowledgement after this loop covers the same durable frontier: in-order peers
        // report exactly the batch just written, and pipelining peers report where the contiguous
        // flushed prefix ends, which may trail the batch they are answering.
        let mut frontier = offset;
        while offset < size {
            let mut actions = Vec::with_capacity(window);
            let mut ends = Vec::with_capacity(window);
            for _ in 0..window {
                if offset >= size {
                    break;
                }
                let start = offset;
                let mut encoded = Vec::with_capacity(limits.chunks_per_request);
                while encoded.len() < limits.chunks_per_request && offset < size {
                    let count = (size - offset).min(chunk_limit as u64) as usize;
                    file.read_exact(&mut buffer[..count])
                        .context("upload source changed or unreadable")?;
                    encoded.push(STANDARD.encode(&buffer[..count]));
                    offset += count as u64;
                }
                let command = if encoded.len() == 1 {
                    Command::WriteUploadChunk {
                        pod_id: pod.into(),
                        transfer_id: id.clone(),
                        offset: start,
                        data_base64: encoded.swap_remove(0),
                    }
                } else {
                    Command::WriteUploadChunks {
                        pod_id: pod.into(),
                        transfer_id: id.clone(),
                        offset: start,
                        data_base64: encoded,
                    }
                };
                ends.push(offset);
                actions.push(ApiAction::Command { command });
            }
            let answers = invoke.call_many(actions)?;
            ensure!(answers.len() == ends.len(), "incomplete upload batch");
            for (end, answer) in ends.into_iter().zip(answers) {
                let ack: Upload = serde_json::from_value(data(Ok(answer))?)
                    .context("invalid chunk acknowledgement")?;
                ack.matches(pod, path, size, &hash)?;
                ensure!(
                    ack.id == id && ack.status == "uploading",
                    "unexpected upload acknowledgement"
                );
                if window == 1 {
                    ensure!(
                        ack.received_bytes == end,
                        "unexpected acknowledged upload offset"
                    );
                }
                frontier = frontier.max(ack.received_bytes);
            }
        }
        ensure!(
            frontier == size,
            "upload acknowledged only {frontier} of {size} bytes; resume the transfer"
        );
        ensure!(
            file.read(&mut buffer[..1])? == 0 && file.metadata()?.len() == size,
            "upload source changed during transfer"
        );
        let value = data(invoke.call(ApiAction::Command {
            command: Command::CompleteUpload {
                pod_id: pod.into(),
                transfer_id: id.clone(),
            },
        }))?;
        let completed: Upload = serde_json::from_value(value.clone())?;
        completed.matches(pod, path, size, &hash)?;
        ensure!(
            completed.id == id && completed.status == "completed",
            "upload did not complete"
        );
        Ok(CmdResult::ok_with(value))
    })();
    run.with_context(|| format!("upload interrupted; resume with --resume {id}"))
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
struct FileInfo {
    path: String,
    size_bytes: u64,
    blake3: String,
}

/// A chunk answer carries one encoded chunk, or a list of them when the peer batched the read.
#[derive(Deserialize)]
#[serde(untagged)]
enum ChunkData {
    One(String),
    Many(Vec<String>),
}

impl ChunkData {
    fn into_parts(self) -> Vec<String> {
        match self {
            Self::One(part) => vec![part],
            Self::Many(parts) => parts,
        }
    }
}

#[derive(Deserialize)]
struct Chunk {
    offset: u64,
    size_bytes: u64,
    data_base64: ChunkData,
    eof: bool,
}

#[derive(Debug, Deserialize, Serialize)]
struct DownloadMeta {
    pod_id: String,
    path: String,
    info: FileInfo,
}

fn part_path(destination: &Path) -> PathBuf {
    let mut name = destination.as_os_str().to_os_string();
    name.push(".part");
    PathBuf::from(name)
}

fn part_meta_path(destination: &Path) -> PathBuf {
    let mut name = destination.as_os_str().to_os_string();
    name.push(".part.meta");
    PathBuf::from(name)
}

fn part_lock_path(destination: &Path) -> PathBuf {
    let mut name = destination.as_os_str().to_os_string();
    name.push(".part.lock");
    PathBuf::from(name)
}

fn require_absent(path: &Path) -> Result<()> {
    match fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
        Ok(_) => bail!("destination already exists: {}", path.display()),
    }
}

fn regular_private_file(path: &Path, label: &str) -> Result<fs::Metadata> {
    let metadata = fs::symlink_metadata(path)
        .with_context(|| format!("{label} does not exist: {}", path.display()))?;
    ensure!(
        metadata.is_file() && !metadata.file_type().is_symlink(),
        "{label} must be a regular file and cannot be a symlink: {}",
        path.display()
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        ensure!(
            metadata.nlink() == 1,
            "{label} must not be hard-linked: {}",
            path.display()
        );
    }
    Ok(metadata)
}

fn open_download_lock(path: &Path) -> Result<File> {
    if path.exists() {
        regular_private_file(path, "download lock")?;
    }
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    let file = options.open(path).with_context(|| {
        format!(
            "cannot open download lock {}; another download may be active",
            path.display()
        )
    })?;
    let opened = file.metadata()?;
    ensure!(
        opened.is_file(),
        "download lock is not a regular file: {}",
        path.display()
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        ensure!(opened.nlink() == 1, "download lock must not be hard-linked");
    }
    file.lock_exclusive().with_context(|| {
        format!(
            "cannot lock download destination {}; another download is active",
            path.display()
        )
    })?;
    Ok(file)
}

fn open_partial(path: &Path, resume: bool) -> Result<File> {
    let mut options = OpenOptions::new();
    options.read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    if resume {
        #[cfg_attr(not(unix), allow(unused_variables))]
        let before = regular_private_file(path, "partial download")?;
        let file = options
            .open(path)
            .with_context(|| format!("open partial file {}", path.display()))?;
        let opened = file.metadata()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            ensure!(
                before.dev() == opened.dev() && before.ino() == opened.ino(),
                "partial download changed while opening"
            );
        }
        ensure!(opened.is_file(), "partial download is not a regular file");
        Ok(file)
    } else {
        options.create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let file = options.open(path).with_context(|| {
            format!(
                "cannot create private partial file {}; existing partial files require --resume and matching metadata",
                path.display()
            )
        })?;
        let opened = file.metadata()?;
        ensure!(opened.is_file(), "partial download is not a regular file");
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            ensure!(
                opened.nlink() == 1,
                "partial download must not be hard-linked"
            );
        }
        Ok(file)
    }
}

fn write_download_meta(path: &Path, meta: &DownloadMeta) -> Result<()> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    let mut file = options
        .open(path)
        .with_context(|| format!("cannot create download metadata {}", path.display()))?;
    serde_json::to_writer(&mut file, meta)?;
    file.write_all(b"\n")?;
    file.sync_all()?;
    Ok(())
}

fn read_download_meta(path: &Path) -> Result<DownloadMeta> {
    regular_private_file(path, "download metadata")?;
    let file = OpenOptions::new().read(true).open(path)?;
    let mut text = String::new();
    file.take(64 * 1024).read_to_string(&mut text)?;
    ensure!(text.len() <= 64 * 1024, "download metadata is too large");
    serde_json::from_str(&text).context("invalid download metadata")
}

pub fn download(
    pod: &str,
    path: &str,
    destination: &Path,
    resume: bool,
    mut invoke: impl Invoke,
) -> Result<CmdResult> {
    require_absent(destination)?;
    let lock_path = part_lock_path(destination);
    let download_lock = open_download_lock(&lock_path)?;
    let query = || ApiAction::Query {
        query: Query::FileInfo {
            pod_id: pod.into(),
            path: path.into(),
        },
    };
    let info: FileInfo = serde_json::from_value(data(invoke.call(query()))?)?;
    ensure!(
        info.path == path && info.size_bytes <= MAX_FILE_BYTES,
        "invalid file metadata"
    );
    ensure!(
        info.blake3.len() == 64
            && info
                .blake3
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
        "invalid remote BLAKE3"
    );
    let part = part_path(destination);
    let meta_path = part_meta_path(destination);
    let meta = DownloadMeta {
        pod_id: pod.to_owned(),
        path: path.to_owned(),
        info: info.clone(),
    };
    if resume {
        let saved = read_download_meta(&meta_path)?;
        ensure!(
            saved.pod_id == meta.pod_id && saved.path == meta.path && saved.info == meta.info,
            "partial download metadata does not match this Pod, path, size or BLAKE3"
        );
    } else {
        require_absent(&part)?;
        require_absent(&meta_path)?;
    }
    let mut file = open_partial(&part, resume)?;
    if !resume {
        write_download_meta(&meta_path, &meta)?;
    }
    // Negotiate last: the local preconditions above reject a bad destination without a round trip.
    let limits = caps(&mut invoke, pod);
    let chunk_limit = limits.chunk_bytes;
    let per_request = limits.chunks_per_request;
    // The metadata request above already opened the session, so this is the link's real latency
    // rather than a handshake. The budget is in bytes, so a request that answers with a batch of
    // chunks covers `per_request` times as much of it as a single chunk would.
    let window = fetch_window(invoke.latency(), (chunk_limit * per_request) as u64);
    let run = (|| -> Result<CmdResult> {
        let partial_len = file.metadata()?.len();
        ensure!(
            partial_len <= info.size_bytes,
            "partial download is larger than remote file"
        );
        file.seek(SeekFrom::Start(0))?;
        let mut hash = blake3::Hasher::new();
        let mut hashed = 0u64;
        let mut buffer = vec![0u8; chunk_limit];
        while hashed < partial_len {
            let count =
                file.read(&mut buffer[..(partial_len - hashed).min(chunk_limit as u64) as usize])?;
            ensure!(count > 0, "partial download ended unexpectedly");
            hash.update(&buffer[..count]);
            hashed += count as u64;
        }
        let mut offset = partial_len;
        file.seek(SeekFrom::Start(offset))?;
        // Read a window of spans per round trip and write them in order. Every expected offset and
        // length is fixed before the requests go out, so an answer that does not line up means the
        // remote file moved under us, not that the pipeline is off. A span is one request: either
        // a single chunk or, with a peer that batches, several of them.
        loop {
            let mut wanted = Vec::with_capacity(window);
            let mut cursor = offset;
            while wanted.len() < window && cursor < info.size_bytes {
                let remaining = info.size_bytes - cursor;
                // The last span asks for exactly the chunks that are left, so its length is as
                // deterministic as the interior ones.
                let chunks = remaining
                    .div_ceil(chunk_limit as u64)
                    .clamp(1, per_request as u64) as u32;
                let expected = (chunk_limit as u64 * u64::from(chunks)).min(remaining);
                wanted.push((cursor, chunks, expected));
                cursor += expected;
            }
            // Even an empty file (or a complete partial) gets one request, verifying its EOF contract.
            if wanted.is_empty() {
                wanted.push((offset, 1, 0));
            }
            let actions = wanted
                .iter()
                .map(|&(offset, chunks, _)| ApiAction::Query {
                    query: if chunks == 1 {
                        Query::ReadFileChunk {
                            pod_id: pod.into(),
                            path: path.into(),
                            offset,
                            limit: chunk_limit as u32,
                        }
                    } else {
                        Query::ReadFileChunks {
                            pod_id: pod.into(),
                            path: path.into(),
                            offset,
                            limit: chunk_limit as u32,
                            count: chunks,
                        }
                    },
                })
                .collect();
            let answers = invoke.call_many(actions)?;
            ensure!(answers.len() == wanted.len(), "incomplete chunk batch");
            let mut eof = false;
            for ((expected_offset, chunks, expected_len), answer) in wanted.into_iter().zip(answers)
            {
                let chunk: Chunk = serde_json::from_value(data(Ok(answer))?)?;
                ensure!(
                    chunk.offset == expected_offset && chunk.size_bytes == info.size_bytes,
                    "remote file changed or returned an invalid chunk offset"
                );
                let parts = chunk.data_base64.into_parts();
                ensure!(
                    parts.len() <= chunks as usize,
                    "remote peer sent more chunks than were asked for"
                );
                let mut bytes = Vec::with_capacity(expected_len as usize);
                let mut lengths = Vec::with_capacity(parts.len());
                for part in &parts {
                    ensure!(
                        part.len() <= chunk_limit.div_ceil(3) * 4,
                        "oversized remote chunk"
                    );
                    let decoded = STANDARD.decode(part).context("invalid remote base64")?;
                    ensure!(decoded.len() <= chunk_limit, "oversized remote chunk");
                    lengths.push(decoded.len());
                    bytes.extend_from_slice(&decoded);
                }
                ensure!(
                    bytes.len() as u64 == expected_len,
                    "remote peer returned an unexpected amount of data"
                );
                // A short chunk before the last would shift every later offset in the span.
                ensure!(
                    lengths
                        .split_last()
                        .is_none_or(|(_, rest)| rest.iter().all(|len| *len == chunk_limit)),
                    "short remote chunk"
                );
                ensure!(
                    chunk.eof == (expected_offset + bytes.len() as u64 == info.size_bytes),
                    "inconsistent remote EOF"
                );
                ensure!(
                    !bytes.is_empty() || chunk.eof,
                    "remote chunk made no progress"
                );
                offset += bytes.len() as u64;
                file.write_all(&bytes)?;
                hash.update(&bytes);
                if chunk.eof {
                    eof = true;
                    break;
                }
            }
            if eof {
                break;
            }
        }
        ensure!(
            hash.finalize().to_hex().as_str() == info.blake3,
            "download BLAKE3 mismatch; remote file changed"
        );
        let after: FileInfo = serde_json::from_value(data(invoke.call(query()))?)?;
        ensure!(after == info, "remote file changed during download");
        file.sync_all()?;
        publish_download(&part, destination).context("atomic create-only publication failed")?;
        if let Err(error) = fs::remove_file(&meta_path) {
            eprintln!(
                "download published; could not remove {}: {error}",
                meta_path.display()
            );
        }
        FileExt::unlock(&download_lock)?;
        if let Err(error) = fs::remove_file(&lock_path) {
            eprintln!(
                "download published; could not remove {}: {error}",
                lock_path.display()
            );
        }
        Ok(CmdResult::ok_with(json!({"path":path,"file":destination,
            "size_bytes":info.size_bytes,"blake3":info.blake3,"status":"completed"})))
    })();
    run.with_context(|| {
        format!(
            "download incomplete; partial file retained at {} (resume with --resume)",
            part.display()
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Temp(PathBuf);
    impl Temp {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "cet-transfers-{}",
                cet_net::SecretKey::generate().public()
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn fixture() -> Vec<u8> {
        (0..CHUNK_BYTES * 5 + 17).map(|i| (i % 251) as u8).collect()
    }

    fn info(bytes: &[u8]) -> CmdResult {
        CmdResult::ok_with(json!({"path":"binary", "size_bytes":bytes.len(),
            "blake3":blake3::hash(bytes).to_hex().to_string()}))
    }

    /// The transfer listing a peer uses to advertise its chunk, batch and write-ahead limits.
    fn listing_result() -> CmdResult {
        CmdResult::ok_with(
            json!({"transfers":[],"chunk_bytes":CHUNK_BYTES,"chunks_per_request":CHUNKS_PER_REQUEST,
                "write_ahead_bytes":32 * 1024 * 1024}),
        )
    }

    fn is_listing(action: &ApiAction) -> bool {
        matches!(
            action,
            ApiAction::Query {
                query: Query::Transfers { .. }
            }
        )
    }

    fn is_write(action: &ApiAction) -> bool {
        matches!(
            action,
            ApiAction::Command {
                command: Command::WriteUploadChunk { .. }
                    | Command::WriteUploadChunks { .. }
                    | Command::CompleteUpload { .. }
            }
        )
    }

    /// Either chunk read: a single chunk from an older peer, a batch from this one.
    fn is_chunk_read(action: &ApiAction) -> bool {
        matches!(
            action,
            ApiAction::Query {
                query: Query::ReadFileChunk { .. } | Query::ReadFileChunks { .. }
            }
        )
    }

    #[test]
    fn caps_follow_the_peer_limits_with_a_conservative_fallback() {
        let peer = |value: Value| move |_| Ok(CmdResult::ok_with(value.clone()));
        assert_eq!(
            caps(&mut peer(json!({"transfers":[]})), "p1"),
            LEGACY_CAPS,
            "a peer that advertises nothing keeps its 64 KiB, one-chunk limit"
        );
        assert_eq!(
            caps(&mut peer(json!({"chunk_bytes":64 * 1024})), "p1"),
            Caps {
                chunk_bytes: 64 * 1024,
                chunks_per_request: 1,
                write_ahead_bytes: 0
            }
        );
        assert_eq!(
            caps(
                &mut peer(json!({"chunk_bytes":CHUNK_BYTES,"chunks_per_request":2})),
                "p1"
            ),
            Caps {
                chunk_bytes: CHUNK_BYTES,
                chunks_per_request: 2,
                write_ahead_bytes: 0
            }
        );
        assert_eq!(
            caps(
                &mut peer(json!({"chunk_bytes":CHUNK_BYTES,"write_ahead_bytes":1 << 20})),
                "p1"
            ),
            Caps {
                chunk_bytes: CHUNK_BYTES,
                chunks_per_request: 1,
                write_ahead_bytes: 1 << 20
            },
            "a peer that accepts writes ahead advertises how far"
        );
        assert_eq!(
            caps(
                &mut peer(json!({"chunk_bytes":1024 * 1024,"chunks_per_request":64})),
                "p1"
            ),
            Caps {
                chunk_bytes: CHUNK_BYTES,
                chunks_per_request: CHUNKS_PER_REQUEST,
                write_ahead_bytes: 0
            },
            "never ask for more than this client was built to frame"
        );
        assert_eq!(
            caps(
                &mut peer(json!({"chunk_bytes":0,"chunks_per_request":0})),
                "p1"
            ),
            Caps {
                chunk_bytes: 1,
                chunks_per_request: 1,
                write_ahead_bytes: 0
            },
            "an unusable advertised cap still yields a valid request"
        );
        assert_eq!(
            caps(&mut |_| Ok(CmdResult::err("forbidden", "no")), "p1"),
            LEGACY_CAPS,
            "a peer that refuses the listing is treated as an older peer"
        );
    }

    #[test]
    fn fetch_window_widens_only_for_a_measured_wide_area_link() {
        let span = CHUNK_BYTES as u64 * CHUNKS_PER_REQUEST as u64;
        let bay = (FETCH_BYTES / span) as usize;
        let wide = (FETCH_BYTES_HIGH_LATENCY / span) as usize;
        assert_eq!(fetch_window(None, span), bay);
        assert_eq!(
            fetch_window(Some(Duration::from_millis(1)), span),
            bay,
            "a local link already has the whole round trip in flight"
        );
        assert_eq!(
            fetch_window(Some(HIGH_LATENCY - Duration::from_millis(1)), span),
            bay
        );
        assert_eq!(fetch_window(Some(HIGH_LATENCY), span), wide);
        assert_eq!(fetch_window(Some(Duration::from_millis(100)), span), wide);
        // A smaller span buys more requests, and the transport's batch cap is the hard ceiling.
        assert_eq!(
            fetch_window(None, LEGACY_CHUNK_BYTES as u64),
            cet_net::MAX_BATCH
        );
        assert_eq!(fetch_window(Some(HIGH_LATENCY), 1), cet_net::MAX_BATCH);
    }

    #[test]
    fn upload_window_needs_both_a_wide_link_and_a_peer_that_accepts_writes_ahead() {
        let batch = CHUNK_BYTES as u64 * CHUNKS_PER_REQUEST as u64;
        let wide = Some(Duration::from_millis(100));
        assert_eq!(
            upload_window(32 * 1024 * 1024, batch, wide),
            UPLOAD_WINDOW,
            "a pipelining peer on a wide link takes a round trip of batches"
        );
        assert_eq!(
            upload_window(0, batch, wide),
            1,
            "an in-order peer must see one batch at a time"
        );
        assert_eq!(
            upload_window(32 * 1024 * 1024, batch, None),
            1,
            "a local link pays no round trip worth hiding"
        );
        assert_eq!(
            upload_window(batch, batch, wide),
            1,
            "never send more than the peer's write-ahead window"
        );
        assert_eq!(
            upload_window(32 * 1024 * 1024, 1, wide),
            UPLOAD_WINDOW,
            "a tiny batch still stops at the client's own ceiling"
        );
    }

    fn read_action(action: ApiAction, bytes: &[u8]) -> Result<CmdResult> {
        match action {
            ApiAction::Query {
                query: Query::Transfers { .. },
            } => Ok(listing_result()),
            ApiAction::Query {
                query: Query::FileInfo { .. },
            } => Ok(info(bytes)),
            ApiAction::Query {
                query: Query::ReadFileChunk { offset, limit, .. },
            } => {
                let end = (offset as usize + limit as usize).min(bytes.len());
                Ok(CmdResult::ok_with(
                    json!({"offset":offset,"size_bytes":bytes.len(),
                    "data_base64":STANDARD.encode(&bytes[offset as usize..end]),"eof":end == bytes.len()}),
                ))
            }
            ApiAction::Query {
                query:
                    Query::ReadFileChunks {
                        offset,
                        limit,
                        count,
                        ..
                    },
            } => {
                let end = (offset as usize + limit as usize * count as usize).min(bytes.len());
                let parts: Vec<String> = bytes[offset as usize..end]
                    .chunks(limit as usize)
                    .map(|chunk| STANDARD.encode(chunk))
                    .collect();
                Ok(CmdResult::ok_with(
                    json!({"offset":offset,"size_bytes":bytes.len(),
                    "data_base64":parts,"eof":end == bytes.len()}),
                ))
            }
            _ => panic!("unexpected action"),
        }
    }

    #[test]
    fn upload_resumes_from_backend_offset_and_handles_completed_retry() {
        let tmp = Temp::new();
        let source = tmp.0.join("source");
        let bytes = fixture();
        fs::write(&source, &bytes).unwrap();
        // Resume a partial (not necessarily chunk-aligned) upload.
        let mut received = bytes[..12345].to_vec();
        let mut completed = false;
        let mut batched = false;
        let mut calls = 0;
        let mut invoke = |action| {
            calls += 1;
            if is_listing(&action) {
                return Ok(listing_result());
            }
            match action {
                ApiAction::Query {
                    query: Query::Transfer { transfer_id, .. },
                } => assert_eq!(transfer_id, "u1"),
                ApiAction::Command {
                    command:
                        Command::WriteUploadChunk {
                            offset,
                            data_base64,
                            ..
                        },
                } => {
                    assert_eq!(offset, received.len() as u64);
                    let chunk = STANDARD.decode(data_base64).unwrap();
                    assert!(chunk.len() <= CHUNK_BYTES);
                    received.extend(chunk);
                }
                ApiAction::Command {
                    command:
                        Command::WriteUploadChunks {
                            offset,
                            data_base64,
                            ..
                        },
                } => {
                    assert_eq!(offset, received.len() as u64);
                    assert!((2..=CHUNKS_PER_REQUEST).contains(&data_base64.len()));
                    batched = true;
                    for chunk in data_base64 {
                        let chunk = STANDARD.decode(chunk).unwrap();
                        assert!(chunk.len() <= CHUNK_BYTES);
                        received.extend(chunk);
                    }
                }
                ApiAction::Command {
                    command: Command::CompleteUpload { .. },
                } => {
                    assert_eq!(received, bytes);
                    completed = true;
                }
                _ => panic!("resume must not begin a new upload"),
            }
            Ok(CmdResult::ok_with(
                json!({"id":"u1","pod_id":"p1","path":"binary",
                "size_bytes":bytes.len(),"received_bytes":received.len(),
                "blake3":blake3::hash(&bytes).to_hex().to_string(),
                "status":if completed {"completed"} else {"uploading"}}),
            ))
        };
        upload("p1", "binary", &source, Some("u1"), 86400, &mut invoke).unwrap();
        // A lost completion response can safely be recovered without another write.
        upload("p1", "binary", &source, Some("u1"), 86400, &mut invoke).unwrap();
        assert!(completed && batched && calls >= 7);
    }

    /// A peer that accepts writes ahead and answers a batch in whatever order it ran them, like the
    /// real core does when several requests are in flight at once.
    struct Pipelining {
        bytes: Vec<u8>,
        written: Vec<bool>,
        frontier: u64,
        file: Vec<u8>,
        rounds: Vec<usize>,
        completed: bool,
    }
    impl Pipelining {
        fn new(bytes: Vec<u8>) -> Self {
            Self {
                file: vec![0; bytes.len()],
                written: vec![false; bytes.len()],
                frontier: 0,
                rounds: Vec::new(),
                completed: false,
                bytes,
            }
        }
        fn flush(&mut self, offset: u64, data: &[u8]) {
            let start = offset as usize;
            self.file[start..start + data.len()].copy_from_slice(data);
            self.written[start..start + data.len()].fill(true);
            while self.written.get(self.frontier as usize) == Some(&true) {
                self.frontier += 1;
            }
        }
        fn answer(&self) -> CmdResult {
            CmdResult::ok_with(json!({"id":"u1","pod_id":"p1","path":"binary",
                "size_bytes":self.bytes.len(),"received_bytes":self.frontier,
                "blake3":blake3::hash(&self.bytes).to_hex().to_string(),
                "status":if self.completed {"completed"} else {"uploading"}}))
        }
    }
    impl Invoke for Pipelining {
        fn call(&mut self, action: ApiAction) -> Result<CmdResult> {
            let mut answers = self.call_many(vec![action])?;
            Ok(answers.remove(0))
        }
        fn call_many(&mut self, actions: Vec<ApiAction>) -> Result<Vec<CmdResult>> {
            if actions.iter().any(is_listing) {
                return Ok(vec![listing_result()]);
            }
            if !actions.iter().any(is_write) {
                // Begin/resume handshake: no bytes move, so no round trip of its own.
                return Ok(vec![self.answer(); actions.len()]);
            }
            self.rounds.push(actions.len());
            let mut answers = Vec::with_capacity(actions.len());
            // Reverse order on purpose: the acknowledgement of an earlier batch then trails it.
            for action in actions.into_iter().rev() {
                match action {
                    ApiAction::Command {
                        command:
                            Command::WriteUploadChunk {
                                offset,
                                data_base64,
                                ..
                            },
                    } => {
                        let data = STANDARD.decode(data_base64).unwrap();
                        self.flush(offset, &data);
                    }
                    ApiAction::Command {
                        command:
                            Command::WriteUploadChunks {
                                offset,
                                data_base64,
                                ..
                            },
                    } => {
                        let mut cursor = offset as usize;
                        for chunk in data_base64 {
                            let data = STANDARD.decode(chunk).unwrap();
                            assert!(data.len() <= CHUNK_BYTES);
                            self.flush(cursor as u64, &data);
                            cursor += data.len();
                        }
                    }
                    ApiAction::Command {
                        command: Command::CompleteUpload { .. },
                    } => {
                        assert_eq!(self.frontier as usize, self.bytes.len());
                        self.completed = true;
                    }
                    _ => panic!("unexpected action"),
                }
                answers.push(self.answer());
            }
            answers.reverse();
            Ok(answers)
        }
        fn latency(&self) -> Option<Duration> {
            Some(Duration::from_millis(100))
        }
    }
    // The test keeps the peer to inspect what the transfer did with it.
    impl Invoke for &mut Pipelining {
        fn call(&mut self, action: ApiAction) -> Result<CmdResult> {
            (**self).call(action)
        }
        fn call_many(&mut self, actions: Vec<ApiAction>) -> Result<Vec<CmdResult>> {
            (**self).call_many(actions)
        }
        fn latency(&self) -> Option<Duration> {
            (**self).latency()
        }
    }

    #[test]
    fn a_wide_area_link_keeps_a_round_trip_of_batches_in_flight() {
        let tmp = Temp::new();
        let source = tmp.0.join("source");
        // Forty-one chunks: eleven batches, more than one window's worth.
        let bytes: Vec<u8> = (0..CHUNK_BYTES * 40 + 5).map(|i| (i % 251) as u8).collect();
        fs::write(&source, &bytes).unwrap();
        let mut peer = Pipelining::new(bytes.clone());
        upload("p1", "binary", &source, None, 86400, &mut peer).unwrap();
        assert!(peer.completed);
        assert_eq!(peer.file, bytes, "every batch landed at its own offset");
        assert_eq!(
            peer.rounds.iter().copied().max(),
            Some(UPLOAD_WINDOW),
            "a wide-area link fills the whole window before waiting"
        );
        assert_eq!(
            peer.rounds.len(),
            3,
            "eleven batches are two windows plus completion, not eleven round trips"
        );
    }

    #[test]
    fn a_peer_without_the_batch_field_keeps_one_chunk_requests() {
        let tmp = Temp::new();
        let source = tmp.0.join("source");
        let bytes = fixture();
        fs::write(&source, &bytes).unwrap();
        let mut received = Vec::new();
        let mut completed = false;
        upload("p1", "binary", &source, None, 86400, |action| {
            match action {
                ApiAction::Query {
                    query: Query::Transfers { .. },
                } => {
                    return Ok(CmdResult::ok_with(
                        json!({"transfers":[],"chunk_bytes":CHUNK_BYTES}),
                    ));
                }
                ApiAction::Command {
                    command:
                        Command::WriteUploadChunk {
                            offset,
                            data_base64,
                            ..
                        },
                } => {
                    assert_eq!(offset, received.len() as u64);
                    received.extend(STANDARD.decode(data_base64).unwrap());
                }
                ApiAction::Command {
                    command: Command::WriteUploadChunks { .. },
                } => panic!("a peer that never advertised a batch must not receive one"),
                ApiAction::Command {
                    command: Command::CompleteUpload { .. },
                } => completed = received == bytes,
                _ => (),
            }
            Ok(CmdResult::ok_with(
                json!({"id":"u1","pod_id":"p1","path":"binary","size_bytes":bytes.len(),
                "received_bytes":received.len(),"blake3":blake3::hash(&bytes).to_hex().to_string(),
                "status":if completed {"completed"} else {"uploading"}}),
            ))
        })
        .unwrap();
        assert!(completed);
        assert_eq!(received, bytes);
    }

    #[test]
    fn resume_mismatch_and_invalid_ack_never_complete() {
        let tmp = Temp::new();
        let source = tmp.0.join("source");
        fs::write(&source, b"abc").unwrap();
        for field in [
            "pod_id",
            "path",
            "size_bytes",
            "blake3",
            "id",
            "received_bytes",
            "status",
        ] {
            let mut reply = json!({"id":"u1","pod_id":"p1","path":"binary","size_bytes":3,
                "received_bytes":0,"blake3":blake3::hash(b"abc").to_hex().to_string(),"status":"uploading"});
            reply[field] = if matches!(field, "size_bytes" | "received_bytes") {
                json!(4)
            } else {
                json!("wrong")
            };
            let mut calls = 0;
            assert!(
                upload("p1", "binary", &source, Some("u1"), 86400, |action| {
                    if is_listing(&action) {
                        return Ok(listing_result());
                    }
                    calls += 1;
                    Ok(CmdResult::ok_with(reply.clone()))
                })
                .is_err()
            );
            assert_eq!(calls, 1, "must not write on {field} mismatch");
        }
    }

    #[test]
    fn binary_and_empty_download_are_private_and_create_only() {
        let tmp = Temp::new();
        for (name, bytes) in [("binary", fixture()), ("empty", vec![])] {
            let destination = tmp.0.join(name);
            download("p1", "binary", &destination, false, |action| {
                read_action(action, &bytes)
            })
            .unwrap();
            assert_eq!(fs::read(&destination).unwrap(), bytes);
            assert!(!part_path(&destination).exists());
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                assert_eq!(
                    fs::metadata(&destination).unwrap().permissions().mode() & 0o777,
                    0o600
                );
            }
            assert!(
                download("p1", "binary", &destination, false, |_| panic!(
                    "must not overwrite"
                ))
                .is_err()
            );
        }
    }

    #[test]
    fn a_batching_peer_is_asked_once_per_span_and_an_older_one_once_per_chunk() {
        let tmp = Temp::new();
        let bytes = fixture();
        for (listing, spans) in [(listing_result(), true), (legacy_listing(), false)] {
            let destination = tmp.0.join(if spans { "batch" } else { "single" });
            let mut batched = 0;
            let mut full = 0;
            let mut single = 0;
            download("p1", "binary", &destination, false, |action| {
                match &action {
                    ApiAction::Query {
                        query: Query::ReadFileChunks { count, .. },
                    } => {
                        assert!((1..=CHUNKS_PER_REQUEST).contains(&(*count as usize)));
                        batched += 1;
                        if *count as usize == CHUNKS_PER_REQUEST {
                            full += 1;
                        }
                    }
                    ApiAction::Query {
                        query: Query::ReadFileChunk { .. },
                    } => single += 1,
                    ApiAction::Query {
                        query: Query::Transfers { .. },
                    } => return Ok(listing.clone()),
                    _ => (),
                }
                read_action(action, &bytes)
            })
            .unwrap();
            assert_eq!(fs::read(&destination).unwrap(), bytes);
            if spans {
                assert!(
                    full >= 1 && single == 0,
                    "a batch peer gets spanned answers"
                );
            } else {
                assert_eq!(batched, 0, "an older peer must never see a batch query");
                assert!(single >= 1);
            }
        }
    }

    /// The listing an older peer answers with: chunk size only, one chunk per request.
    fn legacy_listing() -> CmdResult {
        CmdResult::ok_with(json!({"transfers":[],"chunk_bytes":LEGACY_CHUNK_BYTES}))
    }

    #[test]
    fn download_resume_binds_metadata_and_republishes_create_only() {
        let tmp = Temp::new();
        // Ten chunks: the first window lands on disk, the next one fails.
        let bytes: Vec<u8> = (0..CHUNK_BYTES * 9 + 1).map(|i| (i % 251) as u8).collect();
        let destination = tmp.0.join("resume");
        let window = fetch_window(None, (CHUNK_BYTES * CHUNKS_PER_REQUEST) as u64);
        let mut chunks = 0;
        assert!(
            download("p1", "binary", &destination, false, |action| {
                if is_chunk_read(&action) {
                    chunks += 1;
                    if chunks == window + 1 {
                        bail!("simulated disconnect");
                    }
                }
                read_action(action, &bytes)
            })
            .is_err()
        );
        assert_eq!(
            fs::metadata(part_path(&destination)).unwrap().len(),
            (CHUNK_BYTES * CHUNKS_PER_REQUEST * window) as u64,
            "the completed window should already be on disk"
        );
        assert!(part_meta_path(&destination).exists());
        assert!(part_lock_path(&destination).exists());

        let mut resumed_chunks = 0;
        download("p1", "binary", &destination, true, |action| {
            if is_chunk_read(&action) {
                resumed_chunks += 1;
            }
            read_action(action, &bytes)
        })
        .unwrap();
        assert!(
            resumed_chunks < chunks + 5,
            "resume should skip the chunks already on disk"
        );
        assert_eq!(fs::read(&destination).unwrap(), bytes);
        assert!(!part_path(&destination).exists());
        assert!(!part_meta_path(&destination).exists());
        assert!(!part_lock_path(&destination).exists());
    }

    #[test]
    fn download_resume_rejects_unbound_partial() {
        let tmp = Temp::new();
        let destination = tmp.0.join("unbound");
        fs::write(part_path(&destination), b"old partial").unwrap();
        assert!(
            download("p1", "binary", &destination, true, |action| {
                read_action(action, b"remote")
            })
            .is_err()
        );
    }

    #[test]
    fn download_corruption_disconnect_and_remote_change_keep_partial_unpublished() {
        let tmp = Temp::new();
        let bytes = fixture();
        for mode in [
            "corrupt",
            "disconnect",
            "metadata",
            "offset",
            "eof",
            "base64",
            "stalled",
        ] {
            let destination = tmp.0.join(mode);
            let mut chunk_count = 0;
            let result = download("p1", "binary", &destination, false, |action| {
                if is_chunk_read(&action) {
                    chunk_count += 1;
                    if mode == "disconnect" && chunk_count == 2 {
                        bail!("connection lost");
                    }
                    let mut reply = read_action(action, &bytes)?;
                    let value = reply.data.as_mut().unwrap();
                    match mode {
                        "corrupt" => {
                            value["data_base64"] = json!(STANDARD.encode(vec![
                                0;
                                if chunk_count <= 5 {
                                    CHUNK_BYTES
                                } else {
                                    17
                                }
                            ]))
                        }
                        "offset" => value["offset"] = json!(1),
                        "eof" => value["eof"] = json!(true),
                        "base64" => value["data_base64"] = json!("%%%%"),
                        "stalled" => value["data_base64"] = json!(""),
                        _ => (),
                    }
                    Ok(reply)
                } else if is_listing(&action) {
                    Ok(listing_result())
                } else {
                    let mut reply = info(&bytes);
                    if mode == "metadata" && chunk_count > 0 {
                        reply.data.as_mut().unwrap()["blake3"] = json!("0".repeat(64));
                    }
                    Ok(reply)
                }
            });
            assert!(result.is_err(), "{mode} must fail");
            assert!(!destination.exists(), "{mode} must not publish");
            assert!(part_path(&destination).exists());
        }
    }

    #[test]
    fn racing_destination_and_existing_partial_are_never_overwritten() {
        let tmp = Temp::new();
        let destination = tmp.0.join("race");
        let mut metadata_calls = 0;
        assert!(
            download("p1", "binary", &destination, false, |action| {
                if matches!(
                    action,
                    ApiAction::Query {
                        query: Query::FileInfo { .. }
                    }
                ) {
                    metadata_calls += 1;
                    if metadata_calls == 2 {
                        fs::write(&destination, b"winner").unwrap();
                    }
                }
                read_action(action, b"download")
            })
            .is_err()
        );
        assert_eq!(fs::read(&destination).unwrap(), b"winner");
        assert_eq!(fs::read(part_path(&destination)).unwrap(), b"download");
        let other = tmp.0.join("other");
        fs::write(part_path(&other), b"previous partial").unwrap();
        assert!(
            download("p1", "binary", &other, false, |action| read_action(
                action,
                b"download"
            ))
            .is_err()
        );
        assert_eq!(fs::read(part_path(&other)).unwrap(), b"previous partial");
    }

    #[cfg(unix)]
    #[test]
    fn dangling_destination_and_partial_symlinks_are_rejected() {
        use std::os::unix::fs::symlink;
        let tmp = Temp::new();
        let target = tmp.0.join("missing");
        let destination = tmp.0.join("download");
        symlink(&target, &destination).unwrap();
        assert!(download("p1", "binary", &destination, false, |_| panic!()).is_err());
        let other = tmp.0.join("other");
        symlink(&target, part_path(&other)).unwrap();
        assert!(
            download("p1", "binary", &other, false, |action| read_action(
                action,
                b"download"
            ))
            .is_err()
        );
        assert!(!target.exists());
    }
}
