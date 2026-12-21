use std::fmt;

use serde::{Deserialize, Serialize};

/// Structured classification for telemetry failures.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorKind {
    /// Expected hardware or kernel interface is not present (for example, no battery in a VM).
    Absent,
    /// A file exists or could not be opened/read due to permissions, size limit, or encoding.
    Unreadable,
    /// File contents could not be parsed, failed range checks, or overflowed.
    Malformed,
    /// Cached snapshot exceeded its configured maximum age.
    Stale,
    /// Operation requires Linux runtime interfaces not present on this host OS.
    Unsupported,
    /// Sample state cannot produce a delta (first sample, zero elapsed interval, or counter reset).
    InvalidState,
    /// Generic I/O failure.
    Io,
}

/// Typed error returned by core parsers and telemetry samplers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TelemetryError {
    pub kind: ErrorKind,
    pub metric: String,
    pub detail: String,
}

impl TelemetryError {
    pub fn new(kind: ErrorKind, metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self {
            kind,
            metric: metric.into(),
            detail: detail.into(),
        }
    }

    pub fn absent(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::Absent, metric, detail)
    }

    pub fn unreadable(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::Unreadable, metric, detail)
    }

    pub fn malformed(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::Malformed, metric, detail)
    }

    pub fn stale(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::Stale, metric, detail)
    }

    pub fn unsupported(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::Unsupported, metric, detail)
    }

    pub fn invalid_state(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::InvalidState, metric, detail)
    }

    pub fn io(metric: impl Into<String>, detail: impl Into<String>) -> Self {
        Self::new(ErrorKind::Io, metric, detail)
    }
}

impl fmt::Display for TelemetryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?} ({}): {}", self.kind, self.metric, self.detail)
    }
}

impl std::error::Error for TelemetryError {}
