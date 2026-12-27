//! 引擎管理器（docs/18 §6.4）。
//!
//! 每台设备由 CET 管理自己的引擎构件：固定版本、固定校验和，放进私有目录。
//! 同一集群里的段必须使用兼容的 `engine_abi`；不兼容时由规划器排除该设备，
//! 并给出「需要更新到 vX」的可读原因。
//!
//! 本模块只做**登记与核对**，不负责下载或解压：构件来源（随发布包分发、
//! 或经配对设备的内容寻址通道拉取）由上层决定。这样管理器在单机上可测，
//! 也不会把网络或授权语义混进来。

use std::path::Path;

use crate::{EngineError, REFERENCE_ENGINE_ABI, Result};

/// 一个已登记的引擎构件。`checksum` 是构件的 BLAKE3 十六进制摘要，
/// 与 `cet-model` 使用同一套内容寻址约定。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineArtifact {
    /// 唯一名字（例如 `reference`、`metal`）。
    pub name: String,
    /// 面向用户的版本号，例如 `1.2.0`。
    pub version: String,
    /// 协议兼容标识；不同 ABI 的段不能拼进同一条流水线。
    pub abi: String,
    /// BLAKE3 十六进制摘要（64 位小写十六进制）。
    pub checksum: String,
    /// 是否是加速后端（供规划器按设备偏好选择）。
    pub accelerated: bool,
}

impl EngineArtifact {
    pub fn validate(&self) -> Result<()> {
        ensure_field(&self.name, "引擎名字", 64)?;
        ensure_field(&self.version, "引擎版本", 32)?;
        ensure_field(&self.abi, "engine_abi", 64)?;
        let checksum = self.checksum.as_str();
        if checksum.len() != 64
            || !checksum
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        {
            return Err(EngineError::invalid(
                "引擎校验和必须是 64 位小写十六进制 BLAKE3 摘要",
            ));
        }
        Ok(())
    }
}

fn ensure_field(value: &str, what: &str, max: usize) -> Result<()> {
    if value.trim().is_empty() || value.len() > max || value.chars().any(char::is_control) {
        return Err(EngineError::invalid(format!(
            "{what} 必须是 1..={max} 个可打印字符"
        )));
    }
    Ok(())
}

/// 引擎构件登记表。
#[derive(Debug, Clone, Default)]
pub struct EngineManager {
    artifacts: Vec<EngineArtifact>,
}

impl EngineManager {
    pub fn new() -> Self {
        Self::default()
    }

    /// 登记一个构件。重名或字段非法都拒绝，不静默覆盖。
    pub fn register(&mut self, artifact: EngineArtifact) -> Result<()> {
        artifact.validate()?;
        if self.artifacts.iter().any(|item| item.name == artifact.name) {
            return Err(EngineError::invalid(format!(
                "引擎名字重复：{}",
                artifact.name
            )));
        }
        self.artifacts.push(artifact);
        Ok(())
    }

    pub fn artifacts(&self) -> &[EngineArtifact] {
        &self.artifacts
    }

    /// 与给定 ABI 兼容的全部构件（精确匹配；ABI 不做前缀或版本区间猜测）。
    pub fn compatible(&self, abi: &str) -> Vec<&EngineArtifact> {
        self.artifacts
            .iter()
            .filter(|artifact| artifact.abi == abi)
            .collect()
    }

    /// 为一段挑选构件：先按 ABI 过滤，再按「是否要求加速」偏好；
    /// 同档里按登记顺序取第一个，保证确定性。
    pub fn select(&self, abi: &str, accelerated: bool) -> Option<&EngineArtifact> {
        let compatible = self.compatible(abi);
        compatible
            .iter()
            .find(|artifact| artifact.accelerated == accelerated)
            .or_else(|| compatible.first())
            .copied()
    }

    /// 核对磁盘上的构件与登记的摘要一致。构件被替换、截断或损坏都拒绝。
    pub fn verify(&self, name: &str, path: &Path) -> Result<()> {
        let artifact = self
            .artifacts
            .iter()
            .find(|item| item.name == name)
            .ok_or_else(|| EngineError::invalid(format!("未登记的引擎：{name}")))?;
        let bytes = std::fs::read(path)
            .map_err(|error| EngineError::invalid(format!("读取引擎构件失败：{error}")))?;
        let digest = blake3::hash(&bytes).to_hex().to_string();
        if digest != artifact.checksum {
            return Err(EngineError::invalid(format!(
                "引擎构件校验失败：期望 {}，实际 {digest}",
                artifact.checksum
            )));
        }
        Ok(())
    }
}

impl EngineManager {
    /// 取回并落地一个已登记的构件。校验和来自登记表，取块由调用方提供
    /// （内容寻址通道、发布包、本地文件都行）——管理器不关心来源。
    pub fn distribute(
        &self,
        name: &str,
        target: &Path,
        fetch: impl FnMut(u64, u32) -> Result<crate::FetchedChunk>,
    ) -> Result<crate::Distribution> {
        let artifact = self
            .artifacts
            .iter()
            .find(|item| item.name == name)
            .ok_or_else(|| EngineError::invalid(format!("未登记的引擎：{name}")))?;
        crate::distribute(artifact, target, fetch)
    }

    /// 落地并立即核对：分发成功即视为可执行，但仍要求调用方在启动前
    /// 用 `verify` 复核一次（防止落地后被替换）。
    pub fn distribute_and_verify(
        &self,
        name: &str,
        target: &Path,
        fetch: impl FnMut(u64, u32) -> Result<crate::FetchedChunk>,
    ) -> Result<crate::Distribution> {
        let distribution = self.distribute(name, target, fetch)?;
        self.verify(name, target)?;
        Ok(distribution)
    }
}

/// 段落拼接前的 ABI 握手：不一致时给出可直接展示的中文原因。
///
/// 参考引擎的 ABI 是 [`REFERENCE_ENGINE_ABI`]；远端提供者的 ABI 来自它自己的
/// 构件登记，不能由发起方转述。
pub fn ensure_abi_compatible(local: &str, remote: &str) -> Result<()> {
    if local == remote {
        return Ok(());
    }
    Err(EngineError::invalid(format!(
        "引擎 ABI 不兼容：本机 {local}，对端 {remote}；请把对端更新到与本机一致的版本"
    )))
}

/// 参考引擎在登记表里的标准条目（校验和由调用方按实际构件填写）。
pub fn reference_artifact(version: &str, checksum: impl Into<String>) -> EngineArtifact {
    EngineArtifact {
        name: "reference".into(),
        version: version.into(),
        abi: REFERENCE_ENGINE_ABI.into(),
        checksum: checksum.into(),
        accelerated: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn digest(byte: u8) -> String {
        format!("{byte:02x}").repeat(32)
    }

    fn artifact(name: &str, abi: &str, accelerated: bool) -> EngineArtifact {
        EngineArtifact {
            name: name.into(),
            version: "1.0.0".into(),
            abi: abi.into(),
            checksum: digest(0xab),
            accelerated,
        }
    }

    #[test]
    fn registration_rejects_bad_fields_and_duplicates() {
        let mut manager = EngineManager::new();
        manager
            .register(artifact("reference", REFERENCE_ENGINE_ABI, false))
            .unwrap();
        assert!(
            manager
                .register(artifact("reference", REFERENCE_ENGINE_ABI, false))
                .is_err()
        );

        let mut bad = artifact("x", REFERENCE_ENGINE_ABI, false);
        bad.checksum = "not-a-digest".into();
        assert!(manager.register(bad).is_err());

        let mut empty = artifact("y", REFERENCE_ENGINE_ABI, false);
        empty.name = "  ".into();
        assert!(manager.register(empty).is_err());
    }

    #[test]
    fn compatibility_is_an_exact_abi_match() {
        let mut manager = EngineManager::new();
        manager.register(artifact("a", "abi-1", false)).unwrap();
        manager.register(artifact("b", "abi-2", false)).unwrap();
        assert_eq!(manager.compatible("abi-1").len(), 1);
        assert!(manager.compatible("abi-1-beta").is_empty(), "不做前缀匹配");
        assert!(manager.compatible("ABI-1").is_empty(), "大小写敏感");
    }

    #[test]
    fn selection_prefers_the_requested_acceleration_and_is_deterministic() {
        let mut manager = EngineManager::new();
        manager.register(artifact("cpu", "abi-1", false)).unwrap();
        manager.register(artifact("gpu", "abi-1", true)).unwrap();
        assert_eq!(manager.select("abi-1", true).unwrap().name, "gpu");
        assert_eq!(manager.select("abi-1", false).unwrap().name, "cpu");
        // 没有加速构件时回落到同 ABI 的第一个，而不是返回 None。
        let mut cpu_only = EngineManager::new();
        cpu_only.register(artifact("cpu", "abi-1", false)).unwrap();
        assert_eq!(cpu_only.select("abi-1", true).unwrap().name, "cpu");
        assert!(manager.select("abi-9", true).is_none());
    }

    #[test]
    fn verification_catches_a_swapped_or_truncated_artifact() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("provider");
        std::fs::write(&path, b"engine-bytes").unwrap();
        let mut manager = EngineManager::new();
        manager
            .register(EngineArtifact {
                name: "provider".into(),
                version: "1.0.0".into(),
                abi: REFERENCE_ENGINE_ABI.into(),
                checksum: blake3::hash(b"engine-bytes").to_hex().to_string(),
                accelerated: false,
            })
            .unwrap();
        manager.verify("provider", &path).unwrap();

        std::fs::write(&path, b"engine-bytez").unwrap();
        let error = manager.verify("provider", &path).unwrap_err().to_string();
        assert!(error.contains("校验失败"), "{error}");

        let error = manager.verify("unknown", &path).unwrap_err().to_string();
        assert!(error.contains("未登记"), "{error}");
    }

    #[test]
    fn an_abi_mismatch_names_both_versions_and_asks_for_an_update() {
        ensure_abi_compatible("abi-1", "abi-1").unwrap();
        let error = ensure_abi_compatible("abi-1", "abi-2")
            .unwrap_err()
            .to_string();
        assert!(error.contains("abi-1") && error.contains("abi-2"));
        assert!(error.contains("更新"), "必须告诉用户怎么解决：{error}");
    }

    #[test]
    fn an_artifact_is_fetched_through_the_manager_and_then_verified() {
        let dir = tempfile::TempDir::new().unwrap();
        let payload = b"provider-binary-bytes".to_vec();
        let target = dir.path().join("cet-provider");
        let mut manager = EngineManager::new();
        manager
            .register(EngineArtifact {
                name: "provider".into(),
                version: "1.0.0".into(),
                abi: REFERENCE_ENGINE_ABI.into(),
                checksum: blake3::hash(&payload).to_hex().to_string(),
                accelerated: false,
            })
            .unwrap();

        let source = payload.clone();
        let distribution = manager
            .distribute_and_verify("provider", &target, move |offset, _limit| {
                let start = offset as usize;
                if start >= source.len() {
                    return Ok(crate::FetchedChunk {
                        bytes: Vec::new(),
                        total_bytes: source.len() as u64,
                    });
                }
                let end = (start + 7).min(source.len());
                Ok(crate::FetchedChunk {
                    bytes: source[start..end].to_vec(),
                    total_bytes: source.len() as u64,
                })
            })
            .unwrap();
        assert_eq!(distribution.bytes, payload.len() as u64);
        assert_eq!(std::fs::read(&target).unwrap(), payload);

        // 未登记的名字必须拒绝，不能「按校验和碰运气」。
        let error = manager
            .distribute("unknown", &dir.path().join("x"), |_, _| {
                Ok(crate::FetchedChunk {
                    bytes: Vec::new(),
                    total_bytes: 0,
                })
            })
            .unwrap_err()
            .to_string();
        assert!(error.contains("未登记"), "{error}");
    }

    #[test]
    fn the_reference_artifact_carries_the_reference_abi() {
        let artifact = reference_artifact("0.1.0", digest(1));
        artifact.validate().unwrap();
        assert_eq!(artifact.abi, REFERENCE_ENGINE_ABI);
        assert!(!artifact.accelerated);
    }
}
