//! Encryption of one memory block. The key never leaves the owner's machine; the lender
//! only ever stores `nonce || ciphertext || tag`. The block id is bound as associated data,
//! so a block moved to another slot fails to open.

use aes_gcm::aead::{Aead, AeadCore, KeyInit, OsRng, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use anyhow::{Context, Result, anyhow, ensure};
use std::fmt;
use std::path::Path;

pub const KEY_BYTES: usize = 32;
pub const NONCE_BYTES: usize = 12;
pub const TAG_BYTES: usize = 16;
/// Bytes added to every plaintext by [`seal`].
pub const SEAL_OVERHEAD: usize = NONCE_BYTES + TAG_BYTES;

/// A 256-bit key held by the owner. It is zeroed when dropped and never printed.
pub struct Key([u8; KEY_BYTES]);

impl Key {
    pub fn generate() -> Result<Self> {
        let mut bytes = [0u8; KEY_BYTES];
        getrandom::fill(&mut bytes).map_err(|e| anyhow!("无法获取随机数：{e}"))?;
        Ok(Self(bytes))
    }

    pub fn from_bytes(bytes: [u8; KEY_BYTES]) -> Self {
        Self(bytes)
    }

    /// Load the key from `path`, creating it (owner-only permissions on Unix) if it is missing.
    /// A file of the wrong length is an error, never silently replaced.
    pub fn load_or_create(path: &Path) -> Result<Self> {
        if path.exists() {
            let bytes = std::fs::read(path)
                .with_context(|| format!("无法读取密钥文件 {}", path.display()))?;
            ensure!(
                bytes.len() == KEY_BYTES,
                "密钥文件必须正好 {KEY_BYTES} 字节：{}",
                path.display()
            );
            let mut key = [0u8; KEY_BYTES];
            key.copy_from_slice(&bytes);
            return Ok(Self(key));
        }
        let key = Self::generate()?;
        write_private(path, &key.0)?;
        Ok(key)
    }

    fn cipher(&self) -> Aes256Gcm {
        Aes256Gcm::new_from_slice(&self.0).expect("key length is fixed at 32 bytes")
    }
}

impl Drop for Key {
    fn drop(&mut self) {
        for byte in self.0.iter_mut() {
            *byte = 0;
        }
    }
}

impl fmt::Debug for Key {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Key(<redacted>)")
    }
}

#[cfg(unix)]
fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("无法创建密钥文件 {}", path.display()))?;
    file.write_all(bytes)?;
    Ok(())
}

#[cfg(not(unix))]
fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    // Windows ACLs are not set here; the file sits in the owner's data directory.
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::write(path, bytes).with_context(|| format!("无法写入密钥文件 {}", path.display()))
}

/// Encrypt `plain` for the slot `id`. Output is `nonce || ciphertext || tag`.
pub fn seal(key: &Key, id: &[u8; 16], plain: &[u8]) -> Result<Vec<u8>> {
    let nonce = Aes256Gcm::generate_nonce(&mut OsRng);
    let ciphertext = key
        .cipher()
        .encrypt(
            &nonce,
            Payload {
                msg: plain,
                aad: id,
            },
        )
        .map_err(|_| anyhow!("加密失败"))?;
    let mut out = Vec::with_capacity(NONCE_BYTES + ciphertext.len());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

/// Decrypt a block read from slot `id`. Any change to the bytes, the slot or the key fails.
pub fn open(key: &Key, id: &[u8; 16], sealed: &[u8]) -> Result<Vec<u8>> {
    ensure!(sealed.len() >= SEAL_OVERHEAD, "密文太短");
    let (nonce, ciphertext) = sealed.split_at(NONCE_BYTES);
    key.cipher()
        .decrypt(
            Nonce::from_slice(nonce),
            Payload {
                msg: ciphertext,
                aad: id,
            },
        )
        .map_err(|_| anyhow!("解密失败：块被改动、块编号或密钥不对"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sealed_block_opens_with_the_same_key_and_slot() {
        let key = Key::generate().unwrap();
        let id = [7u8; 16];
        let sealed = seal(&key, &id, b"weights and cache").unwrap();
        assert_eq!(sealed.len(), b"weights and cache".len() + SEAL_OVERHEAD);
        assert_eq!(open(&key, &id, &sealed).unwrap(), b"weights and cache");
    }

    #[test]
    fn the_ciphertext_does_not_contain_the_plaintext() {
        let key = Key::generate().unwrap();
        let plain = b"SECRET-MARKER-0123456789".to_vec();
        let sealed = seal(&key, &[1u8; 16], &plain).unwrap();
        assert!(!sealed.windows(plain.len()).any(|w| w == plain.as_slice()));
    }

    #[test]
    fn a_flipped_byte_is_detected() {
        let key = Key::generate().unwrap();
        let id = [2u8; 16];
        let mut sealed = seal(&key, &id, b"payload").unwrap();
        let last = sealed.len() - 1;
        sealed[last] ^= 1;
        assert!(open(&key, &id, &sealed).is_err());
    }

    #[test]
    fn a_block_moved_to_another_slot_does_not_open() {
        let key = Key::generate().unwrap();
        let sealed = seal(&key, &[3u8; 16], b"payload").unwrap();
        assert!(open(&key, &[4u8; 16], &sealed).is_err());
    }

    #[test]
    fn another_key_cannot_open_it() {
        let sealed = seal(&Key::generate().unwrap(), &[5u8; 16], b"payload").unwrap();
        assert!(open(&Key::generate().unwrap(), &[5u8; 16], &sealed).is_err());
    }

    #[test]
    fn a_truncated_block_is_refused_without_panicking() {
        let key = Key::generate().unwrap();
        assert!(open(&key, &[0u8; 16], &[0u8; 5]).is_err());
    }

    #[test]
    fn the_key_file_is_created_once_and_reused() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("memx.key");
        let first = Key::load_or_create(&path).unwrap();
        let second = Key::load_or_create(&path).unwrap();
        assert_eq!(first.0, second.0);
        assert_eq!(std::fs::read(&path).unwrap().len(), KEY_BYTES);
    }

    #[test]
    fn a_key_file_of_the_wrong_length_is_refused_not_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("memx.key");
        std::fs::write(&path, b"short").unwrap();
        assert!(Key::load_or_create(&path).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), b"short");
    }

    #[test]
    fn the_key_is_not_printed() {
        let key = Key::from_bytes([9u8; KEY_BYTES]);
        assert!(!format!("{key:?}").contains("09"));
    }
}

#[cfg(test)]
mod speed {
    use super::*;

    /// Throughput of sealing and opening one 4 MiB block. Run on request:
    /// `cargo test --release -p cet-memx speed -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn seal_and_open_throughput() {
        let key = Key::generate().unwrap();
        let id = [9u8; 16];
        let block = vec![0x5au8; 4 * 1024 * 1024];
        let rounds = 32;
        let started = std::time::Instant::now();
        let mut sealed = Vec::new();
        for _ in 0..rounds {
            sealed = seal(&key, &id, &block).unwrap();
        }
        let seal_s = started.elapsed().as_secs_f64();
        let started = std::time::Instant::now();
        for _ in 0..rounds {
            open(&key, &id, &sealed).unwrap();
        }
        let open_s = started.elapsed().as_secs_f64();
        let mib = rounds as f64 * 4.0;
        eprintln!(
            "seal {:.0} MiB/s, open {:.0} MiB/s",
            mib / seal_s,
            mib / open_s
        );
    }
}
