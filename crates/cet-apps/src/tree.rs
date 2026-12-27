//! Walking an accessibility tree and acting on one element of it.
//!
//! This is the part that decides what an agent may see and do, so it is written
//! against [`AxSource`] rather than the operating system. The macOS driver
//! implements the trait over `AXUIElement`; tests implement it over a fake tree.

#![cfg_attr(target_os = "android", allow(dead_code))]

use super::{
    MAX_CHILDREN_PER_NODE, MAX_TEXT_CHARS, MAX_TREE_DEPTH, MAX_TREE_NODES, UiAction, UiElement,
    UiTarget, UiTree,
};
use anyhow::{Result, bail, ensure};
use std::time::{Duration, Instant};

/// The part of an accessibility API the walker needs. The macOS driver implements
/// it over `AXUIElement`; tests implement it over a fake tree, so the shaping
/// rules (redaction, limits, path checks) are verified without a desktop session.
pub(crate) trait AxSource {
    type Node: Clone;

    fn windows(&self) -> Result<Vec<Self::Node>>;
    /// The window the user is working in, when the platform can say so.
    fn focused_window(&self) -> Option<Self::Node>;
    fn role(&self, node: &Self::Node) -> Option<String>;
    fn subrole(&self, node: &Self::Node) -> Option<String>;
    fn title(&self, node: &Self::Node) -> Option<String>;
    fn value(&self, node: &Self::Node) -> Option<String>;
    fn actions(&self, node: &Self::Node) -> Vec<String>;
    fn children(&self, node: &Self::Node) -> Vec<Self::Node>;
    fn perform(&self, node: &Self::Node, action: &str) -> Result<()>;
    fn set_text(&self, node: &Self::Node, text: &str) -> Result<()>;
}

/// Field names that mean the value is a secret even when the control is a plain text
/// field, as in web views and custom forms. Matched case-insensitively.
const SECRET_NAME_KEYWORDS: &[&str] = &[
    "密码",
    "口令",
    "密钥",
    "令牌",
    "验证码",
    "password",
    "passwd",
    "passphrase",
    "secret",
    "token",
    "api key",
    "apikey",
];

/// Whether a field's name says it holds a secret. Its value is withheld from the
/// tree, and an agent may not type into it.
fn name_looks_secret(name: &str) -> bool {
    let lower = name.to_lowercase();
    SECRET_NAME_KEYWORDS
        .iter()
        .any(|keyword| lower.contains(keyword))
}

pub(crate) const SECURE_ROLE: &str = "AXSecureTextField";

/// A password field. macOS reports it as `AXTextField` with the `AXSecureTextField`
/// subrole, so either place counts.
fn is_secure<S: AxSource>(source: &S, node: &S::Node, role: &str) -> bool {
    role == SECURE_ROLE || source.subrole(node).as_deref() == Some(SECURE_ROLE)
}
pub(crate) const TEXT_ROLES: &[&str] =
    &["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"];

/// The window every path starts from. Reading and acting both go through here, so an
/// element path can never resolve in a different window from the one it was read in.
fn root_window<S: AxSource>(source: &S) -> Result<Option<S::Node>> {
    if let Some(focused) = source.focused_window() {
        return Ok(Some(focused));
    }
    Ok(source.windows()?.into_iter().next())
}

/// Longest a whole tree read may take. Every accessibility call has its own short
/// timeout, but a sluggish app can answer each one in time and still take minutes,
/// and the read holds the daemon's runtime lock while it runs.
pub(crate) const TREE_TIME_BUDGET: Duration = Duration::from_secs(3);

pub(crate) fn read_tree<S: AxSource>(source: &S, bundle_id: &str) -> Result<UiTree> {
    read_tree_until(source, bundle_id, Instant::now() + TREE_TIME_BUDGET)
}

pub(crate) fn read_tree_until<S: AxSource>(
    source: &S,
    bundle_id: &str,
    deadline: Instant,
) -> Result<UiTree> {
    let Some(front) = root_window(source)? else {
        bail!("这个应用当前没有可见窗口");
    };
    let front = &front;
    let mut walk = Walk {
        budget: MAX_TREE_NODES,
        deadline,
        elements: Vec::new(),
        truncated: false,
    };
    walk.visit(source, front, "0".into(), 0);
    Ok(UiTree {
        bundle_id: bundle_id.into(),
        window: source.title(front).filter(|t| !t.is_empty()),
        elements: walk.elements,
        truncated: walk.truncated,
    })
}

struct Walk {
    budget: usize,
    deadline: Instant,
    elements: Vec<UiElement>,
    truncated: bool,
}

impl Walk {
    fn visit<S: AxSource>(&mut self, source: &S, node: &S::Node, id: String, depth: usize) {
        if self.budget == 0 || Instant::now() >= self.deadline {
            self.truncated = true;
            return;
        }
        self.budget -= 1;
        let role = source.role(node).unwrap_or_default();
        let name = source.title(node).filter(|t| !t.is_empty());
        // `secure` means "the value is withheld", for a password subrole or a secret name.
        let secure =
            is_secure(source, node, &role) || name.as_deref().is_some_and(name_looks_secret);
        let value = if secure {
            None
        } else {
            source
                .value(node)
                .filter(|v| !v.is_empty())
                .map(|v| clip(&v))
        };
        let actions = source.actions(node);
        if !actions.is_empty() || name.is_some() || value.is_some() {
            self.elements.push(UiElement {
                id: id.clone(),
                role,
                name: name.map(|n| clip(&n)),
                value,
                secure,
                actions,
            });
        }
        let children = source.children(node);
        if depth >= MAX_TREE_DEPTH {
            self.truncated |= !children.is_empty();
            return;
        }
        if children.len() > MAX_CHILDREN_PER_NODE {
            self.truncated = true;
        }
        for (index, child) in children.iter().take(MAX_CHILDREN_PER_NODE).enumerate() {
            self.visit(source, child, format!("{id}.{index}"), depth + 1);
        }
    }
}

fn clip(text: &str) -> String {
    if text.chars().count() <= MAX_TEXT_CHARS {
        return text.to_owned();
    }
    let mut clipped: String = text.chars().take(MAX_TEXT_CHARS).collect();
    clipped.push('…');
    clipped
}

/// Resolve an element path such as `0.2.1` against the current tree.
pub(crate) fn resolve<S: AxSource>(source: &S, path: &str) -> Result<S::Node> {
    let mut parts = path.split('.');
    ensure!(parts.next() == Some("0"), "元素路径必须从窗口 0 开始");
    let mut node =
        root_window(source)?.ok_or_else(|| anyhow::anyhow!("这个应用当前没有可见窗口"))?;
    for part in parts {
        let index: usize = part
            .parse()
            .map_err(|_| anyhow::anyhow!("元素路径无效：{path}"))?;
        node = source
            .children(&node)
            .into_iter()
            .take(MAX_CHILDREN_PER_NODE)
            .nth(index)
            .ok_or_else(|| anyhow::anyhow!("界面已变化，元素 {path} 不存在，请重新读取界面"))?;
    }
    Ok(node)
}

pub(crate) fn act<S: AxSource>(source: &S, target: &UiTarget, action: &UiAction) -> Result<()> {
    if let Some(expected) = &target.expect_window {
        let front = root_window(source)?
            .ok_or_else(|| anyhow::anyhow!("没有可操作的窗口，请先打开应用的窗口"))?;
        let now = source.title(&front).filter(|t| !t.is_empty());
        ensure!(
            now.as_deref() == Some(expected.as_str()),
            "前窗口已变化，现在是「{}」，不是「{expected}」，请重新读取界面",
            now.as_deref().unwrap_or("无标题")
        );
    }
    let node = resolve(source, &target.element)?;
    let role = source.role(&node).unwrap_or_default();
    ensure!(
        role == target.expect_role,
        "界面已变化：元素 {} 现在是 {role}，不是 {}，请重新读取界面",
        target.element,
        target.expect_role
    );
    // The tree reports names clipped; compare in the same form the caller was shown.
    let name = clip(&source.title(&node).unwrap_or_default());
    ensure!(
        name == target.expect_name.clone().unwrap_or_default(),
        "界面已变化：元素 {} 的名称已改变，请重新读取界面",
        target.element
    );
    match action {
        UiAction::Press => {
            ensure!(
                source.actions(&node).iter().any(|a| a == "AXPress"),
                "这个元素不支持按下操作"
            );
            source.perform(&node, "AXPress")
        }
        UiAction::SetText { text } => {
            ensure!(!is_secure(source, &node, &role), "密码框不能由 AI 填写");
            let name = source.title(&node).unwrap_or_default();
            ensure!(
                !name_looks_secret(&name),
                "这个文本框的名称像是在保存秘密，AI 不能填写"
            );
            ensure!(
                TEXT_ROLES.contains(&role.as_str()),
                "这个元素不是可编辑的文本框"
            );
            source.set_text(&node, text)
        }
    }
}
