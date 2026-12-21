use std::path::PathBuf;
use std::time::Duration;

use cyberdeck_protocol::DEFAULT_SOCKET_PATH;

/// Runtime configuration for `cyberdeckd`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonConfig {
    pub socket_path: PathBuf,
    pub sample_interval: Duration,
    pub max_sample_age: Duration,
    pub io_timeout: Duration,
    pub max_clients: usize,
    pub max_requests_per_connection: usize,
    pub socket_mode: u32,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        Self {
            socket_path: PathBuf::from(DEFAULT_SOCKET_PATH),
            sample_interval: Duration::from_secs(2),
            max_sample_age: Duration::from_secs(10),
            io_timeout: Duration::from_secs(3),
            max_clients: 8,
            max_requests_per_connection: 32,
            socket_mode: 0o660,
        }
    }
}

impl DaemonConfig {
    /// Validates operational bounds to protect constrained 2 GB RAM targets.
    pub fn validate(&self) -> Result<(), String> {
        if self.socket_path.as_os_str().is_empty() {
            return Err("socket path must not be empty".to_string());
        }
        if self.sample_interval < Duration::from_millis(200) {
            return Err("sample_interval must be at least 200ms".to_string());
        }
        if self.max_sample_age < self.sample_interval {
            return Err("max_sample_age must be >= sample_interval".to_string());
        }
        if self.io_timeout < Duration::from_millis(100) {
            return Err("io_timeout must be at least 100ms".to_string());
        }
        if self.max_clients == 0 || self.max_clients > 64 {
            return Err("max_clients must be within 1..=64".to_string());
        }
        if self.max_requests_per_connection == 0 || self.max_requests_per_connection > 1024 {
            return Err("max_requests_per_connection must be within 1..=1024".to_string());
        }
        // Never allow world-writable or world-readable socket permissions.
        if (self.socket_mode & 0o007) != 0 {
            return Err("socket_mode must not grant world (other) permissions".to_string());
        }
        Ok(())
    }
}
