//! Windows driver: installed apps come from the Start menu (`Get-StartApps`), a running
//! app's windows are found through UI Automation, and a launch runs
//! `explorer.exe shell:AppsFolder\<AppID>` with the AppID as a plain argument.
//!
//! An app's identifier is `win.<readable AppID>.<hash>`. The readable part keeps the
//! password-manager keywords visible to the shared checks; the hash keeps two apps
//! with similar names apart. A launch only resolves an identifier that a fresh scan
//! produced, so the caller never supplies a command.
//!
//! The UI Automation calls compile and are cross-checked for Windows, but they have
//! not been run on Windows yet; the parsing and mapping below are tested on any host.

use crate::{
    AppEntry, AppInventory, UiAction, UiTarget, UiTree,
    tree::{AxSource, act, read_tree},
};
use anyhow::{Context, Result, ensure};
use std::process::Command;
use windows::{
    Win32::{
        Foundation::HWND,
        System::Com::{
            CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
        },
        UI::{
            Accessibility::{
                CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationInvokePattern,
                IUIAutomationTreeWalker, IUIAutomationValuePattern, UIA_InvokePatternId,
                UIA_ValuePatternId,
            },
            WindowsAndMessaging::GetForegroundWindow,
        },
    },
    core::{BSTR, Interface},
};

// ---------------------------------------------------------------- the Start list

/// One entry from the Start menu list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StartApp {
    pub bundle_id: String,
    pub name: String,
    pub app_id: String,
}

/// The identifier for a Windows AppID: readable where possible, unique always.
pub(crate) fn bundle_id_for(app_id: &str) -> String {
    let readable: String = app_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c
            } else {
                '-'
            }
        })
        .take(160)
        .collect();
    let hash = blake3::hash(app_id.as_bytes()).to_hex();
    let short = &hash.as_str()[..12];
    format!("win.{readable}.{short}")
}

/// Parses `ConvertTo-Csv` output with a `Name` and an `AppID` column. Quoted fields
/// may contain commas and doubled quotes, as PowerShell writes them.
pub(crate) fn parse_start_apps_csv(text: &str) -> Vec<StartApp> {
    let mut apps = Vec::new();
    let mut columns: Option<(usize, usize)> = None;
    for line in text.lines() {
        let fields = split_csv(line);
        match columns {
            None => {
                let name = fields.iter().position(|f| f == "Name");
                let app_id = fields.iter().position(|f| f == "AppID");
                if let (Some(name), Some(app_id)) = (name, app_id) {
                    columns = Some((name, app_id));
                }
            }
            Some((name_at, app_id_at)) => {
                let (Some(name), Some(app_id)) = (fields.get(name_at), fields.get(app_id_at))
                else {
                    continue;
                };
                if app_id.is_empty() || name.is_empty() {
                    continue;
                }
                apps.push(StartApp {
                    bundle_id: bundle_id_for(app_id),
                    name: name.clone(),
                    app_id: app_id.clone(),
                });
            }
        }
    }
    apps.sort_by_key(|a| a.name.to_lowercase());
    apps
}

fn split_csv(line: &str) -> Vec<String> {
    let mut fields = Vec::new();
    let mut current = String::new();
    let mut quoted = false;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        match (c, quoted) {
            ('"', true) if chars.peek() == Some(&'"') => {
                current.push('"');
                chars.next();
            }
            ('"', _) => quoted = !quoted,
            (',', false) => fields.push(std::mem::take(&mut current)),
            (c, _) => current.push(c),
        }
    }
    fields.push(current);
    fields
}

/// Runs the fixed PowerShell command. Only the output encoding is set, so names with
/// non-ASCII characters survive the pipe.
fn start_apps() -> Result<Vec<StartApp>> {
    let output = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; \
             Get-StartApps | ConvertTo-Csv -NoTypeInformation",
        ])
        .output()
        .context("无法读取开始菜单应用列表")?;
    ensure!(output.status.success(), "读取开始菜单应用列表失败");
    Ok(parse_start_apps_csv(&String::from_utf8_lossy(
        &output.stdout,
    )))
}

fn find_start_app(bundle_id: &str) -> Result<StartApp> {
    start_apps()?
        .into_iter()
        .find(|app| app.bundle_id == bundle_id)
        .with_context(|| format!("没有找到应用「{bundle_id}」，请先在设备上安装它"))
}

// ---------------------------------------------------------------- roles

/// Maps a UI Automation control type to the AX name the shared rules use. A password
/// edit box becomes a secure field, so its value is never returned.
pub(crate) fn ax_role(control_type: i32, password: bool) -> String {
    if control_type == 50004 && password {
        return "AXSecureTextField".into();
    }
    let mapped = match control_type {
        50000 => "AXButton",
        50002 => "AXCheckBox",
        50003 => "AXComboBox",
        50004 => "AXTextField",
        50005 => "AXLink",
        50006 => "AXImage",
        50008 => "AXList",
        50009 => "AXMenu",
        50010 => "AXMenuBar",
        50011 => "AXMenuItem",
        50012 => "AXProgressIndicator",
        50013 => "AXRadioButton",
        50014 => "AXScrollBar",
        50015 => "AXSlider",
        50016 => "AXIncrementor",
        50017 => "AXStatusBar",
        50018 => "AXTabGroup",
        50020 => "AXStaticText",
        50021 => "AXToolbar",
        50023 => "AXOutline",
        50028 => "AXTable",
        50032 => "AXWindow",
        50026 | 50033 | 50037 | 50038 => "AXGroup",
        other => return format!("AXControlType{other}"),
    };
    mapped.to_owned()
}

/// Whether a window title belongs to the named application. Titles usually contain the
/// name, but matching is case-insensitive and by containment, not equality.
pub(crate) fn title_matches(title: &str, app_name: &str) -> bool {
    !app_name.is_empty() && title.to_lowercase().contains(&app_name.to_lowercase())
}

// ---------------------------------------------------------------- UI Automation

fn automation() -> Result<IUIAutomation> {
    // Already-initialised threads return an informational result, which is fine here.
    let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) }
        .context("无法启动 UI Automation")
}

/// The top-level windows of the application that matches a Start entry.
fn app_windows(automation: &IUIAutomation, name: &str) -> Result<Vec<IUIAutomationElement>> {
    let walker = unsafe { automation.ControlViewWalker() }.context("无法遍历窗口")?;
    let root = unsafe { automation.GetRootElement() }.context("无法读取桌面")?;
    let mut matches = Vec::new();
    let mut child = unsafe { walker.GetFirstChildElement(&root) }.ok();
    while let Some(window) = child {
        let title = unsafe { window.CurrentName() }
            .map(|t| t.to_string())
            .unwrap_or_default();
        if title_matches(&title, name) {
            matches.push(window.clone());
        }
        child = unsafe { walker.GetNextSiblingElement(&window) }.ok();
    }
    Ok(matches)
}

struct WinTree {
    walker: IUIAutomationTreeWalker,
    windows: Vec<IUIAutomationElement>,
    foreground: HWND,
}

impl WinTree {
    fn password(&self, node: &IUIAutomationElement) -> bool {
        unsafe { node.CurrentIsPassword() }
            .map(|b| b.as_bool())
            .unwrap_or(false)
    }

    fn pattern<T: Interface>(&self, node: &IUIAutomationElement, id: i32) -> Option<T> {
        let pattern = unsafe {
            node.GetCurrentPattern(windows::Win32::UI::Accessibility::UIA_PATTERN_ID(id))
        }
        .ok()?;
        pattern.cast::<T>().ok()
    }
}

impl AxSource for WinTree {
    type Node = IUIAutomationElement;

    fn windows(&self) -> Result<Vec<IUIAutomationElement>> {
        Ok(self.windows.clone())
    }

    fn focused_window(&self) -> Option<IUIAutomationElement> {
        self.windows
            .iter()
            .find(|w| unsafe { w.CurrentNativeWindowHandle() }.is_ok_and(|h| h == self.foreground))
            .cloned()
    }

    fn role(&self, node: &IUIAutomationElement) -> Option<String> {
        let control = unsafe { node.CurrentControlType() }.ok()?;
        Some(ax_role(control.0, self.password(node)))
    }

    fn subrole(&self, _node: &IUIAutomationElement) -> Option<String> {
        None
    }

    fn title(&self, node: &IUIAutomationElement) -> Option<String> {
        unsafe { node.CurrentName() }
            .ok()
            .map(|t| t.to_string())
            .filter(|t| !t.is_empty())
    }

    fn value(&self, node: &IUIAutomationElement) -> Option<String> {
        if self.password(node) {
            return None;
        }
        let value: IUIAutomationValuePattern = self.pattern(node, UIA_ValuePatternId.0)?;
        unsafe { value.CurrentValue() }
            .ok()
            .map(|v| v.to_string())
            .filter(|v| !v.is_empty())
    }

    fn actions(&self, node: &IUIAutomationElement) -> Vec<String> {
        let invoke: Option<IUIAutomationInvokePattern> = self.pattern(node, UIA_InvokePatternId.0);
        if invoke.is_some() {
            vec!["AXPress".into()]
        } else {
            Vec::new()
        }
    }

    fn children(&self, node: &IUIAutomationElement) -> Vec<IUIAutomationElement> {
        let mut children = Vec::new();
        let mut child = unsafe { self.walker.GetFirstChildElement(node) }.ok();
        while let Some(element) = child {
            children.push(element.clone());
            child = unsafe { self.walker.GetNextSiblingElement(&element) }.ok();
        }
        children
    }

    fn perform(&self, node: &IUIAutomationElement, action: &str) -> Result<()> {
        ensure!(action == "AXPress", "unsupported action {action}");
        let invoke: IUIAutomationInvokePattern = self
            .pattern(node, UIA_InvokePatternId.0)
            .context("这个元素不支持按下操作")?;
        unsafe { invoke.Invoke() }.context("按下失败")
    }

    fn set_text(&self, node: &IUIAutomationElement, text: &str) -> Result<()> {
        let value: IUIAutomationValuePattern = self
            .pattern(node, UIA_ValuePatternId.0)
            .context("这个元素不能编辑文本")?;
        let text = BSTR::from(text);
        unsafe { value.SetValue(&text) }.context("写入文本失败")
    }
}

// ---------------------------------------------------------------- public driver

pub(super) fn inventory() -> AppInventory {
    let apps = match start_apps() {
        Ok(list) => list
            .into_iter()
            .map(|app| AppEntry {
                bundle_id: app.bundle_id,
                name: app.name,
                version: String::new(),
                path: app.app_id,
            })
            .collect(),
        Err(_) => Vec::new(),
    };
    AppInventory {
        supported: true,
        reason: String::new(),
        accessibility_trusted: automation().is_ok(),
        apps,
    }
}

pub(super) fn launch(bundle_id: &str) -> Result<()> {
    let app = find_start_app(bundle_id)?;
    // explorer.exe takes the shell path as one argument; nothing is run through a shell.
    Command::new("explorer.exe")
        .arg(format!("shell:AppsFolder\\{}", app.app_id))
        .spawn()
        .context("无法启动应用")?;
    Ok(())
}

fn tree_for(bundle_id: &str) -> Result<(String, WinTree)> {
    let app = find_start_app(bundle_id)?;
    let automation = automation()?;
    let windows = app_windows(&automation, &app.name)?;
    ensure!(
        !windows.is_empty(),
        "「{}」没有在运行，请先打开它",
        app.name
    );
    let walker = unsafe { automation.ControlViewWalker() }.context("无法遍历窗口")?;
    let foreground = unsafe { GetForegroundWindow() };
    Ok((
        app.name,
        WinTree {
            walker,
            windows,
            foreground,
        },
    ))
}

pub(super) fn ui_tree(bundle_id: &str) -> Result<UiTree> {
    let (_, tree) = tree_for(bundle_id)?;
    read_tree(&tree, bundle_id)
}

pub(super) fn ui_act(target: &UiTarget, action: &UiAction) -> Result<()> {
    let (_, tree) = tree_for(&target.bundle_id)?;
    act(&tree, target, action)
}

pub(super) fn front_app() -> Result<super::FrontApp> {
    anyhow::bail!("Windows 暂不支持读取前台应用")
}

pub(super) fn app_logs(_bundle_id: &str, _options: &super::LogOptions) -> Result<super::AppLogs> {
    anyhow::bail!("Windows 暂不支持读取应用日志")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_identifier_keeps_the_name_readable_and_stays_unique() {
        let a = bundle_id_for("KeePassXCTeam.KeePassXC_abc!KeePassXC");
        assert!(
            a.starts_with("win.KeePassXCTeam.KeePassXC-abc-KeePassXC."),
            "{a}"
        );
        // Two AppIDs that sanitise to the same text still get different identifiers.
        assert_ne!(bundle_id_for("a_b"), bundle_id_for("a-b"));
        // The identifier must pass the shared format check.
        assert!(crate::validate_bundle_id(&a).is_ok());
        assert!(
            crate::is_sensitive(&a),
            "password managers stay recognisable by id"
        );
    }

    #[test]
    fn the_start_list_is_parsed_with_quoted_fields() {
        let csv = "\"Name\",\"AppID\"\n\
                   \"Notepad\",\"Microsoft.WindowsNotepad_8wekyb3d8bbwe!App\"\n\
                   \"Office, Word\",\"C:\\\\Program Files\\\\Word.exe\"\n\
                   \"Quote \"\"me\"\"\",\"\"\n";
        let apps = parse_start_apps_csv(csv);
        let names: Vec<&str> = apps.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["Notepad", "Office, Word"]);
        assert_eq!(apps[1].app_id, "C:\\Program Files\\Word.exe");
    }

    #[test]
    fn control_types_map_to_the_shared_ax_names() {
        assert_eq!(ax_role(50000, false), "AXButton");
        assert_eq!(ax_role(50004, false), "AXTextField");
        assert_eq!(ax_role(50004, true), "AXSecureTextField");
        assert_eq!(ax_role(50032, false), "AXWindow");
        assert_eq!(ax_role(99999, false), "AXControlType99999");
    }

    #[test]
    fn a_window_belongs_to_an_app_by_its_name_not_its_exact_title() {
        assert!(title_matches("Untitled - Notepad", "Notepad"));
        assert!(title_matches("notepad", "Notepad"));
        assert!(!title_matches("Calculator", "Notepad"));
        assert!(!title_matches("anything", ""));
    }
}
