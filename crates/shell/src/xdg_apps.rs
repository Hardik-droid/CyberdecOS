//! Real XDG `.desktop` application discovery (Phase 15 Start Menu).
//!
//! Reads installed desktop-entry files from standard Linux XDG directories
//! (`/usr/share/applications`, `/usr/local/share/applications`,
//! `~/.local/share/applications`) — never fabricates nonexistent apps.
//! Strips freedesktop field codes and refuses unsafe shell meta-execution.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DesktopAppEntry {
    pub id: String,
    pub name: String,
    pub comment: String,
    pub exec_program: String,
    pub exec_args: Vec<String>,
    pub category: String,
    pub icon_name: String,
    pub is_terminal: bool,
}

impl DesktopAppEntry {
    pub fn matches_query(&self, query: &str) -> bool {
        let q = query.trim().to_ascii_lowercase();
        if q.is_empty() {
            return true;
        }
        self.name.to_ascii_lowercase().contains(&q)
            || self.comment.to_ascii_lowercase().contains(&q)
            || self.category.to_ascii_lowercase().contains(&q)
            || self.id.to_ascii_lowercase().contains(&q)
    }

    pub fn matches_category(&self, cat: &str) -> bool {
        cat.eq_ignore_ascii_case("all") || self.category.eq_ignore_ascii_case(cat)
    }
}

/// Default XDG application directories (safe if absent on Windows dev hosts).
pub fn default_xdg_app_dirs() -> Vec<PathBuf> {
    let mut dirs = vec![
        PathBuf::from("/usr/local/share/applications"),
        PathBuf::from("/usr/share/applications"),
    ];
    if let Some(home) = std::env::var_os("HOME") {
        dirs.insert(0, PathBuf::from(home).join(".local/share/applications"));
    }
    dirs
}

/// Parse one `.desktop` entry file content. Returns `None` if hidden, NoDisplay,
/// not `Type=Application`, or lacking a valid `Name` / `Exec`.
pub fn parse_desktop_entry(id: &str, raw: &str) -> Option<DesktopAppEntry> {
    let mut in_main = false;
    let mut entry_type = "";
    let mut name = "";
    let mut comment = "";
    let mut exec_raw = "";
    let mut categories = "";
    let mut icon_name = "";
    let mut no_display = false;
    let mut hidden = false;
    let mut is_terminal = false;

    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            in_main = trimmed == "[Desktop Entry]";
            continue;
        }
        if !in_main {
            continue;
        }
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match key {
            "Type" => entry_type = val,
            "Name" => name = val,
            "Comment" => comment = val,
            "Exec" => exec_raw = val,
            "Categories" => categories = val,
            "Icon" => icon_name = val,
            "NoDisplay" => no_display = val.eq_ignore_ascii_case("true"),
            "Hidden" => hidden = val.eq_ignore_ascii_case("true"),
            "Terminal" => is_terminal = val.eq_ignore_ascii_case("true"),
            _ => {}
        }
    }

    if entry_type != "Application" || no_display || hidden || name.is_empty() || exec_raw.is_empty() {
        return None;
    }

    let (exec_program, exec_args) = split_exec_argv(exec_raw)?;
    Some(DesktopAppEntry {
        id: id.to_owned(),
        name: name.to_owned(),
        comment: comment.to_owned(),
        exec_program,
        exec_args,
        category: map_primary_category(categories).to_owned(),
        icon_name: icon_name.to_owned(),
        is_terminal,
    })
}

fn split_exec_argv(exec_raw: &str) -> Option<(String, Vec<String>)> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut escape = false;

    for ch in exec_raw.chars() {
        if escape {
            cur.push(ch);
            escape = false;
            continue;
        }
        match ch {
            '\\' => escape = true,
            '"' | '\'' if quote.is_none() => quote = Some(ch),
            c if Some(c) == quote => quote = None,
            c if c.is_whitespace() && quote.is_none() => {
                if !cur.is_empty() {
                    tokens.push(std::mem::take(&mut cur));
                }
            }
            c => cur.push(c),
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    let filtered: Vec<String> = tokens
        .into_iter()
        .filter(|t| !matches!(t.as_str(), "%f" | "%F" | "%u" | "%U" | "%i" | "%c" | "%k" | "%d" | "%D" | "%n" | "%N" | "%v" | "%m"))
        .collect();
    let (prog, rest) = filtered.split_first()?;
    if prog.is_empty() || prog.contains(';') || prog.contains('|') || prog.contains('&') {
        return None;
    }
    Some((prog.clone(), rest.to_vec()))
}

fn map_primary_category(cats: &str) -> &'static str {
    let lower = cats.to_ascii_lowercase();
    if lower.contains("development") || lower.contains("ide") {
        "Development"
    } else if lower.contains("network") || lower.contains("webbrowser") {
        "Internet"
    } else if lower.contains("graphics") || lower.contains("viewer") {
        "Graphics"
    } else if lower.contains("audiovideo") || lower.contains("audio") || lower.contains("video") {
        "Media"
    } else if lower.contains("game") {
        "Games"
    } else if lower.contains("settings") || lower.contains("system") {
        "System"
    } else {
        "Utilities"
    }
}

/// Discover installed applications across the provided XDG directories,
/// deduplicating by desktop-file stem and sorting alphabetically by name.
pub fn discover_xdg_apps(dirs: &[PathBuf]) -> Vec<DesktopAppEntry> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for dir in dirs {
        let Ok(read_dir) = fs::read_dir(dir) else {
            continue;
        };
        for item in read_dir.flatten() {
            let path = item.path();
            if path.extension().and_then(|e| e.to_str()) != Some("desktop") {
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if !seen.insert(stem.to_owned()) {
                continue;
            }
            if let Ok(raw) = fs::read_to_string(&path) {
                if let Some(entry) = parse_desktop_entry(stem, &raw) {
                    out.push(entry);
                }
            }
        }
    }
    out.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
    out
}

/// Convenience helper checking whether a directory contains a `.desktop` file.
pub fn has_desktop_app(dirs: &[PathBuf], id: &str) -> bool {
    dirs.iter()
        .any(|d| Path::new(d).join(format!("{id}.desktop")).is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_real_entry_strips_field_codes_and_skips_hidden() {
        let raw = "[Desktop Entry]\nType=Application\nName=NetSurf\nComment=Fast browser\nExec=netsurf-gtk %u\nCategories=Network;WebBrowser;\nIcon=netsurf\n";
        let app = parse_desktop_entry("netsurf", raw).expect("valid entry");
        assert_eq!(app.name, "NetSurf");
        assert_eq!(app.exec_program, "netsurf-gtk");
        assert!(app.exec_args.is_empty());
        assert_eq!(app.category, "Internet");
        assert!(app.matches_query("browser"));
        assert!(app.matches_category("Internet"));
        assert!(!app.matches_category("Games"));

        let hidden = "[Desktop Entry]\nType=Application\nName=Hidden\nExec=foo\nNoDisplay=true\n";
        assert!(parse_desktop_entry("hidden", hidden).is_none());

        let unsafe_exec = "[Desktop Entry]\nType=Application\nName=Bad\nExec=foo;rm\n";
        assert!(parse_desktop_entry("bad", unsafe_exec).is_none());
    }
}
