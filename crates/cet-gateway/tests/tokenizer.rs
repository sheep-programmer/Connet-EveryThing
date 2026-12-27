use cet_fabric::batch::SamplingParams;
use cet_gateway::{ChatRequest, GatewayConfig, GatewayError, IncrementalDecoder, Tokenizer};
use cet_model::{
    ModelConfig, ModelStore, Quantization, ShardSpec, TensorDtype, TensorSpec, TokenizerSpec,
    UnsignedManifest,
};
use std::{net::SocketAddr, time::Duration};

fn store_with_vocab(vocab: &[&str]) -> (tempfile::TempDir, ModelStore, UnsignedManifest) {
    let root = tempfile::tempdir().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let bytes = serde_json::to_vec(vocab).unwrap();
    let hash = *blake3::hash(&bytes).as_bytes();
    let vocab_shard = ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: bytes.len() as u64,
        hash,
    };
    store
        .import_shard(&vocab_shard, [bytes.as_slice()])
        .unwrap();
    let weight_id = "01".repeat(32);
    let vocab_size = vocab.len() as u32;
    let manifest = UnsignedManifest {
        name: "tokenizer-test".into(),
        config: ModelConfig {
            architecture: "cet_decoder_v1".into(),
            hidden_size: 32,
            intermediate_size: 64,
            layers: 1,
            attention_heads: 1,
            kv_heads: 1,
            head_dim: 32,
            vocab_size,
            max_context: 128,
            rms_norm_eps: 1e-5,
            rope_theta: 10_000.0,
            experts: None,
        },
        shards: vec![
            vocab_shard.clone(),
            ShardSpec {
                id: weight_id.clone(),
                bytes: u64::from(vocab_size) * 256 + 256,
                hash: [1; 32],
            },
        ],
        tensors: vec![
            tensor(
                "token_embedding",
                &weight_id,
                0,
                u64::from(vocab_size) * 128,
                vec![vocab_size, 32],
            ),
            tensor(
                "layers.0.attn_norm",
                &weight_id,
                u64::from(vocab_size) * 128,
                128,
                vec![32],
            ),
            tensor(
                "output_head",
                &weight_id,
                u64::from(vocab_size) * 128 + 128,
                u64::from(vocab_size) * 128,
                vec![vocab_size, 32],
            ),
            tensor(
                "final_norm",
                &weight_id,
                u64::from(vocab_size) * 256 + 128,
                128,
                vec![32],
            ),
        ],
        tokenizer: Some(TokenizerSpec {
            format: "cet-vocab-v1".into(),
            shard: vocab_shard.id,
            bytes: vocab_shard.bytes,
            hash: vocab_shard.hash,
            eos_token: 0,
        }),
    };
    (root, store, manifest)
}

fn tensor(name: &str, shard: &str, offset: u64, len: u64, shape: Vec<u32>) -> TensorSpec {
    TensorSpec {
        name: name.into(),
        shard: shard.into(),
        offset,
        len,
        shape,
        dtype: TensorDtype::F32,
        quantization: Quantization::F32,
    }
}

fn config() -> GatewayConfig {
    GatewayConfig {
        bind: "127.0.0.1:0".parse().unwrap(),
        queue_capacity: 64,
        max_wait: Duration::from_secs(30),
        response_timeout: Duration::from_secs(300),
        kv_budget_bytes: 1024 * 1024,
        prefill_chunk_tokens: 512,
        max_output_tokens: 512,
    }
}

#[test]
fn signed_vocab_tokenizer_roundtrips_and_rejects_unknown_text() {
    let (_root, store, manifest) = store_with_vocab(&["<eos>", "a", "ab", "你", "好"]);
    let tokenizer = Tokenizer::load(&store, &manifest).unwrap();
    let tokens = tokenizer.encode("ab你好a").unwrap();
    assert_eq!(tokens, vec![2, 3, 4, 1]);
    assert_eq!(tokenizer.decode(&tokens).unwrap(), "ab你好a");

    let mut decoder = IncrementalDecoder::default();
    let mut output = String::new();
    for token in tokens {
        output.push_str(&tokenizer.decode_incremental(&mut decoder, token).unwrap());
    }
    assert_eq!(output, "ab你好a");
    assert!(matches!(
        tokenizer.encode(""),
        Err(GatewayError::Invalid(_))
    ));
    assert!(matches!(
        tokenizer.encode("missing"),
        Err(GatewayError::Invalid(_))
    ));
    assert!(tokenizer.decode(&[5]).is_err());
}

#[test]
fn unknown_tokenizer_format_and_options_are_not_ignored() {
    let (_root, store, mut manifest) = store_with_vocab(&["<eos>", "a"]);
    manifest.tokenizer.as_mut().unwrap().format = "other".into();
    assert!(matches!(
        Tokenizer::load(&store, &manifest),
        Err(GatewayError::Unsupported(_))
    ));
    manifest.tokenizer.as_mut().unwrap().format = "cet-vocab-v1".into();
    manifest.tokenizer.as_mut().unwrap().eos_token = 2;
    assert!(Tokenizer::load(&store, &manifest).is_err());

    for json in [
        r#"{"model":"m","messages":[{"role":"user","content":"a"}],"top_p":0.9}"#,
        r#"{"model":"m","messages":[{"role":"user","content":"a"}],"tools":[]}"#,
        r#"{"model":"m","messages":[{"role":"user","content":[{"type":"text","text":"a"}]}]}"#,
    ] {
        assert!(serde_json::from_str::<ChatRequest>(json).is_err());
    }
    let mut request: ChatRequest = serde_json::from_str(
        r#"{"model":"m","messages":[{"role":"user","content":"a"}],"sampling":{"type":"temperature","millicelsius":0,"seed":1}}"#,
    )
    .unwrap();
    assert!(request.validate().is_err());
    request.sampling = SamplingParams::Greedy;
    request.max_tokens = Some(0);
    assert!(request.validate().is_err());
}

#[test]
fn tokenizer_rejects_bad_vocab_duplicates_and_invalid_utf8() {
    let (_root, store, manifest) = store_with_vocab(&["<eos>", "", "a"]);
    assert!(Tokenizer::load(&store, &manifest).is_err());
    let (_root, store, manifest) = store_with_vocab(&["<eos>", "a", "a"]);
    assert!(Tokenizer::load(&store, &manifest).is_err());
    let too_many = (0..4097)
        .map(|index| format!("t{index:04}"))
        .collect::<Vec<_>>();
    let refs = too_many.iter().map(String::as_str).collect::<Vec<_>>();
    let (_root, store, manifest) = store_with_vocab(&refs);
    assert!(Tokenizer::load(&store, &manifest).is_err());

    let maximum = (0..4096)
        .map(|index| format!("t{index:04}"))
        .collect::<Vec<_>>();
    let refs = maximum.iter().map(String::as_str).collect::<Vec<_>>();
    let (_root, store, manifest) = store_with_vocab(&refs);
    assert!(Tokenizer::load(&store, &manifest).is_ok());

    let root = tempfile::tempdir().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let bytes = vec![0xff, 0xfe];
    let hash = *blake3::hash(&bytes).as_bytes();
    let shard = ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: 2,
        hash,
    };
    store.import_shard(&shard, [bytes.as_slice()]).unwrap();
    let (_root, _store, mut manifest) = store_with_vocab(&["<eos>", "a"]);
    manifest.shards[0] = shard.clone();
    manifest.tokenizer = Some(TokenizerSpec {
        format: "cet-vocab-v1".into(),
        shard: shard.id,
        bytes: shard.bytes,
        hash: shard.hash,
        eos_token: 0,
    });
    assert!(Tokenizer::load(&store, &manifest).is_err());
}

#[test]
fn request_messages_allow_only_optional_system_and_one_text_user() {
    let valid: ChatRequest = serde_json::from_str(
        r#"{"model":"m","messages":[{"role":"system","content":"rules"},{"role":"user","content":"a"}]}"#,
    )
    .unwrap();
    assert_eq!(valid.text().unwrap(), "rules\na");
    for messages in [
        r#"[]"#,
        r#"[{"role":"user","content":""}]"#,
        r#"[{"role":"user","content":"a"},{"role":"user","content":"b"}]"#,
        r#"[{"role":"user","content":"a"},{"role":"system","content":"late"}]"#,
    ] {
        let json = format!(r#"{{"model":"m","messages":{messages}}}"#);
        let request: ChatRequest = serde_json::from_str(&json).unwrap();
        assert!(request.validate().is_err());
    }
    assert!(
        serde_json::from_str::<ChatRequest>(
            r#"{"model":"m","messages":[{"role":"assistant","content":"a"}]}"#
        )
        .is_err()
    );
}

#[test]
fn gateway_config_rejects_non_loopback_and_unbounded_values() {
    config().validate().unwrap();
    let mut ipv6 = config();
    ipv6.bind = "[::1]:0".parse::<SocketAddr>().unwrap();
    ipv6.validate().unwrap();
    for bind in ["0.0.0.0:0", "[::]:0", "192.168.1.2:0"] {
        let mut invalid = config();
        invalid.bind = bind.parse().unwrap();
        assert!(invalid.validate().is_err());
    }
    for capacity in [0, 65] {
        let mut invalid = config();
        invalid.queue_capacity = capacity;
        assert!(invalid.validate().is_err());
    }
    for wait in [Duration::ZERO, Duration::from_secs(31)] {
        let mut invalid = config();
        invalid.max_wait = wait;
        assert!(invalid.validate().is_err());
    }
    for budget in [0, u64::MAX] {
        let mut invalid = config();
        invalid.kv_budget_bytes = budget;
        assert!(invalid.validate().is_err());
    }
    for tokens in [0, 4097] {
        let mut invalid = config();
        invalid.prefill_chunk_tokens = tokens;
        assert!(invalid.validate().is_err());
        let mut invalid = config();
        invalid.max_output_tokens = tokens;
        assert!(invalid.validate().is_err());
    }
}
