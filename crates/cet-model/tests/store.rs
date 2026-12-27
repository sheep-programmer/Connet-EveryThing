use cet_model::{ModelStore, ShardSpec};
use std::io::Read;
#[cfg(unix)]
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
};
use tempfile::TempDir;

fn spec(data: &[u8]) -> ShardSpec {
    let hash = *blake3::hash(data).as_bytes();
    ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: data.len() as u64,
        hash,
    }
}

fn sample() -> Vec<u8> {
    (0..1_100_000).map(|index| (index % 251) as u8).collect()
}

#[test]
fn streamed_ingest_resumes_at_the_acknowledged_offset() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = sample();
    let spec = spec(&data);
    let (first, second) = data.split_at(700_000);
    let mut resume = store.import_shard(&spec, [first]).unwrap_err().resume();
    assert_eq!(resume.offset(), 700_000);
    assert_eq!(resume.chunks(), 1);
    drop(store);

    let store = ModelStore::open(root.path()).unwrap();
    resume = store.resume_import(&spec).unwrap();
    assert_eq!(resume.offset(), 700_000);
    resume.push(second).unwrap();
    let mut stored = resume.finish().unwrap();
    let mut stored_bytes = Vec::new();
    stored.read_to_end(&mut stored_bytes).unwrap();
    assert_eq!(stored_bytes, data);
    let mut bytes = Vec::new();
    store
        .open_verified(&spec.id)
        .unwrap()
        .read_to_end(&mut bytes)
        .unwrap();
    assert_eq!(bytes, data);
    assert_eq!(
        store.resume_import(&spec).unwrap().offset(),
        data.len() as u64
    );
}

#[test]
fn repeat_ingest_deduplicates_verified_objects() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = b"same object";
    let spec = spec(data);
    store.import_shard(&spec, [data.as_slice()]).unwrap();
    let before = store.open_verified(&spec.id).unwrap().metadata().unwrap();
    store.import_shard(&spec, [data.as_slice()]).unwrap();
    let after = store.open_verified(&spec.id).unwrap().metadata().unwrap();
    assert_eq!(before.modified().unwrap(), after.modified().unwrap());
}

#[test]
fn partial_state_must_match_the_expected_hash_and_size() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = sample();
    let spec = spec(&data);
    store.import_shard(&spec, [&data[..10]]).unwrap_err();
    let mut changed = spec.clone();
    changed.bytes += 1;
    assert!(store.resume_import(&changed).is_err());
    let metadata_path = root
        .path()
        .join("incoming")
        .join(format!("{}.json", spec.id));
    let mut bytes = std::fs::read(&metadata_path).unwrap();
    let digest = bytes.split_off(bytes.len() - 32);
    let mut metadata: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    metadata["spec"]["hash"][0] =
        serde_json::json!(u8::from(metadata["spec"]["hash"][0].as_u64().unwrap() != 0));
    let mut tampered = serde_json::to_vec(&metadata).unwrap();
    tampered.extend(digest);
    std::fs::write(&metadata_path, tampered).unwrap();
    assert!(store.resume_import(&spec).is_err());
}

#[test]
fn corrupted_partial_data_and_bad_final_hashes_are_not_published() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = sample();
    let expected = spec(&data);
    store.import_shard(&expected, [&data[..100]]).unwrap_err();
    let part = root
        .path()
        .join("incoming")
        .join(format!("{}.part", expected.id));
    std::fs::write(&part, vec![0; 100]).unwrap();
    assert!(store.resume_import(&expected).is_err());

    let wrong = spec(b"expected content");
    store
        .import_shard(&wrong, [b"different data".as_slice()])
        .unwrap_err();
    assert!(store.open_verified(&wrong.id).is_err());
}

#[test]
fn wrong_input_lengths_and_path_ids_are_rejected() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let mut short = spec(b"longer content");
    short.bytes += 1;
    assert!(
        store
            .import_shard(&short, [b"longer content".as_slice()])
            .is_err()
    );
    let mut long = spec(b"short");
    long.bytes -= 1;
    assert!(store.import_shard(&long, [b"short".as_slice()]).is_err());
    for id in ["../escape", "ab/cd", "AB", "xyz"] {
        let malicious = ShardSpec {
            id: id.into(),
            bytes: 1,
            hash: [0; 32],
        };
        assert!(store.import_shard(&malicious, [b"x".as_slice()]).is_err());
    }
    assert!(!root.path().join("escape").exists());
}

#[test]
fn rejected_ids_cannot_be_resumed_into_path_writes() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let malicious = ShardSpec {
        id: "../critical-escape".into(),
        bytes: 1,
        hash: [0; 32],
    };
    let mut resume = store
        .import_shard(&malicious, [b"x".as_slice()])
        .unwrap_err()
        .resume();
    assert!(resume.push(b"x").is_err());
    assert!(!root.path().join("critical-escape.part").exists());
}

#[test]
fn existing_objects_must_match_the_requested_byte_length() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = b"four";
    let expected = spec(data);
    store.import_shard(&expected, [data.as_slice()]).unwrap();
    let mut wrong = expected.clone();
    wrong.bytes += 1;
    assert!(store.import_shard(&wrong, [b"fourx".as_slice()]).is_err());
}

#[test]
fn resume_discards_only_an_unacknowledged_suffix() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = sample();
    let expected = spec(&data);
    store
        .import_shard(&expected, [&data[..700_000]])
        .unwrap_err();
    let part = root
        .path()
        .join("incoming")
        .join(format!("{}.part", expected.id));
    std::fs::write(&part, &data).unwrap();
    let mut resume = store.resume_import(&expected).unwrap();
    assert_eq!(resume.offset(), 700_000);
    resume.push(&data[700_000..]).unwrap();
    let mut stored = resume.finish().unwrap();
    let mut actual = Vec::new();
    stored.read_to_end(&mut actual).unwrap();
    assert_eq!(actual, data);
}

#[test]
fn objects_from_failed_imports_remain_evictable() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let expected = spec(b"orphaned but complete");
    store
        .import_shard(&expected, [&b"orphaned but complete"[..]])
        .unwrap();
    store.evict_to(0).unwrap();
    assert!(store.open_verified(&expected.id).is_err());
}

#[test]
#[cfg(unix)]
fn verified_handles_cannot_be_reopened_onto_different_content() {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let data = sample();
    let expected = spec(&data);
    store
        .import_shard(&expected, data.chunks(1024 * 1024))
        .unwrap();
    let object = root.path().join("objects").join(&expected.id);
    let temporary = root.path().join("objects").join("replacement.tmp");
    let invalid = vec![0; data.len()];
    let stop = Arc::new(AtomicBool::new(false));
    let writer = {
        let stop = stop.clone();
        let object = object.clone();
        thread::spawn(move || {
            let mut valid = false;
            while !stop.load(Ordering::Relaxed) {
                std::fs::write(&temporary, if valid { &data } else { &invalid }).unwrap();
                std::fs::rename(&temporary, &object).unwrap();
                valid = !valid;
            }
        })
    };
    let mut returned_unverified_content = false;
    for _ in 0..64 {
        if let Ok(mut stored) = store.open_verified(&expected.id) {
            let mut bytes = Vec::new();
            stored.read_to_end(&mut bytes).unwrap();
            if blake3::hash(&bytes).to_hex().as_str() != expected.id {
                returned_unverified_content = true;
                break;
            }
        }
    }
    stop.store(true, Ordering::Relaxed);
    writer.join().unwrap();
    assert!(!returned_unverified_content);
}
