use std::path::PathBuf;

use cyberdeck_core::{SystemSnapshot, SNAPSHOT_SCHEMA_VERSION};
use cyberdeck_ctl::{action_for, format_response, parse_args, Command, CtlError};
use cyberdeck_protocol::{Action, ProtocolErrorCode, Response, ResponseData};

fn strs(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| s.to_string()).collect()
}

#[test]
fn parse_valid_cli_commands_and_flags() {
    let ping = parse_args(&strs(&["ping"])).unwrap();
    assert_eq!(ping.command, Command::Ping);
    assert_eq!(action_for(&ping.command), Some(Action::Ping));

    let status = parse_args(&strs(&["status", "--json", "--socket", "/tmp/my.sock"])).unwrap();
    assert_eq!(status.command, Command::Status);
    assert!(status.json);
    assert_eq!(status.socket_path, PathBuf::from("/tmp/my.sock"));

    let ver = parse_args(&strs(&["--socket", "/tmp/x.sock", "version"])).unwrap();
    assert_eq!(ver.command, Command::Version);
    assert_eq!(ver.socket_path, PathBuf::from("/tmp/x.sock"));

    let apps = parse_args(&strs(&["apps", "list"])).unwrap();
    assert_eq!(apps.command, Command::AppsList);
    assert_eq!(action_for(&apps.command), Some(Action::ListApplications));

    let help = parse_args(&strs(&["--help"])).unwrap();
    assert_eq!(help.command, Command::Help);
}

#[test]
fn parse_rejects_invalid_commands_and_options() {
    assert_eq!(parse_args(&strs(&[])).unwrap_err().exit_code(), 2);
    assert_eq!(parse_args(&strs(&["bogus"])).unwrap_err().exit_code(), 2);
    assert_eq!(
        parse_args(&strs(&["apps", "exec"]))
            .unwrap_err()
            .exit_code(),
        2
    );
    assert_eq!(
        parse_args(&strs(&["ping", "--unknown"]))
            .unwrap_err()
            .exit_code(),
        2
    );
    assert_eq!(
        parse_args(&strs(&["status", "--socket"]))
            .unwrap_err()
            .exit_code(),
        2
    );
}

#[test]
fn format_status_shows_unavailable_never_fake_zero() {
    let snap = SystemSnapshot {
        schema_version: SNAPSHOT_SCHEMA_VERSION,
        sampled_at_unix_ms: 1_700_000_000_000,
        cpu_percent: None,
        memory_total_bytes: Some(2_097_152 * 1024),
        memory_available_bytes: None,
        uptime_seconds: Some(99),
        battery_percent: None,
        temperature_celsius: None,
        network: Vec::new(),
        warnings: vec!["memory: MemAvailable absent in /proc/meminfo".to_string()],
    };
    let resp = Response::ok("ctl-1", ResponseData::Snapshot { snapshot: snap });

    let human = format_response(&Command::Status, &resp, false).unwrap();
    assert!(human.contains("CPU:         unavailable"));
    assert!(human.contains("Battery:     unavailable"));
    assert!(human.contains("Temperature: unavailable"));
    assert!(human.contains("99 s"));
    assert!(human.contains("MemAvailable absent"));

    let json = format_response(&Command::Status, &resp, true).unwrap();
    let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
    assert!(parsed["cpu_percent"].is_null());
    assert!(parsed["battery_percent"].is_null());
    assert!(parsed["temperature_celsius"].is_null());
    assert!(parsed["memory_available_bytes"].is_null());
    assert_eq!(
        parsed["memory_total_bytes"].as_u64(),
        Some(2_097_152 * 1024)
    );
}

#[test]
fn format_error_response_returns_nonzero_error() {
    let err_resp = Response::err(
        "ctl-2",
        ProtocolErrorCode::SnapshotUnavailable,
        "no snapshot yet",
    );
    let err = format_response(&Command::Status, &err_resp, false).unwrap_err();
    assert_eq!(err.exit_code(), 1);
    assert!(matches!(
        err,
        CtlError::Protocol(ProtocolErrorCode::SnapshotUnavailable, _)
    ));
}

#[cfg(not(target_os = "linux"))]
#[test]
fn send_request_fails_closed_on_non_linux() {
    let err = cyberdeck_ctl::send_request(
        &PathBuf::from("/run/cyberdeck/control.sock"),
        Action::Ping,
        cyberdeck_ctl::DEFAULT_CLIENT_TIMEOUT,
    )
    .unwrap_err();
    assert_eq!(err.exit_code(), 1);
    assert!(matches!(err, CtlError::UnsupportedPlatform(_)));
}
