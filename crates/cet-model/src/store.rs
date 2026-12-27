use crate::{ModelError, Result, ShardSpec};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fmt,
    fs::{self, File, OpenOptions},
    io::{self, Read, Seek, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, OnceLock, Weak,
        atomic::{AtomicU64, Ordering},
    },
};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);
static CACHE_LOCKS: OnceLock<Mutex<HashMap<PathBuf, Weak<Mutex<()>>>>> = OnceLock::new();

const MAX_CHUNK: usize = 1024 * 1024;
const IO_CHUNK: usize = 64 * 1024;

#[derive(Clone)]
pub struct ModelStore {
    pub(crate) root: PathBuf,
    pub(crate) cache_lock: Arc<Mutex<()>>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct PartialMetadata {
    spec: ShardSpec,
    offset: u64,
    chunks: u32,
}

pub struct ResumeImport {
    store: ModelStore,
    spec: ShardSpec,
    offset: u64,
    chunks: u32,
    hasher: blake3::Hasher,
    complete: bool,
    valid: bool,
}

#[derive(Debug)]
pub struct ImportError {
    resume: Box<ResumeImport>,
    message: String,
}
impl ImportError {
    pub fn resume(self) -> ResumeImport {
        *self.resume
    }
}
impl fmt::Display for ImportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for ImportError {}
impl fmt::Debug for ResumeImport {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ResumeImport")
            .field("id", &self.spec.id)
            .field("offset", &self.offset)
            .field("complete", &self.complete)
            .finish()
    }
}

#[derive(Debug)]
pub struct StoredShard {
    file: File,
    spec: ShardSpec,
}
impl StoredShard {
    pub fn spec(&self) -> &ShardSpec {
        &self.spec
    }
    pub fn metadata(&self) -> io::Result<fs::Metadata> {
        self.file.metadata()
    }
}
impl Read for StoredShard {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        self.file.read(buffer)
    }
}

impl io::Seek for StoredShard {
    fn seek(&mut self, position: io::SeekFrom) -> io::Result<u64> {
        self.file.seek(position)
    }
}

impl ModelStore {
    pub fn open(root: impl AsRef<Path>) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        for name in ["objects", "incoming", "manifests"] {
            create_private_dir(&root.join(name))?;
        }
        let root = fs::canonicalize(root).map_err(io_error)?;
        let locks = CACHE_LOCKS.get_or_init(|| Mutex::new(HashMap::new()));
        let mut locks = locks
            .lock()
            .map_err(|_| ModelError::invalid("cache lock registry poisoned"))?;
        let cache_lock = locks.get(&root).and_then(Weak::upgrade).unwrap_or_else(|| {
            let lock = Arc::new(Mutex::new(()));
            locks.insert(root.clone(), Arc::downgrade(&lock));
            lock
        });
        Ok(Self { root, cache_lock })
    }

    pub fn import_shard<'a>(
        &self,
        spec: &ShardSpec,
        chunks: impl IntoIterator<Item = &'a [u8]>,
    ) -> std::result::Result<StoredShard, ImportError> {
        let mut resume = match self.resume_import(spec) {
            Ok(resume) => resume,
            Err(error) => {
                return Err(ImportError {
                    resume: Box::new(ResumeImport::invalid(self, spec)),
                    message: error.to_string(),
                });
            }
        };
        if !resume.complete {
            for chunk in chunks {
                if let Err(error) = resume.push(chunk) {
                    return Err(ImportError {
                        resume: Box::new(resume),
                        message: error.to_string(),
                    });
                }
            }
        }
        resume.finish().map_err(|error| ImportError {
            resume: Box::new(resume),
            message: error.to_string(),
        })
    }

    pub fn resume_import(&self, spec: &ShardSpec) -> Result<ResumeImport> {
        validate_spec(spec)?;
        if self.object_path(&spec.id).exists() {
            let stored = self.open_verified(&spec.id)?;
            if stored.spec() != spec {
                return invalid("stored shard does not match its requested specification");
            }
            return Ok(ResumeImport {
                store: self.clone(),
                spec: spec.clone(),
                offset: spec.bytes,
                chunks: 0,
                hasher: blake3::Hasher::new(),
                complete: true,
                valid: true,
            });
        }
        let part = self.part_path(&spec.id);
        let metadata = self.metadata_path(&spec.id);
        if !part.exists() && !metadata.exists() {
            return Ok(ResumeImport {
                store: self.clone(),
                spec: spec.clone(),
                offset: 0,
                chunks: 0,
                hasher: blake3::Hasher::new(),
                complete: false,
                valid: true,
            });
        }
        let bytes = fs::read(&metadata).map_err(io_error)?;
        if bytes.len() > 16 * 1024 || bytes.len() < 32 {
            return invalid("invalid partial metadata size");
        }
        let state: PartialMetadata = serde_json::from_slice(&bytes[..bytes.len() - 32])
            .map_err(|_| ModelError::invalid("invalid partial metadata"))?;
        if state.spec != *spec || state.offset > spec.bytes {
            return invalid("partial data belongs to a different shard specification");
        }
        let file = File::open(&part).map_err(io_error)?;
        let actual_len = file.metadata().map_err(io_error)?.len();
        if actual_len < state.offset {
            return invalid("partial data is shorter than its acknowledged offset");
        }
        let mut hasher = blake3::Hasher::new();
        let mut file = File::open(&part).map_err(io_error)?;
        let mut buffer = [0; IO_CHUNK];
        let mut remaining = state.offset;
        while remaining != 0 {
            let count = file
                .read(&mut buffer[..remaining.min(IO_CHUNK as u64) as usize])
                .map_err(io_error)?;
            if count == 0 {
                return invalid("partial data is truncated");
            }
            hasher.update(&buffer[..count]);
            remaining -= count as u64;
        }
        let acknowledged: [u8; 32] = bytes[bytes.len() - 32..]
            .try_into()
            .expect("length checked");
        if acknowledged != *hasher.finalize().as_bytes() {
            return invalid("partial data digest does not match its metadata");
        }
        if state.offset == spec.bytes && acknowledged != spec.hash {
            return invalid("completed partial data has the wrong hash");
        }
        if actual_len > state.offset {
            let file = OpenOptions::new()
                .write(true)
                .open(&part)
                .map_err(io_error)?;
            file.set_len(state.offset).map_err(io_error)?;
            file.sync_data().map_err(io_error)?;
            sync_dir(&self.root.join("incoming"))?;
        }
        Ok(ResumeImport {
            store: self.clone(),
            spec: spec.clone(),
            offset: state.offset,
            chunks: state.chunks,
            hasher,
            complete: false,
            valid: true,
        })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn manifest_ids(&self) -> Result<Vec<String>> {
        let mut ids = Vec::new();
        for entry in fs::read_dir(self.root.join("manifests")).map_err(io_error)? {
            let entry = entry.map_err(io_error)?;
            let name = entry.file_name();
            let name = name
                .to_str()
                .ok_or_else(|| ModelError::invalid("manifest filename is not UTF-8"))?;
            let id = name
                .strip_suffix(".json")
                .ok_or_else(|| ModelError::invalid("unexpected file in manifest store"))?;
            validate_id(id)?;
            ids.push(id.into());
        }
        ids.sort();
        Ok(ids)
    }

    pub fn open_verified(&self, id: &str) -> Result<StoredShard> {
        validate_id(id)?;
        let path = self.object_path(id);
        let mut file = File::open(&path).map_err(io_error)?;
        let (hash, bytes) = hash_reader(&mut file)?;
        if hash.to_hex().as_str() != id {
            return invalid("stored shard hash does not match its content-addressed ID");
        }
        file.rewind().map_err(io_error)?;
        Ok(StoredShard {
            file,
            spec: ShardSpec {
                id: id.into(),
                bytes,
                hash: *hash.as_bytes(),
            },
        })
    }

    fn part_path(&self, id: &str) -> PathBuf {
        self.root.join("incoming").join(format!("{id}.part"))
    }
    fn metadata_path(&self, id: &str) -> PathBuf {
        self.root.join("incoming").join(format!("{id}.json"))
    }
    pub(crate) fn object_path(&self, id: &str) -> PathBuf {
        self.root.join("objects").join(id)
    }
}

impl ResumeImport {
    fn invalid(store: &ModelStore, spec: &ShardSpec) -> Self {
        Self {
            store: store.clone(),
            spec: spec.clone(),
            offset: 0,
            chunks: 0,
            hasher: blake3::Hasher::new(),
            complete: false,
            valid: false,
        }
    }
    pub fn offset(&self) -> u64 {
        self.offset
    }
    pub fn chunks(&self) -> u32 {
        self.chunks
    }
    pub fn push(&mut self, chunk: &[u8]) -> Result<()> {
        if !self.valid {
            return invalid("cannot resume an invalid shard specification");
        }
        if self.complete {
            return if chunk.is_empty() {
                Ok(())
            } else {
                invalid("shard is already complete")
            };
        }
        if chunk.is_empty() || chunk.len() > MAX_CHUNK {
            return invalid("a shard chunk must contain between 1 byte and 1 MiB");
        }
        let next = self
            .offset
            .checked_add(chunk.len() as u64)
            .ok_or_else(|| ModelError::invalid("shard offset overflow"))?;
        if next > self.spec.bytes {
            return invalid("input exceeds the expected shard size");
        }
        let path = self.store.part_path(&self.spec.id);
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .map_err(io_error)?;
        if file.metadata().map_err(io_error)?.len() != self.offset {
            return invalid("partial file changed during import");
        }
        file.write_all(chunk).map_err(io_error)?;
        file.sync_data().map_err(io_error)?;
        self.hasher.update(chunk);
        self.offset = next;
        self.chunks = self
            .chunks
            .checked_add(1)
            .ok_or_else(|| ModelError::invalid("chunk count overflow"))?;
        self.persist().map_err(io_error)?;
        Ok(())
    }

    pub fn finish(&mut self) -> Result<StoredShard> {
        if !self.valid {
            return invalid("cannot finish an invalid shard specification");
        }
        if self.complete {
            self.store.register_shard(&self.spec.id)?;
            let stored = self.store.open_verified(&self.spec.id)?;
            if stored.spec() != &self.spec {
                return invalid("stored shard does not match its requested specification");
            }
            return Ok(stored);
        }
        if self.offset != self.spec.bytes {
            return invalid("shard input is incomplete");
        }
        if self.hasher.clone().finalize().as_bytes() != &self.spec.hash {
            return invalid("shard content does not match its expected hash");
        }
        let part = self.store.part_path(&self.spec.id);
        let object = self.store.object_path(&self.spec.id);
        match fs::hard_link(&part, &object) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                self.store.open_verified(&self.spec.id)?;
            }
            Err(error) => return Err(io_error(error)),
        }
        // FlushFileBuffers requires write access on Windows. Never truncate
        // or recreate the object we just published and verified.
        OpenOptions::new()
            .read(true)
            .write(cfg!(windows))
            .open(&object)
            .map_err(io_error)?
            .sync_all()
            .map_err(io_error)?;
        sync_dir(&self.root().join("objects"))?;
        fs::remove_file(part).map_err(io_error)?;
        fs::remove_file(self.store.metadata_path(&self.spec.id)).map_err(io_error)?;
        sync_dir(&self.root().join("incoming"))?;
        self.complete = true;
        self.store.register_shard(&self.spec.id)?;
        self.store.open_verified(&self.spec.id)
    }
    fn root(&self) -> &Path {
        self.store.root()
    }
    fn persist(&self) -> io::Result<()> {
        let state = PartialMetadata {
            spec: self.spec.clone(),
            offset: self.offset,
            chunks: self.chunks,
        };
        let mut bytes = serde_json::to_vec(&state).map_err(io::Error::other)?;
        bytes.extend_from_slice(self.hasher.clone().finalize().as_bytes());
        atomic_write(&self.store.metadata_path(&self.spec.id), &bytes)
    }
}

fn validate_spec(spec: &ShardSpec) -> Result<()> {
    validate_id(&spec.id)?;
    if spec.id != blake3::Hash::from_bytes(spec.hash).to_hex().as_str() {
        return invalid("shard ID does not match its expected hash");
    }
    Ok(())
}
pub(crate) fn validate_id(id: &str) -> Result<()> {
    if id.len() != 64
        || !id
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return invalid("ID must be 64 lowercase hexadecimal characters");
    }
    Ok(())
}
fn hash_reader(mut reader: impl Read) -> Result<(blake3::Hash, u64)> {
    let mut hasher = blake3::Hasher::new();
    let mut bytes = 0_u64;
    let mut buffer = [0; IO_CHUNK];
    loop {
        let count = reader.read(&mut buffer).map_err(io_error)?;
        if count == 0 {
            break;
        }
        hasher.update(&buffer[..count]);
        bytes = bytes
            .checked_add(count as u64)
            .ok_or_else(|| ModelError::invalid("shard length overflow"))?;
    }
    Ok((hasher.finalize(), bytes))
}
pub(crate) fn atomic_write(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut temporary = path.as_os_str().to_os_string();
    temporary.push(format!(
        ".{}.{}.tmp",
        std::process::id(),
        TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
    ));
    let temporary = PathBuf::from(temporary);
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, path)?;
        sync_dir(path.parent().expect("metadata has a parent")).map_err(io::Error::other)
    })();
    if result.is_err() {
        let _ = fs::remove_file(temporary);
    }
    result
}
fn sync_dir(path: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        let _ = path;
        Ok(())
    }
    #[cfg(not(windows))]
    {
        File::open(path)
            .map_err(io_error)?
            .sync_all()
            .map_err(io_error)
    }
}
pub(crate) fn create_private_dir(path: &Path) -> Result<()> {
    fs::create_dir_all(path).map_err(io_error)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).map_err(io_error)?;
    }
    Ok(())
}
fn io_error(error: io::Error) -> ModelError {
    ModelError::invalid(format!("model store I/O failed: {error}"))
}
fn invalid<T>(message: impl Into<String>) -> Result<T> {
    Err(ModelError::invalid(message))
}
