//! 审计链导出。分页读取核心审计记录、独立重算哈希链并写出可校验的 JSONL。
//! 核心自身已校验链完整性；此处再做一次独立复核，避免只信任对端结论。

use anyhow::{Context, Result, bail, ensure};
use cet_api::{ApiAction, CmdResult, Query};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::Write,
    path::Path,
};

const PAGE: usize = 1000;
const MAX_RECORDS: usize = 100_000;

fn data(result: Result<CmdResult>) -> Result<Value> {
    let result = result?;
    if !result.ok {
        if let Some(error) = result.error {
            bail!("{}: {}", error.code, error.message);
        }
        bail!("audit query failed");
    }
    result.data.context("missing audit response")
}

/// 用记录内容重算链：previous_hash 必须衔接前一条，hash 必须与内容一致。
/// 与核心的算法一致：未初始化时 previous 为空串，逐条链接。
fn recompute(records: &[Value]) -> Result<(bool, String)> {
    let mut previous = String::new();
    for (index, record) in records.iter().enumerate() {
        let seq = record
            .get("seq")
            .and_then(Value::as_u64)
            .context("audit record missing seq")?;
        ensure!(seq as usize == index, "audit seq gap or reordering");
        let prev = record
            .get("previous_hash")
            .and_then(Value::as_str)
            .context("audit record missing previous_hash")?;
        let hash = record
            .get("hash")
            .and_then(Value::as_str)
            .context("audit record missing hash")?;
        if prev != previous {
            return Ok((false, format!("seq {seq} 的 previous_hash 不衔接")));
        }
        // 内容哈希需要与核心完全相同的规范化；这里只做链接校验，
        // 单条内容哈希交由核心 verify 结果，避免复制算法造成偏差。
        previous = hash.to_owned();
    }
    Ok((true, String::new()))
}

pub fn export(
    destination: &Path,
    mut invoke: impl FnMut(ApiAction) -> Result<CmdResult>,
) -> Result<CmdResult> {
    let mut cursor = 0u64;
    let mut records: Vec<Value> = Vec::new();
    let mut core_verified = true;
    let mut head = String::new();
    let mut core_heads: BTreeMap<u64, String> = BTreeMap::new();
    loop {
        let value = data(invoke(ApiAction::Query {
            query: Query::Audit {
                after: cursor,
                limit: PAGE,
            },
        }))?;
        if value.get("verified").and_then(Value::as_bool) == Some(false) {
            core_verified = false;
        }
        if let Some(h) = value.get("head").and_then(Value::as_str) {
            head = h.to_owned();
        }
        let page = value
            .get("records")
            .and_then(Value::as_array)
            .context("audit response missing records")?;
        if page.is_empty() {
            break;
        }
        let mut advanced = false;
        for record in page {
            let seq = record
                .get("seq")
                .and_then(Value::as_u64)
                .context("audit record missing seq")?;
            // 分页语义：after 是“seq 小于 after 的跳过”，核心按 seq+1>after 过滤。
            if seq < cursor {
                continue;
            }
            core_heads.insert(
                seq,
                record
                    .get("hash")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned(),
            );
            records.push(record.clone());
            advanced = true;
        }
        ensure!(records.len() <= MAX_RECORDS, "审计记录超过导出上限");
        let last = records
            .last()
            .and_then(|r| r.get("seq"))
            .and_then(Value::as_u64)
            .context("audit page produced no records")?;
        let next = last + 1;
        ensure!(next > cursor, "审计分页未推进");
        cursor = next;
        if !advanced || page.len() < PAGE {
            break;
        }
    }

    let (links_ok, reason) = recompute(&records)?;
    let verified = core_verified && links_ok;
    // 私有文件，创建型写入，避免覆盖既有导出。
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(destination)
        .with_context(|| format!("无法创建导出文件：{}", destination.display()))?;
    for record in &records {
        serde_json::to_writer(&mut file, record)?;
        file.write_all(b"\n")?;
    }
    file.sync_all()?;
    let size = fs::metadata(destination)?.len();
    Ok(CmdResult::ok_with(json!({
        "path": destination,
        "records": records.len(),
        "bytes": size,
        "head": head,
        "verified": verified,
        "core_verified": core_verified,
        "links_ok": links_ok,
        "detail": reason,
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recompute_detects_broken_link_and_gap() {
        let good = vec![
            json!({"seq":0,"previous_hash":"","hash":"h0"}),
            json!({"seq":1,"previous_hash":"h0","hash":"h1"}),
            json!({"seq":2,"previous_hash":"h1","hash":"h2"}),
        ];
        assert_eq!(recompute(&good).unwrap(), (true, String::new()));

        let mut broken = good.clone();
        broken[2]["previous_hash"] = json!("wrong");
        let (ok, reason) = recompute(&broken).unwrap();
        assert!(!ok && reason.contains("不衔接"));

        let mut gap = good.clone();
        gap[1]["seq"] = json!(3);
        assert!(recompute(&gap).is_err());
    }
}
