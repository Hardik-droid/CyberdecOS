use std::collections::BTreeMap;
use std::time::Duration;

use crate::error::{ErrorKind, TelemetryError};
use crate::model::{NetworkInterface, SystemSnapshot, SNAPSHOT_SCHEMA_VERSION};
use crate::parsers::{
    compute_cpu_percent, read_battery_percent, read_cpu_sample, read_memory_info,
    read_network_counters, read_temperature_celsius, read_uptime_seconds, CpuSample,
};
use crate::source::{Clock, SystemSource};

#[derive(Debug, Clone, Copy)]
struct PrevNetCounters {
    rx_bytes: Option<u64>,
    tx_bytes: Option<u64>,
}

/// Snapshot paired with the monotonic timestamp when it was collected.
#[derive(Debug, Clone)]
pub struct CachedSnapshot {
    pub snapshot: SystemSnapshot,
    pub sampled_at_mono: Duration,
}

impl CachedSnapshot {
    /// Returns `true` if `now_mono - sampled_at_mono` exceeds `max_age`, or if
    /// the monotonic clock moved backwards relative to `sampled_at_mono`.
    pub fn is_stale(&self, now_mono: Duration, max_age: Duration) -> bool {
        match now_mono.checked_sub(self.sampled_at_mono) {
            Some(age) => age > max_age,
            None => true,
        }
    }
}

/// Stateful telemetry sampler that computes CPU and network deltas across
/// successive calls using an injectable [`SystemSource`] and [`Clock`].
#[derive(Debug)]
pub struct TelemetrySampler<C: Clock> {
    source: SystemSource,
    clock: C,
    prev_cpu: Option<CpuSample>,
    prev_net: BTreeMap<String, PrevNetCounters>,
    prev_net_mono: Option<Duration>,
}

impl<C: Clock> TelemetrySampler<C> {
    pub fn new(source: SystemSource, clock: C) -> Self {
        Self {
            source,
            clock,
            prev_cpu: None,
            prev_net: BTreeMap::new(),
            prev_net_mono: None,
        }
    }

    pub fn clock(&self) -> &C {
        &self.clock
    }

    /// Collects a real snapshot from `source`.
    ///
    /// On non-Linux hosts using [`SystemSource::live`], fails closed with
    /// [`ErrorKind::Unsupported`]. Individual missing hardware metrics
    /// (for example battery in a VM) produce `None` without failing the sample.
    pub fn sample(&mut self) -> Result<CachedSnapshot, TelemetryError> {
        let sampled_at_unix_ms = self.clock.unix_time_ms();
        let now_mono = self.clock.monotonic_elapsed();
        let mut warnings = Vec::new();

        // Fail fast if live sampling is attempted on an unsupported host OS.
        let _ = self.source.resolve("proc/stat")?;

        // CPU (two-sample delta)
        let cpu_percent = match read_cpu_sample(&self.source) {
            Ok(curr) => {
                let pct = match self.prev_cpu {
                    None => {
                        warnings.push("cpu: awaiting second sample for delta".to_string());
                        None
                    }
                    Some(prev) => match compute_cpu_percent(prev, curr) {
                        Ok(value) => Some(value),
                        Err(err) => {
                            warnings.push(format!("cpu: {err}"));
                            None
                        }
                    },
                };
                self.prev_cpu = Some(curr);
                pct
            }
            Err(err) => {
                self.prev_cpu = None;
                warnings.push(format!("cpu: {err}"));
                None
            }
        };

        // Memory
        let (memory_total_bytes, memory_available_bytes) = match read_memory_info(&self.source) {
            Ok(info) => {
                if info.available_bytes.is_none() {
                    warnings.push("memory: MemAvailable absent in /proc/meminfo".to_string());
                }
                (Some(info.total_bytes), info.available_bytes)
            }
            Err(err) => {
                warnings.push(format!("memory: {err}"));
                (None, None)
            }
        };

        // Uptime
        let uptime_seconds = match read_uptime_seconds(&self.source) {
            Ok(secs) => Some(secs),
            Err(err) => {
                warnings.push(format!("uptime: {err}"));
                None
            }
        };

        // Battery (absent in VMs is normal)
        let battery_percent = match read_battery_percent(&self.source) {
            Ok((val, mut w)) => {
                warnings.append(&mut w);
                val
            }
            Err(err) => {
                if err.kind != ErrorKind::Absent {
                    warnings.push(format!("battery: {err}"));
                }
                None
            }
        };

        // Thermal
        let temperature_celsius = match read_temperature_celsius(&self.source) {
            Ok((val, mut w)) => {
                warnings.append(&mut w);
                val
            }
            Err(err) => {
                if err.kind != ErrorKind::Absent {
                    warnings.push(format!("thermal: {err}"));
                }
                None
            }
        };

        // Network interfaces and monotonic deltas
        let network = self.sample_network(now_mono, &mut warnings);

        let snapshot = SystemSnapshot {
            schema_version: SNAPSHOT_SCHEMA_VERSION,
            sampled_at_unix_ms,
            cpu_percent,
            memory_total_bytes,
            memory_available_bytes,
            uptime_seconds,
            battery_percent,
            temperature_celsius,
            network,
            warnings,
        };

        Ok(CachedSnapshot {
            snapshot,
            sampled_at_mono: now_mono,
        })
    }

    fn sample_network(
        &mut self,
        now_mono: Duration,
        warnings: &mut Vec<String>,
    ) -> Vec<NetworkInterface> {
        let elapsed_secs = match self.prev_net_mono {
            Some(prev_mono) => match now_mono.checked_sub(prev_mono) {
                Some(delta) if !delta.is_zero() => Some(delta.as_secs_f64()),
                Some(_) => {
                    warnings.push("net: monotonic interval is zero; skipping rates".to_string());
                    None
                }
                None => {
                    warnings.push(
                        "net: monotonic clock moved backwards; resetting baseline".to_string(),
                    );
                    None
                }
            },
            None => None,
        };

        let raw_ifaces = match read_network_counters(&self.source) {
            Ok((map, mut w)) => {
                warnings.append(&mut w);
                map
            }
            Err(err) => {
                warnings.push(format!("net: {err}"));
                self.prev_net.clear();
                self.prev_net_mono = None;
                return Vec::new();
            }
        };

        let mut next_prev = BTreeMap::new();
        let mut results = Vec::with_capacity(raw_ifaces.len());

        for (name, iface) in raw_ifaces {
            let mut rx_rate = None;
            let mut tx_rate = None;
            let mut counter_reset = false;

            if let Some(prev) = self.prev_net.get(&name) {
                let rx_delta = checked_counter_delta(prev.rx_bytes, iface.rx_bytes);
                let tx_delta = checked_counter_delta(prev.tx_bytes, iface.tx_bytes);

                if matches!(rx_delta, CounterDelta::Reset)
                    || matches!(tx_delta, CounterDelta::Reset)
                {
                    counter_reset = true;
                    warnings.push(format!("net/{name}: counter reset detected"));
                } else if let Some(secs) = elapsed_secs {
                    if let CounterDelta::Value(d) = rx_delta {
                        let rate = d as f64 / secs;
                        if rate.is_finite() {
                            rx_rate = Some(rate);
                        }
                    }
                    if let CounterDelta::Value(d) = tx_delta {
                        let rate = d as f64 / secs;
                        if rate.is_finite() {
                            tx_rate = Some(rate);
                        }
                    }
                }
            }

            next_prev.insert(
                name.clone(),
                PrevNetCounters {
                    rx_bytes: iface.rx_bytes,
                    tx_bytes: iface.tx_bytes,
                },
            );

            results.push(NetworkInterface {
                name,
                operstate: iface.operstate,
                rx_bytes: iface.rx_bytes,
                tx_bytes: iface.tx_bytes,
                rx_bytes_per_sec: rx_rate,
                tx_bytes_per_sec: tx_rate,
                counter_reset,
            });
        }

        self.prev_net = next_prev;
        self.prev_net_mono = Some(now_mono);
        results
    }
}

enum CounterDelta {
    Value(u64),
    Reset,
    Unavailable,
}

fn checked_counter_delta(prev: Option<u64>, curr: Option<u64>) -> CounterDelta {
    match (prev, curr) {
        (Some(p), Some(c)) => match c.checked_sub(p) {
            Some(delta) => CounterDelta::Value(delta),
            None => CounterDelta::Reset,
        },
        _ => CounterDelta::Unavailable,
    }
}
