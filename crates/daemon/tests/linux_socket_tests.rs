#![cfg(target_os = "linux")]

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use cyberdeck_core::{RealClock, SystemSource, TelemetrySampler};
use cyberdeck_daemon::{run_server, DaemonConfig};
use cyberdeck_protocol::{
    decode_response_line, ProtocolErrorCode, ResponseData, MAX_MESSAGE_BYTES,
};

fn temp_runtime_dir(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cyberdeck-daemon-{label}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create runtime dir");
    dir
}

fn fixture_root(name: &str) -> PathBuf {
    if let Some(root) = std::env::var_os("CYBERDECK_TEST_TELEMETRY_DIR") {
        return PathBuf::from(root).join(name);
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("tests")
        .join("fixtures")
        .join("telemetry")
        .join(name)
}

fn wait_for_socket(path: &Path) {
    for _ in 0..40 {
        if fs::metadata(path).is_ok_and(|meta| meta.permissions().mode() & 0o777 == 0o660) {
            return;
        }
        thread::sleep(Duration::from_millis(25));
    }
    panic!("socket did not appear at {}", path.display());
}

#[test]
fn unix_socket_roundtrip_permissions_oversized_and_restart() {
    let dir = temp_runtime_dir("roundtrip");
    let sock = dir.join("control.sock");
    let shutdown = Arc::new(AtomicBool::new(false));

    let cfg = DaemonConfig {
        socket_path: sock.clone(),
        sample_interval: Duration::from_millis(200),
        max_sample_age: Duration::from_secs(5),
        io_timeout: Duration::from_secs(2),
        max_clients: 2,
        max_requests_per_connection: 8,
        socket_mode: 0o660,
    };

    let sampler = TelemetrySampler::new(
        SystemSource::with_root(fixture_root("normal")),
        RealClock::new(),
    );
    let server_shutdown = Arc::clone(&shutdown);
    let handle = thread::spawn(move || run_server(cfg, sampler, server_shutdown));

    wait_for_socket(&sock);

    // Restrictive permissions check (0660, no world bits)
    let mode = fs::metadata(&sock).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o660);

    // Ping + snapshot roundtrip
    let mut stream = UnixStream::connect(&sock).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    stream
        .write_all(br#"{"request_id":"p1","version":1,"action":"ping"}"#)
        .unwrap();
    stream.write_all(b"\n").unwrap();
    stream.flush().unwrap();

    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    let ping = decode_response_line(line.as_bytes()).unwrap();
    assert!(ping.ok);
    assert_eq!(
        ping.data,
        Some(ResponseData::Pong {
            status: "ok".to_string()
        })
    );

    writeln!(
        stream,
        r#"{{"request_id":"s1","version":1,"action":"get_snapshot"}}"#
    )
    .unwrap();
    line.clear();
    reader.read_line(&mut line).unwrap();
    let response = decode_response_line(line.as_bytes()).unwrap();
    assert_eq!(response.request_id, "s1");
    let Some(ResponseData::Snapshot { snapshot }) = response.data else {
        panic!("expected a snapshot: {response:?}");
    };
    assert!(snapshot.memory_total_bytes.unwrap() > 0);

    // Oversized frame rejected cleanly
    let mut bad = UnixStream::connect(&sock).unwrap();
    bad.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    let oversized = vec![b'a'; MAX_MESSAGE_BYTES + 16];
    let _ = bad.write_all(&oversized);
    let _ = bad.flush();
    let mut bad_reader = BufReader::new(bad);
    let mut err_line = String::new();
    bad_reader.read_line(&mut err_line).unwrap();
    let err_resp = decode_response_line(err_line.as_bytes()).unwrap();
    assert!(!err_resp.ok);
    assert_eq!(
        err_resp.error.unwrap().code,
        ProtocolErrorCode::MessageTooLarge
    );

    drop(reader);
    drop(stream);
    shutdown.store(true, Ordering::Relaxed);
    handle.join().unwrap().unwrap();
    assert!(!sock.exists(), "socket should be removed on clean shutdown");

    // Simulate an unclean exit, then restart with a stale socket.
    drop(std::os::unix::net::UnixListener::bind(&sock).unwrap());
    let sampler = TelemetrySampler::new(
        SystemSource::with_root(fixture_root("normal")),
        RealClock::new(),
    );
    let cfg = DaemonConfig {
        socket_path: sock.clone(),
        ..DaemonConfig::default()
    };
    run_server(cfg, sampler, Arc::new(AtomicBool::new(true))).unwrap();
    assert!(!sock.exists());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn unix_socket_preserves_running_listener() {
    let dir = temp_runtime_dir("active");
    let socket_path = dir.join("control.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket_path).unwrap();
    let cfg = DaemonConfig {
        socket_path: socket_path.clone(),
        ..DaemonConfig::default()
    };
    let sampler = TelemetrySampler::new(
        SystemSource::with_root(fixture_root("normal")),
        RealClock::new(),
    );
    let err = run_server(cfg, sampler, Arc::new(AtomicBool::new(true))).unwrap_err();
    assert!(err.to_string().contains("active"));
    UnixStream::connect(socket_path).unwrap();
    drop(listener);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn unix_socket_refuses_to_overwrite_regular_file() {
    let dir = temp_runtime_dir("non-socket");
    let target = dir.join("control.sock");
    fs::write(&target, b"do not delete").unwrap();

    let cfg = DaemonConfig {
        socket_path: target.clone(),
        ..DaemonConfig::default()
    };
    let sampler = TelemetrySampler::new(
        SystemSource::with_root(fixture_root("normal")),
        RealClock::new(),
    );
    let err = run_server(cfg, sampler, Arc::new(AtomicBool::new(false))).unwrap_err();
    assert!(err.to_string().contains("non-socket"));
    assert!(target.exists());

    let _ = fs::remove_dir_all(&dir);
}
