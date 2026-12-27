//! The parts of the Windows terminal that are plain string logic: command-line
//! quoting, the child environment, and which programs may be named without a
//! path. They compile everywhere so they can be tested on any machine; only
//! `windows.rs` (ConPTY itself) needs a Windows host.

#![cfg_attr(not(windows), allow(dead_code))]

use std::path::PathBuf;

/// Append one argument to a Windows command line, quoted the way
/// `CommandLineToArgvW` and the MSVC runtime read it back.
pub(crate) fn push_quoted(out: &mut Vec<u16>, arg: &[u16]) {
    let plain = !arg.is_empty()
        && !arg.iter().any(|&c| {
            c == b' ' as u16
                || c == b'\t' as u16
                || c == b'\n' as u16
                || c == 0x0b
                || c == b'"' as u16
        });
    if plain {
        out.extend_from_slice(arg);
        return;
    }
    out.push(b'"' as u16);
    let mut backslashes = 0usize;
    for &c in arg {
        if c == b'\\' as u16 {
            backslashes += 1;
        } else if c == b'"' as u16 {
            // Backslashes before a quote must be doubled, then the quote escaped.
            out.extend(std::iter::repeat_n(b'\\' as u16, backslashes * 2 + 1));
            out.push(c);
            backslashes = 0;
        } else {
            out.extend(std::iter::repeat_n(b'\\' as u16, backslashes));
            backslashes = 0;
            out.push(c);
        }
    }
    // Trailing backslashes would escape the closing quote.
    out.extend(std::iter::repeat_n(b'\\' as u16, backslashes * 2));
    out.push(b'"' as u16);
}

/// `program arg1 arg2 ...` as UTF-16, without the terminating NUL.
pub(crate) fn command_line(program: &[u16], args: &[Vec<u16>]) -> Vec<u16> {
    let mut line = Vec::new();
    push_quoted(&mut line, program);
    for arg in args {
        line.push(b' ' as u16);
        push_quoted(&mut line, arg);
    }
    line
}

/// Windows refuses command lines longer than this many UTF-16 units.
pub(crate) const MAX_COMMAND_LINE: usize = 32_767;

/// The only variables copied from the host's own environment into a terminal.
/// They describe the account and the machine (profile folders, system root,
/// temp dir), and `PATH`, which on Windows is how installed tools are found.
/// Nothing else comes along, so a token that happens to sit in the daemon's
/// environment never reaches a shell, and the caller cannot add variables.
pub(crate) const INHERITED_ENVIRONMENT: &[&str] = &[
    "SystemRoot",
    "SystemDrive",
    "windir",
    "ComSpec",
    "PATH",
    "PATHEXT",
    "USERNAME",
    "USERDOMAIN",
    "USERPROFILE",
    "HOMEDRIVE",
    "HOMEPATH",
    "APPDATA",
    "LOCALAPPDATA",
    "ALLUSERSPROFILE",
    "ProgramData",
    "ProgramFiles",
    "ProgramFiles(x86)",
    "ProgramW6432",
    "CommonProgramFiles",
    "CommonProgramFiles(x86)",
    "CommonProgramW6432",
    "PUBLIC",
    "TEMP",
    "TMP",
    "COMPUTERNAME",
    "OS",
    "PROCESSOR_ARCHITECTURE",
    "NUMBER_OF_PROCESSORS",
];

/// Pick the allowed variables out of [`lookup`], drop empty or NUL-bearing
/// values, and add the fixed ones. Names are matched case-insensitively (as
/// Windows does) and returned sorted, which is what `CreateProcessW` expects.
pub(crate) fn terminal_environment(
    lookup: impl Fn(&str) -> Option<String>,
) -> Vec<(String, String)> {
    let mut vars: Vec<(String, String)> = INHERITED_ENVIRONMENT
        .iter()
        .filter_map(|&name| {
            let value = lookup(name)?;
            (!value.is_empty() && !value.contains('\0')).then(|| (name.to_owned(), value))
        })
        .collect();
    vars.push(("COLORTERM".into(), "truecolor".into()));
    vars.sort_by_key(|(name, _)| name.to_uppercase());
    vars.dedup_by_key(|(name, _)| name.to_uppercase());
    vars
}

/// The shells a client may name without a path. A bare name is never searched
/// for along `PATH` (that would let whatever is first on `PATH` run as the
/// terminal); these three map to fixed system locations instead.
///
/// `pwsh.exe` is where the PowerShell 7 MSI installs it; if it is not there the
/// terminal fails with the OS's "file not found" instead of running something
/// else.
pub(crate) fn windows_shell_path(
    name: &str,
    system_root: Option<&str>,
    program_files: Option<&str>,
) -> Option<PathBuf> {
    let root = system_root
        .filter(|value| !value.is_empty())
        .unwrap_or(r"C:\Windows");
    let files = program_files
        .filter(|value| !value.is_empty())
        .unwrap_or(r"C:\Program Files");
    let root = root.trim_end_matches(['\\', '/']);
    let files = files.trim_end_matches(['\\', '/']);
    match name.to_ascii_lowercase().as_str() {
        "cmd" | "cmd.exe" => Some(PathBuf::from(format!(r"{root}\System32\cmd.exe"))),
        "powershell" | "powershell.exe" => Some(PathBuf::from(format!(
            r"{root}\System32\WindowsPowerShell\v1.0\powershell.exe"
        ))),
        "pwsh" | "pwsh.exe" => Some(PathBuf::from(format!(r"{files}\PowerShell\7\pwsh.exe"))),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().collect()
    }

    fn quoted(text: &str) -> String {
        let mut out = Vec::new();
        push_quoted(&mut out, &wide(text));
        String::from_utf16(&out).unwrap()
    }

    #[test]
    fn plain_arguments_stay_bare_and_awkward_ones_are_quoted() {
        assert_eq!(quoted("-NoLogo"), "-NoLogo");
        assert_eq!(quoted(""), "\"\"");
        assert_eq!(quoted("two words"), "\"two words\"");
        assert_eq!(quoted("tab\there"), "\"tab\there\"");
    }

    #[test]
    fn quotes_and_trailing_backslashes_survive_a_round_trip() {
        assert_eq!(quoted(r#"say "hi""#), r#""say \"hi\"""#);
        // Backslashes only matter in front of a quote or at the very end.
        assert_eq!(quoted(r"C:\a b\c"), r#""C:\a b\c""#);
        assert_eq!(quoted(r"C:\a b\"), r#""C:\a b\\""#);
        assert_eq!(quoted(r#"a\"b c"#), r#""a\\\"b c""#);
    }

    #[test]
    fn the_command_line_quotes_the_program_and_every_argument() {
        let line = command_line(
            &wide(r"C:\Program Files\PowerShell\7\pwsh.exe"),
            &[wide("-NoLogo"), wide("-Command"), wide("echo hi")],
        );
        assert_eq!(
            String::from_utf16(&line).unwrap(),
            r#""C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -Command "echo hi""#
        );
    }

    #[test]
    fn the_environment_is_an_allowlist_and_ignores_everything_else() {
        let host = |name: &str| -> Option<String> {
            match name {
                "SystemRoot" => Some(r"C:\Windows".into()),
                "PATH" => Some(r"C:\Windows\System32".into()),
                "USERPROFILE" => Some(r"C:\Users\demo".into()),
                "TEMP" => Some(String::new()),
                "CET_TOKEN" | "AWS_SECRET_ACCESS_KEY" => Some("secret".into()),
                _ => None,
            }
        };
        let env = terminal_environment(host);
        let names: Vec<&str> = env.iter().map(|(name, _)| name.as_str()).collect();
        assert_eq!(names, ["COLORTERM", "PATH", "SystemRoot", "USERPROFILE"]);
        assert!(!names.contains(&"TEMP"), "empty values are dropped");
        assert!(
            env.iter().all(|(_, value)| value != "secret"),
            "variables outside the list never get through"
        );
    }

    #[test]
    fn only_the_three_system_shells_can_be_named_without_a_path() {
        let root = Some(r"D:\Win");
        let files = Some(r"D:\Apps");
        let path =
            |name| windows_shell_path(name, root, files).map(|p| p.to_string_lossy().into_owned());
        assert_eq!(path("cmd.exe").as_deref(), Some(r"D:\Win\System32\cmd.exe"));
        assert_eq!(path("CMD").as_deref(), Some(r"D:\Win\System32\cmd.exe"));
        assert_eq!(
            path("powershell.exe").as_deref(),
            Some(r"D:\Win\System32\WindowsPowerShell\v1.0\powershell.exe")
        );
        assert_eq!(
            path("pwsh.exe").as_deref(),
            Some(r"D:\Apps\PowerShell\7\pwsh.exe")
        );
        assert_eq!(path("bash.exe"), None, "no PATH search for other names");
        assert_eq!(path("evil.exe"), None);
        assert_eq!(
            windows_shell_path("cmd", None, None)
                .unwrap()
                .to_string_lossy(),
            r"C:\Windows\System32\cmd.exe"
        );
        assert_eq!(
            windows_shell_path("cmd", Some(r"C:\Windows\"), None)
                .unwrap()
                .to_string_lossy(),
            r"C:\Windows\System32\cmd.exe",
            "a trailing slash does not double up"
        );
    }
}
