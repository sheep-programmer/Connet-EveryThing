use crate::{EngineError, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SamplerParams {
    Greedy,
    Temperature { millicelsius: u32, seed: u64 },
}

pub fn sample(
    logits: &[f32],
    params: SamplerParams,
    run: [u8; 16],
    sequence: u64,
    step: u32,
) -> Result<u32> {
    if logits.is_empty() || logits.iter().any(|value| !value.is_finite()) {
        return Err(EngineError::invalid("logits must be finite and nonempty"));
    }
    match params {
        SamplerParams::Greedy => u32::try_from(crate::argmax(logits)?)
            .map_err(|_| EngineError::invalid("vocabulary index exceeds u32")),
        SamplerParams::Temperature { millicelsius, seed } => {
            if millicelsius == 0 {
                return Err(EngineError::invalid(
                    "temperature must be greater than zero",
                ));
            }
            let temperature = f64::from(millicelsius) / 1000.0;
            let maximum = logits
                .iter()
                .map(|value| f64::from(*value))
                .fold(f64::NEG_INFINITY, f64::max);
            let weights = logits
                .iter()
                .map(|value| ((f64::from(*value) - maximum) / temperature).exp())
                .collect::<Vec<_>>();
            let total = weights.iter().sum::<f64>();
            if !total.is_finite() || total <= 0.0 {
                return Err(EngineError::invalid("sampling weights are invalid"));
            }
            let mut input = Vec::with_capacity(16 + 8 + 4 + 8 + 4 + 24);
            input.extend_from_slice(b"cet-sample-v1\0");
            input.extend_from_slice(&run);
            input.extend_from_slice(&sequence.to_le_bytes());
            input.extend_from_slice(&step.to_le_bytes());
            input.extend_from_slice(&seed.to_le_bytes());
            input.extend_from_slice(&0_u32.to_le_bytes());
            let digest = blake3::hash(&input);
            let random =
                u64::from_le_bytes(digest.as_bytes()[..8].try_into().expect("eight bytes"));
            let unit = (random >> 11) as f64 / ((1_u64 << 53) as f64);
            let target = unit * total;
            let mut cumulative = 0.0;
            for (index, weight) in weights.iter().enumerate() {
                cumulative += *weight;
                if target < cumulative {
                    return u32::try_from(index)
                        .map_err(|_| EngineError::invalid("vocabulary index exceeds u32"));
                }
            }
            u32::try_from(weights.len() - 1)
                .map_err(|_| EngineError::invalid("vocabulary index exceeds u32"))
        }
    }
}
