use std::time::Duration;

use cyberdeck_core::{CachedSnapshot, SystemSnapshot, SNAPSHOT_SCHEMA_VERSION};
use cyberdeck_daemon::{
    handle_request_line, DaemonConfig, SharedSnapshotCache, SERVICE_NAME, SERVICE_VERSION,
};
use cyberdeck_protocol::{
    decode_response_line, ProtocolErrorCode, ResponseData, MAX_MESSAGE_BYTES, PROTOCOL_VERSION,
};

#[cfg(not(target_os = "linux"))]
#[derive(Debug)]
struct FixedClock;

#[cfg(not(target_os = "linux"))]
impl cyberdeck_core::Clock for FixedClock {
    fn unix_time_ms(&self) -> u64 {
        1_700_000_000_000
    }
    fn monotonic_elapsed(&self) -> Duration {
        Duration::from_secs(5)
    }
}

fn sample_snapshot(uptime: u64) -> CachedSnapshot {
    CachedSnapshot {
        snapshot: SystemSnapshot {
            schema_version: SNAPSHOT_SCHEMA_VERSION,
            sampled_at_unix_ms: 1_700_000_000_000,
            cpu_percent: None,
            memory_total_bytes: Some(2_097_152 * 1024),
            memory_available_bytes: Some(1_048_576 * 1024),
            uptime_seconds: Some(uptime),
            battery_percent: None,
            temperature_celsius: None,
            network: Vec::new(),
            warnings: Vec::new(),
        },
        sampled_at_mono: Duration::from_secs(10),
    }
}

#[test]
fn config_rejects_world_accessible_socket_and_invalid_bounds() {
    let mut cfg = DaemonConfig::default();
    assert!(cfg.validate().is_ok());

    cfg.socket_mode = 0o666;
    assert!(cfg.validate().is_err());

    cfg = DaemonConfig::default();
    cfg.max_clients = 0;
    assert!(cfg.validate().is_err());

    cfg = DaemonConfig::default();
    cfg.max_sample_age = Duration::from_millis(500);
    assert!(cfg.validate().is_err());
}

#[test]
fn cache_serves_shared_snapshot_and_detects_unavailable_and_stale() {
    let cache = SharedSnapshotCache::new(Duration::from_secs(5));

    // Empty cache -> SnapshotUnavailable
    let resp_bytes = handle_request_line(
        br#"{"request_id":"s1","version":1,"action":"get_snapshot"}"#,
        &cache,
        Duration::from_secs(10),
    );
    let resp = decode_response_line(&resp_bytes).unwrap();
    assert!(!resp.ok);
    assert_eq!(
        resp.error.unwrap().code,
        ProtocolErrorCode::SnapshotUnavailable
    );

    // Populate once -> subsequent calls return identical cached snapshot
    cache.store(sample_snapshot(123)).unwrap();
    let resp_bytes = handle_request_line(
        br#"{"request_id":"s2","version":1,"action":"get_snapshot"}"#,
        &cache,
        Duration::from_secs(12),
    );
    let resp = decode_response_line(&resp_bytes).unwrap();
    assert!(resp.ok);
    match resp.data.unwrap() {
        ResponseData::Snapshot { snapshot } => assert_eq!(snapshot.uptime_seconds, Some(123)),
        other => panic!("unexpected payload: {other:?}"),
    }

    // Past max_age -> SnapshotStale
    let resp_bytes = handle_request_line(
        br#"{"request_id":"s3","version":1,"action":"get_snapshot"}"#,
        &cache,
        Duration::from_secs(20),
    );
    let resp = decode_response_line(&resp_bytes).unwrap();
    assert!(!resp.ok);
    assert_eq!(resp.error.unwrap().code, ProtocolErrorCode::SnapshotStale);
}

#[test]
fn handler_supports_ping_version_apps_and_rejects_bad_requests() {
    let cache = SharedSnapshotCache::new(Duration::from_secs(10));

    let ping = decode_response_line(&handle_request_line(
        br#"{"request_id":"p1","version":1,"action":"ping"}"#,
        &cache,
        Duration::from_secs(1),
    ))
    .unwrap();
    assert!(ping.ok);
    assert_eq!(
        ping.data,
        Some(ResponseData::Pong {
            status: "ok".to_string()
        })
    );

    let ver = decode_response_line(&handle_request_line(
        br#"{"request_id":"v1","version":1,"action":"get_version"}"#,
        &cache,
        Duration::from_secs(1),
    ))
    .unwrap();
    assert_eq!(
        ver.data,
        Some(ResponseData::Version {
            service: SERVICE_NAME.to_string(),
            service_version: SERVICE_VERSION.to_string(),
            protocol_version: PROTOCOL_VERSION,
            snapshot_schema_version: SNAPSHOT_SCHEMA_VERSION,
        })
    );

    // Phase 04 exposes zero fake applications
    let apps = decode_response_line(&handle_request_line(
        br#"{"request_id":"a1","version":1,"action":"list_applications"}"#,
        &cache,
        Duration::from_secs(1),
    ))
    .unwrap();
    assert_eq!(
        apps.data,
        Some(ResponseData::Applications {
            applications: Vec::new()
        })
    );

    // Oversized line rejected cleanly
    let oversized = vec![b'z'; MAX_MESSAGE_BYTES + 1];
    let resp = decode_response_line(&handle_request_line(
        &oversized,
        &cache,
        Duration::from_secs(1),
    ))
    .unwrap();
    assert!(!resp.ok);
    assert_eq!(resp.error.unwrap().code, ProtocolErrorCode::MessageTooLarge);

    // Version mismatch rejected cleanly
    let resp = decode_response_line(&handle_request_line(
        br#"{"request_id":"m1","version":99,"action":"ping"}"#,
        &cache,
        Duration::from_secs(1),
    ))
    .unwrap();
    assert!(!resp.ok);
    assert_eq!(resp.error.unwrap().code, ProtocolErrorCode::VersionMismatch);
}

#[cfg(not(target_os = "linux"))]
#[test]
fn run_server_returns_unsupported_platform_on_non_linux() {
    use std::sync::atomic::AtomicBool;
    use std::sync::Arc;

    let sampler =
        cyberdeck_core::TelemetrySampler::new(cyberdeck_core::SystemSource::live(), FixedClock);
    let err = cyberdeck_daemon::run_server(
        DaemonConfig::default(),
        sampler,
        Arc::new(AtomicBool::new(false)),
    )
    .unwrap_err();
    assert!(matches!(
        err,
        cyberdeck_daemon::DaemonError::UnsupportedPlatform(_)
    ));
}

#[test]
fn app_descriptor_discovery_validates_and_rejects_unsafe_entries() {
    use cyberdeck_daemon::apps::{discover_applications, parse_descriptor_str};

    let valid = r#"
schema_version = 1
id = "terminal"
name = "Terminal"
exec_path = "/usr/bin/foot"
args = []
architectures = ["x86_64", "aarch64"]

[availability]
run_as_root = false
"#;
    let parsed = parse_descriptor_str(valid, "x86_64").unwrap();
    assert_eq!(parsed.id, "terminal");
    assert_eq!(parsed.name, "Terminal");

    let shell_bad = r#"
schema_version = 1
id = "evil"
name = "Evil"
exec_path = "/bin/sh"
args = ["-c", "id"]
architectures = ["x86_64"]
"#;
    assert!(parse_descriptor_str(shell_bad, "x86_64").is_err());

    let cmd_key_bad = r#"
schema_version = 1
id = "evil2"
name = "Evil2"
command = "foot"
exec_path = "/usr/bin/foot"
architectures = ["x86_64"]
"#;
    assert!(parse_descriptor_str(cmd_key_bad, "x86_64").is_err());

    let root_bad = r#"
schema_version = 1
id = "rootapp"
name = "RootApp"
exec_path = "/usr/bin/foot"
architectures = ["x86_64"]

[availability]
run_as_root = true
"#;
    assert!(parse_descriptor_str(root_bad, "x86_64").is_err());

    let wrong_arch = r#"
schema_version = 1
id = "armonly"
name = "ArmOnly"
exec_path = "/usr/bin/foot"
architectures = ["aarch64"]

[availability]
run_as_root = false
"#;
    assert!(parse_descriptor_str(wrong_arch, "x86_64").is_err());

    let tmp = std::env::temp_dir().join(format!("cd_apps_test_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).unwrap();
    std::fs::write(tmp.join("01-term.toml"), valid).unwrap();
    std::fs::write(tmp.join("02-dup.toml"), valid).unwrap();
    std::fs::write(tmp.join("03-bad.toml"), shell_bad).unwrap();

    let found = discover_applications(std::slice::from_ref(&tmp));
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].id, "terminal");
    let _ = std::fs::remove_dir_all(&tmp);
}
