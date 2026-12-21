//! Phase 08A Authorized Security Toolkit module.
//!
//! Enforces explicit user-configured lab scope, explicit confirmation for active
//! checks, path-bounded offline capture inspection, and zero auto-scanning.

use std::fmt;
use std::fs;
use std::path::{Component, Path, PathBuf};

pub const WIFI_MONITOR_MODE_STATUS: &str = "UNTESTED";
pub const WIFI_PACKET_INJECTION_STATUS: &str = "UNTESTED";
pub const MAX_CAPTURE_PACKETS: u32 = 1000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SecurityToolInfo {
    pub id: &'static str,
    pub name: &'static str,
    pub binary_path: &'static str,
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SecurityError {
    InvalidTarget(String),
    ConfirmationRequired,
    PathBoundary(String),
    MissingTool(String),
}

impl fmt::Display for SecurityError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidTarget(msg) => write!(f, "invalid lab target: {msg}"),
            Self::ConfirmationRequired => {
                f.write_str("explicit user confirmation is required for active lab tests")
            }
            Self::PathBoundary(msg) => write!(f, "capture path error: {msg}"),
            Self::MissingTool(msg) => write!(f, "tool not installed: {msg}"),
        }
    }
}

impl std::error::Error for SecurityError {}

pub fn probe_security_tools() -> Vec<SecurityToolInfo> {
    let specs = [
        ("nmap", "Nmap", "/usr/bin/nmap"),
        ("tcpdump", "tcpdump", "/usr/bin/tcpdump"),
        ("tshark", "TShark", "/usr/bin/tshark"),
        ("dig", "DNS Lookup (dig)", "/usr/bin/dig"),
        ("ip", "iproute2 (ip)", "/usr/sbin/ip"),
        ("openssl", "OpenSSL", "/usr/bin/openssl"),
        ("curl", "curl", "/usr/bin/curl"),
    ];
    specs
        .into_iter()
        .map(|(id, name, binary_path)| SecurityToolInfo {
            id,
            name,
            binary_path,
            available: Path::new(binary_path).is_file(),
        })
        .collect()
}

/// Validates a user-configured lab target (hostname or IP literal, zero shell metacharacters).
pub fn validate_lab_target(target: &str) -> Result<String, SecurityError> {
    let trimmed = target.trim();
    if trimmed.is_empty() || trimmed.len() > 253 {
        return Err(SecurityError::InvalidTarget(
            "target must be 1..=253 characters".to_string(),
        ));
    }
    if !trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-' || b == b':' || b == b'/')
    {
        return Err(SecurityError::InvalidTarget(
            "target contains forbidden characters".to_string(),
        ));
    }
    if trimmed.starts_with('-') {
        return Err(SecurityError::InvalidTarget(
            "target must not start with '-'".to_string(),
        ));
    }
    Ok(trimmed.to_string())
}

/// Validates that a `.pcap` / `.pcapng` capture file stays inside `captures_root`.
pub fn validate_capture_subpath(
    captures_root: &Path,
    rel_path: &str,
) -> Result<PathBuf, SecurityError> {
    if rel_path.is_empty()
        || rel_path.contains('\0')
        || rel_path.contains('\\')
        || rel_path.starts_with('/')
    {
        return Err(SecurityError::PathBoundary(
            "capture path must be relative".to_string(),
        ));
    }
    for comp in Path::new(rel_path).components() {
        if !matches!(comp, Component::Normal(_)) {
            return Err(SecurityError::PathBoundary(
                "forbidden traversal component".to_string(),
            ));
        }
    }
    let root_canon =
        fs::canonicalize(captures_root).map_err(|e| SecurityError::PathBoundary(e.to_string()))?;
    let target = root_canon.join(rel_path);
    let cand_canon =
        fs::canonicalize(&target).map_err(|e| SecurityError::PathBoundary(e.to_string()))?;
    if !cand_canon.starts_with(&root_canon) {
        return Err(SecurityError::PathBoundary(
            "symlink escape outside captures directory".to_string(),
        ));
    }
    Ok(cand_canon)
}

/// Builds a fixed-argument Nmap ping-probe command requiring explicit confirmation.
pub fn build_nmap_probe_argv(target: &str, confirmed: bool) -> Result<Vec<String>, SecurityError> {
    if !confirmed {
        return Err(SecurityError::ConfirmationRequired);
    }
    let clean = validate_lab_target(target)?;
    Ok(vec!["-sn".to_string(), "-n".to_string(), clean])
}

/// Builds a fixed-argument offline `.pcap` inspection command for `tcpdump`.
pub fn build_tcpdump_offline_argv(
    captures_root: &Path,
    rel_path: &str,
    max_packets: u32,
) -> Result<Vec<String>, SecurityError> {
    let cap_path = validate_capture_subpath(captures_root, rel_path)?;
    let bounded = max_packets.clamp(1, MAX_CAPTURE_PACKETS);
    Ok(vec![
        "-nn".to_string(),
        "-c".to_string(),
        bounded.to_string(),
        "-r".to_string(),
        cap_path.display().to_string(),
    ])
}
