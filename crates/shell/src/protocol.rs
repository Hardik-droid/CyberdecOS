//! Shared telemetry models and bounded framing used by the daemon and GUI.
pub use cyberdeck_core::{NetworkInterface, SystemSnapshot, SNAPSHOT_SCHEMA_VERSION};
pub use cyberdeck_protocol::{
    decode_response_line, encode_line as encode_request_line, read_bounded_line, Action,
    ApplicationEntry as ApplicationSummary, ProtocolErrorCode, Request, ResponseData,
    DEFAULT_SOCKET_PATH, MAX_MESSAGE_BYTES, PROTOCOL_VERSION,
};
