use std::collections::BTreeMap;

use crate::error::{ErrorKind, TelemetryError};
use crate::source::{SystemSource, MAX_PROC_FILE_BYTES, MAX_SYS_FILE_BYTES};

/// Parsed aggregate CPU counters from `/proc/stat`.
///
/// `guest` and `guest_nice` are already accounted for inside `user` and `nice`
/// by the Linux kernel and are intentionally NOT added to `non_idle` or `total`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CpuSample {
    pub user: u64,
    pub nice: u64,
    pub system: u64,
    pub idle: u64,
    pub iowait: u64,
    pub irq: u64,
    pub softirq: u64,
    pub steal: u64,
    pub idle_all: u64,
    pub non_idle: u64,
    pub total: u64,
}

/// Parsed memory counters (in bytes) from `/proc/meminfo`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemoryInfo {
    pub total_bytes: u64,
    pub available_bytes: Option<u64>,
}

/// Raw network interface counters read from `/sys/class/net/<iface>`.
///
/// MAC addresses are intentionally never read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawNetworkInterface {
    pub name: String,
    pub operstate: Option<String>,
    pub rx_bytes: Option<u64>,
    pub tx_bytes: Option<u64>,
}

/// Parses the aggregate `cpu` row of `/proc/stat`.
pub fn parse_proc_stat(contents: &str) -> Result<CpuSample, TelemetryError> {
    let metric = "proc/stat";
    let mut aggregate_row: Option<&str> = None;

    for line in contents.lines() {
        let mut parts = line.split_whitespace();
        if let Some(label) = parts.next() {
            if label == "cpu" {
                if aggregate_row.is_some() {
                    return Err(TelemetryError::malformed(
                        metric,
                        "duplicate aggregate 'cpu' row",
                    ));
                }
                aggregate_row = Some(line);
            }
        }
    }

    let row = aggregate_row
        .ok_or_else(|| TelemetryError::malformed(metric, "missing aggregate 'cpu' row"))?;
    let mut fields = row.split_whitespace();
    let _label = fields.next();

    let mut values = [0u64; 10];
    let mut count = 0usize;
    for token in fields {
        if count >= values.len() {
            break;
        }
        let parsed = token.parse::<u64>().map_err(|_| {
            TelemetryError::malformed(metric, format!("invalid CPU counter value '{token}'"))
        })?;
        values[count] = parsed;
        count += 1;
    }

    if count < 4 {
        return Err(TelemetryError::malformed(
            metric,
            format!("expected at least 4 CPU counters, found {count}"),
        ));
    }

    let user = values[0];
    let nice = values[1];
    let system = values[2];
    let idle = values[3];
    let iowait = values[4];
    let irq = values[5];
    let softirq = values[6];
    let steal = values[7];
    // values[8] = guest (already included in user)
    // values[9] = guest_nice (already included in nice)

    let idle_all = idle
        .checked_add(iowait)
        .ok_or_else(|| TelemetryError::malformed(metric, "idle counter sum overflow"))?;

    let non_idle = user
        .checked_add(nice)
        .and_then(|v| v.checked_add(system))
        .and_then(|v| v.checked_add(irq))
        .and_then(|v| v.checked_add(softirq))
        .and_then(|v| v.checked_add(steal))
        .ok_or_else(|| TelemetryError::malformed(metric, "non-idle counter sum overflow"))?;

    let total = idle_all
        .checked_add(non_idle)
        .ok_or_else(|| TelemetryError::malformed(metric, "total CPU counter sum overflow"))?;

    Ok(CpuSample {
        user,
        nice,
        system,
        idle,
        iowait,
        irq,
        softirq,
        steal,
        idle_all,
        non_idle,
        total,
    })
}

/// Computes CPU utilization percentage `[0.0, 100.0]` from two monotonic samples.
pub fn compute_cpu_percent(prev: CpuSample, curr: CpuSample) -> Result<f32, TelemetryError> {
    let metric = "proc/stat";

    let total_delta = curr
        .total
        .checked_sub(prev.total)
        .ok_or_else(|| TelemetryError::invalid_state(metric, "total CPU counter decreased"))?;
    let idle_delta = curr
        .idle_all
        .checked_sub(prev.idle_all)
        .ok_or_else(|| TelemetryError::invalid_state(metric, "idle CPU counter decreased"))?;
    let non_idle_delta = curr
        .non_idle
        .checked_sub(prev.non_idle)
        .ok_or_else(|| TelemetryError::invalid_state(metric, "non-idle CPU counter decreased"))?;

    if total_delta == 0 {
        return Err(TelemetryError::invalid_state(
            metric,
            "CPU counter delta is zero",
        ));
    }
    if idle_delta.checked_add(non_idle_delta) != Some(total_delta) {
        return Err(TelemetryError::malformed(
            metric,
            "CPU counter deltas are inconsistent",
        ));
    }

    let percent = (non_idle_delta as f64 / total_delta as f64) * 100.0;
    if !percent.is_finite() || !(0.0..=100.0).contains(&percent) {
        return Err(TelemetryError::malformed(
            metric,
            "computed CPU percentage out of range",
        ));
    }
    Ok(percent as f32)
}

/// Parses `MemTotal` and `MemAvailable` from `/proc/meminfo`.
///
/// Only verified `kB` units (KiB = 1024 bytes) are accepted. If `MemAvailable`
/// is absent, `available_bytes` is explicitly `None`; no alternate formula is
/// silently substituted.
pub fn parse_proc_meminfo(contents: &str) -> Result<MemoryInfo, TelemetryError> {
    let metric = "proc/meminfo";
    let mut total_bytes: Option<u64> = None;
    let mut available_bytes: Option<u64> = None;

    for line in contents.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Some((key, rest)) = trimmed.split_once(':') else {
            continue;
        };
        match key {
            "MemTotal" => {
                if total_bytes.is_some() {
                    return Err(TelemetryError::malformed(
                        metric,
                        "duplicate MemTotal entry",
                    ));
                }
                total_bytes = Some(parse_meminfo_kb_to_bytes(metric, "MemTotal", rest)?);
            }
            "MemAvailable" => {
                if available_bytes.is_some() {
                    return Err(TelemetryError::malformed(
                        metric,
                        "duplicate MemAvailable entry",
                    ));
                }
                available_bytes = Some(parse_meminfo_kb_to_bytes(metric, "MemAvailable", rest)?);
            }
            _ => {}
        }
    }

    let total =
        total_bytes.ok_or_else(|| TelemetryError::malformed(metric, "missing MemTotal entry"))?;
    if let Some(avail) = available_bytes {
        if avail > total {
            return Err(TelemetryError::malformed(
                metric,
                "MemAvailable exceeds MemTotal",
            ));
        }
    }

    Ok(MemoryInfo {
        total_bytes: total,
        available_bytes,
    })
}

fn parse_meminfo_kb_to_bytes(
    metric: &str,
    key: &str,
    raw_value: &str,
) -> Result<u64, TelemetryError> {
    let mut parts = raw_value.split_whitespace();
    let num_str = parts
        .next()
        .ok_or_else(|| TelemetryError::malformed(metric, format!("{key} value is empty")))?;
    let unit = parts
        .next()
        .ok_or_else(|| TelemetryError::malformed(metric, format!("{key} unit is missing")))?;
    if parts.next().is_some() {
        return Err(TelemetryError::malformed(
            metric,
            format!("{key} has unexpected trailing tokens"),
        ));
    }
    if unit != "kB" {
        return Err(TelemetryError::malformed(
            metric,
            format!("{key} has unsupported unit '{unit}' (expected 'kB')"),
        ));
    }
    let kib = num_str.parse::<u64>().map_err(|_| {
        TelemetryError::malformed(metric, format!("{key} value '{num_str}' is invalid"))
    })?;
    kib.checked_mul(1024)
        .ok_or_else(|| TelemetryError::malformed(metric, format!("{key} byte conversion overflow")))
}

/// Parses `/proc/uptime` returning whole nonnegative uptime seconds.
pub fn parse_proc_uptime(contents: &str) -> Result<u64, TelemetryError> {
    let metric = "proc/uptime";
    let trimmed = contents.trim();
    let mut parts = trimmed.split_whitespace();
    let uptime_token = parts
        .next()
        .ok_or_else(|| TelemetryError::malformed(metric, "uptime file is empty"))?;
    let idle_token = parts
        .next()
        .ok_or_else(|| TelemetryError::malformed(metric, "missing idle seconds field"))?;
    if parts.next().is_some() {
        return Err(TelemetryError::malformed(
            metric,
            "unexpected extra fields in /proc/uptime",
        ));
    }

    let uptime_secs = parse_nonneg_decimal_seconds(metric, "uptime", uptime_token)?;
    let _idle_secs = parse_nonneg_decimal_seconds(metric, "idle", idle_token)?;
    Ok(uptime_secs)
}

fn parse_nonneg_decimal_seconds(
    metric: &str,
    field_name: &str,
    token: &str,
) -> Result<u64, TelemetryError> {
    if token.is_empty() || token.starts_with('-') || token.starts_with('+') {
        return Err(TelemetryError::malformed(
            metric,
            format!("{field_name} field '{token}' must be unsigned nonnegative decimal"),
        ));
    }
    let (int_part, frac_part) = match token.split_once('.') {
        Some((i, f)) => {
            if f.is_empty() || !f.bytes().all(|b| b.is_ascii_digit()) {
                return Err(TelemetryError::malformed(
                    metric,
                    format!("{field_name} field '{token}' has invalid fractional part"),
                ));
            }
            (i, Some(f))
        }
        None => (token, None),
    };
    if int_part.is_empty() || !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return Err(TelemetryError::malformed(
            metric,
            format!("{field_name} field '{token}' has invalid integer part"),
        ));
    }
    let _ = frac_part;
    int_part.parse::<u64>().map_err(|_| {
        TelemetryError::malformed(
            metric,
            format!("{field_name} field '{token}' overflows u64"),
        )
    })
}

/// Reads aggregate system battery percentage from `/sys/class/power_supply`.
///
/// Missing `/sys/class/power_supply` or absence of `type=Battery` entries is
/// valid (for example in QEMU) and returns `Ok((None, []))`.
pub fn read_battery_percent(
    source: &SystemSource,
) -> Result<(Option<u8>, Vec<String>), TelemetryError> {
    let dir = "sys/class/power_supply";
    let entries = match source.list_dir_names(dir) {
        Ok(list) => list,
        Err(err) if err.kind == ErrorKind::Absent => return Ok((None, Vec::new())),
        Err(err) => return Err(err),
    };

    let mut warnings = Vec::new();
    let mut sum: u32 = 0;
    let mut count: u32 = 0;

    for name in entries {
        if !is_safe_sysfs_name(&name) {
            continue;
        }
        let type_path = format!("{dir}/{name}/type");
        let supply_type = match source.read_bounded_utf8(&type_path, MAX_SYS_FILE_BYTES) {
            Ok(val) => val.trim().to_string(),
            Err(err) if err.kind == ErrorKind::Absent => continue,
            Err(err) => {
                warnings.push(format!("power_supply/{name}: {err}"));
                continue;
            }
        };
        if supply_type != "Battery" {
            continue;
        }

        // Ignore peripheral/device batteries (such as wireless accessories) when scope is explicit.
        let scope_path = format!("{dir}/{name}/scope");
        if let Ok(scope) = source.read_bounded_utf8(&scope_path, MAX_SYS_FILE_BYTES) {
            if scope.trim().eq_ignore_ascii_case("Device") {
                continue;
            }
        }

        let cap_path = format!("{dir}/{name}/capacity");
        match source.read_bounded_utf8(&cap_path, MAX_SYS_FILE_BYTES) {
            Ok(raw) => match raw.trim().parse::<u8>() {
                Ok(cap) if cap <= 100 => {
                    sum += u32::from(cap);
                    count += 1;
                }
                _ => warnings.push(format!(
                    "power_supply/{name}: malformed battery capacity '{}'",
                    raw.trim()
                )),
            },
            Err(err) => {
                warnings.push(format!("power_supply/{name}: {err}"));
            }
        }
    }

    Ok((sum.checked_div(count).map(|avg| avg as u8), warnings))
}

/// Reads a verified system/CPU/SoC thermal zone temperature in degrees Celsius
/// from `/sys/class/thermal`.
///
/// Unrelated peripheral thermal zones (for example Wi-Fi or battery sensors)
/// are intentionally skipped rather than selected blindly.
pub fn read_temperature_celsius(
    source: &SystemSource,
) -> Result<(Option<f32>, Vec<String>), TelemetryError> {
    let dir = "sys/class/thermal";
    let entries = match source.list_dir_names(dir) {
        Ok(list) => list,
        Err(err) if err.kind == ErrorKind::Absent => return Ok((None, Vec::new())),
        Err(err) => return Err(err),
    };

    let mut warnings = Vec::new();
    let mut best: Option<(u8, f32)> = None;
    let mut saw_zone = false;

    for name in entries {
        if !name.starts_with("thermal_zone") || !is_safe_sysfs_name(&name) {
            continue;
        }
        saw_zone = true;

        let type_path = format!("{dir}/{name}/type");
        let zone_type = match source.read_bounded_utf8(&type_path, MAX_SYS_FILE_BYTES) {
            Ok(val) => val.trim().to_string(),
            Err(err) => {
                warnings.push(format!("thermal/{name}: {err}"));
                continue;
            }
        };

        let Some(priority) = thermal_zone_priority(&zone_type) else {
            continue;
        };

        let temp_path = format!("{dir}/{name}/temp");
        let raw_temp = match source.read_bounded_utf8(&temp_path, MAX_SYS_FILE_BYTES) {
            Ok(val) => val,
            Err(err) => {
                warnings.push(format!("thermal/{name} ({zone_type}): {err}"));
                continue;
            }
        };

        match parse_milli_celsius(&zone_type, &raw_temp) {
            Ok(celsius) => match best {
                None => best = Some((priority, celsius)),
                Some((best_prio, _)) if priority < best_prio => best = Some((priority, celsius)),
                Some(_) => {}
            },
            Err(err) => {
                warnings.push(format!("thermal/{name}: {err}"));
            }
        }
    }

    if let Some((_, temp)) = best {
        Ok((Some(temp), warnings))
    } else {
        if saw_zone {
            warnings.push("thermal: no recognized CPU/SoC/ACPI thermal zone available".to_string());
        }
        Ok((None, warnings))
    }
}

/// Reads aggregate system battery charging status (for example `Charging`,
/// `Discharging`, `Full`, `Not charging`) from `/sys/class/power_supply`.
pub fn read_battery_status(source: &SystemSource) -> Result<Option<String>, TelemetryError> {
    let dir = "sys/class/power_supply";
    let entries = match source.list_dir_names(dir) {
        Ok(list) => list,
        Err(err) if err.kind == ErrorKind::Absent => return Ok(None),
        Err(err) => return Err(err),
    };
    for name in entries {
        if !is_safe_sysfs_name(&name) {
            continue;
        }
        let type_path = format!("{dir}/{name}/type");
        let Ok(st_type) = source.read_bounded_utf8(&type_path, MAX_SYS_FILE_BYTES) else {
            continue;
        };
        if st_type.trim() != "Battery" {
            continue;
        }
        let status_path = format!("{dir}/{name}/status");
        if let Ok(raw) = source.read_bounded_utf8(&status_path, MAX_SYS_FILE_BYTES) {
            let trimmed = raw.trim();
            if !trimmed.is_empty() && trimmed.len() <= 32 {
                return Ok(Some(trimmed.to_string()));
            }
        }
    }
    Ok(None)
}

fn thermal_zone_priority(zone_type: &str) -> Option<u8> {
    match zone_type {
        "x86_pkg_temp" | "coretemp" | "k10temp" | "cpu-thermal" | "cpu_thermal"
        | "cpu0-thermal" | "cpu1-thermal" | "cpu2-thermal" | "cpu3-thermal"
        | "soc-thermal" | "soc_thermal" | "gpu-thermal" => Some(1),
        "acpitz" => Some(2),
        t if t.starts_with("tsens_tz_sensor") || t.starts_with("aoss-") => Some(2),
        _ => None,
    }
}

fn parse_milli_celsius(zone_type: &str, raw: &str) -> Result<f32, TelemetryError> {
    let metric = format!("sys/class/thermal/{zone_type}");
    let trimmed = raw.trim();
    let milli = trimmed.parse::<i64>().map_err(|_| {
        TelemetryError::malformed(&metric, format!("invalid milli-Celsius value '{trimmed}'"))
    })?;
    if !(-55_000..=150_000).contains(&milli) {
        return Err(TelemetryError::malformed(
            &metric,
            format!("temperature {milli} mC is outside verified range [-55000, 150000]"),
        ));
    }
    Ok((milli as f64 / 1000.0) as f32)
}

/// Reads `/sys/class/net` interface states and byte counters.
///
/// The `address` (MAC address) sysfs attribute is intentionally never accessed.
pub fn read_network_counters(
    source: &SystemSource,
) -> Result<(BTreeMap<String, RawNetworkInterface>, Vec<String>), TelemetryError> {
    let dir = "sys/class/net";
    let entries = match source.list_dir_names(dir) {
        Ok(list) => list,
        Err(err) if err.kind == ErrorKind::Absent => return Ok((BTreeMap::new(), Vec::new())),
        Err(err) => return Err(err),
    };

    let mut warnings = Vec::new();
    let mut interfaces = BTreeMap::new();

    for name in entries {
        if !is_safe_iface_name(&name) {
            warnings.push(format!("net: skipped invalid interface entry '{name}'"));
            continue;
        }

        let operstate_path = format!("{dir}/{name}/operstate");
        let operstate = match source.read_bounded_utf8(&operstate_path, MAX_SYS_FILE_BYTES) {
            Ok(raw) => sanitize_operstate(raw.trim()),
            Err(err) if err.kind == ErrorKind::Absent => None,
            Err(err) => {
                warnings.push(format!("net/{name}/operstate: {err}"));
                None
            }
        };

        let rx_bytes = read_optional_u64(
            source,
            &format!("{dir}/{name}/statistics/rx_bytes"),
            &mut warnings,
        );
        let tx_bytes = read_optional_u64(
            source,
            &format!("{dir}/{name}/statistics/tx_bytes"),
            &mut warnings,
        );

        interfaces.insert(
            name.clone(),
            RawNetworkInterface {
                name,
                operstate,
                rx_bytes,
                tx_bytes,
            },
        );
    }

    Ok((interfaces, warnings))
}

fn read_optional_u64(source: &SystemSource, path: &str, warnings: &mut Vec<String>) -> Option<u64> {
    match source.read_bounded_utf8(path, MAX_SYS_FILE_BYTES) {
        Ok(raw) => match raw.trim().parse::<u64>() {
            Ok(val) => Some(val),
            Err(_) => {
                warnings.push(format!("{path}: malformed u64 counter '{}'", raw.trim()));
                None
            }
        },
        Err(err) if err.kind == ErrorKind::Absent => None,
        Err(err) => {
            warnings.push(format!("{path}: {err}"));
            None
        }
    }
}

fn is_safe_sysfs_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && !name.starts_with('.')
        && !name.contains("..")
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-' || b == b'.')
}

fn is_safe_iface_name(name: &str) -> bool {
    is_safe_sysfs_name(name)
}

fn sanitize_operstate(raw: &str) -> Option<String> {
    if raw.is_empty() || raw.len() > 32 {
        return None;
    }
    if raw
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        Some(raw.to_string())
    } else {
        None
    }
}

/// Reads `/proc/stat` from the given source.
pub fn read_cpu_sample(source: &SystemSource) -> Result<CpuSample, TelemetryError> {
    let raw = source.read_bounded_utf8("proc/stat", MAX_PROC_FILE_BYTES)?;
    parse_proc_stat(&raw)
}

/// Reads `/proc/meminfo` from the given source.
pub fn read_memory_info(source: &SystemSource) -> Result<MemoryInfo, TelemetryError> {
    let raw = source.read_bounded_utf8("proc/meminfo", MAX_PROC_FILE_BYTES)?;
    parse_proc_meminfo(&raw)
}

/// Reads `/proc/uptime` from the given source.
pub fn read_uptime_seconds(source: &SystemSource) -> Result<u64, TelemetryError> {
    let raw = source.read_bounded_utf8("proc/uptime", MAX_PROC_FILE_BYTES)?;
    parse_proc_uptime(&raw)
}
