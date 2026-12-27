//! 引擎构件的取回与落地（docs/18 §6.4）。
//!
//! 构件的**来源**由上层决定（随发布包分发，或经配对设备的内容寻址通道
//! 拉取）；本模块只负责「按登记的校验和取回、校验、原子落地」，与
//! `cet-model` 的分片预取同构：
//!
//! - 取块通过一个闭包完成，签名与 `prefetch_stage` 一致，方便复用同一套
//!   远程读取路径；
//! - 边取边算 BLAKE3，**先校验后发布**；校验失败不留下半成品；
//! - 目标是「仅创建」：已存在且内容一致视为成功（可重入），内容不一致
//!   直接拒绝，不覆盖。

use std::{
    io::Write,
    path::{Path, PathBuf},
};

use crate::{EngineArtifact, EngineError, Result};

/// 单次取块的字节上限（与模型分片一致，1 MiB）。
pub const MAX_CHUNK_BYTES: u32 = 1024 * 1024;
/// 一次分发允许的最大构件字节数。引擎二进制不该有 GB 级。
pub const MAX_ARTIFACT_BYTES: u64 = 512 * 1024 * 1024;

/// 取块结果：本块字节与构件总长（供调用方核对）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FetchedChunk {
    pub bytes: Vec<u8>,
    /// 构件总字节数；调用方必须与本地已收到的累计值一致。
    pub total_bytes: u64,
}

/// 分发结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Distribution {
    /// 落地的构件路径。
    pub path: PathBuf,
    pub bytes: u64,
    /// 是否已经存在且校验通过（没有重新写入）。
    pub reused: bool,
}

/// 把构件取回并落到 `target`。
///
/// `fetch(offset, limit) -> FetchedChunk` 每次返回至多 `limit` 字节；返回
/// 空块即视为提前结束（不足长度会报错，不会发布短文件）。
pub fn distribute(
    artifact: &EngineArtifact,
    target: &Path,
    mut fetch: impl FnMut(u64, u32) -> Result<FetchedChunk>,
) -> Result<Distribution> {
    artifact.validate()?;
    if target.exists() {
        // 已存在：内容一致就算成功，不一致必须拒绝——绝不覆盖别人校验过的构件。
        let existing = std::fs::read(target)
            .map_err(|error| EngineError::invalid(format!("读取既有构件失败：{error}")))?;
        let digest = blake3::hash(&existing).to_hex().to_string();
        if digest == artifact.checksum {
            return Ok(Distribution {
                path: target.to_path_buf(),
                bytes: existing.len() as u64,
                reused: true,
            });
        }
        return Err(EngineError::invalid(format!(
            "目标位置已有内容不同的构件（{}），拒绝覆盖；请先移除它",
            target.display()
        )));
    }
    if let Some(parent) = target.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|error| EngineError::invalid(format!("无法创建目标目录：{error}")))?;
    }
    // 半成品用固定后缀，失败时删除，避免下一次误当成完整构件。
    let temp = target.with_extension("cet-partial");
    let result = (|| -> Result<u64> {
        let mut file = std::fs::File::create(&temp)
            .map_err(|error| EngineError::invalid(format!("无法创建临时文件：{error}")))?;
        let mut hasher = blake3::Hasher::new();
        let mut total = 0u64;
        let mut expected_total: Option<u64> = None;
        loop {
            let chunk = fetch(total, MAX_CHUNK_BYTES)?;
            if chunk.bytes.is_empty() {
                break;
            }
            if chunk.bytes.len() > MAX_CHUNK_BYTES as usize {
                return Err(EngineError::invalid("取块超过单块上限"));
            }
            match expected_total {
                Some(expected) if expected != chunk.total_bytes => {
                    return Err(EngineError::invalid("取块期间构件总长发生变化，拒绝继续"));
                }
                Some(_) => {}
                None => {
                    if chunk.total_bytes > MAX_ARTIFACT_BYTES {
                        return Err(EngineError::invalid(format!(
                            "构件超过上限 {MAX_ARTIFACT_BYTES} 字节"
                        )));
                    }
                    expected_total = Some(chunk.total_bytes);
                }
            }
            total += chunk.bytes.len() as u64;
            if total > MAX_ARTIFACT_BYTES {
                return Err(EngineError::invalid("构件超过大小上限"));
            }
            hasher.update(&chunk.bytes);
            file.write_all(&chunk.bytes)
                .map_err(|error| EngineError::invalid(format!("写入构件失败：{error}")))?;
        }
        let expected = expected_total.unwrap_or(0);
        if total != expected {
            return Err(EngineError::invalid(format!(
                "构件长度不符：收到 {total} 字节，声明 {expected}"
            )));
        }
        let digest = hasher.finalize().to_hex().to_string();
        if digest != artifact.checksum {
            return Err(EngineError::invalid(format!(
                "构件校验失败：期望 {}，实际 {digest}",
                artifact.checksum
            )));
        }
        file.flush()
            .map_err(|error| EngineError::invalid(format!("刷新构件失败：{error}")))?;
        Ok(total)
    })();
    match result {
        Ok(bytes) => {
            // 仅创建式发布：目标在这一刻仍不存在才算成功。
            std::fs::rename(&temp, target)
                .map_err(|error| EngineError::invalid(format!("发布构件失败：{error}")))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(target, std::fs::Permissions::from_mode(0o700));
            }
            Ok(Distribution {
                path: target.to_path_buf(),
                bytes,
                reused: false,
            })
        }
        Err(error) => {
            let _ = std::fs::remove_file(&temp);
            Err(error)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn artifact(bytes: &[u8]) -> EngineArtifact {
        EngineArtifact {
            name: "provider".into(),
            version: "1.0.0".into(),
            abi: crate::REFERENCE_ENGINE_ABI.into(),
            checksum: blake3::hash(bytes).to_hex().to_string(),
            accelerated: false,
        }
    }

    /// 把 `source` 切成 `chunk` 字节的块供 fetch 使用。
    fn chunks(source: Vec<u8>, chunk: usize) -> impl FnMut(u64, u32) -> Result<FetchedChunk> {
        move |offset, limit| {
            let total = source.len() as u64;
            let start = offset as usize;
            if start >= source.len() {
                return Ok(FetchedChunk {
                    bytes: Vec::new(),
                    total_bytes: total,
                });
            }
            let end = (start + chunk.min(limit as usize)).min(source.len());
            Ok(FetchedChunk {
                bytes: source[start..end].to_vec(),
                total_bytes: total,
            })
        }
    }

    #[test]
    fn a_verified_artifact_lands_atomically() {
        let dir = tempfile::TempDir::new().unwrap();
        let payload = vec![7u8; 4096];
        let target = dir.path().join("cet-provider");
        let result =
            distribute(&artifact(&payload), &target, chunks(payload.clone(), 1024)).unwrap();
        assert!(!result.reused);
        assert_eq!(result.bytes, 4096);
        assert_eq!(std::fs::read(&target).unwrap(), payload);
        // 没有残留的半成品。
        assert!(!target.with_extension("cet-partial").exists());
    }

    #[test]
    fn a_checksum_mismatch_leaves_nothing_behind() {
        let dir = tempfile::TempDir::new().unwrap();
        let payload = vec![1u8; 2048];
        let mut tampered = payload.clone();
        tampered[100] ^= 0xFF;
        let target = dir.path().join("cet-provider");
        let error = distribute(&artifact(&payload), &target, chunks(tampered, 512)).unwrap_err();
        assert!(error.to_string().contains("校验失败"), "{error}");
        assert!(!target.exists(), "校验失败不能留下目标文件");
        assert!(
            !target.with_extension("cet-partial").exists(),
            "半成品必须清理"
        );
    }

    #[test]
    fn a_short_fetch_is_refused_instead_of_publishing_a_truncated_binary() {
        let dir = tempfile::TempDir::new().unwrap();
        let payload = vec![3u8; 1000];
        let target = dir.path().join("provider");
        let source = payload.clone();
        let error = distribute(&artifact(&payload), &target, move |offset, _limit| {
            // 少给一块：声明 1000 字节，只交付到 512。
            if offset >= 512 {
                return Ok(FetchedChunk {
                    bytes: Vec::new(),
                    total_bytes: source.len() as u64,
                });
            }
            Ok(FetchedChunk {
                bytes: source[..512].to_vec(),
                total_bytes: source.len() as u64,
            })
        })
        .unwrap_err();
        assert!(error.to_string().contains("长度不符"), "{error}");
        assert!(!target.exists());
    }

    #[test]
    fn an_existing_identical_artifact_is_reused_and_a_different_one_is_refused() {
        let dir = tempfile::TempDir::new().unwrap();
        let payload = b"engine-binary-v1".to_vec();
        let target = dir.path().join("provider");
        std::fs::write(&target, &payload).unwrap();

        let reused = distribute(&artifact(&payload), &target, chunks(payload.clone(), 64)).unwrap();
        assert!(reused.reused, "内容一致必须复用，不重写");

        let other = b"engine-binary-v2".to_vec();
        let error = distribute(&artifact(&other), &target, chunks(other, 64)).unwrap_err();
        assert!(error.to_string().contains("拒绝覆盖"), "{error}");
        assert_eq!(std::fs::read(&target).unwrap(), payload, "既有内容不能被动");
    }

    #[test]
    fn a_total_length_that_changes_mid_stream_is_refused() {
        let dir = tempfile::TempDir::new().unwrap();
        let payload = vec![9u8; 300];
        let target = dir.path().join("provider");
        let source = payload.clone();
        // 每块只给 100 字节，确保第二次取块时总长「变了」。
        let error = distribute(&artifact(&payload), &target, move |offset, _limit| {
            let total = if offset == 0 { 300 } else { 999 };
            let start = offset as usize;
            let end = (start + 100).min(source.len());
            Ok(FetchedChunk {
                bytes: source[start..end].to_vec(),
                total_bytes: total,
            })
        })
        .unwrap_err();
        assert!(error.to_string().contains("总长"), "{error}");
    }

    #[test]
    fn oversized_artifacts_are_refused_before_writing() {
        let dir = tempfile::TempDir::new().unwrap();
        let target = dir.path().join("provider");
        let error = distribute(&artifact(b"x"), &target, |_offset, _limit| {
            Ok(FetchedChunk {
                bytes: vec![0; 8],
                total_bytes: MAX_ARTIFACT_BYTES + 1,
            })
        })
        .unwrap_err();
        assert!(error.to_string().contains("超过上限"), "{error}");
        assert!(!target.exists());
    }

    #[test]
    fn a_bad_artifact_registration_is_refused_up_front() {
        let dir = tempfile::TempDir::new().unwrap();
        let mut bad = artifact(b"x");
        bad.checksum = "nope".into();
        let error = distribute(&bad, &dir.path().join("p"), chunks(b"x".to_vec(), 8)).unwrap_err();
        assert!(error.to_string().contains("64 位小写十六进制"), "{error}");
    }
}
