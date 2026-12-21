use std::collections::HashSet;
use std::fs;
use std::path::{Component, Path, PathBuf};

use cyberdeck_protocol::ApplicationEntry;

const FORBIDDEN_SHELL_KEYS: &[&str] = &[
    "command",
    "cmd",
    "shell",
    "exec",
    "cmdline",
    "script",
    "shell_command",
];

const SHELL_INTERPRETERS: &[&str] = &[
    "sh",
    "bash",
    "dash",
    "zsh",
    "ksh",
    "fish",
    "ash",
    "cmd",
    "powershell",
    "pwsh",
];

/// Default system descriptor directories checked by `cyberdeckd`.
pub fn default_apps_dirs() -> Vec<PathBuf> {
    if let Ok(override_dir) = std::env::var("CYBERDECK_APPS_DIR") {
        let trimmed = override_dir.trim();
        if !trimmed.is_empty() {
            return vec![PathBuf::from(trimmed)];
        }
    }
    vec![PathBuf::from("/usr/share/cyberdeck/apps")]
}

/// Discovers and validates `.toml` application descriptors across `dirs`.
/// Invalid, duplicate, shell-string, or wrong-architecture descriptors are skipped safely.
pub fn discover_applications(dirs: &[PathBuf]) -> Vec<ApplicationEntry> {
    let host_arch = canonical_host_arch();
    let mut seen_ids = HashSet::new();
    let mut entries = Vec::new();

    for dir in dirs {
        let read_dir = match fs::read_dir(dir) {
            Ok(rd) => rd,
            Err(_) => continue,
        };
        let mut files: Vec<PathBuf> = read_dir
            .filter_map(|e| e.ok().map(|entry| entry.path()))
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("toml"))
            .collect();
        files.sort();

        for file in files {
            let raw = match fs::read_to_string(&file) {
                Ok(text) => text,
                Err(_) => continue,
            };
            if let Ok(entry) = parse_descriptor_str(&raw, host_arch) {
                if seen_ids.insert(entry.id.clone()) {
                    entries.push(entry);
                }
            }
        }
    }

    entries
}

pub fn canonical_host_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "x86_64",
        "aarch64" => "aarch64",
        other => other,
    }
}

/// Parses and validates a single Phase 06 `.toml` descriptor string.
pub fn parse_descriptor_str(raw: &str, host_arch: &str) -> Result<ApplicationEntry, String> {
    let mut schema_version: Option<u32> = None;
    let mut id: Option<String> = None;
    let mut name: Option<String> = None;
    let mut exec_path: Option<String> = None;
    let mut architectures: Option<Vec<String>> = None;
    let mut run_as_root = false;
    let mut in_availability = false;

    for raw_line in raw.lines() {
        let line = strip_toml_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            let section = line[1..line.len() - 1].trim();
            in_availability = section == "availability";
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            return Err("malformed TOML line".to_string());
        };
        let key = k.trim();
        let val = v.trim();

        if !in_availability && FORBIDDEN_SHELL_KEYS.contains(&key) {
            return Err(format!("forbidden shell key '{key}'"));
        }

        if in_availability {
            if key == "run_as_root" {
                run_as_root = parse_bool(val)?;
            }
            continue;
        }

        match key {
            "schema_version" => {
                schema_version = Some(
                    val.parse::<u32>()
                        .map_err(|_| "invalid schema_version".to_string())?,
                );
            }
            "id" => id = Some(parse_string(val)?),
            "name" => name = Some(parse_string(val)?),
            "exec_path" => exec_path = Some(parse_string(val)?),
            "args" => {
                let args = parse_string_array(val)?;
                for arg in &args {
                    if arg.contains('\0') {
                        return Err("NUL byte in arg".to_string());
                    }
                }
            }
            "architectures" => architectures = Some(parse_string_array(val)?),
            _ => {}
        }
    }

    if schema_version != Some(1) {
        return Err("schema_version must be 1".to_string());
    }
    if run_as_root {
        return Err("run_as_root=true is forbidden".to_string());
    }

    let id = id.ok_or_else(|| "missing id".to_string())?;
    let name = name.ok_or_else(|| "missing name".to_string())?;
    let exec_path = exec_path.ok_or_else(|| "missing exec_path".to_string())?;
    let architectures = architectures.ok_or_else(|| "missing architectures".to_string())?;

    if id.is_empty()
        || !id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
    {
        return Err("invalid id".to_string());
    }
    if name.trim().is_empty() {
        return Err("empty name".to_string());
    }
    if !architectures.iter().any(|a| a == host_arch) {
        return Err(format!("incompatible architecture for {host_arch}"));
    }

    validate_exec_path(&exec_path)?;
    let available = is_executable_file(Path::new(&exec_path));

    Ok(ApplicationEntry {
        id,
        name,
        available,
    })
}

fn validate_exec_path(raw: &str) -> Result<(), String> {
    if raw.is_empty() || raw.contains('\0') || raw.chars().any(char::is_whitespace) {
        return Err("invalid exec_path".to_string());
    }
    let path = Path::new(raw);
    if !raw.starts_with('/') {
        return Err("exec_path must be absolute".to_string());
    }
    for comp in path.components() {
        if matches!(comp, Component::ParentDir | Component::CurDir) {
            return Err("traversal component in exec_path".to_string());
        }
    }
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| "exec_path missing binary name".to_string())?;
    if SHELL_INTERPRETERS.contains(&file_name) {
        return Err("shell interpreter forbidden".to_string());
    }
    Ok(())
}

#[cfg(unix)]
fn is_executable_file(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    fs::metadata(path)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path).map(|m| m.is_file()).unwrap_or(false)
}

fn strip_toml_comment(line: &str) -> &str {
    let mut in_quotes = false;
    let mut escape = false;
    for (idx, ch) in line.char_indices() {
        if escape {
            escape = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            escape = true;
            continue;
        }
        if ch == '"' {
            in_quotes = !in_quotes;
            continue;
        }
        if ch == '#' && !in_quotes {
            return &line[..idx];
        }
    }
    line
}

fn parse_bool(val: &str) -> Result<bool, String> {
    match val {
        "true" => Ok(true),
        "false" => Ok(false),
        _ => Err("invalid boolean".to_string()),
    }
}

fn parse_string(val: &str) -> Result<String, String> {
    if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
        Ok(val[1..val.len() - 1].replace("\\\"", "\""))
    } else {
        Err("expected quoted string".to_string())
    }
}

fn parse_string_array(val: &str) -> Result<Vec<String>, String> {
    let trimmed = val.trim();
    if !(trimmed.starts_with('[') && trimmed.ends_with(']')) {
        return Err("expected array".to_string());
    }
    let inner = trimmed[1..trimmed.len() - 1].trim();
    if inner.is_empty() {
        return Ok(Vec::new());
    }
    inner
        .split(',')
        .map(|item| parse_string(item.trim()))
        .collect()
}
