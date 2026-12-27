//! macOS driver. Listing reads `.app` bundles directly; launching and pid lookup
//! use the system `open` and `lsappinfo` tools with argument arrays, never a
//! shell; trees and actions use the Accessibility API (`AXUIElement`).
//!
//! The accessibility calls need the process to be trusted. Without it the system
//! answers `kAXErrorAPIDisabled`, and that is reported as a permission problem
//! rather than an empty tree.

use crate::bundles::scan_bundles;
use crate::tree::{AxSource, act, read_tree};
use crate::{AppInventory, UiAction, UiTarget, UiTree};
use anyhow::{Context, Result, bail, ensure};
use std::{
    ffi::{CStr, c_char, c_void},
    path::PathBuf,
    process::Command,
    ptr,
};

type CFTypeRef = *const c_void;
type AXError = i32;

const AX_SUCCESS: AXError = 0;
const AX_ERROR_ILLEGAL_ARGUMENT: AXError = -25201;
const AX_ERROR_INVALID_UI_ELEMENT: AXError = -25202;
const AX_ERROR_CANNOT_COMPLETE: AXError = -25204;
const AX_ERROR_ATTRIBUTE_UNSUPPORTED: AXError = -25205;
const AX_ERROR_ACTION_UNSUPPORTED: AXError = -25206;
const AX_ERROR_API_DISABLED: AXError = -25211;
const AX_ERROR_NO_VALUE: AXError = -25212;
const CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

const MESSAGING_TIMEOUT_SECONDS: f32 = 2.0;
const PERMISSION_HINT: &str = "尚未授予辅助功能权限：请在 系统设置 › 隐私与安全性 › 辅助功能 中允许运行 CET 核心的程序（cetd 或 CET 应用），然后重试";

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXIsProcessTrusted() -> bool;
    fn AXUIElementCreateApplication(pid: i32) -> CFTypeRef;
    fn AXUIElementSetMessagingTimeout(element: CFTypeRef, timeout_seconds: f32) -> AXError;
    fn AXUIElementCopyAttributeValue(
        element: CFTypeRef,
        attribute: CFTypeRef,
        value: *mut CFTypeRef,
    ) -> AXError;
    fn AXUIElementSetAttributeValue(
        element: CFTypeRef,
        attribute: CFTypeRef,
        value: CFTypeRef,
    ) -> AXError;
    fn AXUIElementCopyActionNames(element: CFTypeRef, names: *mut CFTypeRef) -> AXError;
    fn AXUIElementPerformAction(element: CFTypeRef, action: CFTypeRef) -> AXError;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(value: CFTypeRef);
    fn CFRetain(value: CFTypeRef) -> CFTypeRef;
    fn CFGetTypeID(value: CFTypeRef) -> usize;
    fn CFStringGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFNumberGetValue(number: CFTypeRef, the_type: i32, value: *mut c_void) -> bool;
    fn CFBooleanGetTypeID() -> usize;
    fn CFBooleanGetValue(boolean: CFTypeRef) -> bool;
    fn CFArrayGetTypeID() -> usize;
    fn CFStringCreateWithBytes(
        allocator: CFTypeRef,
        bytes: *const u8,
        length: isize,
        encoding: u32,
        is_external: bool,
    ) -> CFTypeRef;
    fn CFStringGetLength(string: CFTypeRef) -> isize;
    fn CFStringGetMaximumSizeForEncoding(length: isize, encoding: u32) -> isize;
    fn CFStringGetCString(
        string: CFTypeRef,
        buffer: *mut c_char,
        size: isize,
        encoding: u32,
    ) -> bool;
    fn CFArrayGetCount(array: CFTypeRef) -> isize;
    fn CFArrayGetValueAtIndex(array: CFTypeRef, index: isize) -> CFTypeRef;
}

/// Owns one Core Foundation reference and releases it when dropped.
struct Cf(CFTypeRef);

impl Cf {
    /// Wrap a +1 reference returned by a `Create` or `Copy` function.
    ///
    /// # Safety
    /// `value` must be a non-null Core Foundation object that the caller owns.
    unsafe fn owned(value: CFTypeRef) -> Self {
        Self(value)
    }

    /// Retain a reference that someone else owns, such as an array item.
    ///
    /// # Safety
    /// `value` must be a live Core Foundation object.
    unsafe fn retained(value: CFTypeRef) -> Self {
        unsafe { CFRetain(value) };
        Self(value)
    }

    fn string(text: &str) -> Result<Self> {
        let value = unsafe {
            CFStringCreateWithBytes(
                ptr::null(),
                text.as_ptr(),
                text.len() as isize,
                CF_STRING_ENCODING_UTF8,
                false,
            )
        };
        ensure!(!value.is_null(), "无法创建无障碍字符串");
        Ok(unsafe { Self::owned(value) })
    }

    /// A text value, or a number or boolean rendered the way the tree shows state:
    /// checkboxes are `1` / `0`, sliders and progress bars are plain numbers.
    fn scalar_text(&self) -> Option<String> {
        if self.0.is_null() {
            return None;
        }
        let kind = unsafe { CFGetTypeID(self.0) };
        if kind == unsafe { CFBooleanGetTypeID() } {
            let on = unsafe { CFBooleanGetValue(self.0) };
            return Some(if on { "1" } else { "0" }.into());
        }
        if kind == unsafe { CFNumberGetTypeID() } {
            let mut number: f64 = 0.0;
            // kCFNumberFloat64Type: every AX numeric value fits without loss here.
            let ok =
                unsafe { CFNumberGetValue(self.0, 13, (&mut number as *mut f64).cast::<c_void>()) };
            if !ok || !number.is_finite() {
                return None;
            }
            return Some(if number.fract() == 0.0 {
                format!("{number:.0}")
            } else {
                number.to_string()
            });
        }
        self.text()
    }

    fn text(&self) -> Option<String> {
        if self.0.is_null() || unsafe { CFGetTypeID(self.0) } != unsafe { CFStringGetTypeID() } {
            return None;
        }
        let length = unsafe { CFStringGetLength(self.0) };
        let size =
            unsafe { CFStringGetMaximumSizeForEncoding(length, CF_STRING_ENCODING_UTF8) } + 1;
        let mut buffer = vec![0u8; size as usize];
        let ok = unsafe {
            CFStringGetCString(
                self.0,
                buffer.as_mut_ptr().cast::<c_char>(),
                size,
                CF_STRING_ENCODING_UTF8,
            )
        };
        if !ok {
            return None;
        }
        let text = CStr::from_bytes_until_nul(&buffer).ok()?;
        Some(text.to_string_lossy().into_owned())
    }

    /// Items of a CFArray, each retained. Anything that is not an array is empty.
    fn items(&self) -> Vec<Cf> {
        if self.0.is_null() || unsafe { CFGetTypeID(self.0) } != unsafe { CFArrayGetTypeID() } {
            return Vec::new();
        }
        let count = unsafe { CFArrayGetCount(self.0) };
        (0..count)
            .filter_map(|index| {
                let value = unsafe { CFArrayGetValueAtIndex(self.0, index) };
                (!value.is_null()).then(|| unsafe { Cf::retained(value) })
            })
            .collect()
    }
}

impl Clone for Cf {
    fn clone(&self) -> Self {
        unsafe { Self::retained(self.0) }
    }
}

impl Drop for Cf {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) };
    }
}

/// Read one attribute. Errors carry the AX code so callers can tell "no such
/// value" from "no permission".
fn attribute(element: &Cf, name: &str) -> std::result::Result<Cf, AXError> {
    let Ok(key) = Cf::string(name) else {
        return Err(AX_ERROR_ILLEGAL_ARGUMENT);
    };
    let mut value: CFTypeRef = ptr::null();
    let code = unsafe { AXUIElementCopyAttributeValue(element.0, key.0, &mut value) };
    if code != AX_SUCCESS {
        return Err(code);
    }
    if value.is_null() {
        return Err(AX_ERROR_NO_VALUE);
    }
    Ok(unsafe { Cf::owned(value) })
}

fn ax_message(code: AXError) -> String {
    let base = match code {
        AX_ERROR_API_DISABLED => PERMISSION_HINT,
        AX_ERROR_CANNOT_COMPLETE => "应用没有响应无障碍请求，可能正忙",
        AX_ERROR_INVALID_UI_ELEMENT => "界面元素已失效，请重新读取界面",
        AX_ERROR_ATTRIBUTE_UNSUPPORTED => "这个元素没有所需的属性",
        AX_ERROR_ACTION_UNSUPPORTED => "这个元素不支持该操作",
        AX_ERROR_ILLEGAL_ARGUMENT => "无障碍参数无效",
        _ => "无障碍接口返回错误",
    };
    format!("{base}（错误码 {code}）")
}

/// One application's accessibility root.
struct Live {
    app: Cf,
}

impl AxSource for Live {
    type Node = Cf;

    fn focused_window(&self) -> Option<Cf> {
        attribute(&self.app, "AXFocusedWindow")
            .or_else(|_| attribute(&self.app, "AXMainWindow"))
            .ok()
    }

    fn windows(&self) -> Result<Vec<Cf>> {
        match attribute(&self.app, "AXWindows") {
            Ok(list) => Ok(list.items()),
            Err(AX_ERROR_NO_VALUE) => Ok(Vec::new()),
            Err(code) => bail!("{}", ax_message(code)),
        }
    }

    fn role(&self, node: &Cf) -> Option<String> {
        attribute(node, "AXRole").ok()?.text()
    }

    fn subrole(&self, node: &Cf) -> Option<String> {
        attribute(node, "AXSubrole").ok()?.text()
    }

    fn title(&self, node: &Cf) -> Option<String> {
        attribute(node, "AXTitle")
            .ok()
            .and_then(|value| value.text())
            .or_else(|| attribute(node, "AXDescription").ok()?.text())
    }

    fn value(&self, node: &Cf) -> Option<String> {
        attribute(node, "AXValue").ok()?.scalar_text()
    }

    fn actions(&self, node: &Cf) -> Vec<String> {
        let mut names: CFTypeRef = ptr::null();
        let code = unsafe { AXUIElementCopyActionNames(node.0, &mut names) };
        if code != AX_SUCCESS || names.is_null() {
            return Vec::new();
        }
        let names = unsafe { Cf::owned(names) };
        names.items().iter().filter_map(Cf::text).collect()
    }

    fn children(&self, node: &Cf) -> Vec<Cf> {
        let children = attribute(node, "AXChildren")
            .map(|list| list.items())
            .unwrap_or_default();
        // Each element carries its own messaging timeout; the one set on the application
        // does not reliably reach the children, so every child gets it as it is handed out.
        for child in &children {
            unsafe { AXUIElementSetMessagingTimeout(child.0, MESSAGING_TIMEOUT_SECONDS) };
        }
        children
    }

    fn perform(&self, node: &Cf, action: &str) -> Result<()> {
        let name = Cf::string(action)?;
        let code = unsafe { AXUIElementPerformAction(node.0, name.0) };
        ensure!(code == AX_SUCCESS, "{}", ax_message(code));
        Ok(())
    }

    fn set_text(&self, node: &Cf, text: &str) -> Result<()> {
        let key = Cf::string("AXValue")?;
        let value = Cf::string(text)?;
        let code = unsafe { AXUIElementSetAttributeValue(node.0, key.0, value.0) };
        ensure!(code == AX_SUCCESS, "{}", ax_message(code));
        Ok(())
    }
}

fn run(program: &str, args: &[&str]) -> Result<String> {
    let output = Command::new(program)
        .args(args)
        .output()
        .with_context(|| format!("无法运行 {program}"))?;
    ensure!(output.status.success(), "{program} 执行失败");
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Parse `lsappinfo info -only pid` output, which looks like `pid = 485`.
fn parse_pid(output: &str) -> Option<i32> {
    let rest = output.split("pid = ").nth(1)?;
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok().filter(|pid: &i32| *pid > 0)
}

/// Process id of a running app, found through Launch Services.
fn pid_of(bundle_id: &str) -> Result<i32> {
    let found = run(
        "/usr/bin/lsappinfo",
        &["find", &format!("bundleid={bundle_id}")],
    )?;
    let asn = found.lines().next().unwrap_or_default().trim();
    ensure!(asn.starts_with("ASN:"), "应用没有在运行，请先打开它");
    let info = run("/usr/bin/lsappinfo", &["info", "-only", "pid", asn])?;
    parse_pid(&info).context("无法读取应用进程")
}

fn live_app(bundle_id: &str) -> Result<Live> {
    ensure!(unsafe { AXIsProcessTrusted() }, PERMISSION_HINT);
    let pid = pid_of(bundle_id)?;
    let app = unsafe { AXUIElementCreateApplication(pid) };
    ensure!(!app.is_null(), "无法连接到应用的无障碍接口");
    let app = unsafe { Cf::owned(app) };
    // A hung app must not hold the daemon's runtime lock for the default timeout.
    // If the call fails the default applies, so the result is deliberately ignored.
    unsafe { AXUIElementSetMessagingTimeout(app.0, MESSAGING_TIMEOUT_SECONDS) };
    Ok(Live { app })
}

fn app_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = [
        "/Applications",
        "/Applications/Utilities",
        "/System/Applications",
        "/System/Applications/Utilities",
    ]
    .iter()
    .map(PathBuf::from)
    .collect();
    if let Some(home) = std::env::var_os("HOME") {
        dirs.push(PathBuf::from(home).join("Applications"));
    }
    dirs
}

pub(super) fn inventory() -> AppInventory {
    AppInventory {
        supported: true,
        reason: String::new(),
        accessibility_trusted: unsafe { AXIsProcessTrusted() },
        apps: scan_bundles(&app_dirs()),
    }
}

pub(super) fn launch(bundle_id: &str) -> Result<()> {
    run("/usr/bin/open", &["-b", bundle_id]).map(|_| ())
}

pub(super) fn ui_tree(bundle_id: &str) -> Result<UiTree> {
    let app = live_app(bundle_id)?;
    read_tree(&app, bundle_id)
}

pub(super) fn ui_act(target: &UiTarget, action: &UiAction) -> Result<()> {
    let app = live_app(&target.bundle_id)?;
    act(&app, target, action)
}

pub(super) fn front_app() -> Result<super::FrontApp> {
    let front = run("/usr/bin/lsappinfo", &["front"])?;
    let asn = front.lines().next().unwrap_or_default().trim();
    ensure!(asn.starts_with("ASN:"), "现在没有前台应用");
    let info = run(
        "/usr/bin/lsappinfo",
        &["info", "-only", "bundleid", "-only", "name", asn],
    )?;
    super::front::parse_lsappinfo(&info)
}

pub(super) fn app_logs(bundle_id: &str, options: &super::LogOptions) -> Result<super::AppLogs> {
    let executable = super::bundles::executable_for(&app_dirs(), bundle_id)?;
    let args = super::logs::unified_log_args(&executable, options.minutes)?;
    let raw = super::logs::run_capped("/usr/bin/log", &args)?;
    let (lines, truncated) = super::logs::finish(&raw, options);
    Ok(super::AppLogs {
        source: "macos-unified-log".into(),
        executable,
        lines,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::parse_pid;

    #[test]
    fn pid_is_read_from_lsappinfo_output() {
        assert_eq!(
            parse_pid("[ NULL ]\n    pid = 485 !cgsConnection"),
            Some(485)
        );
        assert_eq!(parse_pid(""), None);
        assert_eq!(parse_pid("pid = 0"), None);
    }
}
