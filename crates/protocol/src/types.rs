use cyberdeck_core::SystemSnapshot;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// Protocol major version implemented by this crate.
pub const PROTOCOL_VERSION: u16 = 1;

/// Maximum encoded IPC message length in bytes (64 KiB, including trailing `\n`).
pub const MAX_MESSAGE_BYTES: usize = 65_536;

/// Default local Unix socket path on Linux.
pub const DEFAULT_SOCKET_PATH: &str = "/run/cyberdeck/control.sock";

/// Maximum permitted `request_id` length in ASCII bytes.
pub const MAX_REQUEST_ID_LEN: usize = 64;

/// Allowed v1 daemon actions. Arbitrary command execution is explicitly forbidden.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    Ping,
    GetSnapshot,
    GetVersion,
    ListApplications,
}

/// Versioned IPC request envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub request_id: String,
    pub version: u16,
    pub action: Action,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arguments: Option<Map<String, Value>>,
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

    /// Validates `request_id`, protocol version, and action arguments.
    pub fn validate(&self) -> Result<(), (ProtocolErrorCode, String)> {
        if !is_valid_request_id(&self.request_id) {
            return Err((
                ProtocolErrorCode::InvalidRequest,
                "request_id must be 1..=64 ASCII alphanumeric, '-', '_', or '.' characters"
                    .to_string(),
            ));
        }

        if self.version != PROTOCOL_VERSION {
            return Err((
                ProtocolErrorCode::VersionMismatch,
                format!(
                    "unsupported protocol version {}; expected {}",
                    self.version, PROTOCOL_VERSION
                ),
            ));
        }

        if let Some(args) = &self.arguments {
            if !args.is_empty() {
                return Err((
                    ProtocolErrorCode::InvalidArguments,
                    format!("action {:?} does not accept arguments in v1", self.action),
                ));
            }
        }

        Ok(())
    }
}

/// Versioned IPC response envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Response {
    pub request_id: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<ResponseData>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<ResponseError>,
}

impl Response {
    pub fn ok(request_id: impl Into<String>, data: ResponseData) -> Self {
        Self {
            request_id: request_id.into(),
            ok: true,
            data: Some(data),
            error: None,
        }
    }

    pub fn err(
        request_id: impl Into<String>,
        code: ProtocolErrorCode,
        message: impl Into<String>,
    ) -> Self {
        Self {
            request_id: request_id.into(),
            ok: false,
            data: None,
            error: Some(ResponseError {
                code,
                message: message.into(),
            }),
        }
    }

    /// Validates the mutual-exclusion invariant between `ok`, `data`, and `error`.
    pub fn validate(&self) -> Result<(), String> {
        if self.request_id.is_empty() || self.request_id.len() > MAX_REQUEST_ID_LEN {
            return Err("response request_id has invalid length".to_string());
        }
        if self.ok {
            if self.data.is_none() || self.error.is_some() {
                return Err("ok=true response must include data and omit error".to_string());
            }
        } else if self.data.is_some() || self.error.is_none() {
            return Err("ok=false response must include error and omit data".to_string());
        }
        Ok(())
    }
}

/// Typed success payload for v1 responses.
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
        applications: Vec<ApplicationEntry>,
    },
}

/// Application entry returned by `list_applications`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApplicationEntry {
    pub id: String,
    pub name: String,
    pub available: bool,
}

/// Structured error payload for failed responses.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResponseError {
    pub code: ProtocolErrorCode,
    pub message: String,
}

/// Machine-readable protocol error codes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProtocolErrorCode {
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

pub fn is_valid_request_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_REQUEST_ID_LEN
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
}
