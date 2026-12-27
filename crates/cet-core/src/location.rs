//! 高危目录判定（docs/05 2.1 与 2.2）。
//!
//! 这是权威实现：界面里有一份同样规则的演示版用来即时反馈，
//! 但创建 Pod 时以这里的结果为准。
//!
//! 目前覆盖：规范化、根目录、主目录、系统目录、凭据与隐私目录、云同步目录。
//! 之后补：符号链接 / 挂载点 / 剩余空间 / 权限检查（需要访问真实文件系统）。

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CheckItem {
    pub ok: bool,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationCheck {
    pub ok: bool,
    pub items: Vec<CheckItem>,
}

impl LocationCheck {
    /// 没通过的检查项，拼成一句话。
    pub fn failure_summary(&self) -> String {
        let reasons: Vec<&str> = self
            .items
            .iter()
            .filter(|i| !i.ok)
            .map(|i| i.hint.as_deref().unwrap_or(i.label.as_str()))
            .collect();
        reasons.join("；")
    }
}

const SENSITIVE: &[&str] = &[
    ".ssh",
    ".gnupg",
    ".aws",
    ".azure",
    ".kube",
    ".docker",
    ".config",
    ".password-store",
    "library",
    "appdata",
    "keychains",
];

const SYSTEM_ROOTS: &[&str] = &[
    "/system",
    "/library",
    "/usr",
    "/bin",
    "/sbin",
    "/etc",
    "/var",
    "/private",
    "/applications",
    "/boot",
    "/dev",
    "/proc",
    "/sys",
    "/root",
    "/opt",
    "c:/windows",
    "c:/program files",
    "c:/programdata",
];

const CLOUD: &[&str] = &[
    "icloud",
    "onedrive",
    "dropbox",
    "google drive",
    "googledrive",
    "坚果云",
    "nutstore",
    "mobile documents",
];

fn is_drive_root(p: &str) -> bool {
    let b = p.as_bytes();
    (b.len() == 2 || (b.len() == 3 && b[2] == b'/')) && b[0].is_ascii_alphabetic() && b[1] == b':'
}

fn is_home(p: &str, lower: &str) -> bool {
    if p == "~" || p == "~/" {
        return true;
    }
    let segs: Vec<&str> = lower.split('/').filter(|s| !s.is_empty()).collect();
    // /Users/<name>  /home/<name>  c:/users/<name>
    match segs.as_slice() {
        ["users" | "home", _] => lower.starts_with('/'),
        [drive, "users", _] => drive.len() == 2 && drive.ends_with(':'),
        _ => false,
    }
}

/// 检查一个「父位置」能不能用来创建 Pod。
pub fn check_location(raw: &str) -> LocationCheck {
    let p = raw.trim().replace('\\', "/");
    if p.is_empty() {
        return LocationCheck {
            ok: false,
            items: vec![CheckItem {
                ok: false,
                label: "请选择一个位置".into(),
                hint: None,
            }],
        };
    }
    let lower = p.to_lowercase();
    let segs: Vec<&str> = lower.split('/').filter(|s| !s.is_empty()).collect();

    let has_dots = segs.contains(&"..");
    let is_root = p == "/" || is_drive_root(&p);
    let home = is_home(&p, &lower);
    let in_system = SYSTEM_ROOTS
        .iter()
        .any(|r| lower == *r || lower.starts_with(&format!("{r}/")));
    let touches_sensitive = segs.iter().any(|s| SENSITIVE.contains(s));
    let in_cloud = CLOUD.iter().any(|c| lower.contains(c));

    let item = |ok: bool, label: &str, hint: &str| CheckItem {
        ok,
        label: label.to_string(),
        hint: if ok { None } else { Some(hint.to_string()) },
    };

    let items = vec![
        item(!has_dots, "路径已规范化", "不允许包含 .."),
        item(
            !is_root,
            "不是磁盘根目录",
            "不能选整个磁盘，请选一个父目录，Pod 会在其中新建专用文件夹",
        ),
        item(
            !home,
            "不是用户主目录本身",
            "不能直接选主目录；可以选主目录下的 CET-Pods",
        ),
        item(
            !in_system,
            "不在系统目录内",
            "系统与程序目录在内置黑名单中，且不可移除",
        ),
        item(
            !touches_sensitive,
            "不含凭据或隐私目录",
            "命中 .ssh / .aws / Library / AppData 等高危目录",
        ),
        item(
            !in_cloud,
            "不在云同步目录内",
            "会被同步外传，还可能损坏磁盘镜像",
        ),
    ];
    LocationCheck {
        ok: items.iter().all(|i| i.ok),
        items,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_dangerous_locations() {
        for bad in [
            "/",
            "C:\\",
            "c:/",
            "~",
            "/Users/demo",
            "/home/demo/",
            "C:\\Users\\demo",
            "/etc",
            "/usr/local",
            "~/.ssh",
            "/Users/a/Library/x",
            "D:\\OneDrive\\pods",
            "~/Library/Mobile Documents/x",
            "../x",
            "/data/../etc",
            "",
            "   ",
        ] {
            assert!(!check_location(bad).ok, "应当拒绝: {bad:?}");
        }
    }

    #[test]
    fn accepts_dedicated_locations() {
        for good in [
            "~/CET-Pods",
            "/Volumes/Data",
            "D:\\CET-Pods",
            "/mnt/data/pods",
            "/Users/demo/CET-Pods",
        ] {
            assert!(check_location(good).ok, "应当放行: {good:?}");
        }
    }

    #[test]
    fn summary_lists_only_failures() {
        let c = check_location("/etc");
        assert!(!c.ok);
        let s = c.failure_summary();
        assert!(s.contains("系统与程序目录"));
        assert!(!s.contains("云同步"));
    }
}
