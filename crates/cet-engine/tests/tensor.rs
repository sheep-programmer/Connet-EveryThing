use cet_engine::{TensorView, matvec, read_tensor};
use cet_model::{ModelStore, Quantization, ShardSpec, TensorDtype, TensorSpec};
use std::io::Read;

fn spec(shape: Vec<u32>, quantization: Quantization, len: u64) -> TensorSpec {
    TensorSpec {
        name: "weight".into(),
        shard: "00".repeat(32),
        offset: 4,
        len,
        shape,
        dtype: TensorDtype::F32,
        quantization,
    }
}

#[test]
fn f32_decode_and_matvec_preserve_row_major_accumulation() {
    let spec = spec(vec![2, 2], Quantization::F32, 16);
    let bytes = [1.0_f32, 2.0, 3.0, 4.0]
        .iter()
        .flat_map(|value| value.to_le_bytes())
        .collect::<Vec<_>>();
    let tensor = TensorView::new(&spec, &bytes).unwrap();
    assert_eq!(tensor.decode_row(1).unwrap(), vec![3.0, 4.0]);
    assert_eq!(matvec(&tensor, &[2.0, 1.0]).unwrap(), vec![4.0, 10.0]);
    assert!(tensor.decode_row(2).is_err());
    assert!(matvec(&tensor, &[1.0]).is_err());
}

#[test]
fn q8_and_q4_decode_signed_values_in_block_order() {
    let mut q8 = 1.5_f32.to_le_bytes().to_vec();
    q8.extend((-16_i8..16).flat_map(|value| value.to_le_bytes()));
    let q8_spec = spec(vec![1, 32], Quantization::Q8, 36);
    let q8 = TensorView::new(&q8_spec, &q8).unwrap();
    let decoded = q8.decode_row(0).unwrap();
    assert_eq!(decoded[0], -24.0);
    assert_eq!(decoded[31], 22.5);

    let mut q4 = (-0.5_f32).to_le_bytes().to_vec();
    q4.extend((0_u8..8).map(|index| (2 * index) | ((2 * index + 1) << 4)));
    q4.resize(20, 0);
    let q4_spec = spec(vec![32], Quantization::Q4, 20);
    assert_eq!(
        (q4.len(), q4_spec.len, q4_spec.shape.clone()),
        (20, 20, vec![32])
    );
    let q4 = TensorView::new(&q4_spec, &q4).unwrap();
    let mut expected = (-8_i8..8)
        .map(|value| value as f32 * -0.5)
        .collect::<Vec<_>>();
    expected.extend([4.0; 16]);
    assert_eq!(q4.decode_row(0).unwrap(), expected);
}

#[test]
fn quantized_matvec_matches_explicit_scalar_dequantization() {
    let mut bytes = Vec::new();
    for scale in [0.25_f32, -2.0] {
        bytes.extend(scale.to_le_bytes());
        bytes.extend((0_i8..32).map(|value| value as u8));
    }
    let q8_spec = spec(vec![2, 32], Quantization::Q8, 72);
    let tensor = TensorView::new(&q8_spec, &bytes).unwrap();
    let input = (0..32).map(|index| index as f32 / 7.0).collect::<Vec<_>>();
    let expected = [0.25_f32, -2.0]
        .map(|scale| (0..32).fold(0.0, |sum, index| sum + scale * index as f32 * input[index]));
    assert_eq!(matvec(&tensor, &input).unwrap(), expected);
}

#[test]
fn quantized_rows_share_the_flat_block_stream_and_tails_are_rejected() {
    let mut q8 = 1.0_f32.to_le_bytes().to_vec();
    q8.extend((0_i8..32).map(|value| value as u8));
    let q8_spec = spec(vec![2, 16], Quantization::Q8, 36);
    let tensor = TensorView::new(&q8_spec, &q8).unwrap();
    assert_eq!(
        tensor.decode_row(0).unwrap(),
        (0_i8..16).map(|v| v as f32).collect::<Vec<_>>()
    );
    assert_eq!(
        tensor.decode_row(1).unwrap(),
        (16_i8..32).map(|v| v as f32).collect::<Vec<_>>()
    );

    let mut q4 = 1.0_f32.to_le_bytes().to_vec();
    q4.extend((0_u8..16).map(|index| {
        let value = 2 * (index % 8);
        value | ((value + 1) << 4)
    }));
    let q4_spec = spec(vec![2, 16], Quantization::Q4, 20);
    let tensor = TensorView::new(&q4_spec, &q4).unwrap();
    let expected = (-8_i8..8).map(|value| value as f32).collect::<Vec<_>>();
    assert_eq!(tensor.decode_row(0).unwrap(), expected);
    assert_eq!(tensor.decode_row(1).unwrap(), expected);

    let partial = spec(vec![16], Quantization::Q4, 20);
    assert!(TensorView::new(&partial, &q4).is_err());
}

#[test]
fn malformed_tensor_data_is_rejected_before_slicing() {
    for (quantization, len, scale) in [
        (Quantization::F32, 15, 1.0),
        (Quantization::Q8, 35, 1.0),
        (Quantization::Q4, 19, 1.0),
        (Quantization::Q8, 36, f32::NAN),
        (Quantization::Q4, 20, f32::INFINITY),
    ] {
        let shape = if quantization == Quantization::F32 {
            vec![4]
        } else {
            vec![32]
        };
        let spec = spec(shape, quantization, len);
        let mut bytes = vec![0; len as usize];
        bytes[..4].copy_from_slice(&scale.to_le_bytes());
        assert!(TensorView::new(&spec, &bytes).is_err());
    }
}

#[test]
fn checked_tensor_reads_reject_offset_overflow_and_truncation() {
    let root = tempfile::TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let bytes = 1.0_f32.to_le_bytes().to_vec();
    let hash = *blake3::hash(&bytes).as_bytes();
    let shard = ShardSpec {
        id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
        bytes: 4,
        hash,
    };
    store.import_shard(&shard, [bytes.as_slice()]).unwrap();
    let mut stored = store.open_verified(&shard.id).unwrap();
    let mut spec = spec(vec![1], Quantization::F32, 4);
    spec.shard = shard.id;
    spec.offset = 0;
    assert_eq!(read_tensor(&mut stored, &spec).unwrap(), bytes);
    spec.offset = u64::MAX;
    assert!(read_tensor(&mut stored, &spec).is_err());
    spec.offset = 1;
    assert!(read_tensor(&mut stored, &spec).is_err());
    let mut trailing = Vec::new();
    stored.read_to_end(&mut trailing).unwrap();
    assert!(trailing.is_empty());
}
