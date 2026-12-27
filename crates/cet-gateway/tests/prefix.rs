use cet_fabric::{batch::SamplingParams, frame::RunId};
use cet_gateway::{
    BatchObservation, GatewayConfig, GenerationEvent, GenerationPipeline, GenerationRequest,
    GenerationStream, PipelineBatch, PipelineOutput, PrefixDirective, PrefixIndex, PrefixKey,
    Result, Scheduler, SelectedToken,
};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};

#[derive(Debug, Clone)]
struct PrefixBatch {
    observation: BatchObservation,
    prefixes: Vec<Option<PrefixDirective>>,
}

struct PrefixPipeline {
    available: Arc<Mutex<HashSet<String>>>,
    batches: Arc<Mutex<Vec<PrefixBatch>>>,
}

impl GenerationPipeline for PrefixPipeline {
    fn forward(&self, batch: PipelineBatch) -> Result<PipelineOutput> {
        for directive in batch.prefixes.iter().flatten() {
            match directive {
                PrefixDirective::Restore(hash) => {
                    if !self.available.lock().unwrap().contains(hash) {
                        return Err(cet_gateway::GatewayError::Retryable("前缀已失效".into()));
                    }
                }
                PrefixDirective::Save(hash) => {
                    self.available.lock().unwrap().insert(hash.clone());
                }
            }
        }
        self.batches.lock().unwrap().push(PrefixBatch {
            observation: batch.observation(),
            prefixes: batch.prefixes.clone(),
        });
        Ok(PipelineOutput {
            tokens: batch
                .batch
                .sequences
                .iter()
                .map(|sequence| {
                    let input = sequence.tokens.as_ref().unwrap();
                    SelectedToken {
                        sequence: sequence.id,
                        token: (input.last().unwrap() * 3 + sequence.start_position as u32 + 1)
                            % 31,
                    }
                })
                .collect(),
            stage_ms: vec![1],
            hop_ms: vec![],
        })
    }

    fn prefix_available(&self, _tenant_id: &str, hash: &str) -> Result<bool> {
        Ok(self.available.lock().unwrap().contains(hash))
    }

    fn release(&self, _sequence: u64) -> Result<()> {
        Ok(())
    }

    fn close(&self) {}
}

type PrefixFixture = (
    Scheduler,
    Arc<Mutex<HashSet<String>>>,
    Arc<Mutex<Vec<PrefixBatch>>>,
);

fn prefix_scheduler() -> PrefixFixture {
    let available = Arc::new(Mutex::new(HashSet::new()));
    let batches = Arc::new(Mutex::new(Vec::new()));
    let pipeline = PrefixPipeline {
        available: available.clone(),
        batches: batches.clone(),
    };
    let config = GatewayConfig {
        prefill_chunk_tokens: 2,
        max_output_tokens: 8,
        ..GatewayConfig::default()
    };
    (
        Scheduler::new(config, Box::new(pipeline)).unwrap(),
        available,
        batches,
    )
}

fn request(run: RunId, tenant: &str, prompt: Vec<u32>) -> GenerationRequest {
    GenerationRequest {
        run,
        model_id: "tiny".into(),
        tenant_id: tenant.into(),
        prompt,
        max_output_tokens: 2,
        sampling: SamplingParams::Greedy,
        eos_token: u32::MAX,
    }
}

async fn collect(mut stream: GenerationStream) -> (u64, Vec<u32>) {
    let id = stream.request_id();
    let mut tokens = Vec::new();
    loop {
        match stream.next().await {
            Some(Ok(GenerationEvent::Token { token })) => tokens.push(token),
            Some(Ok(GenerationEvent::Finished(_))) => return (id, tokens),
            Some(Err(error)) => panic!("generation failed: {error}"),
            None => panic!("generation ended without a terminal result"),
        }
    }
}

fn batches_for(batches: &[PrefixBatch], id: u64) -> Vec<PrefixBatch> {
    batches
        .iter()
        .filter(|batch| batch.observation.sequences.contains(&id))
        .cloned()
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn second_request_prefills_only_suffix_and_matches_uncached_output() {
    let run = RunId([11; 16]);
    let (scheduler, _, batches) = prefix_scheduler();
    collect(
        scheduler
            .submit(request(run, "tenant", vec![1, 2, 3, 4]))
            .unwrap(),
    )
    .await;
    let (cached_id, cached) = collect(
        scheduler
            .submit(request(run, "tenant", vec![1, 2, 3, 4, 5]))
            .unwrap(),
    )
    .await;
    let cached_batches = batches_for(&batches.lock().unwrap(), cached_id);
    assert_eq!(cached_batches[0].observation.prefill_tokens, 1);
    assert!(matches!(
        cached_batches[0].prefixes[0],
        Some(PrefixDirective::Restore(_))
    ));

    let (fresh, _, _) = prefix_scheduler();
    let (_, uncached) = collect(
        fresh
            .submit(request(run, "tenant", vec![1, 2, 3, 4, 5]))
            .unwrap(),
    )
    .await;
    assert_eq!(cached, uncached);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn partial_or_cross_tenant_hit_falls_back_to_full_prefill() {
    let run = RunId([12; 16]);
    let (scheduler, available, batches) = prefix_scheduler();
    collect(
        scheduler
            .submit(request(run, "tenant-a", vec![1, 2, 3]))
            .unwrap(),
    )
    .await;
    available.lock().unwrap().clear();
    let (partial_id, _) = collect(
        scheduler
            .submit(request(run, "tenant-a", vec![1, 2, 3, 4]))
            .unwrap(),
    )
    .await;
    let partial = batches_for(&batches.lock().unwrap(), partial_id);
    assert_eq!(
        partial
            .iter()
            .map(|batch| batch.observation.prefill_tokens)
            .sum::<usize>(),
        4
    );
    assert!(
        partial
            .flatten_prefixes()
            .all(|directive| !matches!(directive, PrefixDirective::Restore(_)))
    );

    for (tenant, model, other_run) in [
        ("tenant-b", "tiny", run),
        ("tenant-a", "other", run),
        ("tenant-a", "tiny", RunId([13; 16])),
    ] {
        let before = batches.lock().unwrap().len();
        let mut request = request(other_run, tenant, vec![1, 2, 3, 4]);
        request.model_id = model.into();
        let (id, _) = collect(scheduler.submit(request).unwrap()).await;
        let isolated = batches_for(&batches.lock().unwrap()[before..], id);
        assert!(
            isolated
                .flatten_prefixes()
                .all(|directive| !matches!(directive, PrefixDirective::Restore(_)))
        );
        assert_eq!(
            isolated
                .iter()
                .map(|batch| batch.observation.prefill_tokens)
                .sum::<usize>(),
            4
        );
    }
}

#[test]
fn lru_invalidation_never_resurrects_stale_prefix() {
    let index = PrefixIndex::new(2).unwrap();
    let run = RunId([14; 16]);
    let first = PrefixKey::new(run, "tiny", "tenant", &[1, 2], 2).unwrap();
    let second = PrefixKey::new(run, "tiny", "tenant", &[1, 2, 3], 3).unwrap();
    index.insert(first.clone()).unwrap();
    index.insert(second.clone()).unwrap();
    assert_eq!(
        index
            .longest_match(run, "tiny", "tenant", &[1, 2, 3, 4], |_| Ok(true))
            .unwrap(),
        Some(second)
    );
    let third = PrefixKey::new(run, "tiny", "tenant", &[9], 1).unwrap();
    index.insert(third).unwrap();
    assert!(
        index
            .longest_match(run, "tiny", "tenant", &[1, 2, 9], |_| Ok(true))
            .unwrap()
            .is_none()
    );
    index.invalidate_run(run);
    assert!(
        index
            .longest_match(run, "tiny", "tenant", &[1, 2, 3, 4], |_| {
                panic!("invalidated prefix must not reach the stage")
            })
            .unwrap()
            .is_none()
    );
}

trait Prefixes {
    fn flatten_prefixes(&self) -> impl Iterator<Item = &PrefixDirective>;
}

impl Prefixes for [PrefixBatch] {
    fn flatten_prefixes(&self) -> impl Iterator<Item = &PrefixDirective> {
        self.iter()
            .flat_map(|batch| batch.prefixes.iter().flatten())
    }
}

impl Prefixes for Vec<PrefixBatch> {
    fn flatten_prefixes(&self) -> impl Iterator<Item = &PrefixDirective> {
        self.as_slice().flatten_prefixes()
    }
}
