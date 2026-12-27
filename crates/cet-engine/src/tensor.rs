use crate::{EngineError, Result};
use cet_model::{Quantization, StoredShard, TensorDtype, TensorSpec};
use std::io::{Read, Seek, SeekFrom};

pub enum TensorView<'a> {
    F32 { shape: &'a [u32], bytes: &'a [u8] },
    Q8 { shape: &'a [u32], bytes: &'a [u8] },
    Q4 { shape: &'a [u32], bytes: &'a [u8] },
}

impl<'a> TensorView<'a> {
    pub fn new(spec: &'a TensorSpec, bytes: &'a [u8]) -> Result<Self> {
        if spec.dtype != TensorDtype::F32
            || spec.shape.is_empty()
            || spec.shape.len() > 2
            || spec.shape.contains(&0)
        {
            return Err(EngineError::invalid("invalid engine tensor shape or dtype"));
        }
        let elements = element_count(&spec.shape)?;
        if bytes.len() as u64 != spec.len {
            return Err(EngineError::invalid(
                "tensor byte slice is truncated or oversized",
            ));
        }
        let expected = match spec.quantization {
            Quantization::F32 => elements.checked_mul(4),
            Quantization::Q8 | Quantization::Q4 if !elements.is_multiple_of(32) => {
                return Err(EngineError::invalid(
                    "quantized tensors must contain complete 32-element blocks",
                ));
            }
            Quantization::Q8 | Quantization::Q4 => {
                (elements / 32).checked_mul(if spec.quantization == Quantization::Q8 {
                    36
                } else {
                    20
                })
            }
        };
        if expected != Some(spec.len) {
            return Err(EngineError::invalid(
                "tensor length does not match its quantization",
            ));
        }
        let view = match spec.quantization {
            Quantization::F32 => Self::F32 {
                shape: &spec.shape,
                bytes,
            },
            Quantization::Q8 => Self::Q8 {
                shape: &spec.shape,
                bytes,
            },
            Quantization::Q4 => Self::Q4 {
                shape: &spec.shape,
                bytes,
            },
        };
        if spec.quantization != Quantization::F32 {
            for block in 0..elements / 32 {
                let scale = f32_at(bytes, block as usize * view.block_bytes())?;
                if !scale.is_finite() {
                    return Err(EngineError::invalid(
                        "quantized tensor scale must be finite",
                    ));
                }
            }
        }
        Ok(view)
    }

    pub fn shape(&self) -> &[u32] {
        match self {
            Self::F32 { shape, .. } | Self::Q8 { shape, .. } | Self::Q4 { shape, .. } => shape,
        }
    }
    fn bytes(&self) -> &[u8] {
        match self {
            Self::F32 { bytes, .. } | Self::Q8 { bytes, .. } | Self::Q4 { bytes, .. } => bytes,
        }
    }
    fn quantization(&self) -> Quantization {
        match self {
            Self::F32 { .. } => Quantization::F32,
            Self::Q8 { .. } => Quantization::Q8,
            Self::Q4 { .. } => Quantization::Q4,
        }
    }
    fn block_bytes(&self) -> usize {
        match self.quantization() {
            Quantization::F32 => 128,
            Quantization::Q8 => 36,
            Quantization::Q4 => 20,
        }
    }

    pub fn decode_row(&self, row: usize) -> Result<Vec<f32>> {
        let columns = self.shape().last().copied().expect("validated shape") as usize;
        let rows = if self.shape().len() == 1 {
            1
        } else {
            self.shape()[0] as usize
        };
        if row >= rows {
            return Err(EngineError::invalid("tensor row is out of bounds"));
        }
        let first = row
            .checked_mul(columns)
            .ok_or_else(|| EngineError::invalid("row offset overflow"))?;
        let end = first
            .checked_add(columns)
            .ok_or_else(|| EngineError::invalid("row offset overflow"))?;
        let mut output = Vec::with_capacity(columns);
        match self.quantization() {
            Quantization::F32 => {
                let start = first
                    .checked_mul(4)
                    .ok_or_else(|| EngineError::invalid("row offset overflow"))?;
                let len = columns
                    .checked_mul(4)
                    .ok_or_else(|| EngineError::invalid("row size overflow"))?;
                let byte_end = start
                    .checked_add(len)
                    .ok_or_else(|| EngineError::invalid("row offset overflow"))?;
                let bytes = self
                    .bytes()
                    .get(start..byte_end)
                    .ok_or_else(|| EngineError::invalid("tensor row is truncated"))?;
                for index in 0..columns {
                    output.push(f32_at(bytes, index * 4)?);
                }
            }
            Quantization::Q8 | Quantization::Q4 => {
                for index in first..end {
                    let block = index / 32;
                    let within = index % 32;
                    let base = block * self.block_bytes();
                    let scale = f32_at(self.bytes(), base)?;
                    let value = if self.quantization() == Quantization::Q8 {
                        self.bytes()[base + 4 + within] as i8
                    } else {
                        let packed = self.bytes()[base + 4 + within / 2];
                        let nibble = if within.is_multiple_of(2) {
                            packed & 15
                        } else {
                            packed >> 4
                        };
                        nibble as i8 - 8
                    };
                    output.push(scale * value as f32);
                }
            }
        }
        Ok(output)
    }
}

pub fn matvec(weights: &TensorView<'_>, input: &[f32]) -> Result<Vec<f32>> {
    if input.len() != weights.shape().last().copied().expect("validated shape") as usize {
        return Err(EngineError::invalid(
            "matvec input length does not match tensor columns",
        ));
    }
    let rows = if weights.shape().len() == 1 {
        1
    } else {
        weights.shape()[0] as usize
    };
    let mut output = Vec::with_capacity(rows);
    for row in 0..rows {
        let decoded = weights.decode_row(row)?;
        let mut sum = 0.0_f32;
        for (weight, value) in decoded.iter().zip(input) {
            sum += weight * value;
        }
        output.push(sum);
    }
    Ok(output)
}

pub fn read_tensor(shard: &mut StoredShard, spec: &TensorSpec) -> Result<Vec<u8>> {
    if spec.shard != shard.spec().id {
        return Err(EngineError::invalid("tensor and shard IDs do not match"));
    }
    let end = spec
        .offset
        .checked_add(spec.len)
        .ok_or_else(|| EngineError::invalid("tensor read offset overflow"))?;
    if end > shard.spec().bytes {
        return Err(EngineError::invalid(
            "tensor read exceeds its verified shard",
        ));
    }
    let len = usize::try_from(spec.len)
        .map_err(|_| EngineError::invalid("tensor is too large for this platform"))?;
    shard
        .seek(SeekFrom::Start(spec.offset))
        .map_err(|error| EngineError::invalid(error.to_string()))?;
    let mut bytes = Vec::with_capacity(len);
    shard
        .take(spec.len)
        .read_to_end(&mut bytes)
        .map_err(|error| EngineError::invalid(error.to_string()))?;
    if bytes.len() != len {
        return Err(EngineError::invalid("tensor read is truncated"));
    }
    Ok(bytes)
}

fn element_count(shape: &[u32]) -> Result<u64> {
    shape
        .iter()
        .try_fold(1_u64, |total, dimension| {
            total.checked_mul(u64::from(*dimension))
        })
        .ok_or_else(|| EngineError::invalid("tensor element count overflow"))
}
fn f32_at(bytes: &[u8], offset: usize) -> Result<f32> {
    let raw = bytes
        .get(
            offset
                ..offset
                    .checked_add(4)
                    .ok_or_else(|| EngineError::invalid("F32 offset overflow"))?,
        )
        .ok_or_else(|| EngineError::invalid("truncated F32 value"))?;
    Ok(f32::from_le_bytes(raw.try_into().expect("four bytes")))
}
