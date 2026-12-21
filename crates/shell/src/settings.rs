//! Versioned TOML user settings with strict validation and atomic persistence.
//!
//! Matches `config/settings.example.toml` (`schema_version = 1`). Never stores
//! credentials, raw IPs/MACs, or hardcoded `/home/<user>` paths.

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};

pub const SETTINGS_SCHEMA_VERSION: u32 = 1;
pub const MIN_POLL_INTERVAL_MS: u64 = 200;
pub const MAX_POLL_INTERVAL_MS: u64 = 30_000;
pub const MAX_HIDDEN_POLL_INTERVAL_MS: u64 = 120_000;

const FORBIDDEN_KEYS: &[&str] = &[
    "password",
    "passphrase",
    "psk",
    "secret",
    "token",
    "api_key",
    "ssid",
    "ip",
    "ip_address",
    "mac",
    "mac_address",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShellSettings {
    pub schema_version: u32,
    pub poll_interval_ms: u64,
    pub hidden_poll_interval_ms: u64,
    pub compact_mode: bool,
    pub projects_dir: String,
    pub games_dir: String,
    pub captures_dir: String,
    pub allow_reboot: bool,
    pub allow_poweroff: bool,
    pub require_confirmation: bool,
}

impl Default for ShellSettings {
    fn default() -> Self {
        Self {
            schema_version: SETTINGS_SCHEMA_VERSION,
            poll_interval_ms: 2000,
            hidden_poll_interval_ms: 10_000,
            compact_mode: false,
            projects_dir: "Projects".to_string(),
            games_dir: "Games".to_string(),
            captures_dir: "Captures".to_string(),
            allow_reboot: true,
            allow_poweroff: true,
            require_confirmation: true,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SettingsError {
    Parse(String),
    Validation(String),
    Io(String),
}

impl fmt::Display for SettingsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Parse(msg) => write!(f, "settings parse error: {msg}"),
            Self::Validation(msg) => write!(f, "settings validation error: {msg}"),
            Self::Io(msg) => write!(f, "settings I/O error: {msg}"),
        }
    }
}

impl std::error::Error for SettingsError {}

/// Resolves the user settings path using `XDG_CONFIG_HOME` or `HOME`/`USERPROFILE`.
pub fn resolve_settings_path() -> Option<PathBuf> {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return Some(
                PathBuf::from(trimmed)
                    .join("cyberdeck")
                    .join("settings.toml"),
            );
        }
    }
    let home = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .ok()?;
    let trimmed = home.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(
        PathBuf::from(trimmed)
            .join(".config")
            .join("cyberdeck")
            .join("settings.toml"),
    )
}

impl ShellSettings {
    /// Validates all field invariants before load or atomic save.
    pub fn validate(&self) -> Result<(), SettingsError> {
        if self.schema_version != SETTINGS_SCHEMA_VERSION {
            return Err(SettingsError::Validation(format!(
                "unsupported schema_version {} (expected {})",
                self.schema_version, SETTINGS_SCHEMA_VERSION
            )));
        }
        if !(MIN_POLL_INTERVAL_MS..=MAX_POLL_INTERVAL_MS).contains(&self.poll_interval_ms) {
            return Err(SettingsError::Validation(format!(
                "poll_interval_ms {} out of range {}..={}",
                self.poll_interval_ms, MIN_POLL_INTERVAL_MS, MAX_POLL_INTERVAL_MS
            )));
        }
        if self.hidden_poll_interval_ms < self.poll_interval_ms
            || self.hidden_poll_interval_ms > MAX_HIDDEN_POLL_INTERVAL_MS
        {
            return Err(SettingsError::Validation(format!(
                "hidden_poll_interval_ms {} must be between {} and {}",
                self.hidden_poll_interval_ms, self.poll_interval_ms, MAX_HIDDEN_POLL_INTERVAL_MS
            )));
        }
        validate_relative_managed_dir("projects_dir", &self.projects_dir)?;
        validate_relative_managed_dir("games_dir", &self.games_dir)?;
        validate_relative_managed_dir("captures_dir", &self.captures_dir)?;
        if (self.allow_reboot || self.allow_poweroff) && !self.require_confirmation {
            return Err(SettingsError::Validation(
                "require_confirmation must be true when reboot or poweroff is allowed".to_string(),
            ));
        }
        Ok(())
    }

    /// Serializes validated settings into canonical LF TOML.
    pub fn to_toml_string(&self) -> Result<String, SettingsError> {
        self.validate()?;
        Ok(format!(
            "# CyberDeck OS user preferences (schema_version = 1)\n\
             schema_version = {}\n\n\
             [telemetry]\n\
             poll_interval_ms = {}\n\
             hidden_poll_interval_ms = {}\n\n\
             [ui]\n\
             compact_mode = {}\n\n\
             [managed_dirs]\n\
             projects_dir = \"{}\"\n\
             games_dir = \"{}\"\n\
             captures_dir = \"{}\"\n\n\
             [power]\n\
             allow_reboot = {}\n\
             allow_poweroff = {}\n\
             require_confirmation = {}\n",
            self.schema_version,
            self.poll_interval_ms,
            self.hidden_poll_interval_ms,
            self.compact_mode,
            escape_toml_str(&self.projects_dir),
            escape_toml_str(&self.games_dir),
            escape_toml_str(&self.captures_dir),
            self.allow_reboot,
            self.allow_poweroff,
            self.require_confirmation
        ))
    }
}

/// Parses and validates TOML settings text.
pub fn parse_and_validate_settings(raw: &str) -> Result<ShellSettings, SettingsError> {
    let mut cfg = ShellSettings::default();
    let mut saw_schema = false;
    let mut section = String::new();

    for raw_line in raw.lines() {
        let line = strip_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            section = line[1..line.len() - 1].trim().to_string();
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            return Err(SettingsError::Parse("expected key = value".to_string()));
        };
        let key = k.trim();
        let val = v.trim();
        if FORBIDDEN_KEYS.contains(&key) {
            return Err(SettingsError::Validation(format!(
                "forbidden sensitive key '{key}'"
            )));
        }

        match (section.as_str(), key) {
            ("", "schema_version") => {
                cfg.schema_version = val
                    .parse::<u32>()
                    .map_err(|_| SettingsError::Parse("invalid schema_version".to_string()))?;
                saw_schema = true;
            }
            ("telemetry", "poll_interval_ms") => {
                cfg.poll_interval_ms = val
                    .parse::<u64>()
                    .map_err(|_| SettingsError::Parse("invalid poll_interval_ms".to_string()))?;
            }
            ("telemetry", "hidden_poll_interval_ms") => {
                cfg.hidden_poll_interval_ms = val.parse::<u64>().map_err(|_| {
                    SettingsError::Parse("invalid hidden_poll_interval_ms".to_string())
                })?;
            }
            ("ui", "compact_mode") => {
                cfg.compact_mode = parse_bool(val)?;
            }
            ("managed_dirs", "projects_dir") => {
                cfg.projects_dir = parse_quoted(val)?;
            }
            ("managed_dirs", "games_dir") => {
                cfg.games_dir = parse_quoted(val)?;
            }
            ("managed_dirs", "captures_dir") => {
                cfg.captures_dir = parse_quoted(val)?;
            }
            ("power", "allow_reboot") => {
                cfg.allow_reboot = parse_bool(val)?;
            }
            ("power", "allow_poweroff") => {
                cfg.allow_poweroff = parse_bool(val)?;
            }
            ("power", "require_confirmation") => {
                cfg.require_confirmation = parse_bool(val)?;
            }
            _ => {}
        }
    }

    if !saw_schema {
        return Err(SettingsError::Validation(
            "missing required schema_version".to_string(),
        ));
    }
    cfg.validate()?;
    Ok(cfg)
}

/// Loads and validates settings from `path`. Returns `Ok(ShellSettings::default())`
/// only when `path` does not exist yet; corrupted or invalid files return `Err`.
pub fn load_settings(path: &Path) -> Result<ShellSettings, SettingsError> {
    match fs::read_to_string(path) {
        Ok(raw) => parse_and_validate_settings(&raw),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(ShellSettings::default()),
        Err(err) => Err(SettingsError::Io(err.to_string())),
    }
}

/// Atomically writes validated settings to `path` (temp file + fsync + rename),
/// preserving any prior valid file if validation or write fails.
pub fn atomic_write_settings(path: &Path, settings: &ShellSettings) -> Result<(), SettingsError> {
    let serialized = settings.to_toml_string()?;
    let parent = path
        .parent()
        .ok_or_else(|| SettingsError::Io("settings path has no parent".to_string()))?;
    fs::create_dir_all(parent).map_err(|e| SettingsError::Io(e.to_string()))?;

    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| SettingsError::Io("invalid settings filename".to_string()))?;
    let tmp_path = parent.join(format!(".{file_name}.tmp.{}", std::process::id()));

    let write_res = (|| -> Result<(), std::io::Error> {
        let mut opts = OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&tmp_path)?;
        file.write_all(serialized.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(SettingsError::Io(err.to_string()));
    }

    if let Err(err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(SettingsError::Io(err.to_string()));
    }

    Ok(())
}

fn validate_relative_managed_dir(field: &str, raw: &str) -> Result<(), SettingsError> {
    if raw.is_empty()
        || raw.contains('\0')
        || raw.contains('\\')
        || raw.starts_with('/')
        || raw.contains("/home/")
    {
        return Err(SettingsError::Validation(format!(
            "{field} must be a safe relative directory name"
        )));
    }
    let path = Path::new(raw);
    for comp in path.components() {
        if !matches!(comp, Component::Normal(_)) {
            return Err(SettingsError::Validation(format!(
                "{field} contains forbidden path component"
            )));
        }
    }
    Ok(())
}

fn strip_comment(line: &str) -> &str {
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

fn parse_bool(val: &str) -> Result<bool, SettingsError> {
    match val {
        "true" => Ok(true),
        "false" => Ok(false),
        _ => Err(SettingsError::Parse(format!("invalid boolean '{val}'"))),
    }
}

fn parse_quoted(val: &str) -> Result<String, SettingsError> {
    if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
        Ok(val[1..val.len() - 1].replace("\\\"", "\""))
    } else {
        Err(SettingsError::Parse(format!(
            "expected quoted string: {val}"
        )))
    }
}

fn escape_toml_str(raw: &str) -> String {
    raw.replace('\\', "\\\\").replace('"', "\\\"")
}
