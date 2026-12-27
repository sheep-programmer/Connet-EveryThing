//! Pod / 共享算力资源边界。

use cet_api::{IsolationTier, NetPolicy};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PodSpec {
    pub name: String,
    pub tier: IsolationTier,
    pub quota_gb: f64,
    pub cpu_cores: u32,
    pub mem_quota_gb: f64,
    pub net: NetPolicy,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PodSpecError {
    InvalidName,
    InvalidQuota,
    InvalidCpu,
    InvalidMemory,
}

impl PodSpec {
    pub fn validate(&self) -> Result<(), PodSpecError> {
        if self.name.is_empty()
            || self.name.len() > 40
            || !self
                .name
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
        {
            return Err(PodSpecError::InvalidName);
        }
        if !self.quota_gb.is_finite() || !(1.0..=4000.0).contains(&self.quota_gb) {
            return Err(PodSpecError::InvalidQuota);
        }
        if self.cpu_cores == 0 {
            return Err(PodSpecError::InvalidCpu);
        }
        if !self.mem_quota_gb.is_finite() || self.mem_quota_gb <= 0.0 {
            return Err(PodSpecError::InvalidMemory);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec() -> PodSpec {
        PodSpec {
            name: "worker".into(),
            tier: IsolationTier::T1,
            quota_gb: 10.0,
            cpu_cores: 2,
            mem_quota_gb: 4.0,
            net: NetPolicy::None,
        }
    }

    #[test]
    fn validates_resource_bounds() {
        assert!(spec().validate().is_ok());
        assert_eq!(
            PodSpec {
                name: "bad name".into(),
                ..spec()
            }
            .validate(),
            Err(PodSpecError::InvalidName)
        );
        assert_eq!(
            PodSpec {
                quota_gb: 0.0,
                ..spec()
            }
            .validate(),
            Err(PodSpecError::InvalidQuota)
        );
    }
}

// Volumes are opened by the runtime or by an explicit local owner selection.
use anyhow::{Context, Result, ensure};
use cap_std::{
    ambient_authority,
    fs::{Dir, OpenOptions},
};
use std::{
    io::{Read, Seek, SeekFrom, Write},
    path::{Component, Path},
};

pub const MAX_FILE_BYTES: usize = 256 * 1024;
/// Largest binary transfer chunk a peer may send or request. Bigger chunks mean fewer round trips
/// and, for uploads, fewer forced disk flushes per byte: every accepted chunk is flushed before it
/// is acknowledged, so a 64 KiB chunk paid the same flush cost as four times the data. 256 KiB
/// keeps the base64 response (~342 KiB) well inside the 2 MiB transport frame with 16 requests in
/// flight. Clients read the actual limit from `transfer_chunk_bytes` and fall back to 64 KiB.
pub const TRANSFER_CHUNK_BYTES: usize = 256 * 1024;
/// Chunk a legacy peer (one that does not advertise `transfer_chunk_bytes`) still accepts.
pub const LEGACY_TRANSFER_CHUNK_BYTES: usize = 64 * 1024;
/// Chunks one upload request may carry. A high-latency link pays a round trip per request, so a
/// batch is what keeps the wire busy; four 256 KiB chunks stay inside the 2 MiB transport frame
/// (~1.4 MB once base64 encoded) and let the whole batch share one disk flush and one commit.
pub const TRANSFER_CHUNKS_PER_REQUEST: usize = 4;
/// How far past the acknowledged upload offset a peer may write. A client on a high-latency link
/// keeps several batches in flight instead of paying a round trip for each, so it writes ahead;
/// this bounds how far, which in turn bounds what a peer can scatter across an upload.
pub const TRANSFER_WRITE_AHEAD_BYTES: u64 = 32 * 1024 * 1024;
pub const MAX_TRANSFER_BYTES: u64 = 1024 * 1024 * 1024;
pub const MAX_ENTRIES: u64 = 10_000;
#[derive(Debug, Serialize)]
pub struct Entry {
    pub name: String,
    pub directory: bool,
    pub bytes: u64,
}
pub struct Volume {
    dir: Dir,
}
impl Volume {
    pub fn open(root: &Path) -> Result<Self> {
        Ok(Self {
            dir: Dir::open_ambient_dir(root, ambient_authority())?,
        })
    }
    fn checked(&self, path: &str, empty: bool) -> Result<()> {
        ensure!(
            path.len() <= 1024 && !path.contains(['\\', ':', '\0']),
            "invalid relative path"
        );
        ensure!(
            (empty && path.is_empty())
                || (!path.is_empty()
                    && Path::new(path)
                        .components()
                        .all(|p| matches!(p, Component::Normal(_)))),
            "absolute paths and traversal are forbidden"
        );
        ensure!(path.split('/').count() <= 32, "path too deep");
        ensure!(
            path.is_empty()
                || path
                    .split('/')
                    .all(|p| !p.is_empty() && p != "." && p != ".."),
            "invalid path component"
        );
        let mut prefix = std::path::PathBuf::new();
        for part in Path::new(path).components() {
            prefix.push(part);
            match self.dir.symlink_metadata(&prefix) {
                Ok(meta) => ensure!(!meta.file_type().is_symlink(), "symlinks are forbidden"),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
        }
        Ok(())
    }
    pub fn list(&self, path: &str) -> Result<Vec<Entry>> {
        self.list_impl(path, false)
    }

    /// An existing project directory may legitimately include symlinks.
    /// Skip them in this view without changing the Pod quota walk.
    pub fn list_workspace(&self, path: &str) -> Result<Vec<Entry>> {
        self.list_impl(path, true)
    }

    fn list_impl(&self, path: &str, external: bool) -> Result<Vec<Entry>> {
        self.checked(path, true)?;
        let mut entries = Vec::new();
        for item in self
            .dir
            .read_dir(if path.is_empty() { "." } else { path })?
        {
            ensure!(
                entries.len() < MAX_ENTRIES as usize,
                "directory entry limit exceeded"
            );
            let item = item?;
            if external {
                let kind = item.file_type()?;
                if !kind.is_dir() && !kind.is_file() {
                    continue;
                }
            }
            let meta = item.metadata()?;
            ensure!(!item.file_type()?.is_symlink(), "symlink in managed volume");
            entries.push(Entry {
                name: item.file_name().to_string_lossy().into_owned(),
                directory: meta.is_dir(),
                bytes: meta.len(),
            });
        }
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(entries)
    }
    pub fn usage(&self) -> Result<(u64, u64)> {
        let mut queue = vec![(String::new(), 0)];
        let (mut bytes, mut count) = (0u64, 0u64);
        while let Some((path, depth)) = queue.pop() {
            ensure!(depth <= 32, "volume too deep");
            for e in self.list(&path)? {
                count += 1;
                ensure!(count <= MAX_ENTRIES, "volume entry limit exceeded");
                if e.directory {
                    queue.push((
                        if path.is_empty() {
                            e.name
                        } else {
                            format!("{path}/{}", e.name)
                        },
                        depth + 1,
                    ));
                } else {
                    bytes = bytes.checked_add(e.bytes).context("volume size overflow")?;
                }
            }
        }
        Ok((bytes, count))
    }
    pub fn mkdir(&self, path: &str) -> Result<()> {
        self.checked(path, false)?;
        ensure!(self.usage()?.1 < MAX_ENTRIES, "entry quota exceeded");
        self.dir.create_dir(path)?;
        Ok(())
    }
    /// Create-only: never follows or overwrites a pre-existing file/hard link.
    pub fn write(&self, path: &str, content: &str, quota_bytes: u64) -> Result<()> {
        self.checked(path, false)?;
        ensure!(content.len() <= MAX_FILE_BYTES, "file exceeds 256 KiB");
        let (used, count) = self.usage()?;
        ensure!(count < MAX_ENTRIES, "entry quota exceeded");
        ensure!(
            used.saturating_add(content.len() as u64) <= quota_bytes,
            "volume quota exceeded"
        );
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        let mut file = self.dir.open_with(path, &options)?;
        if let Err(error) = file
            .write_all(content.as_bytes())
            .and_then(|_| file.sync_all())
        {
            drop(file);
            let _ = self.dir.remove_file(path);
            return Err(error.into());
        }
        Ok(())
    }
    pub fn read(&self, path: &str) -> Result<String> {
        self.read_text(path, false)
    }

    pub fn read_workspace(&self, path: &str) -> Result<String> {
        self.read_text(path, true)
    }

    fn read_text(&self, path: &str, external: bool) -> Result<String> {
        let file = self.open_binary(path)?;
        if external {
            #[cfg(unix)]
            {
                use cap_std::fs::MetadataExt;
                ensure!(file.metadata()?.nlink() == 1, "ambiguous source");
            }
            #[cfg(windows)]
            {
                use cap_primitives::fs::_WindowsByHandle;
                ensure!(
                    file.metadata()?.number_of_links() == Some(1),
                    "ambiguous source"
                );
            }
        }
        let mut bytes = Vec::new();
        file.take((MAX_FILE_BYTES + 1) as u64)
            .read_to_end(&mut bytes)?;
        ensure!(bytes.len() <= MAX_FILE_BYTES, "file exceeds 256 KiB");
        Ok(String::from_utf8(bytes)?)
    }

    /// Read a regular Pod file into a bounded buffer for an explicitly declared
    /// compute input. The file descriptor is anchored before reading and its
    /// size is checked again afterwards so a racing replacement cannot turn a
    /// small declaration into an unbounded host read.
    pub fn read_bytes(&self, path: &str, maximum: u64) -> Result<Vec<u8>> {
        let mut file = self.open_binary(path)?;
        let size = file.metadata()?.len();
        ensure!(size <= maximum, "file exceeds declared input limit");
        let mut bytes = Vec::with_capacity(size as usize);
        std::io::Read::take(&mut file, maximum.saturating_add(1)).read_to_end(&mut bytes)?;
        ensure!(
            bytes.len() as u64 == size,
            "file changed while staging input"
        );
        ensure!(
            file.metadata()?.len() == size,
            "file changed while staging input"
        );
        Ok(bytes)
    }

    /// A file descriptor anchors each read. Nonblocking open prevents a racing
    /// workload replacing a regular file with a FIFO from hanging the runtime.
    fn open_binary(&self, path: &str) -> Result<cap_std::fs::File> {
        self.checked(path, false)?;
        ensure!(
            self.dir.symlink_metadata(path)?.is_file(),
            "not a regular file"
        );
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW);
        }
        let file = self.dir.open_with(path, &options)?;
        ensure!(file.metadata()?.is_file(), "not a regular file");
        Ok(file)
    }

    /// Remove a regular file or an empty directory. Recursive deletion is
    /// deliberately refused: one misplaced right-click must not wipe a tree.
    pub fn remove(&self, path: &str) -> Result<()> {
        self.checked(path, false)?;
        let meta = self.dir.symlink_metadata(path)?;
        if meta.is_dir() {
            self.dir.remove_dir(path)?;
        } else {
            ensure!(meta.is_file(), "not a regular file");
            self.dir.remove_file(path)?;
        }
        Ok(())
    }

    /// Rename or move inside the volume. The destination must not exist, so a
    /// rename can never silently replace another file.
    pub fn rename(&self, from: &str, to: &str) -> Result<()> {
        self.checked(from, false)?;
        self.checked(to, false)?;
        match self.dir.symlink_metadata(to) {
            Ok(_) => anyhow::bail!("destination already exists"),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        self.dir.rename(from, &self.dir, to)?;
        Ok(())
    }

    pub fn file_info(&self, path: &str) -> Result<(u64, String)> {
        let mut file = self.open_binary(path)?;
        hash_file(&mut file, MAX_TRANSFER_BYTES)
    }

    pub fn read_chunk(&self, path: &str, offset: u64, limit: u32) -> Result<(u64, Vec<u8>)> {
        ensure!(
            (1..=TRANSFER_CHUNK_BYTES as u32).contains(&limit),
            "chunk must be 1..{TRANSFER_CHUNK_BYTES} bytes"
        );
        let mut file = self.open_binary(path)?;
        let size = file.metadata()?.len();
        ensure!(size <= MAX_TRANSFER_BYTES, "file exceeds transfer limit");
        ensure!(offset <= size, "offset exceeds file size");
        file.seek(SeekFrom::Start(offset))?;
        let mut bytes = vec![0; (size - offset).min(u64::from(limit)) as usize];
        file.read_exact(&mut bytes)?;
        ensure!(file.metadata()?.len() == size, "file changed during read");
        Ok((size, bytes))
    }

    /// Reads a span of at most `count` chunks of `limit` bytes in one open and one size check,
    /// which is what a batched read is for: a download waiting on round trips asks once per span
    /// instead of once per chunk. The last chunk is short at end of file.
    pub fn read_span(
        &self,
        path: &str,
        offset: u64,
        limit: u32,
        count: u32,
    ) -> Result<(u64, Vec<Vec<u8>>)> {
        ensure!(
            (1..=TRANSFER_CHUNK_BYTES as u32).contains(&limit),
            "chunk must be 1..{TRANSFER_CHUNK_BYTES} bytes"
        );
        ensure!(
            (1..=TRANSFER_CHUNKS_PER_REQUEST as u32).contains(&count),
            "chunk count must be 1..{TRANSFER_CHUNKS_PER_REQUEST}"
        );
        let mut file = self.open_binary(path)?;
        let size = file.metadata()?.len();
        ensure!(size <= MAX_TRANSFER_BYTES, "file exceeds transfer limit");
        ensure!(offset <= size, "offset exceeds file size");
        file.seek(SeekFrom::Start(offset))?;
        let span = (size - offset).min(u64::from(limit) * u64::from(count)) as usize;
        let mut bytes = vec![0; span];
        file.read_exact(&mut bytes)?;
        ensure!(file.metadata()?.len() == size, "file changed during read");
        Ok((
            size,
            bytes.chunks(limit as usize).map(<[u8]>::to_vec).collect(),
        ))
    }

    pub fn check_destination(&self, path: &str) -> Result<()> {
        self.checked(path, false)?;
        match self.dir.symlink_metadata(path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
            Ok(_) => anyhow::bail!("destination already exists"),
        }
        let parent = Path::new(path)
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        self.dir.open_dir(parent)?;
        Ok(())
    }

    /// Same-filesystem, create-only publication. A retry is accepted only when
    /// the destination is the exact same inode/file ID as our private staging
    /// file, never merely when an existing file has equal content.
    pub fn publish_staged(&self, staging: &Dir, name: &str, path: &str) -> Result<()> {
        self.checked(path, false)?;
        match staging.hard_link(name, &self.dir, path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                let source = same_file::Handle::from_file(staging.open(name)?.into_std())?;
                let target = same_file::Handle::from_file(self.open_binary(path)?.into_std())?;
                ensure!(source == target, "destination already exists");
            }
            Err(error) => return Err(error.into()),
        }
        #[cfg(unix)]
        {
            let parent = Path::new(path)
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            // cap-std directory handles are O_PATH on Linux, which fsync rejects (EBADF).
            self.dir.open_dir(parent)?.open(".")?.sync_all()?;
        }
        Ok(())
    }

    pub fn staged_is_published(&self, staging: &Dir, name: &str, path: &str) -> Result<bool> {
        self.checked(path, false)?;
        match self.dir.symlink_metadata(path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(error.into()),
            Ok(_) => {}
        }
        let source = same_file::Handle::from_file(staging.open(name)?.into_std())?;
        let target = same_file::Handle::from_file(self.open_binary(path)?.into_std())?;
        ensure!(source == target, "destination already exists");
        Ok(true)
    }
}

/// Bounded streaming hash: no whole-file allocation and no infinite reads if
/// a concurrent native workload keeps growing the file.
pub fn hash_file(file: &mut cap_std::fs::File, maximum: u64) -> Result<(u64, String)> {
    let size = file.metadata()?.len();
    ensure!(
        file.metadata()?.is_file() && size <= maximum,
        "invalid file or transfer size"
    );
    file.seek(SeekFrom::Start(0))?;
    let mut hash = blake3::Hasher::new();
    // Hashing does not need transfer-sized reads; keep the stack frame small.
    let mut buffer = [0; 64 * 1024];
    let mut used = 0;
    while used < size {
        let amount = ((size - used) as usize).min(buffer.len());
        file.read_exact(&mut buffer[..amount])?;
        hash.update(&buffer[..amount]);
        used += amount as u64;
    }
    ensure!(
        file.metadata()?.len() == size,
        "file changed during hashing"
    );
    Ok((size, hash.finalize().to_hex().to_string()))
}
#[cfg(test)]
mod volume_tests {
    use super::*;
    #[test]
    fn quota_traversal_and_create_only() {
        let root = tempfile::tempdir().unwrap();
        let v = Volume::open(root.path()).unwrap();
        v.mkdir("data").unwrap();
        v.write("data/x", "abc", 3).unwrap();
        assert!(v.write("data/y", "a", 3).is_err());
        assert!(v.write("data/x", "overwrite", 100).is_err());
        assert_eq!(v.read("data/x").unwrap(), "abc");
        for path in ["../secret", "/etc/passwd", "C:/Windows", "foo\\bar"] {
            assert!(v.read(path).is_err());
        }
        assert_eq!(v.usage().unwrap(), (3, 2));
    }
    #[test]
    fn remove_and_rename_never_escape_or_overwrite() {
        let root = tempfile::tempdir().unwrap();
        let v = Volume::open(root.path()).unwrap();
        v.mkdir("data").unwrap();
        v.write("data/x", "abc", 100).unwrap();
        v.rename("data/x", "data/y").unwrap();
        assert!(v.read("data/x").is_err());
        assert_eq!(v.read("data/y").unwrap(), "abc");
        v.write("data/z", "q", 100).unwrap();
        assert!(v.rename("data/z", "data/y").is_err(), "no overwrite");
        assert!(v.rename("data/y", "../escape").is_err());
        v.remove("data/y").unwrap();
        assert!(v.remove("data").is_err(), "non-empty directory");
        assert!(v.remove("").is_err(), "root is not removable");
        v.remove("data/z").unwrap();
        v.remove("data").unwrap();
        assert_eq!(v.usage().unwrap(), (0, 0));
    }
    #[cfg(unix)]
    #[test]
    fn rejects_symlink_escape() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::write(outside.path().join("secret"), "secret").unwrap();
        std::os::unix::fs::symlink(outside.path(), root.path().join("escape")).unwrap();
        let v = Volume::open(root.path()).unwrap();
        assert!(v.read("escape/secret").is_err());
        assert!(v.write("escape/new", "x", 100).is_err());
        assert!(!outside.path().join("new").exists());
    }
}
