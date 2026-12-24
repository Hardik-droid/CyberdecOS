//! Phase 15 Zorin-inspired desktop state models: layout switcher, unified
//! light/dark theme, quick settings, taskbar windows, and bounded notification centre.
//!
//! Pure, safe Rust (`#![forbid(unsafe_code)]`) reusing Phase 14 backend services
//! rather than duplicating IPC, power, network, or file logic.

use std::collections::VecDeque;

pub const MAX_NOTIFICATIONS: usize = 32;

/// Selectable Zorin-inspired desktop shell layouts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DesktopLayout {
    /// Classic bottom taskbar + Start menu + system tray (Zorin Core default).
    #[default]
    Desktop,
    /// Slim top status bar + centered floating dock.
    Dock,
    /// Touch-first full app grid + large bottom navigation bar (TB-X304L tablet).
    Tablet,
}

impl DesktopLayout {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Desktop => "desktop",
            Self::Dock => "dock",
            Self::Tablet => "tablet",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Desktop => "Desktop",
            Self::Dock => "Modern Dock",
            Self::Tablet => "Tablet",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "desktop" | "classic" => Some(Self::Desktop),
            "dock" | "modern" => Some(Self::Dock),
            "tablet" | "touch" => Some(Self::Tablet),
            _ => None,
        }
    }

    pub fn next(self) -> Self {
        match self {
            Self::Desktop => Self::Dock,
            Self::Dock => Self::Tablet,
            Self::Tablet => Self::Desktop,
        }
    }
}

/// Unified theme polarity across all panels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ThemeMode {
    #[default]
    Dark,
    Light,
}

impl ThemeMode {
    pub fn is_dark(self) -> bool {
        matches!(self, Self::Dark)
    }

    pub fn toggle(self) -> Self {
        match self {
            Self::Dark => Self::Light,
            Self::Light => Self::Dark,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Dark => "Dark",
            Self::Light => "Light",
        }
    }
}

/// Notification severity for visual emphasis (non-alarming, restrained).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotificationLevel {
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DesktopNotification {
    pub id: u64,
    pub app: String,
    pub title: String,
    pub body: String,
    pub level: NotificationLevel,
}

/// Bounded in-memory notification centre (no unbounded RAM growth on 2 GiB target).
#[derive(Debug, Default)]
pub struct NotificationCenter {
    next_id: u64,
    items: VecDeque<DesktopNotification>,
    pub do_not_disturb: bool,
}

impl NotificationCenter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(
        &mut self,
        app: impl Into<String>,
        title: impl Into<String>,
        body: impl Into<String>,
        level: NotificationLevel,
    ) -> u64 {
        self.next_id += 1;
        let id = self.next_id;
        let sanitized_body = redact_secrets(&body.into());
        self.items.push_front(DesktopNotification {
            id,
            app: app.into(),
            title: title.into(),
            body: sanitized_body,
            level,
        });
        while self.items.len() > MAX_NOTIFICATIONS {
            self.items.pop_back();
        }
        id
    }

    pub fn dismiss(&mut self, id: u64) -> bool {
        if let Some(pos) = self.items.iter().position(|n| n.id == id) {
            self.items.remove(pos);
            return true;
        }
        false
    }

    pub fn clear(&mut self) {
        self.items.clear();
    }

    pub fn unread_count(&self) -> usize {
        if self.do_not_disturb {
            0
        } else {
            self.items.len()
        }
    }

    pub fn items(&self) -> &VecDeque<DesktopNotification> {
        &self.items
    }
}

fn redact_secrets(text: &str) -> String {
    let mut out = text.to_owned();
    for key in ["password=", "passwd=", "secret=", "token=", "dev.key="] {
        if let Some(pos) = out.to_ascii_lowercase().find(key) {
            let start = pos + key.len();
            let end = out[start..]
                .find(|c: char| c.is_whitespace())
                .map_or(out.len(), |i| start + i);
            out.replace_range(start..end, "[REDACTED]");
        }
    }
    out
}

/// Quick settings state backed by Phase 14 helpers (`cyberdeck-power-helper`,
/// `network.rs`, `power.rs`). Values are always clamped safely.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuickSettingsState {
    pub wifi_enabled: bool,
    pub bluetooth_enabled: bool,
    pub brightness_pct: u8,
    pub volume_pct: u8,
    pub power_profile: String,
    pub theme: ThemeMode,
    pub layout: DesktopLayout,
}

impl Default for QuickSettingsState {
    fn default() -> Self {
        Self {
            wifi_enabled: false,
            bluetooth_enabled: false,
            brightness_pct: 70,
            volume_pct: 50,
            power_profile: "balanced".to_owned(),
            theme: ThemeMode::Dark,
            layout: DesktopLayout::Desktop,
        }
    }
}

impl QuickSettingsState {
    pub fn set_brightness(&mut self, pct: i32) {
        self.brightness_pct = pct.clamp(5, 100) as u8;
    }

    pub fn set_volume(&mut self, pct: i32) {
        self.volume_pct = pct.clamp(0, 100) as u8;
    }

    pub fn set_power_profile(&mut self, profile: &str) -> bool {
        match profile {
            "powersave" | "balanced" | "performance" => {
                self.power_profile = profile.to_owned();
                true
            }
            _ => false,
        }
    }

    pub fn cycle_power_profile(&mut self) -> &str {
        self.power_profile = match self.power_profile.as_str() {
            "powersave" => "balanced",
            "balanced" => "performance",
            _ => "powersave",
        }
        .to_owned();
        &self.power_profile
    }
}

/// Running window representation for taskbar / dock switcher.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaskbarEntry {
    pub id: String,
    pub title: String,
    pub active: bool,
    pub minimized: bool,
}

#[derive(Debug, Default)]
pub struct TaskbarState {
    entries: Vec<TaskbarEntry>,
}

impl TaskbarState {
    pub fn open_or_focus(&mut self, id: &str, title: &str) {
        for e in &mut self.entries {
            e.active = false;
        }
        if let Some(found) = self.entries.iter_mut().find(|e| e.id == id) {
            found.active = true;
            found.minimized = false;
        } else {
            self.entries.push(TaskbarEntry {
                id: id.to_owned(),
                title: title.to_owned(),
                active: true,
                minimized: false,
            });
        }
    }

    pub fn close(&mut self, id: &str) -> bool {
        if let Some(pos) = self.entries.iter().position(|e| e.id == id) {
            self.entries.remove(pos);
            if !self.entries.iter().any(|e| e.active) {
                if let Some(last) = self.entries.last_mut() {
                    last.active = true;
                    last.minimized = false;
                }
            }
            return true;
        }
        false
    }

    pub fn toggle_minimize(&mut self, id: &str) -> bool {
        if let Some(found) = self.entries.iter_mut().find(|e| e.id == id) {
            found.minimized = !found.minimized;
            found.active = !found.minimized;
            return true;
        }
        false
    }

    pub fn entries(&self) -> &[TaskbarEntry] {
        &self.entries
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_cycle_and_parse() {
        assert_eq!(DesktopLayout::parse("classic"), Some(DesktopLayout::Desktop));
        assert_eq!(DesktopLayout::parse("modern"), Some(DesktopLayout::Dock));
        assert_eq!(DesktopLayout::parse("tablet"), Some(DesktopLayout::Tablet));
        assert_eq!(DesktopLayout::parse("bogus"), None);
        assert_eq!(DesktopLayout::Desktop.next(), DesktopLayout::Dock);
        assert_eq!(DesktopLayout::Dock.next(), DesktopLayout::Tablet);
        assert_eq!(DesktopLayout::Tablet.next(), DesktopLayout::Desktop);
    }

    #[test]
    fn notifications_bounded_and_redact_secrets() {
        let mut nc = NotificationCenter::new();
        nc.push("sys", "Auth", "token=supersecret123 ok", NotificationLevel::Info);
        assert!(nc.items()[0].body.contains("[REDACTED]"));
        assert!(!nc.items()[0].body.contains("supersecret123"));
        for i in 0..45 {
            nc.push("app", format!("T{i}"), "msg", NotificationLevel::Info);
        }
        assert_eq!(nc.items().len(), MAX_NOTIFICATIONS);
        nc.do_not_disturb = true;
        assert_eq!(nc.unread_count(), 0);
        nc.clear();
        assert!(nc.items().is_empty());
    }

    #[test]
    fn quick_settings_clamping_and_profiles() {
        let mut qs = QuickSettingsState::default();
        qs.set_brightness(0);
        assert_eq!(qs.brightness_pct, 5);
        qs.set_brightness(250);
        assert_eq!(qs.brightness_pct, 100);
        qs.set_volume(-5);
        assert_eq!(qs.volume_pct, 0);
        assert!(!qs.set_power_profile("overclock"));
        assert!(qs.set_power_profile("powersave"));
        assert_eq!(qs.cycle_power_profile(), "balanced");
    }

    #[test]
    fn taskbar_focus_minimize_and_close() {
        let mut tb = TaskbarState::default();
        tb.open_or_focus("files", "Files");
        tb.open_or_focus("term", "Terminal");
        assert!(tb.entries()[1].active);
        assert!(!tb.entries()[0].active);
        assert!(tb.toggle_minimize("term"));
        assert!(tb.entries()[1].minimized);
        assert!(tb.close("term"));
        assert_eq!(tb.entries().len(), 1);
        assert!(tb.entries()[0].active);
    }
}
