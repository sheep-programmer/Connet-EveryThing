//! Measures one KV spill and restore to a paired lender, with this process's memory footprint
//! (macOS `phys_footprint`, the figure the system uses for memory pressure; resident size on
//! other platforms) before, after building, after spilling and after restoring.
//!
//! Run through scripts/bench-kv-spill.py, which starts the lender in a separate process:
//!
//!   cargo run --release -p cet-memx --example kv_spill_bench -- \
//!       --identity owner.key --lender lender/mesh-address.json --tokens 512

use anyhow::{Context, Result, anyhow};
use cet_engine::KvCache;
use cet_memx::{Key, Peer, RemotePool, kv};
use std::time::Instant;

fn arg(args: &[String], name: &str) -> Result<String> {
    let at = args
        .iter()
        .position(|a| a == name)
        .with_context(|| format!("missing {name}"))?;
    args.get(at + 1)
        .cloned()
        .ok_or_else(|| anyhow!("missing value for {name}"))
}

#[cfg(target_os = "macos")]
#[allow(non_upper_case_globals)]
unsafe extern "C" {
    static mach_task_self_: u32;
    fn task_info(task: u32, flavor: i32, info: *mut i32, count: *mut u32) -> i32;
}

/// Memory charged to this process in MiB.
#[cfg(target_os = "macos")]
fn footprint_mib() -> f64 {
    // task_vm_info: phys_footprint is the 19th 8-byte field, at byte offset 144.
    const TASK_VM_INFO: i32 = 22;
    let mut buffer = [0i32; 256];
    let mut count = buffer.len() as u32;
    let status = unsafe {
        task_info(
            mach_task_self_,
            TASK_VM_INFO,
            buffer.as_mut_ptr(),
            &mut count,
        )
    };
    if status != 0 {
        return resident_mib();
    }
    let bytes =
        unsafe { std::ptr::read_unaligned((buffer.as_ptr() as *const u8).add(144) as *const u64) };
    bytes as f64 / (1024.0 * 1024.0)
}

#[cfg(not(target_os = "macos"))]
fn footprint_mib() -> f64 {
    resident_mib()
}

/// Resident set size in MiB, from `ps`.
fn resident_mib() -> f64 {
    let output = std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .expect("ps is available");
    let kib: f64 = String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .unwrap_or(0.0);
    kib / 1024.0
}

/// Digest of a sequence's cache, built layer by layer so the check itself holds no large buffer.
fn digest(cache: &KvCache, sequence: u64, layers: u32) -> Result<blake3::Hash> {
    let mut hasher = blake3::Hasher::new();
    for layer in 0..layers {
        hasher.update(
            &cache
                .export_layer(sequence, layer)
                .map_err(|e| anyhow!("{e}"))?,
        );
    }
    Ok(hasher.finalize())
}

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().collect();
    let identity = arg(&args, "--identity").unwrap_or_default();
    let lender = arg(&args, "--lender").unwrap_or_default();
    let tokens: u64 = arg(&args, "--tokens")
        .unwrap_or_else(|_| "512".into())
        .parse()?;

    let local = args.iter().any(|a| a == "--local");
    let runtime = tokio::runtime::Runtime::new()?;
    runtime.block_on(async {
        let peer = if local {
            // Experiment: the lender lives in this process, so no network stack is involved.
            Peer::Local {
                as_peer: "owner".into(),
                lender: std::sync::Arc::new(cet_memx::Lender::new(1 << 40)),
            }
        } else {
            let secret: cet_net::SecretKey = std::fs::read_to_string(&identity)?.trim().parse()?;
            let address: cet_net::EndpointAddr = serde_json::from_str(&std::fs::read_to_string(&lender)?)?;
            let endpoint = cet_net::bind_mesh(secret, None).await?;
            Peer::Mesh { endpoint, address }
        };
        let pool = RemotePool::new(Key::generate()?, vec![peer], 1)?;
        if args.iter().any(|a| a == "--probe") {
            // Cost of one request: tiny (connection + round trip), then a 4 MiB block.
            let mut stat = Vec::new();
            for _ in 0..20 {
                let t = Instant::now();
                pool.stat().await;
                stat.push(t.elapsed().as_secs_f64() * 1000.0);
            }
            let block = vec![7u8; 4 * 1024 * 1024];
            let mut put = Vec::new();
            for _ in 0..12 {
                let t = Instant::now();
                pool.put(&block).await?;
                put.push(t.elapsed().as_secs_f64() * 1000.0);
            }
            let med = |v: &mut Vec<f64>| { v.sort_by(|a, b| a.partial_cmp(b).unwrap()); v[v.len() / 2] };
            // Aggregate throughput with N blocks in flight at once.
            let pool = std::sync::Arc::new(pool);
            let mut parallel = serde_json::Map::new();
            for n in [1usize, 2, 4, 8] {
                let mut best = 0.0f64;
                for _ in 0..3 {
                    let t = Instant::now();
                    let mut set = tokio::task::JoinSet::new();
                    for _ in 0..n * 2 {
                        let pool = pool.clone();
                        let block = block.clone();
                        set.spawn(async move { pool.put(&block).await.map(|_| ()) });
                        while set.len() >= n {
                            set.join_next().await.unwrap()??;
                        }
                    }
                    while let Some(done) = set.join_next().await { done??; }
                    best = best.max((n * 2) as f64 * 4.0 / t.elapsed().as_secs_f64());
                }
                parallel.insert(format!("in_flight_{n}_mib_per_s"), serde_json::json!(best.round()));
            }
            println!("{}", serde_json::Value::Object(parallel));
            println!("{}", serde_json::json!({"stat_ms_median": med(&mut stat), "put_4mib_ms_median": med(&mut put), "put_4mib_mib_per_s": 4.0 / (med(&mut put) / 1000.0)}));
            return Ok(());
        }

        // Shaped like a mid-size model's cache: 32 layers, 8 KV heads, head_dim 128, f32.
        let (layers, kv_heads, head_dim) = (32u32, 8u32, 128usize);
        let width = kv_heads as usize * head_dim;
        let start = footprint_mib();
        let mut cache = KvCache::new(layers, 32, kv_heads, head_dim as u32, 4096)?;
        for position in 0..tokens {
            for layer in 0..layers {
                let keys: Vec<f32> = (0..width).map(|i| (i as f32 * 0.001) + position as f32 + layer as f32).collect();
                let values: Vec<f32> = keys.iter().map(|k| k * 0.5).collect();
                cache.append(layer, 1, position, &keys, &values)?;
            }
        }
        let size_mib = cache.exported_len(1).map_err(|e| anyhow!("{e}"))? as f64 / (1024.0 * 1024.0);
        let built = footprint_mib();
        let digest_before = digest(&cache, 1, layers)?;
        let after_digest = footprint_mib();

        let started = Instant::now();
        let spill = kv::spill(&mut cache, 1, &pool, cet_memx::DEFAULT_CHUNK_BYTES).await?;
        let spill_seconds = started.elapsed().as_secs_f64();
        let spilled = footprint_mib();

        let started = Instant::now();
        kv::restore(&mut cache, &spill, &pool).await?;
        let restore_seconds = started.elapsed().as_secs_f64();
        let restored = footprint_mib();

        let identical = digest(&cache, 1, layers)? == digest_before;
        println!(
            "{}",
            serde_json::json!({
                "tokens": tokens,
                "kv_mib": (size_mib * 10.0).round() / 10.0,
                "blocks": spill.layers.iter().map(Vec::len).sum::<usize>(),
                "spill_seconds": (spill_seconds * 1000.0).round() / 1000.0,
                "spill_mib_per_s": (size_mib / spill_seconds * 10.0).round() / 10.0,
                "restore_seconds": (restore_seconds * 1000.0).round() / 1000.0,
                "restore_mib_per_s": (size_mib / restore_seconds * 10.0).round() / 10.0,
                "identical": identical,
                "footprint_mib": {
                    "start": start.round(),
                    "cache_built": built.round(),
                    "after_digest": after_digest.round(),
                    "after_spill": spilled.round(),
                    "after_restore": restored.round(),
                },
            })
        );
        Ok(())
    })
}
