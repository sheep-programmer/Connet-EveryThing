use crate::{
    MAX_MANIFEST_BYTES, ModelError, ModelStore, Result, SignedManifest, UnsignedManifest,
    store::{atomic_write, create_private_dir},
    verify_manifest,
};
use cet_plan::ModelDescriptor;
use std::{fs::File, io::Read};

pub struct ModelPackage {
    id: String,
    signed: SignedManifest,
    store: ModelStore,
}

pub fn import_package(
    store: &ModelStore,
    signed: SignedManifest,
    mut shard_source: impl FnMut(&crate::ShardSpec) -> Result<Vec<u8>>,
) -> Result<ModelPackage> {
    verify_manifest(&signed)?;
    for spec in &signed.manifest.shards {
        let bytes = shard_source(spec)?;
        if bytes.len() as u64 != spec.bytes {
            return Err(ModelError::invalid("shard source returned the wrong size"));
        }
        store
            .import_shard(spec, bytes.chunks(1024 * 1024))
            .map_err(|error| ModelError::invalid(error.to_string()))?;
    }
    store.publish_manifest(&signed)
}

impl ModelStore {
    pub fn publish_manifest(&self, signed: &SignedManifest) -> Result<ModelPackage> {
        verify_manifest(signed)?;
        let encoded =
            serde_json::to_vec(signed).map_err(|error| ModelError::invalid(error.to_string()))?;
        let id = blake3::hash(&encoded).to_hex().to_string();
        create_private_dir(&self.root().join("manifests"))?;
        atomic_write(
            &self.root().join("manifests").join(format!("{id}.json")),
            &encoded,
        )
        .map_err(|error| ModelError::invalid(format!("manifest publication failed: {error}")))?;
        self.retain_manifest(&id)?;
        Ok(ModelPackage {
            id,
            signed: signed.clone(),
            store: self.clone(),
        })
    }
}

impl ModelPackage {
    pub fn open(store: &ModelStore, id: &str) -> Result<Self> {
        let signed = read_manifest(store, id)?;
        store.retain_manifest(id)?;
        Ok(Self {
            id: id.into(),
            signed,
            store: store.clone(),
        })
    }
    pub fn id(&self) -> &str {
        &self.id
    }
    pub fn manifest(&self) -> &UnsignedManifest {
        &self.signed.manifest
    }
    pub fn signed_manifest(&self) -> &SignedManifest {
        &self.signed
    }
    pub fn store(&self) -> &ModelStore {
        &self.store
    }
    pub fn descriptor(&self) -> Result<ModelDescriptor> {
        self.signed.manifest.descriptor()
    }
    pub fn verify_available(&self) -> Result<()> {
        verify_manifest(&self.signed)?;
        for spec in &self.signed.manifest.shards {
            let stored = self.store.open_verified(&spec.id)?;
            if stored.spec() != spec {
                return Err(ModelError::invalid(
                    "stored shard does not match the manifest",
                ));
            }
        }
        Ok(())
    }
}

impl Drop for ModelPackage {
    fn drop(&mut self) {
        let _ = self.store.release_manifest(&self.id);
    }
}

pub(crate) fn read_manifest(store: &ModelStore, id: &str) -> Result<SignedManifest> {
    crate::store::validate_id(id)?;
    let path = store.root().join("manifests").join(format!("{id}.json"));
    let mut encoded = Vec::new();
    File::open(path)
        .map_err(|error| ModelError::invalid(error.to_string()))?
        .take(MAX_MANIFEST_BYTES as u64 + 4096)
        .read_to_end(&mut encoded)
        .map_err(|error| ModelError::invalid(error.to_string()))?;
    if blake3::hash(&encoded).to_hex().as_str() != id {
        return Err(ModelError::invalid(
            "model package ID does not match its contents",
        ));
    }
    let signed: SignedManifest = serde_json::from_slice(&encoded)
        .map_err(|error| ModelError::invalid(format!("invalid stored manifest: {error}")))?;
    verify_manifest(&signed)?;
    Ok(signed)
}
