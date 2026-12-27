//! Single-writer SQLite state and audit commits. Errors are propagated, never replaced by demo data.
use anyhow::{Context, Result, ensure};
use cet_audit::{AuditLog, AuditRecord};
use fs2::FileExt;
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Serialize, de::DeserializeOwned};
use std::{
    fs::{self, File, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
};

/// 超过这个条数就把最老的四分之一移到归档文件，运行时不会因为审计写满
/// 而整体拒绝服务。
const AUDIT_CAP: u64 = 100_000;
const AUDIT_KEEP: u64 = 75_000;

pub struct Store {
    db: Connection,
    _lock: File,
    archive: PathBuf,
}
/// A flock belongs to the open file description, not to this handle. A child process that another
/// thread is starting (between `fork` and `exec`) holds a copy of every open descriptor, so merely
/// closing the file would leave the lock held until that child executes. Unlocking explicitly
/// releases it for every copy at once.
impl Drop for Store {
    fn drop(&mut self) {
        let _ = FileExt::unlock(&self._lock);
    }
}

impl Store {
    pub fn open(root: &Path) -> Result<Self> {
        fs::create_dir_all(root)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(root, fs::Permissions::from_mode(0o700))?;
        }
        for name in ["runtime.lock", "state.db", "state.db-wal", "state.db-shm"] {
            if let Ok(meta) = fs::symlink_metadata(root.join(name)) {
                ensure!(
                    meta.is_file() && !meta.file_type().is_symlink(),
                    "runtime files must be regular files"
                );
            }
        }
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(root.join("runtime.lock"))?;
        lock.try_lock_exclusive()
            .context("another CET runtime already owns this data directory")?;
        let db = Connection::open(root.join("state.db"))?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "FULL")?;
        let version: u32 = db.pragma_query_value(None, "user_version", |row| row.get(0))?;
        ensure!(version <= 1, "database schema is newer than this runtime");
        db.execute_batch("CREATE TABLE IF NOT EXISTS state(id INTEGER PRIMARY KEY CHECK(id=1), json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS audit(seq INTEGER PRIMARY KEY, json TEXT NOT NULL);
            PRAGMA user_version=1;")?;
        Ok(Self {
            db,
            _lock: lock,
            archive: root.join("audit-archive.jsonl"),
        })
    }
    pub fn load<T: DeserializeOwned>(&self) -> Result<Option<T>> {
        let text: Option<String> = self
            .db
            .query_row("SELECT json FROM state WHERE id=1", [], |row| row.get(0))
            .optional()?;
        text.map(|s| serde_json::from_str(&s).context("invalid persisted runtime state"))
            .transpose()
    }
    pub fn load_audit(&self) -> Result<AuditLog> {
        let count: u64 = self
            .db
            .query_row("SELECT count(*) FROM audit", [], |r| r.get(0))?;
        ensure!(
            count <= AUDIT_CAP,
            "audit capacity exceeded; archive is inconsistent"
        );
        let mut stmt = self.db.prepare("SELECT json FROM audit ORDER BY seq")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        let mut records = Vec::new();
        for row in rows {
            records.push(serde_json::from_str::<AuditRecord>(&row?)?);
        }
        let last_hash = records.last().map(|r| r.hash.clone()).unwrap_or_default();
        let log: AuditLog =
            serde_json::from_value(serde_json::json!({"records":records,"last_hash":last_hash}))?;
        ensure!(log.verify(), "audit hash chain verification failed");
        Ok(log)
    }
    /// State and the newest audit entry become durable in one SQLite transaction.
    pub fn commit<T: Serialize>(&mut self, state: &T, record: &AuditRecord) -> Result<()> {
        let text = serde_json::to_string(state)?;
        let entry = serde_json::to_string(record)?;
        let tx = self.db.transaction()?;
        let last: Option<u64> = tx.query_row("SELECT max(seq) FROM audit", [], |r| r.get(0))?;
        let next = last.map(|seq| seq + 1).unwrap_or(0);
        ensure!(next == record.seq, "audit sequence conflict");
        let count: u64 = tx.query_row("SELECT count(*) FROM audit", [], |r| r.get(0))?;
        if count >= AUDIT_CAP {
            // 归档最旧的 AUDIT_CAP - AUDIT_KEEP 条，再继续写入。审计链在
            // 归档点之后仍然可以逐条校验。
            let cut: u64 = count - AUDIT_KEEP;
            let cutoff: u64 = tx.query_row(
                "SELECT seq FROM audit ORDER BY seq LIMIT 1 OFFSET ?1",
                [cut],
                |r| r.get(0),
            )?;
            let mut stmt = tx.prepare("SELECT json FROM audit WHERE seq < ?1 ORDER BY seq")?;
            let rows = stmt.query_map([cutoff], |r| r.get::<_, String>(0))?;
            let mut file = OpenOptions::new()
                .create(true)
                .append(true)
                .open(&self.archive)
                .context("open audit archive")?;
            for row in rows {
                writeln!(file, "{}", row?)?;
            }
            file.sync_all()?;
            drop(stmt);
            tx.execute("DELETE FROM audit WHERE seq < ?1", [cutoff])?;
        }
        tx.execute(
            "INSERT INTO audit(seq,json) VALUES(?1,?2)",
            params![record.seq, entry],
        )?;
        tx.execute("INSERT INTO state(id,json) VALUES(1,?1) ON CONFLICT(id) DO UPDATE SET json=excluded.json",[text])?;
        tx.commit()?;
        Ok(())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn transaction_restart_lock_and_tamper() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = Store::open(dir.path()).unwrap();
        assert!(Store::open(dir.path()).is_err());
        let mut log = AuditLog::default();
        let rec = log.append(0, "owner", "create", "l3", "ok", serde_json::json!({}));
        store.commit(&42, rec).unwrap();
        assert!(store.commit(&43, rec).is_err());
        assert_eq!(store.load::<u32>().unwrap(), Some(42));
        drop(store);
        let store = Store::open(dir.path()).unwrap();
        assert!(store.load_audit().unwrap().verify());
        store
            .db
            .execute("UPDATE audit SET json=replace(json,'create','tamper')", [])
            .unwrap();
        assert!(store.load_audit().is_err());
    }
}

#[cfg(test)]
mod lock_tests {
    use super::*;

    #[test]
    fn a_second_owner_is_refused_at_once() {
        let dir = tempfile::tempdir().unwrap();
        let _first = Store::open(dir.path()).unwrap();
        let started = std::time::Instant::now();
        let error = Store::open(dir.path())
            .err()
            .expect("second open must fail");
        assert!(format!("{error:#}").contains("already owns"), "{error:#}");
        assert!(started.elapsed() < std::time::Duration::from_secs(1));
    }

    #[test]
    fn a_released_lock_is_taken_without_waiting() {
        let dir = tempfile::tempdir().unwrap();
        drop(Store::open(dir.path()).unwrap());
        let started = std::time::Instant::now();
        drop(Store::open(dir.path()).unwrap());
        assert!(started.elapsed() < std::time::Duration::from_secs(1));
    }
}
