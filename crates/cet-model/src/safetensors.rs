use crate::{
    MAX_HIDDEN_SIZE, MAX_LAYERS, MAX_MANIFEST_BYTES, MAX_TENSORS, MAX_VOCAB_SIZE, ModelConfig,
    ModelError, ModelPackage, ModelStore, Quantization, Result, ShardSpec, SignedManifest,
    TensorDtype, TensorSpec, UnsignedManifest, import_package, sign_manifest,
};
use iroh_base::SecretKey;
use serde::Deserialize;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};

#[derive(Clone, Copy)]
enum SourceDtype {
    F32,
    F16,
}
struct SourceTensor<'a> {
    dtype: SourceDtype,
    shape: Vec<u32>,
    bytes: &'a [u8],
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HeaderTensor {
    dtype: String,
    shape: Vec<u32>,
    data_offsets: [u64; 2],
}

pub fn import_safetensors(
    store: &ModelStore,
    config: ModelConfig,
    mapping: BTreeMap<String, String>,
    sources: &[&[u8]],
    signer: &SecretKey,
) -> Result<ModelPackage> {
    let required = canonical_tensors(&config)?;
    if mapping.len() != required.len() || mapping.keys().any(|name| !required.contains_key(name)) {
        return Err(ModelError::invalid(
            "import mapping must exactly cover canonical tensors",
        ));
    }
    let mut parsed = Vec::with_capacity(sources.len());
    let mut index = HashMap::new();
    for source in sources {
        let tensors = parse_source(source)?;
        for (name, tensor) in tensors {
            if index.insert(name, tensor).is_some() {
                return Err(ModelError::invalid("duplicate source tensor name"));
            }
            parsed.push(());
        }
    }
    if parsed.len() > MAX_TENSORS.saturating_mul(sources.len().max(1)) {
        return Err(ModelError::invalid("source tensor count exceeds bound"));
    }

    let mut groups = BTreeMap::<String, Vec<u8>>::new();
    let mut tensors = Vec::with_capacity(required.len());
    for (canonical, shape) in required {
        let source_name = &mapping[&canonical];
        let source = index
            .get(source_name.as_str())
            .ok_or_else(|| ModelError::invalid(format!("missing source tensor {source_name}")))?;
        if source.shape != shape {
            return Err(ModelError::invalid(format!(
                "wrong source shape for {canonical}"
            )));
        }
        let converted = convert(source)?;
        let group = canonical
            .strip_prefix("layers.")
            .and_then(|name| name.split('.').next())
            .map_or_else(|| "common".to_owned(), |layer| format!("layer:{layer}"));
        let bytes = groups.entry(group).or_default();
        let offset = bytes.len() as u64;
        bytes.extend(&converted);
        tensors.push(TensorSpec {
            name: canonical,
            shard: String::new(),
            offset,
            len: converted.len() as u64,
            shape: source.shape.clone(),
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
    }
    let mut shards = BTreeMap::new();
    let mut group_ids = HashMap::new();
    let mut shard_bytes = HashMap::new();
    for (group, bytes) in groups {
        let hash = *blake3::hash(&bytes).as_bytes();
        let id = blake3::Hash::from_bytes(hash).to_hex().to_string();
        group_ids.insert(group, id.clone());
        shards.insert(
            id.clone(),
            ShardSpec {
                id: id.clone(),
                bytes: bytes.len() as u64,
                hash,
            },
        );
        shard_bytes.insert(id, bytes);
    }
    for tensor in &mut tensors {
        let group = tensor
            .name
            .strip_prefix("layers.")
            .and_then(|name| name.split('.').next())
            .map_or("common".to_owned(), |layer| format!("layer:{layer}"));
        tensor.shard = group_ids[&group].clone();
    }
    let manifest = UnsignedManifest {
        name: "safetensors-import".into(),
        config,
        shards: shards.into_values().collect(),
        tensors,
        tokenizer: None,
    };
    let signed: SignedManifest = sign_manifest(manifest, signer);
    import_package(store, signed, |spec| {
        shard_bytes
            .get(&spec.id)
            .cloned()
            .ok_or_else(|| ModelError::invalid("internal shard mapping missing"))
    })
}

fn parse_source(bytes: &[u8]) -> Result<BTreeMap<String, SourceTensor<'_>>> {
    if bytes.len() < 8 {
        return Err(ModelError::invalid("truncated Safetensors header"));
    }
    let header_len = u64::from_le_bytes(bytes[..8].try_into().expect("eight bytes"));
    if header_len > MAX_MANIFEST_BYTES as u64 {
        return Err(ModelError::invalid("Safetensors header exceeds 64 MiB"));
    }
    let header_len =
        usize::try_from(header_len).map_err(|_| ModelError::invalid("header length overflow"))?;
    let data_start = 8_usize
        .checked_add(header_len)
        .ok_or_else(|| ModelError::invalid("header offset overflow"))?;
    if data_start > bytes.len() {
        return Err(ModelError::invalid("truncated Safetensors header"));
    }
    let headers: BTreeMap<String, Value> = serde_json::from_slice(&bytes[8..data_start])
        .map_err(|error| ModelError::invalid(format!("invalid Safetensors JSON: {error}")))?;
    if headers.len() > MAX_TENSORS {
        return Err(ModelError::invalid("too many Safetensors tensors"));
    }
    let data = &bytes[data_start..];
    let mut result = BTreeMap::new();
    let mut ranges = Vec::new();
    for (name, value) in headers {
        if name == "__metadata__" {
            continue;
        }
        let header: HeaderTensor = serde_json::from_value(value)
            .map_err(|error| ModelError::invalid(format!("invalid tensor header: {error}")))?;
        let dtype = match header.dtype.as_str() {
            "F32" => SourceDtype::F32,
            "F16" => SourceDtype::F16,
            _ => {
                return Err(ModelError::invalid(
                    "only Safetensors F32 and F16 are supported",
                ));
            }
        };
        if header.shape.is_empty() || header.shape.len() > 2 || header.shape.contains(&0) {
            return Err(ModelError::invalid("invalid source tensor shape"));
        }
        let elements = header
            .shape
            .iter()
            .try_fold(1_u64, |total, dimension| {
                total.checked_mul(u64::from(*dimension))
            })
            .ok_or_else(|| ModelError::invalid("source shape overflow"))?;
        let width = match dtype {
            SourceDtype::F32 => 4,
            SourceDtype::F16 => 2,
        };
        let expected = elements
            .checked_mul(width)
            .ok_or_else(|| ModelError::invalid("source tensor length overflow"))?;
        let [start, end] = header.data_offsets;
        if end.checked_sub(start) != Some(expected) || end > data.len() as u64 {
            return Err(ModelError::invalid(
                "source tensor range is invalid or truncated",
            ));
        }
        ranges.push((start, end));
        result.insert(
            name,
            SourceTensor {
                dtype,
                shape: header.shape,
                bytes: &data[start as usize..end as usize],
            },
        );
    }
    ranges.sort_unstable();
    if ranges.windows(2).any(|pair| pair[0].1 > pair[1].0) {
        return Err(ModelError::invalid(
            "duplicate or overlapping source tensor ranges",
        ));
    }
    Ok(result)
}

fn convert(source: &SourceTensor<'_>) -> Result<Vec<u8>> {
    let mut output = Vec::with_capacity(source.bytes.len() / 2 * 4);
    match source.dtype {
        SourceDtype::F32 => {
            for bytes in source.bytes.as_chunks::<4>().0 {
                let value = f32::from_le_bytes(*bytes);
                if !value.is_finite() {
                    return Err(ModelError::invalid("non-finite F32 source value"));
                }
                output.extend(bytes);
            }
        }
        SourceDtype::F16 => {
            for bytes in source.bytes.as_chunks::<2>().0 {
                let value = f16_to_f32(u16::from_le_bytes(*bytes));
                if !value.is_finite() {
                    return Err(ModelError::invalid("non-finite F16 source value"));
                }
                output.extend(value.to_le_bytes());
            }
        }
    }
    Ok(output)
}

fn f16_to_f32(bits: u16) -> f32 {
    let negative = bits & 0x8000 != 0;
    let exponent = ((bits >> 10) & 31) as i32;
    let mantissa = bits & 1023;
    let mut value = if exponent == 0 {
        mantissa as f32 * 2.0_f32.powi(-24)
    } else if exponent == 31 {
        f32::NAN
    } else {
        (1.0 + mantissa as f32 / 1024.0) * 2.0_f32.powi(exponent - 15)
    };
    if negative {
        value = -value;
    }
    value
}

fn canonical_tensors(config: &ModelConfig) -> Result<BTreeMap<String, Vec<u32>>> {
    if config.architecture != "cet_decoder_v1"
        || config.layers == 0
        || config.layers > MAX_LAYERS
        || config.hidden_size == 0
        || config.hidden_size > MAX_HIDDEN_SIZE
        || config.vocab_size == 0
        || config.vocab_size > MAX_VOCAB_SIZE
        || config.intermediate_size == 0
        || config.attention_heads == 0
        || config.kv_heads == 0
        || config.head_dim == 0
        || config.max_context == 0
        || !config.attention_heads.is_multiple_of(config.kv_heads)
        || config.attention_heads.checked_mul(config.head_dim) != Some(config.hidden_size)
        || !config.rms_norm_eps.is_finite()
        || config.rms_norm_eps <= 0.0
        || !config.rope_theta.is_finite()
        || config.rope_theta <= 0.0
        || config.experts.as_ref().is_some_and(|experts| {
            experts.count == 0 || experts.top_k == 0 || experts.top_k > experts.count
        })
    {
        return Err(ModelError::invalid(
            "unsupported import architecture or decoder configuration",
        ));
    }
    let per_layer = if let Some(experts) = &config.experts {
        7_u64
            .checked_add(
                3_u64
                    .checked_mul(u64::from(experts.count))
                    .ok_or_else(|| ModelError::invalid("canonical tensor count overflow"))?,
            )
            .ok_or_else(|| ModelError::invalid("canonical tensor count overflow"))?
    } else {
        9
    };
    let canonical_count = 3_u64
        .checked_add(
            u64::from(config.layers)
                .checked_mul(per_layer)
                .ok_or_else(|| ModelError::invalid("canonical tensor count overflow"))?,
        )
        .ok_or_else(|| ModelError::invalid("canonical tensor count overflow"))?;
    if canonical_count > MAX_TENSORS as u64 {
        return Err(ModelError::invalid("canonical tensor count exceeds bound"));
    }
    let mut result = BTreeMap::new();
    result.insert(
        "token_embedding".into(),
        vec![config.vocab_size, config.hidden_size],
    );
    result.insert("final_norm".into(), vec![config.hidden_size]);
    result.insert(
        "output_head".into(),
        vec![config.vocab_size, config.hidden_size],
    );
    for layer in 0..config.layers {
        let prefix = format!("layers.{layer}.");
        for (name, shape) in [
            ("attn_norm", vec![config.hidden_size]),
            ("q_proj", vec![config.hidden_size, config.hidden_size]),
            (
                "k_proj",
                vec![config.kv_heads * config.head_dim, config.hidden_size],
            ),
            (
                "v_proj",
                vec![config.kv_heads * config.head_dim, config.hidden_size],
            ),
            ("o_proj", vec![config.hidden_size, config.hidden_size]),
            ("ffn_norm", vec![config.hidden_size]),
        ] {
            result.insert(format!("{prefix}{name}"), shape);
        }
        if let Some(experts) = &config.experts {
            result.insert(
                format!("{prefix}router"),
                vec![experts.count, config.hidden_size],
            );
            for expert in 0..experts.count {
                for (name, shape) in ffn_shapes(config) {
                    result.insert(format!("{prefix}experts.{expert}.{name}"), shape);
                }
            }
        } else {
            for (name, shape) in ffn_shapes(config) {
                result.insert(format!("{prefix}{name}"), shape);
            }
        }
    }
    if result.len() > MAX_TENSORS {
        return Err(ModelError::invalid("canonical tensor count exceeds bound"));
    }
    Ok(result)
}
fn ffn_shapes(config: &ModelConfig) -> [(&'static str, Vec<u32>); 3] {
    [
        (
            "gate_proj",
            vec![config.intermediate_size, config.hidden_size],
        ),
        (
            "up_proj",
            vec![config.intermediate_size, config.hidden_size],
        ),
        (
            "down_proj",
            vec![config.hidden_size, config.intermediate_size],
        ),
    ]
}
