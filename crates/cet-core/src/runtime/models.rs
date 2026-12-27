use anyhow::{Context, Result, ensure};
use cet_api::{MAX_CONTROL_MANIFEST_BYTES, MAX_MODEL_SHARD_CHUNK};
use cet_model::{
    MAX_MANIFEST_BYTES, ModelPackage, ModelStore, ResumeImport, ShardSpec, SignedManifest,
    StageSelection, verify_manifest,
};
use serde::{Deserialize, Serialize};
use std::{fs::File, io::Read, path::Path};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelSummary {
    pub id: String,
    pub name: String,
    pub layers: u32,
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ShardChunk {
    pub model_id: String,
    pub shard_id: String,
    pub offset: u64,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StagePrefetch {
    pub requested: Vec<String>,
    pub resumed: Vec<String>,
    pub bytes: u64,
}

pub struct ModelRepository {
    store: ModelStore,
}

impl ModelRepository {
    pub fn new(store: ModelStore) -> Self {
        Self { store }
    }

    pub fn store(&self) -> &ModelStore {
        &self.store
    }

    pub fn import_local(&self, signed: SignedManifest, object_root: &Path) -> Result<ModelPackage> {
        verify_manifest(&signed)?;
        for spec in &signed.manifest.shards {
            let mut resume = self.store.resume_import(spec)?;
            if resume.offset() == spec.bytes {
                resume.finish()?;
                continue;
            }
            let file =
                File::open(object_root.join(&spec.id)).with_context(|| "无法打开本地模型对象")?;
            let mut limited = file.take(spec.bytes.saturating_add(1));
            let mut buffer = vec![0; 64 * 1024];
            loop {
                let count = limited.read(&mut buffer)?;
                if count == 0 {
                    break;
                }
                resume.push(&buffer[..count])?;
            }
            resume.finish()?;
        }
        Ok(self.store.publish_manifest(&signed)?)
    }

    pub fn list(&self) -> Result<Vec<ModelSummary>> {
        let mut models = Vec::new();
        for id in self.store.manifest_ids()? {
            let package = ModelPackage::open(&self.store, &id)?;
            models.push(ModelSummary {
                id,
                name: package.manifest().name.clone(),
                layers: package.manifest().config.layers,
                bytes: package
                    .manifest()
                    .shards
                    .iter()
                    .try_fold(0_u64, |total, shard| total.checked_add(shard.bytes))
                    .context("模型大小溢出")?,
            });
        }
        Ok(models)
    }

    pub fn manifest(&self, model_id: &str) -> Result<SignedManifest> {
        let package = ModelPackage::open(&self.store, model_id)?;
        let signed = package.signed_manifest().clone();
        let encoded = serde_json::to_vec(&signed)?;
        ensure!(
            encoded.len() <= MAX_CONTROL_MANIFEST_BYTES && encoded.len() <= MAX_MANIFEST_BYTES,
            "模型清单超过控制 RPC 上限"
        );
        Ok(signed)
    }

    pub fn read_chunk(
        &self,
        model_id: &str,
        shard_id: &str,
        offset: u64,
        limit: u32,
    ) -> Result<ShardChunk> {
        ensure!(
            (1..=MAX_MODEL_SHARD_CHUNK).contains(&limit),
            "模型 chunk 必须为 1 字节至 1 MiB"
        );
        let package = ModelPackage::open(&self.store, model_id)?;
        let spec = package
            .manifest()
            .shards
            .iter()
            .find(|spec| spec.id == shard_id)
            .context("模型不包含指定 shard")?;
        let end = offset
            .checked_add(u64::from(limit))
            .context("模型读取范围溢出")?;
        ensure!(end <= spec.bytes, "模型读取范围越界");
        let mut stored = self.store.open_verified(shard_id)?;
        ensure!(stored.spec() == spec, "已存储 shard 与清单不一致");
        use std::io::Seek;
        stored.seek(std::io::SeekFrom::Start(offset))?;
        let mut bytes = vec![0; limit as usize];
        stored.read_exact(&mut bytes)?;
        Ok(ShardChunk {
            model_id: model_id.into(),
            shard_id: shard_id.into(),
            offset,
            bytes,
        })
    }

    pub fn remove(&self, model_id: &str) -> Result<()> {
        self.store.remove_manifest(model_id)?;
        Ok(())
    }
}

pub fn prefetch_stage(
    store: &ModelStore,
    source: &str,
    signed: &SignedManifest,
    selection: &StageSelection,
    mut fetch: impl FnMut(&str, &str, &str, u64, u32) -> Result<ShardChunk>,
) -> Result<StagePrefetch> {
    verify_manifest(signed)?;
    let encoded = serde_json::to_vec(signed)?;
    ensure!(
        encoded.len() <= MAX_CONTROL_MANIFEST_BYTES && encoded.len() <= MAX_MANIFEST_BYTES,
        "模型清单超过控制 RPC 上限"
    );
    let package = store.publish_manifest(signed)?;
    let selected = signed.manifest.stage_shards(selection)?;
    let mut report = StagePrefetch {
        requested: selected.iter().map(|spec| spec.id.clone()).collect(),
        resumed: Vec::new(),
        bytes: 0,
    };
    for spec in selected {
        let mut resume = store.resume_import(&spec)?;
        let initial_offset = resume.offset();
        if initial_offset > 0 && initial_offset < spec.bytes {
            report.resumed.push(spec.id.clone());
        }
        fetch_shard(source, package.id(), &spec, &mut resume, &mut fetch)?;
        report.bytes = report
            .bytes
            .checked_add(spec.bytes - initial_offset)
            .context("预拉取字节计数溢出")?;
        resume.finish()?;
    }
    Ok(report)
}

fn fetch_shard(
    source: &str,
    model_id: &str,
    spec: &ShardSpec,
    resume: &mut ResumeImport,
    fetch: &mut impl FnMut(&str, &str, &str, u64, u32) -> Result<ShardChunk>,
) -> Result<()> {
    while resume.offset() < spec.bytes {
        let offset = resume.offset();
        let limit = (spec.bytes - offset).min(u64::from(MAX_MODEL_SHARD_CHUNK)) as u32;
        let response = fetch(source, model_id, &spec.id, offset, limit)?;
        validate_chunk(response_identity(&response), model_id, spec, offset, limit)?;
        resume.push(&response.bytes)?;
    }
    Ok(())
}

fn response_identity(response: &ShardChunk) -> (&str, &str, u64, usize) {
    (
        &response.model_id,
        &response.shard_id,
        response.offset,
        response.bytes.len(),
    )
}

fn validate_chunk(
    identity: (&str, &str, u64, usize),
    model_id: &str,
    spec: &ShardSpec,
    offset: u64,
    limit: u32,
) -> Result<()> {
    let (response_model, response_shard, response_offset, bytes) = identity;
    ensure!(response_model == model_id, "远端响应的模型 ID 不匹配");
    ensure!(response_shard == spec.id, "远端响应的 shard ID 不匹配");
    ensure!(response_offset == offset, "远端响应的 offset 不匹配");
    ensure!(
        bytes > 0 && bytes <= limit as usize && bytes as u64 <= spec.bytes - offset,
        "远端模型 chunk 为空、超长或越界"
    );
    Ok(())
}
