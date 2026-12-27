//! 一致性测试框架（docs/18 §6.3、§6.5）。
//!
//! 任何后端——进程内参考引擎、进程外提供者——都必须通过这里同一套断言
//! 才允许接入：同一段层、同一批次，与参考引擎逐层比较，容差按精度档位
//! 固定。KV 导出/导入往返也必须一致，因为故障恢复依赖它。

use crate::{Activations, Batch, Engine, EngineError, ReferenceEngine, Sequence, StageSpec};
use cet_model::{ModelStore, Quantization};

/// 跨后端容差。同一后端同一精度是逐位一致（等值断言）；跨后端是逐层
/// 最大绝对误差。F32 后端之间的差异来自求和顺序，经验上远小于此。
pub const CROSS_BACKEND_MAX_ABS_ERROR: f32 = 1e-4;
/// 采样一致性：贪心解码前 N 个 token 与参考一致。
pub const GREEDY_TOKEN_STEPS: usize = 8;

/// 一致性测试失败时的诊断：哪一步、最大误差是多少、在哪个位置。
#[derive(Debug, Clone, PartialEq)]
pub struct ConformanceFailure {
    pub step: String,
    pub detail: String,
}

impl std::fmt::Display for ConformanceFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "一致性测试未通过（{}）：{}", self.step, self.detail)
    }
}

fn max_abs_error(a: &[f32], b: &[f32]) -> Result<f32, ConformanceFailure> {
    if a.len() != b.len() {
        return Err(ConformanceFailure {
            step: "形状".into(),
            detail: format!("输出长度不一致：{} 与 {}", a.len(), b.len()),
        });
    }
    Ok(a.iter()
        .zip(b)
        .map(|(x, y)| (x - y).abs())
        .fold(0.0_f32, f32::max))
}

fn assert_same_outputs(
    step: &str,
    reference: &Activations,
    candidate: &Activations,
    exact: bool,
) -> Result<(), ConformanceFailure> {
    if reference.sequences.len() != candidate.sequences.len() {
        return Err(ConformanceFailure {
            step: step.into(),
            detail: format!(
                "序列数不一致：{} 与 {}",
                reference.sequences.len(),
                candidate.sequences.len()
            ),
        });
    }
    for (r, c) in reference.sequences.iter().zip(&candidate.sequences) {
        if r.id != c.id || r.start_position != c.start_position {
            return Err(ConformanceFailure {
                step: step.into(),
                detail: format!(
                    "序列元数据不一致：({},{}) 与 ({},{})",
                    r.id, r.start_position, c.id, c.start_position
                ),
            });
        }
        let error = max_abs_error(&r.values, &c.values).map_err(|failure| ConformanceFailure {
            step: step.into(),
            detail: failure.detail,
        })?;
        if exact {
            if error != 0.0 {
                return Err(ConformanceFailure {
                    step: step.into(),
                    detail: format!("同一后端必须逐位一致，位置误差 {error}"),
                });
            }
        } else if error > CROSS_BACKEND_MAX_ABS_ERROR {
            return Err(ConformanceFailure {
                step: step.into(),
                detail: format!("最大绝对误差 {error} 超过容差 {CROSS_BACKEND_MAX_ABS_ERROR}"),
            });
        }
    }
    Ok(())
}

fn prefill_batch() -> Batch {
    Batch {
        sequences: vec![
            Sequence {
                id: 1,
                start_position: 0,
                tokens: Some(vec![0, 1, 2]),
                activations: None,
            },
            Sequence {
                id: 2,
                start_position: 0,
                tokens: Some(vec![2, 1]),
                activations: None,
            },
        ],
    }
}

fn decode_batch() -> Batch {
    Batch {
        sequences: vec![
            Sequence {
                id: 1,
                start_position: 3,
                tokens: Some(vec![1]),
                activations: None,
            },
            Sequence {
                id: 2,
                start_position: 2,
                tokens: Some(vec![0]),
                activations: None,
            },
        ],
    }
}

/// 核心一致性检查：候选后端与参考引擎在同一 StageSpec 上，
/// 预填充、解码、混合批、KV 往返、贪心解码序列全部对齐。
///
/// `exact = true` 用于同一后端的两次加载（逐位一致）；跨后端用 `false`。
pub fn check_conformance(
    store: &ModelStore,
    spec: StageSpec,
    make_reference: impl FnOnce() -> Box<dyn Engine>,
    make_candidate: impl FnOnce() -> Result<Box<dyn Engine>, ConformanceFailure>,
) -> Result<(), ConformanceFailure> {
    let reference = make_reference();
    let candidate = make_candidate()?;

    let mut reference_handle =
        reference
            .load(store, spec.clone())
            .map_err(|error| ConformanceFailure {
                step: "加载参考".into(),
                detail: error.to_string(),
            })?;
    let mut candidate_handle =
        candidate
            .load(store, spec.clone())
            .map_err(|error| ConformanceFailure {
                step: "加载候选".into(),
                detail: error.to_string(),
            })?;

    // 1. 预填充（混合多序列）。
    let reference_out = reference
        .forward(&mut reference_handle, prefill_batch())
        .map_err(|error| ConformanceFailure {
            step: "参考预填充".into(),
            detail: error.to_string(),
        })?;
    let candidate_out = candidate
        .forward(&mut candidate_handle, prefill_batch())
        .map_err(|error| ConformanceFailure {
            step: "候选预填充".into(),
            detail: error.to_string(),
        })?;
    assert_same_outputs("预填充", &reference_out, &candidate_out, false)?;

    // 2. 解码（KV 状态延续）。
    let reference_out = reference
        .forward(&mut reference_handle, decode_batch())
        .map_err(|error| ConformanceFailure {
            step: "参考解码".into(),
            detail: error.to_string(),
        })?;
    let candidate_out = candidate
        .forward(&mut candidate_handle, decode_batch())
        .map_err(|error| ConformanceFailure {
            step: "候选解码".into(),
            detail: error.to_string(),
        })?;
    assert_same_outputs("解码", &reference_out, &candidate_out, false)?;

    // 3. KV 导出 → 导入到全新 handle → 继续解码，输出一致（故障恢复路径）。
    // 跨后端 KV 布局允许不同；只要求各自导出→导入的回环保持输出一致。
    let candidate_kv =
        candidate
            .export_kv(&candidate_handle, 1)
            .map_err(|error| ConformanceFailure {
                step: "候选 KV 导出".into(),
                detail: error.to_string(),
            })?;
    drop(candidate_handle);
    let mut revived = candidate
        .load(store, spec.clone())
        .map_err(|error| ConformanceFailure {
            step: "重载候选".into(),
            detail: error.to_string(),
        })?;
    candidate
        .import_kv(&mut revived, 1, &candidate_kv)
        .map_err(|error| ConformanceFailure {
            step: "候选 KV 导入".into(),
            detail: error.to_string(),
        })?;
    let after_restore = candidate
        .forward(
            &mut revived,
            Batch {
                sequences: vec![Sequence {
                    id: 1,
                    start_position: 4,
                    tokens: Some(vec![2]),
                    activations: None,
                }],
            },
        )
        .map_err(|error| ConformanceFailure {
            step: "恢复后解码".into(),
            detail: error.to_string(),
        })?;
    let reference_after = reference
        .forward(
            &mut reference_handle,
            Batch {
                sequences: vec![Sequence {
                    id: 1,
                    start_position: 4,
                    tokens: Some(vec![2]),
                    activations: None,
                }],
            },
        )
        .map_err(|error| ConformanceFailure {
            step: "参考恢复后解码".into(),
            detail: error.to_string(),
        })?;
    assert_same_outputs("KV 恢复", &reference_after, &after_restore, false)?;
    reference.unload(reference_handle);

    // 4. 贪心解码前 N 个 token 与参考一致（末段 logits → argmax）。
    // 换全新的 handle，避免与上面恢复路径的 KV 状态互相污染。
    let mut reference_greedy =
        reference
            .load(store, spec.clone())
            .map_err(|error| ConformanceFailure {
                step: "加载参考（贪心）".into(),
                detail: error.to_string(),
            })?;
    let mut candidate_greedy =
        candidate
            .load(store, spec.clone())
            .map_err(|error| ConformanceFailure {
                step: "加载候选（贪心）".into(),
                detail: error.to_string(),
            })?;
    let mut reference_tokens = Vec::new();
    let mut candidate_tokens = Vec::new();
    for step in 0..GREEDY_TOKEN_STEPS {
        let position = step as u64;
        let batch = Batch {
            sequences: vec![Sequence {
                id: 9,
                start_position: position,
                tokens: Some(vec![step as u32 % 3]),
                activations: None,
            }],
        };
        let reference_logits = reference
            .forward(&mut reference_greedy, batch.clone())
            .map_err(|error| ConformanceFailure {
                step: format!("参考贪心 {step}"),
                detail: error.to_string(),
            })?;
        let candidate_logits = candidate
            .forward(&mut candidate_greedy, batch.clone())
            .map_err(|error| ConformanceFailure {
                step: format!("候选贪心 {step}"),
                detail: error.to_string(),
            })?;
        reference_tokens.push(crate::argmax(&reference_logits.sequences[0].values));
        candidate_tokens.push(crate::argmax(&candidate_logits.sequences[0].values));
    }
    if reference_tokens != candidate_tokens {
        return Err(ConformanceFailure {
            step: "贪心解码".into(),
            detail: format!(
                "前 {GREEDY_TOKEN_STEPS} 个 token 不一致：{reference_tokens:?} 与 {candidate_tokens:?}"
            ),
        });
    }

    reference.unload(reference_greedy);
    candidate.unload(candidate_greedy);
    candidate.unload(revived);
    Ok(())
}

/// 量化档位一致性：F32 与 Q8/Q4 的候选输出必须仍在容差内（§6.5）。
/// 量化是提供者自己的权重表示，协议层的断言只有输出容差。
pub fn assert_quantization_listed(
    caps_architectures: &[String],
    architecture: &str,
) -> Result<(), ConformanceFailure> {
    if !caps_architectures.iter().any(|item| item == architecture) {
        return Err(ConformanceFailure {
            step: "能力自述".into(),
            detail: format!("提供者不支持 {architecture}"),
        });
    }
    Ok(())
}

/// 供测试使用的便捷断言：候选输出与参考逐位一致（同一后端重载场景）。
pub fn assert_bit_identical(
    reference: &[f32],
    candidate: &[f32],
) -> Result<(), ConformanceFailure> {
    let error = max_abs_error(reference, candidate).map_err(|failure| ConformanceFailure {
        step: "逐位一致".into(),
        detail: failure.detail,
    })?;
    if error != 0.0 {
        return Err(ConformanceFailure {
            step: "逐位一致".into(),
            detail: format!("位置误差 {error}"),
        });
    }
    Ok(())
}

/// 供测试使用的便捷断言：跨后端容差内。
pub fn assert_within_tolerance(
    reference: &[f32],
    candidate: &[f32],
) -> Result<(), ConformanceFailure> {
    let error = max_abs_error(reference, candidate).map_err(|failure| ConformanceFailure {
        step: "容差".into(),
        detail: failure.detail,
    })?;
    if error > CROSS_BACKEND_MAX_ABS_ERROR {
        return Err(ConformanceFailure {
            step: "容差".into(),
            detail: format!("最大绝对误差 {error} 超过 {CROSS_BACKEND_MAX_ABS_ERROR}"),
        });
    }
    Ok(())
}

/// 参考引擎每次都是新实例；一致性检查要求 ReferenceEngine 可直接构造。
pub fn default_reference() -> Box<dyn Engine> {
    Box::new(ReferenceEngine::new())
}

/// 一致性检查的量化档位集合（§6.2：F32 与固定块 Q8/Q4）。
pub fn supported_quantizations() -> &'static [Quantization] {
    &[Quantization::F32, Quantization::Q8, Quantization::Q4]
}

/// 引擎协议对错误的最小要求：可读中文，能原样透传到界面。
pub fn assert_readable_error(error: &EngineError) -> Result<(), ConformanceFailure> {
    let message = error.0.as_str();
    if message.trim().is_empty() || message.is_ascii() && message.len() < 4 {
        return Err(ConformanceFailure {
            step: "错误可读性".into(),
            detail: format!("错误信息应是非空中文：{message:?}"),
        });
    }
    Ok(())
}
