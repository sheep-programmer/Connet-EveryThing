use crate::{
    MANIFEST_DOMAIN, MAX_HIDDEN_SIZE, MAX_LAYERS, MAX_MANIFEST_BYTES, MAX_TENSORS, MAX_VOCAB_SIZE,
    ModelError, Quantization, Result, SignedManifest, TensorDtype, TensorSpec, UnsignedManifest,
};
use iroh_base::{PublicKey, SecretKey, Signature};
use std::collections::{HashMap, HashSet};

pub fn canonical_manifest_bytes(manifest: &UnsignedManifest) -> Result<Vec<u8>> {
    serde_json::to_vec(manifest).map_err(|error| ModelError::invalid(error.to_string()))
}

fn signed_bytes(manifest: &UnsignedManifest) -> Result<Vec<u8>> {
    let mut bytes = Vec::from(MANIFEST_DOMAIN);
    bytes.extend(canonical_manifest_bytes(manifest)?);
    Ok(bytes)
}

pub fn sign_manifest(manifest: UnsignedManifest, key: &SecretKey) -> SignedManifest {
    let bytes = signed_bytes(&manifest).expect("manifest serialization cannot fail");
    SignedManifest {
        manifest,
        signer: *key.public().as_bytes(),
        signature: key.sign(&bytes).to_bytes(),
    }
}

pub fn verify_manifest(signed: &SignedManifest) -> Result<&UnsignedManifest> {
    signed.validate_structure()?;
    validate_manifest(&signed.manifest)?;
    let public = PublicKey::from_bytes(&signed.signer)
        .map_err(|error| ModelError::invalid(format!("invalid manifest signer: {error}")))?;
    public
        .verify(
            &signed_bytes(&signed.manifest)?,
            &Signature::from_bytes(&signed.signature),
        )
        .map_err(|_| ModelError::invalid("manifest signature verification failed"))?;
    Ok(&signed.manifest)
}

pub fn validate_manifest(manifest: &UnsignedManifest) -> Result<()> {
    let config = &manifest.config;
    if config.architecture != "cet_decoder_v1" {
        return invalid("unsupported model architecture");
    }
    if config.layers == 0 || config.layers > MAX_LAYERS {
        return invalid("layers must be between 1 and 512");
    }
    if config.hidden_size == 0 || config.hidden_size > MAX_HIDDEN_SIZE {
        return invalid("hidden_size is outside the supported bound");
    }
    if config.vocab_size == 0 || config.vocab_size > MAX_VOCAB_SIZE {
        return invalid("vocab_size is outside the supported bound");
    }
    if config.intermediate_size == 0
        || config.attention_heads == 0
        || config.kv_heads == 0
        || config.head_dim == 0
        || config.max_context == 0
        || !config.attention_heads.is_multiple_of(config.kv_heads)
        || config.attention_heads.checked_mul(config.head_dim) != Some(config.hidden_size)
    {
        return invalid("invalid decoder dimensions");
    }
    if !config.rms_norm_eps.is_finite()
        || config.rms_norm_eps <= 0.0
        || !config.rope_theta.is_finite()
        || config.rope_theta <= 0.0
    {
        return invalid("normalization epsilon and RoPE theta must be finite and positive");
    }
    if let Some(experts) = &config.experts
        && (experts.count == 0 || experts.top_k == 0 || experts.top_k > experts.count)
    {
        return invalid("invalid MoE expert count or top_k");
    }
    if manifest.tensors.is_empty() || manifest.tensors.len() > MAX_TENSORS {
        return invalid("tensor count is outside the supported bound");
    }
    if canonical_manifest_bytes(manifest)?.len() > MAX_MANIFEST_BYTES {
        return invalid("manifest exceeds 64 MiB");
    }

    let shards: HashMap<_, _> = manifest
        .shards
        .iter()
        .map(|shard| (shard.id.as_str(), shard))
        .collect();
    if shards.len() != manifest.shards.len() {
        return invalid("duplicate shard ID");
    }
    for shard in &manifest.shards {
        if shard.id != blake3::Hash::from_bytes(shard.hash).to_hex().as_str() {
            return invalid("shard ID does not match its BLAKE3 hash");
        }
    }

    let mut names = HashSet::new();
    let mut ranges: HashMap<&str, Vec<(u64, u64)>> = HashMap::new();
    for tensor in &manifest.tensors {
        if tensor.name.is_empty() || !names.insert(tensor.name.as_str()) {
            return invalid("empty or duplicate tensor name");
        }
        let shard = shards
            .get(tensor.shard.as_str())
            .ok_or_else(|| ModelError::invalid("tensor references a missing shard"))?;
        validate_tensor(tensor)?;
        let end = tensor
            .offset
            .checked_add(tensor.len)
            .ok_or_else(|| ModelError::invalid("tensor range overflow"))?;
        if end > shard.bytes {
            return invalid("tensor range exceeds its shard");
        }
        ranges
            .entry(&tensor.shard)
            .or_default()
            .push((tensor.offset, end));
    }
    for mut shard_ranges in ranges.into_values() {
        shard_ranges.sort_unstable();
        if shard_ranges
            .windows(2)
            .any(|pair| pair[0] != pair[1] && pair[0].1 > pair[1].0)
        {
            return invalid("overlapping tensor ranges");
        }
    }
    if let Some(tokenizer) = &manifest.tokenizer {
        if tokenizer.format != "cet-vocab-v1" {
            return invalid("unsupported tokenizer format");
        }
        if tokenizer.bytes == 0 || tokenizer.bytes > 64 * 1024 {
            return invalid("tokenizer object exceeds 64 KiB");
        }
        if tokenizer.eos_token >= config.vocab_size {
            return invalid("tokenizer EOS token exceeds the model vocabulary");
        }
        let shard = shards
            .get(tokenizer.shard.as_str())
            .ok_or_else(|| ModelError::invalid("tokenizer references a missing shard"))?;
        if tokenizer.bytes != shard.bytes || tokenizer.hash != shard.hash {
            return invalid("tokenizer metadata does not match its content-addressed shard");
        }
    }
    manifest.descriptor()?;
    Ok(())
}

fn validate_tensor(tensor: &TensorSpec) -> Result<()> {
    if tensor.dtype != TensorDtype::F32 {
        return invalid("only F32 engine tensors are accepted");
    }
    if tensor.shape.is_empty() || tensor.shape.len() > 2 || tensor.shape.contains(&0) {
        return invalid("tensor shape must be one- or two-dimensional and nonzero");
    }
    let elements = tensor.shape.iter().try_fold(1_u64, |product, dimension| {
        product.checked_mul(u64::from(*dimension))
    });
    let elements = elements.ok_or_else(|| ModelError::invalid("tensor element count overflow"))?;
    let expected = match tensor.quantization {
        Quantization::F32 => elements.checked_mul(4),
        Quantization::Q8 => quant_blocks(elements)?.checked_mul(36),
        Quantization::Q4 => quant_blocks(elements)?.checked_mul(20),
    };
    if expected != Some(tensor.len) {
        return invalid("tensor length does not match shape and quantization");
    }
    Ok(())
}

fn quant_blocks(elements: u64) -> Result<u64> {
    if !elements.is_multiple_of(32) {
        return invalid("quantized tensors must contain complete 32-element blocks");
    }
    Ok(elements / 32)
}

fn invalid<T>(message: impl Into<String>) -> Result<T> {
    Err(ModelError::invalid(message))
}
