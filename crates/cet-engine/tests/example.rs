#[allow(dead_code)]
#[path = "../examples/tiny_pipeline.rs"]
mod example;

#[test]
fn tiny_example_produces_identical_unsplit_and_split_hashes() {
    let (unsplit, split) = example::run().unwrap();
    assert_eq!(unsplit, split);
    assert_eq!(unsplit.len(), 64);
}
