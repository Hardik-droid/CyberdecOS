use std::env;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use std::time::Duration;

use cyberdeck_core::{RealClock, SystemSource, TelemetrySampler};
use cyberdeck_daemon::{run_server, DaemonConfig, SERVICE_NAME, SERVICE_VERSION};
use cyberdeck_protocol::PROTOCOL_VERSION;

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let config = match parse_args(&args) {
        Ok(Some(cfg)) => cfg,
        Ok(None) => return ExitCode::SUCCESS,
        Err(msg) => {
            eprintln!("error: {msg}");
            eprintln!("{}", usage());
            return ExitCode::from(2);
        }
    };

    let sampler = TelemetrySampler::new(SystemSource::live(), RealClock::new());
    let shutdown = Arc::new(AtomicBool::new(false));
    if let Err(err) = run_server(config, sampler, shutdown) {
        eprintln!("{SERVICE_NAME}: {err}");
        return ExitCode::from(2);
    }
    ExitCode::SUCCESS
}

fn parse_args(args: &[String]) -> Result<Option<DaemonConfig>, String> {
    let mut cfg = DaemonConfig::default();
    let mut idx = 0;

    while idx < args.len() {
        match args[idx].as_str() {
            "--help" | "-h" => {
                println!("{}", usage());
                return Ok(None);
            }
            "--version" => {
                println!("{SERVICE_NAME} {SERVICE_VERSION} (protocol v{PROTOCOL_VERSION})");
                return Ok(None);
            }
            "--socket" => {
                let value = next_value(args, &mut idx, "--socket")?;
                cfg.socket_path = PathBuf::from(value);
            }
            "--sample-interval-ms" => {
                let ms = parse_u64(
                    next_value(args, &mut idx, "--sample-interval-ms")?,
                    "--sample-interval-ms",
                )?;
                cfg.sample_interval = Duration::from_millis(ms);
            }
            "--max-sample-age-ms" => {
                let ms = parse_u64(
                    next_value(args, &mut idx, "--max-sample-age-ms")?,
                    "--max-sample-age-ms",
                )?;
                cfg.max_sample_age = Duration::from_millis(ms);
            }
            "--timeout-ms" => {
                let ms = parse_u64(next_value(args, &mut idx, "--timeout-ms")?, "--timeout-ms")?;
                cfg.io_timeout = Duration::from_millis(ms);
            }
            "--max-clients" => {
                let n = parse_u64(
                    next_value(args, &mut idx, "--max-clients")?,
                    "--max-clients",
                )?;
                cfg.max_clients = usize::try_from(n)
                    .map_err(|_| "--max-clients value out of range".to_string())?;
            }
            other => return Err(format!("unknown argument '{other}'")),
        }
        idx += 1;
    }

    cfg.validate()?;
    Ok(Some(cfg))
}

fn next_value<'a>(args: &'a [String], idx: &mut usize, flag: &str) -> Result<&'a str, String> {
    *idx += 1;
    args.get(*idx)
        .map(String::as_str)
        .ok_or_else(|| format!("missing value for {flag}"))
}

fn parse_u64(raw: &str, flag: &str) -> Result<u64, String> {
    raw.parse::<u64>()
        .map_err(|_| format!("invalid integer value '{raw}' for {flag}"))
}

fn usage() -> &'static str {
    "Usage: cyberdeckd [OPTIONS]

Options:
  --socket <path>               Unix socket path (default: /run/cyberdeck/control.sock)
  --sample-interval-ms <ms>     Telemetry sampling interval (default: 2000, min: 200)
  --max-sample-age-ms <ms>      Maximum snapshot age before stale (default: 10000)
  --timeout-ms <ms>             Per-client socket read/write timeout (default: 3000)
  --max-clients <n>             Maximum concurrent client connections (default: 8, max: 64)
  --version                     Print daemon and protocol version
  --help, -h                    Show this help text"
}
