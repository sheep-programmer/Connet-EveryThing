use cet_engine::{apply_rope, rms_norm, silu, softmax, swiglu, top_k, weighted_sum};

#[test]
fn rms_norm_applies_epsilon_after_the_mean_square() {
    let output = rms_norm(&[3.0, 4.0], &[2.0, 1.0], 0.5).unwrap();
    let scale = 1.0 / 13.0_f32.sqrt();
    assert_eq!(output, vec![6.0 * scale, 4.0 * scale]);
    assert!(rms_norm(&[1.0], &[1.0], 0.0).is_err());
    assert!(rms_norm(&[1.0], &[], 1.0).is_err());
}

#[test]
fn rope_rotates_interleaved_pairs_at_each_absolute_position() {
    let mut values = vec![1.0, 0.0, 0.0, 1.0];
    apply_rope(&mut values, 0, 10_000.0).unwrap();
    assert_eq!(values, vec![1.0, 0.0, 0.0, 1.0]);
    apply_rope(&mut values, 1, 10_000.0).unwrap();
    assert_eq!(values[0], 1.0_f32.cos());
    assert_eq!(values[1], 1.0_f32.sin());
    assert_eq!(values[2], -0.01_f32.sin());
    assert_eq!(values[3], 0.01_f32.cos());
    apply_rope(&mut values, 1_000_000, 10_000.0).unwrap();
    assert!(values.iter().all(|value| value.is_finite()));
    assert!(apply_rope(&mut values, 0, 0.0).is_err());
    assert!(apply_rope(&mut values[..1], 0, 10_000.0).is_err());
}

#[test]
fn softmax_is_stable_for_large_opposing_values() {
    let output = softmax(&[10_000.0, -10_000.0]).unwrap();
    assert_eq!(output, vec![1.0, 0.0]);
    assert_eq!(softmax(&[1.0, 1.0]).unwrap(), vec![0.5, 0.5]);
    assert!(softmax(&[]).is_err());
}

#[test]
fn gated_operations_and_expert_weights_are_exact() {
    assert_eq!(silu(0.0), 0.0);
    assert_eq!(silu(1.0), 1.0 / (1.0 + (-1.0_f32).exp()));
    assert_eq!(swiglu(0.0, 100.0), 0.0);
    assert_eq!(swiglu(2.0, 3.0), silu(2.0) * 3.0);
    assert_eq!(
        weighted_sum(&[vec![1.0, 2.0], vec![3.0, 4.0]], &[0.25, 0.75]).unwrap(),
        vec![2.5, 3.5]
    );
    assert!(weighted_sum(&[vec![1.0]], &[]).is_err());
}

#[test]
fn top_k_resolves_ties_by_lower_expert_index() {
    assert_eq!(
        top_k(&[1.0, 2.0, 2.0, 0.0], 2).unwrap(),
        vec![(1, 2.0), (2, 2.0)]
    );
    assert_eq!(
        top_k(&[1.0, 1.0, 1.0], 2).unwrap(),
        vec![(0, 1.0), (1, 1.0)]
    );
    assert!(top_k(&[1.0], 2).is_err());
    assert!(top_k(&[1.0], 0).is_err());
}
