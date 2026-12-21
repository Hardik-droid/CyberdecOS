use std::time::Duration;

use cyberdeck_core::SNAPSHOT_SCHEMA_VERSION;
use cyberdeck_protocol::{
    decode_request_line, encode_line, Action, ProtocolErrorCode, Response, ResponseData,
    PROTOCOL_VERSION,
};

use crate::cache::SharedSnapshotCache;
use crate::{SERVICE_NAME, SERVICE_VERSION};

/// Processes one bounded request frame and returns an encoded newline-delimited
/// JSON response frame.
pub fn handle_request_line(
    raw_line: &[u8],
    cache: &SharedSnapshotCache,
    now_mono: Duration,
) -> Vec<u8> {
    let response = match decode_request_line(raw_line) {
        Ok(req) => match req.action {
            Action::Ping => Response::ok(
                req.request_id,
                ResponseData::Pong {
                    status: "ok".to_string(),
                },
            ),
            Action::GetSnapshot => match cache.get(now_mono) {
                Ok(snapshot) => Response::ok(req.request_id, ResponseData::Snapshot { snapshot }),
                Err((code, message)) => Response::err(req.request_id, code, message),
            },
            Action::GetVersion => Response::ok(
                req.request_id,
                ResponseData::Version {
                    service: SERVICE_NAME.to_string(),
                    service_version: SERVICE_VERSION.to_string(),
                    protocol_version: PROTOCOL_VERSION,
                    snapshot_schema_version: SNAPSHOT_SCHEMA_VERSION,
                },
            ),
            // Phase 04 provides telemetry only; real app descriptors are integrated in Phase 06.
            Action::ListApplications => Response::ok(
                req.request_id,
                ResponseData::Applications {
                    applications: Vec::new(),
                },
            ),
        },
        Err(err) => {
            let id = err.request_id.unwrap_or_else(|| "unknown".to_string());
            Response::err(id, err.code, err.message)
        }
    };

    encode_response_safely(&response)
}

/// Encodes an error response frame for framing-layer errors (such as oversized input).
pub fn encode_error_response(code: ProtocolErrorCode, message: impl Into<String>) -> Vec<u8> {
    let response = Response::err("unknown", code, message);
    encode_response_safely(&response)
}

fn encode_response_safely(response: &Response) -> Vec<u8> {
    match encode_line(response) {
        Ok(bytes) => bytes,
        Err(err) => {
            let fallback = Response::err(&response.request_id, err.code, err.message);
            serde_json::to_vec(&fallback)
                .map(|mut b| {
                    b.push(b'\n');
                    b
                })
                .unwrap_or_else(|_| {
                    b"{\"request_id\":\"unknown\",\"ok\":false,\"error\":{\"code\":\"internal\",\"message\":\"encoding failed\"}}\n".to_vec()
                })
        }
    }
}
