//! CLI client (`cyberdeckctl`) for querying `cyberdeckd` over the local Unix
//! socket protocol v1.

use std::fmt;
use std::path::{Path, PathBuf};
use std::time::Duration;

use cyberdeck_core::SystemSnapshot;
use cyberdeck_protocol::{
    Action, ApplicationEntry, ProtocolErrorCode, Response, ResponseData, DEFAULT_SOCKET_PATH,
};

pub const DEFAULT_CLIENT_TIMEOUT: Duration = Duration::from_secs(3);

/// Parsed CLI subcommands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Ping,
    Status,
    Version,
    AppsList,
    Help,
}

/// Parsed CLI invocation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CliArgs {
    pub command: Command,
    pub socket_path: PathBuf,
    pub json: bool,
}

/// Typed CLI failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CtlError {
    Usage(String),
    Unavailable(String),
    UnsupportedPlatform(String),
    Protocol(ProtocolErrorCode, String),
}

impl CtlError {
    pub fn exit_code(&self) -> u8 {
        match self {
            Self::Usage(_) => 2,
            Self::Unavailable(_) | Self::UnsupportedPlatform(_) | Self::Protocol(_, _) => 1,
        }
    }
}

impl fmt::Display for CtlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Usage(msg) => write!(f, "{msg}"),
            Self::Unavailable(msg) => write!(f, "daemon unavailable: {msg}"),
            Self::UnsupportedPlatform(msg) => write!(f, "unsupported platform: {msg}"),
            Self::Protocol(code, msg) => write!(f, "daemon error ({code:?}): {msg}"),
        }
    }
}

impl std::error::Error for CtlError {}

pub fn usage() -> &'static str {
    "Usage: cyberdeckctl <COMMAND> [OPTIONS]

Commands:
  ping              Check daemon liveness over local Unix socket
  status            Fetch real telemetry snapshot (use --json for SystemSnapshot JSON)
  version           Show daemon, protocol, and snapshot schema versions
  apps list         List registered applications from daemon

Options:
  --json            Emit machine-readable JSON output
  --socket <path>   Override Unix socket path (default: /run/cyberdeck/control.sock)
  --help, -h        Show this help text"
}

/// Parses CLI arguments strictly with no implicit fallback commands.
pub fn parse_args(args: &[String]) -> Result<CliArgs, CtlError> {
    let mut socket_path = PathBuf::from(DEFAULT_SOCKET_PATH);
    let mut json = false;
    let mut positionals = Vec::new();
    let mut idx = 0;

    while idx < args.len() {
        match args[idx].as_str() {
            "--help" | "-h" => {
                return Ok(CliArgs {
                    command: Command::Help,
                    socket_path,
                    json,
                });
            }
            "--json" => json = true,
            "--socket" => {
                idx += 1;
                let value = args
                    .get(idx)
                    .ok_or_else(|| CtlError::Usage("missing value for --socket".to_string()))?;
                if value.is_empty() {
                    return Err(CtlError::Usage(
                        "--socket path must not be empty".to_string(),
                    ));
                }
                socket_path = PathBuf::from(value);
            }
            other if other.starts_with('-') => {
                return Err(CtlError::Usage(format!("unknown option '{other}'")));
            }
            word => positionals.push(word),
        }
        idx += 1;
    }

    let command = match positionals.as_slice() {
        ["ping"] => Command::Ping,
        ["status"] => Command::Status,
        ["version"] => Command::Version,
        ["apps", "list"] => Command::AppsList,
        [] => return Err(CtlError::Usage("missing command".to_string())),
        other => {
            return Err(CtlError::Usage(format!(
                "unknown command '{}'",
                other.join(" ")
            )));
        }
    };

    Ok(CliArgs {
        command,
        socket_path,
        json,
    })
}

pub fn action_for(command: &Command) -> Option<Action> {
    match command {
        Command::Ping => Some(Action::Ping),
        Command::Status => Some(Action::GetSnapshot),
        Command::Version => Some(Action::GetVersion),
        Command::AppsList => Some(Action::ListApplications),
        Command::Help => None,
    }
}

/// Sends a protocol v1 request to `cyberdeckd` over the Linux Unix socket.
#[cfg(target_os = "linux")]
pub fn send_request(
    socket_path: &Path,
    action: Action,
    timeout: Duration,
) -> Result<Response, CtlError> {
    use std::io::{BufReader, Write};
    use std::os::unix::net::UnixStream;

    use cyberdeck_protocol::{
        decode_response_line, encode_line, read_bounded_line, Request, MAX_MESSAGE_BYTES,
    };

    let request_id = format!("ctl-{}", std::process::id());
    let req = Request::new(&request_id, action);
    let encoded = encode_line(&req).map_err(|err| CtlError::Protocol(err.code, err.message))?;

    let mut stream = UnixStream::connect(socket_path).map_err(|err| {
        CtlError::Unavailable(format!(
            "cannot connect to '{}': {err}",
            socket_path.display()
        ))
    })?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));

    stream
        .write_all(&encoded)
        .map_err(|err| CtlError::Unavailable(format!("failed to send request: {err}")))?;
    stream
        .flush()
        .map_err(|err| CtlError::Unavailable(format!("failed to flush request: {err}")))?;

    let mut reader = BufReader::new(stream);
    let raw = read_bounded_line(&mut reader, MAX_MESSAGE_BYTES)
        .map_err(|err| CtlError::Protocol(err.code, err.message))?
        .ok_or_else(|| {
            CtlError::Unavailable("daemon closed connection without replying".to_string())
        })?;

    let resp =
        decode_response_line(&raw).map_err(|err| CtlError::Protocol(err.code, err.message))?;
    if resp.request_id != request_id {
        return Err(CtlError::Protocol(
            ProtocolErrorCode::InvalidRequest,
            format!(
                "response request_id '{}' did not match '{}'",
                resp.request_id, request_id
            ),
        ));
    }
    Ok(resp)
}

/// Non-Linux compile guard: never pretends the daemon is reachable on Windows.
#[cfg(not(target_os = "linux"))]
pub fn send_request(
    socket_path: &Path,
    _action: Action,
    _timeout: Duration,
) -> Result<Response, CtlError> {
    Err(CtlError::UnsupportedPlatform(format!(
        "cannot connect to Linux Unix socket '{}' on this OS",
        socket_path.display()
    )))
}

/// Formats a verified daemon response for stdout (human or JSON mode).
pub fn format_response(
    command: &Command,
    response: &Response,
    json: bool,
) -> Result<String, CtlError> {
    if !response.ok {
        let err = response.error.as_ref().ok_or_else(|| {
            CtlError::Protocol(
                ProtocolErrorCode::InvalidRequest,
                "failed response omitted error details".to_string(),
            )
        })?;
        return Err(CtlError::Protocol(err.code, err.message.clone()));
    }

    let data = response.data.as_ref().ok_or_else(|| {
        CtlError::Protocol(
            ProtocolErrorCode::InvalidRequest,
            "ok response omitted data payload".to_string(),
        )
    })?;

    match (command, data) {
        (Command::Ping, ResponseData::Pong { status }) => {
            if json {
                serde_json::to_string(&serde_json::json!({ "ok": true, "status": status }))
                    .map_err(|e| CtlError::Protocol(ProtocolErrorCode::Internal, e.to_string()))
            } else {
                Ok(format!("pong ({status})"))
            }
        }
        (Command::Status, ResponseData::Snapshot { snapshot }) => {
            if json {
                serde_json::to_string(snapshot)
                    .map_err(|e| CtlError::Protocol(ProtocolErrorCode::Internal, e.to_string()))
            } else {
                Ok(format_snapshot_human(snapshot))
            }
        }
        (
            Command::Version,
            ResponseData::Version {
                service,
                service_version,
                protocol_version,
                snapshot_schema_version,
            },
        ) => {
            if json {
                serde_json::to_string(&serde_json::json!({
                    "service": service,
                    "service_version": service_version,
                    "protocol_version": protocol_version,
                    "snapshot_schema_version": snapshot_schema_version,
                }))
                .map_err(|e| CtlError::Protocol(ProtocolErrorCode::Internal, e.to_string()))
            } else {
                Ok(format!(
                    "{service} {service_version} (protocol v{protocol_version}, snapshot schema v{snapshot_schema_version})"
                ))
            }
        }
        (Command::AppsList, ResponseData::Applications { applications }) => {
            if json {
                serde_json::to_string(&serde_json::json!({ "applications": applications }))
                    .map_err(|e| CtlError::Protocol(ProtocolErrorCode::Internal, e.to_string()))
            } else {
                Ok(format_apps_human(applications))
            }
        }
        _ => Err(CtlError::Protocol(
            ProtocolErrorCode::InvalidRequest,
            "response payload type did not match requested command".to_string(),
        )),
    }
}

pub fn format_snapshot_human(snap: &SystemSnapshot) -> String {
    let mut lines = Vec::new();
    lines.push(format!(
        "CyberDeck Telemetry (schema v{}, sampled {} ms unix)",
        snap.schema_version, snap.sampled_at_unix_ms
    ));
    lines.push(format!(
        "  CPU:         {}",
        snap.cpu_percent
            .map(|v| format!("{v:.1}%"))
            .unwrap_or_else(|| "unavailable".to_string())
    ));
    lines.push(format!(
        "  Memory:      {} / {} bytes",
        snap.memory_available_bytes
            .map(|v| v.to_string())
            .unwrap_or_else(|| "unavailable".to_string()),
        snap.memory_total_bytes
            .map(|v| v.to_string())
            .unwrap_or_else(|| "unavailable".to_string())
    ));
    lines.push(format!(
        "  Uptime:      {}",
        snap.uptime_seconds
            .map(|v| format!("{v} s"))
            .unwrap_or_else(|| "unavailable".to_string())
    ));
    lines.push(format!(
        "  Battery:     {}",
        snap.battery_percent
            .map(|v| format!("{v}%"))
            .unwrap_or_else(|| "unavailable".to_string())
    ));
    lines.push(format!(
        "  Temperature: {}",
        snap.temperature_celsius
            .map(|v| format!("{v:.1} C"))
            .unwrap_or_else(|| "unavailable".to_string())
    ));
    if snap.network.is_empty() {
        lines.push("  Network:     none".to_string());
    } else {
        lines.push("  Network:".to_string());
        for iface in &snap.network {
            let state = iface.operstate.as_deref().unwrap_or("unknown");
            let rx = iface
                .rx_bytes
                .map(|v| v.to_string())
                .unwrap_or_else(|| "unavailable".to_string());
            let tx = iface
                .tx_bytes
                .map(|v| v.to_string())
                .unwrap_or_else(|| "unavailable".to_string());
            let reset = if iface.counter_reset {
                " [counter-reset]"
            } else {
                ""
            };
            lines.push(format!(
                "    - {} ({state}): rx={rx} B tx={tx} B{reset}",
                iface.name
            ));
        }
    }
    if !snap.warnings.is_empty() {
        lines.push("  Warnings:".to_string());
        for warning in &snap.warnings {
            lines.push(format!("    - {warning}"));
        }
    }
    lines.join("\n")
}

fn format_apps_human(apps: &[ApplicationEntry]) -> String {
    if apps.is_empty() {
        return "No applications registered.".to_string();
    }
    apps.iter()
        .map(|app| {
            let status = if app.available {
                "available"
            } else {
                "unavailable"
            };
            format!("{} ({}) [{status}]", app.name, app.id)
        })
        .collect::<Vec<_>>()
        .join("\n")
}
