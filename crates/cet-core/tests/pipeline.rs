#[path = "../../cet-engine/tests/common/mod.rs"]
mod common;

use cet_core::{
    ClusterPipeline, PipelineStage, RunState, StageOutput, StageRuntime, StageRuntimeAdapter,
    Supervisor, now_ms,
};
use cet_engine::{Batch, Engine, ReferenceEngine, SamplerParams, Sequence, sample};
use cet_fabric::{
    batch::{CompletedBatch, SamplingParams},
    frame::{Dtype, Frame, FrameKind, RunId},
    grant::FabricGrant,
};
use cet_gateway::{GenerationPipeline, PipelineBatch, PipelineOutput, Result};
use cet_plan::plan::{Plan, Predicted};
use common::{TinyModel, spec, tiny_model_with};
use std::sync::{Arc, Mutex};

struct RecordingAdapter {
    inner: StageRuntimeAdapter,
    frames: Arc<Mutex<Vec<Frame>>>,
}

impl cet_core::StageAdapter for RecordingAdapter {
    fn forward(&self, batch: CompletedBatch, tenants: &[String]) -> Result<StageOutput> {
        let output = self.inner.forward(batch, tenants)?;
        self.frames
            .lock()
            .unwrap()
            .extend(output.frames.iter().cloned());
        Ok(output)
    }

    fn prefix_available(&self, tenant: &str, hash: &str) -> Result<bool> {
        self.inner.prefix_available(tenant, hash)
    }

    fn release(&self, sequence: u64) -> Result<()> {
        self.inner.release(sequence)
    }
}

struct Fixture {
    _model: TinyModel,
    runtimes: Vec<StageRuntime>,
    pipeline: ClusterPipeline,
    frames: Arc<Mutex<Vec<Frame>>>,
}

fn fixture(run: RunId) -> Fixture {
    let model = tiny_model_with(3, false);
    let coordinator = cet_net::SecretKey::generate().public();
    let frames = Arc::new(Mutex::new(Vec::new()));
    let mut runtimes = Vec::new();
    let mut stages = Vec::new();
    for index in 0..3_u16 {
        let runtime = StageRuntime::new(model.store.clone(), cet_fabric::grant::GrantTable::new());
        let grant = FabricGrant {
            run,
            stage: index,
            coordinator,
            upstream: None,
            downstream: None,
            issued_at_ms: now_ms(),
            expires_at_ms: now_ms() + 60_000,
            max_bytes_per_s: None,
            max_memory_bytes: 64 * 1024 * 1024,
        };
        runtime.join(grant, "source").unwrap();
        runtime
            .load(
                run,
                index,
                coordinator,
                spec(
                    &model,
                    u32::from(index),
                    u32::from(index) + 1,
                    index == 0,
                    index == 2,
                ),
            )
            .unwrap();
        let adapter = StageRuntimeAdapter::new(
            runtime.clone(),
            run,
            index,
            coordinator,
            model.package.id(),
            model.package.manifest().config.clone(),
        );
        runtimes.push(runtime);
        stages.push(PipelineStage {
            device: format!("device-{index}"),
            adapter: Arc::new(RecordingAdapter {
                inner: adapter,
                frames: frames.clone(),
            }),
        });
    }
    let pipeline = ClusterPipeline::new(run, model.package.id(), stages).unwrap();
    Fixture {
        _model: model,
        runtimes,
        pipeline,
        frames,
    }
}

fn batch(sequence: u64, position: u64, tokens: Vec<u32>) -> PipelineBatch {
    PipelineBatch::new(
        Batch {
            sequences: vec![Sequence {
                id: sequence,
                start_position: position,
                tokens: Some(tokens),
                activations: None,
            }],
        },
        SamplingParams::Greedy,
        vec![None],
        vec![true],
    )
    .with_tenants(vec!["tenant".into()])
}

#[test]
fn three_stage_pipeline_returns_selected_ids_bitwise_equal_to_single_engine() {
    let run = RunId([21; 16]);
    let fixture = fixture(run);
    let prefill = fixture.pipeline.forward(batch(7, 0, vec![0, 1])).unwrap();
    assert_eq!(prefill.tokens.len(), 1);
    let decode = fixture
        .pipeline
        .forward(batch(7, 2, vec![prefill.tokens[0].token]))
        .unwrap();

    let model = tiny_model_with(3, false);
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(&model.store, spec(&model, 0, 3, true, true))
        .unwrap();
    let expected_prefill = engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![Sequence {
                    id: 0,
                    start_position: 0,
                    tokens: Some(vec![0, 1]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    let first = sample(
        &expected_prefill.sequences[0].values[3..],
        SamplerParams::Greedy,
        run.0,
        0,
        0,
    )
    .unwrap();
    assert_eq!(prefill.tokens[0].token, first);
    let expected_decode = engine
        .forward(
            &mut handle,
            Batch {
                sequences: vec![Sequence {
                    id: 0,
                    start_position: 2,
                    tokens: Some(vec![first]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    let second = sample(
        &expected_decode.sequences[0].values,
        SamplerParams::Greedy,
        run.0,
        0,
        1,
    )
    .unwrap();
    assert_eq!(decode.tokens[0].token, second);

    let expected = engine.export_kv(&handle, 0).unwrap();
    for (index, runtime) in fixture.runtimes.iter().enumerate() {
        assert_eq!(
            runtime.export_kv(run, index as u16, 0).unwrap(),
            expected_stage_kv(&expected, index, index + 1),
        );
    }
}

#[test]
fn warm_observations_refresh_prediction_before_serving() {
    let mut supervisor = Supervisor::default();
    let plan = Plan {
        mode: cet_plan::plan::Mode::Pipeline,
        replicas: vec![
            (0..3)
                .map(|index| cet_plan::plan::Stage {
                    device: format!("device-{index}"),
                    layer_lo: index,
                    layer_hi: index + 1,
                    holds_embed: index == 0,
                    holds_head: index == 2,
                    weight_bytes: 1,
                    kv_bytes: 1,
                    ms_per_token: 10.0,
                })
                .collect(),
        ],
        predicted: Predicted {
            fits: true,
            ttft_ms: 30.0,
            decode_tok_s_single: 100.0,
            decode_tok_s_aggregate: 100.0,
            bottleneck: "device-0".into(),
        },
        warnings: vec![],
    };
    let run = supervisor.begin(plan).unwrap();
    let fixture = fixture(run);
    for state in [
        RunState::Approving,
        RunState::Staging,
        RunState::Loading,
        RunState::Warm,
    ] {
        supervisor.transition(run, state).unwrap();
    }
    let warm = fixture.pipeline.warm().unwrap();
    assert_eq!(warm.tokens.len(), 1);
    supervisor.observe_warm(run, &warm, &[10.0, 10.0]).unwrap();
    for index in 0..3 {
        assert_ne!(
            supervisor
                .calibration
                .read_scale(&format!("device-{index}")),
            1.0
        );
    }
    for index in 0..2 {
        assert_ne!(
            supervisor
                .calibration
                .rtt_scale(&format!("device-{index}"), &format!("device-{}", index + 1)),
            1.0
        );
    }
    supervisor.transition(run, RunState::Serving).unwrap();
}

#[test]
fn no_result_frame_contains_vocabulary_logits() {
    let fixture = fixture(RunId([23; 16]));
    let output: PipelineOutput = fixture.pipeline.forward(batch(7, 0, vec![0, 1])).unwrap();
    assert_eq!(output.tokens.len(), 1);
    let frames = fixture.frames.lock().unwrap();
    let results = frames
        .iter()
        .filter(|frame| frame.kind == FrameKind::Result)
        .collect::<Vec<_>>();
    assert_eq!(results.len(), 1);
    assert_eq!(results[0].dtype, Dtype::U32);
    assert_eq!(results[0].dims, [1, 1, 1, 1]);
    assert_eq!(results[0].payload.len(), 4);
    assert_eq!(
        u32::from_le_bytes(results[0].payload.as_slice().try_into().unwrap()),
        output.tokens[0].token
    );
    assert!(
        frames
            .iter()
            .filter(|frame| frame.kind == FrameKind::Result)
            .all(|frame| frame.payload.len() == 4)
    );
}

fn expected_stage_kv(full: &[u8], lo: usize, hi: usize) -> Vec<u8> {
    assert_eq!(&full[..8], b"CETKV1\0\0");
    let mut cursor = 8;
    let mut layers = Vec::new();
    for _ in 0..3 {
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
