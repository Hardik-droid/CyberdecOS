use std::sync::Mutex;
use std::time::Duration;

use cyberdeck_core::{CachedSnapshot, Clock, SystemSnapshot, TelemetryError, TelemetrySampler};
use cyberdeck_protocol::ProtocolErrorCode;

/// Thread-safe cache populated by a single background sampler loop.
///
/// Clients read from this cache instead of triggering per-widget `/proc` or
/// `/sys` polling.
#[derive(Debug)]
pub struct SharedSnapshotCache {
    inner: Mutex<Option<CachedSnapshot>>,
    max_age: Duration,
}

impl SharedSnapshotCache {
    pub fn new(max_age: Duration) -> Self {
        Self {
            inner: Mutex::new(None),
            max_age,
        }
    }

    pub fn max_age(&self) -> Duration {
        self.max_age
    }

    /// Collects one fresh snapshot from `sampler` and stores it if successful.
    pub fn refresh<C: Clock>(
        &self,
        sampler: &mut TelemetrySampler<C>,
    ) -> Result<(), TelemetryError> {
        let cached = sampler.sample()?;
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| TelemetryError::io("cache", "snapshot cache mutex poisoned"))?;
        *guard = Some(cached);
        Ok(())
    }

    /// Stores a pre-collected snapshot (useful for deterministic unit tests).
    pub fn store(&self, cached: CachedSnapshot) -> Result<(), TelemetryError> {
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| TelemetryError::io("cache", "snapshot cache mutex poisoned"))?;
        *guard = Some(cached);
        Ok(())
    }

    /// Returns a cloned snapshot if present and not stale relative to `now_mono`.
    pub fn get(&self, now_mono: Duration) -> Result<SystemSnapshot, (ProtocolErrorCode, String)> {
        let guard = self.inner.lock().map_err(|_| {
            (
                ProtocolErrorCode::Internal,
                "snapshot cache mutex poisoned".to_string(),
            )
        })?;
        let Some(entry) = guard.as_ref() else {
            return Err((
                ProtocolErrorCode::SnapshotUnavailable,
                "no telemetry snapshot has been sampled yet".to_string(),
            ));
        };
        if entry.is_stale(now_mono, self.max_age) {
            return Err((
                ProtocolErrorCode::SnapshotStale,
                format!(
                    "cached telemetry snapshot exceeded maximum age of {}ms",
                    self.max_age.as_millis()
                ),
            ));
        }
        Ok(entry.snapshot.clone())
    }
}
