use crate::{
    Activations, Batch, DecoderLayer, EngineError, ReferenceEngine, Result, SequenceActivations,
    StageHandle, matvec, rms_norm,
};
use std::collections::HashSet;

impl ReferenceEngine {
    pub(crate) fn forward_reference(
        &self,
        handle: &mut StageHandle,
        batch: Batch,
    ) -> Result<Activations> {
        let before = handle.local_stage()?.kv.clone();
        match self.forward_reference_inner(handle, batch) {
            Ok(output) => Ok(output),
            Err(error) => {
                handle.local_stage_mut()?.kv = before;
                Err(error)
            }
        }
    }

    fn forward_reference_inner(
        &self,
        handle: &mut StageHandle,
        batch: Batch,
    ) -> Result<Activations> {
        validate_batch(handle, &batch)?;
        // 先取一份 spec 副本，把句柄的可变借用留给 KV。
        let spec = handle.spec.clone();
        let stage = handle.local_stage_mut()?;
        let layers = (spec.layer_lo..spec.layer_hi)
            .map(|layer| DecoderLayer::new(&spec.config, layer, &stage.weights))
            .collect::<Result<Vec<_>>>()?;
        let embedding = if spec.holds_embed {
            Some(stage.weights.get("token_embedding")?.tensor()?)
        } else {
            None
        };
        let final_norm = if spec.holds_head {
            Some(stage.weights.get("final_norm")?.tensor()?.decode_row(0)?)
        } else {
            None
        };
        let output_head = if spec.holds_head {
            Some(stage.weights.get("output_head")?.tensor()?)
        } else {
            None
        };
        let mut sequences = Vec::with_capacity(batch.sequences.len());
        for sequence in batch.sequences {
            let mut hidden = if let Some(embedding) = &embedding {
                sequence
                    .tokens
                    .as_ref()
                    .expect("validated")
                    .iter()
                    .map(|token| embedding.decode_row(*token as usize))
                    .collect::<Result<Vec<_>>>()?
            } else {
                sequence
                    .activations
                    .as_ref()
                    .expect("validated")
                    .chunks_exact(spec.config.hidden_size as usize)
                    .map(|chunk| chunk.to_vec())
                    .collect()
            };
            for (index, position) in
                (sequence.start_position..sequence.start_position + hidden.len() as u64).enumerate()
            {
                for (local_layer, layer) in layers.iter().enumerate() {
                    hidden[index] = layer.forward_at(
                        &hidden[index],
                        sequence.id,
                        position,
                        local_layer as u32,
                        &mut stage.kv,
                    )?;
                }
            }
            let mut values = Vec::new();
            for value in hidden {
                if let (Some(norm), Some(head)) = (&final_norm, &output_head) {
                    let normalized = rms_norm(&value, norm, spec.config.rms_norm_eps)?;
                    values.extend(matvec(head, &normalized)?);
                } else {
                    values.extend(value);
                }
            }
            sequences.push(SequenceActivations {
                id: sequence.id,
                start_position: sequence.start_position,
                values,
            });
        }
        Ok(Activations { sequences })
    }
}

fn validate_batch(handle: &StageHandle, batch: &Batch) -> Result<()> {
    if batch.sequences.is_empty() || batch.sequences.len() > crate::MAX_BATCH_SEQUENCES {
        return Err(EngineError::invalid(
            "batch sequence count is outside the supported bound",
        ));
    }
    let hidden = handle.spec.config.hidden_size as usize;
    let mut total = 0_usize;
    let mut ids = HashSet::new();
    for sequence in &batch.sequences {
        if !ids.insert(sequence.id) {
            return Err(EngineError::invalid("duplicate sequence ID in batch"));
        }
        let count = match (&sequence.tokens, &sequence.activations) {
            (Some(tokens), None) if handle.spec.holds_embed => {
                if tokens
                    .iter()
                    .any(|token| *token >= handle.spec.config.vocab_size)
                {
                    return Err(EngineError::invalid("token ID exceeds vocabulary"));
                }
                tokens.len()
            }
            (None, Some(activations)) if !handle.spec.holds_embed => {
                if activations.len() % hidden != 0 {
                    return Err(EngineError::invalid(
                        "activation length is not a whole hidden-state sequence",
                    ));
                }
                activations.len() / hidden
            }
            _ => {
                return Err(EngineError::invalid(
                    "stage requires exactly its declared token or activation input",
                ));
            }
        };
        if count == 0
            || sequence
                .start_position
                .checked_add(count as u64)
                .is_none_or(|end| end > u64::from(handle.spec.max_context))
        {
            return Err(EngineError::invalid(
                "empty input or sequence exceeds stage context",
            ));
        }
        total = total
            .checked_add(count)
            .ok_or_else(|| EngineError::invalid("batch token count overflow"))?;
    }
    if total > crate::MAX_BATCH_TOKENS {
        return Err(EngineError::invalid("batch exceeds 4096 tokens"));
    }
    Ok(())
}

pub fn argmax(logits: &[f32]) -> Result<usize> {
    if logits.is_empty() || logits.iter().any(|value| !value.is_finite()) {
        return Err(EngineError::invalid(
            "argmax requires finite nonempty logits",
        ));
    }
    let mut best = 0;
    for index in 1..logits.len() {
        if logits[index] > logits[best] {
            best = index;
        }
    }
    Ok(best)
}
