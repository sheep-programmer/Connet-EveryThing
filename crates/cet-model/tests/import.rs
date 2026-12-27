use cet_model::*;
use iroh_base::SecretKey;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    io::{Read, Seek, SeekFrom},
};

fn config() -> ModelConfig {
    ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 1,
        intermediate_size: 1,
        layers: 1,
        attention_heads: 1,
        kv_heads: 1,
        head_dim: 1,
        vocab_size: 1,
        max_context: 4,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    }
}
fn names() -> Vec<String> {
    let mut names = vec![
        "token_embedding".into(),
        "final_norm".into(),
        "output_head".into(),
    ];
    for name in [
        "attn_norm",
        "q_proj",
        "k_proj",
        "v_proj",
        "o_proj",
        "ffn_norm",
        "gate_proj",
        "up_proj",
        "down_proj",
    ] {
        names.push(format!("layers.0.{name}"));
    }
    names
}
fn mapping() -> BTreeMap<String, String> {
    names()
        .into_iter()
        .map(|name| {
            let source = name.replace('.', "_");
            (name, source)
        })
        .collect()
}
fn repeated_layer_source() -> (ModelConfig, BTreeMap<String, String>, Vec<u8>) {
    let mut config = config();
    config.layers = 2;
    let names = names()
        .into_iter()
        .chain(
            names()
                .into_iter()
                .skip(3)
                .map(|name| name.replace("layers.0.", "layers.1.")),
        )
        .collect::<Vec<_>>();
    let mapping = names
        .iter()
        .map(|name| (name.clone(), name.replace('.', "_")))
        .collect::<BTreeMap<_, _>>();
    let mut headers = BTreeMap::new();
    let mut data = Vec::new();
    for source in mapping.values() {
        let start = data.len();
        data.extend(0.5_f32.to_le_bytes());
        headers.insert(source.clone(), json!({"dtype":"F32", "shape": if source.contains("norm") { vec![1] } else { vec![1,1] }, "data_offsets":[start, data.len()]}));
    }
    (
        config,
        mapping,
        encode(serde_json::to_vec(&headers).unwrap(), data),
    )
}
fn source(f16: bool) -> Vec<u8> {
    let mut headers = BTreeMap::new();
    let mut data = Vec::new();
    for (canonical, source) in mapping() {
        let start = data.len();
        let index = names().iter().position(|name| name == &canonical).unwrap();
        if f16 {
            data.extend(0x3800_u16.to_le_bytes());
        } else {
            data.extend((index as f32 + 0.5).to_le_bytes());
        }
        headers.insert(source.clone(), json!({"dtype": if f16 { "F16" } else { "F32" }, "shape": if source.contains("norm") { vec![1] } else { vec![1, 1] }, "data_offsets": [start, data.len()]}));
    }
    encode(serde_json::to_vec(&headers).unwrap(), data)
}
fn encode(header: Vec<u8>, data: Vec<u8>) -> Vec<u8> {
    let mut bytes = (header.len() as u64).to_le_bytes().to_vec();
    bytes.extend(header);
    bytes.extend(data);
    bytes
}
fn import(store: &ModelStore, bytes: &[u8]) -> Result<ModelPackage> {
    import_safetensors(store, config(), mapping(), &[bytes], &SecretKey::generate())
}

#[test]
fn f16_and_f32_imports_emit_exact_canonical_f32_tensors() {
    for f16 in [false, true] {
        let root = tempfile::TempDir::new().unwrap();
        let store = ModelStore::open(root.path()).unwrap();
        let package = import(&store, &source(f16)).unwrap();
        assert_eq!(package.manifest().shards.len(), 2);
        for tensor in &package.manifest().tensors {
            let mut shard = store.open_verified(&tensor.shard).unwrap();
            shard.seek(SeekFrom::Start(tensor.offset)).unwrap();
            let mut bytes = Vec::new();
            shard.take(tensor.len).read_to_end(&mut bytes).unwrap();
            let actual = f32::from_le_bytes(bytes.try_into().unwrap());
            let index = names()
                .iter()
                .position(|name| name == &tensor.name)
                .unwrap();
            assert_eq!(actual, if f16 { 0.5 } else { index as f32 + 0.5 });
            assert_eq!(tensor.dtype, TensorDtype::F32);
        }
    }
}

#[test]
fn unsupported_architecture_fails_before_parsing_or_writes() {
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let mut config = config();
    config.architecture = "unknown".into();
    assert!(
        import_safetensors(
            &store,
            config,
            BTreeMap::new(),
            &[b"bad"],
            &SecretKey::generate()
        )
        .is_err()
    );
    assert_eq!(
        std::fs::read_dir(root.path().join("objects"))
            .unwrap()
            .count(),
        0
    );
}

#[test]
fn malformed_headers_ranges_and_dtypes_fail_closed() {
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    assert!(import(&store, b"not a header").is_err());
    assert!(import(&store, &encode(vec![0xff], Vec::new())).is_err());
    assert!(import(&store, &(64_u64 * 1024 * 1024 + 1).to_le_bytes()).is_err());
    assert!(import(&store, &source(false)[..source(false).len() - 1]).is_err());

    let mut headers = BTreeMap::new();
    headers.insert(
        "token_embedding".to_string(),
        json!({"dtype":"F64", "shape":[1,1], "data_offsets":[0,8]}),
    );
    assert!(
        import(
            &store,
            &encode(serde_json::to_vec(&headers).unwrap(), vec![0; 8])
        )
        .is_err()
    );

    let bytes = source(false);
    let header_len = u64::from_le_bytes(bytes[..8].try_into().unwrap()) as usize;
    let mut headers: BTreeMap<String, Value> =
        serde_json::from_slice(&bytes[8..8 + header_len]).unwrap();
    let first = headers.keys().next().unwrap().clone();
    let offsets = headers[&first]["data_offsets"].clone();
    let second = headers.keys().nth(1).unwrap().clone();
    headers.get_mut(&second).unwrap()["data_offsets"] = offsets;
    assert!(
        import(
            &store,
            &encode(
                serde_json::to_vec(&headers).unwrap(),
                bytes[8 + header_len..].to_vec()
            )
        )
        .is_err()
    );
    headers.get_mut(&second).unwrap()["data_offsets"] = json!([u64::MAX - 1, u64::MAX]);
    assert!(
        import(
            &store,
            &encode(
                serde_json::to_vec(&headers).unwrap(),
                bytes[8 + header_len..].to_vec()
            )
        )
        .is_err()
    );
}

#[test]
fn nonfinite_inputs_and_unknown_or_missing_mappings_are_rejected() {
    for f16 in [false, true] {
        let root = tempfile::TempDir::new().unwrap();
        let store = ModelStore::open(root.path()).unwrap();
        let mut bytes = source(f16);
        let start = bytes.len() - 12 * if f16 { 2 } else { 4 };
        let width = if f16 { 2 } else { 4 };
        let bits = if f16 {
            0x7c00_u16.to_le_bytes().to_vec()
        } else {
            f32::NAN.to_le_bytes().to_vec()
        };
        bytes[start..start + width].copy_from_slice(&bits);
        assert!(import(&store, &bytes).is_err());
    }
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let mut unknown = mapping();
    unknown.insert("unknown".into(), "missing".into());
    assert!(
        import_safetensors(
            &store,
            config(),
            unknown,
            &[&source(false)],
            &SecretKey::generate()
        )
        .is_err()
    );
    let mut missing = mapping();
    missing.remove("output_head");
    assert!(
        import_safetensors(
            &store,
            config(),
            missing,
            &[&source(false)],
            &SecretKey::generate()
        )
        .is_err()
    );
    assert_eq!(
        std::fs::read_dir(root.path().join("objects"))
            .unwrap()
            .count(),
        0
    );
}

#[test]
fn identical_layers_share_one_content_addressed_shard() {
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let (config, mapping, source) = repeated_layer_source();
    let package =
        import_safetensors(&store, config, mapping, &[&source], &SecretKey::generate()).unwrap();
    assert_eq!(package.manifest().shards.len(), 2);
    let first = package
        .manifest()
        .tensors
        .iter()
        .find(|tensor| tensor.name == "layers.0.attn_norm")
        .unwrap()
        .shard
        .clone();
    let second = package
        .manifest()
        .tensors
        .iter()
        .find(|tensor| tensor.name == "layers.1.attn_norm")
        .unwrap()
        .shard
        .clone();
    assert_eq!(first, second);
}

#[test]
fn excessive_moe_expansion_is_rejected_before_allocation() {
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let mut config = config();
    config.experts = Some(ExpertConfig {
        count: u32::MAX,
        top_k: 1,
    });
    assert!(
        import_safetensors(&store, config, BTreeMap::new(), &[], &SecretKey::generate(),).is_err()
    );
}
