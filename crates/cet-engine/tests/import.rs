mod common;
use cet_engine::{Batch, Engine, ReferenceEngine, Sequence, StageSpec};
use cet_model::{ModelStore, import_safetensors};
use common::{spec, tiny_model};
use iroh_base::SecretKey;
use serde_json::json;
use std::{
    collections::BTreeMap,
    io::{Read, Seek, SeekFrom},
};

#[test]
fn imported_f32_tensors_execute_identically_in_the_reference_engine() {
    let canonical = tiny_model();
    let mut header = BTreeMap::new();
    let mut data = Vec::new();
    let mut mapping = BTreeMap::new();
    for tensor in &canonical.package.manifest().tensors {
        let mut shard = canonical.store.open_verified(&tensor.shard).unwrap();
        shard.seek(SeekFrom::Start(tensor.offset)).unwrap();
        let mut bytes = Vec::new();
        shard.take(tensor.len).read_to_end(&mut bytes).unwrap();
        let start = data.len();
        data.extend(bytes);
        header.insert(
            tensor.name.clone(),
            json!({"dtype":"F32", "shape":tensor.shape, "data_offsets":[start, data.len()]}),
        );
        mapping.insert(tensor.name.clone(), tensor.name.clone());
    }
    let mut source = (serde_json::to_vec(&header).unwrap().len() as u64)
        .to_le_bytes()
        .to_vec();
    source.extend(serde_json::to_vec(&header).unwrap());
    source.extend(data);
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let imported = import_safetensors(
        &store,
        canonical.package.manifest().config.clone(),
        mapping,
        &[source.as_slice()],
        &SecretKey::generate(),
    )
    .unwrap();
    let engine = ReferenceEngine::new();
    let stage = StageSpec {
        model_id: imported.id().into(),
        config: imported.manifest().config.clone(),
        layer_lo: 0,
        layer_hi: 2,
        holds_embed: true,
        holds_head: true,
        max_context: 8,
    };
    let mut canonical_handle = engine
        .load(&canonical.store, spec(&canonical, 0, 2, true, true))
        .unwrap();
    let mut imported_handle = engine.load(&store, stage).unwrap();
    for (start, tokens) in [(0, vec![0, 1]), (2, vec![2])] {
        let batch = || Batch {
            sequences: vec![Sequence {
                id: 1,
                start_position: start,
                tokens: Some(tokens.clone()),
                activations: None,
            }],
        };
        let expected = engine.forward(&mut canonical_handle, batch()).unwrap();
        let actual = engine.forward(&mut imported_handle, batch()).unwrap();
        assert_eq!(actual.sequences[0].values, expected.sequences[0].values);
    }
}
