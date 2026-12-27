use crate::{EngineError, Result, StageSpec, TensorView, read_tensor};
use cet_model::{ModelStore, TensorSpec, UnsignedManifest};
use std::collections::{BTreeMap, HashMap};

#[derive(Clone)]
pub struct Weight {
    spec: TensorSpec,
    bytes: Vec<u8>,
}
impl Weight {
    pub fn tensor(&self) -> Result<TensorView<'_>> {
        TensorView::new(&self.spec, &self.bytes)
    }
    pub fn spec(&self) -> &TensorSpec {
        &self.spec
    }
}

pub struct StageWeights {
    tensors: HashMap<String, Weight>,
    loaded_bytes: u64,
}
impl StageWeights {
    pub fn from_tensors(
        tensors: impl IntoIterator<Item = (String, (TensorSpec, Vec<u8>))>,
    ) -> Result<Self> {
        let mut result = HashMap::new();
        let mut loaded_bytes = 0_u64;
        for (name, (mut spec, bytes)) in tensors {
            spec.name = name;
            Weight::validate(&spec, &bytes)?;
            loaded_bytes = loaded_bytes
                .checked_add(spec.len)
                .ok_or_else(|| EngineError::invalid("weight size overflow"))?;
            if result
                .insert(spec.name.clone(), Weight { spec, bytes })
                .is_some()
            {
                return Err(EngineError::invalid("duplicate stage tensor"));
            }
        }
        Ok(Self {
            tensors: result,
            loaded_bytes,
        })
    }

    pub fn load(store: &ModelStore, manifest: &UnsignedManifest, spec: &StageSpec) -> Result<Self> {
        let mut selected = BTreeMap::<&str, Vec<&TensorSpec>>::new();
        for tensor in &manifest.tensors {
            let layer = tensor
                .name
                .strip_prefix("layers.")
                .and_then(|name| name.split('.').next())
                .and_then(|index| index.parse::<u32>().ok());
            let wanted = layer.is_some_and(|index| index >= spec.layer_lo && index < spec.layer_hi)
                || (spec.holds_embed && tensor.name == "token_embedding")
                || (spec.holds_head
                    && (tensor.name == "output_head" || tensor.name == "final_norm"));
            if wanted {
                selected.entry(&tensor.shard).or_default().push(tensor);
            }
        }
        if spec.holds_embed
            && !manifest
                .tensors
                .iter()
                .any(|tensor| tensor.name == "token_embedding")
        {
            return Err(EngineError::invalid("stage requires token_embedding"));
        }
        if spec.holds_head {
            for name in ["output_head", "final_norm"] {
                if !manifest.tensors.iter().any(|tensor| tensor.name == name) {
                    return Err(EngineError::invalid(format!("stage requires {name}")));
                }
            }
        }
        let mut tensors = HashMap::new();
        let mut loaded_bytes = 0_u64;
        for (id, specs) in selected {
            let mut shard = store.open_verified(id)?;
            for spec in specs {
                let bytes = read_tensor(&mut shard, spec)?;
                Weight::validate(spec, &bytes)?;
                loaded_bytes = loaded_bytes
                    .checked_add(spec.len)
                    .ok_or_else(|| EngineError::invalid("stage weight size overflow"))?;
                if tensors
                    .insert(
                        spec.name.clone(),
                        Weight {
                            spec: spec.clone(),
                            bytes,
                        },
                    )
                    .is_some()
                {
                    return Err(EngineError::invalid("duplicate stage tensor"));
                }
            }
        }
        if spec.holds_embed {
            expect_common_shape(
                &tensors,
                "token_embedding",
                &[spec.config.vocab_size, spec.config.hidden_size],
            )?;
        }
        if spec.holds_head {
            expect_common_shape(
                &tensors,
                "output_head",
                &[spec.config.vocab_size, spec.config.hidden_size],
            )?;
            expect_common_shape(&tensors, "final_norm", &[spec.config.hidden_size])?;
        }
        Ok(Self {
            tensors,
            loaded_bytes,
        })
    }
    pub fn get(&self, name: &str) -> Result<&Weight> {
        self.tensors
            .get(name)
            .ok_or_else(|| EngineError::invalid(format!("missing tensor {name}")))
    }
    pub(crate) fn layer(&self, index: u32) -> BTreeMap<String, Weight> {
        let prefix = format!("layers.{index}.");
        self.tensors
            .iter()
            .filter_map(|(name, weight)| {
                if let Some(local) = name.strip_prefix(&prefix) {
                    Some((local.to_owned(), weight.clone()))
                } else if !name.starts_with("layers.") {
                    Some((name.clone(), weight.clone()))
                } else {
                    None
                }
            })
            .collect()
    }
    pub fn contains(&self, name: &str) -> bool {
        self.tensors.contains_key(name)
    }
    pub fn loaded_bytes(&self) -> u64 {
        self.loaded_bytes
    }
}

fn expect_common_shape(
    tensors: &HashMap<String, Weight>,
    name: &str,
    expected: &[u32],
) -> Result<()> {
    let weight = tensors
        .get(name)
        .ok_or_else(|| EngineError::invalid(format!("stage requires {name}")))?;
    if weight.spec.shape != expected {
        return Err(EngineError::invalid(format!("wrong shape for {name}")));
    }
    Ok(())
}

impl Weight {
    fn validate(spec: &TensorSpec, bytes: &[u8]) -> Result<()> {
        let rank_valid = match spec.name.as_str() {
            "token_embedding" | "output_head" => spec.shape.len() == 2,
            name if name.ends_with("_norm") => spec.shape.len() == 1,
            _ => spec.shape.len() == 2,
        };
        if !rank_valid {
            return Err(EngineError::invalid(
                "tensor has the wrong rank for its canonical name",
            ));
        }
        TensorView::new(spec, bytes)?;
        Ok(())
    }
}
