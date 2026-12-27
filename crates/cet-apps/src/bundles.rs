//! Finding installed apps by reading `.app` bundles directly. The scan is plain
//! file parsing, so it runs on every platform and is tested everywhere.

use super::{AppEntry, MAX_APPS, validate_bundle_id};

/// Largest Info.plist read during a scan. Real ones are a few kilobytes.
const MAX_INFO_PLIST_BYTES: u64 = 1024 * 1024;

/// Scan `.app` bundles in the given directories. Helper apps that never show a
/// window (`LSBackgroundOnly`) are left out; duplicates keep the first copy seen.
pub(crate) fn scan_bundles(dirs: &[std::path::PathBuf]) -> Vec<AppEntry> {
    let mut apps: Vec<AppEntry> = Vec::new();
    for dir in dirs {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("app") {
                continue;
            }
            let Some(app) = read_bundle(&path) else {
                continue;
            };
            if apps.iter().all(|known| known.bundle_id != app.bundle_id) {
                apps.push(app);
            }
            if apps.len() >= MAX_APPS {
                return sorted(apps);
            }
        }
    }
    sorted(apps)
}

/// The executable name of the installed app with this bundle identifier. The unified
/// log records processes by this name, so it is what log reads filter on.
pub(crate) fn executable_for(
    dirs: &[std::path::PathBuf],
    bundle_id: &str,
) -> anyhow::Result<String> {
    let app = scan_bundles(dirs)
        .into_iter()
        .find(|app| app.bundle_id == bundle_id)
        .ok_or_else(|| anyhow::anyhow!("没有找到这个应用，请先确认它已安装"))?;
    let info = plist::Value::from_file(std::path::Path::new(&app.path).join("Contents/Info.plist"))
        .map_err(|e| anyhow::anyhow!("无法读取应用的 Info.plist：{e}"))?;
    let name = info
        .as_dictionary()
        .and_then(|dict| dict.get("CFBundleExecutable"))
        .and_then(plist::Value::as_string)
        .ok_or_else(|| anyhow::anyhow!("应用包里没有 CFBundleExecutable"))?;
    super::logs::validate_executable(name)?;
    Ok(name.to_owned())
}

fn sorted(mut apps: Vec<AppEntry>) -> Vec<AppEntry> {
    apps.sort_by_key(|app| app.name.to_lowercase());
    apps
}

fn read_bundle(path: &std::path::Path) -> Option<AppEntry> {
    let plist_path = path.join("Contents/Info.plist");
    // A real Info.plist is a few kilobytes. Refuse anything large before reading it.
    if std::fs::metadata(&plist_path).ok()?.len() > MAX_INFO_PLIST_BYTES {
        return None;
    }
    let info = plist::Value::from_file(plist_path).ok()?;
    let info = info.as_dictionary()?;
    if info
        .get("LSBackgroundOnly")
        .and_then(plist::Value::as_boolean)
        == Some(true)
    {
        return None;
    }
    let bundle_id = info.get("CFBundleIdentifier")?.as_string()?.to_owned();
    validate_bundle_id(&bundle_id).ok()?;
    let name = path.file_stem()?.to_str()?.to_owned();
    let version = info
        .get("CFBundleShortVersionString")
        .or_else(|| info.get("CFBundleVersion"))
        .and_then(plist::Value::as_string)
        .unwrap_or_default()
        .to_owned();
    Some(AppEntry {
        bundle_id,
        name,
        version,
        path: path.to_string_lossy().into_owned(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_app(root: &std::path::Path, folder: &str, bundle_id: &str, executable: &str) {
        let contents = root.join(folder).join("Contents");
        std::fs::create_dir_all(&contents).unwrap();
        std::fs::write(
            contents.join("Info.plist"),
            format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>{bundle_id}</string>
<key>CFBundleExecutable</key><string>{executable}</string>
</dict></plist>"#
            ),
        )
        .unwrap();
    }

    #[test]
    fn the_executable_comes_from_the_bundle_with_that_identifier() {
        let dir = tempfile::tempdir().unwrap();
        write_app(dir.path(), "Foo.app", "com.example.foo", "foo-bin");
        write_app(dir.path(), "Bar.app", "com.example.bar", "Bar");
        let dirs = [dir.path().to_path_buf()];
        assert_eq!(executable_for(&dirs, "com.example.foo").unwrap(), "foo-bin");
        assert_eq!(executable_for(&dirs, "com.example.bar").unwrap(), "Bar");
    }

    #[test]
    fn an_unknown_app_or_a_hostile_executable_name_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        write_app(dir.path(), "Evil.app", "com.example.evil", "x\" OR 1==1");
        let dirs = [dir.path().to_path_buf()];
        assert!(executable_for(&dirs, "com.example.missing").is_err());
        assert!(executable_for(&dirs, "com.example.evil").is_err());
    }
}
