use crate::{EngineError, Result};
use std::collections::HashMap;

const MAGIC: &[u8; 8] = b"CETKV1\0\0";
/// One layer of one sequence, exported on its own. Lets a spill move a cache a layer at a time,
/// so no single transfer holds the whole cache.
const LAYER_MAGIC: &[u8; 8] = b"CETKVL1\0";

#[derive(Clone, Default)]
struct LayerKv {
    keys: Vec<Vec<f32>>,
    values: Vec<Vec<f32>>,
}
#[derive(Clone)]
struct SequenceKv {
    layers: Vec<LayerKv>,
}

#[derive(Clone)]
pub struct KvCache {
    layers: usize,
    kv_heads: u32,
    head_dim: usize,
    max_context: u64,
    sequences: HashMap<u64, SequenceKv>,
}
impl KvCache {
    pub fn new(
        layers: u32,
        attention_heads: u32,
        kv_heads: u32,
        head_dim: u32,
        max_context: u32,
    ) -> Result<Self> {
        if layers == 0
            || attention_heads == 0
            || kv_heads == 0
            || head_dim == 0
            || max_context == 0
            || !attention_heads.is_multiple_of(kv_heads)
        {
            return Err(EngineError::invalid("invalid KV cache configuration"));
        }
        Ok(Self {
            layers: layers as usize,
            kv_heads,
            head_dim: head_dim as usize,
            max_context: u64::from(max_context),
            sequences: HashMap::new(),
        })
    }
    pub fn append(
        &mut self,
        layer: u32,
        sequence: u64,
        position: u64,
        keys: &[f32],
        values: &[f32],
    ) -> Result<()> {
        if layer as usize >= self.layers
            || position >= self.max_context
            || keys.len() != self.kv_heads as usize * self.head_dim
            || values.len() != keys.len()
        {
            return Err(EngineError::invalid(
                "KV append exceeds dimensions or context",
            ));
        }
        let expected = self.position(layer, sequence);
        if expected != position {
            return Err(EngineError::invalid(format!(
                "KV positions must be contiguous and append-only: sequence={sequence} layer={layer} expected={expected} actual={position}"
            )));
        }
        let sequence = self
            .sequences
            .entry(sequence)
            .or_insert_with(|| SequenceKv {
                layers: vec![LayerKv::default(); self.layers],
            });
        let layer = &mut sequence.layers[layer as usize];
        layer.keys.push(keys.to_vec());
        layer.values.push(values.to_vec());
        Ok(())
    }
    pub fn keys(&self, layer: u32, sequence: u64) -> Result<&[Vec<f32>]> {
        self.layer(layer, sequence)
            .map(|layer| layer.keys.as_slice())
    }
    pub fn values(&self, layer: u32, sequence: u64) -> Result<&[Vec<f32>]> {
        self.layer(layer, sequence)
            .map(|layer| layer.values.as_slice())
    }
    /// Number of layers this cache holds (the layers of one pipeline stage).
    pub fn layer_count(&self) -> usize {
        self.layers
    }

    pub fn position(&self, layer: u32, sequence: u64) -> u64 {
        self.sequences
            .get(&sequence)
            .and_then(|sequence| sequence.layers.get(layer as usize))
            .map_or(0, |layer| layer.keys.len() as u64)
    }
    pub fn release(&mut self, sequence: u64) {
        self.sequences.remove(&sequence);
    }

    pub fn export(&self, sequence: u64) -> Result<Vec<u8>> {
        let capacity = self.exported_len(sequence)? as usize;
        let sequence = self
            .sequences
            .get(&sequence)
            .ok_or_else(|| EngineError::invalid("sequence KV cache is absent"))?;
        let mut bytes = Vec::with_capacity(capacity);
        bytes.extend_from_slice(MAGIC);
        for layer in &sequence.layers {
            let positions = u32::try_from(layer.keys.len())
                .map_err(|_| EngineError::invalid("KV position count overflow"))?;
            bytes.extend(positions.to_le_bytes());
            for (keys, values) in layer.keys.iter().zip(&layer.values) {
                for value in keys.iter().chain(values) {
                    bytes.extend(value.to_le_bytes());
                }
            }
        }
        bytes.extend(blake3::hash(&bytes).as_bytes());
        Ok(bytes)
    }

    /// Values per position for keys or values (`kv_heads * head_dim`).
    fn width(&self) -> usize {
        self.kv_heads as usize * self.head_dim
    }

    /// The length `export(sequence)` would return, computed without building the export.
    pub fn exported_len(&self, sequence: u64) -> Result<u64> {
        let sequence = self
            .sequences
            .get(&sequence)
            .ok_or_else(|| EngineError::invalid("sequence KV cache is absent"))?;
        // Header, then per layer a 4-byte position count and 8 bytes per stored value
        // (keys and values, 4 bytes each), then the checksum.
        let width = self.width() as u64;
        let layers: u64 = sequence
            .layers
            .iter()
            .map(|layer| 4 + layer.keys.len() as u64 * width * 8)
            .sum();
        Ok(MAGIC.len() as u64 + layers + 32)
    }

    /// One layer of one sequence as a standalone checksummed blob.
    pub fn export_layer(&self, sequence: u64, layer: u32) -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        self.export_layer_into(sequence, layer, &mut bytes)?;
        Ok(bytes)
    }

    /// Like [`KvCache::export_layer`], writing into `out` (cleared first). Reusing one buffer for
    /// every layer keeps a spill from allocating a fresh large buffer per layer.
    pub fn export_layer_into(&self, sequence: u64, layer: u32, out: &mut Vec<u8>) -> Result<()> {
        let layer_kv = self
            .sequences
            .get(&sequence)
            .and_then(|sequence| sequence.layers.get(layer as usize))
            .ok_or_else(|| EngineError::invalid("sequence or layer KV cache is absent"))?;
        let positions = u32::try_from(layer_kv.keys.len())
            .map_err(|_| EngineError::invalid("KV position count overflow"))?;
        out.clear();
        out.reserve_exact(LAYER_MAGIC.len() + 4 + layer_kv.keys.len() * self.width() * 8 + 32);
        out.extend_from_slice(LAYER_MAGIC);
        out.extend(positions.to_le_bytes());
        for (keys, values) in layer_kv.keys.iter().zip(&layer_kv.values) {
            for value in keys.iter().chain(values) {
                out.extend(value.to_le_bytes());
            }
        }
        let digest = blake3::hash(out);
        out.extend(digest.as_bytes());
        Ok(())
    }

    /// Replace one layer of `sequence` with a blob from [`KvCache::export_layer`]. Other layers
    /// are left alone; the sequence is created if it does not exist yet.
    pub fn import_layer(&mut self, sequence: u64, layer: u32, bytes: &[u8]) -> Result<()> {
        if layer as usize >= self.layers {
            return Err(EngineError::invalid("KV layer is outside the stage"));
        }
        if bytes.len() < 40
            || &bytes[..8] != LAYER_MAGIC
            || blake3::hash(&bytes[..bytes.len() - 32]).as_bytes() != &bytes[bytes.len() - 32..]
        {
            return Err(EngineError::invalid("invalid KV layer header or checksum"));
        }
        let width = self.width();
        let body = &bytes[..bytes.len() - 32];
        let mut cursor = 8_usize;
        let count = read_u32(body, &mut cursor)? as usize;
        if count as u64 > self.max_context {
            return Err(EngineError::invalid("KV layer exceeds the stage context"));
        }
        if body.len() - cursor != count * width * 2 * 4 {
            return Err(EngineError::invalid("KV layer has the wrong length"));
        }
        let mut layer_kv = LayerKv::default();
        for _ in 0..count {
            let mut keys = Vec::with_capacity(width);
            for _ in 0..width {
                keys.push(read_f32(body, &mut cursor)?);
            }
            let mut values = Vec::with_capacity(width);
            for _ in 0..width {
                values.push(read_f32(body, &mut cursor)?);
            }
            layer_kv.keys.push(keys);
            layer_kv.values.push(values);
        }
        let sequence = self
            .sequences
            .entry(sequence)
            .or_insert_with(|| SequenceKv {
                layers: vec![LayerKv::default(); self.layers],
            });
        sequence.layers[layer as usize] = layer_kv;
        Ok(())
    }

    pub fn import(&mut self, sequence: u64, bytes: &[u8]) -> Result<()> {
        if bytes.len() < 40
            || &bytes[..8] != MAGIC
            || blake3::hash(&bytes[..bytes.len() - 32]).as_bytes() != &bytes[bytes.len() - 32..]
        {
            return Err(EngineError::invalid("invalid KV export header or checksum"));
        }
        let mut cursor = 8_usize;
        let mut layers = Vec::with_capacity(self.layers);
        for _ in 0..self.layers {
            let count = read_u32(bytes, &mut cursor)? as usize;
            if count as u64 > self.max_context {
                return Err(EngineError::invalid("KV import exceeds the stage context"));
            }
            let tensors = count
                .checked_mul(2)
                .and_then(|value| value.checked_mul(self.kv_heads as usize * self.head_dim))
                .ok_or_else(|| EngineError::invalid("KV import size overflow"))?;
            let byte_len = tensors
                .checked_mul(4)
                .ok_or_else(|| EngineError::invalid("KV import size overflow"))?;
            if cursor
                .checked_add(byte_len)
                .is_none_or(|end| end > bytes.len() - 32)
            {
                return Err(EngineError::invalid("truncated KV import"));
            }
            let mut layer = LayerKv::default();
            for _ in 0..count {
                let mut keys = Vec::with_capacity(self.kv_heads as usize * self.head_dim);
                for _ in 0..keys.capacity() {
                    keys.push(read_f32(bytes, &mut cursor)?);
                }
                let mut values = Vec::with_capacity(keys.len());
                for _ in 0..values.capacity() {
                    values.push(read_f32(bytes, &mut cursor)?);
                }
                layer.keys.push(keys);
                layer.values.push(values);
            }
            layers.push(layer);
        }
        if cursor != bytes.len() - 32 {
            return Err(EngineError::invalid("KV export contains trailing data"));
        }
        self.sequences.insert(sequence, SequenceKv { layers });
        Ok(())
    }
    fn layer(&self, layer: u32, sequence: u64) -> Result<&LayerKv> {
        self.sequences
            .get(&sequence)
            .and_then(|sequence| sequence.layers.get(layer as usize))
            .ok_or_else(|| EngineError::invalid("sequence or layer KV cache is absent"))
    }
}

fn read_u32(bytes: &[u8], cursor: &mut usize) -> Result<u32> {
    let raw = bytes
        .get(*cursor..*cursor + 4)
        .ok_or_else(|| EngineError::invalid("truncated KV position"))?;
    *cursor += 4;
    Ok(u32::from_le_bytes(raw.try_into().expect("four bytes")))
}
fn read_f32(bytes: &[u8], cursor: &mut usize) -> Result<f32> {
    Ok(f32::from_bits(read_u32(bytes, cursor)?))
}
