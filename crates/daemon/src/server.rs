use std::fmt;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;

use cyberdeck_core::{Clock, TelemetrySampler};

use crate::config::DaemonConfig;

/// Errors raised while configuring or running `cyberdeckd`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonError {
    InvalidConfig(String),
    UnsupportedPlatform(String),
    Io(String),
}

impl fmt::Display for DaemonError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig(msg) => write!(f, "invalid daemon configuration: {msg}"),
            Self::UnsupportedPlatform(msg) => write!(f, "unsupported platform: {msg}"),
            Self::Io(msg) => write!(f, "daemon I/O error: {msg}"),
        }
    }
}

impl std::error::Error for DaemonError {}

/// Runs the local Unix socket telemetry daemon until `shutdown` becomes `true`.
#[cfg(target_os = "linux")]
pub fn run_server<C: Clock + 'static>(
    config: DaemonConfig,
    mut sampler: TelemetrySampler<C>,
    shutdown: Arc<AtomicBool>,
) -> Result<(), DaemonError> {
    use std::fs;
    use std::io::{BufReader, Write};
    use std::os::unix::fs::{FileTypeExt, PermissionsExt};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::thread;
    use std::time::{Duration, Instant};

    use cyberdeck_protocol::{read_bounded_line, ProtocolErrorCode, MAX_MESSAGE_BYTES};

    use crate::cache::SharedSnapshotCache;
    use crate::handler::{encode_error_response, handle_request_line};

    config.validate().map_err(DaemonError::InvalidConfig)?;

    let parent = config.socket_path.parent().ok_or_else(|| {
        DaemonError::InvalidConfig("socket path must have a parent directory".to_string())
    })?;
    if !parent.as_os_str().is_empty() && !parent.exists() {
        return Err(DaemonError::Io(format!(
            "runtime directory '{}' does not exist (expected systemd RuntimeDirectory=cyberdeck)",
            parent.display()
        )));
    }

    // Refuse to unlink anything that is not an existing Unix socket.
    match fs::symlink_metadata(&config.socket_path) {
        Ok(meta) => {
            if !meta.file_type().is_socket() {
                return Err(DaemonError::Io(format!(
                    "refusing to replace non-socket path '{}'",
                    config.socket_path.display()
                )));
            }
            // Only a refused connection demonstrates that the socket is stale.
            // A second instance must never disconnect an active daemon.
            match UnixStream::connect(&config.socket_path) {
                Err(err) if err.kind() == std::io::ErrorKind::ConnectionRefused => {}
                _ => {
                    return Err(DaemonError::Io(format!(
                        "refusing to replace active or inaccessible socket '{}'",
                        config.socket_path.display()
                    )));
                }
            }
            fs::remove_file(&config.socket_path).map_err(|err| {
                DaemonError::Io(format!(
                    "failed to remove stale socket '{}': {err}",
                    config.socket_path.display()
                ))
            })?;
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => {
            return Err(DaemonError::Io(format!(
                "failed to inspect socket path '{}': {err}",
                config.socket_path.display()
            )));
        }
    }

    let listener = UnixListener::bind(&config.socket_path).map_err(|err| {
        DaemonError::Io(format!(
            "failed to bind Unix socket '{}': {err}",
            config.socket_path.display()
        ))
    })?;

    fs::set_permissions(
        &config.socket_path,
        fs::Permissions::from_mode(config.socket_mode),
    )
    .map_err(|err| {
        let _ = fs::remove_file(&config.socket_path);
        DaemonError::Io(format!(
            "failed to set socket permissions on '{}': {err}",
            config.socket_path.display()
        ))
    })?;

    listener
        .set_nonblocking(true)
        .map_err(|err| DaemonError::Io(format!("failed to set socket nonblocking: {err}")))?;

    // Align cache reads with the sampler's earlier clock origin. Otherwise
    // startup work can make a fresh sample appear to come from the future.
    let mono_origin = Instant::now()
        .checked_sub(sampler.clock().monotonic_elapsed())
        .ok_or_else(|| DaemonError::Io("invalid sampler clock origin".to_string()))?;
    let cache = Arc::new(SharedSnapshotCache::new(config.max_sample_age));
    // Initial sample before accepting connections (failures leave cache empty -> SnapshotUnavailable).
    if let Err(err) = cache.refresh(&mut sampler) {
        eprintln!("cyberdeckd: initial sample failed: {err}");
    }

    let sampler_cache = Arc::clone(&cache);
    let sampler_shutdown = Arc::clone(&shutdown);
    let sample_interval = config.sample_interval;
    let sampler_handle = thread::Builder::new()
        .name("cyberdeckd-sampler".to_string())
        .spawn(move || {
            let sleep_step = Duration::from_millis(50);
            while !sampler_shutdown.load(Ordering::Relaxed) {
                let mut slept = Duration::ZERO;
                while slept < sample_interval && !sampler_shutdown.load(Ordering::Relaxed) {
                    let chunk = (sample_interval - slept).min(sleep_step);
                    thread::sleep(chunk);
                    slept += chunk;
                }
                if sampler_shutdown.load(Ordering::Relaxed) {
                    break;
                }
                if let Err(err) = sampler_cache.refresh(&mut sampler) {
                    eprintln!("cyberdeckd: telemetry sample failed: {err}");
                }
            }
        })
        .map_err(|err| DaemonError::Io(format!("failed to spawn sampler thread: {err}")))?;

    let active_clients = Arc::new(AtomicUsize::new(0));
    let max_clients = config.max_clients;
    let io_timeout = config.io_timeout;
    let max_requests = config.max_requests_per_connection;

    struct ActiveClientGuard(Arc<AtomicUsize>);
    impl Drop for ActiveClientGuard {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::AcqRel);
        }
    }

    fn try_acquire_slot(counter: &Arc<AtomicUsize>, limit: usize) -> Option<ActiveClientGuard> {
        let mut current = counter.load(Ordering::Acquire);
        loop {
            if current >= limit {
                return None;
            }
            match counter.compare_exchange_weak(
                current,
                current + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return Some(ActiveClientGuard(Arc::clone(counter))),
                Err(actual) => current = actual,
            }
        }
    }

    fn handle_client(
        mut stream: UnixStream,
        cache: Arc<SharedSnapshotCache>,
        mono_origin: Instant,
        io_timeout: Duration,
        max_requests: usize,
        shutdown: Arc<AtomicBool>,
    ) {
        if stream.set_read_timeout(Some(io_timeout)).is_err()
            || stream.set_write_timeout(Some(io_timeout)).is_err()
        {
            return;
        }
        let Ok(read_stream) = stream.try_clone() else {
            return;
        };
        let mut reader = BufReader::with_capacity(8192, read_stream);

        for _ in 0..max_requests {
            if shutdown.load(Ordering::Relaxed) {
                break;
            }
            match read_bounded_line(&mut reader, MAX_MESSAGE_BYTES) {
                Ok(Some(line)) => {
                    let resp = handle_request_line(&line, &cache, mono_origin.elapsed());
                    if stream.write_all(&resp).is_err() || stream.flush().is_err() {
                        break;
                    }
                }
                Ok(None) => break,
                Err(err) => {
                    let resp = encode_error_response(err.code, err.message);
                    let _ = stream.write_all(&resp);
                    let _ = stream.flush();
                    break;
                }
            }
        }
    }

    while !shutdown.load(Ordering::Relaxed) {
        match listener.accept() {
            Ok((mut stream, _addr)) => {
                let Some(guard) = try_acquire_slot(&active_clients, max_clients) else {
                    let _ = stream.set_write_timeout(Some(Duration::from_millis(250)));
                    let busy = encode_error_response(
                        ProtocolErrorCode::Busy,
                        "daemon client concurrency limit reached",
                    );
                    let _ = stream.write_all(&busy);
                    let _ = stream.flush();
                    continue;
                };
                let client_cache = Arc::clone(&cache);
                let client_shutdown = Arc::clone(&shutdown);
                if thread::Builder::new()
                    .name("cyberdeckd-client".to_string())
                    .spawn(move || {
                        let _guard = guard;
                        handle_client(
                            stream,
                            client_cache,
                            mono_origin,
                            io_timeout,
                            max_requests,
                            client_shutdown,
                        );
                    })
                    .is_err()
                {
                    // Guard is dropped when closure fails to spawn, releasing slot.
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(25));
            }
            Err(err) => {
                eprintln!("cyberdeckd: accept failed: {err}");
                thread::sleep(Duration::from_millis(50));
            }
        }
    }

    let _ = sampler_handle.join();
    if let Ok(meta) = fs::symlink_metadata(&config.socket_path) {
        if meta.file_type().is_socket() {
            let _ = fs::remove_file(&config.socket_path);
        }
    }
    Ok(())
}

/// Non-Linux compile guard: fails closed with an explicit unsupported error.
#[cfg(not(target_os = "linux"))]
pub fn run_server<C: Clock + 'static>(
    config: DaemonConfig,
    _sampler: TelemetrySampler<C>,
    _shutdown: Arc<AtomicBool>,
) -> Result<(), DaemonError> {
    config.validate().map_err(DaemonError::InvalidConfig)?;
    Err(DaemonError::UnsupportedPlatform(
        "cyberdeckd Unix socket listener is supported on Linux only".to_string(),
    ))
}
