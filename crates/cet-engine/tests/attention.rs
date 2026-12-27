use cet_engine::{KvCache, grouped_attention};

#[test]
fn one_query_and_grouped_heads_use_the_expected_shared_kv() {
    let output =
        grouped_attention(&[1.0, 0.0], &[vec![1.0, 0.0]], &[vec![2.0, 4.0]], 1, 1).unwrap();
    assert_eq!(output, vec![2.0, 4.0]);
    let query = vec![1.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0];
    let output = grouped_attention(
        &query,
        &[vec![1.0, 0.0, 0.0, 1.0]],
        &[vec![2.0, 4.0, 6.0, 8.0]],
        4,
        2,
    )
    .unwrap();
    assert_eq!(output, vec![2.0, 4.0, 2.0, 4.0, 6.0, 8.0, 6.0, 8.0]);
}

#[test]
fn prefill_is_causal_and_decode_uses_only_the_next_position() {
    let mut cache = KvCache::new(1, 2, 2, 1, 4).unwrap();
    cache.append(0, 7, 0, &[1.0, 1.0], &[2.0, 4.0]).unwrap();
    let first = grouped_attention(
        &[1.0, 1.0],
        &cache.keys(0, 7).unwrap()[..1],
        &cache.values(0, 7).unwrap()[..1],
        1,
        1,
    )
    .unwrap();
    assert_eq!(first, vec![2.0, 4.0]);
    cache.append(0, 7, 1, &[1.0, 1.0], &[6.0, 8.0]).unwrap();
    let second = grouped_attention(
        &[1.0, 1.0],
        cache.keys(0, 7).unwrap(),
        cache.values(0, 7).unwrap(),
        1,
        1,
    )
    .unwrap();
    assert_eq!(second, vec![4.0, 6.0]);
    cache.append(0, 7, 2, &[1.0, 1.0], &[10.0, 12.0]).unwrap();
    let third = grouped_attention(
        &[1.0, 1.0],
        cache.keys(0, 7).unwrap(),
        cache.values(0, 7).unwrap(),
        1,
        1,
    )
    .unwrap();
    assert_eq!(third, vec![6.0, 8.0]);
    assert!(cache.append(0, 7, 2, &[0.0, 0.0], &[0.0, 0.0]).is_err());
    assert!(cache.append(0, 7, 4, &[0.0, 0.0], &[0.0, 0.0]).is_err());
}

#[test]
fn sequence_caches_are_independent_bounded_and_releasable() {
    let mut cache = KvCache::new(1, 1, 1, 1, 1).unwrap();
    cache.append(0, 1, 0, &[1.0], &[2.0]).unwrap();
    cache.append(0, 2, 0, &[3.0], &[4.0]).unwrap();
    assert_eq!(cache.values(0, 1).unwrap(), vec![vec![2.0]]);
    assert_eq!(cache.values(0, 2).unwrap(), vec![vec![4.0]]);
    assert!(cache.append(0, 1, 1, &[0.0], &[0.0]).is_err());
    cache.release(1);
    assert!(cache.keys(0, 1).is_err());
    cache.append(0, 1, 0, &[5.0], &[6.0]).unwrap();
}

#[test]
fn rejected_initial_append_does_not_create_sequence_state() {
    let mut cache = KvCache::new(1, 1, 1, 1, 4).unwrap();
    assert!(cache.append(0, 7, 1, &[1.0], &[2.0]).is_err());
    assert!(cache.export(7).is_err());
}

#[test]
fn kv_export_import_preserves_exact_bytes_and_rejects_corruption() {
    let mut cache = KvCache::new(2, 1, 1, 2, 4).unwrap();
    cache.append(0, 9, 0, &[1.0, 2.0], &[3.0, 4.0]).unwrap();
    cache.append(1, 9, 0, &[5.0, 6.0], &[7.0, 8.0]).unwrap();
    let bytes = cache.export(9).unwrap();
    let mut restored = KvCache::new(2, 1, 1, 2, 4).unwrap();
    restored.import(9, &bytes).unwrap();
    assert_eq!(restored.export(9).unwrap(), bytes);
    assert_eq!(restored.values(1, 9).unwrap(), vec![vec![7.0, 8.0]]);
    let mut corrupt = bytes;
    corrupt[20] ^= 1;
    assert!(restored.import(9, &corrupt).is_err());
}
