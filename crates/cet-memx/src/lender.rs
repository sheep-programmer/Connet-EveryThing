//! The lending side: holds encrypted blocks for paired peers, within a per-peer byte quota.
//! It sees only block ids, sizes and ciphertext. Each peer has its own namespace, so one
//! peer cannot read or overwrite another peer's block even if it guesses the id.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

/// Largest block a lender accepts, in bytes. Clients split bigger data into blocks.
pub const MAX_BLOCK_BYTES: usize = 8 * 1024 * 1024;

pub struct Lender {
    quota_per_peer: u64,
    max_block: usize,
    /// Where blocks are kept. `None` keeps them in memory only, as the lender always did.
    dir: Option<PathBuf>,
    /// 写入/删除串行化。磁盘 IO 很慢，不能拿着 `state` 锁做，否则一次落盘会
    /// 挡住所有读请求；这里只保护「元数据 + 文件」的一致性。
    write: Mutex<()>,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    blocks: HashMap<(String, [u8; 16]), Arc<[u8]>>,
    used: HashMap<String, u64>,
}

impl Lender {
    /// A lender that keeps blocks in memory. A restart forgets them.
    pub fn new(quota_per_peer: u64) -> Self {
        Self {
            quota_per_peer,
            max_block: MAX_BLOCK_BYTES,
            dir: None,
            write: Mutex::new(()),
            state: Mutex::new(State::default()),
        }
    }

    /// A lender that keeps each block as a file under `dir`, so blocks survive a restart.
    /// Existing blocks are loaded and counted against their peers' quotas.
    pub fn open(dir: &Path, quota_per_peer: u64) -> anyhow::Result<Self> {
        std::fs::create_dir_all(dir)?;
        let mut state = State::default();
        for peer_entry in std::fs::read_dir(dir)? {
            let peer_entry = peer_entry?;
            if !peer_entry.file_type()?.is_dir() {
                continue;
            }
            let Some(peer) = decode_name(&peer_entry.file_name().to_string_lossy()) else {
                continue;
            };
            for block_entry in std::fs::read_dir(peer_entry.path())? {
                let block_entry = block_entry?;
                let name = block_entry.file_name().to_string_lossy().into_owned();
                // Partially written blocks carry a temporary suffix and are ignored.
                if name.ends_with(".tmp") {
                    continue;
                }
                let Some(id) = decode_block_id(&name) else {
                    continue;
                };
                let data = std::fs::read(block_entry.path())?;
                *state.used.entry(peer.clone()).or_insert(0) += data.len() as u64;
                state.blocks.insert((peer.clone(), id), data.into());
            }
        }
        Ok(Self {
            quota_per_peer,
            max_block: MAX_BLOCK_BYTES,
            dir: Some(dir.to_path_buf()),
            write: Mutex::new(()),
            state: Mutex::new(state),
        })
    }

    fn block_path(&self, peer: &str, id: [u8; 16]) -> Option<PathBuf> {
        let dir = self.dir.as_ref()?;
        let hex: String = id.iter().map(|b| format!("{b:02x}")).collect();
        Some(dir.join(encode_name(peer)).join(hex))
    }

    /// Write a block to disk atomically: temporary file, then rename.
    fn persist(&self, peer: &str, id: [u8; 16], data: &[u8]) -> Result<(), String> {
        let Some(path) = self.block_path(peer, id) else {
            return Ok(());
        };
        let parent = path.parent().ok_or("块路径无效")?;
        std::fs::create_dir_all(parent).map_err(|e| format!("无法写入借出目录：{e}"))?;
        let temporary = path.with_extension("tmp");
        std::fs::write(&temporary, data).map_err(|e| format!("无法写入块：{e}"))?;
        std::fs::rename(&temporary, &path).map_err(|e| format!("无法保存块：{e}"))?;
        Ok(())
    }

    fn unpersist(&self, peer: &str, id: [u8; 16]) {
        if let Some(path) = self.block_path(peer, id) {
            let _ = std::fs::remove_file(path);
        }
    }

    pub fn quota_per_peer(&self) -> u64 {
        self.quota_per_peer
    }

    /// Store a block for `peer`. Replacing a block counts only the size difference.
    pub fn put(&self, peer: &str, id: [u8; 16], data: Vec<u8>) -> Result<(), String> {
        if data.len() > self.max_block {
            return Err(format!("块超过上限 {} 字节", self.max_block));
        }
        // 写入互斥保证「检查额度 → 落盘 → 记账」之间不会被另一个写请求插入，
        // 同时把 state 锁限制在纯内存操作上。
        let _writing = self
            .write
            .lock()
            .map_err(|_| "借出服务状态损坏".to_string())?;
        let key = (peer.to_owned(), id);
        let (used, next) = {
            let state = self
                .state
                .lock()
                .map_err(|_| "借出服务状态损坏".to_string())?;
            let previous = state
                .blocks
                .get(&key)
                .map(|old| old.len() as u64)
                .unwrap_or(0);
            let used = state.used.get(peer).copied().unwrap_or(0);
            (used, used - previous + data.len() as u64)
        };
        if next > self.quota_per_peer {
            return Err(format!(
                "超出借出额度：已用 {used} 字节，额度 {} 字节",
                self.quota_per_peer
            ));
        }
        // Persist before counting it: a block the disk refused must not hold quota.
        self.persist(peer, id, &data)?;
        let mut state = self
            .state
            .lock()
            .map_err(|_| "借出服务状态损坏".to_string())?;
        state.blocks.insert(key, data.into());
        state.used.insert(peer.to_owned(), next);
        Ok(())
    }

    pub fn get(&self, peer: &str, id: [u8; 16]) -> Option<Arc<[u8]>> {
        self.state
            .lock()
            .ok()?
            .blocks
            .get(&(peer.to_owned(), id))
            .cloned()
    }

    /// Remove a block. Returns whether it existed.
    pub fn delete(&self, peer: &str, id: [u8; 16]) -> bool {
        let Ok(_writing) = self.write.lock() else {
            return false;
        };
        let Ok(mut state) = self.state.lock() else {
            return false;
        };
        match state.blocks.remove(&(peer.to_owned(), id)) {
            Some(old) => {
                self.unpersist(peer, id);
                let used = state.used.entry(peer.to_owned()).or_insert(0);
                *used = used.saturating_sub(old.len() as u64);
                true
            }
            None => false,
        }
    }

    pub fn used(&self, peer: &str) -> u64 {
        self.state
            .lock()
            .map(|state| state.used.get(peer).copied().unwrap_or(0))
            .unwrap_or(0)
    }
}

/// Peer names are arbitrary text, so the directory name is hex-encoded: a name can never
/// contain a path separator or refer to another directory.
fn encode_name(peer: &str) -> String {
    peer.bytes().map(|b| format!("{b:02x}")).collect()
}

fn decode_name(name: &str) -> Option<String> {
    if !name.len().is_multiple_of(2) {
        return None;
    }
    let bytes: Option<Vec<u8>> = (0..name.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(name.get(i..i + 2)?, 16).ok())
        .collect();
    String::from_utf8(bytes?).ok()
}

fn decode_block_id(name: &str) -> Option<[u8; 16]> {
    if name.len() != 32 {
        return None;
    }
    let mut id = [0u8; 16];
    for (index, byte) in id.iter_mut().enumerate() {
        *byte = u8::from_str_radix(name.get(index * 2..index * 2 + 2)?, 16).ok()?;
    }
    Some(id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_peer_cannot_exceed_its_quota() {
        let lender = Lender::new(100);
        lender.put("mac", [1; 16], vec![0; 60]).unwrap();
        let refused = lender.put("mac", [2; 16], vec![0; 60]).unwrap_err();
        assert!(refused.contains("超出借出额度"), "{refused}");
        assert_eq!(lender.used("mac"), 60);
    }

    #[test]
    fn replacing_a_block_counts_only_the_difference() {
        let lender = Lender::new(100);
        lender.put("mac", [1; 16], vec![0; 90]).unwrap();
        lender.put("mac", [1; 16], vec![0; 95]).unwrap();
        assert_eq!(lender.used("mac"), 95);
    }

    #[test]
    fn peers_are_isolated_from_each_other() {
        let lender = Lender::new(100);
        lender.put("mac", [1; 16], b"mac-data".to_vec()).unwrap();
        assert_eq!(lender.get("laptop", [1; 16]), None);
        assert!(!lender.delete("laptop", [1; 16]));
        assert_eq!(lender.get("mac", [1; 16]).unwrap().as_ref(), b"mac-data");
    }

    #[test]
    fn deleting_returns_the_quota() {
        let lender = Lender::new(100);
        lender.put("mac", [1; 16], vec![0; 80]).unwrap();
        assert!(lender.delete("mac", [1; 16]));
        assert_eq!(lender.used("mac"), 0);
        lender.put("mac", [2; 16], vec![0; 100]).unwrap();
    }

    #[test]
    fn blocks_survive_a_restart_and_still_count_against_the_quota() {
        let dir = tempfile::tempdir().unwrap();
        {
            let lender = Lender::open(dir.path(), 100).unwrap();
            lender.put("mac", [1; 16], vec![7; 60]).unwrap();
        }
        let reopened = Lender::open(dir.path(), 100).unwrap();
        assert_eq!(&*reopened.get("mac", [1; 16]).unwrap(), &vec![7; 60][..]);
        assert_eq!(reopened.used("mac"), 60);
        assert!(reopened.put("mac", [2; 16], vec![0; 60]).is_err());
    }

    #[test]
    fn a_block_refused_for_quota_leaves_no_file_behind() {
        let dir = tempfile::tempdir().unwrap();
        let lender = Lender::open(dir.path(), 10).unwrap();
        assert!(lender.put("mac", [1; 16], vec![0; 100]).is_err());
        let files: Vec<_> = walk(dir.path());
        assert!(files.is_empty(), "{files:?}");
    }

    #[test]
    fn a_deleted_block_does_not_come_back_after_a_restart() {
        let dir = tempfile::tempdir().unwrap();
        {
            let lender = Lender::open(dir.path(), 100).unwrap();
            lender.put("mac", [3; 16], vec![1; 20]).unwrap();
            assert!(lender.delete("mac", [3; 16]));
        }
        let reopened = Lender::open(dir.path(), 100).unwrap();
        assert_eq!(reopened.get("mac", [3; 16]), None);
        assert_eq!(reopened.used("mac"), 0);
    }

    #[test]
    fn peer_names_cannot_escape_the_directory() {
        let dir = tempfile::tempdir().unwrap();
        let lender = Lender::open(dir.path(), 100).unwrap();
        lender.put("../../escape", [4; 16], vec![2; 8]).unwrap();
        for file in walk(dir.path()) {
            assert!(file.starts_with(dir.path()), "{file:?}");
        }
        drop(lender);
        let reopened = Lender::open(dir.path(), 100).unwrap();
        assert_eq!(
            &*reopened.get("../../escape", [4; 16]).unwrap(),
            &vec![2; 8][..]
        );
    }

    #[test]
    fn a_partly_written_block_is_ignored_on_restart() {
        let dir = tempfile::tempdir().unwrap();
        {
            let lender = Lender::open(dir.path(), 100).unwrap();
            lender.put("mac", [5; 16], vec![9; 10]).unwrap();
        }
        // A crash between write and rename leaves a temporary file behind.
        let peer_dir = dir.path().join(encode_name("mac"));
        std::fs::write(
            peer_dir.join(format!("{}.tmp", "05".repeat(16))),
            vec![0; 500],
        )
        .unwrap();
        let reopened = Lender::open(dir.path(), 100).unwrap();
        assert_eq!(reopened.used("mac"), 10);
    }

    fn walk(root: &std::path::Path) -> Vec<std::path::PathBuf> {
        let mut out = Vec::new();
        for entry in std::fs::read_dir(root).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                out.extend(walk(&path));
            } else {
                out.push(path);
            }
        }
        out
    }

    #[test]
    fn an_oversized_block_is_refused() {
        let lender = Lender::new(u64::MAX);
        assert!(
            lender
                .put("mac", [1; 16], vec![0; MAX_BLOCK_BYTES + 1])
                .is_err()
        );
    }
}
