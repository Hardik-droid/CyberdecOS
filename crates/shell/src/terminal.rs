//! Touch-native embedded command runner for CyberDeckShell.
//!
//! Executes commands directly via `std::process::Command` with explicit argv
//! token splitting (no `sh -c`), captures stdout, stderr, and exit codes into
//! a bounded UTF-8 transcript buffer, and handles core navigation built-ins
//! (`cd`, `pwd`, `clear`, `help`, `exit`) in-process.

#![forbid(unsafe_code)]

use std::env;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Maximum total byte size retained in the terminal transcript buffer.
pub const MAX_BUFFER_BYTES: usize = 65_536;

/// Maximum number of commands retained in session history.
pub const MAX_HISTORY_ENTRIES: usize = 64;

/// Action returned by [`TerminalSession::execute_line`] for shell routing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TerminalAction {
    Continue,
    Close,
}

/// A single rendered line stored in the bounded transcript.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalLine {
    /// One of `"prompt"`, `"out"`, `"err"`, or `"sys"`.
    pub kind: &'static str,
    pub text: String,
}

/// Stateful embedded terminal session for the CyberDeckOS touch shell.
#[derive(Debug, Clone)]
pub struct TerminalSession {
    pub cwd: PathBuf,
    pub input: String,
    pub history: Vec<String>,
    pub running: bool,
    pub last_exit_code: Option<i32>,
    transcript: Vec<TerminalLine>,
    buffer_bytes: usize,
    history_cursor: Option<usize>,
    home_dir: PathBuf,
}

impl Default for TerminalSession {
    fn default() -> Self {
        Self::new()
    }
}

impl TerminalSession {
    /// Creates a new session starting in the user's home directory.
    pub fn new() -> Self {
        let home = resolve_home_dir();
        let start = if home.is_dir() {
            home.clone()
        } else {
            env::current_dir().unwrap_or_else(|_| PathBuf::from("."))
        };
        let mut session = Self::with_cwd(start);
        session.home_dir = home;
        session
    }

    /// Creates a new session starting in the specified working directory.
    pub fn with_cwd(cwd: PathBuf) -> Self {
        let home = resolve_home_dir();
        let mut session = Self {
            cwd,
            input: String::new(),
            history: Vec::new(),
            running: false,
            last_exit_code: None,
            transcript: Vec::new(),
            buffer_bytes: 0,
            history_cursor: None,
            home_dir: home,
        };
        session.push_line(
            "sys",
            "CyberDeck embedded terminal ready. Type 'help' for built-ins.",
        );
        session
    }

    /// Returns the current working directory formatted for UI display (`~` for home).
    pub fn cwd_display(&self) -> String {
        if let Ok(rel) = self.cwd.strip_prefix(&self.home_dir) {
            if rel.as_os_str().is_empty() {
                return "~".to_string();
            }
            return format!("~/{}", rel.display());
        }
        self.cwd.display().to_string()
    }

    /// Returns read-only access to the structured transcript lines.
    pub fn lines(&self) -> &[TerminalLine] {
        &self.transcript
    }

    /// Formats the transcript cleanly for Slint display, bounded to [`MAX_BUFFER_BYTES`].
    pub fn transcript_text(&self) -> String {
        let mut out = String::with_capacity(self.buffer_bytes.min(MAX_BUFFER_BYTES));
        for (idx, line) in self.transcript.iter().enumerate() {
            if idx > 0 {
                out.push('\n');
            }
            match line.kind {
                "prompt" => out.push_str(&line.text),
                "out" => out.push_str(&line.text),
                "err" => {
                    out.push_str("[err] ");
                    out.push_str(&line.text);
                }
                _ => {
                    out.push_str("[sys] ");
                    out.push_str(&line.text);
                }
            }
        }
        if out.len() <= MAX_BUFFER_BYTES {
            return out;
        }
        truncate_utf8_tail(&out, MAX_BUFFER_BYTES).to_string()
    }

    /// Clears the transcript buffer.
    pub fn clear(&mut self) {
        self.transcript.clear();
        self.buffer_bytes = 0;
    }

    /// Steps backward through command history, updating `self.input`.
    pub fn history_prev(&mut self) -> Option<String> {
        if self.history.is_empty() {
            return None;
        }
        let next_idx = match self.history_cursor {
            None => self.history.len() - 1,
            Some(0) => 0,
            Some(i) => i - 1,
        };
        self.history_cursor = Some(next_idx);
        let cmd = self.history[next_idx].clone();
        self.input = cmd.clone();
        Some(cmd)
    }

    /// Steps forward through command history, updating `self.input`.
    pub fn history_next(&mut self) -> Option<String> {
        let idx = self.history_cursor?;
        if idx + 1 < self.history.len() {
            let next_idx = idx + 1;
            self.history_cursor = Some(next_idx);
            let cmd = self.history[next_idx].clone();
            self.input = cmd.clone();
            Some(cmd)
        } else {
            self.history_cursor = None;
            self.input.clear();
            Some(String::new())
        }
    }

    /// Parses and executes a single command line directly without a shell wrapper.
    pub fn execute_line(&mut self, line: &str) -> TerminalAction {
        let trimmed = line.trim();
        self.history_cursor = None;
        self.input.clear();

        if trimmed.is_empty() {
            return TerminalAction::Continue;
        }

        self.record_history(trimmed);
        let safe_prompt = redact_sensitive(trimmed);
        self.push_line("prompt", &format!("{} > {}", self.cwd_display(), safe_prompt));

        let argv = match split_argv(trimmed) {
            Ok(args) if !args.is_empty() => args,
            Ok(_) => return TerminalAction::Continue,
            Err(err) => {
                self.last_exit_code = Some(2);
                self.push_line("err", &redact_sensitive(&err));
                return TerminalAction::Continue;
            }
        };

        let prog = argv[0].as_str();
        let args = &argv[1..];

        match prog {
            "pwd" => {
                self.last_exit_code = Some(0);
                let cwd_str = self.cwd.display().to_string();
                self.push_line("out", &cwd_str);
                TerminalAction::Continue
            }
            "clear" => {
                self.clear();
                self.last_exit_code = Some(0);
                TerminalAction::Continue
            }
            "help" => {
                self.last_exit_code = Some(0);
                self.push_line("out", "Built-ins: cd [dir], pwd, clear, help, exit");
                self.push_line(
                    "out",
                    "External commands execute directly via argv (no shell piping/redirection).",
                );
                TerminalAction::Continue
            }
            "exit" => {
                self.last_exit_code = Some(0);
                self.push_line("sys", "Closing terminal session.");
                TerminalAction::Close
            }
            "cd" => {
                self.exec_cd(args);
                TerminalAction::Continue
            }
            _ => {
                self.exec_external(prog, args);
                TerminalAction::Continue
            }
        }
    }

    fn exec_cd(&mut self, args: &[String]) {
        if args.len() > 1 {
            self.last_exit_code = Some(1);
            self.push_line("err", "cd: too many arguments");
            return;
        }
        let target = if args.is_empty() || args[0] == "~" {
            self.home_dir.clone()
        } else if let Some(rest) = args[0].strip_prefix("~/") {
            self.home_dir.join(rest)
        } else if let Some(rest) = args[0].strip_prefix("~\\") {
            self.home_dir.join(rest)
        } else {
            let p = Path::new(&args[0]);
            if p.is_absolute() {
                p.to_path_buf()
            } else {
                self.cwd.join(p)
            }
        };

        match std::fs::canonicalize(&target) {
            Ok(canon) if canon.is_dir() => {
                self.cwd = canon;
                self.last_exit_code = Some(0);
            }
            Ok(_) => {
                self.last_exit_code = Some(1);
                self.push_line(
                    "err",
                    &redact_sensitive(&format!("cd: not a directory: {}", target.display())),
                );
            }
            Err(err) => {
                self.last_exit_code = Some(1);
                self.push_line(
                    "err",
                    &redact_sensitive(&format!("cd: {}: {}", target.display(), err)),
                );
            }
        }
    }

    fn exec_external(&mut self, prog: &str, args: &[String]) {
        self.running = true;

        let mut cmd = Command::new(prog);
        cmd.args(args)
            .current_dir(&self.cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        apply_clean_env(&mut cmd, &self.home_dir);

        let result = cmd.output();
        self.running = false;

        match result {
            Ok(output) => {
                let stdout = String::from_utf8_lossy(&output.stdout);
                let stderr = String::from_utf8_lossy(&output.stderr);

                if !stdout.is_empty() {
                    for line in stdout.lines() {
                        self.push_line("out", line);
                    }
                }
                if !stderr.is_empty() {
                    for line in stderr.lines() {
                        self.push_line("err", &redact_sensitive(line));
                    }
                }

                let code = output.status.code();
                self.last_exit_code = code;
                if let Some(c) = code {
                    if c != 0 {
                        self.push_line("sys", &format!("exit code {c}"));
                    }
                } else {
                    self.push_line("sys", "terminated by signal");
                }
            }
            Err(err) => {
                self.last_exit_code = Some(127);
                self.push_line(
                    "err",
                    &redact_sensitive(&format!("{prog}: failed to execute: {err}")),
                );
            }
        }
    }

    fn record_history(&mut self, cmd: &str) {
        if self.history.last().is_some_and(|last| last == cmd) {
            return;
        }
        if self.history.len() >= MAX_HISTORY_ENTRIES {
            self.history.remove(0);
        }
        self.history.push(cmd.to_string());
    }

    fn push_line(&mut self, kind: &'static str, raw_text: &str) {
        let prefix_len = match kind {
            "err" | "sys" => 6, // "[err] " or "[sys] "
            _ => 0,
        };
        let max_line_bytes = MAX_BUFFER_BYTES.saturating_sub(prefix_len);
        let text = if raw_text.len() > max_line_bytes {
            truncate_utf8_tail(raw_text, max_line_bytes).to_string()
        } else {
            raw_text.to_string()
        };

        let sep = usize::from(!self.transcript.is_empty());
        let entry_cost = sep + prefix_len + text.len();

        self.transcript.push(TerminalLine { kind, text });
        self.buffer_bytes = self.buffer_bytes.saturating_add(entry_cost);

        while self.buffer_bytes > MAX_BUFFER_BYTES && !self.transcript.is_empty() {
            let removed = self.transcript.remove(0);
            let rem_prefix = match removed.kind {
                "err" | "sys" => 6,
                _ => 0,
            };
            let rem_sep = usize::from(!self.transcript.is_empty());
            let rem_cost = rem_sep + rem_prefix + removed.text.len();
            self.buffer_bytes = self.buffer_bytes.saturating_sub(rem_cost);
        }
    }
}

/// Splits a command line into explicit argv tokens without invoking a shell.
///
/// Supports single quotes (`'...'`), double quotes (`"..."`), and backslash
/// escapes outside single quotes. Rejects unbalanced quotes and dangling escapes.
pub fn split_argv(line: &str) -> Result<Vec<String>, String> {
    let mut args = Vec::new();
    let mut current = String::new();
    let mut in_token = false;
    let mut quote: Option<char> = None;
    let mut chars = line.chars();

    while let Some(ch) = chars.next() {
        match quote {
            Some('\'') => {
                if ch == '\'' {
                    quote = None;
                } else {
                    current.push(ch);
                }
            }
            Some('"') => {
                if ch == '"' {
                    quote = None;
                } else if ch == '\\' {
                    match chars.next() {
                        Some(esc @ ('"' | '\\' | '$' | '`')) => current.push(esc),
                        Some(other) => {
                            current.push('\\');
                            current.push(other);
                        }
                        None => return Err("unterminated escape sequence".to_string()),
                    }
                } else {
                    current.push(ch);
                }
            }
            None => {
                if ch.is_whitespace() {
                    if in_token {
                        args.push(std::mem::take(&mut current));
                        in_token = false;
                    }
                } else if ch == '\'' || ch == '"' {
                    quote = Some(ch);
                    in_token = true;
                } else if ch == '\\' {
                    match chars.next() {
                        Some(esc) => {
                            current.push(esc);
                            in_token = true;
                        }
                        None => return Err("trailing backslash escape".to_string()),
                    }
                } else {
                    current.push(ch);
                    in_token = true;
                }
            }
            Some(_) => unreachable!(),
        }
    }

    if let Some(q) = quote {
        return Err(format!("unbalanced quote: {q}"));
    }
    if in_token {
        args.push(current);
    }

    Ok(args)
}

/// Redacts common credential, password, token, and bearer patterns from text.
pub fn redact_sensitive(s: &str) -> String {
    const KEYS: &[&str] = &[
        "access_token=",
        "refresh_token=",
        "api_key=",
        "apikey=",
        "password=",
        "passwd=",
        "secret=",
        "token=",
        "api-key:",
        "api_key:",
        "password:",
        "passwd:",
        "secret:",
        "token:",
        "authorization:",
        "bearer ",
    ];

    let bytes = s.as_bytes();
    let lower = s.to_ascii_lowercase();
    let lower_bytes = lower.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0;

    while i < bytes.len() {
        let mut matched_key: Option<&str> = None;
        for &key in KEYS {
            if lower_bytes[i..].starts_with(key.as_bytes()) {
                // Avoid matching inside the middle of a longer identifier.
                let valid_boundary = i == 0 || {
                    let prev = bytes[i - 1];
                    !prev.is_ascii_alphanumeric() && prev != b'_'
                };
                if valid_boundary {
                    matched_key = Some(key);
                    break;
                }
            }
        }

        if let Some(key) = matched_key {
            let key_end = i + key.len();
            out.push_str(&s[i..key_end]);
            let mut j = key_end;

            // Preserve optional whitespace right after `:` delimiters.
            if key.ends_with(':') {
                while j < bytes.len() && (bytes[j] == b' ' || bytes[j] == b'\t') {
                    out.push(bytes[j] as char);
                    j += 1;
                }
            }

            if j >= bytes.len() {
                i = j;
                continue;
            }

            // Preserve surrounding quotes while redacting the inner value.
            if bytes[j] == b'"' || bytes[j] == b'\'' {
                let q = bytes[j];
                out.push(q as char);
                j += 1;
                while j < bytes.len() && bytes[j] != q {
                    j += 1;
                }
                out.push_str("[REDACTED]");
                if j < bytes.len() && bytes[j] == q {
                    out.push(q as char);
                    j += 1;
                }
            } else if key == "authorization:" {
                // Redact scheme + token up to line/field boundary.
                while j < bytes.len()
                    && !matches!(bytes[j], b'\n' | b'\r' | b',' | b';')
                {
                    j += 1;
                }
                out.push_str("[REDACTED]");
            } else {
                while j < bytes.len()
                    && !matches!(
                        bytes[j],
                        b' ' | b'\t' | b'\n' | b'\r' | b',' | b';' | b'"' | b'\''
                    )
                {
                    j += 1;
                }
                out.push_str("[REDACTED]");
            }

            i = j;
        } else {
            let ch = s[i..].chars().next().unwrap_or(' ');
            out.push(ch);
            i += ch.len_utf8();
        }
    }

    out
}

fn resolve_home_dir() -> PathBuf {
    for var in ["HOME", "USERPROFILE"] {
        if let Ok(val) = env::var(var) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
    }
    PathBuf::from(".")
}

fn apply_clean_env(cmd: &mut Command, home_dir: &Path) {
    let default_path = if cfg!(unix) {
        "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    } else {
        ""
    };
    let path_val = env::var_os("PATH")
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| default_path.into());

    #[cfg(unix)]
    {
        cmd.env_clear();
        if let Some(lang) = env::var_os("LANG") {
            cmd.env("LANG", lang);
        }
    }

    #[cfg(windows)]
    {
        for sensitive in ["AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "OPENAI_API_KEY"] {
            cmd.env_remove(sensitive);
        }
    }

    cmd.env("HOME", home_dir);
    cmd.env("PATH", path_val);
    cmd.env("TERM", "cyberdeck-256color");
}

fn truncate_utf8_tail(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut start = s.len() - max_bytes;
    while start < s.len() && !s.is_char_boundary(start) {
        start += 1;
    }
    &s[start..]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn split_argv_simple_and_quoted() {
        assert_eq!(
            split_argv("ls -la /tmp").unwrap(),
            vec!["ls", "-la", "/tmp"]
        );
        assert_eq!(
            split_argv("echo \"hello world\" 'a b'").unwrap(),
            vec!["echo", "hello world", "a b"]
        );
        assert_eq!(
            split_argv("key=\"value with \\\"quotes\\\"\"").unwrap(),
            vec!["key=value with \"quotes\""]
        );
        assert!(split_argv("   ").unwrap().is_empty());
    }

    #[test]
    fn split_argv_rejects_unbalanced_quotes_and_escapes() {
        assert!(split_argv("echo \"unclosed").is_err());
        assert!(split_argv("echo 'unclosed").is_err());
        assert!(split_argv("echo trailing\\").is_err());
    }

    #[test]
    fn builtins_pwd_clear_cd_help_exit() {
        let start = std::fs::canonicalize(env::temp_dir()).unwrap();
        let mut session = TerminalSession::with_cwd(start.clone());

        assert_eq!(session.execute_line("pwd"), TerminalAction::Continue);
        assert_eq!(session.last_exit_code, Some(0));
        assert!(session.transcript_text().contains(&start.display().to_string()));

        assert_eq!(session.execute_line("help"), TerminalAction::Continue);
        assert!(session.transcript_text().contains("Built-ins:"));

        session.clear();
        assert!(session.transcript_text().is_empty());
        assert!(session.lines().is_empty());

        let subdir = start.join(format!("cyberdeck-term-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&subdir);
        let cd_cmd = format!("cd '{}'", subdir.display());
        let cd_action = session.execute_line(&cd_cmd);
        let cd_exit = session.last_exit_code;
        let expected = std::fs::canonicalize(&subdir).unwrap();
        let _ = std::fs::remove_dir_all(&subdir);
        assert_eq!(cd_action, TerminalAction::Continue);
        assert_eq!(cd_exit, Some(0));
        assert_eq!(session.cwd, expected);

        assert_eq!(session.execute_line("exit"), TerminalAction::Close);
        assert_eq!(session.last_exit_code, Some(0));
    }

    #[test]
    fn executes_real_commands_and_records_errors() {
        let mut session = TerminalSession::new();
        let _ = session.cwd_display();

        assert_eq!(session.execute_line("whoami"), TerminalAction::Continue);
        assert_eq!(session.last_exit_code, Some(0));
        assert!(!session.running);
        assert!(session.lines().iter().any(|l| l.kind == "out" && !l.text.is_empty()));

        #[cfg(unix)]
        let echo_cmd = "echo hello";
        #[cfg(windows)]
        let echo_cmd = "cmd /C echo hello";

        assert_eq!(session.execute_line(echo_cmd), TerminalAction::Continue);
        assert_eq!(session.last_exit_code, Some(0));
        assert!(session.transcript_text().contains("hello"));

        assert_eq!(
            session.execute_line("definitely-no-such-cyberdeck-cmd-12345"),
            TerminalAction::Continue
        );
        assert_eq!(session.last_exit_code, Some(127));
        assert!(session.transcript_text().contains("[err]"));

        #[cfg(unix)]
        let fail_cmd = "ls /definitely-nonexistent-cyberdeck-path-12345";
        #[cfg(windows)]
        let fail_cmd = "cmd /C exit 7";

        assert_eq!(session.execute_line(fail_cmd), TerminalAction::Continue);
        assert!(session.last_exit_code.is_some_and(|c| c != 0));
        assert!(session.transcript_text().contains("exit code"));
    }

    #[test]
    fn buffer_truncation_stays_within_max_bytes() {
        let mut session = TerminalSession::with_cwd(env::temp_dir());
        let big = "x".repeat(MAX_BUFFER_BYTES + 20_000);
        session.push_line("out", &big);
        assert!(session.transcript_text().len() <= MAX_BUFFER_BYTES);

        for i in 0..200 {
            session.push_line("out", &format!("line-{i:04}-{}", "a".repeat(500)));
            assert!(session.transcript_text().len() <= MAX_BUFFER_BYTES);
        }
        assert!(session.transcript_text().contains("line-0199-"));
    }

    #[test]
    fn history_prev_next_and_bound() {
        let mut session = TerminalSession::with_cwd(env::temp_dir());
        assert_eq!(session.history_prev(), None);
        assert_eq!(session.history_next(), None);

        for i in 0..(MAX_HISTORY_ENTRIES + 10) {
            session.record_history(&format!("cmd-{i}"));
        }
        assert_eq!(session.history.len(), MAX_HISTORY_ENTRIES);
        assert_eq!(session.history.first().map(String::as_str), Some("cmd-10"));

        let last = format!("cmd-{}", MAX_HISTORY_ENTRIES + 9);
        let prev = format!("cmd-{}", MAX_HISTORY_ENTRIES + 8);
        assert_eq!(session.history_prev().as_deref(), Some(last.as_str()));
        assert_eq!(session.history_prev().as_deref(), Some(prev.as_str()));
        assert_eq!(session.history_next().as_deref(), Some(last.as_str()));
        assert_eq!(session.history_next().as_deref(), Some(""));
        assert_eq!(session.history_next(), None);
    }

    #[test]
    fn redact_sensitive_masks_secrets() {
        assert_eq!(
            redact_sensitive("login failed password=supersecret token=abc123"),
            "login failed password=[REDACTED] token=[REDACTED]"
        );
        assert_eq!(
            redact_sensitive("Authorization: Bearer eyJhbGciOiJIUzI1NiJ9"),
            "Authorization: [REDACTED]"
        );
        assert_eq!(
            redact_sensitive("API_KEY=\"sk-test-1234\" ok"),
            "API_KEY=\"[REDACTED]\" ok"
        );
    }
}
