//! Pure shell state model, honest metric formatting, and UI state transitions.
//!
//! No dummy, random, or fallback telemetry values are ever produced.
//! Missing readings render explicitly as `Unknown`.

use crate::launcher::{default_app_specs, resolve_app, AppSpec, ResolvedApp};
use crate::protocol::{ApplicationSummary, NetworkInterface, SystemSnapshot};

/// Maximum real session events retained in the lower activity log.
pub const MAX_ACTIVITY_LINES: usize = 6;

/// Maximum network interface rows rendered in the compact lower telemetry panel.
pub const MAX_NETWORK_ROWS: usize = 3;

/// Honest IPC connection lifecycle displayed by the shell.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConnectionState {
    Loading,
    Live {
        sampled_at_unix_ms: u64,
    },
    Offline {
        reason: String,
    },
    Retry {
        reason: String,
        attempt: u32,
        next_retry_secs: u64,
    },
}

impl ConnectionState {
    pub fn label(&self) -> &'static str {
        match self {
            Self::Loading => "LOADING",
            Self::Live { .. } => "LIVE",
            Self::Offline { .. } => "OFFLINE",
            Self::Retry { .. } => "RETRY",
        }
    }

    pub fn is_live(&self) -> bool {
        matches!(self, Self::Live { .. })
    }

    pub fn is_warning(&self) -> bool {
        matches!(self, Self::Offline { .. } | Self::Retry { .. })
    }

    pub fn detail(&self) -> String {
        match self {
            Self::Loading => "Waiting for first telemetry sample from cyberdeckd.".to_owned(),
            Self::Live { .. } => {
                "Receiving live snapshots from cyberdeckd over local Unix socket.".to_owned()
            }
            Self::Offline { reason } => reason.clone(),
            Self::Retry {
                reason,
                attempt,
                next_retry_secs,
            } => format!("{reason} Retry attempt {attempt} scheduled in {next_retry_secs}s."),
        }
    }
}

/// Formatted single telemetry value with explicit known/unknown flag.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FormattedMetric {
    pub text: String,
    pub known: bool,
}

impl FormattedMetric {
    pub fn unknown() -> Self {
        Self {
            text: "Unknown".to_owned(),
            known: false,
        }
    }

    pub fn known(text: String) -> Self {
        Self { text, known: true }
    }
}

/// Resolved presentation entry for one of the 8 launcher tiles.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppEntry {
    pub id: &'static str,
    pub slot_label: &'static str,
    pub name: &'static str,
    pub subtitle: &'static str,
    pub category: &'static str,
    pub icon_kind: &'static str,
    pub is_optional: bool,
    pub is_available: bool,
    pub availability_label: String,
    pub command_summary: String,
    pub status_detail: String,
}

impl AppEntry {
    pub fn from_resolved(slot: usize, spec: &'static AppSpec, resolved: &ResolvedApp) -> Self {
        let slot_label = slot_label_for(slot);
        match resolved {
            ResolvedApp::Found { path, args } => {
                let arg_summary = if args.is_empty() {
                    "(no args)".to_owned()
                } else {
                    args.join(" ")
                };
                Self {
                    id: spec.id,
                    slot_label,
                    name: spec.name,
                    subtitle: spec.subtitle,
                    category: spec.category,
                    icon_kind: spec.icon_kind,
                    is_optional: spec.is_optional,
                    is_available: true,
                    availability_label: if spec.is_builtin_view() {
                        "Available".to_owned()
                    } else {
                        "Experimental".to_owned()
                    },
                    command_summary: format!("Exec: {} {} (no shell)", path.display(), arg_summary),
                    status_detail: format!("Verified executable on host: {}.", path.display()),
                }
            }
            ResolvedApp::NotFound { reason } => {
                if spec.is_builtin_view() {
                    return Self {
                        id: spec.id,
                        slot_label,
                        name: spec.name,
                        subtitle: spec.subtitle,
                        category: spec.category,
                        icon_kind: spec.icon_kind,
                        is_optional: spec.is_optional,
                        is_available: true,
                        availability_label: "Available".to_owned(),
                        command_summary: spec.policy_summary.to_owned(),
                        status_detail: format!("Integrated {} view available.", spec.name),
                    };
                }
                Self {
                    id: spec.id,
                    slot_label,
                    name: spec.name,
                    subtitle: spec.subtitle,
                    category: spec.category,
                    icon_kind: spec.icon_kind,
                    is_optional: spec.is_optional,
                    is_available: false,
                    availability_label: if spec.is_optional {
                        if spec.candidates.is_empty() {
                            "Disabled".to_owned()
                        } else {
                            "Missing dep".to_owned()
                        }
                    } else {
                        "Missing dep".to_owned()
                    },
                    command_summary: spec.policy_summary.to_owned(),
                    status_detail: reason.clone(),
                }
            }
        }
    }
}

fn slot_label_for(index: usize) -> &'static str {
    match index {
        0 => "01",
        1 => "02",
        2 => "03",
        3 => "04",
        4 => "05",
        5 => "06",
        6 => "07",
        7 => "08",
        _ => "--",
    }
}

/// Formatted network row safe for UI display (no MAC addresses).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FormattedNetwork {
    pub name: String,
    pub state_label: String,
    pub traffic_summary: String,
}

/// Authoritative non-UI state backing the Slint shell.
#[derive(Debug, Clone)]
pub struct ShellState {
    pub connection: ConnectionState,
    pub snapshot: Option<SystemSnapshot>,
    pub apps: Vec<AppEntry>,
    pub selected_index: usize,
    pub activity: Vec<String>,
    pub notice: String,
    pub ipc_endpoint: String,
}

impl ShellState {
    /// Build initial state by probing host binaries honestly without starting fake telemetry.
    pub fn new(ipc_endpoint: String) -> Self {
        let apps = default_app_specs()
            .iter()
            .enumerate()
            .map(|(idx, spec)| {
                let resolved = resolve_app(spec);
                AppEntry::from_resolved(idx, spec, &resolved)
            })
            .collect();
        Self {
            connection: ConnectionState::Loading,
            snapshot: None,
            apps,
            selected_index: 0,
            activity: Vec::new(),
            notice: String::new(),
            ipc_endpoint,
        }
    }

    /// Build state from pre-built entries (for deterministic unit tests).
    #[cfg(test)]
    pub fn with_entries(ipc_endpoint: String, apps: Vec<AppEntry>) -> Self {
        Self {
            connection: ConnectionState::Loading,
            snapshot: None,
            apps,
            selected_index: 0,
            activity: Vec::new(),
            notice: String::new(),
            ipc_endpoint,
        }
    }

    pub fn mark_loading(&mut self) {
        self.connection = ConnectionState::Loading;
        self.notice.clear();
    }

    pub fn apply_snapshot(&mut self, snapshot: SystemSnapshot) {
        let sampled_at = snapshot.sampled_at_unix_ms;
        self.connection = ConnectionState::Live {
            sampled_at_unix_ms: sampled_at,
        };
        self.snapshot = Some(snapshot);
        self.notice.clear();
    }

    /// Overlay daemon-reported application availability without claiming absent local binaries
    /// can be launched directly until Phase 06 integration.
    pub fn apply_daemon_applications(&mut self, daemon_apps: &[ApplicationSummary]) {
        for entry in &mut self.apps {
            if let Some(remote) = daemon_apps.iter().find(|a| a.id == entry.id) {
                if !entry.is_available && remote.available {
                    entry.status_detail = format!(
                        "Daemon reports '{}' available; local session binary probe did not match.",
                        remote.id
                    );
                }
            }
        }
    }

    pub fn mark_offline(&mut self, reason: impl Into<String>) {
        let reason = reason.into();
        self.connection = ConnectionState::Offline {
            reason: reason.clone(),
        };
        self.snapshot = None;
        self.record_activity(format!("IPC offline: {reason}"));
    }

    pub fn mark_retry(&mut self, reason: impl Into<String>, attempt: u32, next_retry_secs: u64) {
        let reason = reason.into();
        self.connection = ConnectionState::Retry {
            reason: reason.clone(),
            attempt,
            next_retry_secs,
        };
        self.snapshot = None;
        self.record_activity(format!(
            "IPC retry {attempt} in {next_retry_secs}s: {reason}"
        ));
    }

    pub fn select_index(&mut self, index: usize) {
        if index < self.apps.len() {
            self.selected_index = index;
        }
    }

    /// Select the entry matching `id`, returning `true` if found.
    pub fn select_app_id(&mut self, id: &str) -> bool {
        if let Some(idx) = self.apps.iter().position(|entry| entry.id == id) {
            self.selected_index = idx;
            return true;
        }
        false
    }

    pub fn selected_app(&self) -> Option<&AppEntry> {
        self.apps.get(self.selected_index)
    }

    pub fn record_activity(&mut self, message: impl Into<String>) {
        let msg = message.into();
        if self.activity.first().is_some_and(|prev| prev == &msg) {
            return;
        }
        self.activity.insert(0, msg);
        self.activity.truncate(MAX_ACTIVITY_LINES);
    }

    pub fn cpu_metric(&self) -> FormattedMetric {
        match &self.snapshot {
            Some(s) => format_cpu(s.cpu_percent),
            None => FormattedMetric::unknown(),
        }
    }

    pub fn memory_metric(&self) -> FormattedMetric {
        match &self.snapshot {
            Some(s) => format_memory(s.memory_total_bytes, s.memory_available_bytes),
            None => FormattedMetric::unknown(),
        }
    }

    pub fn battery_metric(&self) -> FormattedMetric {
        match &self.snapshot {
            Some(s) => format_battery(s.battery_percent),
            None => FormattedMetric::unknown(),
        }
    }

    pub fn temperature_metric(&self) -> FormattedMetric {
        match &self.snapshot {
            Some(s) => format_temperature(s.temperature_celsius),
            None => FormattedMetric::unknown(),
        }
    }

    pub fn uptime_metric(&self) -> FormattedMetric {
        match &self.snapshot {
            Some(s) => format_uptime(s.uptime_seconds),
            None => FormattedMetric::unknown(),
        }
    }

    pub fn sample_info(&self) -> String {
        match &self.snapshot {
            Some(s) => format!(
                "Sample ts: {} ms (schema v{})",
                s.sampled_at_unix_ms, s.schema_version
            ),
            None => "Sample: none received".to_owned(),
        }
    }

    pub fn warning_info(&self) -> String {
        match &self.snapshot {
            Some(s) if !s.warnings.is_empty() => {
                if s.warnings.len() == 1 {
                    format!("Warning: {}", s.warnings[0])
                } else {
                    format!("{} warnings: {}", s.warnings.len(), s.warnings[0])
                }
            }
            _ => String::new(),
        }
    }

    pub fn formatted_networks(&self) -> Vec<FormattedNetwork> {
        let Some(snapshot) = &self.snapshot else {
            return Vec::new();
        };
        let mut out: Vec<FormattedNetwork> = snapshot
            .network
            .iter()
            .take(MAX_NETWORK_ROWS)
            .map(format_network)
            .collect();
        if snapshot.network.len() > MAX_NETWORK_ROWS {
            let remaining = snapshot.network.len() - MAX_NETWORK_ROWS;
            out.push(FormattedNetwork {
                name: format!("+{remaining} more"),
                state_label: "info".to_owned(),
                traffic_summary: "truncated in compact view".to_owned(),
            });
        }
        out
    }

    pub fn activity_line(&self, idx: usize) -> &str {
        match self.activity.get(idx) {
            Some(line) => line.as_str(),
            None if idx == 0 => "No session events recorded yet.",
            None => "",
        }
    }
}

/// Format CPU percentage honestly; invalid or non-finite values return `Unknown`.
pub fn format_cpu(value: Option<f32>) -> FormattedMetric {
    match value {
        Some(pct) if pct.is_finite() && (0.0..=100.0).contains(&pct) => {
            FormattedMetric::known(format!("{pct:.0}%"))
        }
        _ => FormattedMetric::unknown(),
    }
}

/// Format RAM used/total honestly using checked arithmetic.
pub fn format_memory(total: Option<u64>, available: Option<u64>) -> FormattedMetric {
    match (total, available) {
        (Some(t), Some(a)) if t > 0 && a <= t => {
            let used = t - a;
            let used_mib = used / (1024 * 1024);
            let total_mib = t / (1024 * 1024);
            if total_mib >= 1024 {
                let used_gib = used as f64 / (1024.0 * 1024.0 * 1024.0);
                let total_gib = t as f64 / (1024.0 * 1024.0 * 1024.0);
                FormattedMetric::known(format!("{used_gib:.1}/{total_gib:.1}G"))
            } else {
                FormattedMetric::known(format!("{used_mib}/{total_mib}M"))
            }
        }
        (Some(t), None) if t > 0 => {
            let total_mib = t / (1024 * 1024);
            FormattedMetric::known(format!("?/{total_mib}M"))
        }
        _ => FormattedMetric::unknown(),
    }
}

/// Format battery percentage honestly; null or out-of-range values return `Unknown`.
pub fn format_battery(value: Option<u8>) -> FormattedMetric {
    match value {
        Some(pct) if pct <= 100 => FormattedMetric::known(format!("{pct}%")),
        _ => FormattedMetric::unknown(),
    }
}

/// Format thermal reading in Celsius honestly.
pub fn format_temperature(value: Option<f32>) -> FormattedMetric {
    match value {
        Some(temp) if temp.is_finite() && (-60.0..=200.0).contains(&temp) => {
            FormattedMetric::known(format!("{temp:.1}C"))
        }
        _ => FormattedMetric::unknown(),
    }
}

/// Format uptime seconds concisely.
pub fn format_uptime(seconds: Option<u64>) -> FormattedMetric {
    let Some(secs) = seconds else {
        return FormattedMetric::unknown();
    };
    let hours = secs / 3600;
    let mins = (secs % 3600) / 60;
    let rem_secs = secs % 60;
    let text = if hours > 0 {
        format!("{hours}h {mins:02}m")
    } else if mins > 0 {
        format!("{mins}m {rem_secs:02}s")
    } else {
        format!("{rem_secs}s")
    };
    FormattedMetric::known(text)
}

/// Format byte counters cleanly without converting unknown values to 0.
pub fn format_bytes(bytes: Option<u64>) -> String {
    let Some(b) = bytes else {
        return "Unknown".to_owned();
    };
    const KIB: u64 = 1024;
    const MIB: u64 = 1024 * 1024;
    const GIB: u64 = 1024 * 1024 * 1024;
    if b >= GIB {
        format!("{:.1} GiB", b as f64 / GIB as f64)
    } else if b >= MIB {
        format!("{:.1} MiB", b as f64 / MIB as f64)
    } else if b >= KIB {
        format!("{:.1} KiB", b as f64 / KIB as f64)
    } else {
        format!("{b} B")
    }
}

fn format_network(iface: &NetworkInterface) -> FormattedNetwork {
    let state_label = iface
        .operstate
        .clone()
        .unwrap_or_else(|| "unknown".to_owned());
    let reset_note = if iface.counter_reset { " reset" } else { "" };
    let traffic_summary = format!(
        "rx {} / tx {}{}",
        format_bytes(iface.rx_bytes),
        format_bytes(iface.tx_bytes),
        reset_note
    );
    FormattedNetwork {
        name: iface.name.clone(),
        state_label,
        traffic_summary,
    }
}
