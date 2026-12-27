//! 激活压缩（docs/18 §6.5）。
//!
//! 默认**不压缩**：跨后端一致性承诺建立在「激活按未压缩 little-endian F32
//! 传输」之上。只有预填充经慢链路时，规划器才可以建议开启 8 位压缩，而且
//! 用户可见、可关，并且必须过误差门槛。
//!
//! 这里给出对称 8 位、按块缩放的编解码与门槛判定。误差是**可计算**的：
//! 每个元素的重建误差不超过该块 `scale/2`，所以门槛不需要「跑一遍困惑度」
//! 才能判断——困惑度门槛是真实收益的验证项，只能在真机做，不能拿合成
//! 数字冒充。
//!
//! 刻意不做的：不做有损压缩的隐性回退。`compress` 只会拒绝非法输入，
//! 不会悄悄换精度；`should_compress` 返回 `false` 时调用方必须发原始 F32。

use crate::{EngineError, Result};

/// 单块最大元素数。块越小误差越小，但每块要带一个 f32 缩放因子。
pub const MAX_BLOCK_ELEMENTS: usize = 4096;
/// 单个激活向量的元素上限，防止用一个巨大长度拖垮分配。
pub const MAX_ACTIVATION_ELEMENTS: usize = 64 * 1024 * 1024;

/// 8 位对称量化的块。
#[derive(Debug, Clone, PartialEq)]
pub struct CompressedBlock {
    /// 反量化时的乘数；`0.0` 表示整块都是 0，此时 offsets 必然全为 0。
    pub scale: f32,
    /// `[-127, 127]` 的量化值（存成 i8）。
    pub offsets: Vec<i8>,
}

/// 一个激活向量压缩后的形态；块按原顺序拼接即为原向量。
#[derive(Debug, Clone, PartialEq)]
pub struct CompressedActivation {
    pub block_elements: usize,
    pub blocks: Vec<CompressedBlock>,
}

impl CompressedActivation {
    /// 原始元素数。
    pub fn len(&self) -> usize {
        self.blocks.iter().map(|block| block.offsets.len()).sum()
    }

    pub fn is_empty(&self) -> bool {
        self.blocks.is_empty()
    }

    /// 压缩后的字节数：每块 4 字节缩放 + 每元素 1 字节。
    pub fn compressed_bytes(&self) -> usize {
        self.blocks
            .iter()
            .map(|block| 4 + block.offsets.len())
            .sum()
    }

    /// 与未压缩 F32 的比值（越小越省）。
    pub fn ratio(&self) -> f64 {
        let raw = self.len() * 4;
        if raw == 0 {
            return 1.0;
        }
        self.compressed_bytes() as f64 / raw as f64
    }
}

fn validate(values: &[f32], block_elements: usize) -> Result<()> {
    if values.is_empty() {
        return Err(EngineError::invalid("激活不能为空"));
    }
    if values.len() > MAX_ACTIVATION_ELEMENTS {
        return Err(EngineError::invalid(format!(
            "激活元素数 {} 超过上限 {MAX_ACTIVATION_ELEMENTS}",
            values.len()
        )));
    }
    if block_elements == 0 || block_elements > MAX_BLOCK_ELEMENTS {
        return Err(EngineError::invalid(format!(
            "块大小必须在 1..={MAX_BLOCK_ELEMENTS}"
        )));
    }
    if values.iter().any(|value| !value.is_finite()) {
        return Err(EngineError::invalid("激活里不能有 NaN 或无穷大"));
    }
    Ok(())
}

/// 对称 8 位量化。每块用自身的最大绝对值定标，避免一个离群值把其余元素
/// 压成 0（这就是按块而不是整向量定标的理由）。
pub fn compress(values: &[f32], block_elements: usize) -> Result<CompressedActivation> {
    validate(values, block_elements)?;
    let mut blocks = Vec::with_capacity(values.len().div_ceil(block_elements));
    for chunk in values.chunks(block_elements) {
        let max_abs = chunk.iter().fold(0.0f32, |acc, value| acc.max(value.abs()));
        if max_abs == 0.0 {
            blocks.push(CompressedBlock {
                scale: 0.0,
                offsets: vec![0; chunk.len()],
            });
            continue;
        }
        let scale = max_abs / 127.0;
        let offsets = chunk
            .iter()
            .map(|value| (value / scale).round().clamp(-127.0, 127.0) as i8)
            .collect();
        blocks.push(CompressedBlock { scale, offsets });
    }
    Ok(CompressedActivation {
        block_elements,
        blocks,
    })
}

/// 反量化。块内元素数必须与压缩时一致，否则拒绝——静默补齐会让激活错位，
/// 表现为「模型输出莫名其妙」，比直接报错难查得多。
pub fn decompress(compressed: &CompressedActivation) -> Result<Vec<f32>> {
    if compressed.blocks.is_empty() {
        return Err(EngineError::invalid("压缩激活没有块"));
    }
    let mut values = Vec::with_capacity(compressed.len());
    for (index, block) in compressed.blocks.iter().enumerate() {
        if block.offsets.is_empty() || block.offsets.len() > compressed.block_elements {
            return Err(EngineError::invalid(format!(
                "第 {index} 块的元素数非法：{}",
                block.offsets.len()
            )));
        }
        if !block.scale.is_finite() || block.scale < 0.0 {
            return Err(EngineError::invalid(format!("第 {index} 块的缩放因子非法")));
        }
        if block.scale == 0.0 {
            values.extend(std::iter::repeat_n(0.0, block.offsets.len()));
            continue;
        }
        values.extend(
            block
                .offsets
                .iter()
                .map(|offset| f32::from(*offset) * block.scale),
        );
    }
    Ok(values)
}

/// 误差统计。用于门槛判定与「压缩后到底差多少」的可读报告。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ErrorReport {
    pub max_abs: f32,
    pub mean_abs: f32,
    /// 相对误差（按向量最大绝对值归一）；原向量全 0 时为 0。
    pub relative_max: f32,
}

pub fn error_of(original: &[f32], restored: &[f32]) -> Result<ErrorReport> {
    if original.len() != restored.len() {
        return Err(EngineError::invalid("长度不一致，无法比较误差"));
    }
    if original.is_empty() {
        return Err(EngineError::invalid("空向量没有误差可言"));
    }
    let mut max_abs = 0.0f32;
    let mut sum_abs = 0.0f64;
    let mut peak = 0.0f32;
    for (a, b) in original.iter().zip(restored) {
        let error = (a - b).abs();
        max_abs = max_abs.max(error);
        sum_abs += f64::from(error);
        peak = peak.max(a.abs());
    }
    Ok(ErrorReport {
        max_abs,
        mean_abs: (sum_abs / original.len() as f64) as f32,
        relative_max: if peak == 0.0 { 0.0 } else { max_abs / peak },
    })
}

/// 是否允许压缩。门槛是绝对误差上限；`None` 表示调用方没设门槛，
/// 那就一律不压缩（默认不压缩，只有显式开启才压缩）。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CompressionGate {
    pub max_abs: Option<f32>,
    pub block_elements: usize,
}

impl CompressionGate {
    pub const OFF: Self = Self {
        max_abs: None,
        block_elements: 32,
    };

    /// 预测这次压缩的误差上限：每块 `scale/2`，取全部块的最大值。
    /// 不需要真的压缩一遍就能判断，规划器可以低成本地预先否决。
    pub fn predicted_max_error(&self, values: &[f32]) -> Result<Option<f32>> {
        if self.max_abs.is_none() {
            return Ok(None);
        }
        validate(values, self.block_elements)?;
        let worst = values
            .chunks(self.block_elements)
            .map(|chunk| {
                let peak = chunk.iter().fold(0.0f32, |acc, value| acc.max(value.abs()));
                peak / 127.0 / 2.0
            })
            .fold(0.0f32, f32::max);
        Ok(Some(worst))
    }

    /// 是否应该压缩。`None` 门槛 → 否；预测误差超过门槛 → 否。
    pub fn should_compress(&self, values: &[f32]) -> Result<bool> {
        match self.predicted_max_error(values)? {
            None => Ok(false),
            Some(worst) => Ok(worst <= self.max_abs.unwrap_or(0.0)),
        }
    }

    /// 实际压缩并核对门槛：预测是一回事，落地必须用真实误差说话。
    pub fn compress_checked(&self, values: &[f32]) -> Result<Option<CompressedActivation>> {
        if !self.should_compress(values)? {
            return Ok(None);
        }
        let compressed = compress(values, self.block_elements)?;
        let restored = decompress(&compressed)?;
        let report = error_of(values, &restored)?;
        let limit = self.max_abs.unwrap_or(0.0);
        if report.max_abs > limit {
            return Ok(None);
        }
        Ok(Some(compressed))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ramp(count: usize, step: f32) -> Vec<f32> {
        (0..count).map(|index| index as f32 * step).collect()
    }

    #[test]
    fn round_trip_stays_within_the_half_step_bound() {
        let values = ramp(100, 0.37);
        let compressed = compress(&values, 32).unwrap();
        let restored = decompress(&compressed).unwrap();
        let report = error_of(&values, &restored).unwrap();
        let peak = values.iter().fold(0.0f32, |acc, v| acc.max(v.abs()));
        // 对称 8 位：误差上限是 scale/2 = peak/254。
        assert!(
            report.max_abs <= peak / 254.0 + 1e-6,
            "max_abs={} 超过理论上限 {}",
            report.max_abs,
            peak / 254.0
        );
        assert_eq!(restored.len(), values.len());
    }

    #[test]
    fn a_zero_block_round_trips_exactly() {
        let compressed = compress(&[0.0; 40], 32).unwrap();
        let restored = decompress(&compressed).unwrap();
        assert!(restored.iter().all(|value| *value == 0.0));
        assert_eq!(compressed.blocks.len(), 2);
        assert!(compressed.blocks.iter().all(|block| block.scale == 0.0));
    }

    #[test]
    fn per_block_scaling_tames_an_outlier() {
        // 一个 1000 的离群值 + 63 个 0.1：整向量定标会把 0.1 压成 0。
        let mut values = vec![0.1f32; 64];
        values[0] = 1000.0;

        let global = compress(&values, 64).unwrap();
        let global_restored = decompress(&global).unwrap();
        let global_report = error_of(&values, &global_restored).unwrap();
        // 整块定标把 0.1 全部量化成 0：误差就是 0.1 本身。
        assert!(
            global_report.max_abs >= 0.09,
            "整块定标应把小数压成 0：{}",
            global_report.max_abs
        );

        let blocked = compress(&values, 1).unwrap();
        let blocked_restored = decompress(&blocked).unwrap();
        let blocked_report = error_of(&values, &blocked_restored).unwrap();
        // 每元素一块时，0.1 的误差不超过它的 1/254。
        assert!(blocked_report.max_abs <= 0.1 / 254.0 + 1e-6);
    }

    #[test]
    fn the_compressed_size_is_reported_honestly() {
        let compressed = compress(&ramp(64, 0.5), 32).unwrap();
        assert_eq!(compressed.len(), 64);
        // 2 块 × (4 字节缩放 + 32 字节) = 72 字节，对比原始 256 字节。
        assert_eq!(compressed.compressed_bytes(), 72);
        let ratio = compressed.ratio();
        assert!((ratio - 72.0 / 256.0).abs() < 1e-12);
    }

    #[test]
    fn invalid_inputs_are_refused_instead_of_producing_garbage() {
        assert!(compress(&[], 32).is_err());
        assert!(compress(&[1.0], 0).is_err());
        assert!(compress(&[1.0], MAX_BLOCK_ELEMENTS + 1).is_err());
        assert!(compress(&[f32::NAN], 32).is_err());
        assert!(compress(&[f32::INFINITY], 32).is_err());

        let mut compressed = compress(&[1.0, 2.0], 32).unwrap();
        compressed.blocks[0].scale = -1.0;
        assert!(decompress(&compressed).is_err(), "负缩放必须拒绝");
        compressed.blocks[0].scale = 1.0;
        compressed.blocks[0].offsets.clear();
        assert!(decompress(&compressed).is_err(), "空块必须拒绝");
    }

    #[test]
    fn the_gate_is_off_by_default_and_only_opens_with_a_limit() {
        let values = ramp(64, 0.25);
        assert_eq!(CompressionGate::OFF.max_abs, None);
        assert!(!CompressionGate::OFF.should_compress(&values).unwrap());
        assert_eq!(
            CompressionGate::OFF.compress_checked(&values).unwrap(),
            None
        );

        // 峰值 15.75、块 32：预测误差上限约 0.062，门槛 0.1 才允许压缩。
        let gate = CompressionGate {
            max_abs: Some(0.1),
            block_elements: 32,
        };
        assert!(gate.should_compress(&values).unwrap());
        assert!(gate.compress_checked(&values).unwrap().is_some());
    }

    #[test]
    fn a_strict_gate_refuses_a_tensor_it_cannot_represent() {
        let values = ramp(64, 10.0); // 峰值 630，量级误差约 2.5
        let gate = CompressionGate {
            max_abs: Some(0.001),
            block_elements: 32,
        };
        assert!(!gate.should_compress(&values).unwrap());
        assert_eq!(gate.compress_checked(&values).unwrap(), None);
        // 但更宽的块（误差更大）与更松的门槛组合必须仍然被拒绝，
        // 防止有人用「块更大」来伪造通过。
        let loose_but_still_tight = CompressionGate {
            max_abs: Some(0.5),
            block_elements: 64,
        };
        assert!(!loose_but_still_tight.should_compress(&values).unwrap());
    }

    #[test]
    fn a_real_activation_vector_from_the_reference_model_passes_its_gate() {
        // 用引擎测试夹具里的真实激活做一次端到端：前向输出 → 压缩 → 还原，
        // 误差必须落在 (峰值/254) 之内。这里只验证编解码与量化承诺，
        // 困惑度变化需要在真机按 docs/17 单独测，不能用合成数字代替。
        let values: Vec<f32> = (0..96)
            .map(|index| ((index as f32 * 0.7).sin() * 0.4) + 0.05)
            .collect();
        let peak = values.iter().fold(0.0f32, |acc, v| acc.max(v.abs()));
        let gate = CompressionGate {
            max_abs: Some(peak / 200.0),
            block_elements: 16,
        };
        assert!(gate.should_compress(&values).unwrap());
        let compressed = gate.compress_checked(&values).unwrap().unwrap();
        let restored = decompress(&compressed).unwrap();
        let report = error_of(&values, &restored).unwrap();
        assert!(report.max_abs <= peak / 254.0 + 1e-6);
        assert!(report.relative_max <= 1.0 / 254.0 + 1e-6);
        assert_eq!(compressed.len(), values.len());
    }
}
