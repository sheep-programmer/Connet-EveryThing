use cet_engine::{SamplerParams, sample};

#[test]
fn head_sampling_returns_only_token_id_and_is_seed_deterministic() {
    let logits = [0.1, 1.0, 0.8, 0.2];
    let run = [9; 16];
    assert_eq!(
        sample(&logits, SamplerParams::Greedy, run, 7, 2).unwrap(),
        1
    );
    let params = SamplerParams::Temperature {
        millicelsius: 800,
        seed: 42,
    };
    let first = sample(&logits, params, run, 7, 2).unwrap();
    assert!(first < logits.len() as u32);
    assert_eq!(sample(&logits, params, run, 7, 2).unwrap(), first);
    let repeated = (0..16)
        .map(|step| sample(&logits, params, run, 7, step).unwrap())
        .collect::<Vec<_>>();
    assert_eq!(
        repeated,
        (0..16)
            .map(|step| sample(&logits, params, run, 7, step).unwrap())
            .collect::<Vec<_>>()
    );
    assert!(
        sample(
            &logits,
            SamplerParams::Temperature {
                millicelsius: 0,
                seed: 42,
            },
            run,
            7,
            2,
        )
        .is_err()
    );
    assert!(sample(&[], SamplerParams::Greedy, run, 7, 2).is_err());
    assert!(sample(&[f32::NAN], SamplerParams::Greedy, run, 7, 2).is_err());
}
