//! Owner-selected directory handles for the local access desk. RPC clients
//! only see aliases. Paths and scope management never cross the HTTP boundary.
use anyhow::{Context, Result, ensure};
use cet_pod::Volume;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::Path,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
};

struct Scope {
    volume: Volume,
    create: bool,
}
type Registry = Mutex<BTreeMap<u64, Arc<Scope>>>;
static SCOPES: OnceLock<Registry> = OnceLock::new();
static NEXT: AtomicU64 = AtomicU64::new(1);
fn registry() -> &'static Registry {
    SCOPES.get_or_init(Default::default)
}

fn visible(path: &str) -> bool {
    if path.is_empty() {
        return true;
    }
    path.len() <= 1024
        && path.split('/').all(|part| {
            let lower = part.to_lowercase();
            !part.is_empty()
                && !part.trim_start().starts_with('.')
                && !part.ends_with([' ', '.'])
                && !part
                    .chars()
                    .any(|c| c.is_control() || matches!(c, ':' | '\\'))
                && ![
                    "id_rsa",
                    "id_ed25519",
                    "id_ecdsa",
                    "id_dsa",
                    "credentials",
                    "credentials.json",
                    "secrets.json",
                    "passwords",
                    "state.db",
                    "library.json",
                    "settings.json",
                    "authorized_keys",
                    "known_hosts",
                    "keychain",
                    "private",
                    "secrets",
                    "node_modules",
                    "target",
                    "build",
                ]
                .contains(&lower.as_str())
                && ![
                    ".pem",
                    ".key",
                    ".token",
                    ".p12",
                    ".pfx",
                    ".kdbx",
                    ".ppk",
                    ".keystore",
                    ".jks",
                    ".env",
                    ".db",
                    ".sqlite",
                    ".sqlite3",
                    ".cast",
                ]
                .iter()
                .any(|ext| lower.ends_with(ext))
        })
}
fn run(args: &Value) -> Result<Value> {
    let op = args["op"].as_str().context("operation")?;
    if op == "open" {
        let root = Path::new(args["root"].as_str().context("root")?);
        ensure!(
            root.is_absolute()
                && root.is_dir()
                && !root.is_symlink()
                && root.canonicalize()?.parent().is_some(),
            "root"
        );
        let scope = Arc::new(Scope {
            volume: Volume::open(root)?,
            create: args["create"] == true,
        });
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let mut all = registry().lock().map_err(|_| anyhow::anyhow!("busy"))?;
        ensure!(all.len() < 32, "too many");
        all.insert(id, scope);
        return Ok(json!(id));
    }
    let id = args["handle"].as_u64().context("id")?;
    if op == "close" {
        registry()
            .lock()
            .map_err(|_| anyhow::anyhow!("busy"))?
            .remove(&id);
        return Ok(Value::Null);
    }
    let scope = registry()
        .lock()
        .map_err(|_| anyhow::anyhow!("busy"))?
        .get(&id)
        .cloned()
        .context("expired")?;
    let path = args["path"].as_str().context("path")?;
    ensure!(visible(path), "denied");
    let v = &scope.volume;
    match op {
        "read" => Ok(json!(v.read_workspace(path)?)),
        "list" => {
            let mut rows = Vec::new();
            for e in v.list_workspace(path)? {
                if visible(&e.name) {
                    rows.push(json!({"name":e.name,"directory":e.directory,"bytes":e.bytes}));
                }
            }
            ensure!(rows.len() <= 2048, "large");
            Ok(Value::Array(rows))
        }
        "create" if scope.create => {
            let content = args["content"].as_str().context("content")?;
            v.write(path, content, 2 * 1024 * 1024 * 1024)?;
            Ok(json!({"created":true,"bytes":content.len()}))
        }
        "mkdir" if scope.create => {
            v.mkdir(path)?;
            Ok(json!({"created":true}))
        }
        _ => anyhow::bail!("denied"),
    }
}

/// # Safety
/// The application passes a NUL-terminated UTF-8 JSON request and frees the
/// returned string with cet_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_workspace_scope(
    input: *const std::ffi::c_char,
) -> *mut std::ffi::c_char {
    crate::guarded(|| {
        let request = unsafe { crate::read_str(input) }
            .filter(|s| s.len() <= 1024 * 1024)
            .and_then(|s| serde_json::from_str::<Value>(s).ok());
        match request.and_then(|v| run(&v).ok()) {
            Some(value) => json!({"ok":true,"data":value}).to_string(),
            None => json!({"ok":false,"error":"路径、文件大小或访问权限不允许此操作"}).to_string(),
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn owner_scope_is_revocable_and_confined() {
        let d = tempfile::tempdir().unwrap();
        let id = run(&json!({"op":"open","root":d.path(),"create":true})).unwrap();
        let call =
            |op: &str, p: &str| run(&json!({"op":op,"handle":id,"path":p,"content":"hello"}));
        assert!(call("create", "ok.txt").is_ok());
        assert!(call("create", "ok.txt").is_err());
        assert_eq!(call("read", "ok.txt").unwrap(), "hello");
        for path in [
            "../outside",
            "/tmp/test",
            ".env",
            ".git/config",
            "x.PEM",
            "owner.token",
            "x\\foo",
            "a/./b",
        ] {
            assert!(call("create", path).is_err(), "{path}");
        }
        let readonly = run(&json!({"op":"open","root":d.path()})).unwrap();
        assert!(run(&json!({"handle":readonly,"op":"mkdir","path":"no"})).is_err());
        run(&json!({"handle":readonly,"op":"close"})).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(d.path().join("ok.txt"), d.path().join("link")).unwrap();
            assert!(call("read", "link").is_err());
            assert!(call("list", "").is_ok());
            std::fs::hard_link(d.path().join("ok.txt"), d.path().join("alias")).unwrap();
            assert!(call("read", "alias").is_err());
        }
        call("close", "").unwrap();
        assert!(call("read", "ok.txt").is_err());
    }
}
