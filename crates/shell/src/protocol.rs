//! Minimal local mirror of the CyberDeck OS Phase 04 Protocol v1 JSON contract.
//!
//! This mirrors `crates/protocol` and `crates/core::model` so `crates/shell` stays a
//! standalone Cargo package during Phase 05 parallel work without mutating the root
//! workspace `Cargo.toml`. Once Phase 04 and Phase 05 are integrated after VM verification,
//! replace this module with a path dependency on `cyberdeck-protocol = { path = "../protocol" }`.

use serde::{Deserialize, Serialize};
use std::fmt;

/// Active IPC protocol version (newline-delimited JSON over Unix domain socket).
pub const PROTOCOL_VERSION: u16 = 1;

/// Active telemetry snapshot schema version.
pub const SNAPSHOT_SCHEMA_VERSION: u16 = 1;

/// Hard upper bound for a single framed JSON message (64 KiB, excluding or including newline).
pub const MAX_MESSAGE_BYTES: usize = 65_536;

/// Default Linux daemon Unix domain socket path.
pub const DEFAULT_SOCKET_PATH: &str = "/run/cyberdeck/control.sock";

/// Client request envelope mirroring `crates/protocol` v1 (`deny_unknown_fields`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub request_id: String,
    pub version: u16,
    pub action: Action,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arguments: Option<serde_json::Map<String, serde_json::Value>>,
}

impl Request {
    pub fn new(request_id: impl Into<String>, action: Action) -> Self {
        Self {
            request_id: request_id.into(),
            version: PROTOCOL_VERSION,
            action,
            arguments: None,
        }
    }
}

/// Allowlisted Phase 04 v1 daemon actions (no arbitrary command execution).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    Ping,
    GetSnapshot,
    GetVersion,
    ListApplications,
}

/// Daemon response envelope mirroring `crates/protocol` v1 (`deny_unknown_fields`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Response {
    pub request_id: String,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<ResponseData>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ProtocolError>,
}

impl Response {
    /// Enforce the same mutual-exclusion invariant as `crates/protocol::Response::validate`.
    pub fn validate(&self) -> Result<(), FramingError> {
        if self.request_id.is_empty() || self.request_id.len() > 64 {
            return Err(FramingError::InvalidJson(
                "response request_id has invalid length".to_owned(),
            ));
        }
        if self.ok {
            if self.data.is_none() || self.error.is_some() {
                return Err(FramingError::InvalidJson(
                    "ok=true response must include data and omit error".to_owned(),
                ));
            }
        } else if self.data.is_some() || self.error.is_none() {
            return Err(FramingError::InvalidJson(
                "ok=false response must include error and omit data".to_owned(),
            ));
        }
        Ok(())
    }
}

/// Tagged payload inside `Response::data`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ResponseData {
    Pong {
        status: String,
    },
    Snapshot {
        snapshot: SystemSnapshot,
    },
    Version {
        service: String,
        service_version: String,
        protocol_version: u16,
        snapshot_schema_version: u16,
    },
    Applications {
        applications: Vec<ApplicationSummary>,
    },
}

/// Point-in-time telemetry snapshot mirroring `crates/core/src/model.rs`.
///
/// Missing hardware or unavailable readings are `None` (JSON `null`), never faked defaults.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SystemSnapshot {
    pub schema_version: u16,
    pub sampled_at_unix_ms: u64,
    pub cpu_percent: Option<f32>,
    pub memory_total_bytes: Option<u64>,
    pub memory_available_bytes: Option<u64>,
    pub uptime_seconds: Option<u64>,
    pub battery_percent: Option<u8>,
    pub temperature_celsius: Option<f32>,
    pub network: Vec<NetworkInterface>,
    pub warnings: Vec<String>,
}

/// Network interface counters mirroring `crates/core/src/model.rs`.
///
/// MAC addresses are never read or transmitted.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NetworkInterface {
    pub name: String,
    pub operstate: Option<String>,
    pub rx_bytes: Option<u64>,
    pub tx_bytes: Option<u64>,
    pub rx_bytes_per_sec: Option<f64>,
    pub tx_bytes_per_sec: Option<f64>,
    pub counter_reset: bool,
}

/// Application discovery summary returned by `list_applications`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApplicationSummary {
    pub id: String,
    pub name: String,
    pub available: bool,
}

/// Structured error returned by the daemon.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProtocolError {
    pub code: ErrorCode,
    pub message: String,
}

/// Exact error codes defined in Phase 04 `crates/protocol`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    MessageTooLarge,
    InvalidJson,
    InvalidRequest,
    VersionMismatch,
    InvalidArguments,
    UnsupportedAction,
    SnapshotUnavailable,
    SnapshotStale,
    Busy,
    Timeout,
    UnsupportedPlatform,
    Internal,
}

impl fmt::Display for ErrorCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let label = match self {
            Self::MessageTooLarge => "message_too_large",
            Self::InvalidJson => "invalid_json",
            Self::InvalidRequest => "invalid_request",
            Self::VersionMismatch => "version_mismatch",
            Self::InvalidArguments => "invalid_arguments",
            Self::UnsupportedAction => "unsupported_action",
            Self::SnapshotUnavailable => "snapshot_unavailable",
            Self::SnapshotStale => "snapshot_stale",
            Self::Busy => "busy",
            Self::Timeout => "timeout",
            Self::UnsupportedPlatform => "unsupported_platform",
            Self::Internal => "internal",
        };
        f.write_str(label)
    }
}

/// Client-side framing and validation errors.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FramingError {
    MessageTooLarge { bytes: usize },
    EmptyMessage,
    InvalidJson(String),
    VersionMismatch { expected: u16, got: u16 },
    RequestIdMismatch { expected: String, got: String },
}

impl fmt::Display for FramingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MessageTooLarge { bytes } => {
                write!(
                    f,
                    "message size {bytes} exceeds {MAX_MESSAGE_BYTES} byte limit"
                )
            }
            Self::EmptyMessage => f.write_str("empty protocol message"),
            Self::InvalidJson(err) => write!(f, "invalid protocol JSON: {err}"),
            Self::VersionMismatch { expected, got } => {
                write!(
                    f,
                    "snapshot schema version mismatch (expected {expected}, got {got})"
                )
            }
            Self::RequestIdMismatch { expected, got } => {
                write!(
                    f,
                    "response request_id mismatch (expected {expected}, got {got})"
                )
            }
        }
    }
}

impl std::error::Error for FramingError {}

/// Serialize a request as a single newline-delimited JSON line within [`MAX_MESSAGE_BYTES`].
pub fn encode_request_line(request: &Request) -> Result<Vec<u8>, FramingError> {
    let mut bytes =
        serde_json::to_vec(request).map_err(|e| FramingError::InvalidJson(e.to_string()))?;
    bytes.push(b'\n');
    if bytes.len() > MAX_MESSAGE_BYTES {
        return Err(FramingError::MessageTooLarge { bytes: bytes.len() });
    }
    Ok(bytes)
}

/// Decode a single newline-delimited JSON response line enforcing [`MAX_MESSAGE_BYTES`].
pub fn decode_response_line(line: &[u8]) -> Result<Response, FramingError> {
    if line.len() > MAX_MESSAGE_BYTES {
        return Err(FramingError::MessageTooLarge { bytes: line.len() });
    }
    let trimmed = trim_ascii_whitespace(line);
    if trimmed.is_empty() {
        return Err(FramingError::EmptyMessage);
    }
    let resp: Response =
        serde_json::from_slice(trimmed).map_err(|e| FramingError::InvalidJson(e.to_string()))?;
    resp.validate()?;
    Ok(resp)
}

fn trim_ascii_whitespace(mut bytes: &[u8]) -> &[u8] {
    while let Some(first) = bytes.first() {
        if first.is_ascii_whitespace() {
            bytes = &bytes[1..];
        } else {
            break;
        }
    }
    while let Some(last) = bytes.last() {
        if last.is_ascii_whitespace() {
            bytes = &bytes[..bytes.len() - 1];
        } else {
            break;
        }
    }
    bytes
}
