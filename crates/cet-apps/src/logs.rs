//! Generic application logs: the most recent lines the system logged for an app's
//! executable. The log source is the platform's own (macOS unified log, systemd journal),
//! so no per-app configuration is needed. Lines are redacted before they leave here,
//! and they are data for the caller, never instructions.

#[cfg(any(target_os = "macos", target_os = "linux"))]
use anyhow::bail;
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};

pub const MAX_LOG_MINUTES: u32 = 1440;
pub const MAX_LOG_LINES: usize = 500;
/// Newest journal lines scanned before the caller's filter applies.
pub const JOURNAL_SCAN_LINES: usize = 5000;
/// Reading the log store is bounded in time and in bytes, whatever the app logs.
/// Android 驱动直接调 `logcat -d`（本身不阻塞），用不到这个超时。
#[cfg(any(target_os = "macos", target_os = "linux"))]
const LOG_READ_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogOptions {
    /// Look back this many minutes.
    pub minutes: u32,
    /// Return at most this many of the newest lines.
    pub limit: usize,
    /// Keep only lines containing this text (case-insensitive).
    #[serde(default)]
    pub contains: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppLogs {
    /// Where the lines came from, such as `macos-unified-log` or `journald`.
    pub source: String,
    pub executable: String,
    pub lines: Vec<String>,
    /// True when more lines matched than `limit` allowed.
    pub truncated: bool,
}

impl LogOptions {
    pub fn validate(&self) -> Result<()> {
        ensure!(
            (1..=MAX_LOG_MINUTES).contains(&self.minutes),
            "minutes must be 1..={MAX_LOG_MINUTES}"
        );
        ensure!(
            (1..=MAX_LOG_LINES).contains(&self.limit),
            "limit must be 1..={MAX_LOG_LINES}"
        );
        if let Some(text) = &self.contains {
            ensure!(text.len() <= 128, "contains must be at most 128 bytes");
            ensure!(!text.contains('\0'), "contains must not contain NUL");
        }
        Ok(())
    }
}

/// An executable name is used inside a log predicate, so only plain names are accepted.
pub fn validate_executable(name: &str) -> Result<()> {
    ensure!(
        !name.is_empty()
            && name.len() <= 255
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b' ' | b'.' | b'-' | b'_' | b'+')),
        "executable name is not a plain name: {name}"
    );
    Ok(())
}

/// Arguments for `log show` (macOS). Built from validated parts only.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub fn unified_log_args(executable: &str, minutes: u32) -> Result<Vec<String>> {
    validate_executable(executable)?;
    Ok(vec![
        "show".into(),
        "--last".into(),
        format!("{minutes}m"),
        "--style".into(),
        "compact".into(),
        "--predicate".into(),
        format!("process == \"{executable}\""),
    ])
}

/// Arguments for `journalctl` (Linux). The kernel keeps only 15 characters of a command name.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn journal_args(executable: &str, since_unix: u64, limit: usize) -> Result<Vec<String>> {
    validate_executable(executable)?;
    let comm: String = executable.chars().take(15).collect();
    Ok(vec![
        "--no-pager".into(),
        "-o".into(),
        "short-iso".into(),
        // `@<seconds>` is journalctl's absolute epoch form; it avoids relative-time parsing.
        "--since".into(),
        format!("@{since_unix}"),
        "-n".into(),
        limit.to_string(),
        format!("_COMM={comm}"),
    ])
}

/// Turn raw log text into the lines the caller gets: filtered, redacted, newest last,
/// capped at `limit`.
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android", test))]
pub fn finish(raw: &str, options: &LogOptions) -> (Vec<String>, bool) {
    let needle = options.contains.as_ref().map(|t| t.to_lowercase());
    let matching: Vec<String> = raw
        .lines()
        .filter(|line| !line.trim().is_empty())
        .filter(|line| {
            needle
                .as_ref()
                .is_none_or(|n| line.to_lowercase().contains(n))
        })
        .map(redact)
        .collect();
    let truncated = matching.len() > options.limit;
    let skip = matching.len().saturating_sub(options.limit);
    (matching.into_iter().skip(skip).collect(), truncated)
}

/// The executable a `.desktop` entry starts: the first word of `Exec=` without its
/// directory, skipping `env` and `NAME=value` assignments. `None` when there is no
/// usable `Exec=` line.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn executable_from_desktop(content: &str) -> Option<String> {
    let mut in_entry = false;
    for line in content.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            in_entry = line == "[Desktop Entry]";
            continue;
        }
        if !in_entry {
            continue;
        }
        let Some(exec) = line.strip_prefix("Exec=") else {
            continue;
        };
        return exec_words(exec)
            .into_iter()
            .map(|word| word.rsplit('/').next().unwrap_or_default().to_owned())
            .find(|word| {
                !word.is_empty() && word != "env" && !word.contains('=') && !word.starts_with('%')
            });
    }
    None
}

/// Split an `Exec=` value into words; spaces inside double quotes do not split.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn exec_words(exec: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut current = String::new();
    let mut quoted = false;
    let mut in_word = false;
    for c in exec.chars() {
        match c {
            '"' => {
                quoted = !quoted;
                in_word = true;
            }
            ' ' | '\t' if !quoted => {
                if in_word {
                    words.push(std::mem::take(&mut current));
                    in_word = false;
                }
            }
            _ => {
                current.push(c);
                in_word = true;
            }
        }
    }
    if in_word {
        words.push(current);
    }
    words
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android", test))]
const SECRET_KEYS: &[&str] = &[
    "password",
    "passwd",
    "passphrase",
    "secret",
    "token",
    "api_key",
    "apikey",
    "api-key",
    "authorization",
    "cookie",
    "session_id",
    "access_key",
    "private_key",
    "pwd",
    "credential",
    "client_secret",
    "client-secret",
    "auth_token",
    "refresh_token",
    "access_token",
];

/// Mask secrets that show up in log text: `key=value` and `key: value` pairs for common
/// secret names (quoted values are masked to their closing quote), `Bearer` tokens, and
/// tokens with well-known prefixes. Key names stay readable so the reader knows what was hidden.
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android", test))]
pub fn redact(line: &str) -> String {
    // ASCII lowercasing keeps byte offsets identical to `line`.
    let lower = line.to_ascii_lowercase();
    let bytes = line.as_bytes();
    let mut out = String::with_capacity(line.len());
    let mut i = 0;
    while i < line.len() {
        let rest = &lower[i..];
        if let Some(key) = SECRET_KEYS.iter().find(|k| rest.starts_with(**k)) {
            let mut j = i + key.len();
            if matches!(bytes.get(j), Some(b'"') | Some(b'\'')) {
                j += 1; // closing quote of a quoted key
            }
            while bytes.get(j) == Some(&b' ') {
                j += 1;
            }
            if matches!(bytes.get(j), Some(b'=') | Some(b':')) {
                j += 1;
                while bytes.get(j) == Some(&b' ') {
                    j += 1;
                }
                let quote = match bytes.get(j) {
                    Some(b'"') => Some(b'"'),
                    Some(b'\'') => Some(b'\''),
                    _ => None,
                };
                if quote.is_some() {
                    j += 1;
                }
                if lower[j..].starts_with("bearer ") {
                    j += "bearer ".len();
                }
                let end = value_end(line, j, quote);
                out.push_str(&line[i..j]);
                if end > j {
                    out.push_str("***");
                }
                i = end;
                continue;
            }
        }
        if rest.starts_with("bearer ") {
            let j = i + "bearer ".len();
            let end = value_end(line, j, None);
            out.push_str(&line[i..j]);
            if end > j {
                out.push_str("***");
            }
            i = end;
            continue;
        }
        if let Some(prefix) = [
            "sk-", "sk_live_", "sk_test_", "ghp_", "gho_", "glpat-", "xoxa-", "xoxb-", "xoxp-",
            "akia", "eyj",
        ]
        .iter()
        .find(|p| rest.starts_with(**p))
        {
            let end = value_end(line, i, None);
            let at_word_start = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
            if at_word_start && end - i >= prefix.len() + 12 {
                out.push_str("***");
                i = end;
                continue;
            }
        }
        let ch = line[i..].chars().next().unwrap_or(' ');
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// End of the value starting at `start`: the closing quote when the value was quoted,
/// otherwise the next whitespace, quote, comma, semicolon or ampersand.
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "android", test))]
fn value_end(line: &str, start: usize, quote: Option<u8>) -> usize {
    if let Some(q) = quote {
        return line[start..]
            .bytes()
            .position(|b| b == q)
            .map(|offset| start + offset)
            .unwrap_or(line.len());
    }
    line[start..]
        .char_indices()
        .find(|(_, c)| c.is_whitespace() || matches!(c, '"' | '\'' | ',' | ';' | '&'))
        .map(|(offset, _)| start + offset)
        .unwrap_or(line.len())
}

/// Keep at most this many bytes of the newest output; older bytes are read and dropped.
#[cfg(any(target_os = "macos", target_os = "linux"))]
const KEEP_BYTES: usize = 4 * 1024 * 1024;

/// Run a log reader with a time limit. Its output is drained to the end, so the child
/// never blocks on a full pipe, and only the newest `KEEP_BYTES` are returned.
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub fn run_capped(program: &str, args: &[String]) -> Result<String> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| anyhow::anyhow!("无法运行 {program}：{e}"))?;
    let mut stdout = child.stdout.take().expect("stdout was piped");
    let reader = std::thread::spawn(move || {
        let mut kept: Vec<u8> = Vec::new();
        let mut chunk = [0u8; 64 * 1024];
        let mut dropped = false;
        loop {
            match stdout.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    kept.extend_from_slice(&chunk[..n]);
                    if kept.len() > KEEP_BYTES * 2 {
                        kept.drain(..kept.len() - KEEP_BYTES);
                        dropped = true;
                    }
                }
            }
        }
        if kept.len() > KEEP_BYTES {
            kept.drain(..kept.len() - KEEP_BYTES);
            dropped = true;
        }
        if dropped {
            // The first line may start mid-way; drop it.
            if let Some(newline) = kept.iter().position(|b| *b == b'\n') {
                kept.drain(..=newline);
            }
        }
        kept
    });
    let started = std::time::Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            let buf = reader.join().unwrap_or_default();
            if !status.success() && buf.is_empty() {
                bail!("{program} 没有返回日志（退出码 {:?}）", status.code());
            }
            return Ok(String::from_utf8_lossy(&buf).into_owned());
        }
        if started.elapsed() > LOG_READ_TIMEOUT {
            let _ = child.kill();
            let _ = child.wait();
            bail!("读取日志超过 {} 秒，已停止", LOG_READ_TIMEOUT.as_secs());
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn options(limit: usize, contains: Option<&str>) -> LogOptions {
        LogOptions {
            minutes: 10,
            limit,
            contains: contains.map(str::to_owned),
        }
    }

    #[test]
    fn secret_pairs_are_masked_but_the_key_name_stays_readable() {
        assert_eq!(redact("login password=hunter2 ok"), "login password=*** ok");
        assert_eq!(redact("token: abc.def"), "token: ***");
        assert_eq!(
            redact(r#"{"api_key": "sekret value"}"#),
            r#"{"api_key": "***"}"#
        );
        assert_eq!(
            redact("Authorization: Bearer xyz123"),
            "Authorization: Bearer ***"
        );
        assert_eq!(redact("Bearer xyz123 next"), "Bearer *** next");
    }

    #[test]
    fn a_quoted_secret_with_spaces_is_masked_to_its_closing_quote() {
        assert_eq!(
            redact(r#"password="hunter 2 x" ok"#),
            r#"password="***" ok"#
        );
    }

    #[test]
    fn well_known_token_prefixes_are_masked() {
        assert_eq!(redact("using sk-abcdefghijklmnop now"), "using *** now");
        assert_eq!(redact("ghp_abcdefghijklmnopqrstu"), "***");
        assert_eq!(
            redact("no secrets here, just words"),
            "no secrets here, just words"
        );
    }

    #[test]
    fn more_secret_names_and_token_shapes_are_masked() {
        assert_eq!(redact("pwd=hunter2 next"), "pwd=*** next");
        assert_eq!(redact("client_secret: abc123"), "client_secret: ***");
        assert_eq!(redact("access_token=xyz987 ok"), "access_token=*** ok");
        assert_eq!(
            redact("jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig done"),
            "jwt *** done"
        );
        let example = format!("key sk_live_{}", "a".repeat(24));
        assert_eq!(redact(&example), "key ***");
        assert_eq!(redact("gho_abcdefghijklmnopqrstu"), "***");
    }

    #[test]
    fn a_short_word_after_a_prefix_is_not_taken_as_a_token() {
        assert_eq!(redact("sk-1"), "sk-1");
    }

    #[test]
    fn unicode_survives_redaction() {
        assert_eq!(redact("日志：token=秘密值 完成"), "日志：token=*** 完成");
    }

    #[test]
    fn finish_keeps_the_newest_lines_and_says_when_it_cut() {
        let raw = "a\nb\nc\nd\n";
        let (lines, truncated) = finish(raw, &options(2, None));
        assert_eq!(lines, vec!["c", "d"]);
        assert!(truncated);
    }

    #[test]
    fn finish_filters_case_insensitively_before_counting() {
        let raw = "Error: disk\ninfo: ok\nERROR: net\n";
        let (lines, truncated) = finish(raw, &options(10, Some("error")));
        assert_eq!(lines, vec!["Error: disk", "ERROR: net"]);
        assert!(!truncated);
    }

    #[test]
    fn finish_redacts_every_line_it_returns() {
        let (lines, _) = finish("login password=hunter2\n", &options(5, None));
        assert_eq!(lines, vec!["login password=***"]);
    }

    #[test]
    fn options_are_bounded() {
        assert!(
            LogOptions {
                minutes: 0,
                limit: 5,
                contains: None
            }
            .validate()
            .is_err()
        );
        assert!(
            LogOptions {
                minutes: 1441,
                limit: 5,
                contains: None
            }
            .validate()
            .is_err()
        );
        assert!(
            LogOptions {
                minutes: 5,
                limit: 501,
                contains: None
            }
            .validate()
            .is_err()
        );
        assert!(
            LogOptions {
                minutes: 5,
                limit: 5,
                contains: Some("x".repeat(129))
            }
            .validate()
            .is_err()
        );
        assert!(
            LogOptions {
                minutes: 5,
                limit: 5,
                contains: None
            }
            .validate()
            .is_ok()
        );
    }

    #[test]
    fn executable_names_cannot_inject_into_a_predicate() {
        assert!(validate_executable("TextEdit").is_ok());
        assert!(validate_executable("Visual Studio Code").is_ok());
        assert!(unified_log_args("x\" OR process == \"y", 5).is_err());
        assert!(unified_log_args("", 5).is_err());
    }

    #[test]
    fn the_unified_log_query_names_the_process_exactly() {
        let args = unified_log_args("TextEdit", 15).unwrap();
        assert_eq!(args[0], "show");
        assert!(args.contains(&"15m".to_string()));
        assert!(args.contains(&"process == \"TextEdit\"".to_string()));
    }

    #[test]
    fn the_desktop_exec_line_gives_the_executable_name() {
        let entry = "[Desktop Entry]\nName=Editor\nExec=/usr/bin/gedit %U\n";
        assert_eq!(executable_from_desktop(entry).as_deref(), Some("gedit"));
        let wrapped = "[Desktop Entry]\nExec=env FOO=1 \"/opt/My App/bin/app\" --x\n";
        assert_eq!(executable_from_desktop(wrapped).as_deref(), Some("app"));
        let other_section = "[Desktop Action New]\nExec=/bin/other\n";
        assert_eq!(executable_from_desktop(other_section), None);
    }

    #[test]
    fn journald_matches_at_most_fifteen_characters_of_the_name() {
        let args = journal_args("gnome-terminal-server", 1_700_000_000, 20).unwrap();
        assert!(args.contains(&"_COMM=gnome-terminal-".to_string()));
        assert!(args.contains(&"@1700000000".to_string()));
    }
}
