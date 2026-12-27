//! Stand-in for platforms without an accessibility driver. Every entry point says so
//! plainly; nothing here returns made-up apps or trees.

use crate::{AppInventory, UiAction, UiTarget, UiTree};
use anyhow::{Result, bail};

pub(super) fn inventory() -> AppInventory {
    AppInventory {
        supported: false,
        reason: "当前平台还没有应用清单实现".into(),
        accessibility_trusted: false,
        apps: Vec::new(),
    }
}

pub(super) fn launch(_bundle_id: &str) -> Result<()> {
    bail!("当前平台还不能启动应用")
}

pub(super) fn ui_tree(_bundle_id: &str) -> Result<UiTree> {
    bail!("当前平台还不能读取应用的界面结构")
}

pub(super) fn ui_act(_target: &UiTarget, _action: &UiAction) -> Result<()> {
    bail!("当前平台还不能操作应用的界面")
}

pub(super) fn front_app() -> Result<super::FrontApp> {
    bail!("这个平台暂不支持读取前台应用")
}

pub(super) fn app_logs(_bundle_id: &str, _options: &super::LogOptions) -> Result<super::AppLogs> {
    bail!("这个平台暂不支持读取应用日志")
}
