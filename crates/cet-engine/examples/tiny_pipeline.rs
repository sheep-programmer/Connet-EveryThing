use cet_engine::{Activations, Batch, Engine, ReferenceEngine, Sequence, StageHandle, StageSpec};
use cet_model::{
    ModelConfig, ModelStore, Quantization, ShardSpec, TensorDtype, TensorSpec, UnsignedManifest,
    import_package, sign_manifest,
};
use iroh_base::SecretKey;
use std::collections::HashMap;

pub fn run() -> Result<(String, String), Box<dyn std::error::Error>> {
    let root = tempfile::TempDir::new()?;
    let store = ModelStore::open(root.path())?;
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 2,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 3,
        max_context: 8,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let mut tensors = vec![
        ("token_embedding".into(), vec![3, 4], values(12)),
        ("output_head".into(), vec![3, 4], values(12)),
        ("final_norm".into(), vec![4], vec![1.0; 4]),
    ];
    for layer in 0..2 {
        let prefix = format!("layers.{layer}.");
        for (name, shape, count) in [
            ("attn_norm", vec![4], 4),
            ("q_proj", vec![4, 4], 16),
            ("k_proj", vec![2, 4], 8),
            ("v_proj", vec![2, 4], 8),
            ("o_proj", vec![4, 4], 16),
            ("ffn_norm", vec![4], 4),
            ("gate_proj", vec![4, 4], 16),
            ("up_proj", vec![4, 4], 16),
            ("down_proj", vec![4, 4], 16),
        ] {
            tensors.push((
                format!("{prefix}{name}"),
                shape,
                if name.contains("norm") {
                    vec![1.0; count]
                } else {
                    values(count)
                },
            ));
        }
    }
    let mut shards = Vec::new();
    let mut specs = Vec::new();
    let mut sources = HashMap::new();
    for (salt, (name, shape, tensor_values)) in tensors.into_iter().enumerate() {
        let bytes: Vec<u8> = tensor_values
            .iter()
            .map(|value| value + salt as f32 / 1000.0)
            .flat_map(|value| value.to_le_bytes())
            .collect();
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
        };
        specs.push(TensorSpec {
            name,
            shard: shard.id.clone(),
            offset: 0,
            len: shard.bytes,
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
    }
    let package = import_package(
        &store,
        sign_manifest(
            UnsignedManifest {
                name: "tiny-pipeline".into(),
                config,
                shards,
                tensors: specs,
                tokenizer: None,
            },
            &SecretKey::generate(),
        ),
        |spec| Ok(sources[spec.id.as_str()].clone()),
    )?;
    let engine = ReferenceEngine::new();
    let stage = |lo, hi, embed, head| StageSpec {
        model_id: package.id().into(),
        config: package.manifest().config.clone(),
        layer_lo: lo,
        layer_hi: hi,
        holds_embed: embed,
        holds_head: head,
        max_context: 8,
    };
    let mut unsplit = vec![engine.load(&store, stage(0, 2, true, true))?];
    let mut split = vec![
        engine.load(&store, stage(0, 1, true, false))?,
        engine.load(&store, stage(1, 2, false, true))?,
    ];
    let unsplit_logits = forward(&engine, &mut unsplit)?;
    let split_logits = forward(&engine, &mut split)?;
    if unsplit_logits != split_logits {
        return Err("split output differs from unsplit output".into());
    }
    let digest = |output: &Activations| {
        blake3::hash(
            &output.sequences[0]
                .values
                .iter()
                .flat_map(|value| value.to_le_bytes())
                .collect::<Vec<_>>(),
        )
        .to_hex()
        .to_string()
    };
    Ok((digest(&unsplit_logits), digest(&split_logits)))
}

fn forward(
    engine: &ReferenceEngine,
    stages: &mut [StageHandle],
) -> Result<Activations, Box<dyn std::error::Error>> {
    let mut output = Vec::new();
    for (start, token_ids) in [(0, vec![0, 1]), (2, vec![2])] {
        let mut batch = Batch {
            sequences: vec![Sequence {
                id: 1,
                start_position: start,
                tokens: Some(token_ids),
                activations: None,
            }],
        };
        let stage_count = stages.len();
        for (index, stage) in stages.iter_mut().enumerate() {
            let activations = engine.forward(stage, batch)?;
            if index + 1 == stage_count {
                output.extend(&activations.sequences[0].values);
                break;
            }
            batch = Batch {
                sequences: activations
                    .sequences
                    .into_iter()
                    .map(|sequence| Sequence {
                        id: sequence.id,
                        start_position: sequence.start_position,
                        tokens: None,
                        activations: Some(sequence.values),
                    })
                    .collect(),
            };
        }
    }
    Ok(Activations {
        sequences: vec![cet_engine::SequenceActivations {
            id: 1,
            start_position: 0,
            values: output,
        }],
    })
}

fn values(count: usize) -> Vec<f32> {
    (0..count)
        .map(|index| ((index % 7) as f32 - 2.0) / 17.0)
        .collect()
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let (unsplit, split) = run()?;
    println!("unsplit BLAKE3: {unsplit}");
    println!("split   BLAKE3: {split}");
    println!("equal: {}", unsplit == split);
    println!("Reference correctness example only; not a production model server.");
    Ok(())
}
