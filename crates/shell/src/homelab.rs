//! Phase 08C Home Lab Client module.
//!
//! Manages explicit SSH host records with strict host-key verification
//! (never disables host-key checking, never stores raw passwords), bounded
//! read-only status commands, and optional Docker status disabled by default.

use std::collections::HashSet;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

pub const HOSTS_SCHEMA_VERSION: u32 = 1;
pub const SSH_CONNECT_TIMEOUT_SECS: u32 = 5;

const FORBIDDEN_HOST_KEYS: &[&str] = &["password", "passphrase", "secret", "token"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostKeyPolicy {
    StrictYes,
    AcceptNew,
}

impl HostKeyPolicy {
    pub fn as_ssh_option(self) -> &'static str {
        match self {
            Self::StrictYes => "yes",
            Self::AcceptNew => "accept-new",
        }
    }

    pub fn parse(raw: &str) -> Result<Self, HomeLabError> {
        match raw {
            "yes" => Ok(Self::StrictYes),
            "accept-new" => Ok(Self::AcceptNew),
            other => Err(HomeLabError::Validation(format!(
                "invalid host_key_policy '{other}' (must be 'yes' or 'accept-new'; disabling host key check is forbidden)"
            ))),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SshHostRecord {
    pub id: String,
    pub display_name: String,
    pub hostname: String,
    pub port: u16,
    pub username: String,
    pub key_ref: Option<String>,
    pub host_key_policy: HostKeyPolicy,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadOnlyCheck {
    Uptime,
    Memory,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HomeLabError {
    Parse(String),
    Validation(String),
    Io(String),
}

impl fmt::Display for HomeLabError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Parse(msg) => write!(f, "hosts parse error: {msg}"),
            Self::Validation(msg) => write!(f, "hosts validation error: {msg}"),
            Self::Io(msg) => write!(f, "hosts I/O error: {msg}"),
        }
    }
}

impl std::error::Error for HomeLabError {}

pub fn resolve_hosts_path() -> Option<PathBuf> {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed).join("cyberdeck").join("hosts.toml"));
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
            .join("hosts.toml"),
    )
}

pub fn validate_host_record(rec: &SshHostRecord) -> Result<(), HomeLabError> {
    if rec.id.is_empty()
        || !rec
            .id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
    {
        return Err(HomeLabError::Validation("invalid host id".to_string()));
    }
    if rec.display_name.trim().is_empty() {
        return Err(HomeLabError::Validation("empty display_name".to_string()));
    }
    if rec.hostname.is_empty()
        || rec.hostname.starts_with('-')
        || !rec
            .hostname
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-' || b == b':')
    {
        return Err(HomeLabError::Validation("invalid hostname".to_string()));
    }
    if rec.port == 0 {
        return Err(HomeLabError::Validation(
            "port must be 1..=65535".to_string(),
        ));
    }
    if rec.username.is_empty()
        || rec.username.starts_with('-')
        || !rec
            .username
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-' || b == b'.')
    {
        return Err(HomeLabError::Validation("invalid username".to_string()));
    }
    if let Some(ref key_ref) = rec.key_ref {
        if key_ref.is_empty() || key_ref.contains('\0') || key_ref.contains("..") {
            return Err(HomeLabError::Validation("invalid key_ref".to_string()));
        }
    }
    Ok(())
}

/// Builds fixed OpenSSH arguments for a bounded read-only remote command.
pub fn build_ssh_readonly_argv(
    rec: &SshHostRecord,
    check: ReadOnlyCheck,
) -> Result<Vec<String>, HomeLabError> {
    validate_host_record(rec)?;
    let mut args = vec![
        "-o".to_string(),
        format!(
            "StrictHostKeyChecking={}",
            rec.host_key_policy.as_ssh_option()
        ),
        "-o".to_string(),
        "BatchMode=yes".to_string(),
        "-o".to_string(),
        format!("ConnectTimeout={SSH_CONNECT_TIMEOUT_SECS}"),
        "-p".to_string(),
        rec.port.to_string(),
    ];
    if let Some(ref key) = rec.key_ref {
        args.push("-i".to_string());
        args.push(key.clone());
    }
    args.push(format!("{}@{}", rec.username, rec.hostname));
    args.push(match check {
        ReadOnlyCheck::Uptime => "uptime".to_string(),
        ReadOnlyCheck::Memory => "free -b".to_string(),
    });
    Ok(args)
}

/// Parses and validates `hosts.toml` (`schema_version = 1`).
pub fn parse_and_validate_hosts(raw: &str) -> Result<Vec<SshHostRecord>, HomeLabError> {
    let mut schema_version: Option<u32> = None;
    let mut records: Vec<SshHostRecord> = Vec::new();
    let mut current: Option<HostDraft> = None;

    for raw_line in raw.lines() {
        let line = raw_line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line == "[[hosts]]" {
            if let Some(d) = current.take() {
                records.push(d.finish()?);
            }
            current = Some(HostDraft::default());
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            return Err(HomeLabError::Parse("expected key = value".to_string()));
        };
        let key = k.trim();
        let val = v.trim();
        if FORBIDDEN_HOST_KEYS.contains(&key) {
            return Err(HomeLabError::Validation(format!(
                "forbidden credential key '{key}'"
            )));
        }
        if let Some(ref mut d) = current {
            match key {
                "id" => d.id = Some(parse_quoted(val)?),
                "display_name" => d.display_name = Some(parse_quoted(val)?),
                "hostname" => d.hostname = Some(parse_quoted(val)?),
                "port" => {
                    d.port = val
                        .parse::<u16>()
                        .map_err(|_| HomeLabError::Parse("invalid port".into()))?;
                }
                "username" => d.username = Some(parse_quoted(val)?),
                "key_ref" => d.key_ref = Some(parse_quoted(val)?),
                "host_key_policy" => {
                    d.host_key_policy = Some(HostKeyPolicy::parse(&parse_quoted(val)?)?)
                }
                _ => {}
            }
        } else if key == "schema_version" {
            schema_version = Some(
                val.parse::<u32>()
                    .map_err(|_| HomeLabError::Parse("invalid schema_version".into()))?,
            );
        }
    }
    if let Some(d) = current.take() {
        records.push(d.finish()?);
    }
    if schema_version != Some(HOSTS_SCHEMA_VERSION) {
        return Err(HomeLabError::Validation(
            "schema_version must be 1".to_string(),
        ));
    }
    let mut seen = HashSet::new();
    for r in &records {
        validate_host_record(r)?;
        if !seen.insert(&r.id) {
            return Err(HomeLabError::Validation(format!(
                "duplicate host id '{}'",
                r.id
            )));
        }
    }
    Ok(records)
}

pub fn atomic_save_hosts(path: &Path, hosts: &[SshHostRecord]) -> Result<(), HomeLabError> {
    let mut seen = HashSet::new();
    for h in hosts {
        validate_host_record(h)?;
        if !seen.insert(&h.id) {
            return Err(HomeLabError::Validation("duplicate host id".into()));
        }
    }
    let mut out = String::from(
        "# CyberDeck OS Home Lab SSH hosts (schema_version = 1)\nschema_version = 1\n",
    );
    for h in hosts {
        out.push_str("\n[[hosts]]\n");
        out.push_str(&format!("id = \"{}\"\n", h.id));
        out.push_str(&format!(
            "display_name = \"{}\"\n",
            h.display_name.replace('"', "\\\"")
        ));
        out.push_str(&format!("hostname = \"{}\"\n", h.hostname));
        out.push_str(&format!("port = {}\n", h.port));
        out.push_str(&format!("username = \"{}\"\n", h.username));
        if let Some(ref k) = h.key_ref {
            out.push_str(&format!("key_ref = \"{}\"\n", k.replace('"', "\\\"")));
        }
        out.push_str(&format!(
            "host_key_policy = \"{}\"\n",
            h.host_key_policy.as_ssh_option()
        ));
    }
    let parent = path
        .parent()
        .ok_or_else(|| HomeLabError::Io("hosts path has no parent".into()))?;
    fs::create_dir_all(parent).map_err(|e| HomeLabError::Io(e.to_string()))?;
    let fname = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| HomeLabError::Io("invalid filename".into()))?;
    let tmp = parent.join(format!(".{fname}.tmp.{}", std::process::id()));
    let write_res = (|| -> Result<(), std::io::Error> {
        let mut opts = OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp)?;
        f.write_all(out.as_bytes())?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(HomeLabError::Io(err.to_string()));
    }
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(HomeLabError::Io(err.to_string()));
    }
    Ok(())
}

struct HostDraft {
    id: Option<String>,
    display_name: Option<String>,
    hostname: Option<String>,
    port: u16,
    username: Option<String>,
    key_ref: Option<String>,
    host_key_policy: Option<HostKeyPolicy>,
}

impl Default for HostDraft {
    fn default() -> Self {
        Self {
            id: None,
            display_name: None,
            hostname: None,
            port: 22,
            username: None,
            key_ref: None,
            host_key_policy: None,
        }
    }
}

impl HostDraft {
    fn finish(self) -> Result<SshHostRecord, HomeLabError> {
        Ok(SshHostRecord {
            id: self
                .id
                .ok_or_else(|| HomeLabError::Validation("missing id".into()))?,
            display_name: self
                .display_name
                .ok_or_else(|| HomeLabError::Validation("missing display_name".into()))?,
            hostname: self
                .hostname
                .ok_or_else(|| HomeLabError::Validation("missing hostname".into()))?,
            port: self.port,
            username: self
                .username
                .ok_or_else(|| HomeLabError::Validation("missing username".into()))?,
            key_ref: self.key_ref,
            host_key_policy: self.host_key_policy.unwrap_or(HostKeyPolicy::StrictYes),
        })
    }
}

fn parse_quoted(val: &str) -> Result<String, HomeLabError> {
    if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
        Ok(val[1..val.len() - 1].replace("\\\"", "\""))
    } else {
        Err(HomeLabError::Parse(format!(
            "expected quoted string: {val}"
        )))
    }
}
