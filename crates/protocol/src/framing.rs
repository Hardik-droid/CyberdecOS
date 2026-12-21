use std::fmt;
use std::io::{self, BufRead};

use serde::Serialize;

use crate::types::{ProtocolErrorCode, Request, Response, MAX_MESSAGE_BYTES};

/// Protocol framing, validation, or serialization error.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProtocolError {
    pub code: ProtocolErrorCode,
    pub message: String,
    pub request_id: Option<String>,
}

impl ProtocolError {
    pub fn new(code: ProtocolErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            request_id: None,
        }
    }

    pub fn with_request_id(mut self, request_id: String) -> Self {
        self.request_id = Some(request_id);
        self
    }
}

impl fmt::Display for ProtocolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}: {}", self.code, self.message)
    }
}

impl std::error::Error for ProtocolError {}

/// Serializes a value as a single newline-delimited JSON frame enforcing `MAX_MESSAGE_BYTES`.
pub fn encode_line<T: Serialize>(value: &T) -> Result<Vec<u8>, ProtocolError> {
    let mut bytes = serde_json::to_vec(value)
        .map_err(|err| ProtocolError::new(ProtocolErrorCode::Internal, err.to_string()))?;
    bytes.push(b'\n');
    if bytes.len() > MAX_MESSAGE_BYTES {
        return Err(ProtocolError::new(
            ProtocolErrorCode::MessageTooLarge,
            format!(
                "encoded message size {} exceeds limit {} bytes",
                bytes.len(),
                MAX_MESSAGE_BYTES
            ),
        ));
    }
    Ok(bytes)
}

/// Reads a single `\n`-terminated frame without allocating past `max_bytes`.
///
/// Returns `Ok(None)` on clean EOF before any bytes are read.
/// Returns `Err(MessageTooLarge)` as soon as more than `max_bytes` bytes are
/// encountered without a terminating newline.
pub fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    max_bytes: usize,
) -> Result<Option<Vec<u8>>, ProtocolError> {
    let mut out = Vec::new();
    loop {
        let available = match reader.fill_buf() {
            Ok(buf) => buf,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
                ) =>
            {
                return Err(ProtocolError::new(
                    ProtocolErrorCode::Timeout,
                    format!("read timed out: {err}"),
                ));
            }
            Err(err) => {
                return Err(ProtocolError::new(
                    ProtocolErrorCode::Internal,
                    format!("read failed: {err}"),
                ));
            }
        };

        if available.is_empty() {
            if out.is_empty() {
                return Ok(None);
            }
            return Err(ProtocolError::new(
                ProtocolErrorCode::InvalidRequest,
                "unterminated frame: missing trailing newline",
            ));
        }

        if let Some(pos) = available.iter().position(|&b| b == b'\n') {
            let chunk_len = pos + 1;
            if out.len().saturating_add(chunk_len) > max_bytes {
                reader.consume(chunk_len);
                return Err(ProtocolError::new(
                    ProtocolErrorCode::MessageTooLarge,
                    format!("frame exceeds maximum size of {max_bytes} bytes"),
                ));
            }
            out.extend_from_slice(&available[..pos]);
            reader.consume(chunk_len);
            if out.last() == Some(&b'\r') {
                out.pop();
            }
            return Ok(Some(out));
        }

        let remaining = max_bytes.saturating_sub(out.len());
        if available.len() >= remaining {
            let to_consume = remaining.min(available.len());
            reader.consume(to_consume);
            return Err(ProtocolError::new(
                ProtocolErrorCode::MessageTooLarge,
                format!("frame exceeds maximum size of {max_bytes} bytes"),
            ));
        }

        out.extend_from_slice(available);
        let consumed = available.len();
        reader.consume(consumed);
    }
}

/// Decodes and validates a request frame (without or with trailing newline).
pub fn decode_request_line(raw: &[u8]) -> Result<Request, ProtocolError> {
    let trimmed = strip_line_ending(raw);
    if trimmed.len() > MAX_MESSAGE_BYTES.saturating_sub(1) {
        return Err(ProtocolError::new(
            ProtocolErrorCode::MessageTooLarge,
            format!("request exceeds maximum size of {MAX_MESSAGE_BYTES} bytes"),
        ));
    }
    if trimmed.is_empty() || trimmed.iter().all(|b| b.is_ascii_whitespace()) {
        return Err(ProtocolError::new(
            ProtocolErrorCode::InvalidRequest,
            "empty request frame",
        ));
    }
    let req: Request = serde_json::from_slice(trimmed).map_err(|err| {
        ProtocolError::new(
            ProtocolErrorCode::InvalidJson,
            format!("invalid request JSON: {err}"),
        )
    })?;
    if let Err((code, msg)) = req.validate() {
        let mut err = ProtocolError::new(code, msg);
        if crate::types::is_valid_request_id(&req.request_id) {
            err = err.with_request_id(req.request_id.clone());
        }
        return Err(err);
    }
    Ok(req)
}

/// Decodes and validates a response frame (without or with trailing newline).
pub fn decode_response_line(raw: &[u8]) -> Result<Response, ProtocolError> {
    let trimmed = strip_line_ending(raw);
    if trimmed.len() > MAX_MESSAGE_BYTES.saturating_sub(1) {
        return Err(ProtocolError::new(
            ProtocolErrorCode::MessageTooLarge,
            format!("response exceeds maximum size of {MAX_MESSAGE_BYTES} bytes"),
        ));
    }
    let resp: Response = serde_json::from_slice(trimmed).map_err(|err| {
        ProtocolError::new(
            ProtocolErrorCode::InvalidJson,
            format!("invalid response JSON: {err}"),
        )
    })?;
    resp.validate()
        .map_err(|msg| ProtocolError::new(ProtocolErrorCode::InvalidRequest, msg))?;
    Ok(resp)
}

fn strip_line_ending(mut raw: &[u8]) -> &[u8] {
    if let Some(rest) = raw.strip_suffix(b"\n") {
        raw = rest;
    }
    if let Some(rest) = raw.strip_suffix(b"\r") {
        raw = rest;
    }
    raw
}
