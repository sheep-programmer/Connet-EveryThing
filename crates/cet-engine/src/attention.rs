use crate::{EngineError, Result, softmax};

pub fn grouped_attention(
    query: &[f32],
    keys: &[Vec<f32>],
    values: &[Vec<f32>],
    attention_heads: u32,
    kv_heads: u32,
) -> Result<Vec<f32>> {
    if attention_heads == 0
        || kv_heads == 0
        || !attention_heads.is_multiple_of(kv_heads)
        || !query.len().is_multiple_of(attention_heads as usize)
        || keys.is_empty()
        || keys.len() != values.len()
    {
        return Err(EngineError::invalid("invalid grouped-attention dimensions"));
    }
    let head_dim = query.len() / attention_heads as usize;
    if head_dim == 0
        || keys
            .iter()
            .chain(values)
            .any(|tensor| tensor.len() != kv_heads as usize * head_dim)
    {
        return Err(EngineError::invalid(
            "invalid grouped-attention KV dimensions",
        ));
    }
    let group_size = attention_heads as usize / kv_heads as usize;
    let mut output = Vec::with_capacity(query.len());
    for head in 0..attention_heads as usize {
        let kv_head = head / group_size;
        let mut scores = Vec::with_capacity(keys.len());
        for key in keys {
            let mut score = 0.0_f32;
            for dimension in 0..head_dim {
                score += query[head * head_dim + dimension] * key[kv_head * head_dim + dimension];
            }
            scores.push(score / (head_dim as f32).sqrt());
        }
        let probabilities = softmax(&scores)?;
        for dimension in 0..head_dim {
            let mut value = 0.0_f32;
            for (probability, values) in probabilities.iter().zip(values) {
                value += probability * values[kv_head * head_dim + dimension];
            }
            output.push(value);
        }
    }
    Ok(output)
}
