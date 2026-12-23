//! Phase 14C touchscreen probe, coordinate transformation, and calibration state.
//!
//! Pure `std` Rust with zero `unsafe` code (`#![forbid(unsafe_code)]`-compatible)
//! and zero extra crate dependencies. Targets the Lenovo TB-X304L Goodix GT911
//! (`goodix,gt911` on `i2c@78b7000/touchscreen@5d`, native `800x1280` portrait)
//! as well as generic Linux `evdev` multitouch devices.

use std::fs::{self, OpenOptions};
use std::path::Path;
use std::time::Instant;

const PROC_INPUT_DEVICES_PATH: &str = "/proc/bus/input/devices";
const SYS_CLASS_INPUT_PATH: &str = "/sys/class/input";

/// Linux `EV_ABS` event type bit in `/proc/bus/input/devices` `B: EV=...`.
const EV_ABS_BIT: u32 = 0x03;

/// Linux `ABS_MT_POSITION_X` / `ABS_MT_POSITION_Y` bits in `B: ABS=...`.
const ABS_MT_POSITION_X_BIT: u32 = 0x35; // 53
const ABS_MT_POSITION_Y_BIT: u32 = 0x36; // 54

/// Linux `INPUT_PROP_DIRECT` bit in `B: PROP=...`.
const INPUT_PROP_DIRECT_BIT: u32 = 0x01;

/// Minimum elapsed time before recalculating `events_per_sec` in the sliding window.
const RATE_WINDOW_MIN_SECS: f32 = 0.25;

/// Number of calibration validation targets (TL, TR, BL, BR, Center).
pub const TARGET_COUNT: usize = 5;

/// Display rotation / orientation transform applied to touch coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TouchOrientation {
    #[default]
    Normal,
    Rotate90,
    Rotate180,
    Rotate270,
}

impl TouchOrientation {
    /// Human-readable label suitable for shell UI status indicators.
    pub fn label(self) -> &'static str {
        match self {
            Self::Normal => "0 deg (Normal)",
            Self::Rotate90 => "90 deg CW",
            Self::Rotate180 => "180 deg",
            Self::Rotate270 => "270 deg CW",
        }
    }

    /// Parses an orientation identifier (case-insensitive).
    pub fn from_str_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "normal" | "0" | "rotate0" | "none" => Some(Self::Normal),
            "rotate90" | "90" | "cw90" => Some(Self::Rotate90),
            "rotate180" | "180" | "inverted" => Some(Self::Rotate180),
            "rotate270" | "270" | "cw270" | "ccw90" => Some(Self::Rotate270),
            _ => None,
        }
    }
}

/// Metadata for a discovered Linux touchscreen `evdev` input device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TouchDeviceInfo {
    pub event_path: String,
    pub name: String,
    pub has_ev_abs: bool,
    pub has_mt_pos_x: bool,
    pub has_mt_pos_y: bool,
    pub is_goodix: bool,
    pub max_x: i32,
    pub max_y: i32,
    pub supports_multitouch: bool,
    pub readable: bool,
    pub note: String,
}

/// Result of probing host/device touchscreen input nodes without blocking or root.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TouchProbeResult {
    pub devices: Vec<TouchDeviceInfo>,
    pub primary: Option<TouchDeviceInfo>,
    pub status_label: String,
    pub error_reason: Option<String>,
}

/// State of a single multitouch contact slot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TouchPoint {
    pub slot: i32,
    pub x: i32,
    pub y: i32,
    pub active: bool,
}

/// Live touch diagnostic and 5-target (4 corners + center) validation state.
#[derive(Debug, Clone, PartialEq)]
pub struct TouchDiagnosticState {
    pub active_slots: Vec<TouchPoint>,
    pub last_x: i32,
    pub last_y: i32,
    pub event_count: u64,
    pub events_per_sec: f32,
    pub orientation: TouchOrientation,
    pub calibrated: bool,
    pub device_name: String,
    pub error_reason: Option<String>,
    /// Completion flags for `[top_left, top_right, bottom_left, bottom_right, center]`.
    pub targets_hit: [bool; TARGET_COUNT],
    window_start: Option<Instant>,
    window_events: u64,
}

impl Default for TouchDiagnosticState {
    fn default() -> Self {
        Self::new()
    }
}

impl TouchDiagnosticState {
    /// Creates an empty diagnostic state with default orientation.
    pub fn new() -> Self {
        Self {
            active_slots: Vec::new(),
            last_x: 0,
            last_y: 0,
            event_count: 0,
            events_per_sec: 0.0,
            orientation: TouchOrientation::Normal,
            calibrated: false,
            device_name: "Unknown".to_owned(),
            error_reason: None,
            targets_hit: [false; TARGET_COUNT],
            window_start: None,
            window_events: 0,
        }
    }

    /// Populates device identity and error status from a [`TouchProbeResult`].
    pub fn apply_probe(&mut self, probe: &TouchProbeResult) {
        if let Some(primary) = &probe.primary {
            self.device_name = primary.name.clone();
            self.error_reason = probe.error_reason.clone();
        } else {
            self.device_name = "None detected".to_owned();
            self.error_reason = probe
                .error_reason
                .clone()
                .or_else(|| Some("no touchscreen device found".to_owned()));
        }
    }

    /// Resets the 5 validation targets and calibration flag.
    pub fn reset_targets(&mut self) {
        self.targets_hit = [false; TARGET_COUNT];
        self.calibrated = false;
    }

    /// Returns how many multitouch slots are currently pressed.
    pub fn active_touch_count(&self) -> usize {
        self.active_slots.iter().filter(|pt| pt.active).count()
    }

    /// Returns how many of the 5 corner/center targets have been hit.
    pub fn targets_hit_count(&self) -> usize {
        self.targets_hit.iter().filter(|&&hit| hit).count()
    }

    /// Returns `true` when all 4 corners and the center target have been hit.
    pub fn all_targets_hit(&self) -> bool {
        self.targets_hit.iter().all(|&hit| hit)
    }

    /// Records a transformed touch event in screen pixel coordinates.
    ///
    /// Updates multitouch slot tracking, total event counter, windowed event rate,
    /// and the 5-target corner/center validation grid (only on active/down contacts).
    pub fn record_touch(
        &mut self,
        x: i32,
        y: i32,
        screen_w: i32,
        screen_h: i32,
        slot: i32,
        down: bool,
    ) {
        let clamped_x = if screen_w > 0 {
            x.clamp(0, screen_w - 1)
        } else {
            0
        };
        let clamped_y = if screen_h > 0 {
            y.clamp(0, screen_h - 1)
        } else {
            0
        };

        self.last_x = clamped_x;
        self.last_y = clamped_y;
        self.event_count = self.event_count.saturating_add(1);

        self.update_event_rate(Instant::now());

        if let Some(existing) = self.active_slots.iter_mut().find(|pt| pt.slot == slot) {
            existing.x = clamped_x;
            existing.y = clamped_y;
            existing.active = down;
        } else {
            self.active_slots.push(TouchPoint {
                slot,
                x: clamped_x,
                y: clamped_y,
                active: down,
            });
        }

        if down && screen_w > 0 && screen_h > 0 {
            self.check_targets(clamped_x, clamped_y, screen_w, screen_h);
        }
    }

    fn update_event_rate(&mut self, now: Instant) {
        match self.window_start {
            None => {
                self.window_start = Some(now);
                self.window_events = 1;
            }
            Some(start) => {
                self.window_events = self.window_events.saturating_add(1);
                let elapsed = now.saturating_duration_since(start).as_secs_f32();
                if elapsed >= RATE_WINDOW_MIN_SECS {
                    self.events_per_sec = self.window_events as f32 / elapsed;
                    self.window_start = Some(now);
                    self.window_events = 0;
                }
            }
        }
    }

    fn check_targets(&mut self, x: i32, y: i32, screen_w: i32, screen_h: i32) {
        let short_edge = screen_w.min(screen_h);
        let radius = (short_edge / 6).max(64);
        let radius_sq = i64::from(radius) * i64::from(radius);
        let inset = (short_edge / 16).max(16).min(radius / 2);

        let max_x = screen_w - 1;
        let max_y = screen_h - 1;
        let targets = [
            (inset.min(max_x), inset.min(max_y)),                     // 0: top-left
            ((max_x - inset).max(0), inset.min(max_y)),               // 1: top-right
            (inset.min(max_x), (max_y - inset).max(0)),               // 2: bottom-left
            ((max_x - inset).max(0), (max_y - inset).max(0)),         // 3: bottom-right
            (screen_w / 2, screen_h / 2),                             // 4: center
        ];

        for (idx, &(tx, ty)) in targets.iter().enumerate() {
            let dx = i64::from(x) - i64::from(tx);
            let dy = i64::from(y) - i64::from(ty);
            if dx * dx + dy * dy <= radius_sq {
                self.targets_hit[idx] = true;
            }
        }

        if self.all_targets_hit() {
            self.calibrated = true;
        }
    }
}

/// Maps raw touchscreen coordinates into clamped screen pixel coordinates.
///
/// Inversion flags (`invert_x`, `invert_y`) are applied in raw sensor space before
/// rotation (`orientation`). Invalid ranges (`max_x <= 0`, `max_y <= 0`,
/// `screen_w <= 0`, or `screen_h <= 0`) safely return `(0, 0)` without panicking.
#[allow(clippy::too_many_arguments)]
pub fn transform_coordinates(
    raw_x: i32,
    raw_y: i32,
    max_x: i32,
    max_y: i32,
    invert_x: bool,
    invert_y: bool,
    orientation: TouchOrientation,
    screen_w: i32,
    screen_h: i32,
) -> (i32, i32) {
    if max_x <= 0 || max_y <= 0 || screen_w <= 0 || screen_h <= 0 {
        return (0, 0);
    }

    let rx = raw_x.clamp(0, max_x);
    let ry = raw_y.clamp(0, max_y);

    let ix = if invert_x { max_x - rx } else { rx };
    let iy = if invert_y { max_y - ry } else { ry };

    let nx = f64::from(ix) / f64::from(max_x);
    let ny = f64::from(iy) / f64::from(max_y);

    let (sx, sy) = match orientation {
        TouchOrientation::Normal => (nx, ny),
        TouchOrientation::Rotate90 => (1.0 - ny, nx),
        TouchOrientation::Rotate180 => (1.0 - nx, 1.0 - ny),
        TouchOrientation::Rotate270 => (ny, 1.0 - nx),
    };

    let out_max_x = screen_w - 1;
    let out_max_y = screen_h - 1;
    let px = (sx * f64::from(out_max_x)).round() as i32;
    let py = (sy * f64::from(out_max_y)).round() as i32;

    (px.clamp(0, out_max_x), py.clamp(0, out_max_y))
}

/// Parses Linux `/proc/bus/input/devices` text and returns touchscreen candidates.
///
/// Rejects non-touch devices (such as `gpio-keys`, power buttons, or keyboards)
/// and entries missing an `event*` handler node.
pub fn parse_proc_input_devices(content: &str) -> Vec<TouchDeviceInfo> {
    let mut devices = Vec::new();
    let mut current = Vec::new();

    for line in content.lines() {
        if line.trim().is_empty() {
            if !current.is_empty() {
                if let Some(info) = parse_input_stanza(&current) {
                    devices.push(info);
                }
                current.clear();
            }
        } else {
            current.push(line);
        }
    }

    if !current.is_empty() {
        if let Some(info) = parse_input_stanza(&current) {
            devices.push(info);
        }
    }

    devices
}

/// Probes `/proc/bus/input/devices` and `/sys/class/input/event*` for touchscreens.
///
/// Does not require root and never blocks reading from `/dev/input/event*`.
/// Returns an explicit `error_reason` if input metadata is missing, unreadable,
/// contains no touchscreen device, or lacks read permission on the event node.
pub fn probe_touchscreen_devices() -> TouchProbeResult {
    let mut devices: Vec<TouchDeviceInfo> = Vec::new();
    let mut proc_error: Option<String> = None;

    match fs::read_to_string(PROC_INPUT_DEVICES_PATH) {
        Ok(content) => {
            devices = parse_proc_input_devices(&content);
        }
        Err(err) => {
            proc_error = Some(format!("cannot read {PROC_INPUT_DEVICES_PATH}: {err}"));
        }
    }

    let sys_devices = probe_sysfs_input_devices();
    for sys_dev in sys_devices {
        if let Some(existing) = devices
            .iter_mut()
            .find(|d| d.event_path == sys_dev.event_path)
        {
            if existing.name.is_empty() {
                existing.name = sys_dev.name;
            }
            existing.has_ev_abs |= sys_dev.has_ev_abs;
            existing.has_mt_pos_x |= sys_dev.has_mt_pos_x;
            existing.has_mt_pos_y |= sys_dev.has_mt_pos_y;
            existing.is_goodix |= sys_dev.is_goodix;
            existing.supports_multitouch =
                existing.has_ev_abs && existing.has_mt_pos_x && existing.has_mt_pos_y;
        } else {
            devices.push(sys_dev);
        }
    }

    for dev in &mut devices {
        dev.readable = check_event_node_readable(&dev.event_path);
        if !dev.readable && !dev.note.contains("not readable") {
            if !dev.note.is_empty() {
                dev.note.push_str("; ");
            }
            dev.note.push_str("event node not readable by current user");
        }
    }

    let primary = select_primary_touch(&devices);

    let (status_label, error_reason) = match (&primary, proc_error) {
        (Some(dev), _) if dev.readable && dev.supports_multitouch => {
            ("READY".to_owned(), None)
        }
        (Some(dev), _) if !dev.readable => (
            "PERMISSION DENIED".to_owned(),
            Some(format!(
                "touchscreen {} detected at {} but node is unreadable without input group/seat access",
                dev.name, dev.event_path
            )),
        ),
        (Some(dev), _) => (
            "LIMITED".to_owned(),
            Some(format!(
                "touchscreen {} detected at {} without full ABS_MT_POSITION_X/Y multitouch flags",
                dev.name, dev.event_path
            )),
        ),
        (None, Some(err)) => ("UNAVAILABLE".to_owned(), Some(err)),
        (None, None) => (
            "MISSING".to_owned(),
            Some("no touchscreen device found in /proc/bus/input/devices or /sys/class/input".to_owned()),
        ),
    };

    TouchProbeResult {
        devices,
        primary,
        status_label,
        error_reason,
    }
}

fn parse_input_stanza(lines: &[&str]) -> Option<TouchDeviceInfo> {
    let mut name = String::new();
    let mut event_name: Option<String> = None;
    let mut ev_hex = String::new();
    let mut abs_hex = String::new();
    let mut prop_hex = String::new();

    for line in lines {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("N: Name=") {
            name = rest.trim_matches('"').to_owned();
        } else if let Some(rest) = trimmed.strip_prefix("H: Handlers=") {
            for tok in rest.split_whitespace() {
                if is_valid_event_name(tok) {
                    event_name = Some(tok.to_owned());
                    break;
                }
            }
        } else if let Some(rest) = trimmed.strip_prefix("B: EV=") {
            ev_hex = rest.trim().to_owned();
        } else if let Some(rest) = trimmed.strip_prefix("B: ABS=") {
            abs_hex = rest.trim().to_owned();
        } else if let Some(rest) = trimmed.strip_prefix("B: PROP=") {
            prop_hex = rest.trim().to_owned();
        }
    }

    let event_name = event_name?;
    build_touch_device_info(event_name, name, &ev_hex, &abs_hex, &prop_hex)
}

fn probe_sysfs_input_devices() -> Vec<TouchDeviceInfo> {
    let mut found = Vec::new();
    let entries = match fs::read_dir(SYS_CLASS_INPUT_PATH) {
        Ok(rd) => rd,
        Err(_) => return found,
    };

    for entry in entries.flatten() {
        let file_name = entry.file_name();
        let Some(name_str) = file_name.to_str() else {
            continue;
        };
        if !is_valid_event_name(name_str) {
            continue;
        }
        let dev_dir = entry.path().join("device");
        let dev_name = fs::read_to_string(dev_dir.join("name"))
            .unwrap_or_default()
            .trim()
            .to_owned();
        let ev_hex = fs::read_to_string(dev_dir.join("capabilities").join("ev"))
            .unwrap_or_default()
            .trim()
            .to_owned();
        let abs_hex = fs::read_to_string(dev_dir.join("capabilities").join("abs"))
            .unwrap_or_default()
            .trim()
            .to_owned();
        let prop_hex = fs::read_to_string(dev_dir.join("properties"))
            .unwrap_or_default()
            .trim()
            .to_owned();

        if let Some(info) = build_touch_device_info(
            name_str.to_owned(),
            dev_name,
            &ev_hex,
            &abs_hex,
            &prop_hex,
        ) {
            found.push(info);
        }
    }

    found
}

fn build_touch_device_info(
    event_name: String,
    name: String,
    ev_hex: &str,
    abs_hex: &str,
    prop_hex: &str,
) -> Option<TouchDeviceInfo> {
    let has_ev_abs = parse_cap_bitmap(ev_hex, EV_ABS_BIT);
    let has_mt_pos_x = parse_cap_bitmap(abs_hex, ABS_MT_POSITION_X_BIT);
    let has_mt_pos_y = parse_cap_bitmap(abs_hex, ABS_MT_POSITION_Y_BIT);
    let has_direct_prop = parse_cap_bitmap(prop_hex, INPUT_PROP_DIRECT_BIT);

    let lower_name = name.to_ascii_lowercase();
    let is_goodix = lower_name.contains("goodix")
        || lower_name.contains("gt911")
        || lower_name.contains("gt9xx");

    let supports_multitouch = has_ev_abs && has_mt_pos_x && has_mt_pos_y;

    // Filter out keyboards, power buttons, gpio-keys, and other non-touch devices.
    if !(supports_multitouch || (is_goodix && has_ev_abs)) {
        return None;
    }

    let mut notes = Vec::new();
    if is_goodix {
        notes.push("goodix gt9xx candidate");
    }
    if has_direct_prop {
        notes.push("INPUT_PROP_DIRECT");
    }
    if supports_multitouch {
        notes.push("multitouch ABS_MT_POSITION_X/Y");
    } else {
        notes.push("missing ABS_MT_POSITION_X/Y");
    }
    notes.push("axis max unavailable without EVIOCGABS ioctl");

    Some(TouchDeviceInfo {
        event_path: format!("/dev/input/{event_name}"),
        name,
        has_ev_abs,
        has_mt_pos_x,
        has_mt_pos_y,
        is_goodix,
        max_x: 0,
        max_y: 0,
        supports_multitouch,
        readable: false,
        note: notes.join("; "),
    })
}

fn select_primary_touch(devices: &[TouchDeviceInfo]) -> Option<TouchDeviceInfo> {
    devices
        .iter()
        .find(|d| d.is_goodix && d.supports_multitouch)
        .or_else(|| devices.iter().find(|d| d.supports_multitouch))
        .or_else(|| devices.first())
        .cloned()
}

fn is_valid_event_name(token: &str) -> bool {
    match token.strip_prefix("event") {
        Some(digits) if !digits.is_empty() => digits.bytes().all(|b| b.is_ascii_digit()),
        _ => false,
    }
}

fn check_event_node_readable(event_path: &str) -> bool {
    let Some(suffix) = event_path.strip_prefix("/dev/input/") else {
        return false;
    };
    if !is_valid_event_name(suffix) {
        return false;
    }
    let path = Path::new(event_path);
    if !path.exists() {
        return false;
    }
    // Opening an evdev node does not block; drop handle immediately without reading.
    OpenOptions::new().read(true).open(path).is_ok()
}

/// Checks whether `bit` is set in a Linux kernel space-separated hex capability bitmap.
///
/// Linux prints bitmaps MSB-word-first with 64-bit words on 64-bit kernels and
/// 32-bit words on 32-bit kernels.
fn parse_cap_bitmap(hex_str: &str, bit: u32) -> bool {
    let words: Vec<&str> = hex_str.split_whitespace().collect();
    if words.is_empty() {
        return false;
    }
    let word_bits: u32 = if words.iter().any(|w| w.len() > 8) {
        64
    } else {
        32
    };
    let target_word_from_right = (bit / word_bits) as usize;
    let bit_in_word = bit % word_bits;

    if target_word_from_right >= words.len() {
        return false;
    }
    let word_str = words[words.len() - 1 - target_word_from_right];
    match u64::from_str_radix(word_str, 16) {
        Ok(val) => (val & (1u64 << bit_in_word)) != 0,
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_PROC_INPUT: &str = "\
I: Bus=0019 Vendor=0000 Product=0000 Version=0000
N: Name=\"gpio-keys\"
P: Phys=gpio-keys/input0
S: Sysfs=/devices/platform/gpio-keys/input/input0
H: Handlers=kbd event0
B: PROP=0
B: EV=3
B: KEY=8000000000000 0

I: Bus=0019 Vendor=0000 Product=0000 Version=0000
N: Name=\"pm8941_pwrkey\"
P: Phys=pm8941_pwrkey/input0
S: Sysfs=/devices/platform/soc@0/200f000.spmi/spmi-0/0-00/200f000.spmi:pmic@0:pon@800/200f000.spmi:pmic@0:pon@800:pwrkey/input/input1
H: Handlers=kbd event1
B: PROP=0
B: EV=3
B: KEY=10000000000000 0

I: Bus=0018 Vendor=0416 Product=038f Version=1060
N: Name=\"Goodix Capacitive TouchScreen\"
P: Phys=input/ts
S: Sysfs=/devices/platform/soc@0/78b7000.i2c/i2c-0/0-005d/input/input2
H: Handlers=event2
B: PROP=2
B: EV=b
B: KEY=400 0 0 0 0 0
B: ABS=261800000000003

I: Bus=0018 Vendor=1234 Product=5678 Version=0100
N: Name=\"Generic Multitouch Panel\"
P: Phys=input/mt
H: Handlers=event3
B: PROP=2
B: EV=b
B: ABS=600000 3

I: Bus=0018 Vendor=1234 Product=9999 Version=0100
N: Name=\"Goodix Missing Handler\"
P: Phys=input/nohandler
B: EV=b
B: ABS=261800000000003
";

    #[test]
    fn parses_goodix_gt911_and_generic_multitouch_and_rejects_non_touch() {
        let devices = parse_proc_input_devices(SAMPLE_PROC_INPUT);
        assert_eq!(devices.len(), 2, "only touch devices with event handlers should remain");

        let goodix = &devices[0];
        assert_eq!(goodix.name, "Goodix Capacitive TouchScreen");
        assert_eq!(goodix.event_path, "/dev/input/event2");
        assert!(goodix.has_ev_abs);
        assert!(goodix.has_mt_pos_x);
        assert!(goodix.has_mt_pos_y);
        assert!(goodix.is_goodix);
        assert!(goodix.supports_multitouch);
        assert_eq!(goodix.max_x, 0);
        assert_eq!(goodix.max_y, 0);
        assert!(goodix.note.contains("INPUT_PROP_DIRECT"));

        let generic = &devices[1];
        assert_eq!(generic.name, "Generic Multitouch Panel");
        assert_eq!(generic.event_path, "/dev/input/event3");
        assert!(!generic.is_goodix);
        assert!(generic.supports_multitouch);

        let primary = select_primary_touch(&devices).expect("primary should be selected");
        assert_eq!(primary.event_path, "/dev/input/event2");
    }

    #[test]
    fn rejects_power_button_and_gpio_keys_only_input() {
        let only_buttons = "\
I: Bus=0019 Vendor=0000 Product=0000 Version=0000
N: Name=\"gpio-keys\"
H: Handlers=kbd event0
B: EV=3
B: KEY=8000000000000 0

I: Bus=0019 Vendor=0000 Product=0000 Version=0000
N: Name=\"pm8941_pwrkey\"
H: Handlers=kbd event1
B: EV=3
B: KEY=10000000000000 0
";
        let devices = parse_proc_input_devices(only_buttons);
        assert!(devices.is_empty());
    }

    #[test]
    fn empty_input_returns_empty_list_and_diagnostic_error() {
        let devices = parse_proc_input_devices("");
        assert!(devices.is_empty());

        let empty_probe = TouchProbeResult {
            devices,
            primary: None,
            status_label: "MISSING".to_owned(),
            error_reason: Some("no touchscreen device found".to_owned()),
        };
        let mut diag = TouchDiagnosticState::new();
        diag.apply_probe(&empty_probe);
        assert_eq!(diag.device_name, "None detected");
        assert_eq!(
            diag.error_reason.as_deref(),
            Some("no touchscreen device found")
        );
    }

    #[test]
    fn orientation_parsing_and_labels() {
        assert_eq!(
            TouchOrientation::from_str_name("normal"),
            Some(TouchOrientation::Normal)
        );
        assert_eq!(
            TouchOrientation::from_str_name("90"),
            Some(TouchOrientation::Rotate90)
        );
        assert_eq!(
            TouchOrientation::from_str_name("Rotate180"),
            Some(TouchOrientation::Rotate180)
        );
        assert_eq!(
            TouchOrientation::from_str_name("270"),
            Some(TouchOrientation::Rotate270)
        );
        assert_eq!(TouchOrientation::from_str_name("invalid"), None);
        assert_eq!(TouchOrientation::Rotate270.label(), "270 deg CW");
    }

    #[test]
    fn transform_coordinates_all_orientations_invert_clamp_and_zero_guard() {
        // Zero / negative range guard.
        assert_eq!(
            transform_coordinates(100, 100, 0, 1279, false, false, TouchOrientation::Normal, 800, 1280),
            (0, 0)
        );
        assert_eq!(
            transform_coordinates(100, 100, 799, 0, false, false, TouchOrientation::Normal, 800, 1280),
            (0, 0)
        );
        assert_eq!(
            transform_coordinates(100, 100, 799, 1279, false, false, TouchOrientation::Normal, 0, 800),
            (0, 0)
        );

        // Normal (no inversion) + out-of-range clamping.
        assert_eq!(
            transform_coordinates(-50, 9999, 799, 1279, false, false, TouchOrientation::Normal, 800, 1280),
            (0, 1279)
        );

        // Invert X and Y.
        assert_eq!(
            transform_coordinates(0, 0, 799, 1279, true, true, TouchOrientation::Normal, 800, 1280),
            (799, 1279)
        );

        // Rotate90: portrait top-left (0, 0) -> landscape top-right (1279, 0),
        // portrait bottom-left (0, 1279) -> landscape top-left (0, 0).
        assert_eq!(
            transform_coordinates(0, 0, 799, 1279, false, false, TouchOrientation::Rotate90, 1280, 800),
            (1279, 0)
        );
        assert_eq!(
            transform_coordinates(0, 1279, 799, 1279, false, false, TouchOrientation::Rotate90, 1280, 800),
            (0, 0)
        );

        // Rotate180: (0, 0) -> (799, 1279).
        assert_eq!(
            transform_coordinates(0, 0, 799, 1279, false, false, TouchOrientation::Rotate180, 800, 1280),
            (799, 1279)
        );

        // Rotate270: portrait top-right (799, 0) -> landscape top-left (0, 0),
        // portrait top-left (0, 0) -> landscape bottom-left (0, 799).
        assert_eq!(
            transform_coordinates(799, 0, 799, 1279, false, false, TouchOrientation::Rotate270, 1280, 800),
            (0, 0)
        );
        assert_eq!(
            transform_coordinates(0, 0, 799, 1279, false, false, TouchOrientation::Rotate270, 1280, 800),
            (0, 799)
        );
    }

    #[test]
    fn multitouch_slot_tracking_and_event_count() {
        let mut state = TouchDiagnosticState::new();
        assert_eq!(state.active_touch_count(), 0);
        assert_eq!(state.event_count, 0);

        state.record_touch(100, 120, 1280, 800, 0, true);
        state.record_touch(900, 500, 1280, 800, 1, true);
        assert_eq!(state.active_touch_count(), 2);
        assert_eq!(state.event_count, 2);
        assert_eq!(state.last_x, 900);
        assert_eq!(state.last_y, 500);

        // Release slot 0.
        state.record_touch(100, 120, 1280, 800, 0, false);
        assert_eq!(state.active_touch_count(), 1);
        assert_eq!(state.event_count, 3);

        // Release slot 1.
        state.record_touch(900, 500, 1280, 800, 1, false);
        assert_eq!(state.active_touch_count(), 0);
        assert_eq!(state.event_count, 4);
    }

    #[test]
    fn five_target_corner_and_center_validation_completes() {
        let mut state = TouchDiagnosticState::new();
        let w = 1280;
        let h = 800;

        // Off-target tap should not mark any corner or center.
        state.record_touch(w / 3, h / 2, w, h, 0, true);
        assert_eq!(state.targets_hit_count(), 0);
        assert!(!state.calibrated);

        // Release on a corner must not falsely complete the target.
        state.record_touch(0, 0, w, h, 0, false);
        assert_eq!(state.targets_hit_count(), 0);

        // Tap TL, TR, BL, BR, Center.
        state.record_touch(10, 10, w, h, 0, true);
        assert!(state.targets_hit[0]);
        state.record_touch(w - 10, 10, w, h, 0, true);
        assert!(state.targets_hit[1]);
        state.record_touch(10, h - 10, w, h, 0, true);
        assert!(state.targets_hit[2]);
        state.record_touch(w - 10, h - 10, w, h, 0, true);
        assert!(state.targets_hit[3]);
        assert!(!state.calibrated);

        state.record_touch(w / 2, h / 2, w, h, 0, true);
        assert!(state.targets_hit[4]);
        assert_eq!(state.targets_hit_count(), 5);
        assert!(state.all_targets_hit());
        assert!(state.calibrated);

        state.reset_targets();
        assert_eq!(state.targets_hit_count(), 0);
        assert!(!state.calibrated);
    }
}
