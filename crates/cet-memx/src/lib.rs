//! Lending memory to a paired device, as encrypted blocks.
//!
//! The owner splits data into blocks, encrypts each one with a key that stays on the owner's
//! machine, and stores it on a lender. The lender keeps ciphertext only, within a byte quota
//! it was configured with, and sees only block ids and sizes. Blocks can be lost if a lender
//! goes away, so the pool can keep replicas and reads check every block against a hash the
//! owner recorded. This is application-level memory: data is moved on purpose, not swapped
//! transparently by the operating system.

pub mod envelope;
pub mod kv;
pub mod lender;
pub mod pool;
pub mod service;
pub mod wire;

pub use cet_net::MEMX_ALPN;
pub use envelope::Key;
pub use kv::RemoteKvSpill;
pub use lender::{Lender, MAX_BLOCK_BYTES};
pub use pool::{BlockRef, DEFAULT_CHUNK_BYTES, Peer, PeerStat, RemotePool};
pub use service::{apply, lender_service, mesh_call};
