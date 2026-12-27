//! Deterministic reference execution for CET model stages.

mod attention;
#[cfg(unix)]
mod client;
mod compress;
mod conformance;
mod distribute;
mod engine;
mod error;
mod host;
mod kv;
mod layer;
mod manager;
mod ops;
mod provider;
mod reference;
mod sampler;
mod tensor;
mod transport;
mod weights;

pub use attention::*;
#[cfg(unix)]
pub use client::{
    PROVIDER_ENGINE_ABI, ProviderClient, ProviderEngine, ProviderSupervisor, READY_TIMEOUT,
};
pub use compress::{
    CompressedActivation, CompressedBlock, CompressionGate, ErrorReport, MAX_ACTIVATION_ELEMENTS,
    MAX_BLOCK_ELEMENTS, compress, decompress, error_of,
};
pub use conformance::*;
pub use distribute::{Distribution, FetchedChunk, MAX_ARTIFACT_BYTES, MAX_CHUNK_BYTES, distribute};
pub use engine::*;
pub use engine::{MAX_BATCH_SEQUENCES, MAX_BATCH_TOKENS, REFERENCE_ENGINE_ABI};
pub use error::*;
pub use host::ProviderHost;
pub use kv::*;
pub use layer::*;
pub use manager::{EngineArtifact, EngineManager, ensure_abi_compatible, reference_artifact};
pub use ops::*;
pub use provider::{
    BatchWire, PROVIDER_PROTOCOL, ProviderRequest, ProviderResponse, SequenceWire, check_f32_blob,
    parse_request, parse_response, socket_path,
};
pub use reference::argmax;
pub use sampler::{SamplerParams, sample};
pub use tensor::*;
#[cfg(unix)]
pub use transport::unix::{ProviderListener, connect};
pub use transport::{
    FRAME_HEADER_BYTES, MAX_BLOB_BYTES, call, read_frame, serve_connection, write_frame,
};
pub use weights::{StageWeights, Weight};
