//! Durable resumable uploads. Private staging is a sibling of Pods, never a
//! directory exposed to workloads. SQLite records acknowledge only fsynced bytes.
use super::*;
use base64::{Engine, prelude::BASE64_STANDARD};
use cap_std::{ambient_authority, fs::Dir};
use cet_pod::{
    MAX_ENTRIES, MAX_TRANSFER_BYTES, TRANSFER_CHUNK_BYTES, TRANSFER_CHUNKS_PER_REQUEST,
    TRANSFER_WRITE_AHEAD_BYTES,
};
use std::io::{Seek, SeekFrom};

const MAX_ACTIVE: usize = 32;
const MAX_HISTORY: usize = 256;
const MAX_RESERVED: u64 = 4 * MAX_TRANSFER_BYTES;
/// Disjoint out-of-order ranges remembered beyond the frontier. Each concurrent request owns one,
/// and a peer that keeps its writes close together merges into the neighbour's range.
const MAX_WRITTEN_RANGES: usize = 64;

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum UploadStatus {
    Uploading,
    Completed,
    Aborted,
    Expired,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Upload {
    id: String,
    pub(super) pod_id: String,
    path: String,
    size_bytes: u64,
    received_bytes: u64,
    blake3: String,
    requester: String,
    pub(super) status: UploadStatus,
    created_at_ms: i64,
    expires_at_ms: i64,
    /// Ranges already flushed above `received_bytes`, merged and sorted. Deliberately not
    /// persisted: the frontier is the only thing an acknowledgement ever claimed, so a restart
    /// truncates everything past it and this list starts empty again.
    #[serde(skip)]
    written: Vec<std::ops::Range<u64>>,
}
impl Upload {
    fn public(&self) -> Value {
        json!({"id":self.id,"pod_id":self.pod_id,"path":self.path,
            "size_bytes":self.size_bytes,"received_bytes":self.received_bytes,
            "blake3":self.blake3,"status":self.status,
            "created_at_ms":self.created_at_ms,"expires_at_ms":self.expires_at_ms})
    }
    fn active(&self) -> bool {
        self.status == UploadStatus::Uploading
    }
    fn file(&self) -> String {
        format!("{}.part", self.id)
    }
    /// Whether [start, end) touches a range already recorded, so accepting it cannot lengthen the
    /// list past its cap.
    fn adjacent(&self, start: u64, end: u64) -> bool {
        self.written
            .iter()
            .any(|range| range.start <= end && start <= range.end)
    }
    /// Records bytes just flushed above the frontier and advances the frontier over whatever became
    /// contiguous. Only a gap-free prefix is ever acknowledged, so a hole can never be counted as
    /// received no matter how many batches were in flight when it was written.
    fn confirm(&mut self, start: u64, end: u64) {
        if end <= self.received_bytes {
            return;
        }
        self.written.push(start.max(self.received_bytes)..end);
        self.written.sort_by_key(|range| range.start);
        let mut merged: Vec<std::ops::Range<u64>> = Vec::with_capacity(self.written.len());
        for range in self.written.drain(..) {
            match merged.last_mut() {
                Some(last) if range.start <= last.end => last.end = last.end.max(range.end),
                _ => merged.push(range),
            }
        }
        while let Some(first) = merged.first() {
            if first.start > self.received_bytes {
                break;
            }
            self.received_bytes = self.received_bytes.max(first.end);
            merged.remove(0);
        }
        self.written = merged;
    }
}

pub(super) struct Staging(Dir);
impl Staging {
    pub(super) fn open(pod_root: &Path) -> Result<Self> {
        let path = pod_root.join(".cet-transfers");
        private_dir(&path)?;
        Ok(Self(Dir::open_ambient_dir(path, ambient_authority())?))
    }
    fn sync(&self) -> Result<()> {
        #[cfg(unix)]
        // cap-std directory handles are O_PATH on Linux, which fsync rejects (EBADF).
        self.0.open(".")?.sync_all()?;
        Ok(())
    }
    fn create(&self, upload: &Upload) -> Result<()> {
        let mut options = cap_std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        self.0.open_with(upload.file(), &options)?.sync_all()?;
        self.sync()
    }
    fn open_file(&self, upload: &Upload) -> Result<cap_std::fs::File> {
        let meta = self.0.symlink_metadata(upload.file())?;
        ensure!(
            meta.is_file() && !meta.file_type().is_symlink(),
            "invalid upload staging file"
        );
        let mut options = cap_std::fs::OpenOptions::new();
        options.read(true).write(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.custom_flags(libc_flags::NOFOLLOW_NONBLOCK);
        }
        let file = self.0.open_with(upload.file(), &options)?;
        ensure!(file.metadata()?.is_file(), "invalid upload staging file");
        Ok(file)
    }
    fn remove(&self, file: &str) -> Result<()> {
        match self.0.remove_file(file) {
            Ok(()) => self.sync(),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e.into()),
        }
    }
}

#[cfg(unix)]
mod libc_flags {
    pub const NOFOLLOW_NONBLOCK: i32 = libc::O_NOFOLLOW | libc::O_NONBLOCK;
}

/// On restart discard unacknowledged tails, never pretend an uncertain chunk
/// was accepted. Orphan files from a crash before metadata commit are removed.
pub(super) fn recover(state: &mut State, staging: &Staging) -> Result<()> {
    for upload in &mut state.uploads {
        ensure!(
            valid_id(&upload.id)
                && upload.received_bytes <= upload.size_bytes
                && upload.size_bytes <= MAX_TRANSFER_BYTES,
            "invalid transfer metadata"
        );
        if upload.active() {
            if upload.expires_at_ms <= now_ms() {
                upload.status = UploadStatus::Expired;
            } else if !state.pods.iter().any(|p| p.id == upload.pod_id)
                || !authorized_requester(&state.grants, upload)
            {
                upload.status = UploadStatus::Aborted;
            } else {
                match staging.open_file(upload) {
                    Ok(file) if file.metadata()?.len() >= upload.received_bytes => {
                        // A fully received file may already have been published.
                        // Do not truncate it unless there really is an unacked tail.
                        if file.metadata()?.len() != upload.received_bytes {
                            if upload.received_bytes == upload.size_bytes {
                                upload.status = UploadStatus::Aborted;
                            } else {
                                file.set_len(upload.received_bytes)?;
                                file.sync_all()?;
                            }
                        }
                    }
                    _ => upload.status = UploadStatus::Aborted,
                }
            }
        }
    }
    for item in staging.0.entries()? {
        let item = item?;
        let name = item
            .file_name()
            .into_string()
            .map_err(|_| anyhow::anyhow!("invalid staging filename"))?;
        let id = name
            .strip_suffix(".part")
            .context("unexpected file in transfer staging")?;
        ensure!(valid_id(id), "unexpected file in transfer staging");
        if !state.uploads.iter().any(|u| u.active() && u.id == id) {
            staging.remove(&name)?;
        }
    }
    Ok(())
}
fn valid_id(id: &str) -> bool {
    id.strip_prefix("upload-")
        .is_some_and(|s| s.len() == 32 && s.bytes().all(|c| c.is_ascii_hexdigit()))
}
fn authorized_requester(grants: &[Grant], upload: &Upload) -> bool {
    upload.requester == "owner"
        || grants.iter().any(|g| {
            g.id == upload.requester
                && !g.revoked
                && g.expires_at_ms > now_ms()
                && g.pod_id.as_deref() == Some(&upload.pod_id)
        })
}

impl Inner {
    pub(super) fn expire_uploads(&mut self) -> bool {
        let mut changed = false;
        for upload in &mut self.state.uploads {
            if !upload.active() {
                continue;
            }
            if upload.expires_at_ms <= now_ms() {
                upload.status = UploadStatus::Expired;
                changed = true;
            } else if !self.state.pods.iter().any(|p| p.id == upload.pod_id)
                || self
                    .state
                    .permissions
                    .get(&upload.requester)
                    .is_some_and(|p| !p.write)
                || !authorized_requester(&self.state.grants, upload)
            {
                upload.status = UploadStatus::Aborted;
                changed = true;
            }
        }
        changed
    }
    pub(super) fn cleanup_uploads(&self) -> Result<()> {
        for upload in &self.state.uploads {
            if !upload.active() {
                self.staging.remove(&upload.file())?;
            }
        }
        Ok(())
    }
    pub(super) fn maintain_uploads(&mut self) -> Result<()> {
        if self.expire_uploads() {
            self.save("runtime", "transfer.expire", "ok", json!({}))?;
            if let Err(error) = self.cleanup_uploads() {
                self.fault = Some(error.to_string());
                return Err(error);
            }
        }
        Ok(())
    }
    fn upload_index(&self, pod_id: &str, id: &str, requester: &str) -> Result<usize> {
        self.state
            .uploads
            .iter()
            .position(|u| {
                u.pod_id == pod_id
                    && u.id == id
                    && (requester == "owner" || u.requester == requester)
            })
            .context("transfer not found in credential scope")
    }
    pub(super) fn reserved_bytes(&self, pod_id: &str, except: Option<&str>) -> u64 {
        self.state
            .uploads
            .iter()
            .filter(|u| u.active() && u.pod_id == pod_id && Some(u.id.as_str()) != except)
            .map(|u| u.size_bytes)
            .sum()
    }
    pub(super) fn check_file_creation(&self, pod_id: &str, path: &str) -> Result<()> {
        ensure!(
            !self
                .state
                .uploads
                .iter()
                .any(|u| u.active() && u.pod_id == pod_id && u.path.eq_ignore_ascii_case(path)),
            "destination reserved by an upload"
        );
        let entries = self.volume(pod_id)?.usage()?.1;
        let reserved = self
            .state
            .uploads
            .iter()
            .filter(|u| u.active() && u.pod_id == pod_id)
            .count();
        ensure!(
            entries.saturating_add(reserved as u64) < MAX_ENTRIES,
            "entry quota including upload reservations exceeded"
        );
        Ok(())
    }
    /// A path reserved by an active upload may not be deleted or replaced.
    pub(super) fn check_file_removal(&self, pod_id: &str, path: &str) -> Result<()> {
        ensure!(
            !self
                .state
                .uploads
                .iter()
                .any(|u| u.active() && u.pod_id == pod_id && u.path.eq_ignore_ascii_case(path)),
            "destination reserved by an upload"
        );
        Ok(())
    }
    fn check_upload_quota(&self, pod_id: &str, size: u64, except: Option<&str>) -> Result<()> {
        let quota = (self.usable(pod_id)?.quota_gb * 1e9) as u64;
        let (used, count) = self.volume(pod_id)?.usage()?;
        let active = self
            .state
            .uploads
            .iter()
            .filter(|u| u.active() && u.pod_id == pod_id && Some(u.id.as_str()) != except)
            .count();
        ensure!(
            count.saturating_add(active as u64) < MAX_ENTRIES,
            "entry quota including upload reservations exceeded"
        );
        ensure!(
            used.saturating_add(self.reserved_bytes(pod_id, except))
                .saturating_add(size)
                <= quota,
            "volume quota including upload reservations exceeded"
        );
        Ok(())
    }
    pub(super) fn query_transfers(&self, query: &Query, requester: &str) -> Result<Value> {
        match query {
            Query::Transfers { pod_id } => {
                self.pod(pod_id)?;
                Ok(
                    json!({"transfers":self.state.uploads.iter().filter(|u| u.pod_id == *pod_id && (requester == "owner" || u.requester == requester))
                    .map(Upload::public).collect::<Vec<_>>(),"chunk_bytes":TRANSFER_CHUNK_BYTES,"chunks_per_request":TRANSFER_CHUNKS_PER_REQUEST,"write_ahead_bytes":TRANSFER_WRITE_AHEAD_BYTES,"max_file_bytes":MAX_TRANSFER_BYTES}),
                )
            }
            Query::Transfer {
                pod_id,
                transfer_id,
            } => {
                self.pod(pod_id)?;
                Ok(self.state.uploads[self.upload_index(pod_id, transfer_id, requester)?].public())
            }
            _ => bail!("invalid transfer query"),
        }
    }
    pub(super) fn begin_upload(
        &mut self,
        pod_id: &str,
        path: String,
        size: u64,
        hash: String,
        ttl: u64,
        requester: &str,
    ) -> Result<Value> {
        self.usable(pod_id)?;
        ensure!(size <= MAX_TRANSFER_BYTES, "upload exceeds 1 GiB");
        ensure!(
            (60..=86400).contains(&ttl),
            "upload lifetime must be 60..86400 seconds"
        );
        ensure!(
            hash.len() == 64
                && hash
                    .bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)),
            "invalid BLAKE3 digest"
        );
        self.volume(pod_id)?.check_destination(&path)?;
        ensure!(
            !self
                .state
                .uploads
                .iter()
                .any(|u| u.active() && u.pod_id == pod_id && u.path.eq_ignore_ascii_case(&path)),
            "upload already reserves this destination"
        );
        ensure!(
            self.state.uploads.iter().filter(|u| u.active()).count() < MAX_ACTIVE,
            "maximum 32 active uploads"
        );
        ensure!(
            self.state
                .uploads
                .iter()
                .filter(|u| u.active())
                .map(|u| u.size_bytes)
                .sum::<u64>()
                .saturating_add(size)
                <= MAX_RESERVED,
            "maximum 4 GiB upload reservations per node"
        );
        self.check_upload_quota(pod_id, size, None)?;
        if self.state.uploads.len() >= MAX_HISTORY {
            let oldest = self
                .state
                .uploads
                .iter()
                .position(|u| !u.active())
                .context("transfer history full")?;
            self.staging.remove(&self.state.uploads[oldest].file())?;
            self.state.uploads.remove(oldest);
        }
        let now = now_ms();
        let upload = Upload {
            id: format!("upload-{}", &cet_auth::secret()?[..32]),
            pod_id: pod_id.into(),
            path,
            size_bytes: size,
            received_bytes: 0,
            blake3: hash,
            requester: requester.into(),
            status: UploadStatus::Uploading,
            created_at_ms: now,
            expires_at_ms: now + ttl as i64 * 1000,
            written: Vec::new(),
        };
        self.staging.create(&upload)?;
        let result = upload.public();
        self.state.uploads.push(upload);
        Ok(result)
    }
    /// The degenerate batch: one acknowledged offset must mean the same thing for both commands.
    pub(super) fn write_upload_chunk(
        &mut self,
        pod_id: &str,
        id: &str,
        offset: u64,
        encoded: &str,
        requester: &str,
    ) -> Result<Value> {
        let single = [encoded.to_owned()];
        self.write_upload_chunks(pod_id, id, offset, &single, requester)
    }
    /// Writes one batch and flushes it once. The acknowledgement covers the whole batch, so a lost
    /// response is retried as a batch: the bytes already acknowledged are compared instead of
    /// written again, exactly like a single-chunk retry.
    ///
    /// A batch may also start past the frontier, which is what lets a client keep several batches
    /// in flight over a high-latency link. Those bytes are flushed and remembered, but the ack
    /// still reports the frontier, which only advances once a gap-free prefix exists.
    pub(super) fn write_upload_chunks(
        &mut self,
        pod_id: &str,
        id: &str,
        offset: u64,
        encoded: &[String],
        requester: &str,
    ) -> Result<Value> {
        self.usable(pod_id)?;
        let index = self.upload_index(pod_id, id, requester)?;
        let upload = &self.state.uploads[index];
        ensure!(upload.active(), "transfer is no longer uploading");
        ensure!(
            !encoded.is_empty() && encoded.len() <= TRANSFER_CHUNKS_PER_REQUEST,
            "request must carry 1..{TRANSFER_CHUNKS_PER_REQUEST} chunks"
        );
        let mut bytes = Vec::new();
        for chunk in encoded {
            ensure!(
                chunk.len() <= TRANSFER_CHUNK_BYTES.div_ceil(3) * 4,
                "chunk exceeds {TRANSFER_CHUNK_BYTES} bytes"
            );
            let decoded = BASE64_STANDARD
                .decode(chunk)
                .context("invalid base64 chunk")?;
            ensure!(
                !decoded.is_empty() && decoded.len() <= TRANSFER_CHUNK_BYTES,
                "chunk must be 1..{TRANSFER_CHUNK_BYTES} bytes"
            );
            bytes.extend_from_slice(&decoded);
        }
        let end = offset
            .checked_add(bytes.len() as u64)
            .context("chunk offset overflow")?;
        ensure!(end <= upload.size_bytes, "chunk exceeds the reserved size");
        let received = upload.received_bytes;
        ensure!(
            offset <= received.saturating_add(TRANSFER_WRITE_AHEAD_BYTES),
            "chunk is too far past the acknowledged offset"
        );
        ensure!(
            upload.written.len() < MAX_WRITTEN_RANGES || upload.adjacent(offset, end),
            "too many separate out-of-order ranges; write closer to the acknowledged offset"
        );
        let mut file = self.staging.open_file(upload)?;
        ensure!(
            file.metadata()?.len() >= received,
            "staging file was truncated; abort transfer"
        );
        if offset < received {
            // Bytes below the acknowledged offset were already flushed; a retry must match them
            // rather than overwrite them.
            // At most the bytes this batch carries, so the conversion cannot truncate.
            let replayed = (received - offset).min(bytes.len() as u64) as usize;
            let mut existing = vec![0; replayed];
            file.seek(SeekFrom::Start(offset))?;
            file.read_exact(&mut existing)?;
            ensure!(
                existing == bytes[..replayed],
                "retry chunk conflicts with acknowledged bytes"
            );
        }
        // Everything at or above the frontier is unacknowledged, so it can simply be written
        // again: a retry after a lost response carries the same bytes, and a tail left by a write
        // that failed before its flush is overwritten rather than truncated, which would discard
        // batches another request is writing right now.
        let start = offset.max(received);
        if start < end {
            file.seek(SeekFrom::Start(start))?;
            file.write_all(&bytes[(start - offset) as usize..])?;
            file.sync_all()?;
            self.state.uploads[index].confirm(start, end);
        }
        Ok(self.state.uploads[index].public())
    }
    pub(super) fn complete_upload(
        &mut self,
        pod_id: &str,
        id: &str,
        requester: &str,
    ) -> Result<Value> {
        self.usable(pod_id)?;
        let index = self.upload_index(pod_id, id, requester)?;
        let upload = &self.state.uploads[index];
        if upload.status == UploadStatus::Completed {
            return Ok(upload.public());
        }
        ensure!(
            upload.active() && upload.received_bytes == upload.size_bytes,
            "transfer is incomplete or inactive"
        );
        let mut file = self.staging.open_file(upload)?;
        let (size, hash) = cet_pod::hash_file(&mut file, MAX_TRANSFER_BYTES)?;
        ensure!(
            size == upload.size_bytes && hash == upload.blake3,
            "upload integrity check failed; abort and retry"
        );
        // At retry after publication, usage already includes the destination.
        // Publish only after a quota check unless this exact staging inode is
        // already in the Pod (handled explicitly by same-file verification).
        let volume = self.volume(pod_id)?;
        if !volume.staged_is_published(&self.staging.0, &upload.file(), &upload.path)? {
            self.check_upload_quota(pod_id, upload.size_bytes, Some(id))?;
        }
        volume.publish_staged(&self.staging.0, &upload.file(), &upload.path)?;
        self.state.uploads[index].status = UploadStatus::Completed;
        self.refresh_usage(pod_id)?;
        Ok(self.state.uploads[index].public())
    }
    pub(super) fn abort_upload(
        &mut self,
        pod_id: &str,
        id: &str,
        requester: &str,
    ) -> Result<Value> {
        self.pod(pod_id)?;
        let index = self.upload_index(pod_id, id, requester)?;
        if self.state.uploads[index].active() {
            self.state.uploads[index].status = UploadStatus::Aborted;
        }
        Ok(self.state.uploads[index].public())
    }
}
