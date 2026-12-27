//! Linux driver: the installed apps come from `.desktop` entries, and the
//! accessibility tree comes from AT-SPI2 over the accessibility bus.
//!
//! An app's identifier is its desktop file name (`org.gnome.gedit.desktop`). A
//! launch or a tree read only ever resolves an identifier that a scan found, so
//! the caller never supplies a path or a command.
//!
//! Roles are mapped to the same AX names the macOS driver reports, so the shared
//! tree rules (password fields, `expect_role`, text roles) apply unchanged.

use crate::{
    AppEntry, AppInventory, UiAction, UiTarget, UiTree,
    tree::{AxSource, act, read_tree},
};
use anyhow::{Context, Result, ensure};
use std::{
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};
use zbus::{
    blocking::{Connection, Proxy, connection},
    zvariant::OwnedObjectPath,
};

const A11Y_BUS: &str = "org.a11y.Bus";
const REGISTRY: &str = "org.a11y.atspi.Registry";
const ROOT_PATH: &str = "/org/a11y/atspi/accessible/root";
const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
const ACTION: &str = "org.a11y.atspi.Action";
const TEXT: &str = "org.a11y.atspi.Text";
const VALUE: &str = "org.a11y.atspi.Value";
const EDITABLE: &str = "org.a11y.atspi.EditableText";

/// AT-SPI state bit for "active" (the window that has focus).
const STATE_ACTIVE: u32 = 1 << 1;

/// Longest a single accessibility call may take. A hung application then costs a
/// bounded delay and that element is skipped, instead of holding the runtime lock.
const CALL_TIMEOUT: Duration = Duration::from_secs(2);

// ---------------------------------------------------------------- desktop entries

/// One installed application as a `.desktop` file describes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DesktopEntry {
    /// The file name, which is the identifier used everywhere else.
    pub id: String,
    pub name: String,
    pub path: PathBuf,
}

/// The `Name` of a desktop entry, or `None` if it should not be listed: it is not an
/// application, it is hidden, or it has no name.
pub(crate) fn parse_desktop(content: &str) -> Option<String> {
    let mut in_entry = false;
    let mut name = None;
    let mut application = false;
    let mut hidden = false;
    for line in content.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            in_entry = line == "[Desktop Entry]";
            continue;
        }
        if !in_entry {
            continue;
        }
        if let Some(value) = line.strip_prefix("Name=") {
            name.get_or_insert_with(|| value.trim().to_owned());
        } else if line == "Type=Application" {
            application = true;
        } else if line == "NoDisplay=true" || line == "Hidden=true" {
            hidden = true;
        }
    }
    let name = name.filter(|n| !n.is_empty())?;
    (application && !hidden).then_some(name)
}

/// Scans the given application directories in priority order. The first file with a
/// given identifier wins, so a user's copy overrides the system one.
pub(crate) fn scan_desktop_dirs(dirs: &[PathBuf]) -> Vec<DesktopEntry> {
    let mut entries: Vec<DesktopEntry> = Vec::new();
    for dir in dirs {
        let Ok(files) = std::fs::read_dir(dir) else {
            continue;
        };
        for file in files.flatten() {
            let path = file.path();
            let Some(id) = path.file_name().and_then(|n| n.to_str()).map(str::to_owned) else {
                continue;
            };
            if !id.ends_with(".desktop") || entries.iter().any(|e| e.id == id) {
                continue;
            }
            let Ok(content) = std::fs::read_to_string(&path) else {
                continue;
            };
            if let Some(name) = parse_desktop(&content) {
                entries.push(DesktopEntry { id, name, path });
            }
        }
    }
    entries.sort_by_key(|e| e.name.to_lowercase());
    entries
}

/// The standard application directories, user copies first.
pub(crate) fn desktop_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let data_home = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .or_else(|| home.as_ref().map(|h| h.join(".local/share")));
    if let Some(data_home) = data_home {
        dirs.push(data_home.join("applications"));
    }
    let data_dirs =
        std::env::var("XDG_DATA_DIRS").unwrap_or_else(|_| "/usr/local/share:/usr/share".into());
    dirs.extend(
        data_dirs
            .split(':')
            .filter(|d| !d.is_empty())
            .map(|d| Path::new(d).join("applications")),
    );
    dirs
}

fn find_entry(id: &str) -> Result<DesktopEntry> {
    scan_desktop_dirs(&desktop_dirs())
        .into_iter()
        .find(|e| e.id == id)
        .with_context(|| format!("没有找到应用「{id}」，请先在设备上安装它"))
}

// ---------------------------------------------------------------- roles

/// Maps an AT-SPI role name (as `GetRoleName` reports it) to the AX name the macOS
/// driver uses for the same kind of control.
pub(crate) fn ax_role(role_name: &str) -> String {
    let mapped = match role_name {
        "push button" | "toggle button" | "button" => "AXButton",
        "entry" | "text" => "AXTextField",
        "password text" => "AXSecureTextField",
        "check box" => "AXCheckBox",
        "radio button" => "AXRadioButton",
        "combo box" => "AXComboBox",
        "spin button" => "AXIncrementor",
        "slider" => "AXSlider",
        "frame" | "window" | "dialog" => "AXWindow",
        "label" | "static" => "AXStaticText",
        "menu item" | "check menu item" | "radio menu item" => "AXMenuItem",
        "menu" => "AXMenu",
        "menu bar" => "AXMenuBar",
        "tool bar" => "AXToolbar",
        "link" => "AXLink",
        "image" | "icon" => "AXImage",
        "table" => "AXTable",
        "list" => "AXList",
        "scroll pane" => "AXScrollArea",
        "progress bar" => "AXProgressIndicator",
        "panel" | "filler" | "separator" => "AXGroup",
        _ => {
            // Keep unknown roles visible under a stable name instead of dropping them.
            let camel: String = role_name
                .split(|c: char| !c.is_alphanumeric())
                .filter(|w| !w.is_empty())
                .map(|w| {
                    let mut chars = w.chars();
                    chars
                        .next()
                        .map(|first| first.to_uppercase().chain(chars).collect::<String>())
                        .unwrap_or_default()
                })
                .collect();
            return format!("AX{camel}");
        }
    };
    mapped.to_owned()
}

/// Maps an AT-SPI action name to the AX name used in `actions`.
fn ax_action(name: &str) -> String {
    match name.to_lowercase().as_str() {
        "click" | "press" | "activate" | "toggle" | "jump" => "AXPress".into(),
        other => other.to_owned(),
    }
}

// ---------------------------------------------------------------- the bus

/// Connects to the accessibility bus, which is separate from the session bus and
/// is found through the session bus.
fn connect() -> Result<Connection> {
    let session = Connection::session().context("没有会话总线")?;
    let reply: String = session
        .call_method(
            Some(A11Y_BUS),
            "/org/a11y/bus",
            Some(A11Y_BUS),
            "GetAddress",
            &(),
        )
        .context("无障碍总线不可用")?
        .body()
        .deserialize()
        .context("无障碍总线地址无效")?;
    connection::Builder::address(reply.as_str())
        .context("无障碍总线地址无效")?
        .method_timeout(CALL_TIMEOUT)
        .build()
        .context("无法连接无障碍总线")
}

/// One accessible object: the bus name that serves it and its object path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AtNode {
    bus: String,
    path: String,
}

impl AtNode {
    fn root() -> Self {
        Self {
            bus: REGISTRY.into(),
            path: ROOT_PATH.into(),
        }
    }
}

struct Session {
    conn: Connection,
}

impl Session {
    fn proxy(&self, node: &AtNode, interface: &'static str) -> Option<Proxy<'_>> {
        // Owned names: the proxy borrows only the connection, not the node.
        Proxy::new(&self.conn, node.bus.clone(), node.path.clone(), interface).ok()
    }

    fn children(&self, node: &AtNode) -> Vec<AtNode> {
        let Some(proxy) = self.proxy(node, ACCESSIBLE) else {
            return Vec::new();
        };
        let children: Vec<(String, OwnedObjectPath)> =
            proxy.call("GetChildren", &()).unwrap_or_default();
        children
            .into_iter()
            .map(|(bus, path)| AtNode {
                bus,
                path: path.as_str().to_owned(),
            })
            .collect()
    }

    fn role_name(&self, node: &AtNode) -> Option<String> {
        self.proxy(node, ACCESSIBLE)?.call("GetRoleName", &()).ok()
    }

    fn name(&self, node: &AtNode) -> Option<String> {
        self.proxy(node, ACCESSIBLE)?
            .get_property::<String>("Name")
            .ok()
            .filter(|n| !n.is_empty())
    }

    fn is_active(&self, node: &AtNode) -> bool {
        let state: Vec<u32> = self
            .proxy(node, ACCESSIBLE)
            .and_then(|p| p.call("GetState", &()).ok())
            .unwrap_or_default();
        state.first().is_some_and(|bits| bits & STATE_ACTIVE != 0)
    }

    /// Finds the running application whose name matches the installed entry.
    fn find_app(&self, entry: &DesktopEntry) -> Option<AtNode> {
        let stem = entry
            .id
            .trim_end_matches(".desktop")
            .rsplit('.')
            .next()
            .unwrap_or_default()
            .to_lowercase();
        self.children(&AtNode::root()).into_iter().find(|app| {
            self.name(app).is_some_and(|name| {
                let name = name.to_lowercase();
                name == entry.name.to_lowercase() || name == stem
            })
        })
    }
}

/// One application's accessibility tree, as the shared tree code walks it.
struct AppTree<'a> {
    session: &'a Session,
    app: AtNode,
}

impl AppTree<'_> {
    fn is_window(&self, node: &AtNode) -> bool {
        self.session
            .role_name(node)
            .is_some_and(|role| matches!(role.as_str(), "frame" | "window" | "dialog"))
    }

    fn action_index(&self, node: &AtNode, wanted: &str) -> Option<i32> {
        let proxy = self.session.proxy(node, ACTION)?;
        let count: i32 = proxy.get_property("NActions").ok()?;
        (0..count).find(|&index| {
            proxy
                .call::<_, _, String>("GetName", &(index,))
                .is_ok_and(|name| ax_action(&name) == wanted)
        })
    }

    fn text_value(&self, node: &AtNode) -> Option<String> {
        let text = self.session.proxy(node, TEXT)?;
        let count: i32 = text.get_property("CharacterCount").ok()?;
        text.call::<_, _, String>("GetText", &(0i32, count)).ok()
    }
}

impl AxSource for AppTree<'_> {
    type Node = AtNode;

    fn windows(&self) -> Result<Vec<AtNode>> {
        Ok(self
            .session
            .children(&self.app)
            .into_iter()
            .filter(|child| self.is_window(child))
            .collect())
    }

    fn focused_window(&self) -> Option<AtNode> {
        self.session
            .children(&self.app)
            .into_iter()
            .find(|child| self.is_window(child) && self.session.is_active(child))
    }

    fn role(&self, node: &AtNode) -> Option<String> {
        self.session.role_name(node).map(|r| ax_role(&r))
    }

    fn subrole(&self, _node: &AtNode) -> Option<String> {
        None
    }

    fn title(&self, node: &AtNode) -> Option<String> {
        self.session.name(node)
    }

    fn value(&self, node: &AtNode) -> Option<String> {
        // Text controls expose their contents through the Text interface. Labels
        // carry the same words as their name, so they are not read twice.
        match self.role(node).as_deref() {
            Some("AXTextField" | "AXTextArea") => self.text_value(node),
            _ => self
                .session
                .proxy(node, VALUE)?
                .get_property::<f64>("CurrentValue")
                .ok()
                .map(|v| v.to_string()),
        }
    }

    fn actions(&self, node: &AtNode) -> Vec<String> {
        let Some(proxy) = self.session.proxy(node, ACTION) else {
            return Vec::new();
        };
        let count: i32 = proxy.get_property("NActions").unwrap_or(0);
        (0..count)
            .filter_map(|index| proxy.call::<_, _, String>("GetName", &(index,)).ok())
            .map(|name| ax_action(&name))
            .collect()
    }

    fn children(&self, node: &AtNode) -> Vec<AtNode> {
        self.session.children(node)
    }

    fn perform(&self, node: &AtNode, action: &str) -> Result<()> {
        ensure!(action == "AXPress", "unsupported action {action}");
        let index = self
            .action_index(node, "AXPress")
            .context("这个元素不支持按下操作")?;
        let proxy = self
            .session
            .proxy(node, ACTION)
            .context("无法访问无障碍动作")?;
        let done: bool = proxy.call("DoAction", &(index,)).context("按下失败")?;
        ensure!(done, "应用拒绝了按下操作");
        Ok(())
    }

    fn set_text(&self, node: &AtNode, text: &str) -> Result<()> {
        let proxy = self
            .session
            .proxy(node, EDITABLE)
            .context("这个元素不能编辑文本")?;
        let done: bool = proxy
            .call("SetTextContents", &(text,))
            .context("写入文本失败")?;
        ensure!(done, "应用拒绝了写入文本");
        Ok(())
    }
}

// ---------------------------------------------------------------- public driver

pub(super) fn inventory() -> AppInventory {
    let apps = scan_desktop_dirs(&desktop_dirs())
        .into_iter()
        .filter_map(|entry| {
            let bundle_id = entry.id.clone();
            crate::validate_bundle_id(&bundle_id).ok()?;
            Some(AppEntry {
                bundle_id,
                name: entry.name,
                version: String::new(),
                path: entry.path.to_string_lossy().into_owned(),
            })
        })
        .collect();
    AppInventory {
        supported: true,
        reason: String::new(),
        accessibility_trusted: connect().is_ok(),
        apps,
    }
}

pub(super) fn launch(bundle_id: &str) -> Result<()> {
    let entry = find_entry(bundle_id)?;
    // `gio launch` runs the application the desktop file itself describes.
    let status = Command::new("gio")
        .arg("launch")
        .arg(&entry.path)
        .status()
        .context("无法运行 gio 启动应用")?;
    ensure!(status.success(), "启动「{}」失败", entry.name);
    Ok(())
}

fn session_for(bundle_id: &str) -> Result<(Session, AtNode)> {
    let entry = find_entry(bundle_id)?;
    let session = Session {
        conn: connect().context("无障碍不可用：请确认桌面会话启用了无障碍（at-spi）")?,
    };
    let app = session
        .find_app(&entry)
        .with_context(|| format!("「{}」没有在运行，请先打开它", entry.name))?;
    Ok((session, app))
}

pub(super) fn ui_tree(bundle_id: &str) -> Result<UiTree> {
    let (session, app) = session_for(bundle_id)?;
    let tree = AppTree {
        session: &session,
        app,
    };
    read_tree(&tree, bundle_id)
}

pub(super) fn ui_act(target: &UiTarget, action: &UiAction) -> Result<()> {
    let (session, app) = session_for(&target.bundle_id)?;
    let tree = AppTree {
        session: &session,
        app,
    };
    act(&tree, target, action)
}

pub(super) fn front_app() -> Result<super::FrontApp> {
    anyhow::bail!("Linux 暂不支持读取前台应用（需要窗口管理器接口，各桌面环境不同）")
}

pub(super) fn app_logs(bundle_id: &str, options: &super::LogOptions) -> Result<super::AppLogs> {
    let entry = find_entry(bundle_id)?;
    let content = std::fs::read_to_string(&entry.path)
        .map_err(|e| anyhow::anyhow!("无法读取应用的 .desktop 文件：{e}"))?;
    let executable = super::logs::executable_from_desktop(&content)
        .ok_or_else(|| anyhow::anyhow!("这个应用的 .desktop 文件里没有可识别的 Exec"))?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let since = now.saturating_sub(u64::from(options.minutes) * 60);
    let args = super::logs::journal_args(&executable, since, super::JOURNAL_SCAN_LINES)?;
    let raw = super::logs::run_capped("journalctl", &args)?;
    let (lines, truncated) = super::logs::finish(&raw, options);
    Ok(super::AppLogs {
        source: "journald".into(),
        executable,
        lines,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_desktop_entry_is_listed_only_when_it_is_a_visible_application() {
        let app = "[Desktop Entry]\nType=Application\nName=Text Editor\nExec=gedit\n";
        assert_eq!(parse_desktop(app).as_deref(), Some("Text Editor"));
        assert!(
            parse_desktop("[Desktop Entry]\nType=Application\nName=X\nNoDisplay=true\n").is_none()
        );
        assert!(
            parse_desktop("[Desktop Entry]\nType=Application\nName=X\nHidden=true\n").is_none()
        );
        assert!(parse_desktop("[Desktop Entry]\nType=Link\nName=X\n").is_none());
        assert!(parse_desktop("[Desktop Entry]\nType=Application\n").is_none());
        // A Name in another group is not the application's name.
        assert!(
            parse_desktop("[Desktop Action New]\nName=New\n[Desktop Entry]\nType=Application\n")
                .is_none()
        );
    }

    #[test]
    fn user_copies_override_system_entries_and_only_desktop_files_count() {
        let user = tempfile::tempdir().unwrap();
        let system = tempfile::tempdir().unwrap();
        let entry = |name: &str| format!("[Desktop Entry]\nType=Application\nName={name}\n");
        std::fs::write(user.path().join("org.example.app.desktop"), entry("Mine")).unwrap();
        std::fs::write(
            system.path().join("org.example.app.desktop"),
            entry("Theirs"),
        )
        .unwrap();
        std::fs::write(
            system.path().join("org.example.other.desktop"),
            entry("Other"),
        )
        .unwrap();
        std::fs::write(system.path().join("readme.txt"), entry("NotAnApp")).unwrap();

        let found = scan_desktop_dirs(&[user.path().to_path_buf(), system.path().to_path_buf()]);
        let names: Vec<(&str, &str)> = found
            .iter()
            .map(|e| (e.id.as_str(), e.name.as_str()))
            .collect();
        assert_eq!(
            names,
            [
                ("org.example.app.desktop", "Mine"),
                ("org.example.other.desktop", "Other")
            ]
        );
    }

    #[test]
    fn roles_map_to_the_ax_names_the_shared_rules_expect() {
        assert_eq!(ax_role("push button"), "AXButton");
        assert_eq!(ax_role("entry"), "AXTextField");
        assert_eq!(ax_role("password text"), "AXSecureTextField");
        assert_eq!(ax_role("check box"), "AXCheckBox");
        assert_eq!(ax_role("frame"), "AXWindow");
        assert_eq!(ax_role("spin button"), "AXIncrementor");
        // Unknown roles keep a stable, readable name instead of disappearing.
        assert_eq!(ax_role("status bar"), "AXStatusBar");
    }

    #[test]
    fn click_like_actions_are_presses() {
        assert_eq!(ax_action("click"), "AXPress");
        assert_eq!(ax_action("Press"), "AXPress");
        assert_eq!(ax_action("activate"), "AXPress");
        assert_eq!(ax_action("expand"), "expand");
    }

    #[test]
    fn a_launch_only_resolves_an_identifier_that_was_scanned() {
        let err = find_entry("does.not.exist.desktop").unwrap_err();
        assert!(err.to_string().contains("没有找到应用"));
    }
}
