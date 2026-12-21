//! Background worker-thread IPC client for `cyberdeckd`.
//!
//! Linux uses a Unix domain socket (`/run/cyberdeck/control.sock` by default) with
//! newline-delimited JSON capped at 64 KiB and explicit read/write timeouts.
//! Non-Linux hosts report an explicit disconnected/unsupported state without mocking data.

use crate::protocol::{SystemSnapshot, DEFAULT_SOCKET_PATH};
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread::{self, JoinHandle};

#[cfg(target_os = "linux")]
use std::sync::mpsc::RecvTimeoutError;
#[cfg(target_os = "linux")]
use std::time::Duration;

#[cfg(target_os = "linux")]
use crate::protocol::{encode_request_line, read_bounded_line, Action, Request, MAX_MESSAGE_BYTES};
#[cfg(target_os = "linux")]
use std::io::{BufReader, Write};
#[cfg(target_os = "linux")]
use std::os::unix::net::UnixStream;
#[cfg(target_os = "linux")]
use std::path::{Component, Path, PathBuf};

/// Polling cadence when connected to `cyberdeckd`.
pub const POLL_INTERVAL_SECS: u64 = 2;

/// IO timeout for Unix socket connect/read/write operations.
pub const IO_TIMEOUT_SECS: u64 = 2;

/// Bounded exponential backoff ceiling when retrying failed IPC connections.
pub const MAX_RETRY_BACKOFF_SECS: u64 = 30;

/// Compute bounded retry backoff seconds for a 1-indexed failure attempt.
pub fn retry_backoff_secs(attempt: u32) -> u64 {
    match attempt {
        0 | 1 => 2,
        2 => 4,
        3 => 8,
        4 => 15,
        _ => MAX_RETRY_BACKOFF_SECS,
    }
}

/// Commands sent from the UI thread to the IPC worker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IpcCommand {
    RefreshNow,
    Shutdown,
}

/// Events pushed from the IPC worker back to the UI thread via `slint::invoke_from_event_loop`.
#[derive(Debug, Clone, PartialEq)]
pub enum IpcEvent {
    Loading,
    Snapshot(SystemSnapshot),
    Offline {
        reason: String,
    },
    Retrying {
        reason: String,
        attempt: u32,
        next_retry_secs: u64,
    },
}

/// Handle to stop and join the background IPC worker thread cleanly.
pub struct IpcWorker {
    cmd_tx: Sender<IpcCommand>,
    join: Option<JoinHandle<()>>,
    endpoint_label: String,
}

impl IpcWorker {
    /// Start the single background IPC worker thread.
    ///
    /// `on_event` must be thread-safe and non-blocking (typically dispatching through
    /// `slint::invoke_from_event_loop`).
    pub fn start<F>(on_event: F) -> Self
    where
        F: Fn(IpcEvent) + Send + 'static,
    {
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let endpoint_label = configured_endpoint_label();
        let join = thread::Builder::new()
            .name("cyberdeck-shell-ipc".to_owned())
            .spawn(move || worker_loop(cmd_rx, on_event))
            .ok();

        Self {
            cmd_tx,
            join,
            endpoint_label,
        }
    }

    pub fn endpoint_label(&self) -> &str {
        &self.endpoint_label
    }

    pub fn refresh_now(&self) {
        let _ = self.cmd_tx.send(IpcCommand::RefreshNow);
    }

    pub fn shutdown(mut self) {
        let _ = self.cmd_tx.send(IpcCommand::Shutdown);
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for IpcWorker {
    fn drop(&mut self) {
        let _ = self.cmd_tx.send(IpcCommand::Shutdown);
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

/// Human-readable description of the IPC endpoint for the current target OS.
pub fn configured_endpoint_label() -> String {
    #[cfg(target_os = "linux")]
    {
        match resolve_socket_path() {
            Ok(path) => format!("Socket: {}", path.display()),
            Err(reason) => format!("Socket invalid: {reason}"),
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        format!(
            "IPC unavailable on {} (Linux Unix socket {} only)",
            std::env::consts::OS,
            DEFAULT_SOCKET_PATH
        )
    }
}

#[cfg(target_os = "linux")]
fn resolve_socket_path() -> Result<PathBuf, String> {
    let raw =
        std::env::var("CYBERDECK_SOCKET_PATH").unwrap_or_else(|_| DEFAULT_SOCKET_PATH.to_owned());
    let path = Path::new(&raw);
    if !path.is_absolute() {
        return Err("CYBERDECK_SOCKET_PATH must be absolute".to_owned());
    }
    if path.components().any(|c| matches!(c, Component::ParentDir)) {
        return Err("CYBERDECK_SOCKET_PATH must not contain '..'".to_owned());
    }
    Ok(path.to_path_buf())
}

#[cfg(target_os = "linux")]
fn worker_loop<F>(cmd_rx: Receiver<IpcCommand>, on_event: F)
where
    F: Fn(IpcEvent) + Send + 'static,
{
    let mut seq: u64 = 0;
    let mut attempt: u32 = 0;

    loop {
        on_event(IpcEvent::Loading);

        let socket_path = match resolve_socket_path() {
            Ok(path) => path,
            Err(reason) => {
                on_event(IpcEvent::Offline { reason });
                if wait_for_command(&cmd_rx, Duration::from_secs(MAX_RETRY_BACKOFF_SECS)) {
                    break;
                }
                continue;
            }
        };

        seq = seq.wrapping_add(1);
        let req_id = format!("shell-{seq}");
        let wait_duration = match fetch_snapshot(&socket_path, &req_id) {
            Ok(snapshot) => {
                attempt = 0;
                on_event(IpcEvent::Snapshot(snapshot));
                Duration::from_secs(POLL_INTERVAL_SECS)
            }
            Err(reason) => {
                attempt = attempt.saturating_add(1);
                let backoff = retry_backoff_secs(attempt);
                on_event(IpcEvent::Retrying {
                    reason,
                    attempt,
                    next_retry_secs: backoff,
                });
                Duration::from_secs(backoff)
            }
        };

        if wait_for_command(&cmd_rx, wait_duration) {
            break;
        }
    }
}

#[cfg(target_os = "linux")]
fn fetch_snapshot(socket_path: &Path, request_id: &str) -> Result<SystemSnapshot, String> {
    let mut stream = UnixStream::connect(socket_path)
        .map_err(|e| format!("Cannot connect to {}: {e}", socket_path.display()))?;
    let timeout = Duration::from_secs(IO_TIMEOUT_SECS);
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| format!("Failed setting read timeout: {e}"))?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| format!("Failed setting write timeout: {e}"))?;

    let req = Request::new(request_id, Action::GetSnapshot);
    let encoded = encode_request_line(&req).map_err(|e| e.to_string())?;
    stream
        .write_all(&encoded)
        .map_err(|e| format!("Failed writing request: {e}"))?;
    stream
        .flush()
        .map_err(|e| format!("Failed flushing request: {e}"))?;

    let line = read_bounded_line(&mut BufReader::new(stream), MAX_MESSAGE_BYTES)
        .map_err(|e| e.to_string())?
        .ok_or_else(|| "Daemon closed the connection without a response".to_owned())?;
    decode_snapshot(&line, request_id)
}

#[cfg(any(target_os = "linux", test))]
fn decode_snapshot(line: &[u8], request_id: &str) -> Result<SystemSnapshot, String> {
    use crate::protocol::{decode_response_line, ResponseData, SNAPSHOT_SCHEMA_VERSION};
    let response = decode_response_line(line).map_err(|e| e.to_string())?;
    if response.request_id != request_id {
        return Err("Daemon response request ID mismatch".to_owned());
    }
    if !response.ok {
        let msg = match response.error {
            Some(err) => format!("Daemon error ({:?}): {}", err.code, err.message),
            None => "Daemon returned ok=false without error payload".to_owned(),
        };
        return Err(msg);
    }

    match response.data {
        Some(ResponseData::Snapshot { snapshot }) => {
            if snapshot.schema_version != SNAPSHOT_SCHEMA_VERSION {
                return Err(format!(
                    "Unsupported snapshot schema {}",
                    snapshot.schema_version
                ));
            }
            Ok(snapshot)
        }
        Some(_) => Err("Unexpected response payload type for get_snapshot".to_owned()),
        None => Err("Daemon returned ok=true with empty payload".to_owned()),
    }
}

#[cfg(not(target_os = "linux"))]
fn worker_loop<F>(cmd_rx: Receiver<IpcCommand>, on_event: F)
where
    F: Fn(IpcEvent) + Send + 'static,
{
    let reason = format!(
        "Offline: Unix socket IPC ({DEFAULT_SOCKET_PATH}) is not supported on {}. No mock telemetry shown.",
        std::env::consts::OS
    );
    loop {
        on_event(IpcEvent::Offline {
            reason: reason.clone(),
        });
        // Sleep until explicit RefreshNow or Shutdown (zero idle CPU churn).
        match cmd_rx.recv() {
            Ok(IpcCommand::RefreshNow) => {
                on_event(IpcEvent::Loading);
            }
            Ok(IpcCommand::Shutdown) | Err(_) => break,
        }
    }
}

#[cfg(target_os = "linux")]
fn wait_for_command(cmd_rx: &Receiver<IpcCommand>, duration: Duration) -> bool {
    match cmd_rx.recv_timeout(duration) {
        Ok(IpcCommand::Shutdown) => true,
        Ok(IpcCommand::RefreshNow) => false,
        Err(RecvTimeoutError::Timeout) => false,
        Err(RecvTimeoutError::Disconnected) => true,
    }
}

#[cfg(test)]
mod tests {
    use super::decode_snapshot;

    #[test]
    fn reject_mismatched_or_incomplete_daemon_responses() {
        let wrong = br#"{"request_id":"wrong","ok":true,"data":{"type":"pong","status":"ok"}}"#;
        assert!(decode_snapshot(wrong, "shell-1")
            .unwrap_err()
            .contains("ID mismatch"));
        assert!(decode_snapshot(wrong, "wrong").is_err());
        assert!(decode_snapshot(br#"{"request_id":"shell-1","ok":true}"#, "shell-1").is_err());
    }
}
