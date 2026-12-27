//! Moving one sequence's attention cache (KV) to lenders and back.
//!
//! `spill` exports the sequence, stores the bytes as encrypted blocks, and only then releases
//! the local copy. `restore` loads the blocks, checks them, and imports the sequence again.
//! If any step fails the local cache is left as it was, so the caller can keep the sequence
//! or recompute it.

use crate::pool::{BlockRef, RemotePool};
use anyhow::{Result, anyhow};
use cet_engine::KvCache;
use std::sync::Arc;

/// Where a spilled sequence is kept. Hold on to it until the sequence is restored or dropped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KvSpill {
    pub sequence: u64,
    /// Total size of the cache when it was spilled, in bytes.
    pub bytes: u64,
    /// Blocks for each layer, in layer order. Each layer is moved on its own, so no transfer
    /// holds the whole cache.
    pub layers: Vec<Vec<BlockRef>>,
}

/// Store `sequence` on the lenders one layer at a time, then free it locally. Nothing is freed
/// unless every block of every layer was stored.
pub async fn spill(
    cache: &mut KvCache,
    sequence: u64,
    pool: &RemotePool,
    chunk_bytes: usize,
) -> Result<KvSpill> {
    let total = cache
        .exported_len(sequence)
        .map_err(|e| anyhow!("导出 KV 失败：{e}"))?;
    let mut layers = Vec::new();
    let mut scratch = Vec::new();
    let mut stored: Vec<BlockRef> = Vec::new();
    for layer in 0..cache.layer_count() {
        cache
            .export_layer_into(sequence, layer as u32, &mut scratch)
            .map_err(|e| anyhow!("导出 KV 失败：{e}"))?;
        match pool
            .put_chunked(&scratch, layer_chunk(scratch.len(), chunk_bytes))
            .await
        {
            Ok(blocks) => {
                stored.extend(blocks.iter().cloned());
                layers.push(blocks);
            }
            Err(error) => {
                for block in &stored {
                    pool.delete(block).await;
                }
                return Err(error);
            }
        }
    }
    cache.release(sequence);
    Ok(KvSpill {
        sequence,
        bytes: total,
        layers,
    })
}

/// Block size for one layer. A layer's export is the chunk size plus a few dozen bytes of header
/// and checksum when its cache is a round size, and splitting that into a full block and a tiny
/// one doubles the number of requests for nothing. A layer only slightly over the chunk size
/// therefore goes as one block.
fn layer_chunk(layer_len: usize, chunk_bytes: usize) -> usize {
    if layer_len > chunk_bytes && layer_len <= chunk_bytes + chunk_bytes / 16 {
        layer_len
    } else {
        chunk_bytes
    }
}

/// Bring a spilled sequence back into `cache`, one layer at a time. Each layer's blocks are
/// checked against the recorded hashes, and the engine checks its own checksum before import.
pub async fn restore(cache: &mut KvCache, spill: &KvSpill, pool: &RemotePool) -> Result<()> {
    for (layer, blocks) in spill.layers.iter().enumerate() {
        let exported = pool.get_chunked(blocks).await?;
        cache
            .import_layer(spill.sequence, layer as u32, &exported)
            .map_err(|e| anyhow!("导入 KV 失败：{e}"))?;
    }
    Ok(())
}

/// A `KvSpillStore` that keeps spilled sequences on a [`RemotePool`]. The stage worker calls it
/// from its own thread, so it blocks on the runtime that owns the mesh endpoint. Calling it from
/// a thread that is already inside that runtime would panic, which the stage worker never does.
pub struct RemoteKvSpill {
    runtime: tokio::runtime::Handle,
    pool: Arc<RemotePool>,
    chunk_bytes: usize,
}

impl RemoteKvSpill {
    pub fn new(runtime: tokio::runtime::Handle, pool: Arc<RemotePool>, chunk_bytes: usize) -> Self {
        Self {
            runtime,
            pool,
            chunk_bytes,
        }
    }
}

impl cet_core::KvSpillStore for RemoteKvSpill {
    fn store(&mut self, bytes: &[u8]) -> Result<Vec<u8>> {
        let blocks = self.runtime.block_on(
            self.pool
                .put_chunked(bytes, layer_chunk(bytes.len(), self.chunk_bytes)),
        )?;
        Ok(serde_json::to_vec(&blocks)?)
    }

    fn load(&mut self, handle: &[u8]) -> Result<Vec<u8>> {
        let blocks: Vec<BlockRef> = serde_json::from_slice(handle)?;
        self.runtime.block_on(self.pool.get_chunked(&blocks))
    }

    fn forget(&mut self, handle: &[u8]) {
        if let Ok(blocks) = serde_json::from_slice::<Vec<BlockRef>>(handle) {
            let pool = self.pool.clone();
            self.runtime.block_on(async move {
                for block in &blocks {
                    pool.delete(block).await;
                }
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::envelope::Key;
    use crate::lender::Lender;
    use crate::pool::Peer;
    use std::sync::Arc;

    fn cache_with_tokens(tokens: u64) -> KvCache {
        // 2 layers, 2 attention heads sharing 1 KV head, head_dim 4.
        let mut cache = KvCache::new(2, 2, 1, 4, 64).unwrap();
        for position in 0..tokens {
            for layer in 0..2u32 {
                let keys: Vec<f32> = (0..4)
                    .map(|i| (position * 10 + i + layer as u64) as f32)
                    .collect();
                let values: Vec<f32> = keys.iter().map(|k| k + 0.5).collect();
                cache.append(layer, 7, position, &keys, &values).unwrap();
            }
        }
        cache
    }

    fn pool(lender: &Arc<Lender>) -> RemotePool {
        RemotePool::new(
            Key::generate().unwrap(),
            vec![Peer::Local {
                as_peer: "mac".into(),
                lender: lender.clone(),
            }],
            1,
        )
        .unwrap()
    }

    #[test]
    fn a_layer_just_over_the_chunk_size_goes_as_one_block() {
        assert_eq!(
            layer_chunk(4 * 1024 * 1024 + 44, 4 * 1024 * 1024),
            4 * 1024 * 1024 + 44
        );
        assert_eq!(
            layer_chunk(1000, 4096),
            4096,
            "a small layer is one block anyway"
        );
        assert_eq!(
            layer_chunk(10 * 1024 * 1024, 4 * 1024 * 1024),
            4 * 1024 * 1024,
            "a big layer is still split"
        );
    }

    #[tokio::test]
    async fn every_layer_of_a_round_sized_cache_is_a_single_block() {
        let lender = Arc::new(Lender::new(8 * 1024 * 1024));
        let pool = pool(&lender);
        // 2 layers, width 2: a layer with N tokens exports 8 + 4 + N*16 + 32 bytes.
        let mut cache = cache_with_tokens(10);
        let one_layer = cache.export_layer(7, 0).unwrap().len();
        let spill = spill(&mut cache, 7, &pool, one_layer - 8).await.unwrap();
        assert!(
            spill.layers.iter().all(|blocks| blocks.len() == 1),
            "{:?}",
            spill.layers.iter().map(Vec::len).collect::<Vec<_>>()
        );
        restore(&mut cache, &spill, &pool).await.unwrap();
        assert_eq!(cache.position(1, 7), 10);
    }

    #[tokio::test]
    async fn a_spilled_sequence_comes_back_identical() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool = pool(&lender);
        let mut cache = cache_with_tokens(12);
        let before = cache.export(7).unwrap();

        let spill = spill(&mut cache, 7, &pool, 64).await.unwrap();
        assert_eq!(
            cache.position(0, 7),
            0,
            "the local copy is freed after the spill"
        );
        assert_eq!(spill.bytes, before.len() as u64);

        restore(&mut cache, &spill, &pool).await.unwrap();
        assert_eq!(cache.export(7).unwrap(), before);
        assert_eq!(cache.position(1, 7), 12);
    }

    #[tokio::test]
    async fn generation_can_continue_at_the_next_position_after_a_restore() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool = pool(&lender);
        let mut cache = cache_with_tokens(5);
        let spill = spill(&mut cache, 7, &pool, 64).await.unwrap();
        restore(&mut cache, &spill, &pool).await.unwrap();
        cache.append(0, 7, 5, &[0.0; 4], &[0.0; 4]).unwrap();
        assert_eq!(cache.position(0, 7), 6);
    }

    #[tokio::test]
    async fn a_refused_spill_keeps_the_local_sequence() {
        let lender = Arc::new(Lender::new(16));
        let pool = pool(&lender);
        let mut cache = cache_with_tokens(4);
        let before = cache.export(7).unwrap();
        assert!(spill(&mut cache, 7, &pool, 64).await.is_err());
        assert_eq!(cache.export(7).unwrap(), before);
        assert_eq!(lender.used("mac"), 0);
    }

    #[tokio::test]
    async fn a_lost_spill_fails_and_leaves_the_cache_empty_rather_than_wrong() {
        let lender = Arc::new(Lender::new(1024 * 1024));
        let pool = pool(&lender);
        let mut cache = cache_with_tokens(3);
        let spill = spill(&mut cache, 7, &pool, 64).await.unwrap();
        // The lender drops the blocks (for example after a restart).
        for block in spill.layers.iter().flatten() {
            lender.delete("mac", crate::wire::id_from_hex(&block.id).unwrap());
        }
        assert!(restore(&mut cache, &spill, &pool).await.is_err());
        assert_eq!(
            cache.position(0, 7),
            0,
            "nothing is imported from a failed restore"
        );
        assert!(cache.export(7).is_err());
    }
}
