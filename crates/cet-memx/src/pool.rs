//! The owner's side: encrypts blocks, places them on lenders, reads them back and checks
//! them. A block is usable only if it decrypts and matches the hash the owner recorded, so
//! a lender that returns a different or older block is detected, not trusted.

use crate::envelope::{self, Key, SEAL_OVERHEAD};
use crate::lender::{Lender, MAX_BLOCK_BYTES};
use crate::service::mesh_call;
use crate::wire::{self, Payload, Reply, Request};
use anyhow::{Result, anyhow, bail, ensure};
use serde::{Deserialize, Serialize};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Default chunk size for [`RemotePool::put_chunked`], in plaintext bytes.
pub const DEFAULT_CHUNK_BYTES: usize = 4 * 1024 * 1024;

/// A lender the owner can reach. `Local` is in-process (tests, a single machine);
/// `Mesh` is a paired device over QUIC.
pub enum Peer {
    Local {
        /// The name the lender files this owner's blocks under.
        as_peer: String,
        lender: Arc<Lender>,
    },
    Mesh {
        endpoint: cet_net::Endpoint,
        address: cet_net::EndpointAddr,
    },
}

impl Peer {
    async fn call(&self, request: &Request, payload: Vec<u8>) -> Result<(Reply, Payload)> {
        match self {
            Peer::Local { as_peer, lender } => {
                Ok(crate::service::apply(lender, as_peer, request, payload))
            }
            Peer::Mesh { endpoint, address } => {
                mesh_call(endpoint, address.clone(), request, &payload).await
            }
        }
    }
}

/// What the owner keeps for one block. It holds no key material and no plaintext.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockRef {
    pub id: String,
    /// Plaintext length in bytes.
    pub len: u64,
    /// blake3 of the plaintext, hex.
    pub hash: String,
    /// Indexes into the pool's peer list that hold a copy.
    pub holders: Vec<usize>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PeerStat {
    pub index: usize,
    pub ok: bool,
    pub used: u64,
    pub quota: u64,
    pub error: Option<String>,
}

/// How long a lender that could not be reached is skipped before it is tried again.
pub const COOLDOWN: Duration = Duration::from_secs(30);

/// Which lenders recently failed to connect. A lender in cooldown is tried only after the
/// others, so one switched-off device does not slow every operation by its timeout.
#[derive(Debug, Default)]
pub struct Cooldown {
    until: Vec<Option<Instant>>,
}

impl Cooldown {
    pub fn new(peers: usize) -> Self {
        Self {
            until: vec![None; peers],
        }
    }

    pub fn is_cooling(&self, index: usize, now: Instant) -> bool {
        matches!(self.until.get(index), Some(Some(until)) if now < *until)
    }

    pub fn mark_unreachable(&mut self, index: usize, now: Instant) {
        if let Some(slot) = self.until.get_mut(index) {
            *slot = Some(now + COOLDOWN);
        }
    }

    pub fn mark_reachable(&mut self, index: usize) {
        if let Some(slot) = self.until.get_mut(index) {
            *slot = None;
        }
    }

    /// Indexes ordered so that peers not in cooldown come first, each group in list order.
    pub fn order(&self, indexes: &[usize], now: Instant) -> Vec<usize> {
        let (mut ready, cooling): (Vec<usize>, Vec<usize>) =
            indexes.iter().partition(|&&i| !self.is_cooling(i, now));
        ready.extend(cooling);
        ready
    }
}

pub struct RemotePool {
    key: Key,
    peers: Vec<Peer>,
    replicas: usize,
    cooldown: Mutex<Cooldown>,
}

impl RemotePool {
    pub fn new(key: Key, peers: Vec<Peer>, replicas: usize) -> Result<Self> {
        ensure!(!peers.is_empty(), "至少需要一台借出方");
        ensure!(
            (1..=peers.len()).contains(&replicas),
            "副本数必须在 1 到借出方数量之间"
        );
        let cooldown = Mutex::new(Cooldown::new(peers.len()));
        Ok(Self {
            key,
            peers,
            replicas,
            cooldown,
        })
    }

    /// Call one lender, updating its cooldown from whether it could be reached at all.
    /// A lender that answers with a refusal (quota, missing block) is reachable.
    async fn call(
        &self,
        index: usize,
        request: &Request,
        payload: Vec<u8>,
    ) -> Result<(Reply, Payload)> {
        let result = self.peers[index].call(request, payload).await;
        if let Ok(mut cooldown) = self.cooldown.lock() {
            match &result {
                Ok(_) => cooldown.mark_reachable(index),
                Err(_) => cooldown.mark_unreachable(index, Instant::now()),
            }
        }
        result
    }

    fn is_cooling(&self, index: usize) -> bool {
        self.cooldown
            .lock()
            .map(|cooldown| cooldown.is_cooling(index, Instant::now()))
            .unwrap_or(false)
    }

    fn order(&self, indexes: &[usize]) -> Vec<usize> {
        match self.cooldown.lock() {
            Ok(cooldown) => cooldown.order(indexes, Instant::now()),
            Err(_) => indexes.to_vec(),
        }
    }

    /// Encrypt `data` as one block and store copies on up to `replicas` lenders.
    pub async fn put(&self, data: &[u8]) -> Result<BlockRef> {
        ensure!(
            data.len() + SEAL_OVERHEAD <= MAX_BLOCK_BYTES,
            "单块超过上限，请用 put_chunked 分块"
        );
        let mut id = [0u8; 16];
        getrandom::fill(&mut id).map_err(|e| anyhow!("无法获取随机数：{e}"))?;
        let sealed = envelope::seal(&self.key, &id, data)?;
        let hex = wire::id_to_hex(&id);
        let request = Request::Put {
            id: hex.clone(),
            len: sealed.len() as u64,
        };
        let mut holders = Vec::new();
        let mut problems = Vec::new();
        let all: Vec<usize> = (0..self.peers.len()).collect();
        for index in self.order(&all) {
            if holders.len() == self.replicas {
                break;
            }
            // A lender that just failed to answer is not worth another timeout for an extra copy.
            // It is tried only while nobody holds the block yet, so a pool whose every lender is
            // in cooldown still gets one more chance.
            if !holders.is_empty() && self.is_cooling(index) {
                problems.push(format!("设备 {index}：最近连不上，这次跳过"));
                continue;
            }
            match self.call(index, &request, sealed.clone()).await {
                Ok((reply, _)) if reply.ok => holders.push(index),
                Ok((reply, _)) => problems.push(format!(
                    "设备 {index}：{}",
                    reply.error.unwrap_or_else(|| "拒绝".into())
                )),
                Err(e) => problems.push(format!("设备 {index}：{e}")),
            }
        }
        ensure!(
            !holders.is_empty(),
            "没有任何借出方接收这块数据：{}",
            problems.join("；")
        );
        Ok(BlockRef {
            id: hex,
            len: data.len() as u64,
            hash: blake3::hash(data).to_hex().to_string(),
            holders,
        })
    }

    /// Read one block back from the first holder that returns valid, matching data.
    pub async fn get(&self, block: &BlockRef) -> Result<Vec<u8>> {
        let id = wire::id_from_hex(&block.id)?;
        let mut problems = Vec::new();
        for index in self.order(&block.holders) {
            if index >= self.peers.len() {
                problems.push(format!("设备 {index} 已不在列表中"));
                continue;
            }
            let request = Request::Get {
                id: block.id.clone(),
            };
            match self.call(index, &request, Vec::new()).await {
                Ok((reply, sealed)) if reply.ok => {
                    match envelope::open(&self.key, &id, sealed.as_ref()) {
                        Ok(plain)
                            if plain.len() as u64 == block.len
                                && blake3::hash(&plain).to_hex().as_str() == block.hash =>
                        {
                            return Ok(plain);
                        }
                        Ok(_) => {
                            problems.push(format!("设备 {index}：内容与记录不符（可能是旧版本）"))
                        }
                        Err(e) => problems.push(format!("设备 {index}：{e}")),
                    }
                }
                Ok((reply, _)) => problems.push(format!(
                    "设备 {index}：{}",
                    reply.error.unwrap_or_else(|| "读取失败".into())
                )),
                Err(e) => problems.push(format!("设备 {index}：{e}")),
            }
        }
        bail!("所有持有这块数据的借出方都读不到：{}", problems.join("；"))
    }

    /// Remove every copy of a block. Returns how many lenders confirmed a deletion.
    pub async fn delete(&self, block: &BlockRef) -> usize {
        let mut deleted = 0;
        for index in self.order(&block.holders) {
            // Cleanup is best effort: a lender that just stopped answering is not waited for.
            // Whatever it still holds is quota it frees on its own when it restarts or is purged.
            if index >= self.peers.len() || self.is_cooling(index) {
                continue;
            }
            let request = Request::Delete {
                id: block.id.clone(),
            };
            if let Ok((reply, _)) = self.call(index, &request, Vec::new()).await
                && reply.ok
                && reply.deleted
            {
                deleted += 1;
            }
        }
        deleted
    }

    /// Split `data` into blocks of at most `chunk` bytes. On failure the blocks already
    /// stored are removed, so a failed upload does not keep borrowed memory.
    pub async fn put_chunked(&self, data: &[u8], chunk: usize) -> Result<Vec<BlockRef>> {
        ensure!(
            (1..=MAX_BLOCK_BYTES - SEAL_OVERHEAD).contains(&chunk),
            "分块大小超出范围"
        );
        let mut blocks: Vec<BlockRef> = Vec::new();
        for part in data.chunks(chunk) {
            match self.put(part).await {
                Ok(block) => blocks.push(block),
                Err(error) => {
                    for block in &blocks {
                        self.delete(block).await;
                    }
                    return Err(error);
                }
            }
        }
        Ok(blocks)
    }

    pub async fn get_chunked(&self, blocks: &[BlockRef]) -> Result<Vec<u8>> {
        let mut out = Vec::with_capacity(blocks.iter().map(|b| b.len as usize).sum());
        for block in blocks {
            out.extend(self.get(block).await?);
        }
        Ok(out)
    }

    /// Usage and reachability of every lender.
    pub async fn stat(&self) -> Vec<PeerStat> {
        let mut stats = Vec::new();
        for index in 0..self.peers.len() {
            match self.call(index, &Request::Stat, Vec::new()).await {
                Ok((reply, _)) if reply.ok => stats.push(PeerStat {
                    index,
                    ok: true,
                    used: reply.used,
                    quota: reply.quota,
                    error: None,
                }),
                Ok((reply, _)) => stats.push(PeerStat {
                    index,
                    ok: false,
                    used: 0,
                    quota: 0,
                    error: reply.error,
                }),
                Err(e) => stats.push(PeerStat {
                    index,
                    ok: false,
                    used: 0,
                    quota: 0,
                    error: Some(e.to_string()),
                }),
            }
        }
        stats
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_put_does_not_wait_on_a_lender_in_cooldown_once_another_holds_the_block() {
        let a = Arc::new(Lender::new(1024 * 1024));
        let b = Arc::new(Lender::new(1024 * 1024));
        let pool = RemotePool::new(
            Key::generate().unwrap(),
            vec![local("mac", &a), local("mac", &b)],
            2,
        )
        .unwrap();
        pool.cooldown
            .lock()
            .unwrap()
            .mark_unreachable(0, Instant::now());
        let block = pool.put(b"degraded but quick").await.unwrap();
        assert_eq!(
            block.holders,
            vec![1],
            "lender 0 is cooling and was skipped"
        );
        assert_eq!(a.used("mac"), 0);
        // Every lender cooling: still tried, so the pool does not refuse for no reason.
        pool.cooldown
            .lock()
            .unwrap()
            .mark_unreachable(1, Instant::now());
        let block = pool.put(b"last resort").await.unwrap();
        assert!(!block.holders.is_empty());
    }

    #[test]
    fn an_unreachable_lender_is_tried_last_until_its_cooldown_passes() {
        let start = Instant::now();
        let mut cooldown = Cooldown::new(3);
        cooldown.mark_unreachable(0, start);
        assert!(cooldown.is_cooling(0, start + Duration::from_secs(1)));
        assert_eq!(cooldown.order(&[0, 1, 2], start), vec![1, 2, 0]);
        // After the cooldown the lender is back in list order.
        let later = start + COOLDOWN + Duration::from_secs(1);
        assert!(!cooldown.is_cooling(0, later));
        assert_eq!(cooldown.order(&[0, 1, 2], later), vec![0, 1, 2]);
    }

    #[test]
    fn a_lender_that_answers_again_leaves_cooldown_at_once() {
        let start = Instant::now();
        let mut cooldown = Cooldown::new(2);
        cooldown.mark_unreachable(1, start);
        cooldown.mark_reachable(1);
        assert!(!cooldown.is_cooling(1, start));
    }

    fn local(name: &str, lender: &Arc<Lender>) -> Peer {
        Peer::Local {
            as_peer: name.into(),
            lender: lender.clone(),
        }
    }

    #[tokio::test]
    async fn a_block_round_trips_through_a_local_lender() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &lender)], 1).unwrap();
        let block = pool.put(b"kv cache page").await.unwrap();
        assert_eq!(block.holders, vec![0]);
        assert_eq!(pool.get(&block).await.unwrap(), b"kv cache page");
    }

    #[tokio::test]
    async fn the_lender_holds_only_ciphertext() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &lender)], 1).unwrap();
        let marker = b"PLAINTEXT-MARKER-XYZ";
        let block = pool.put(marker).await.unwrap();
        let stored = lender
            .get("mac", wire::id_from_hex(&block.id).unwrap())
            .unwrap();
        assert!(!stored.windows(marker.len()).any(|w| w == marker));
    }

    #[tokio::test]
    async fn replicas_are_placed_on_distinct_lenders() {
        let a = Arc::new(Lender::new(1024 * 1024));
        let b = Arc::new(Lender::new(1024 * 1024));
        let pool = RemotePool::new(
            Key::generate().unwrap(),
            vec![local("mac", &a), local("mac", &b)],
            2,
        )
        .unwrap();
        let block = pool.put(b"replicated").await.unwrap();
        assert_eq!(block.holders, vec![0, 1]);
        assert!(a.used("mac") > 0 && b.used("mac") > 0);
    }

    #[tokio::test]
    async fn a_lost_copy_is_read_from_the_replica() {
        let a = Arc::new(Lender::new(1024 * 1024));
        let b = Arc::new(Lender::new(1024 * 1024));
        let pool = RemotePool::new(
            Key::generate().unwrap(),
            vec![local("mac", &a), local("mac", &b)],
            2,
        )
        .unwrap();
        let block = pool.put(b"survives").await.unwrap();
        assert!(a.delete("mac", wire::id_from_hex(&block.id).unwrap()));
        assert_eq!(pool.get(&block).await.unwrap(), b"survives");
    }

    #[tokio::test]
    async fn a_tampered_hash_record_is_detected() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &lender)], 1).unwrap();
        let mut block = pool.put(b"expected").await.unwrap();
        block.hash = blake3::hash(b"something else").to_hex().to_string();
        let error = pool.get(&block).await.unwrap_err().to_string();
        assert!(error.contains("内容与记录不符"), "{error}");
    }

    #[tokio::test]
    async fn a_refused_put_reports_the_quota() {
        let lender = Arc::new(Lender::new(10));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &lender)], 1).unwrap();
        let error = pool.put(&[0u8; 100]).await.unwrap_err().to_string();
        assert!(error.contains("超出借出额度"), "{error}");
    }

    #[tokio::test]
    async fn chunked_data_round_trips_and_a_failed_upload_leaves_nothing_behind() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &lender)], 1).unwrap();
        let data: Vec<u8> = (0..25u8).collect();
        let blocks = pool.put_chunked(&data, 10).await.unwrap();
        assert_eq!(blocks.len(), 3);
        assert_eq!(pool.get_chunked(&blocks).await.unwrap(), data);

        // Quota fits one sealed 10-byte block only: the second chunk is refused and
        // the first is removed again.
        let small = Arc::new(Lender::new((10 + SEAL_OVERHEAD) as u64));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &small)], 1).unwrap();
        assert!(pool.put_chunked(&data, 10).await.is_err());
        assert_eq!(small.used("mac"), 0);
    }

    #[tokio::test]
    async fn stat_reports_usage_and_quota() {
        let lender = Arc::new(Lender::new(4096));
        let pool =
            RemotePool::new(Key::generate().unwrap(), vec![local("mac", &lender)], 1).unwrap();
        pool.put(b"abc").await.unwrap();
        let stats = pool.stat().await;
        assert!(stats[0].ok);
        assert_eq!(stats[0].quota, 4096);
        assert_eq!(stats[0].used, (3 + SEAL_OVERHEAD) as u64);
    }
}
