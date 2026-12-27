//! 可验证的本地审计链。
//!
//! 每条记录都绑定前一条摘要。日志内容可以公开给 UI 或 MCP 查询，
//! 但调用方应只把脱敏后的参数放入 `details`。

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AuditRecord {
    pub seq: u64,
    pub at_ms: i64,
    pub actor: String,
    pub operation: String,
    pub risk: String,
    pub outcome: String,
    #[serde(default)]
    pub details: serde_json::Value,
    pub previous_hash: String,
    pub hash: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AuditLog {
    records: Vec<AuditRecord>,
    last_hash: String,
}

impl AuditLog {
    pub fn records(&self) -> &[AuditRecord] {
        &self.records
    }

    pub fn last_hash(&self) -> &str {
        &self.last_hash
    }

    /// Discard an uncommitted tail after a failed storage transaction.
    pub fn rollback_last(&mut self) {
        if let Some(record) = self.records.pop() {
            self.last_hash = record.previous_hash;
        }
    }

    pub fn append(
        &mut self,
        at_ms: i64,
        actor: impl Into<String>,
        operation: impl Into<String>,
        risk: impl Into<String>,
        outcome: impl Into<String>,
        details: serde_json::Value,
    ) -> &AuditRecord {
        let mut record = AuditRecord {
            // 审计日志可以从归档点之后继续：序号跟着最后一条走，而不是
            // 跟着内存里的条数走。
            seq: self.records.last().map(|r| r.seq + 1).unwrap_or(0),
            at_ms,
            actor: actor.into(),
            operation: operation.into(),
            risk: risk.into(),
            outcome: outcome.into(),
            details,
            previous_hash: self.last_hash.clone(),
            hash: String::new(),
        };
        record.hash = hash_record(&record);
        self.last_hash = record.hash.clone();
        self.records.push(record);
        self.records.last().expect("刚刚插入审计记录")
    }

    pub fn verify(&self) -> bool {
        // 第一段可能已被归档；它携带的前一条摘要就是新的锚点。之后每条
        // 仍然必须与上一条严格衔接。
        let mut previous = self
            .records
            .first()
            .map(|r| r.previous_hash.clone())
            .unwrap_or_default();
        for record in &self.records {
            if record.previous_hash != previous || record.hash != hash_record(record) {
                return false;
            }
            previous = record.hash.clone();
        }
        self.last_hash == previous
    }
}

fn hash_record(record: &AuditRecord) -> String {
    let mut unsigned = record.clone();
    unsigned.hash.clear();
    let bytes = serde_json::to_vec(&unsigned).expect("审计记录可序列化");
    blake3::hash(&bytes).to_hex().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_archived_prefix_keeps_the_remaining_chain_verifiable() {
        let mut log = AuditLog::default();
        for i in 0..4 {
            log.append(i, "owner", "op", "l1", "ok", serde_json::json!({}));
        }
        let mut loaded = AuditLog {
            records: log.records()[2..].to_vec(),
            last_hash: log.last_hash().to_owned(),
        };
        assert!(loaded.verify());
        assert_eq!(
            loaded
                .append(9, "owner", "next", "l1", "ok", serde_json::json!({}))
                .seq,
            4
        );
    }

    #[test]
    fn hash_chain_detects_tampering() {
        let mut log = AuditLog::default();
        log.append(
            1,
            "owner",
            "pod.create",
            "l3",
            "ok",
            serde_json::json!({"pod": "a"}),
        );
        log.append(2, "owner", "pod.pause", "l1", "ok", serde_json::json!({}));
        assert!(log.verify());
        log.rollback_last();
        assert!(log.verify());
        assert_eq!(log.records().len(), 1);
        assert_eq!(
            log.append(3, "owner", "retry", "l1", "ok", serde_json::json!({}))
                .seq,
            1
        );
        assert!(log.verify());
        log.records[0].outcome = "changed".into();
        assert!(!log.verify());
    }
}
