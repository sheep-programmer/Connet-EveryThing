mod common;
use cet_engine::*;
use common::{spec, tiny_model};

fn tokens(id: u64, start: u64, values: &[u32]) -> Sequence {
    Sequence {
        id,
        start_position: start,
        tokens: Some(values.to_vec()),
        activations: None,
    }
}
fn hidden(id: u64, start: u64, values: Vec<f32>) -> Sequence {
    Sequence {
        id,
        start_position: start,
        tokens: None,
        activations: Some(values),
    }
}

#[test]
fn two_layer_gqa_model_prefills_decodes_and_batches_independent_sequences() {
    let model = tiny_model();
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();
    let prefill = engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![tokens(1, 0, &[0, 1])],
            },
        )
        .unwrap();
    assert_eq!(prefill.sequences[0].values.len(), 6);
    let decode = engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![tokens(1, 2, &[2])],
            },
        )
        .unwrap();
    assert_eq!(decode.sequences[0].values.len(), 3);
    let mixed = engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![tokens(10, 0, &[0, 1]), tokens(11, 0, &[1])],
            },
        )
        .unwrap();
    assert_eq!(mixed.sequences[0].values.len(), 6);
    assert_eq!(mixed.sequences[1].values.len(), 3);
    let separate = engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![tokens(12, 0, &[1])],
            },
        )
        .unwrap();
    assert_eq!(mixed.sequences[1].values, separate.sequences[0].values);
    assert_eq!(argmax(&[1.0, 2.0, 2.0]).unwrap(), 1);
}

#[test]
fn invalid_stage_inputs_and_context_are_rejected_before_kv_mutation() {
    let model = tiny_model();
    let engine = ReferenceEngine::new();
    let mut full = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();
    assert!(
        engine
            .forward(
                &mut full,
                Batch {
                    sequences: vec![hidden(1, 0, vec![0.0; 4])]
                }
            )
            .is_err()
    );
    assert!(
        engine
            .forward(
                &mut full,
                Batch {
                    sequences: vec![tokens(1, 0, &[0; 9])]
                }
            )
            .is_err()
    );
    assert!(engine.export_kv(&full, 1).is_err());
    assert!(
        engine
            .forward(
                &mut full,
                Batch {
                    sequences: vec![tokens(1, 8, &[0])]
                }
            )
            .is_err()
    );
    assert!(engine.export_kv(&full, 1).is_err());

    let mut middle = engine
        .load(&model.store, spec(&model, 1, 2, false, false))
        .unwrap();
    assert!(
        engine
            .forward(
                &mut middle,
                Batch {
                    sequences: vec![tokens(1, 0, &[0])]
                }
            )
            .is_err()
    );
    assert!(
        engine
            .forward(
                &mut middle,
                Batch {
                    sequences: vec![hidden(1, 0, vec![0.0; 3])]
                }
            )
            .is_err()
    );
    assert!(engine.export_kv(&middle, 1).is_err());
}

#[test]
fn execution_errors_roll_back_all_kv_mutation() {
    let model = tiny_model();
    let engine = ReferenceEngine::new();
    let mut middle = engine
        .load(&model.store, spec(&model, 1, 2, false, false))
        .unwrap();
    assert!(
        engine
            .forward(
                &mut middle,
                Batch {
                    sequences: vec![hidden(7, 0, vec![f32::NAN; 4])],
                },
            )
            .is_err()
    );
    assert!(engine.export_kv(&middle, 7).is_err());

    let mut full = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();
    assert!(
        engine
            .forward(
                &mut full,
                Batch {
                    sequences: vec![tokens(8, 0, &[0]), tokens(9, 1, &[1])],
                },
            )
            .is_err()
    );
    assert!(engine.export_kv(&full, 8).is_err());
    assert!(engine.export_kv(&full, 9).is_err());
}

#[test]
fn batch_limits_are_checked_before_execution() {
    let model = tiny_model();
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();
    let many = (0..65).map(|id| tokens(id, 0, &[0])).collect();
    assert!(
        engine
            .forward(&mut handle, Batch { sequences: many })
            .is_err()
    );
    assert!(
        engine
            .forward(
                &mut handle,
                Batch {
                    sequences: vec![tokens(1, 0, &vec![0; 4097])]
                }
            )
            .is_err()
    );
    assert!(engine.export_kv(&handle, 1).is_err());
    assert!(
        engine
            .forward(
                &mut handle,
                Batch {
                    sequences: vec![tokens(1, 0, &[0]), tokens(1, 0, &[1])]
                }
            )
            .is_err()
    );
}
