use cet_plan::ModelDescriptor;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, fmt};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelError {
    Invalid(String),
    CachePressure(String),
}

impl ModelError {
    pub fn invalid(message: impl Into<String>) -> Self {
        Self::Invalid(message.into())
    }
}

impl fmt::Display for ModelError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Invalid(message) | Self::CachePressure(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for ModelError {}

pub type Result<T> = std::result::Result<T, ModelError>;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExpertConfig {
    pub count: u32,
    pub top_k: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelConfig {
    pub architecture: String,
    pub hidden_size: u32,
    pub intermediate_size: u32,
    pub layers: u32,
    pub attention_heads: u32,
    pub kv_heads: u32,
    pub head_dim: u32,
    pub vocab_size: u32,
    pub max_context: u32,
    pub rms_norm_eps: f32,
    pub rope_theta: f32,
    pub experts: Option<ExpertConfig>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TensorDtype {
    F32,
    F16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Quantization {
    F32,
    Q8,
    Q4,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TensorSpec {
    pub name: String,
    pub shard: String,
    pub offset: u64,
    pub len: u64,
    pub shape: Vec<u32>,
    pub dtype: TensorDtype,
    pub quantization: Quantization,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ShardSpec {
    pub id: String,
    pub bytes: u64,
    pub hash: [u8; 32],
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TokenizerSpec {
    pub format: String,
    pub shard: String,
    pub bytes: u64,
    pub hash: [u8; 32],
    pub eos_token: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StageSelection {
    pub layer_lo: u32,
    pub layer_hi: u32,
    pub holds_embed: bool,
    pub holds_head: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UnsignedManifest {
    pub name: String,
    pub config: ModelConfig,
    pub shards: Vec<ShardSpec>,
    pub tensors: Vec<TensorSpec>,
    #[serde(default)]
    pub tokenizer: Option<TokenizerSpec>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedManifest {
    pub manifest: UnsignedManifest,
    pub signer: [u8; 32],
    #[serde(with = "signature_bytes")]
    pub signature: [u8; 64],
}

impl SignedManifest {
    pub fn validate_structure(&self) -> Result<()> {
        if self.signature.iter().all(|byte| *byte == 0) {
            return Err(ModelError::invalid("manifest signature is missing"));
        }
        Ok(())
    }
}

impl UnsignedManifest {
    pub fn stage_shards(&self, selection: &StageSelection) -> Result<Vec<ShardSpec>> {
        if selection.layer_lo >= selection.layer_hi || selection.layer_hi > self.config.layers {
            return Err(ModelError::invalid("invalid stage layer range"));
        }
        if selection.holds_embed
            && !self
                .tensors
                .iter()
                .any(|tensor| tensor.name == "token_embedding")
        {
            return Err(ModelError::invalid("stage requires token_embedding"));
        }
        if selection.holds_head {
            for name in ["output_head", "final_norm"] {
                if !self.tensors.iter().any(|tensor| tensor.name == name) {
                    return Err(ModelError::invalid(format!("stage requires {name}")));
                }
            }
        }
        let selected = self
            .tensors
            .iter()
            .filter(|tensor| {
                layer_index(&tensor.name, self.config.layers).is_some_and(|index| {
                    let index = index as u32;
                    index >= selection.layer_lo && index < selection.layer_hi
                }) || (selection.holds_embed && tensor.name == "token_embedding")
                    || (selection.holds_head
                        && (tensor.name == "output_head" || tensor.name == "final_norm"))
            })
            .map(|tensor| tensor.shard.as_str())
            .collect::<BTreeSet<_>>();
        Ok(self
            .shards
            .iter()
            .filter(|shard| selected.contains(shard.id.as_str()))
            .cloned()
            .collect())
    }

    pub fn descriptor(&self) -> Result<ModelDescriptor> {
        let mut layer_bytes = vec![0_u64; self.config.layers as usize];
        let mut embed_bytes = None;
        let mut head_bytes = None;
        let mut has_final_norm = false;
        for tensor in &self.tensors {
            if tensor.name == "token_embedding" {
                embed_bytes = Some(tensor.len);
            } else if tensor.name == "output_head" || tensor.name == "final_norm" {
                has_final_norm |= tensor.name == "final_norm";
                head_bytes = Some(
                    head_bytes
                        .unwrap_or(0_u64)
                        .checked_add(tensor.len)
                        .ok_or_else(|| ModelError::invalid("head byte count overflow"))?,
                );
            } else if let Some(index) = layer_index(&tensor.name, self.config.layers) {
                layer_bytes[index] = layer_bytes[index]
                    .checked_add(tensor.len)
                    .ok_or_else(|| ModelError::invalid("layer byte count overflow"))?;
            }
        }
        if layer_bytes.contains(&0) {
            return Err(ModelError::invalid("every layer must contain weights"));
        }
        if !has_final_norm {
            return Err(ModelError::invalid("missing final_norm"));
        }
        let kv_bytes_per_token = u64::from(self.config.layers)
            .checked_mul(2)
            .and_then(|value| value.checked_mul(u64::from(self.config.kv_heads)))
            .and_then(|value| value.checked_mul(u64::from(self.config.head_dim)))
            .and_then(|value| value.checked_mul(4))
            .ok_or_else(|| ModelError::invalid("KV byte count overflow"))?;
        Ok(ModelDescriptor {
            name: self.name.clone(),
            layers: self.config.layers,
            layer_bytes,
            embed_bytes: embed_bytes
                .ok_or_else(|| ModelError::invalid("missing token_embedding"))?,
            head_bytes: head_bytes.ok_or_else(|| ModelError::invalid("missing output_head"))?,
            kv_bytes_per_token,
            activation_bytes_per_token: u64::from(self.config.hidden_size) * 4,
            max_context: self.config.max_context,
        })
    }
}

fn layer_index(name: &str, layers: u32) -> Option<usize> {
    let suffix = name.strip_prefix("layers.")?;
    let index = suffix.split('.').next()?.parse::<u32>().ok()?;
    (index < layers).then_some(index as usize)
}

mod signature_bytes {
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S>(bytes: &[u8; 64], serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_bytes(bytes)
    }

    pub fn deserialize<'de, D>(deserializer: D) -> Result<[u8; 64], D::Error>
    where
        D: Deserializer<'de>,
    {
        let bytes = Vec::<u8>::deserialize(deserializer)?;
        bytes
            .try_into()
            .map_err(|_| serde::de::Error::custom("signature must be exactly 64 bytes"))
    }
}
