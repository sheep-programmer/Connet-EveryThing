mod cache;
mod manifest;
mod package;
mod safetensors;
mod store;
mod types;

pub use cache::*;
pub use manifest::*;
pub use package::*;
pub use safetensors::*;
pub use store::*;
pub use types::*;

pub const MANIFEST_DOMAIN: &[u8] = b"cet-model-manifest-v1\0";
pub const MAX_LAYERS: u32 = 512;
pub const MAX_HIDDEN_SIZE: u32 = 131_072;
pub const MAX_VOCAB_SIZE: u32 = 1_000_000;
pub const MAX_TENSORS: usize = 4096;
pub const MAX_MANIFEST_BYTES: usize = 64 * 1024 * 1024;
pub const QUANT_BLOCK: usize = 32;
