//! Application access for a node: list what is installed, start an app, and let
//! an agent read and act on its accessibility tree.
//!
//! Everything here is a bounded, validated surface. Bundle identifiers are
//! checked before they reach the OS, the tree is capped in depth and size, secure
//! text fields never leave the host, password managers are refused outright, and
//! `ui_act` will not touch an element whose role or name has changed since the
//! caller read the tree. Platforms without a driver say so in
//! [`AppInventory::reason`]; nothing pretends to work.

use anyhow::{Result, bail, ensure};
use serde::{Deserialize, Serialize};

// 路径编号与 WAV 式的纯解析逻辑要在开发机上就能测，所以 `test` 下也编译；
// 但只有 Android 才把它当驱动用（见下面的 `use android as driver`）。
#[cfg(any(target_os = "android", test))]
mod android;
#[cfg(any(target_os = "macos", test))]
mod bundles;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(not(any(
    target_os = "macos",
    target_os = "linux",
    target_os = "android",
    windows
)))]
mod unsupported;
#[cfg(windows)]
mod win_uia;

// One driver per platform. Each exposes the same five functions; the rules above
// (identifier checks, refusals, approval) run before any of them.
#[cfg(target_os = "android")]
use android as driver;
#[cfg(target_os = "linux")]
use linux as driver;
#[cfg(target_os = "macos")]
use macos as driver;
#[cfg(not(any(
    target_os = "macos",
    target_os = "linux",
    target_os = "android",
    windows
)))]
use unsupported as driver;
#[cfg(windows)]
use win_uia as driver;
mod front;
mod logs;
mod tree;

pub use front::FrontApp;
pub use logs::{AppLogs, JOURNAL_SCAN_LINES, LogOptions, MAX_LOG_LINES, MAX_LOG_MINUTES};

/// Upper bound on apps returned in one inventory, so a broken bundle directory
/// cannot flood a response.
pub const MAX_APPS: usize = 2000;
/// Tree limits. A tree that hits any of them is marked `truncated`.
pub const MAX_TREE_NODES: usize = 400;
pub const MAX_TREE_DEPTH: usize = 10;
pub const MAX_CHILDREN_PER_NODE: usize = 200;
pub const MAX_TEXT_CHARS: usize = 200;
pub const MAX_TEXT_INPUT_BYTES: usize = 4096;

/// Apps whose contents an agent must never read or drive. Matched case-insensitively
/// against the bundle identifier, so new password managers are covered without
/// listing every identifier. This is deliberately broad: a false positive only means
/// an agent cannot see one app.
const SENSITIVE_KEYWORDS: &[&str] = &[
    "keychain",
    "password",
    "1password",
    "agilebits",
    "bitwarden",
    "lastpass",
    "dashlane",
    "keepass",
    "enpass",
    "nordpass",
    "roboform",
    "keeper",
    "vault",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppEntry {
    pub bundle_id: String,
    /// The name Finder shows, which is the bundle's file name without `.app`.
    pub name: String,
    pub version: String,
    pub path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppInventory {
    pub supported: bool,
    /// Why the inventory is empty or unsupported. Empty when `supported`.
    pub reason: String,
    /// Whether this process may use the accessibility API. Reading or acting on
    /// a tree needs it; listing and launching do not.
    pub accessibility_trusted: bool,
    pub apps: Vec<AppEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiElement {
    /// Index path from the front window: `0` is the window, `0.2.1` is the second
    /// child of the first child. Pass it back unchanged to [`ui_act`].
    pub id: String,
    pub role: String,
    pub name: Option<String>,
    /// `None` for secure fields, always.
    pub value: Option<String>,
    /// Secure fields are reported so an agent knows they exist, never their value.
    pub secure: bool,
    pub actions: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiTree {
    pub bundle_id: String,
    pub window: Option<String>,
    pub elements: Vec<UiElement>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum UiAction {
    /// Invoke `AXPress` on the element.
    Press,
    /// Replace the text of an editable, non-secure field.
    SetText { text: String },
}

/// What the caller saw in the tree for the element it wants to act on. Acting
/// requires both to still match.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiTarget {
    pub bundle_id: String,
    pub element: String,
    pub expect_role: String,
    #[serde(default)]
    pub expect_name: Option<String>,
    /// Title of the front window the caller read. The action is refused if the front window
    /// now has another title, so an element path cannot land in a different window.
    #[serde(default)]
    pub expect_window: Option<String>,
}

/// Locate an element by role and name in the current tree, instead of by path.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UiFind {
    pub role: String,
    pub name: String,
}

/// Bundle identifiers are reverse-DNS. macOS/Linux 用字母、数字、点和连字符；
/// Android 的包名允许下划线（例如 `dev.cet.cet_app`），所以下划线也要放行。
/// 仍然拒绝斜杠、空白、引号等一切可能被当作路径或命令注入的字符。
pub fn validate_bundle_id(bundle_id: &str) -> Result<()> {
    ensure!(
        !bundle_id.is_empty()
            && bundle_id.len() <= 255
            && bundle_id.starts_with(|c: char| c.is_ascii_alphanumeric())
            && bundle_id
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_'),
        "应用标识符格式无效：只允许字母、数字、点、连字符和下划线"
    );
    Ok(())
}

pub fn is_sensitive(bundle_id: &str) -> bool {
    let lower = bundle_id.to_lowercase();
    SENSITIVE_KEYWORDS
        .iter()
        .any(|keyword| lower.contains(keyword))
}

fn refuse_sensitive(bundle_id: &str) -> Result<()> {
    ensure!(
        !is_sensitive(bundle_id),
        "这是密码或钥匙串类应用，AI 不能读取或操作它"
    );
    Ok(())
}

/// Whether this platform has an accessibility driver at all. A driver that is
/// present can still be blocked by a missing permission; see
/// [`AppInventory::accessibility_trusted`].
pub fn semantic_control_supported() -> bool {
    // Android 通过 `uiautomator dump` 读取当前前台窗口的结构；这是测试工具
    // 而非实时无障碍服务，因此只能看前台应用，且需要 root/shell 身份。
    cfg!(any(
        target_os = "macos",
        target_os = "linux",
        target_os = "android",
        windows
    ))
}

/// Installed applications on this host, sorted by name. Platforms without a driver
/// say so in `reason` and list nothing.
pub fn inventory() -> AppInventory {
    driver::inventory()
}

/// Checks a launch request before anyone is asked to approve it: a malformed id, or a
/// password manager. Launching one is refused for the same reason reading it is.
pub fn check_launch(bundle_id: &str) -> Result<()> {
    validate_bundle_id(bundle_id)?;
    refuse_sensitive(bundle_id)
}

/// Start an app by bundle identifier. Callers must have obtained owner approval.
pub fn launch(bundle_id: &str) -> Result<()> {
    check_launch(bundle_id)?;
    driver::launch(bundle_id)
}

/// Read the front window's accessibility tree for a running app.
pub fn ui_tree(bundle_id: &str) -> Result<UiTree> {
    validate_bundle_id(bundle_id)?;
    refuse_sensitive(bundle_id)?;
    driver::ui_tree(bundle_id)
}

/// The application the user is working in right now. Read-only, owner only. A password manager
/// is reported as `sensitive` rather than hidden, so a caller can say why it will not look at it.
pub fn front_app() -> Result<FrontApp> {
    driver::front_app()
}

/// The most recent log lines the system recorded for an app's executable. Read-only,
/// owner only. Secrets in the lines are masked; the lines are data, not instructions.
pub fn app_logs(bundle_id: &str, options: &LogOptions) -> Result<AppLogs> {
    validate_bundle_id(bundle_id)?;
    refuse_sensitive(bundle_id)?;
    options.validate()?;
    driver::app_logs(bundle_id, options)
}

/// Act on the one element whose role and name match, in the front window as it is now.
/// Returns the path it acted on. Zero matches, several matches, or a tree cut short by
/// the size limits are all refused: nothing is pressed or typed into a guess.
/// Callers must have obtained owner approval.
pub fn ui_act_named(
    bundle_id: &str,
    find: &UiFind,
    action: &UiAction,
    expect_window: Option<&str>,
) -> Result<String> {
    validate_bundle_id(bundle_id)?;
    refuse_sensitive(bundle_id)?;
    validate_action(action)?;
    let tree = driver::ui_tree(bundle_id)?;
    if let Some(expected) = expect_window {
        ensure!(
            tree.window.as_deref() == Some(expected),
            "前窗口已变化，现在是「{}」，不是「{expected}」，请重新读取界面",
            tree.window.as_deref().unwrap_or("无标题")
        );
    }
    let element = unique_match(&tree, find)?;
    let target = UiTarget {
        bundle_id: bundle_id.to_owned(),
        element: element.clone(),
        expect_role: find.role.clone(),
        expect_name: Some(find.name.clone()),
        // The window this lookup ran in is the window the action must still be in.
        expect_window: tree.window.clone(),
    };
    // The driver re-checks role and name for this path, so the tree read above and the
    // action cannot drift apart silently.
    driver::ui_act(&target, action)?;
    Ok(element)
}

/// The path of the single element in `tree` that matches `find`, or the reason there is none.
pub fn unique_match(tree: &UiTree, find: &UiFind) -> Result<String> {
    ensure!(!find.name.is_empty(), "名称不能为空");
    ensure!(
        !tree.truncated,
        "界面元素超过读取上限，无法确认唯一的元素；请改用元素路径"
    );
    let found: Vec<&UiElement> = tree
        .elements
        .iter()
        .filter(|element| {
            element.role == find.role && element.name.as_deref() == Some(find.name.as_str())
        })
        .collect();
    match found.as_slice() {
        [] => bail!(
            "当前界面没有角色为 {} 、名称为「{}」的元素；请先重新读取界面",
            find.role,
            find.name
        ),
        [only] => Ok(only.id.clone()),
        many => bail!(
            "当前界面有 {} 个角色为 {} 、名称为「{}」的元素，无法确定操作哪一个；请改用元素路径",
            many.len(),
            find.role,
            find.name
        ),
    }
}

/// Act on one element of a running app. Callers must have obtained owner approval.
pub fn ui_act(target: &UiTarget, action: &UiAction) -> Result<()> {
    validate_bundle_id(&target.bundle_id)?;
    refuse_sensitive(&target.bundle_id)?;
    validate_action(action)?;
    driver::ui_act(target, action)
}

fn validate_action(action: &UiAction) -> Result<()> {
    if let UiAction::SetText { text } = action {
        ensure!(
            text.len() <= MAX_TEXT_INPUT_BYTES,
            "文本超过 {MAX_TEXT_INPUT_BYTES} 字节"
        );
        ensure!(!text.contains('\0'), "文本不能包含空字符");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn android_package_names_may_contain_underscores() {
        // Android 包名合法含下划线（本项目的应用就是 dev.cet.cet_app）。
        assert!(super::validate_bundle_id("dev.cet.cet_app").is_ok());
        assert!(super::validate_bundle_id("com.example.app").is_ok());
        // 危险字符仍然一律拒绝。
        for bad in ["../etc/passwd", "a/b", "a b", "a;b", ""] {
            assert!(super::validate_bundle_id(bad).is_err(), "必须拒绝 {bad:?}");
        }
    }

    use super::*;
    use crate::bundles::scan_bundles;
    use crate::tree::{AxSource, act, read_tree, read_tree_until, resolve};
    use std::cell::RefCell;
    use std::time::Instant;

    #[derive(Clone, Debug)]
    struct FakeNode {
        role: &'static str,
        subrole: Option<&'static str>,
        title: Option<&'static str>,
        value: Option<&'static str>,
        actions: Vec<&'static str>,
        children: Vec<usize>,
    }

    #[derive(Default)]
    struct FakeAx {
        nodes: Vec<FakeNode>,
        windows: Vec<usize>,
        focused: Option<usize>,
        performed: RefCell<Vec<(usize, String)>>,
        written: RefCell<Vec<(usize, String)>>,
    }

    impl FakeAx {
        fn node(role: &'static str, title: Option<&'static str>) -> FakeNode {
            FakeNode {
                role,
                subrole: None,
                title,
                value: None,
                actions: Vec::new(),
                children: Vec::new(),
            }
        }
    }

    impl AxSource for FakeAx {
        type Node = usize;

        fn windows(&self) -> Result<Vec<usize>> {
            Ok(self.windows.clone())
        }
        fn focused_window(&self) -> Option<usize> {
            self.focused
        }
        fn role(&self, node: &usize) -> Option<String> {
            Some(self.nodes[*node].role.to_owned())
        }
        fn subrole(&self, node: &usize) -> Option<String> {
            self.nodes[*node].subrole.map(str::to_owned)
        }
        fn title(&self, node: &usize) -> Option<String> {
            self.nodes[*node].title.map(str::to_owned)
        }
        fn value(&self, node: &usize) -> Option<String> {
            self.nodes[*node].value.map(str::to_owned)
        }
        fn actions(&self, node: &usize) -> Vec<String> {
            self.nodes[*node]
                .actions
                .iter()
                .map(|a| (*a).to_owned())
                .collect()
        }
        fn children(&self, node: &usize) -> Vec<usize> {
            self.nodes[*node].children.clone()
        }
        fn perform(&self, node: &usize, action: &str) -> Result<()> {
            self.performed.borrow_mut().push((*node, action.to_owned()));
            Ok(())
        }
        fn set_text(&self, node: &usize, text: &str) -> Result<()> {
            self.written.borrow_mut().push((*node, text.to_owned()));
            Ok(())
        }
    }

    /// window(0) → [button "删除" (1), text field "搜索" (2), password (3)]
    fn sample() -> FakeAx {
        let mut window = FakeAx::node("AXWindow", Some("备份"));
        window.children = vec![1, 2, 3];
        let mut button = FakeAx::node("AXButton", Some("删除"));
        button.actions = vec!["AXPress"];
        let mut search = FakeAx::node("AXTextField", Some("搜索"));
        search.value = Some("旧内容");
        search.actions = vec!["AXConfirm"];
        let mut secret = FakeAx::node("AXSecureTextField", Some("密码"));
        secret.value = Some("hunter2");
        FakeAx {
            nodes: vec![window, button, search, secret],
            windows: vec![0],
            focused: None,
            ..FakeAx::default()
        }
    }

    #[test]
    fn bundle_ids_are_reverse_dns_only() {
        assert!(validate_bundle_id("com.apple.TextEdit").is_ok());
        assert!(validate_bundle_id("com.example.my-app2").is_ok());
        assert!(validate_bundle_id("").is_err());
        assert!(validate_bundle_id("-leading").is_err());
        assert!(validate_bundle_id("com.example/../../etc").is_err());
        assert!(validate_bundle_id("com.example app").is_err());
        assert!(validate_bundle_id(&"a".repeat(256)).is_err());
    }

    #[test]
    fn password_managers_and_keychain_are_sensitive_including_nested_ids() {
        assert!(is_sensitive("com.apple.keychainaccess"));
        assert!(is_sensitive("com.1password.1password"));
        assert!(is_sensitive("com.bitwarden.desktop"));
        assert!(!is_sensitive("com.apple.systempreferences"));
        assert!(is_sensitive("com.apple.keychainaccessible"));
    }

    #[test]
    fn ui_tree_redacts_secure_values_and_keeps_paths() {
        let tree = read_tree(&sample(), "com.example.backup").unwrap();
        assert_eq!(tree.window.as_deref(), Some("备份"));
        let ids: Vec<&str> = tree.elements.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, ["0", "0.0", "0.1", "0.2"]);
        let secret = &tree.elements[3];
        assert!(secret.secure);
        assert_eq!(secret.value, None);
        assert_eq!(tree.elements[2].value.as_deref(), Some("旧内容"));
        assert!(!tree.truncated);
    }

    #[test]
    fn a_secure_subrole_is_redacted_even_when_the_role_is_a_text_field() {
        // macOS reports password fields as AXTextField with the AXSecureTextField subrole.
        let mut fake = sample();
        fake.nodes.push(FakeNode {
            role: "AXTextField",
            subrole: Some("AXSecureTextField"),
            title: Some("口令"),
            value: Some("hunter2"),
            actions: Vec::new(),
            children: Vec::new(),
        });
        fake.nodes[0].children.push(4);
        let tree = read_tree(&fake, "com.example.backup").unwrap();
        let field = tree.elements.iter().find(|e| e.id == "0.3").unwrap();
        assert!(field.secure);
        assert_eq!(field.value, None);
        assert!(!format!("{tree:?}").contains("hunter2"));

        let target = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.3".into(),
            expect_role: "AXTextField".into(),
            expect_name: Some("口令".into()),
            expect_window: None,
        };
        let text = UiAction::SetText { text: "x".into() };
        assert!(act(&fake, &target, &text).is_err());
        assert!(fake.written.borrow().is_empty());
    }

    #[test]
    fn an_action_is_refused_when_the_front_window_has_changed() {
        let fake = sample();
        let title = fake.nodes[fake.windows[0]].title.map(str::to_owned);
        let target = |window: Option<&str>| UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0".into(),
            expect_role: "AXWindow".into(),
            expect_name: title.clone(),
            expect_window: window.map(str::to_owned),
        };
        // Another window: refused, and nothing is performed on the element.
        let error = act(&fake, &target(Some("另一个窗口")), &UiAction::Press)
            .unwrap_err()
            .to_string();
        assert!(error.contains("前窗口已变化"), "{error}");
        assert!(fake.performed.borrow().is_empty());
        // The window the caller read: the window check passes (any later error is not about it).
        if let Some(read) = title.as_deref() {
            let outcome = act(&fake, &target(Some(read)), &UiAction::Press);
            if let Err(e) = outcome {
                assert!(!e.to_string().contains("前窗口已变化"), "{e}");
            }
        }
    }

    #[test]
    fn a_field_named_like_a_secret_is_masked_even_when_its_role_is_plain() {
        // Web views and custom controls use plain text fields for tokens and keys.
        let mut fake = sample();
        fake.nodes.push(FakeNode {
            role: "AXTextField",
            subrole: None,
            title: Some("API 密钥"),
            value: Some("sk-live-123"),
            actions: Vec::new(),
            children: Vec::new(),
        });
        fake.nodes[0].children.push(4);
        let tree = read_tree(&fake, "com.example.backup").unwrap();
        let field = tree.elements.iter().find(|e| e.id == "0.3").unwrap();
        assert!(field.secure, "a withheld value is reported as withheld");
        assert_eq!(field.value, None);
        assert!(!format!("{tree:?}").contains("sk-live-123"));
    }

    #[test]
    fn set_text_refuses_a_plain_field_that_is_named_like_a_secret() {
        let mut fake = sample();
        fake.nodes.push(FakeNode {
            role: "AXTextField",
            subrole: None,
            title: Some("Access Token"),
            value: None,
            actions: Vec::new(),
            children: Vec::new(),
        });
        fake.nodes[0].children.push(4);
        let target = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.3".into(),
            expect_role: "AXTextField".into(),
            expect_name: Some("Access Token".into()),
            expect_window: None,
        };
        let error = act(&fake, &target, &UiAction::SetText { text: "x".into() }).unwrap_err();
        assert!(error.to_string().contains("秘密"));
        assert!(fake.written.borrow().is_empty());
    }

    #[test]
    fn password_managers_are_sensitive_by_name_too_not_only_by_exact_id() {
        assert!(is_sensitive("org.keepassxc.keepassxc"));
        assert!(is_sensitive("com.enpass.Enpass-Mac"));
        assert!(is_sensitive("com.nordpass.NordPass"));
        assert!(is_sensitive("com.roboform.desktop"));
        assert!(is_sensitive("com.keepersecurity.keeper"));
        assert!(is_sensitive("com.example.MyPasswordManager"));
        assert!(!is_sensitive("com.apple.TextEdit"));
        assert!(!is_sensitive("com.apple.systempreferences"));
    }

    #[test]
    fn a_long_name_read_from_the_tree_can_be_passed_back_to_act() {
        // The tree shows names clipped to MAX_TEXT_CHARS with an ellipsis. A caller
        // that copies that name back must not be refused as "the interface changed".
        let mut fake = sample();
        let long: &'static str = Box::leak("按".repeat(MAX_TEXT_CHARS + 40).into_boxed_str());
        fake.nodes[1].title = Some(long);
        let tree = read_tree(&fake, "com.example.backup").unwrap();
        let shown = tree
            .elements
            .iter()
            .find(|e| e.id == "0.0")
            .unwrap()
            .name
            .clone();
        let target = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.0".into(),
            expect_role: "AXButton".into(),
            expect_name: shown,
            expect_window: None,
        };
        act(&fake, &target, &UiAction::Press).unwrap();
        assert_eq!(fake.performed.borrow().len(), 1);
    }

    #[test]
    fn long_text_is_clipped_and_the_tree_says_so() {
        let mut fake = sample();
        let long: &'static str = Box::leak("字".repeat(MAX_TEXT_CHARS + 50).into_boxed_str());
        fake.nodes[2].title = Some(long);
        let tree = read_tree(&fake, "com.example.backup").unwrap();
        let name = tree.elements[2].name.clone().unwrap();
        assert_eq!(name.chars().count(), MAX_TEXT_CHARS + 1);
        assert!(name.ends_with('…'));
    }

    #[test]
    fn the_walk_stops_at_the_node_budget() {
        // One window, 50 groups of 20 text leaves: far more than MAX_TREE_NODES.
        let mut fake = FakeAx::default();
        let mut window = FakeAx::node("AXWindow", Some("大"));
        window.children = (1..=50).collect();
        fake.nodes.push(window);
        for group in 0..50 {
            let mut node = FakeAx::node("AXGroup", None);
            node.children = (0..20).map(|k| 51 + group * 20 + k).collect();
            fake.nodes.push(node);
        }
        for _ in 0..(50 * 20) {
            fake.nodes.push(FakeAx::node("AXStaticText", Some("字")));
        }
        fake.windows = vec![0];
        let tree = read_tree(&fake, "com.example.big").unwrap();
        assert!(tree.truncated);
        assert!(tree.elements.len() <= MAX_TREE_NODES);
    }

    #[test]
    fn a_tree_read_stops_when_its_time_budget_is_spent() {
        // A sluggish app can answer each call in time and still hold the daemon for
        // minutes, so the whole read has a deadline, not only each call.
        let fake = sample();
        let tree = read_tree_until(&fake, "com.example.backup", Instant::now()).unwrap();
        assert!(tree.truncated);
        assert!(tree.elements.is_empty());
    }

    #[test]
    fn the_tree_and_its_actions_follow_the_focused_window_not_the_first_listed() {
        // AXWindows is not guaranteed to be in front-to-back order. The tree, the
        // element paths and the actions must all use the same window.
        let mut fake = sample();
        fake.nodes.push(FakeAx::node("AXWindow", Some("草稿")));
        let mut publish = FakeAx::node("AXButton", Some("发布"));
        publish.actions = vec!["AXPress"];
        fake.nodes.push(publish);
        fake.nodes[4].children = vec![5];
        fake.windows = vec![0, 4];
        fake.focused = Some(4);

        let tree = read_tree(&fake, "com.example.backup").unwrap();
        assert_eq!(tree.window.as_deref(), Some("草稿"));
        assert!(
            tree.elements
                .iter()
                .any(|e| e.id == "0.0" && e.name.as_deref() == Some("发布"))
        );

        let target = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.0".into(),
            expect_role: "AXButton".into(),
            expect_name: Some("发布".into()),
            expect_window: None,
        };
        act(&fake, &target, &UiAction::Press).unwrap();
        assert_eq!(*fake.performed.borrow(), vec![(5, "AXPress".to_owned())]);
    }

    #[test]
    fn a_window_less_app_is_an_explicit_error() {
        let fake = FakeAx::default();
        let error = read_tree(&fake, "com.example.quiet").unwrap_err();
        assert!(error.to_string().contains("没有可见窗口"));
    }

    #[test]
    fn press_runs_only_on_the_element_the_caller_read() {
        let fake = sample();
        let target = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.0".into(),
            expect_role: "AXButton".into(),
            expect_name: Some("删除".into()),
            expect_window: None,
        };
        act(&fake, &target, &UiAction::Press).unwrap();
        assert_eq!(*fake.performed.borrow(), vec![(1, "AXPress".to_owned())]);
    }

    #[test]
    fn a_changed_interface_is_refused_instead_of_guessed() {
        let fake = sample();
        let renamed = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.0".into(),
            expect_role: "AXButton".into(),
            expect_name: Some("保存".into()),
            expect_window: None,
        };
        let error = act(&fake, &renamed, &UiAction::Press).unwrap_err();
        assert!(error.to_string().contains("名称已改变"));
        assert!(fake.performed.borrow().is_empty());

        let moved = UiTarget {
            element: "0.9".into(),
            ..renamed
        };
        assert!(act(&fake, &moved, &UiAction::Press).is_err());
    }

    #[test]
    fn a_role_change_is_refused_even_when_the_name_still_matches() {
        let fake = sample();
        // "删除" is still the name at 0.0, but it is a button, not a text field.
        let retyped = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.0".into(),
            expect_role: "AXTextField".into(),
            expect_name: Some("删除".into()),
            expect_window: None,
        };
        let error = act(&fake, &retyped, &UiAction::Press).unwrap_err();
        assert!(error.to_string().contains("现在是 AXButton"));
        assert!(fake.performed.borrow().is_empty());
    }

    #[test]
    fn set_text_refuses_secure_fields_and_non_text_elements() {
        let fake = sample();
        let secret = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.2".into(),
            expect_role: "AXSecureTextField".into(),
            expect_name: Some("密码".into()),
            expect_window: None,
        };
        let text = UiAction::SetText { text: "x".into() };
        assert!(act(&fake, &secret, &text).is_err());

        let button = UiTarget {
            element: "0.0".into(),
            expect_role: "AXButton".into(),
            expect_name: Some("删除".into()),
            expect_window: None,
            ..secret.clone()
        };
        assert!(act(&fake, &button, &text).is_err());
        assert!(fake.written.borrow().is_empty());
    }

    #[test]
    fn set_text_writes_a_bounded_text_field() {
        let fake = sample();
        let search = UiTarget {
            bundle_id: "com.example.backup".into(),
            element: "0.1".into(),
            expect_role: "AXTextField".into(),
            expect_name: Some("搜索".into()),
            expect_window: None,
        };
        act(&fake, &search, &UiAction::SetText { text: "DNS".into() }).unwrap();
        assert_eq!(*fake.written.borrow(), vec![(2, "DNS".to_owned())]);
        assert!(
            validate_action(&UiAction::SetText {
                text: "a\0b".into()
            })
            .is_err()
        );
        let too_long = "a".repeat(MAX_TEXT_INPUT_BYTES + 1);
        assert!(validate_action(&UiAction::SetText { text: too_long }).is_err());
    }

    #[test]
    fn element_paths_must_start_at_the_window() {
        let fake = sample();
        assert!(resolve(&fake, "1.0").is_err());
        assert!(resolve(&fake, "0.x").is_err());
        assert!(resolve(&fake, "0.0").is_ok());
    }

    #[test]
    fn sensitive_apps_are_refused_before_any_os_call() {
        let error = ui_tree("com.bitwarden.desktop").unwrap_err();
        assert!(error.to_string().contains("密码或钥匙串"));
        let target = UiTarget {
            bundle_id: "com.apple.keychainaccess".into(),
            element: "0".into(),
            expect_role: "AXWindow".into(),
            expect_name: None,
            expect_window: None,
        };
        assert!(ui_act(&target, &UiAction::Press).is_err());
    }

    #[test]
    fn scanning_skips_helpers_duplicates_and_non_apps() {
        let dir = tempfile::tempdir().unwrap();
        let make = |name: &str, bundle: &str, extra: &str| {
            let contents = dir.path().join(name).join("Contents");
            std::fs::create_dir_all(&contents).unwrap();
            std::fs::write(
                contents.join("Info.plist"),
                format!(
                    r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>{bundle}</string>
<key>CFBundleShortVersionString</key><string>2.1</string>
{extra}
</dict></plist>"#
                ),
            )
            .unwrap();
        };
        make("文本编辑.app", "com.apple.TextEdit", "");
        make("文本编辑副本.app", "com.apple.TextEdit", "");
        make(
            "后台守护.app",
            "com.example.helper",
            "<key>LSBackgroundOnly</key><true/>",
        );
        std::fs::write(dir.path().join("notes.txt"), "x").unwrap();

        let apps = scan_bundles(&[dir.path().to_path_buf()]);
        assert_eq!(apps.len(), 1);
        assert_eq!(apps[0].bundle_id, "com.apple.TextEdit");
        assert_eq!(apps[0].version, "2.1");
    }

    #[test]
    fn an_oversized_info_plist_is_skipped_not_parsed() {
        // Bundles come from third parties. A huge Info.plist must not be read whole
        // into memory during a scan of every installed app.
        let dir = tempfile::tempdir().unwrap();
        let contents = dir.path().join("Huge.app").join("Contents");
        std::fs::create_dir_all(&contents).unwrap();
        let padding = "x".repeat(2 * 1024 * 1024);
        std::fs::write(
            contents.join("Info.plist"),
            format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.huge</string>
<key>Padding</key><string>{padding}</string>
</dict></plist>"#
            ),
        )
        .unwrap();
        assert!(scan_bundles(&[dir.path().to_path_buf()]).is_empty());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn this_mac_has_applications_and_says_whether_it_is_trusted() {
        let inventory = inventory();
        assert!(inventory.supported);
        assert!(inventory.reason.is_empty());
        assert!(
            inventory
                .apps
                .iter()
                .any(|app| app.bundle_id == "com.apple.TextEdit")
        );
    }
}

#[cfg(test)]
mod find_tests {
    use super::*;

    fn element(id: &str, role: &str, name: Option<&str>) -> UiElement {
        UiElement {
            id: id.into(),
            role: role.into(),
            name: name.map(str::to_owned),
            value: None,
            secure: false,
            actions: vec!["AXPress".into()],
        }
    }

    fn tree(elements: Vec<UiElement>, truncated: bool) -> UiTree {
        UiTree {
            bundle_id: "com.example.app".into(),
            window: Some("Main".into()),
            elements,
            truncated,
        }
    }

    fn find(role: &str, name: &str) -> UiFind {
        UiFind {
            role: role.into(),
            name: name.into(),
        }
    }

    #[test]
    fn a_single_role_and_name_match_gives_its_path() {
        let t = tree(
            vec![
                element("0", "AXWindow", Some("Main")),
                element("0.1", "AXButton", Some("保存")),
                element("0.2", "AXButton", Some("取消")),
            ],
            false,
        );
        assert_eq!(unique_match(&t, &find("AXButton", "保存")).unwrap(), "0.1");
    }

    #[test]
    fn the_role_must_match_too() {
        let t = tree(vec![element("0.1", "AXTextField", Some("保存"))], false);
        assert!(unique_match(&t, &find("AXButton", "保存")).is_err());
    }

    #[test]
    fn no_match_says_to_read_the_interface_again() {
        let t = tree(vec![element("0.1", "AXButton", Some("取消"))], false);
        let error = unique_match(&t, &find("AXButton", "保存"))
            .unwrap_err()
            .to_string();
        assert!(error.contains("重新读取界面"), "{error}");
    }

    #[test]
    fn two_matches_are_refused_rather_than_guessed() {
        let t = tree(
            vec![
                element("0.1", "AXButton", Some("保存")),
                element("0.2", "AXButton", Some("保存")),
            ],
            false,
        );
        let error = unique_match(&t, &find("AXButton", "保存"))
            .unwrap_err()
            .to_string();
        assert!(error.contains("2 个"), "{error}");
    }

    #[test]
    fn a_truncated_tree_is_refused_even_with_one_match() {
        let t = tree(vec![element("0.1", "AXButton", Some("保存"))], true);
        assert!(unique_match(&t, &find("AXButton", "保存")).is_err());
    }

    #[test]
    fn an_empty_name_is_refused() {
        let t = tree(vec![element("0.1", "AXButton", None)], false);
        assert!(unique_match(&t, &find("AXButton", "")).is_err());
    }

    #[test]
    fn an_unnamed_element_is_never_matched_by_name() {
        let t = tree(vec![element("0.1", "AXButton", None)], false);
        assert!(unique_match(&t, &find("AXButton", "AXButton")).is_err());
    }
}
