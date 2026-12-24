//! CyberDeck OS Phase 15 — Zorin-Inspired Wallpaper Desktop (`cyberdeck-desktop`).
//!
//! Replaces the Phase 14 dashboard grid under Labwc. Discovers real installed
//! XDG `.desktop` apps, probes real hardware presence (marking missing Wi-Fi,
//! Bluetooth, audio, or battery as `N/A`/`Unavailable`), and reuses Phase 14
//! backend helpers without duplicating service logic.

use cyberdeck_shell::desktop::{
    DesktopLayout, NotificationCenter, NotificationLevel, QuickSettingsState, ThemeMode,
};
use cyberdeck_shell::launcher::default_app_specs;
use cyberdeck_shell::xdg_apps::{default_xdg_app_dirs, discover_xdg_apps, DesktopAppEntry};
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::fs;
use std::path::Path;
use std::process::{Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::{Arc, Mutex};

slint::include_modules!();

const ACCENTS: [&str; 4] = ["blue", "teal", "indigo", "emerald"];
const ROTATIONS: [&str; 4] = ["0°", "90°", "180°", "270°"];

#[derive(Default)]
struct DesktopArgs {
    layout: Option<DesktopLayout>,
    dark: Option<bool>,
    open_menu: bool,
    open_quick: bool,
    open_notif: bool,
    open_calendar: bool,
    external_taskbar: bool,
}

fn parse_args() -> DesktopArgs {
    let mut out = DesktopArgs::default();
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--layout" => {
                if let Some(v) = it.next() {
                    out.layout = DesktopLayout::parse(&v);
                }
            }
            "--theme" => {
                if let Some(v) = it.next() {
                    out.dark = match v.to_ascii_lowercase().as_str() {
                        "dark" => Some(true),
                        "light" => Some(false),
                        _ => None,
                    };
                }
            }
            "--open-menu" => out.open_menu = true,
            "--open-quick" => out.open_quick = true,
            "--open-notif" => out.open_notif = true,
            "--open-calendar" => out.open_calendar = true,
            "--external-taskbar" => out.external_taskbar = true,
            _ => {}
        }
    }
    out
}

fn probe_hw_present() -> (bool, bool, bool, String) {
    let wifi = fs::read_dir("/sys/class/net")
        .ok()
        .map(|rd| {
            rd.flatten().any(|e| {
                let n = e.file_name().to_string_lossy().to_string();
                n.starts_with("wl") || Path::new("/sys/class/net").join(&n).join("wireless").is_dir()
            })
        })
        .unwrap_or(false);
    let bt = fs::read_dir("/sys/class/bluetooth")
        .ok()
        .map(|rd| rd.flatten().next().is_some())
        .unwrap_or(false);
    let audio = fs::read_dir("/dev/snd")
        .ok()
        .map(|rd| {
            rd.flatten()
                .any(|e| e.file_name().to_string_lossy().starts_with("pcm"))
        })
        .unwrap_or(false);
    let battery = fs::read_dir("/sys/class/power_supply")
        .ok()
        .and_then(|rd| {
            for e in rd.flatten() {
                let p = e.path();
                if let Ok(t) = fs::read_to_string(p.join("type")) {
                    if t.trim() == "Battery" {
                        if let Ok(c) = fs::read_to_string(p.join("capacity")) {
                            return Some(format!("{}%", c.trim()));
                        }
                    }
                }
            }
            None
        })
        .unwrap_or_else(|| "N/A".to_owned());
    (wifi, bt, audio, battery)
}

fn icon_for_app(id: &str, name: &str) -> &'static str {
    let k = format!("{id} {name}").to_ascii_lowercase();
    if k.contains("file") { "files" }
    else if k.contains("term") || k.contains("foot") { "terminal" }
    else if k.contains("setting") { "settings" }
    else if k.contains("netsurf") || k.contains("browser") || k.contains("web") { "browser" }
    else if k.contains("nano") || k.contains("edit") || k.contains("note") { "editor" }
    else if k.contains("net") || k.contains("wifi") { "wifi" }
    else if k.contains("diag") || k.contains("monitor") { "monitor" }
    else { "apps" }
}

fn load_menu_catalog() -> (Vec<DesktopAppEntry>, Vec<AppEntryData>) {
    let xdg = discover_xdg_apps(&default_xdg_app_dirs());
    if !xdg.is_empty() {
        let rows = xdg
            .iter()
            .map(|e| AppEntryData {
                id: SharedString::from(e.id.as_str()),
                slot_label: SharedString::from(""),
                name: SharedString::from(e.name.as_str()),
                subtitle: SharedString::from(e.comment.as_str()),
                availability_label: SharedString::from("Installed"),
                is_available: true,
                is_optional: false,
                command_summary: SharedString::from(e.exec_program.as_str()),
                status_detail: SharedString::from(""),
                category: SharedString::from(e.category.as_str()),
                icon_kind: SharedString::from(icon_for_app(&e.id, &e.name)),
            })
            .collect();
        return (xdg, rows);
    }
    let rows = default_app_specs()
        .into_iter()
        .map(|s| AppEntryData {
            id: SharedString::from(s.id),
            slot_label: SharedString::from(""),
            name: SharedString::from(s.name),
            subtitle: SharedString::from(s.subtitle),
            availability_label: SharedString::from(if s.is_optional { "Optional" } else { "Available" }),
            is_available: !s.is_optional,
            is_optional: s.is_optional,
            command_summary: SharedString::from(""),
            status_detail: SharedString::from(""),
            category: SharedString::from(s.category),
            icon_kind: SharedString::from(icon_for_app(s.id, s.name)),
        })
        .collect();
    (Vec::new(), rows)
}

fn filter_rows(all_rows: &[AppEntryData], category: &str, query: &str) -> Vec<AppEntryData> {
    let q = query.trim().to_ascii_lowercase();
    all_rows
        .iter()
        .filter(|r| category.eq_ignore_ascii_case("all") || r.category.as_str().eq_ignore_ascii_case(category))
        .filter(|r| q.is_empty() || r.name.as_str().to_ascii_lowercase().contains(&q) || r.subtitle.as_str().to_ascii_lowercase().contains(&q))
        .cloned()
        .collect()
}

fn sync_notifications(ui: &ZorinDesktopShell, nc: &NotificationCenter) {
    let rows: Vec<NotificationRowData> = nc
        .items()
        .iter()
        .map(|n| NotificationRowData {
            id: n.id as i32,
            app: SharedString::from(n.app.as_str()),
            title: SharedString::from(n.title.as_str()),
            body: SharedString::from(n.body.as_str()),
            level: SharedString::from(match n.level {
                NotificationLevel::Info => "info",
                NotificationLevel::Warning => "warning",
                NotificationLevel::Error => "error",
            }),
        })
        .collect();
    ui.set_notifications(ModelRc::from(Rc::new(VecModel::from(rows))));
    ui.set_unread_count(nc.unread_count() as i32);
}

fn sync_quick_settings(ui: &ZorinDesktopShell, qs: &QuickSettingsState) {
    ui.set_wifi_on(qs.wifi_enabled);
    ui.set_bt_on(qs.bluetooth_enabled);
    ui.set_brightness_pct(qs.brightness_pct as i32);
    ui.set_volume_pct(qs.volume_pct as i32);
    ui.set_power_profile(SharedString::from(qs.power_profile.as_str()));
    ui.set_layout_mode(SharedString::from(qs.layout.as_str()));
    ui.global::<Theme>().set_dark_mode(qs.theme.is_dark());
    ui.global::<Theme>().set_layout_mode(SharedString::from(qs.layout.as_str()));
}

fn spawn_detached(prog: &str, args: &[&str]) {
    let _ = Command::new(prog)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
}

fn main() -> ExitCode {
    let args = parse_args();
    let Ok(ui) = ZorinDesktopShell::new() else {
        eprintln!("cyberdeck-desktop: failed to initialize Slint window");
        return ExitCode::FAILURE;
    };

    let (hw_wifi, hw_bt, hw_audio, batt_text) = probe_hw_present();
    ui.set_hw_wifi_present(hw_wifi);
    ui.set_hw_bt_present(hw_bt);
    ui.set_hw_audio_present(hw_audio);
    ui.set_battery_text(SharedString::from(batt_text));

    let qs = Arc::new(Mutex::new(QuickSettingsState::default()));
    let nc = Arc::new(Mutex::new(NotificationCenter::new()));
    let accent_idx = Arc::new(Mutex::new(0usize));
    let rot_idx = Arc::new(Mutex::new(0usize));
    let active_cat = Arc::new(Mutex::new("All".to_owned()));
    let search_q = Arc::new(Mutex::new(String::new()));
    let (xdg_entries, all_rows) = load_menu_catalog();
    let xdg_entries = Arc::new(xdg_entries);
    let all_rows = Arc::new(all_rows);

    {
        let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(l) = args.layout { g.layout = l; }
        if let Some(dark) = args.dark { g.theme = if dark { ThemeMode::Dark } else { ThemeMode::Light }; }
        sync_quick_settings(&ui, &g);
    }
    {
        let mut n = nc.lock().unwrap_or_else(|e| e.into_inner());
        n.push(
            "CyberDeck OS",
            "Zorin Desktop Active",
            "Labwc window management with software-renderer fallback.",
            NotificationLevel::Info,
        );
        sync_notifications(&ui, &n);
    }
    ui.set_apps(ModelRc::from(Rc::new(VecModel::from(all_rows.as_ref().clone()))));
    ui.set_menu_open(args.open_menu);
    ui.set_quick_open(args.open_quick);
    ui.set_notif_open(args.open_notif);
    ui.set_calendar_open(args.open_calendar);
    ui.set_external_taskbar(args.external_taskbar);

    {
        let xdg_entries = Arc::clone(&xdg_entries);
        ui.on_launch_app(move |app_id| {
            let id = app_id.as_str();
            if let Some(entry) = xdg_entries.iter().find(|e| e.id == id) {
                let mut cmd = if entry.is_terminal {
                    let mut c = Command::new("foot");
                    c.arg(&entry.exec_program);
                    c
                } else {
                    Command::new(&entry.exec_program)
                };
                cmd.args(&entry.exec_args)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null());
                let _ = cmd.spawn();
                return;
            }
            match id {
                "browser" => spawn_detached("netsurf-gtk", &[]),
                "editor" => spawn_detached("foot", &["nano"]),
                "files" | "terminal" | "settings" | "network" | "diagnostics" | "gaming" => {
                    spawn_detached("cyberdeck-shell", &["--view", id]);
                }
                _ => spawn_detached("cyberdeck-shell", &["--view", "overview"]),
            }
        });
    }
    {
        let w = ui.as_weak();
        let all_rows = Arc::clone(&all_rows);
        let active_cat = Arc::clone(&active_cat);
        let search_q = Arc::clone(&search_q);
        ui.on_category_selected(move |cat| {
            if let Some(ui) = w.upgrade() {
                *active_cat.lock().unwrap_or_else(|e| e.into_inner()) = cat.to_string();
                let q = search_q.lock().unwrap_or_else(|e| e.into_inner()).clone();
                ui.set_active_category(cat);
                let filtered = filter_rows(&all_rows, &active_cat.lock().unwrap_or_else(|e| e.into_inner()), &q);
                ui.set_apps(ModelRc::from(Rc::new(VecModel::from(filtered))));
            }
        });
    }
    {
        let w = ui.as_weak();
        let all_rows = Arc::clone(&all_rows);
        let active_cat = Arc::clone(&active_cat);
        let search_q = Arc::clone(&search_q);
        ui.on_search_changed(move |q| {
            if let Some(ui) = w.upgrade() {
                *search_q.lock().unwrap_or_else(|e| e.into_inner()) = q.to_string();
                let cat = active_cat.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let filtered = filter_rows(&all_rows, &cat, q.as_str());
                ui.set_apps(ModelRc::from(Rc::new(VecModel::from(filtered))));
            }
        });
    }
    {
        let w = ui.as_weak();
        let accent_idx = Arc::clone(&accent_idx);
        ui.on_cycle_accent(move || {
            if let Some(ui) = w.upgrade() {
                let mut i = accent_idx.lock().unwrap_or_else(|e| e.into_inner());
                *i = (*i + 1) % ACCENTS.len();
                ui.global::<Theme>().set_accent_name(SharedString::from(ACCENTS[*i]));
            }
        });
    }
    {
        let w = ui.as_weak();
        let rot_idx = Arc::clone(&rot_idx);
        ui.on_cycle_rotation(move || {
            if let Some(ui) = w.upgrade() {
                let mut i = rot_idx.lock().unwrap_or_else(|e| e.into_inner());
                *i = (*i + 1) % ROTATIONS.len();
                ui.set_rotation_label(SharedString::from(ROTATIONS[*i]));
                let deg = ["normal", "90", "180", "270"][*i];
                spawn_detached("wlr-randr", &["--output", "DSI-1", "--transform", deg]);
            }
        });
    }
    ui.on_show_desktop(|| {
        spawn_detached("sh", &["-c", "true"]);
    });
    ui.on_toggle_keyboard(|| {
        spawn_detached("pkill", &["-USR1", "wvkbd-mobintl"]);
    });
    ui.on_lock_requested(|| {
        spawn_detached("cyberdeck-firstboot", &["--lock"]);
    });
    ui.on_power_requested(|action| match action.as_str() {
        "poweroff" => spawn_detached("systemctl", &["poweroff"]),
        "reboot" => spawn_detached("systemctl", &["reboot"]),
        _ => {}
    });
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_toggle_theme(move || {
            if let Some(ui) = w.upgrade() {
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                g.theme = g.theme.toggle();
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_cycle_layout(move || {
            if let Some(ui) = w.upgrade() {
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                g.layout = g.layout.next();
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_toggle_wifi(move || {
            if let Some(ui) = w.upgrade() {
                if !ui.get_hw_wifi_present() { return; }
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                g.wifi_enabled = !g.wifi_enabled;
                spawn_detached("nmcli", &["radio", "wifi", if g.wifi_enabled { "on" } else { "off" }]);
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_toggle_bt(move || {
            if let Some(ui) = w.upgrade() {
                if !ui.get_hw_bt_present() { return; }
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                g.bluetooth_enabled = !g.bluetooth_enabled;
                spawn_detached("bluetoothctl", &["power", if g.bluetooth_enabled { "on" } else { "off" }]);
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let nc = Arc::clone(&nc);
        ui.on_toggle_dnd(move || {
            if let Some(ui) = w.upgrade() {
                let mut n = nc.lock().unwrap_or_else(|e| e.into_inner());
                n.do_not_disturb = !n.do_not_disturb;
                ui.set_dnd_on(n.do_not_disturb);
                sync_notifications(&ui, &n);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_adjust_brightness(move |delta| {
            if let Some(ui) = w.upgrade() {
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                let next = g.brightness_pct as i32 + delta;
                g.set_brightness(next);
                let val = g.brightness_pct.to_string();
                spawn_detached("/usr/local/bin/cyberdeck-power-helper", &["set-brightness", &val]);
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_adjust_volume(move |delta| {
            if let Some(ui) = w.upgrade() {
                if !ui.get_hw_audio_present() { return; }
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                let next = g.volume_pct as i32 + delta;
                g.set_volume(next);
                let val = format!("{}%", g.volume_pct);
                spawn_detached("wpctl", &["set-volume", "@DEFAULT_AUDIO_SINK@", &val]);
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_cycle_power_profile(move || {
            if let Some(ui) = w.upgrade() {
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                let p = g.cycle_power_profile().to_owned();
                spawn_detached("/usr/local/bin/cyberdeck-power-helper", &["set-profile", &p]);
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let nc = Arc::clone(&nc);
        ui.on_dismiss_notification(move |id| {
            if let Some(ui) = w.upgrade() {
                let mut n = nc.lock().unwrap_or_else(|e| e.into_inner());
                n.dismiss(id as u64);
                sync_notifications(&ui, &n);
            }
        });
    }
    {
        let w = ui.as_weak();
        let nc = Arc::clone(&nc);
        ui.on_clear_notifications(move || {
            if let Some(ui) = w.upgrade() {
                let mut n = nc.lock().unwrap_or_else(|e| e.into_inner());
                n.clear();
                sync_notifications(&ui, &n);
            }
        });
    }

    if ui.run().is_err() {
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
