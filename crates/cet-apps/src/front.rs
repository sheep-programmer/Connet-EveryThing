//! Which application the user is working in right now.

use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FrontApp {
    pub bundle_id: String,
    /// The name the system shows for the app.
    pub name: String,
    /// A password manager or keychain app. The AI can be told it is in front, but cannot read or
    /// operate it; this flag lets a caller explain why instead of failing mysteriously.
    pub sensitive: bool,
}

/// Parse `lsappinfo info -only bundleid <asn>` output, which looks like
///
/// ```text
/// "Terminal" ASN:0x0-0x1d40d3f: (in front)
///     bundleID="com.apple.Terminal"
/// ```
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) fn parse_lsappinfo(output: &str) -> Result<FrontApp> {
    let name = output
        .lines()
        .find_map(|line| {
            let rest = line.trim_start().strip_prefix('"')?;
            let (name, tail) = rest.split_once('"')?;
            tail.trim_start()
                .starts_with("ASN:")
                .then(|| name.to_owned())
        })
        .unwrap_or_default();
    let bundle_id = output
        .lines()
        .find_map(|line| {
            let value = line.trim().strip_prefix("bundleID=\"")?;
            Some(value.split_once('"')?.0.to_owned())
        })
        .unwrap_or_default();
    ensure!(
        !bundle_id.is_empty(),
        "前台应用没有应用标识符（可能是没有应用包的进程）"
    );
    crate::validate_bundle_id(&bundle_id)?;
    let sensitive = crate::is_sensitive(&bundle_id);
    Ok(FrontApp {
        name: if name.is_empty() {
            bundle_id.clone()
        } else {
            name
        },
        bundle_id,
        sensitive,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_normal_report_gives_the_name_and_identifier() {
        let report = "\"Terminal\" ASN:0x0-0x1d40d3f: (in front) \n    bundleID=\"com.apple.Terminal\"\n    bundle path=[ NULL ] \n";
        let app = parse_lsappinfo(report).unwrap();
        assert_eq!(app.bundle_id, "com.apple.Terminal");
        assert_eq!(app.name, "Terminal");
        assert!(!app.sensitive);
    }

    #[test]
    fn a_name_with_spaces_and_non_ascii_text_is_kept() {
        let report = "\"文本 编辑\" ASN:0x0-0x1: (in front)\n    bundleID=\"com.apple.TextEdit\"\n";
        assert_eq!(parse_lsappinfo(report).unwrap().name, "文本 编辑");
    }

    #[test]
    fn a_password_manager_in_front_is_marked_sensitive() {
        let report =
            "\"Bitwarden\" ASN:0x0-0x2: (in front)\n    bundleID=\"com.bitwarden.desktop\"\n";
        assert!(parse_lsappinfo(report).unwrap().sensitive);
    }

    #[test]
    fn a_process_without_an_identifier_is_an_error_not_a_guess() {
        let report = "[ NULL ]  ASN:0x0-0x3: (in front)\n    bundle path=[ NULL ]\n";
        assert!(parse_lsappinfo(report).is_err());
        assert!(parse_lsappinfo("").is_err());
    }

    #[test]
    fn a_malformed_identifier_is_refused() {
        let report = "\"x\" ASN:0x0-0x4: (in front)\n    bundleID=\"../../bin/sh\"\n";
        assert!(parse_lsappinfo(report).is_err());
    }
}
