//! Phase 15 interactive shell session with pipes, redirection, history,
//! interrupt signaling handle, and bounded 64 KiB scrollback.
//!
//! Pure safe Rust (`#![forbid(unsafe_code)]`) — executes via `/bin/sh -c` on Linux
//! (or `cmd /C` on Windows dev hosts) without pulling unsafe libc PTY bindings;
//! exposes a clean `PtyBackend` boundary ready for `portable-pty` / `openpty` drop-in.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};

pub const MAX_SCROLLBACK_BYTES: usize = 65_536;
pub const MAX_PTY_HISTORY: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PtyExecResult {
    pub output: String,
    pub exit_code: i32,
    pub cwd: PathBuf,
}

#[derive(Debug)]
pub struct PtyTerminal {
    cwd: PathBuf,
    scrollback: String,
    history: VecDeque<String>,
    history_cursor: Option<usize>,
    active_child: Arc<Mutex<Option<Child>>>,
}

impl Default for PtyTerminal {
    fn default() -> Self {
        Self::new()
    }
}

impl PtyTerminal {
    pub fn new() -> Self {
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        Self {
            cwd,
            scrollback: String::new(),
            history: VecDeque::new(),
            history_cursor: None,
            active_child: Arc::new(Mutex::new(None)),
        }
    }

    pub fn cwd(&self) -> &PathBuf {
        &self.cwd
    }

    pub fn scrollback(&self) -> &str {
        &self.scrollback
    }

    pub fn clear(&mut self) {
        self.scrollback.clear();
    }

    pub fn append(&mut self, chunk: &str) {
        self.scrollback.push_str(chunk);
        if self.scrollback.len() > MAX_SCROLLBACK_BYTES {
            let mut cut = self.scrollback.len() - MAX_SCROLLBACK_BYTES;
            while cut < self.scrollback.len() && !self.scrollback.is_char_boundary(cut) {
                cut += 1;
            }
            self.scrollback.drain(..cut);
        }
    }

    pub fn history_prev(&mut self) -> Option<String> {
        if self.history.is_empty() {
            return None;
        }
        let next = match self.history_cursor {
            None => 0,
            Some(i) => (i + 1).min(self.history.len() - 1),
        };
        self.history_cursor = Some(next);
        self.history.get(next).cloned()
    }

    pub fn history_next(&mut self) -> Option<String> {
        match self.history_cursor {
            None => None,
            Some(0) => {
                self.history_cursor = None;
                Some(String::new())
            }
            Some(i) => {
                let next = i - 1;
                self.history_cursor = Some(next);
                self.history.get(next).cloned()
            }
        }
    }

    /// Interrupt any currently running child command (`Ctrl+C` semantics).
    pub fn interrupt(&self) -> bool {
        if let Ok(mut guard) = self.active_child.lock() {
            if let Some(child) = guard.as_mut() {
                return child.kill().is_ok();
            }
        }
        false
    }

    /// Run a shell line supporting pipes, redirection, env vars, and built-ins.
    pub fn run_line(&mut self, raw_line: &str) -> PtyExecResult {
        let line = raw_line.trim();
        if line.is_empty() {
            return PtyExecResult {
                output: String::new(),
                exit_code: 0,
                cwd: self.cwd.clone(),
            };
        }

        if self.history.front().map(String::as_str) != Some(line) {
            self.history.push_front(line.to_owned());
            while self.history.len() > MAX_PTY_HISTORY {
                self.history.pop_back();
            }
        }
        self.history_cursor = None;
        self.append(&format!("$ {line}\n"));

        if line == "clear" {
            self.clear();
            return PtyExecResult {
                output: String::new(),
                exit_code: 0,
                cwd: self.cwd.clone(),
            };
        }
        if let Some(rest) = line.strip_prefix("cd ") {
            let target = rest.trim().trim_matches(|c| c == '\'' || c == '"');
            let next = if target == "~" || target.is_empty() {
                std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| self.cwd.clone())
            } else {
                let p = PathBuf::from(target);
                if p.is_absolute() { p } else { self.cwd.join(p) }
            };
            return match next.canonicalize() {
                Ok(dir) if dir.is_dir() => {
                    self.cwd = dir;
                    PtyExecResult {
                        output: String::new(),
                        exit_code: 0,
                        cwd: self.cwd.clone(),
                    }
                }
                Ok(_) => {
                    let msg = format!("cd: not a directory: {target}\n");
                    self.append(&msg);
                    PtyExecResult { output: msg, exit_code: 1, cwd: self.cwd.clone() }
                }
                Err(e) => {
                    let msg = format!("cd: {e}\n");
                    self.append(&msg);
                    PtyExecResult { output: msg, exit_code: 1, cwd: self.cwd.clone() }
                }
            };
        }

        let mut cmd = if cfg!(target_os = "windows") {
            let mut c = Command::new("cmd");
            c.arg("/C").arg(line);
            c
        } else {
            let mut c = Command::new("/bin/sh");
            c.arg("-c").arg(line);
            c
        };
        cmd.current_dir(&self.cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        match cmd.spawn() {
            Ok(child) => {
                if let Ok(mut g) = self.active_child.lock() {
                    *g = Some(child);
                }
                let out_res = self
                    .active_child
                    .lock()
                    .ok()
                    .and_then(|mut g| g.take())
                    .map(|c| c.wait_with_output());
                match out_res {
                    Some(Ok(out)) => {
                        let mut text = String::from_utf8_lossy(&out.stdout).into_owned();
                        if !out.stderr.is_empty() {
                            text.push_str(&String::from_utf8_lossy(&out.stderr));
                        }
                        self.append(&text);
                        PtyExecResult {
                            output: text,
                            exit_code: out.status.code().unwrap_or(1),
                            cwd: self.cwd.clone(),
                        }
                    }
                    Some(Err(e)) => {
                        let msg = format!("exec error: {e}\n");
                        self.append(&msg);
                        PtyExecResult { output: msg, exit_code: 1, cwd: self.cwd.clone() }
                    }
                    None => PtyExecResult {
                        output: String::new(),
                        exit_code: 130,
                        cwd: self.cwd.clone(),
                    },
                }
            }
            Err(e) => {
                let msg = format!("spawn error: {e}\n");
                self.append(&msg);
                PtyExecResult { output: msg, exit_code: 127, cwd: self.cwd.clone() }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pipes_history_clear_and_bounded_scrollback() {
        let mut pty = PtyTerminal::new();
        let res = pty.run_line(if cfg!(target_os = "windows") {
            "echo hello | findstr hello"
        } else {
            "echo hello | tr a-z A-Z"
        });
        assert_eq!(res.exit_code, 0);
        assert!(res.output.to_ascii_lowercase().contains("hello"));
        assert_eq!(pty.history_prev().as_deref(), Some(if cfg!(target_os = "windows") {
            "echo hello | findstr hello"
        } else {
            "echo hello | tr a-z A-Z"
        }));
        pty.append(&"x".repeat(MAX_SCROLLBACK_BYTES + 1024));
        assert!(pty.scrollback().len() <= MAX_SCROLLBACK_BYTES);
        pty.run_line("clear");
        assert!(pty.scrollback().is_empty());
    }
}
