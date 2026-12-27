//! Real QUIC: a lender and an owner on separate endpoints, paired the same way as cetd.

use cet_memx::{Key, Lender, MEMX_ALPN, Peer, RemotePool, lender_service};
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

struct Lab {
    server: cet_net::Endpoint,
    client: cet_net::Endpoint,
    lender: Arc<Lender>,
    task: tokio::task::JoinHandle<anyhow::Result<()>>,
}

impl Drop for Lab {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// A lender serving memory to `client` only.
async fn lab(quota: u64) -> Lab {
    let client = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let paired = client.id();
    serve_lab(quota, paired, Some(client)).await
}

/// A lender that pairs with `paired`. Given `client`, the lab's own owner endpoint is
/// that identity; otherwise the owner is some other endpoint the lender does not pair with.
async fn serve_lab(
    quota: u64,
    paired: cet_net::EndpointId,
    client: Option<cet_net::Endpoint>,
) -> Lab {
    let server = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let client = match client {
        Some(client) => client,
        None => cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
            .await
            .unwrap(),
    };
    let lender = Arc::new(Lender::new(quota));
    let task = tokio::spawn(cet_net::serve_mesh_with_services(
        server.clone(),
        Arc::new(move |id| id == paired),
        Arc::new(|_, _| panic!("no control calls in this test")),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        HashMap::from([(MEMX_ALPN, lender_service(lender.clone()))]),
    ));
    Lab {
        server,
        client,
        lender,
        task,
    }
}

fn borrow_from(lab: &Lab) -> Peer {
    Peer::Mesh {
        endpoint: lab.client.clone(),
        address: lab.server.addr(),
    }
}

/// The namespace the lender files the owner's blocks under.
fn owner_name(lab: &Lab) -> String {
    lab.client.id().to_string()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_large_buffer_is_stored_as_ciphertext_and_comes_back_intact() {
    let lab = lab(64 * 1024 * 1024).await;
    let pool = RemotePool::new(Key::generate().unwrap(), vec![borrow_from(&lab)], 1).unwrap();

    let marker = b"MEMX-PLAINTEXT-MARKER";
    let mut data = marker.to_vec();
    data.extend((0..10 * 1024 * 1024).map(|i| (i % 251) as u8));

    let blocks = tokio::time::timeout(
        Duration::from_secs(60),
        pool.put_chunked(&data, cet_memx::DEFAULT_CHUNK_BYTES),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(blocks.len(), 3, "10 MiB in 4 MiB chunks");

    let back = pool.get_chunked(&blocks).await.unwrap();
    assert_eq!(back, data);

    // The lender's copy is ciphertext: the marker is nowhere in what it stores.
    let stored = lab
        .lender
        .get(
            &owner_name(&lab),
            cet_memx::wire::id_from_hex(&blocks[0].id).unwrap(),
        )
        .unwrap();
    assert!(!stored.windows(marker.len()).any(|w| w == marker));
    assert!(lab.lender.used(&owner_name(&lab)) >= data.len() as u64);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_device_that_is_not_paired_cannot_borrow_memory() {
    let server = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let stranger = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let lender = Arc::new(Lender::new(1024 * 1024));
    let task = tokio::spawn(cet_net::serve_mesh_with_services(
        server.clone(),
        Arc::new(|_| false),
        Arc::new(|_, _| panic!("no control calls in this test")),
        None,
        Arc::new(cet_net::PairRateLimiter::default_limits()),
        HashMap::from([(MEMX_ALPN, lender_service(lender.clone()))]),
    ));
    let pool = RemotePool::new(
        Key::generate().unwrap(),
        vec![Peer::Mesh {
            endpoint: stranger.clone(),
            address: server.addr(),
        }],
        1,
    )
    .unwrap();
    let result = tokio::time::timeout(Duration::from_secs(30), pool.put(b"nope"))
        .await
        .expect("an unpaired connection must be refused promptly");
    assert!(result.is_err());
    assert_eq!(lender.used(&stranger.id().to_string()), 0);
    task.abort();
}

#[tokio::test(flavor = "multi_thread")]
async fn the_quota_is_enforced_over_the_network() {
    let lab = lab(1024 * 1024).await;
    let pool = RemotePool::new(Key::generate().unwrap(), vec![borrow_from(&lab)], 1).unwrap();
    let error = pool
        .put(&vec![7u8; 2 * 1024 * 1024])
        .await
        .unwrap_err()
        .to_string();
    assert!(error.contains("超出借出额度"), "{error}");
    let stats = pool.stat().await;
    assert!(stats[0].ok);
    assert_eq!(stats[0].quota, 1024 * 1024);
    assert_eq!(stats[0].used, 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_refusing_device_is_skipped_and_the_block_lands_on_a_working_one() {
    // `refusing` pairs with some other device, so the owner is refused by its admission.
    let other = cet_net::bind_mesh(cet_net::SecretKey::generate(), None)
        .await
        .unwrap();
    let refusing = serve_lab(1024 * 1024, other.id(), None).await;
    let working = lab(1024 * 1024).await;
    let pool = RemotePool::new(
        Key::generate().unwrap(),
        vec![
            Peer::Mesh {
                endpoint: refusing.client.clone(),
                address: refusing.server.addr(),
            },
            borrow_from(&working),
        ],
        1,
    )
    .unwrap();
    let block = tokio::time::timeout(Duration::from_secs(60), pool.put(b"failover"))
        .await
        .expect("placement must not hang on a refusing device")
        .unwrap();
    assert_eq!(block.holders, vec![1]);
    assert_eq!(pool.get(&block).await.unwrap(), b"failover");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_kv_cache_spilled_over_the_network_comes_back_identical() {
    let lab = lab(64 * 1024 * 1024).await;
    let pool = RemotePool::new(Key::generate().unwrap(), vec![borrow_from(&lab)], 1).unwrap();
    // 2 layers, 2 attention heads sharing 1 KV head, head_dim 8, 300 tokens.
    let mut cache = cet_engine::KvCache::new(2, 2, 1, 8, 1024).unwrap();
    for position in 0..300u64 {
        for layer in 0..2u32 {
            let keys: Vec<f32> = (0..8)
                .map(|i| (position * 8 + i) as f32 + layer as f32)
                .collect();
            let values: Vec<f32> = keys.iter().map(|k| k * 0.25).collect();
            cache.append(layer, 1, position, &keys, &values).unwrap();
        }
    }
    let before = cache.export(1).unwrap();
    let spill = cet_memx::kv::spill(&mut cache, 1, &pool, 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(cache.position(0, 1), 0);
    cet_memx::kv::restore(&mut cache, &spill, &pool)
        .await
        .unwrap();
    assert_eq!(cache.export(1).unwrap(), before);
    assert!(lab.lender.used(&owner_name(&lab)) >= before.len() as u64);
}
