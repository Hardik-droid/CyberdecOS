use std::io::Cursor;

use cyberdeck_core::{SystemSnapshot, SNAPSHOT_SCHEMA_VERSION};
use cyberdeck_protocol::{
    decode_request_line, decode_response_line, encode_line, read_bounded_line, Action,
    ProtocolErrorCode, Request, Response, ResponseData, MAX_MESSAGE_BYTES, PROTOCOL_VERSION,
};

#[test]
fn request_roundtrip_all_v1_actions() {
    for action in [
        Action::Ping,
        Action::GetSnapshot,
        Action::GetVersion,
        Action::ListApplications,
    ] {
        let req = Request::new("req-1.ok", action);
        let encoded = encode_line(&req).unwrap();
        assert!(encoded.ends_with(b"\n"));
        let decoded = decode_request_line(&encoded).unwrap();
        assert_eq!(decoded, req);
    }
}

#[test]
fn request_rejects_version_mismatch_unknown_fields_and_arguments() {
    // Version mismatch
    let raw = br#"{"request_id":"r1","version":2,"action":"ping"}"#;
    let err = decode_request_line(raw).unwrap_err();
    assert_eq!(err.code, ProtocolErrorCode::VersionMismatch);
    assert_eq!(err.request_id.as_deref(), Some("r1"));

    // Arbitrary command injection / unknown field
    let raw = br#"{"request_id":"r2","version":1,"action":"ping","cmd":"whoami"}"#;
    assert_eq!(
        decode_request_line(raw).unwrap_err().code,
        ProtocolErrorCode::InvalidJson
    );

    // Unsupported action
    let raw = br#"{"request_id":"r3","version":1,"action":"exec_shell"}"#;
    assert_eq!(
        decode_request_line(raw).unwrap_err().code,
        ProtocolErrorCode::InvalidJson
    );

    // Non-empty unexpected arguments
    let raw = br#"{"request_id":"r4","version":1,"action":"get_snapshot","arguments":{"extra":1}}"#;
    assert_eq!(
        decode_request_line(raw).unwrap_err().code,
        ProtocolErrorCode::InvalidArguments
    );

    // Invalid request_id with spaces/control chars
    let raw = br#"{"request_id":"bad id!","version":1,"action":"ping"}"#;
    assert_eq!(
        decode_request_line(raw).unwrap_err().code,
        ProtocolErrorCode::InvalidRequest
    );

    // Malformed JSON
    assert_eq!(
        decode_request_line(b"{not-json").unwrap_err().code,
        ProtocolErrorCode::InvalidJson
    );

    // Empty frame
    assert_eq!(
        decode_request_line(b"   \n").unwrap_err().code,
        ProtocolErrorCode::InvalidRequest
    );
}

#[test]
fn framing_enforces_64kib_limit_without_unbounded_read() {
    // Exact limit succeeds (MAX_MESSAGE_BYTES including trailing '\n')
    let mut exact = vec![b'x'; MAX_MESSAGE_BYTES - 1];
    exact.push(b'\n');
    let mut cursor = Cursor::new(exact);
    let frame = read_bounded_line(&mut cursor, MAX_MESSAGE_BYTES)
        .unwrap()
        .unwrap();
    assert_eq!(frame.len(), MAX_MESSAGE_BYTES - 1);

    // One byte over limit fails
    let mut over = vec![b'x'; MAX_MESSAGE_BYTES];
    over.push(b'\n');
    let mut cursor = Cursor::new(over);
    let err = read_bounded_line(&mut cursor, MAX_MESSAGE_BYTES).unwrap_err();
    assert_eq!(err.code, ProtocolErrorCode::MessageTooLarge);

    // Huge unterminated stream fails immediately
    let huge = vec![b'a'; MAX_MESSAGE_BYTES + 4096];
    let mut cursor = Cursor::new(huge);
    let err = read_bounded_line(&mut cursor, MAX_MESSAGE_BYTES).unwrap_err();
    assert_eq!(err.code, ProtocolErrorCode::MessageTooLarge);

    // Unterminated short line fails
    let mut cursor = Cursor::new(b"{\"partial\":true}".to_vec());
    let err = read_bounded_line(&mut cursor, MAX_MESSAGE_BYTES).unwrap_err();
    assert_eq!(err.code, ProtocolErrorCode::InvalidRequest);

    // Clean EOF returns None
    let mut cursor = Cursor::new(Vec::<u8>::new());
    assert_eq!(
        read_bounded_line(&mut cursor, MAX_MESSAGE_BYTES).unwrap(),
        None
    );
}

#[test]
fn response_roundtrip_and_invariant_validation() {
    let snap = SystemSnapshot {
        schema_version: SNAPSHOT_SCHEMA_VERSION,
        sampled_at_unix_ms: 1_700_000_000_000,
        cpu_percent: None,
        memory_total_bytes: Some(2_048_000 * 1024),
        memory_available_bytes: None,
        uptime_seconds: Some(42),
        battery_percent: None,
        temperature_celsius: None,
        network: Vec::new(),
        warnings: vec!["cpu: awaiting second sample for delta".to_string()],
    };
    let resp = Response::ok("req-snap", ResponseData::Snapshot { snapshot: snap });
    let encoded = encode_line(&resp).unwrap();
    let decoded = decode_response_line(&encoded).unwrap();
    assert_eq!(decoded, resp);
    assert_eq!(PROTOCOL_VERSION, 1);

    // Violate ok/data/error mutual exclusion
    let invalid = br#"{"request_id":"r1","ok":true}"#;
    assert_eq!(
        decode_response_line(invalid).unwrap_err().code,
        ProtocolErrorCode::InvalidRequest
    );
    let invalid_both = br#"{"request_id":"r1","ok":false,"data":{"type":"pong","status":"ok"},"error":{"code":"internal","message":"x"}}"#;
    assert_eq!(
        decode_response_line(invalid_both).unwrap_err().code,
        ProtocolErrorCode::InvalidRequest
    );
}
