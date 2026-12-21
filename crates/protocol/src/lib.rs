//! Versioned newline-delimited JSON IPC protocol (v1) for CyberDeck OS.
//!
//! Enforces strict validation, version matching, bounded message length
//! (64 KiB max), and a closed action enum with no arbitrary command execution.

pub mod framing;
pub mod types;

pub use framing::{
    decode_request_line, decode_response_line, encode_line, read_bounded_line, ProtocolError,
};
pub use types::{
    Action, ApplicationEntry, ProtocolErrorCode, Request, Response, ResponseData, ResponseError,
    DEFAULT_SOCKET_PATH, MAX_MESSAGE_BYTES, PROTOCOL_VERSION,
};
