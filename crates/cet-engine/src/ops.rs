use crate::{EngineError, Result};

pub fn rms_norm(input: &[f32], weight: &[f32], epsilon: f32) -> Result<Vec<f32>> {
    if input.is_empty() || input.len() != weight.len() || !epsilon.is_finite() || epsilon <= 0.0 {
        return Err(EngineError::invalid(
            "invalid RMSNorm dimensions or epsilon",
        ));
    }
    let mut sum = 0.0_f32;
    for value in input {
        sum += value * value;
    }
    let scale = 1.0 / (sum / input.len() as f32 + epsilon).sqrt();
    Ok(input
        .iter()
        .zip(weight)
        .map(|(value, weight)| value * scale * weight)
        .collect())
}

pub fn apply_rope(values: &mut [f32], position: u64, theta: f32) -> Result<()> {
    if !values.len().is_multiple_of(2) || !theta.is_finite() || theta <= 0.0 {
        return Err(EngineError::invalid(
            "RoPE requires pairs and a finite positive theta",
        ));
    }
    let dimensions = values.len();
    for pair in 0..dimensions / 2 {
        let frequency = theta.powf(-((2 * pair) as f32) / dimensions as f32);
        let angle = position as f32 * frequency;
        let (sin, cos) = angle.sin_cos();
        let first = values[pair * 2];
        let second = values[pair * 2 + 1];
        values[pair * 2] = first * cos - second * sin;
        values[pair * 2 + 1] = first * sin + second * cos;
    }
    Ok(())
}

pub fn softmax(input: &[f32]) -> Result<Vec<f32>> {
    let mut maximum = f32::NEG_INFINITY;
    for value in input {
        if !value.is_finite() {
            return Err(EngineError::invalid("softmax input must be finite"));
        }
        maximum = maximum.max(*value);
    }
    if input.is_empty() {
        return Err(EngineError::invalid("softmax input is empty"));
    }
    let mut output = Vec::with_capacity(input.len());
    let mut sum = 0.0_f32;
    for value in input {
        let value = (*value - maximum).exp();
        output.push(value);
        sum += value;
    }
    for value in &mut output {
        *value /= sum;
    }
    Ok(output)
}

pub fn silu(value: f32) -> f32 {
    value / (1.0 + (-value).exp())
}
pub fn swiglu(gate: f32, up: f32) -> f32 {
    silu(gate) * up
}

pub fn weighted_sum(values: &[Vec<f32>], weights: &[f32]) -> Result<Vec<f32>> {
    if values.is_empty()
        || values.len() != weights.len()
        || values[0].is_empty()
        || values.iter().any(|value| value.len() != values[0].len())
    {
        return Err(EngineError::invalid("invalid weighted-sum dimensions"));
    }
    let mut output = vec![0.0; values[0].len()];
    for (value, weight) in values.iter().zip(weights) {
        for (output, value) in output.iter_mut().zip(value) {
            *output += value * weight;
        }
    }
    Ok(output)
}

pub fn top_k(logits: &[f32], count: usize) -> Result<Vec<(usize, f32)>> {
    if count == 0 || count > logits.len() || logits.iter().any(|value| !value.is_finite()) {
        return Err(EngineError::invalid("invalid expert top-k selection"));
    }
    let mut selected = Vec::with_capacity(count);
    let mut used = vec![false; logits.len()];
    for _ in 0..count {
        let mut best = None;
        for (index, value) in logits.iter().enumerate() {
            if !used[index] && best.is_none_or(|(_, previous): (usize, f32)| *value > previous) {
                best = Some((index, *value));
            }
        }
        let (index, value) = best.expect("bounded selection");
        used[index] = true;
        selected.push((index, value));
    }
    Ok(selected)
}
