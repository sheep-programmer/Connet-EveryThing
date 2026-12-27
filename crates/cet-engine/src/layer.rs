use crate::{
    EngineError, KvCache, Result, StageWeights, apply_rope, grouped_attention, matvec, rms_norm,
    softmax, swiglu, top_k, weighted_sum,
};
use cet_model::ModelConfig;
use std::collections::BTreeMap;

pub struct DecoderLayer {
    config: ModelConfig,
    layer: u32,
    weights: BTreeMap<String, crate::Weight>,
}
impl DecoderLayer {
    pub fn new(config: &ModelConfig, layer: u32, weights: &StageWeights) -> Result<Self> {
        if config.hidden_size == 0
            || config.attention_heads == 0
            || config.kv_heads == 0
            || config.head_dim == 0
            || !config.attention_heads.is_multiple_of(config.kv_heads)
            || config.attention_heads.checked_mul(config.head_dim) != Some(config.hidden_size)
        {
            return Err(EngineError::invalid("invalid decoder attention geometry"));
        }
        if config.experts.as_ref().is_some_and(|experts| {
            experts.count == 0 || experts.top_k == 0 || experts.top_k > experts.count
        }) {
            return Err(EngineError::invalid("invalid MoE configuration"));
        }
        let weights = weights.layer(layer);
        let hidden = config.hidden_size as usize;
        let kv = config.kv_heads as usize * config.head_dim as usize;
        let intermediate = config.intermediate_size as usize;
        for (name, rows, columns) in [
            ("q_proj", hidden, hidden),
            ("k_proj", kv, hidden),
            ("v_proj", kv, hidden),
            ("o_proj", hidden, hidden),
            ("ffn_norm", hidden, 1),
            ("attn_norm", hidden, 1),
        ] {
            expect_shape(&weights, name, rows, columns)?;
        }
        if let Some(experts) = &config.experts {
            expect_shape(&weights, "router", experts.count as usize, hidden)?;
            for index in 0..experts.count {
                for (suffix, rows, columns) in [
                    ("gate_proj", intermediate, hidden),
                    ("up_proj", intermediate, hidden),
                    ("down_proj", hidden, intermediate),
                ] {
                    expect_shape(
                        &weights,
                        &format!("experts.{index}.{suffix}"),
                        rows,
                        columns,
                    )?;
                }
            }
        } else {
            for (name, rows, columns) in [
                ("gate_proj", intermediate, hidden),
                ("up_proj", intermediate, hidden),
                ("down_proj", hidden, intermediate),
            ] {
                expect_shape(&weights, name, rows, columns)?;
            }
        }
        Ok(Self {
            config: config.clone(),
            layer,
            weights,
        })
    }

    pub fn forward(
        &self,
        input: &[f32],
        sequence: u64,
        position: u64,
        cache: &mut KvCache,
    ) -> Result<Vec<f32>> {
        self.forward_at(input, sequence, position, self.layer, cache)
    }
    pub(crate) fn forward_at(
        &self,
        input: &[f32],
        sequence: u64,
        position: u64,
        cache_layer: u32,
        cache: &mut KvCache,
    ) -> Result<Vec<f32>> {
        if input.len() != self.config.hidden_size as usize {
            return Err(EngineError::invalid(
                "decoder input has the wrong hidden size",
            ));
        }
        if position >= u64::from(self.config.max_context) {
            return Err(EngineError::invalid("decoder position exceeds context"));
        }
        let normalized = rms_norm(input, &self.vector("attn_norm")?, self.config.rms_norm_eps)?;
        let mut query = self.project("q_proj", &normalized)?;
        let mut keys = self.project("k_proj", &normalized)?;
        let values = self.project("v_proj", &normalized)?;
        let head_dim = self.config.head_dim as usize;
        for head in 0..self.config.attention_heads as usize {
            apply_rope(
                &mut query[head * head_dim..(head + 1) * head_dim],
                position,
                self.config.rope_theta,
            )?;
        }
        for head in 0..self.config.kv_heads as usize {
            apply_rope(
                &mut keys[head * head_dim..(head + 1) * head_dim],
                position,
                self.config.rope_theta,
            )?;
        }
        cache.append(cache_layer, sequence, position, &keys, &values)?;
        let attention = grouped_attention(
            &query,
            cache.keys(cache_layer, sequence)?,
            cache.values(cache_layer, sequence)?,
            self.config.attention_heads,
            self.config.kv_heads,
        )?;
        let projected = self.project("o_proj", &attention)?;
        let residual: Vec<f32> = input
            .iter()
            .zip(projected)
            .map(|(left, right)| left + right)
            .collect();
        let normalized = rms_norm(
            &residual,
            &self.vector("ffn_norm")?,
            self.config.rms_norm_eps,
        )?;
        let ffn = if let Some(experts) = &self.config.experts {
            let router = self.project("router", &normalized)?;
            let selected = top_k(&router, experts.top_k as usize)?;
            let probabilities =
                softmax(&selected.iter().map(|(_, value)| *value).collect::<Vec<_>>())?;
            let outputs = selected
                .iter()
                .map(|(index, _)| self.ffn(&format!("experts.{index}."), &normalized))
                .collect::<Result<Vec<_>>>()?;
            weighted_sum(&outputs, &probabilities)?
        } else {
            self.ffn("", &normalized)?
        };
        Ok(residual
            .iter()
            .zip(ffn)
            .map(|(left, right)| left + right)
            .collect())
    }

    fn ffn(&self, prefix: &str, input: &[f32]) -> Result<Vec<f32>> {
        let gate = self.project(&format!("{prefix}gate_proj"), input)?;
        let up = self.project(&format!("{prefix}up_proj"), input)?;
        let hidden: Vec<f32> = gate
            .iter()
            .zip(up)
            .map(|(gate, up)| swiglu(*gate, up))
            .collect();
        self.project(&format!("{prefix}down_proj"), &hidden)
    }
    fn project(&self, name: &str, input: &[f32]) -> Result<Vec<f32>> {
        matvec(
            &self
                .weights
                .get(name)
                .ok_or_else(|| EngineError::invalid(format!("missing layer tensor {name}")))?
                .tensor()?,
            input,
        )
    }
    fn vector(&self, name: &str) -> Result<Vec<f32>> {
        self.weights
            .get(name)
            .ok_or_else(|| EngineError::invalid(format!("missing layer tensor {name}")))?
            .tensor()?
            .decode_row(0)
    }
}

fn expect_shape(
    weights: &BTreeMap<String, crate::Weight>,
    name: &str,
    rows: usize,
    columns: usize,
) -> Result<()> {
    let weight = weights
        .get(name)
        .ok_or_else(|| EngineError::invalid(format!("missing layer tensor {name}")))?;
    let expected = if columns == 1 && name.ends_with("norm") {
        vec![rows as u32]
    } else {
        vec![rows as u32, columns as u32]
    };
    if weight.spec().shape != expected {
        return Err(EngineError::invalid(format!(
            "wrong shape for layer tensor {name}"
        )));
    }
    Ok(())
}
