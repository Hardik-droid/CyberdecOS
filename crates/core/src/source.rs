use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::error::TelemetryError;

/// Maximum bytes read from `/proc/*` files (256 KiB).
pub const MAX_PROC_FILE_BYTES: u64 = 256 * 1024;
/// Maximum bytes read from single-value `/sys/*` files (4 KiB).
pub const MAX_SYS_FILE_BYTES: u64 = 4 * 1024;

/// Clock abstraction supplying wall-clock UNIX timestamps and monotonic time
/// for deterministic unit testing of delta and staleness calculations.
pub trait Clock: Send + Sync {
    /// Current wall-clock timestamp in milliseconds since the UNIX epoch.
    fn unix_time_ms(&self) -> u64;

    /// Monotonically non-decreasing elapsed duration since clock creation.
    fn monotonic_elapsed(&self) -> Duration;
}

/// Production clock backed by [`SystemTime`] and [`Instant`].
#[derive(Debug)]
pub struct RealClock {
    origin: Instant,
}

impl RealClock {
    pub fn new() -> Self {
        Self {
            origin: Instant::now(),
        }
    }
}

impl Default for RealClock {
    fn default() -> Self {
        Self::new()
    }
}

impl Clock for RealClock {
    fn unix_time_ms(&self) -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or(0)
    }

    fn monotonic_elapsed(&self) -> Duration {
        self.origin.elapsed()
    }
}

/// Injectable filesystem root for `/proc` and `/sys` reads.
#[derive(Debug, Clone)]
pub struct SystemSource {
    root: PathBuf,
    host_linux_only: bool,
}

impl SystemSource {
    /// Production Linux source rooted at `/`.
    ///
    /// On non-Linux platforms, reads fail closed with [`crate::ErrorKind::Unsupported`]
    /// instead of pretending host files are Linux `/proc` or `/sys`.
    pub fn live() -> Self {
        Self {
            root: PathBuf::from("/"),
            host_linux_only: true,
        }
    }

    /// Test/fixture source rooted at an explicit directory.
    ///
    /// Works on all platforms (including Windows) so fixture-based unit tests
    /// run without mocking Linux as Windows.
    pub fn with_root(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            host_linux_only: false,
        }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn resolve(&self, relative: &str) -> Result<PathBuf, TelemetryError> {
        if self.host_linux_only && !cfg!(target_os = "linux") {
            return Err(TelemetryError::unsupported(
                relative,
                "live /proc and /sys sampling is only supported on Linux",
            ));
        }
        let trimmed = relative.trim_start_matches('/');
        if trimmed.contains("..") {
            return Err(TelemetryError::malformed(
                relative,
                "path traversal is not allowed in telemetry source paths",
            ));
        }
        Ok(self.root.join(trimmed))
    }

    /// Reads a UTF-8 file with a strict byte cap to protect constrained targets.
    pub fn read_bounded_utf8(
        &self,
        relative: &str,
        max_bytes: u64,
    ) -> Result<String, TelemetryError> {
        let path = self.resolve(relative)?;
        read_path_bounded_utf8(&path, relative, max_bytes)
    }

    /// Lists direct child entry names in sorted order.
    pub fn list_dir_names(&self, relative: &str) -> Result<Vec<String>, TelemetryError> {
        let path = self.resolve(relative)?;
        let entries = fs::read_dir(&path).map_err(|err| map_io_error(relative, err))?;
        let mut names = Vec::new();
        for entry in entries {
            let entry = entry.map_err(|err| map_io_error(relative, err))?;
            let name = entry.file_name().into_string().map_err(|_| {
                TelemetryError::unreadable(relative, "directory entry name is not valid UTF-8")
            })?;
            names.push(name);
        }
        names.sort();
        Ok(names)
    }
}

fn read_path_bounded_utf8(
    path: &Path,
    metric: &str,
    max_bytes: u64,
) -> Result<String, TelemetryError> {
    let file = File::open(path).map_err(|err| map_io_error(metric, err))?;
    let limit = max_bytes.saturating_add(1);
    let mut buf = Vec::new();
    file.take(limit)
        .read_to_end(&mut buf)
        .map_err(|err| map_io_error(metric, err))?;
    if buf.len() as u64 > max_bytes {
        return Err(TelemetryError::unreadable(
            metric,
            format!("file exceeds maximum allowed size of {max_bytes} bytes"),
        ));
    }
    String::from_utf8(buf)
        .map_err(|_| TelemetryError::unreadable(metric, "file contents are not valid UTF-8"))
}

fn map_io_error(metric: &str, err: io::Error) -> TelemetryError {
    match err.kind() {
        io::ErrorKind::NotFound => TelemetryError::absent(metric, err.to_string()),
        io::ErrorKind::PermissionDenied => TelemetryError::unreadable(metric, err.to_string()),
        _ => TelemetryError::io(metric, err.to_string()),
    }
}
