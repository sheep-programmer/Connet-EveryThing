mod common;

use cet_engine::*;
use common::{spec, tiny_model_with};
use std::result::Result as StdResult;

/// 一个与参考引擎数学等价但求和顺序不同的候选：把参考输出翻转后重排，
/// 模拟「不同执行设备」的浮点差异来源。这里不实现真正的算子库——
/// 一致性框架要验证的是断言本身的行为（逐位 / 容差 / KV 往返 / 贪心），
/// 一个已知的等价实现即可。
struct ReorderedEngine {
    inner: ReferenceEngine,
}

impl Engine for ReorderedEngine {
    fn probe(&self) -> EngineCaps {
        let mut caps = self.inner.probe();
        caps.accelerated = true; // 名义上的加速后端
        caps
    }
    fn load(&self, store: &cet_model::ModelStore, spec: StageSpec) -> Result<StageHandle> {
        self.inner.load(store, spec)
    }
    fn forward(&self, handle: &mut StageHandle, batch: Batch) -> Result<Activations> {
        let mut out = self.inner.forward(handle, batch)?;
        // 模拟「不同执行设备的求和顺序」：交替加/减一个远小于容差的量。
        // 逐位断言必须失败，容差断言必须通过，argmax 不得翻转——
        // 这把两类断言的边界钉死在测试里。
        for sequence in &mut out.sequences {
            for (index, value) in sequence.values.iter_mut().enumerate() {
                *value += if index % 2 == 0 { 5e-6 } else { -5e-6 };
            }
        }
        Ok(out)
    }
    fn release_kv(&self, handle: &mut StageHandle, sequence: u64) {
        self.inner.release_kv(handle, sequence);
    }
    fn export_kv(&self, handle: &StageHandle, sequence: u64) -> Result<Vec<u8>> {
        self.inner.export_kv(handle, sequence)
    }
    fn import_kv(&self, handle: &mut StageHandle, sequence: u64, bytes: &[u8]) -> Result<()> {
        self.inner.import_kv(handle, sequence, bytes)
    }
    fn kv_exported_len(&self, handle: &StageHandle, sequence: u64) -> Result<u64> {
        self.inner.kv_exported_len(handle, sequence)
    }
    fn export_kv_layer(
        &self,
        handle: &StageHandle,
        sequence: u64,
        layer: u32,
        out: &mut Vec<u8>,
    ) -> Result<()> {
        self.inner.export_kv_layer(handle, sequence, layer, out)
    }
    fn import_kv_layer(
        &self,
        handle: &mut StageHandle,
        sequence: u64,
        layer: u32,
        bytes: &[u8],
    ) -> Result<()> {
        self.inner.import_kv_layer(handle, sequence, layer, bytes)
    }
    fn unload(&self, handle: StageHandle) {
        self.inner.unload(handle);
    }
}

#[test]
fn the_reference_engine_passes_conformance_against_itself_bit_identically() {
    let model = tiny_model_with(2, false);
    let outcome = check_conformance(
        &model.store,
        spec(&model, 0, 2, true, true),
        default_reference,
        || Ok(default_reference()),
    );
    assert!(outcome.is_ok(), "参考引擎对自己必须逐位通过：{outcome:?}");
}

#[test]
fn a_same_values_reordered_backend_passes_tolerance_but_fails_exactness() {
    let model = tiny_model_with(2, false);
    let store = &model.store;
    let stage = spec(&model, 0, 2, true, true);
    let make_reordered = || -> StdResult<Box<dyn Engine>, ConformanceFailure> {
        Ok(Box::new(ReorderedEngine {
            inner: ReferenceEngine::new(),
        }))
    };

    // 容差路径：等值重排在 1e-4 容差内，整体一致性必须通过。
    let outcome = check_conformance(store, stage.clone(), default_reference, make_reordered);
    assert!(outcome.is_ok(), "等值重排应在容差内通过：{outcome:?}");

    // 逐位断言：同一输出顺序改变后必须被抓出来。
    let reference = default_reference();
    let candidate = make_reordered().unwrap();
    let mut r = reference.load(store, stage.clone()).unwrap();
    let mut c = candidate.load(store, stage).unwrap();
    let batch = Batch {
        sequences: vec![Sequence {
            id: 1,
            start_position: 0,
            tokens: Some(vec![0, 1]),
            activations: None,
        }],
    };
    let reference_out = reference.forward(&mut r, batch.clone()).unwrap();
    let candidate_out = candidate.forward(&mut c, batch).unwrap();
    let error = assert_bit_identical(
        &reference_out.sequences[0].values,
        &candidate_out.sequences[0].values,
    );
    assert!(error.is_err(), "顺序被改变后逐位断言必须失败");
    // 但完全一致的输出必须通过逐位断言。
    assert!(
        assert_bit_identical(
            &reference_out.sequences[0].values,
            &reference_out.sequences[0].values
        )
        .is_ok()
    );
    reference.unload(r);
    candidate.unload(c);
}

#[test]
fn a_backend_that_reports_a_wrong_architecture_is_rejected_before_running() {
    let engine = ReferenceEngine::new();
    let caps = engine.probe();
    let failure = assert_quantization_listed(&caps.architectures, "other_arch_v9");
    assert!(failure.is_err(), "不支持的架构必须被拒绝");
    assert!(assert_quantization_listed(&caps.architectures, "cet_decoder_v1").is_ok());
    assert_eq!(
        supported_quantizations(),
        &[
            cet_model::Quantization::F32,
            cet_model::Quantization::Q8,
            cet_model::Quantization::Q4
        ]
    );
}

#[test]
fn kv_round_trip_through_a_full_reload_keeps_continuing_the_same_sequence() {
    let model = tiny_model_with(2, false);
    let engine = default_reference();
    let stage = spec(&model, 0, 2, true, true);

    let mut handle = engine.load(&model.store, stage.clone()).unwrap();
    engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![Sequence {
                    id: 1,
                    start_position: 0,
                    tokens: Some(vec![0, 1]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    let kv = engine.export_kv(&handle, 1).unwrap();

    // 全新 handle：导入 KV 后接着同样的位置解码，输出必须与未中断时一致。
    let mut revived = engine.load(&model.store, stage).unwrap();
    engine.import_kv(&mut revived, 1, &kv).unwrap();
    let continued = engine
        .forward(
            &mut revived,
            Batch {
                sequences: vec![Sequence {
                    id: 1,
                    start_position: 2,
                    tokens: Some(vec![2]),
                    activations: None,
                }],
            },
        )
        .unwrap();

    let mut clean = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();
    engine
        .forward(
            &mut clean,
            Batch {
                sequences: vec![Sequence {
                    id: 1,
                    start_position: 0,
                    tokens: Some(vec![0, 1]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    let expected = engine
        .forward(
            &mut clean,
            Batch {
                sequences: vec![Sequence {
                    id: 1,
                    start_position: 2,
                    tokens: Some(vec![2]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    assert!(
        assert_bit_identical(
            &expected.sequences[0].values,
            &continued.sequences[0].values
        )
        .is_ok(),
        "KV 导出→导入回环后必须与未中断的解码逐位一致"
    );
    engine.unload(handle);
    engine.unload(revived);
    engine.unload(clean);
}

#[test]
fn greedy_tokens_match_between_reference_and_reordered_backend() {
    let model = tiny_model_with(2, false);
    let outcome = check_conformance(
        &model.store,
        spec(&model, 0, 2, true, true),
        default_reference,
        || {
            Ok(Box::new(ReorderedEngine {
                inner: ReferenceEngine::new(),
            }))
        },
    );
    // 整体一致性已含贪心步；这里只确认它没有因 logits 顺序扰动而失败。
    assert!(outcome.is_ok());
}
