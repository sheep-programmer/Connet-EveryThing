use cet_fabric::batch::{BatchAssembler, BatchHeader, BatchSequence, RunSequenceMap};
use cet_fabric::frame::{Dtype, Frame, FrameKind, RunId};
use cet_fabric::pipe::activation_pipe_split;
use std::time::Duration;
use tokio::time::timeout;

fn header(run: RunId, sequences: Vec<BatchSequence>) -> Frame {
    let header = BatchHeader {
        step: 3,
        sequences,
        sampling: cet_fabric::batch::SamplingParams::Greedy,
    };
    Frame {
        kind: FrameKind::BatchHeader,
        run,
        seq: 0,
        step: 3,
        position: 0,
        dtype: Dtype::U32,
        dims: [0; 4],
        payload: serde_json::to_vec(&header).unwrap(),
    }
}

fn sequence(id: u32, input_len: u32) -> BatchSequence {
    BatchSequence {
        sequence: id,
        position: 0,
        input_len,
        prefix: None,
    }
}

fn data(run: RunId, id: u32) -> Frame {
    Frame {
        kind: FrameKind::Prefill,
        run,
        seq: id,
        step: 3,
        position: 0,
        dtype: Dtype::U32,
        dims: [1, 0, 0, 0],
        payload: id.to_le_bytes().to_vec(),
    }
}

#[test]
fn batch_waits_for_exact_sequence_set_and_rejects_duplicates() {
    let run = RunId([4; 16]);
    let mut assembler = BatchAssembler::new();
    assert!(
        assembler
            .push(header(run, vec![sequence(8, 1), sequence(3, 2)]))
            .unwrap()
            .is_none()
    );
    assert!(assembler.push(data(run, 8)).unwrap().is_none());
    let completed = assembler.push(data(run, 3)).unwrap().unwrap();
    assert_eq!(completed.header.sequences.len(), 2);
    assert_eq!(completed.frames.len(), 2);

    for invalid in [
        vec![],
        vec![sequence(1, 1), sequence(1, 1)],
        (0..65).map(|id| sequence(id, 1)).collect(),
        vec![sequence(1, 4097)],
    ] {
        assert!(BatchAssembler::new().push(header(run, invalid)).is_err());
    }

    let mut duplicate = BatchAssembler::new();
    duplicate
        .push(header(run, vec![sequence(1, 1), sequence(2, 1)]))
        .unwrap();
    duplicate.push(data(run, 1)).unwrap();
    assert!(duplicate.push(data(run, 1)).is_err());

    let mut unknown = BatchAssembler::new();
    unknown.push(header(run, vec![sequence(1, 1)])).unwrap();
    assert!(unknown.push(data(run, 9)).is_err());
}

#[test]
fn u64_engine_ids_require_checked_run_mapping() {
    let run = RunId([8; 16]);
    let mut ids = RunSequenceMap::new(run);
    let low = ids.assign(7).unwrap();
    let high = ids.assign(7 + (1_u64 << 32)).unwrap();
    assert_ne!(low, high);
    assert_eq!(ids.engine_id(low).unwrap(), 7);
    assert_eq!(ids.engine_id(high).unwrap(), 7 + (1_u64 << 32));
    assert_eq!(ids.run(), &run);
    assert!(ids.engine_id(high + 1).is_err());
}

#[tokio::test(start_paused = true)]
async fn split_halves_preserve_credit_and_control_priority() {
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (left_read, left_write) = tokio::io::split(left);
    let (right_read, right_write) = tokio::io::split(right);
    let (tx, _left_rx) = activation_pipe_split(left_read, left_write, 1024);
    let (_right_tx, mut rx) = activation_pipe_split(right_read, right_write, 1024);
    let mut full_window = data(RunId([1; 16]), 1);
    full_window.payload = vec![0; 1024];
    tx.send(full_window).await.unwrap();
    let mut heartbeat = data(RunId([1; 16]), 3);
    heartbeat.kind = FrameKind::Heartbeat;
    heartbeat.payload.clear();
    tx.send(heartbeat).await.unwrap();
    assert!(
        timeout(Duration::from_millis(20), tx.send(data(RunId([1; 16]), 2)))
            .await
            .is_err()
    );
    assert_eq!(
        timeout(Duration::from_millis(100), rx.recv())
            .await
            .unwrap()
            .unwrap()
            .unwrap()
            .kind,
        FrameKind::Heartbeat
    );
    assert_eq!(rx.recv().await.unwrap().unwrap().seq, 1);
    timeout(Duration::from_millis(100), tx.send(data(RunId([1; 16]), 2)))
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test(start_paused = true)]
async fn activation_rate_limit_does_not_delay_control() {
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (tx, _left_rx) = cet_fabric::pipe::activation_pipe(left, 16 * 1024);
    let (_right_tx, mut rx) = cet_fabric::pipe::activation_pipe(right, 16 * 1024);
    tx.set_max_bytes_per_s(Some(1000)).unwrap();
    let mut first = data(RunId([2; 16]), 1);
    first.payload = vec![0; 1000];
    tx.send(first).await.unwrap();
    let mut second = data(RunId([2; 16]), 2);
    second.payload = vec![0; 1000];
    assert!(
        timeout(Duration::from_millis(20), tx.send(second.clone()))
            .await
            .is_err()
    );
    assert_eq!(rx.recv().await.unwrap().unwrap().seq, 1);
    let mut heartbeat = data(RunId([2; 16]), 3);
    heartbeat.kind = FrameKind::Heartbeat;
    heartbeat.payload.clear();
    tx.send(heartbeat).await.unwrap();
    assert_eq!(rx.recv().await.unwrap().unwrap().kind, FrameKind::Heartbeat);
    timeout(Duration::from_millis(1100), tx.send(second))
        .await
        .unwrap()
        .unwrap();
    assert!(tx.set_max_bytes_per_s(Some(0)).is_err());
}
