use serde::{Deserialize, Serialize};

/// Schema version for [`SystemSnapshot`].
pub const SNAPSHOT_SCHEMA_VERSION: u16 = 1;

/// Point-in-time system telemetry snapshot.
///
/// Missing hardware or unavailable readings are explicitly represented as `None`
/// (JSON `null`) and never replaced with fabricated defaults.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SystemSnapshot {
    pub schema_version: u16,
    pub sampled_at_unix_ms: u64,
    pub cpu_percent: Option<f32>,
    pub memory_total_bytes: Option<u64>,
    pub memory_available_bytes: Option<u64>,
    pub uptime_seconds: Option<u64>,
    pub battery_percent: Option<u8>,
    pub temperature_celsius: Option<f32>,
    pub network: Vec<NetworkInterface>,
    pub warnings: Vec<String>,
}

/// Network interface counters and monotonic rate deltas.
///
/// MAC addresses (`address` in sysfs) are intentionally never read or stored.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NetworkInterface {
    pub name: String,
    pub operstate: Option<String>,
    pub rx_bytes: Option<u64>,
    pub tx_bytes: Option<u64>,
    pub rx_bytes_per_sec: Option<f64>,
    pub tx_bytes_per_sec: Option<f64>,
    pub counter_reset: bool,
}
