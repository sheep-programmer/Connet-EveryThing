use cet_engine::KvCache;

fn filled(tokens: u64) -> KvCache {
    // 2 layers, 2 attention heads sharing 1 KV head, head_dim 2.
    let mut cache = KvCache::new(2, 2, 1, 2, 16).unwrap();
    for position in 0..tokens {
        for layer in 0..2u32 {
            let keys = [position as f32 + layer as f32, 1.5];
            let values = [keys[0] * 2.0, -keys[1]];
            cache.append(layer, 3, position, &keys, &values).unwrap();
        }
    }
    cache
}

#[test]
fn the_computed_length_is_the_length_of_the_real_export() {
    let cache = filled(5);
    assert_eq!(
        cache.exported_len(3).unwrap(),
        cache.export(3).unwrap().len() as u64
    );
}

#[test]
fn layers_exported_one_at_a_time_rebuild_the_whole_export() {
    let original = filled(4);
    let mut rebuilt = KvCache::new(2, 2, 1, 2, 16).unwrap();
    for layer in 0..2u32 {
        let blob = original.export_layer(3, layer).unwrap();
        rebuilt.import_layer(3, layer, &blob).unwrap();
    }
    assert_eq!(rebuilt.export(3).unwrap(), original.export(3).unwrap());
    assert_eq!(rebuilt.position(1, 3), 4);
}

#[test]
fn importing_one_layer_leaves_the_others_alone() {
    let original = filled(2);
    let mut target = KvCache::new(2, 2, 1, 2, 16).unwrap();
    target
        .import_layer(3, 1, &original.export_layer(3, 1).unwrap())
        .unwrap();
    assert_eq!(target.position(1, 3), 2);
    assert_eq!(target.position(0, 3), 0, "layer 0 was not imported");
}

#[test]
fn a_damaged_or_misaddressed_layer_is_refused() {
    let original = filled(2);
    let mut blob = original.export_layer(3, 0).unwrap();
    let mut target = KvCache::new(2, 2, 1, 2, 16).unwrap();
    assert!(
        target.import_layer(3, 2, &blob).is_err(),
        "layer outside the stage"
    );
    let middle = blob.len() / 2;
    blob[middle] ^= 1;
    assert!(
        target.import_layer(3, 0, &blob).is_err(),
        "checksum must catch a flipped bit"
    );
    assert_eq!(target.position(0, 3), 0);
}

#[test]
fn a_layer_blob_is_not_a_whole_export() {
    let original = filled(2);
    let mut target = KvCache::new(2, 2, 1, 2, 16).unwrap();
    assert!(
        target
            .import(3, &original.export_layer(3, 0).unwrap())
            .is_err()
    );
    assert!(
        target
            .import_layer(3, 0, &original.export(3).unwrap())
            .is_err()
    );
}
