//! `cet memx`: the owner's side of lending memory. Data is encrypted here, stored as blocks on
//! paired lenders, and read back with a hash check. The block references (ids, hashes and
//! which lender holds each block) are written to a file the owner keeps.

use anyhow::{Context, Result, ensure};
use cet_memx::{BlockRef, Key, Peer, RemotePool};
use std::path::{Path, PathBuf};

/// Largest file `put` will read in one go.
const MAX_PUT_BYTES: u64 = 1024 * 1024 * 1024;

pub struct Session {
    pub identity: PathBuf,
    pub lenders: Vec<PathBuf>,
    pub memx_key: PathBuf,
    pub lan: bool,
}

pub fn run(session: &Session, action: &crate::MemxAction) -> Result<()> {
    let runtime = tokio::runtime::Runtime::new()?;
    let secret: cet_net::SecretKey = std::fs::read_to_string(&session.identity)
        .with_context(|| format!("无法读取身份文件 {}", session.identity.display()))?
        .trim()
        .parse()?;
    let lan = if session.lan {
        cet_net::LanDiscovery::Resolve
    } else {
        cet_net::LanDiscovery::Off
    };
    let endpoint = runtime.block_on(cet_net::bind_mesh_with(secret, None, lan))?;
    let key = Key::load_or_create(&session.memx_key)?;

    let replicas = match action {
        crate::MemxAction::Put { replicas, .. } => *replicas,
        _ => 1,
    };
    let mut peers = Vec::new();
    for path in &session.lenders {
        let address: cet_net::EndpointAddr = serde_json::from_str(
            &std::fs::read_to_string(path)
                .with_context(|| format!("无法读取借出方地址 {}", path.display()))?,
        )?;
        peers.push(Peer::Mesh {
            endpoint: endpoint.clone(),
            address,
        });
    }
    let pool = RemotePool::new(key, peers, replicas)?;

    let result = runtime.block_on(async {
        match action {
            crate::MemxAction::Put {
                file,
                refs,
                chunk_mb,
                ..
            } => put(&pool, file, refs, *chunk_mb).await,
            crate::MemxAction::Get { refs, out } => get(&pool, refs, out).await,
            crate::MemxAction::Delete { refs } => delete(&pool, refs).await,
            crate::MemxAction::Stat => {
                println!("{}", serde_json::to_string_pretty(&pool.stat().await)?);
                Ok(())
            }
        }
    });
    // The process exits right after this, which closes the endpoint anyway. Waiting for a
    // full graceful close costs seconds per command, so the wait is bounded.
    let _ = runtime.block_on(async {
        tokio::time::timeout(std::time::Duration::from_millis(500), endpoint.close()).await
    });
    result
}

async fn put(pool: &RemotePool, file: &Path, refs: &Path, chunk_mb: usize) -> Result<()> {
    ensure!((1..=4).contains(&chunk_mb), "--chunk-mb 必须在 1 到 4 之间");
    let size = std::fs::metadata(file)?.len();
    ensure!(size <= MAX_PUT_BYTES, "文件超过 1 GiB，请分批放入");
    let data = std::fs::read(file)?;
    let blocks = pool.put_chunked(&data, chunk_mb * 1024 * 1024).await?;
    write_refs(refs, &blocks)?;
    println!(
        "{}",
        serde_json::json!({
            "bytes": data.len(),
            "blocks": blocks.len(),
            "refs": refs.display().to_string(),
        })
    );
    Ok(())
}

async fn get(pool: &RemotePool, refs: &Path, out: &Path) -> Result<()> {
    let blocks = read_refs(refs)?;
    let data = pool.get_chunked(&blocks).await?;
    ensure!(!out.exists(), "输出文件已存在，不覆盖：{}", out.display());
    std::fs::write(out, &data)?;
    println!(
        "{}",
        serde_json::json!({"bytes": data.len(), "blocks": blocks.len(), "out": out.display().to_string()})
    );
    Ok(())
}

async fn delete(pool: &RemotePool, refs: &Path) -> Result<()> {
    let blocks = read_refs(refs)?;
    let mut confirmed = 0;
    for block in &blocks {
        confirmed += pool.delete(block).await;
    }
    println!(
        "{}",
        serde_json::json!({"blocks": blocks.len(), "deleted_copies": confirmed})
    );
    Ok(())
}

fn write_refs(path: &Path, blocks: &[BlockRef]) -> Result<()> {
    ensure!(!path.exists(), "引用文件已存在，不覆盖：{}", path.display());
    let text = serde_json::to_string_pretty(blocks)?;
    std::fs::write(path, text).with_context(|| format!("无法写入 {}", path.display()))
}

fn read_refs(path: &Path) -> Result<Vec<BlockRef>> {
    let text = std::fs::read_to_string(path)
        .with_context(|| format!("无法读取引用文件 {}", path.display()))?;
    Ok(serde_json::from_str(&text)?)
}
