use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cyberdeck_core::parsers::{
    compute_cpu_percent, parse_proc_meminfo, parse_proc_stat, parse_proc_uptime,
    read_battery_percent, read_temperature_celsius,
};
use cyberdeck_core::{Clock, ErrorKind, SystemSource, TelemetrySampler, SNAPSHOT_SCHEMA_VERSION};

#[derive(Debug, Clone)]
struct FakeClock {
    state: Arc<Mutex<(u64, Duration)>>,
}

impl FakeClock {
    fn new(unix_ms: u64, mono: Duration) -> Self {
        Self {
            state: Arc::new(Mutex::new((unix_ms, mono))),
        }
    }

    fn advance(&self, unix_ms_delta: u64, mono_delta: Duration) {
        let mut guard = self.state.lock().expect("clock lock");
        guard.0 += unix_ms_delta;
        guard.1 += mono_delta;
    }

    fn rewind_mono(&self, new_mono: Duration) {
        let mut guard = self.state.lock().expect("clock lock");
        guard.1 = new_mono;
    }
}

impl Clock for FakeClock {
    fn unix_time_ms(&self) -> u64 {
        self.state.lock().expect("clock lock").0
    }

    fn monotonic_elapsed(&self) -> Duration {
        self.state.lock().expect("clock lock").1
    }
}

static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempFixture {
    root: PathBuf,
}

impl TempFixture {
    fn new(label: &str) -> Self {
        let id = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!(
            "cyberdeck-core-test-{label}-{}-{id}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).expect("create temp root");
        Self { root }
    }

    fn write(&self, rel: &str, contents: &str) {
        let path = self.root.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).expect("create parent");
        }
        fs::write(path, contents).expect("write fixture file");
    }

    fn path(&self) -> &Path {
        &self.root
    }
}

impl Drop for TempFixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn fixture_root(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("tests")
        .join("fixtures")
        .join("telemetry")
        .join(name)
}

#[test]
fn cpu_delta_excludes_guest_double_counting() {
    let root = fixture_root("normal");
    let s1 = parse_proc_stat(&fs::read_to_string(root.join("proc/stat")).unwrap()).unwrap();
    let s2 = parse_proc_stat(&fs::read_to_string(root.join("proc/stat_sample2")).unwrap()).unwrap();

    // Sample 1: idle=4000+200=4200, non_idle=1000+100+300+50+50+0=1500, total=5700
    // Sample 2: idle=4150+220=4370, non_idle=1150+120+350+60+50+0=1730, total=6100
    // Delta: idle=170, non_idle=230, total=400 -> 230/400 = 57.5%
    // (If guest +100 and guest_nice +20 had been double counted, pct would be 350/520 = 67.3%.)
    assert_eq!(s1.total, 5700);
    assert_eq!(s2.total, 6100);
    let pct = compute_cpu_percent(s1, s2).unwrap();
    assert!((pct - 57.5).abs() < 0.001, "expected 57.5%, got {pct}");
}

#[test]
fn cpu_edge_cases_zero_delta_decrease_overflow_malformed() {
    let base = parse_proc_stat("cpu  100 0 50 300 50 0 0 0 0 0\n").unwrap();

    // Zero delta
    let err = compute_cpu_percent(base, base).unwrap_err();
    assert_eq!(err.kind, ErrorKind::InvalidState);

    // Decreasing counter (reset)
    let decreased = parse_proc_stat("cpu  90 0 50 300 50 0 0 0 0 0\n").unwrap();
    let err = compute_cpu_percent(base, decreased).unwrap_err();
    assert_eq!(err.kind, ErrorKind::InvalidState);

    // Overflow
    let overflow = parse_proc_stat(&format!("cpu  {} 1 0 0 0 0 0 0\n", u64::MAX)).unwrap_err();
    assert_eq!(overflow.kind, ErrorKind::Malformed);

    // Missing aggregate row (only cpu0)
    assert_eq!(
        parse_proc_stat("cpu0 1 2 3 4\n").unwrap_err().kind,
        ErrorKind::Malformed
    );

    // Too few columns
    assert_eq!(
        parse_proc_stat("cpu 1 2 3\n").unwrap_err().kind,
        ErrorKind::Malformed
    );

    // Malformed trailing guest token
    assert_eq!(
        parse_proc_stat("cpu 10 0 5 20 0 0 0 0 bad 0\n")
            .unwrap_err()
            .kind,
        ErrorKind::Malformed
    );

    // Duplicate aggregate cpu row
    assert_eq!(
        parse_proc_stat("cpu 1 2 3 4\ncpu 5 6 7 8\n")
            .unwrap_err()
            .kind,
        ErrorKind::Malformed
    );
}

#[test]
fn meminfo_units_absent_available_and_overflow() {
    let root = fixture_root("normal");
    let info = parse_proc_meminfo(&fs::read_to_string(root.join("proc/meminfo")).unwrap()).unwrap();
    assert_eq!(info.total_bytes, 2_048_000 * 1024);
    assert_eq!(info.available_bytes, Some(1_024_000 * 1024));

    // Absent MemAvailable stays explicitly None (never substituted with MemFree+Buffers+Cached)
    let vm_root = fixture_root("vm_no_battery");
    let vm_info =
        parse_proc_meminfo(&fs::read_to_string(vm_root.join("proc/meminfo")).unwrap()).unwrap();
    assert_eq!(vm_info.total_bytes, 2_097_152 * 1024);
    assert_eq!(vm_info.available_bytes, None);

    // Wrong unit
    assert_eq!(
        parse_proc_meminfo("MemTotal: 1024 MB\n").unwrap_err().kind,
        ErrorKind::Malformed
    );

    // Overflow during kB -> bytes multiplication
    let huge = (u64::MAX / 1024) + 1;
    assert_eq!(
        parse_proc_meminfo(&format!("MemTotal: {huge} kB\n"))
            .unwrap_err()
            .kind,
        ErrorKind::Malformed
    );

    // MemAvailable exceeding MemTotal
    assert_eq!(
        parse_proc_meminfo("MemTotal: 100 kB\nMemAvailable: 200 kB\n")
            .unwrap_err()
            .kind,
        ErrorKind::Malformed
    );

    // Duplicate MemTotal
    assert_eq!(
        parse_proc_meminfo("MemTotal: 100 kB\nMemTotal: 100 kB\n")
            .unwrap_err()
            .kind,
        ErrorKind::Malformed
    );
}

#[test]
fn uptime_checks_nonnegative_and_format() {
    assert_eq!(parse_proc_uptime("12345.67 23456.78\n").unwrap(), 12345);
    assert_eq!(parse_proc_uptime("0.00 0.00\n").unwrap(), 0);
    assert_eq!(
        parse_proc_uptime("-5.00 10.00\n").unwrap_err().kind,
        ErrorKind::Malformed
    );
    assert_eq!(
        parse_proc_uptime("NaN 10.00\n").unwrap_err().kind,
        ErrorKind::Malformed
    );
    assert_eq!(
        parse_proc_uptime("inf 10.00\n").unwrap_err().kind,
        ErrorKind::Malformed
    );
    assert_eq!(
        parse_proc_uptime("42.00\n").unwrap_err().kind,
        ErrorKind::Malformed
    );
    assert_eq!(
        parse_proc_uptime("99999999999999999999999999.0 1.0\n")
            .unwrap_err()
            .kind,
        ErrorKind::Malformed
    );
}

#[test]
fn battery_missing_and_malformed_cases() {
    let vm_src = SystemSource::with_root(fixture_root("vm_no_battery"));
    let (bat, warnings) = read_battery_percent(&vm_src).unwrap();
    assert_eq!(bat, None);
    assert!(warnings.is_empty());

    let normal_src = SystemSource::with_root(fixture_root("normal"));
    let (bat, warnings) = read_battery_percent(&normal_src).unwrap();
    assert_eq!(bat, Some(78));
    assert!(warnings.is_empty());

    let tmp = TempFixture::new("battery");
    // Peripheral Device-scoped battery ignored
    tmp.write("sys/class/power_supply/hidpp_battery/type", "Battery\n");
    tmp.write("sys/class/power_supply/hidpp_battery/scope", "Device\n");
    tmp.write("sys/class/power_supply/hidpp_battery/capacity", "12\n");
    // Invalid capacity > 100 produces warning and None
    tmp.write("sys/class/power_supply/BAT1/type", "Battery\n");
    tmp.write("sys/class/power_supply/BAT1/capacity", "150\n");

    let (bat, warnings) = read_battery_percent(&SystemSource::with_root(tmp.path())).unwrap();
    assert_eq!(bat, None);
    assert_eq!(warnings.len(), 1);
    assert!(warnings[0].contains("malformed"));
}

#[test]
fn thermal_prefers_cpu_zone_skips_unrelated_and_checks_range() {
    let normal_src = SystemSource::with_root(fixture_root("normal"));
    let (temp, warnings) = read_temperature_celsius(&normal_src).unwrap();
    // thermal_zone0 is iwlwifi_1 (61.0 C), must be skipped in favor of thermal_zone1 x86_pkg_temp (47.5 C)
    assert_eq!(temp, Some(47.5));
    assert!(warnings.is_empty());

    // ACPI fallback
    let vm_src = SystemSource::with_root(fixture_root("vm_no_battery"));
    let (temp, warnings) = read_temperature_celsius(&vm_src).unwrap();
    assert_eq!(temp, Some(32.0));
    assert!(warnings.is_empty());

    // Unrecognized-only and cooling_device ignored
    let tmp = TempFixture::new("thermal");
    tmp.write("sys/class/thermal/cooling_device0/type", "Processor\n");
    tmp.write("sys/class/thermal/thermal_zone0/type", "iwlwifi_1\n");
    tmp.write("sys/class/thermal/thermal_zone0/temp", "55000\n");
    tmp.write("sys/class/thermal/thermal_zone1/type", "x86_pkg_temp\n");
    tmp.write("sys/class/thermal/thermal_zone1/temp", "2147483647\n");

    let (temp, warnings) = read_temperature_celsius(&SystemSource::with_root(tmp.path())).unwrap();
    assert_eq!(temp, None);
    assert!(warnings.len() >= 2);
}

#[test]
fn sampler_two_samples_network_reset_and_never_exposes_mac() {
    let tmp = TempFixture::new("sampler");
    let fake_mac_sentinel = "SENTINEL-IFACE-HWADDR-MUST-NOT-LEAK";
    tmp.write("proc/stat", "cpu  1000 100 300 4000 200 50 50 0 250 40\n");
    tmp.write(
        "proc/meminfo",
        "MemTotal: 2048000 kB\nMemAvailable: 1024000 kB\n",
    );
    tmp.write("proc/uptime", "100.5 200.0\n");
    tmp.write("sys/class/net/eth0/operstate", "up\n");
    tmp.write("sys/class/net/eth0/address", fake_mac_sentinel);
    tmp.write("sys/class/net/eth0/statistics/rx_bytes", "1000\n");
    tmp.write("sys/class/net/eth0/statistics/tx_bytes", "2000\n");

    let clock = FakeClock::new(1_700_000_000_000, Duration::from_secs(10));
    let mut sampler = TelemetrySampler::new(SystemSource::with_root(tmp.path()), clock.clone());

    // First sample: CPU is None, network rates are None
    let first = sampler.sample().unwrap();
    assert_eq!(first.snapshot.schema_version, SNAPSHOT_SCHEMA_VERSION);
    assert_eq!(first.snapshot.cpu_percent, None);
    assert_eq!(first.snapshot.battery_percent, None);
    assert_eq!(first.snapshot.network.len(), 1);
    assert_eq!(first.snapshot.network[0].rx_bytes, Some(1000));
    assert_eq!(first.snapshot.network[0].rx_bytes_per_sec, None);
    assert!(!first.snapshot.network[0].counter_reset);

    // Second sample after 2s: exact CPU delta and network rates
    clock.advance(2_000, Duration::from_secs(2));
    tmp.write("proc/stat", "cpu  1150 120 350 4150 220 60 50 0 350 60\n");
    tmp.write("sys/class/net/eth0/statistics/rx_bytes", "3000\n");
    tmp.write("sys/class/net/eth0/statistics/tx_bytes", "2500\n");

    let second = sampler.sample().unwrap();
    assert!((second.snapshot.cpu_percent.unwrap() - 57.5).abs() < 0.001);
    assert_eq!(second.snapshot.network[0].rx_bytes_per_sec, Some(1000.0));
    assert_eq!(second.snapshot.network[0].tx_bytes_per_sec, Some(250.0));
    assert!(!second.snapshot.network[0].counter_reset);

    let json = serde_json::to_string(&second.snapshot).unwrap();
    assert!(!json.contains(fake_mac_sentinel));
    assert!(!json.contains("address"));

    // Third sample: simulate network counter reset + clock rewind check on staleness
    clock.advance(2_000, Duration::from_secs(2));
    tmp.write("sys/class/net/eth0/statistics/rx_bytes", "100\n");
    tmp.write("sys/class/net/eth0/statistics/tx_bytes", "50\n");
    let third = sampler.sample().unwrap();
    assert!(third.snapshot.network[0].counter_reset);
    assert_eq!(third.snapshot.network[0].rx_bytes_per_sec, None);
    assert!(third
        .snapshot
        .warnings
        .iter()
        .any(|w| w.contains("counter reset")));

    // Monotonic clock rewind makes cached snapshot stale
    clock.rewind_mono(Duration::from_secs(1));
    assert!(third.is_stale(clock.monotonic_elapsed(), Duration::from_secs(30)));
}

#[test]
fn bounded_read_rejects_oversized_proc_file() {
    let tmp = TempFixture::new("oversized");
    let oversized = "a".repeat(300 * 1024);
    tmp.write("proc/stat", &oversized);
    let src = SystemSource::with_root(tmp.path());
    let err = src
        .read_bounded_utf8("proc/stat", cyberdeck_core::source::MAX_PROC_FILE_BYTES)
        .unwrap_err();
    assert_eq!(err.kind, ErrorKind::Unreadable);
}

#[cfg(not(target_os = "linux"))]
#[test]
fn live_source_fails_closed_on_non_linux() {
    let mut sampler = TelemetrySampler::new(SystemSource::live(), cyberdeck_core::RealClock::new());
    let err = sampler.sample().unwrap_err();
    assert_eq!(err.kind, ErrorKind::Unsupported);
}
