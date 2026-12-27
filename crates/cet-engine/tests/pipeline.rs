mod common;
use cet_engine::{Activations, Batch, Engine, ReferenceEngine, Sequence, StageHandle};
use cet_fabric::frame::{Dtype, Frame, FrameKind, RunId};
use cet_fabric::pipe::activation_pipe;
use common::{TinyModel, spec, tiny_model_with};

#[tokio::test]
async fn every_dense_and_moe_split_is_bitwise_identical_over_fabric_frames() {
    for moe in [false, true] {
        let model = tiny_model_with(4, moe);
        for parts in 2..=4 {
            for boundaries in compositions(4, parts) {
                let (expected_logits, expected_kv) = unsplit(&model).await;
                let (actual_logits, stages) = split(&model, &boundaries).await;
                assert_eq!(
                    bytes(&actual_logits),
                    bytes(&expected_logits),
                    "moe={moe} boundaries={boundaries:?}"
                );
                let engine = ReferenceEngine::new();
                for (index, handle) in stages.iter().enumerate() {
                    let lo = boundaries[index] as usize;
                    let hi = boundaries[index + 1] as usize;
                    assert_eq!(
                        engine.export_kv(handle, 7).unwrap(),
                        expected_stage_kv(&expected_kv, lo, hi),
                        "moe={moe} boundaries={boundaries:?}"
                    );
                }
            }
        }
    }
}

#[test]
fn activation_decoder_rejects_bad_dimensions_and_payloads_before_allocation() {
    let frame = Frame {
        kind: FrameKind::Prefill,
        run: RunId([1; 16]),
        seq: 7,
        step: 0,
        position: 0,
        dtype: Dtype::F32,
        dims: [4, 2, 1, 1],
        payload: vec![0; 31],
    };
    assert!(decode_activation(&frame, 4, FrameKind::Prefill).is_err());
    let mut frame = frame;
    frame.payload = vec![0; 32];
    frame.dims = [4, 3, 1, 1];
    assert!(decode_activation(&frame, 4, FrameKind::Prefill).is_err());
    frame.dims = [4, 2, 1, 1];
    frame.kind = FrameKind::Decode;
    assert!(decode_activation(&frame, 4, FrameKind::Prefill).is_err());
}

async fn unsplit(model: &TinyModel) -> (Activations, Vec<u8>) {
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(&model.store, spec(model, 0, 4, true, true))
        .unwrap();
    let logits = prefill_and_decode(&engine, &mut handle).await;
    let kv = engine.export_kv(&handle, 7).unwrap();
    (logits, kv)
}

async fn split(model: &TinyModel, boundaries: &[u32]) -> (Activations, Vec<StageHandle>) {
    let engine = ReferenceEngine::new();
    let mut stages = boundaries
        .windows(2)
        .enumerate()
        .map(|(index, range)| {
            engine
                .load(
                    &model.store,
                    spec(
                        model,
                        range[0],
                        range[1],
                        index == 0,
                        index + 2 == boundaries.len(),
                    ),
                )
                .unwrap()
        })
        .collect::<Vec<_>>();
    let mut input = Batch {
        sequences: vec![tokens(0, &[0, 1])],
    };
    for index in 0..stages.len() {
        let output = engine.forward(&mut stages[index], input).unwrap();
        if index + 1 == stages.len() {
            let decode = Batch {
                sequences: vec![tokens(2, &[2])],
            };
            let final_decode = forward_rest(&engine, &mut stages, 0, decode).await;
            let mut values = output.sequences[0].values.clone();
            values.extend(&final_decode.sequences[0].values);
            return (
                Activations {
                    sequences: vec![cet_engine::SequenceActivations {
                        id: 7,
                        start_position: 0,
                        values,
                    }],
                },
                stages,
            );
        }
        input = transport(&output, model.package.manifest().config.hidden_size).await;
    }
    unreachable!()
}

async fn forward_rest(
    engine: &ReferenceEngine,
    stages: &mut [StageHandle],
    start: usize,
    mut input: Batch,
) -> Activations {
    for index in start..stages.len() {
        let output = engine.forward(&mut stages[index], input).unwrap();
        if index + 1 == stages.len() {
            return output;
        }
        input = transport(&output, stages[index].spec().config.hidden_size).await;
    }
    unreachable!()
}

async fn prefill_and_decode(engine: &ReferenceEngine, handle: &mut StageHandle) -> Activations {
    let prefill = engine
        .forward(
            handle,
            Batch {
                sequences: vec![tokens(0, &[0, 1])],
            },
        )
        .unwrap();
    let decode = engine
        .forward(
            handle,
            Batch {
                sequences: vec![tokens(2, &[2])],
            },
        )
        .unwrap();
    let mut values = prefill.sequences[0].values.clone();
    values.extend(&decode.sequences[0].values);
    Activations {
        sequences: vec![cet_engine::SequenceActivations {
            id: 7,
            start_position: 0,
            values,
        }],
    }
}

fn tokens(start: u64, ids: &[u32]) -> Sequence {
    Sequence {
        id: 7,
        start_position: start,
        tokens: Some(ids.to_vec()),
        activations: None,
    }
}

async fn transport(output: &Activations, hidden: u32) -> Batch {
    let (left, right) = tokio::io::duplex(4096);
    let (tx, _left_rx) = activation_pipe(left, 4096);
    let (_right_tx, mut rx) = activation_pipe(right, 4096);
    let mut sequences = Vec::new();
    for sequence in &output.sequences {
        let kind = if sequence.start_position == 0 {
            FrameKind::Prefill
        } else {
            FrameKind::Decode
        };
        let count = u32::try_from(sequence.values.len()).unwrap() / hidden;
        tx.send(Frame {
            kind,
            run: RunId([9; 16]),
            seq: sequence.id as u32,
            step: sequence.start_position as u32,
            position: sequence.start_position as u32,
            dtype: Dtype::F32,
            dims: [hidden, count, 1, 1],
            payload: sequence
                .values
                .iter()
                .flat_map(|value| value.to_le_bytes())
                .collect(),
        })
        .await
        .unwrap();
        let frame = rx.recv().await.unwrap().unwrap();
        sequences.push(decode_activation(&frame, hidden, kind).unwrap());
    }
    Batch { sequences }
}

fn decode_activation(
    frame: &Frame,
    hidden: u32,
    expected_kind: FrameKind,
) -> Result<Sequence, String> {
    if frame.kind != expected_kind
        || frame.dtype != Dtype::F32
        || frame.dims[0] != hidden
        || frame.dims[2..] != [1, 1]
    {
        return Err("activation metadata mismatch".into());
    }
    let count = frame.dims[1] as usize;
    let expected = (hidden as usize)
        .checked_mul(count)
        .and_then(|values| values.checked_mul(4))
        .ok_or("activation dimension overflow")?;
    if frame.payload.len() != expected {
        return Err("activation payload mismatch".into());
    }
    let activations = frame
        .payload
        .as_chunks::<4>()
        .0
        .iter()
        .map(|bytes| f32::from_le_bytes(*bytes))
        .collect();
    Ok(Sequence {
        id: u64::from(frame.seq),
        start_position: u64::from(frame.position),
        tokens: None,
        activations: Some(activations),
    })
}

fn bytes(output: &Activations) -> Vec<u8> {
    output
        .sequences
        .iter()
        .flat_map(|sequence| sequence.values.iter().flat_map(|value| value.to_le_bytes()))
        .collect()
}

fn expected_stage_kv(full: &[u8], lo: usize, hi: usize) -> Vec<u8> {
    assert_eq!(&full[..8], b"CETKV1\0\0");
    let mut cursor = 8;
    let mut layers = Vec::new();
    for _ in 0..4 {
        let start = cursor;
        let count = u32::from_le_bytes(full[cursor..cursor + 4].try_into().unwrap()) as usize;
        cursor += 4 + count * 16;
        layers.push(&full[start..cursor]);
    }
    assert_eq!(cursor, full.len() - 32);
    let mut bytes = b"CETKV1\0\0".to_vec();
    for layer in &layers[lo..hi] {
        bytes.extend(*layer);
    }
    bytes.extend(blake3::hash(&bytes).as_bytes());
    bytes
}

fn compositions(total: u32, parts: usize) -> Vec<Vec<u32>> {
    fn walk(start: u32, total: u32, parts: usize, prefix: &[u32], output: &mut Vec<Vec<u32>>) {
        if parts == 1 {
            let mut result = prefix.to_vec();
            result.push(total);
            output.push(result);
            return;
        }
        for end in start + 1..=total - (parts as u32 - 1) {
            let mut next = prefix.to_vec();
            next.push(end);
            walk(end, total, parts - 1, &next, output);
        }
    }
    let mut output = Vec::new();
    walk(0, total, parts, &[0], &mut output);
    output
}
