//! Where does the time go in one KV spill? Times each stage separately on the same data,
//! with an in-process lender so no network is involved.
//!   cargo run --release -p cet-memx --example kv_profile
use cet_engine::KvCache;
use cet_memx::{Key, envelope};
use std::time::Instant;

/// Best of five runs: other processes only ever slow a run down, so the fastest is the closest
/// to what the code can do.
fn best(mib: f64, label: &str, mut f: impl FnMut()) {
    let mut fastest = f64::MAX;
    for _ in 0..5 {
        let t = Instant::now();
        f();
        fastest = fastest.min(t.elapsed().as_secs_f64());
    }
    println!("{label:<34}{:7.1} MiB/s", mib / fastest);
}

fn main() {
    let (layers, kv_heads, head_dim, tokens) = (32u32, 8u32, 128usize, 512u64);
    let width = kv_heads as usize * head_dim;
    let mut cache = KvCache::new(layers, 32, kv_heads, head_dim as u32, 4096).unwrap();
    for position in 0..tokens {
        for layer in 0..layers {
            let keys: Vec<f32> = (0..width)
                .map(|i| (i as f32 * 0.001) + position as f32)
                .collect();
            let values: Vec<f32> = keys.iter().map(|k| k * 0.5).collect();
            cache.append(layer, 1, position, &keys, &values).unwrap();
        }
    }
    let mib = cache.exported_len(1).unwrap() as f64 / 1048576.0;
    let key = Key::generate().unwrap();
    let mut scratch = Vec::new();
    let mut blobs = Vec::new();

    best(mib, "export (checksum, no clone)", || {
        for layer in 0..layers {
            cache.export_layer_into(1, layer, &mut scratch).unwrap();
        }
    });
    for layer in 0..layers {
        cache.export_layer_into(1, layer, &mut scratch).unwrap();
        blobs.push(scratch.clone());
    }
    best(mib, "blake3 over the blobs", || {
        for blob in &blobs {
            std::hint::black_box(blake3::hash(blob));
        }
    });
    let mut sealed = Vec::new();
    best(mib, "seal (AES-GCM, 4 MiB blocks)", || {
        sealed.clear();
        for blob in &blobs {
            for chunk in blob.chunks(4 * 1024 * 1024) {
                sealed.push(envelope::seal(&key, &[1; 16], chunk).unwrap());
            }
        }
    });
    best(mib, "open (AES-GCM)", || {
        for s in &sealed {
            std::hint::black_box(envelope::open(&key, &[1; 16], s).unwrap());
        }
    });
    let mut target = KvCache::new(layers, 32, kv_heads, head_dim as u32, 4096).unwrap();
    best(mib, "import (parse + checksum)", || {
        for (layer, blob) in blobs.iter().enumerate() {
            target.import_layer(1, layer as u32, blob).unwrap();
        }
    });
}
