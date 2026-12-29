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
use cyberdeck_shell::personalization::{self, Personalization};
use cyberdeck_shell::xdg_apps::{default_xdg_app_dirs, discover_xdg_apps, DesktopAppEntry};
use slint::{ComponentHandle, Model, ModelRc, SharedString, VecModel};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

slint::include_modules!();

const ACCENTS: [&str; 4] = ["blue", "teal", "indigo", "emerald"];

#[derive(Default)]
struct DesktopArgs {
    layout: Option<DesktopLayout>,
    dark: Option<bool>,
    open_menu: bool,
    open_quick: bool,
    open_notif: bool,
    open_calendar: bool,
    external_taskbar: bool,
    headless_smoke: Option<PathBuf>,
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
            "--headless-smoke" => out.headless_smoke = it.next().map(PathBuf::from),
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

fn command_text(program: &str, args: &[&str]) -> Option<String> {
    Command::new(program).args(args).output().ok().filter(|o| o.status.success())
        .and_then(|o| String::from_utf8(o.stdout).ok())
}
fn wifi_state() -> Option<bool> {
    match command_text("nmcli", &["radio", "wifi"])?.trim() { "enabled" => Some(true), "disabled" => Some(false), _ => None }
}
fn bluetooth_state() -> Option<bool> {
    let raw = command_text("bluetoothctl", &["show"])?;
    raw.lines().find_map(|l| match l.trim() { "Powered: yes" => Some(true), "Powered: no" => Some(false), _ => None })
}
fn brightness_state() -> Option<i32> {
    fs::read_dir("/sys/class/backlight").ok()?.flatten().find_map(|e| {
        let current: u64 = fs::read_to_string(e.path().join("brightness")).ok()?.trim().parse().ok()?;
        let max: u64 = fs::read_to_string(e.path().join("max_brightness")).ok()?.trim().parse().ok()?;
        (max > 0).then(|| (current.saturating_mul(100) / max).min(100) as i32)
    })
}
fn volume_state() -> Option<i32> {
    let raw = command_text("wpctl", &["get-volume", "@DEFAULT_AUDIO_SINK@"])?;
    let value: f64 = raw.split_whitespace().nth(1)?.parse().ok()?;
    value.is_finite().then(|| (value * 100.0).round().clamp(0.0, 100.0) as i32)
}

fn icon_for_app(id: &str, name: &str) -> &'static str {
    let k = format!("{id} {name}").to_ascii_lowercase();
    if k.contains("file") { "files" }
    else if k.contains("term") || k.contains("foot") { "terminal" }
    else if k.contains("setting") { "settings" }
    else if k.contains("netsurf") || k.contains("browser") || k.contains("web") { "browser" }
    else if k.contains("nano") || k.contains("edit") || k.contains("note") { "editor" }
    else if k.contains("net") || k.contains("wifi") { "wifi" }
    else if k.contains("calc") { "calculator" }
    else if k.contains("image") || k.contains("photo") || k.contains("graphic") || k.contains("gimp") || k.contains("inkscape") { "image" }
    else if k.contains("music") || k.contains("audio") || k.contains("video") { "media" }
    else if k.contains("pdf") || k.contains("document") || k.contains("zathura") { "document" }
    else if k.contains("diag") || k.contains("monitor") { "monitor" }
    else { "apps" }
}

fn executable_available(program: &str) -> bool {
    let path = Path::new(program);
    if path.is_absolute() { return path.is_file(); }
    std::env::var_os("PATH").map(|paths| std::env::split_paths(&paths).any(|dir| dir.join(program).is_file())).unwrap_or(false)
}
fn xdg_available(entry: &DesktopAppEntry) -> bool {
    executable_available(&entry.exec_program) && (!entry.is_terminal || executable_available("foot"))
}
fn builtin_available(id: &str) -> bool {
    let program = match id {
        "browser" => "netsurf-gtk",
        "editor" => return executable_available("nano") && executable_available("foot"),
        "terminal" => "foot",
        "wifi-connect" => return executable_available("foot") && executable_available("nmtui-connect"),
        "system-overview" => "cyberdeck-shell",
        "files" | "settings" | "network" | "gaming" => "cyberdeck-shell",
        _ => return false,
    };
    executable_available(program)
}

fn update_clock(ui: &ZorinDesktopShell) {
    let out = Command::new("date").arg("+%H:%M|%b %d").output();
    if let Ok(out) = out {
        if out.status.success() {
            let raw = String::from_utf8_lossy(&out.stdout);
            if let Some((clock, day)) = raw.trim().split_once('|') {
                ui.set_clock_text(SharedString::from(clock));
                ui.set_date_text(SharedString::from(day));
                return;
            }
        }
    }
    ui.set_clock_text(SharedString::from("—"));
    ui.set_date_text(SharedString::from("Date unavailable"));
}

fn load_menu_catalog() -> (Vec<DesktopAppEntry>, Vec<AppEntryData>) {
    let xdg = discover_xdg_apps(&default_xdg_app_dirs());
    let mut rows: Vec<AppEntryData> = xdg
            .iter()
            .map(|e| AppEntryData {
                id: SharedString::from(e.id.as_str()),
                slot_label: SharedString::from(""),
                name: SharedString::from(e.name.as_str()),
                subtitle: SharedString::from(e.comment.as_str()),
                availability_label: SharedString::from(if xdg_available(e) { "Installed" } else { "Unavailable" }),
                is_available: xdg_available(e),
                is_optional: false,
                command_summary: SharedString::from(e.exec_program.as_str()),
                status_detail: SharedString::from(""),
                category: SharedString::from(e.category.as_str()),
                icon_kind: SharedString::from(icon_for_app(&e.id, &e.name)),
            })
            .collect();
    let builtins = default_app_specs()
        .into_iter()
        .filter(|s| !rows.iter().any(|r| r.id.as_str() == s.id))
        .map(|s| AppEntryData {
            id: SharedString::from(s.id),
            slot_label: SharedString::from(""),
            name: SharedString::from(s.name),
            subtitle: SharedString::from(s.subtitle),
            availability_label: SharedString::from(if builtin_available(s.id) { "Installed" } else { "Unavailable" }),
            is_available: builtin_available(s.id),
            is_optional: s.is_optional,
            command_summary: SharedString::from(""),
            status_detail: SharedString::from(""),
            category: SharedString::from(if s.category == "core" { "System" } else { "Utilities" }),
            icon_kind: SharedString::from(icon_for_app(s.id, s.name)),
        })
        .collect::<Vec<_>>();
    rows.extend(builtins);
    for (id, name, subtitle, category, icon) in [
        ("browser", "Web Browser", "Lightweight Debian browser", "Internet", "browser"),
        ("editor", "Text Editor", "Edit local text files", "Utilities", "editor"),
        ("wifi-connect", "Connect Network", "NetworkManager connection setup", "Internet", "wifi"),
        ("system-overview", "System Overview", "Live hardware and service information", "System", "monitor"),
    ] {
        if !rows.iter().any(|row| row.id.as_str() == id) {
            let available = builtin_available(id);
            rows.push(AppEntryData { id: id.into(), name: name.into(), subtitle: subtitle.into(), category: category.into(), icon_kind: icon.into(), is_available: available, availability_label: if available { "Installed".into() } else { "Unavailable".into() }, ..Default::default() });
        }
    }
    (xdg, rows)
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

fn spawn_detached(prog: &str, args: &[&str]) -> bool {
    Command::new(prog)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn().is_ok()
}

fn consume_panel_action(path: &Path) -> Option<String> {
    let metadata = fs::symlink_metadata(path).ok()?;
    if !metadata.is_file() || metadata.len() > 32 { return None; }
    let raw = fs::read_to_string(path).ok()?;
    fs::remove_file(path).ok()?;
    match raw.trim() { "home" | "apps" | "controls" | "notices" => Some(raw.trim().to_owned()), _ => None }
}
fn apply_panel_action(ui: &ZorinDesktopShell, action: &str) {
    ui.set_menu_open(action == "apps");
    ui.set_quick_open(action == "controls");
    ui.set_notif_open(action == "notices");
    ui.set_calendar_open(false);
    ui.set_pending_power(SharedString::from(""));
    ui.set_about_open(false);
}

fn mako_dnd_state() -> Option<bool> {
    let raw = command_text("makoctl", &["mode"])?;
    Some(raw.lines().any(|line| line.trim() == "do-not-disturb"))
}

fn screenshot_path(home: &Path) -> Result<PathBuf, String> {
    let dir = cyberdeck_shell::files::validate_managed_subpath(home, "Pictures/CyberspaceOS").map_err(|e| e.to_string())?;
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_err(|e| e.to_string())?;
    Ok(dir.join(format!("Screenshot-{}-{:09}.png", now.as_secs(), now.subsec_nanos())))
}

fn refresh_about(ui: &ZorinDesktopShell, preview: bool) {
    ui.set_system_architecture(SharedString::from(std::env::consts::ARCH));
    ui.set_system_kernel(SharedString::from(command_text("uname", &["-r"]).map(|v| v.trim().to_owned()).unwrap_or_else(|| "Unavailable".to_owned())));
    let model = fs::read("/proc/device-tree/model").ok().map(|b| String::from_utf8_lossy(&b).trim_matches(char::from(0)).trim().to_owned()).filter(|s| !s.is_empty()).unwrap_or_else(|| "Generic Linux host / model unavailable".to_owned());
    ui.set_system_device(SharedString::from(model));
    let session = if preview { "Native cloud software-render preview" } else if fs::read_to_string("/run/cyberdeck-ramboot-info").is_ok_and(|s| s.lines().any(|l| l == "MODE=RAM_RESIDENT_USB_CDC_ACM")) { "RAM-only temporary USB boot" } else { "Linux session; RAM boot not confirmed" };
    ui.set_system_session(SharedString::from(session));
    ui.set_screenshot_available(!preview && std::env::var_os("WAYLAND_DISPLAY").is_some() && executable_available("grim"));
}

fn sync_personalization(ui: &ZorinDesktopShell, p: Personalization) {
    ui.set_personal_wallpaper(i32::from(p.wallpaper));
    ui.set_personal_clock(i32::from(p.clock));
    ui.set_personal_widgets(p.widgets);
    ui.set_personal_compact(p.compact);
    ui.set_personal_motion(p.motion);
}
fn main() -> ExitCode {
    let args = parse_args();
    let test_mode = args.headless_smoke.is_some();
    let smoke_window = if test_mode {
        use slint::platform::software_renderer::{MinimalSoftwareWindow, RepaintBufferType};
        let window = MinimalSoftwareWindow::new(RepaintBufferType::NewBuffer);
        if let Err(e) = slint::platform::set_platform(Box::new(HeadlessPlatform(window.clone()))) {
            eprintln!("headless platform: {e}"); return ExitCode::FAILURE;
        }
        Some(window)
    } else { None };
    let Ok(ui) = ZorinDesktopShell::new() else {
        eprintln!("cyberdeck-desktop: failed to initialize Slint window");
        return ExitCode::FAILURE;
    };

    let (hw_wifi, hw_bt, hw_audio, batt_text) = probe_hw_present();
    ui.set_hw_wifi_present(hw_wifi);
    ui.set_hw_bt_present(hw_bt);
    ui.set_hw_audio_present(hw_audio);
    ui.set_battery_text(SharedString::from(batt_text));
    update_clock(&ui);
    refresh_about(&ui, test_mode);
    let clock_timer = slint::Timer::default();
    let clock_ui = ui.as_weak();
    clock_timer.start(slint::TimerMode::Repeated, Duration::from_secs(30), move || {
        if let Some(ui) = clock_ui.upgrade() {
            update_clock(&ui);
            let (wifi, bt, audio, battery) = probe_hw_present();
            ui.set_hw_wifi_present(wifi);
            ui.set_hw_bt_present(bt);
            ui.set_hw_audio_present(audio);
            ui.set_battery_text(SharedString::from(battery));
        }
    });

    let pref_path = if test_mode { None } else { personalization::session_path() };
    let prefs = Rc::new(std::cell::RefCell::new(pref_path.as_deref().and_then(personalization::load).unwrap_or_default()));
    sync_personalization(&ui, *prefs.borrow());
    ui.set_personal_status(if pref_path.is_some() { "Session settings · reset after reboot".into() } else { "In-memory only · reset when desktop exits".into() });
    {
        let w = ui.as_weak(); let prefs = Rc::clone(&prefs);
        ui.on_personalize(move |action| {
            let Some(ui)=w.upgrade() else {return};
            let mut p=prefs.borrow_mut();
            if !p.change(action.as_str()) {return}
            sync_personalization(&ui,*p);
            if let Some(path)=pref_path.as_deref() {
                ui.set_personal_status(if personalization::save(path,*p).is_ok() {"Saved in volatile session · reset after reboot".into()} else {"Session file unavailable · in-memory only".into()});
            }
        });
    }
    // A single slow animation tick, with no redraw outside animated standby.
    let studio_timer = slint::Timer::default();
    let studio_ui = ui.as_weak();
    studio_timer.start(slint::TimerMode::Repeated, Duration::from_secs(2), move || {
        if let Some(ui)=studio_ui.upgrade() {
            if ui.get_studio_open() && ui.get_studio_page()==1 && ui.get_personal_motion() {
                ui.set_personal_phase((ui.get_personal_phase()+1)%9);
            }
        }
    });
    let qs = Arc::new(Mutex::new(QuickSettingsState::default()));
    let nc = Arc::new(Mutex::new(NotificationCenter::new()));
    let accent_idx = Arc::new(Mutex::new(0usize));
    let active_cat = Arc::new(Mutex::new("All".to_owned()));
    let search_q = Arc::new(Mutex::new(String::new()));
    let (xdg_entries, all_rows) = load_menu_catalog();
    let xdg_entries = Arc::new(xdg_entries);
    let all_rows = Arc::new(all_rows);

    {
        let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(l) = args.layout { g.layout = l; }
        if let Some(wifi) = wifi_state() { ui.set_wifi_state_known(true); g.wifi_enabled = wifi; }
        if let Some(bt) = bluetooth_state() { ui.set_bt_state_known(true); g.bluetooth_enabled = bt; }
        if let Some(brightness) = brightness_state() { ui.set_hw_brightness_present(true); g.set_brightness(brightness); }
        if let Some(volume) = volume_state() { ui.set_volume_state_known(true); g.set_volume(volume); }
        if let Some(dark) = args.dark { g.theme = if dark { ThemeMode::Dark } else { ThemeMode::Light }; }
        sync_quick_settings(&ui, &g);
    }
    {
        let mut n = nc.lock().unwrap_or_else(|e| e.into_inner());
        n.push(
            "CyberspaceOS",
            "Workspace ready",
            "Use Home for the desktop and Apps for installed applications.",
            NotificationLevel::Info,
        );
        if !test_mode { if let Some(dnd) = mako_dnd_state() { ui.set_system_dnd_available(true); ui.set_dnd_on(dnd); n.do_not_disturb = dnd; } }
        sync_notifications(&ui, &n);
    }
    ui.set_apps(ModelRc::from(Rc::new(VecModel::from(all_rows.as_ref().clone()))));
    let mut home_rows = all_rows.as_ref().clone();
    let pinned = ["files", "browser", "terminal", "settings", "editor", "network"];
    home_rows.sort_by_key(|row| (!row.is_available, pinned.iter().position(|id| *id == row.id.as_str()).unwrap_or(pinned.len())));
    let mut favorites = Vec::new();
    for id in pinned {
        let chosen = home_rows.iter().find(|r| r.id.as_str() == id && r.is_available)
            .or_else(|| if id == "browser" { home_rows.iter().find(|r| r.icon_kind.as_str() == "browser" && r.is_available) } else { None });
        if let Some(app) = chosen {
            if !favorites.iter().any(|existing: &AppEntryData| existing.id == app.id) {
                let mut favorite = app.clone();
                if id == "browser" { favorite.name = "Browser".into(); }
                favorites.push(favorite);
            }
        }
    }
    ui.set_favorites(ModelRc::from(Rc::new(VecModel::from(favorites))));
    ui.set_home_apps(ModelRc::from(Rc::new(VecModel::from(home_rows))));
    ui.set_menu_open(args.open_menu);
    ui.set_quick_open(args.open_quick);
    ui.set_notif_open(args.open_notif);
    ui.set_calendar_open(args.open_calendar);
    ui.set_external_taskbar(args.external_taskbar);
    // Same-user fixed action mailbox; polling cannot spawn extra launchers or execute arbitrary input.
    let panel_timer = slint::Timer::default();
    if !test_mode {
        if let Some(runtime) = std::env::var_os("XDG_RUNTIME_DIR") {
            let path = PathBuf::from(runtime).join("cyberdeck-panel-action");
            let panel_ui = ui.as_weak();
            panel_timer.start(slint::TimerMode::Repeated, Duration::from_millis(220), move || {
                if let Some(action) = consume_panel_action(&path) {
                    if let Some(ui) = panel_ui.upgrade() { apply_panel_action(&ui, &action); }
                }
            });
        }
    }

    {
        let xdg_entries = Arc::clone(&xdg_entries);
        let w = ui.as_weak();
        ui.on_launch_app(move |app_id| {
            let Some(ui) = w.upgrade() else { return; };
            let id = app_id.as_str();
            let mut label = id.to_owned();
            let launched = if let Some(entry) = xdg_entries.iter().find(|e| e.id == id) {
                label = entry.name.clone();
                if !xdg_available(entry) { false } else if test_mode && id != "phase16-smoke" { false } else {
                    let mut cmd = if entry.is_terminal {
                        let mut c = Command::new("foot"); c.arg(&entry.exec_program); c
                    } else { Command::new(&entry.exec_program) };
                    cmd.args(&entry.exec_args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().is_ok()
                }
            } else if !builtin_available(id) || test_mode { false } else {
                match id {
                    "browser" => spawn_detached("netsurf-gtk", &[]),
                    "editor" => spawn_detached("foot", &["nano"]),
                    "terminal" => spawn_detached("foot", &[]),
                    "wifi-connect" => spawn_detached("foot", &["nmtui-connect"]),
                    "system-overview" => spawn_detached("cyberdeck-shell", &["--view", "overview"]),
                    "files" | "settings" | "network" | "gaming" => spawn_detached("cyberdeck-shell", &["--view", id]),
                    _ => false,
                }
            };
            if launched {
                ui.set_last_launched(SharedString::from(label.as_str()));
                ui.set_feedback(SharedString::from(format!("Launching {label}…")));
                ui.set_menu_open(false);
            } else {
                ui.set_feedback(SharedString::from(format!("Unable to launch {label}. Check installation.")));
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
    ui.on_show_desktop(move || { if !test_mode { let _ = spawn_detached("wlrctl", &["toplevel", "focus", "title:CyberspaceOS Desktop"]); } });
    {
        let w = ui.as_weak();
        ui.on_toggle_keyboard(move || {
            if let Some(ui) = w.upgrade() {
                if test_mode { ui.set_feedback("Keyboard toggle requested (smoke test)".into()); }
                else if !Command::new("pkill").args(["-RTMIN", "-x", "wvkbd-mobintl"]).status().is_ok_and(|r| r.success()) { ui.set_feedback("Keyboard unavailable; return Home or restart the session.".into()); }
            }
        });
    }
    // The previous normal client window was not a compositor-enforced secure lock.
    ui.on_power_requested(move |action| {
        if !test_mode { match action.as_str() {
            "poweroff" => { let _ = spawn_detached("systemctl", &["poweroff"]); },
            "reboot" => { let _ = spawn_detached("systemctl", &["reboot"]); },
            _ => {}
        } }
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
                if test_mode || !ui.get_hw_wifi_present() { return; }
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                let next = Command::new("nmcli").args(["radio", "wifi"]).output().ok()
                    .filter(|o| o.status.success()).map(|o| String::from_utf8_lossy(&o.stdout).trim() == "enabled");
                if let Some(current) = next {
                    let requested = !current;
                    if Command::new("nmcli").args(["radio", "wifi", if requested { "on" } else { "off" }]).status().is_ok_and(|s| s.success()) {
                        g.wifi_enabled = requested;
                    }
                }
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_toggle_bt(move || {
            if let Some(ui) = w.upgrade() {
                if test_mode || !ui.get_hw_bt_present() { return; }
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                let status = Command::new("bluetoothctl").arg("show").output().ok()
                    .filter(|o| o.status.success());
                if let Some(status) = status {
                    let current = String::from_utf8_lossy(&status.stdout).lines().any(|l| l.trim() == "Powered: yes");
                    if Command::new("bluetoothctl").args(["power", if current { "off" } else { "on" }]).status().is_ok_and(|r| r.success()) {
                        g.bluetooth_enabled = !current;
                    }
                }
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
                if !test_mode && ui.get_system_dnd_available() {
                    if Command::new("makoctl").args(["mode", "-t", "do-not-disturb"]).status().is_ok_and(|s| s.success()) {
                        if let Some(state) = mako_dnd_state() { n.do_not_disturb = state; }
                        else { ui.set_system_dnd_available(false); }
                    } else { ui.set_feedback("System notifications could not be muted.".into()); }
                } else { n.do_not_disturb = !n.do_not_disturb; }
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
                if test_mode || !ui.get_hw_brightness_present() { return; }
                let next = (g.brightness_pct as i32 + delta).clamp(5,100);
                if Command::new("/usr/local/bin/cyberdeck-power-helper").args(["set-brightness", &next.to_string()]).status().is_ok_and(|s| s.success()) {
                    if let Some(value) = brightness_state() { g.set_brightness(value); }
                } else { ui.set_feedback(SharedString::from("Brightness control unavailable.")); }
                sync_quick_settings(&ui, &g);
            }
        });
    }
    {
        let w = ui.as_weak();
        let qs = Arc::clone(&qs);
        ui.on_adjust_volume(move |delta| {
            if let Some(ui) = w.upgrade() {
                if test_mode || !ui.get_hw_audio_present() || !ui.get_volume_state_known() { return; }
                let mut g = qs.lock().unwrap_or_else(|e| e.into_inner());
                let next = (g.volume_pct as i32 + delta).clamp(0,100);
                let val = format!("{next}%");
                if Command::new("wpctl").args(["set-volume", "@DEFAULT_AUDIO_SINK@", &val]).status().is_ok_and(|s| s.success()) {
                    if let Some(value) = volume_state() { g.set_volume(value); }
                } else { ui.set_feedback(SharedString::from("Audio control unavailable.")); }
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

    {
        let w = ui.as_weak();
        ui.on_screenshot_requested(move || {
            let Some(ui) = w.upgrade() else { return; };
            if test_mode || !ui.get_screenshot_available() { return; }
            ui.set_about_open(false);
            let weak = ui.as_weak();
            slint::Timer::single_shot(Duration::from_millis(260), move || {
                let Some(ui) = weak.upgrade() else { return; };
                let home = cyberdeck_shell::files::resolve_user_home();
                match screenshot_path(&home) {
                    Ok(path) => {
                        let success = Command::new("grim").arg(&path).status().is_ok_and(|s| s.success()) && path.metadata().is_ok_and(|m| m.len() > 0);
                        if success { ui.set_feedback(SharedString::from(format!("Screenshot saved: {}", path.display()))); }
                        else { ui.set_feedback("Screenshot failed: compositor unavailable.".into()); }
                    }
                    Err(e) => ui.set_feedback(SharedString::from(format!("Screenshot failed: {e}")))
                }
            });
        });
    }

    if let (Some(window), Some(output)) = (smoke_window, args.headless_smoke) {
        return match headless_smoke(&ui, &window, &output) { Ok(()) => ExitCode::SUCCESS, Err(e) => { eprintln!("headless smoke failed: {e}"); ExitCode::FAILURE } };
    }
    if ui.run().is_err() {
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

struct HeadlessPlatform(Rc<slint::platform::software_renderer::MinimalSoftwareWindow>);
impl slint::platform::Platform for HeadlessPlatform {
    fn create_window_adapter(&self) -> Result<Rc<dyn slint::platform::WindowAdapter>, slint::PlatformError> { Ok(self.0.clone()) }
}

fn headless_smoke(ui: &ZorinDesktopShell, window: &slint::platform::software_renderer::MinimalSoftwareWindow, out: &Path) -> Result<(), Box<dyn std::error::Error>> {
    use slint::platform::{WindowAdapter, WindowEvent, PointerEventButton};
    use std::io::{BufWriter, Write};
    fs::create_dir_all(out)?;
    ui.show()?;
    window.set_size(slint::PhysicalSize::new(1280, 800));
    let render = |name: &str, width: u32, height: u32| -> Result<(), Box<dyn std::error::Error>> {
        slint::platform::update_timers_and_animations();
        window.request_redraw();
        let mut frame = vec![slint::Rgb8Pixel::new(0,0,0); (width * height) as usize];
        if !window.draw_if_needed(|r| { r.render(&mut frame, width as usize); }) { return Err("no frame rendered".into()); }
        let mut file = BufWriter::new(fs::File::create(out.join(format!("{name}.ppm")))?);
        write!(file, "P6\n{width} {height}\n255\n")?;
        for px in frame { file.write_all(&[px.r,px.g,px.b])?; }
        file.flush()?;
        Ok(())
    };
    let tap = |x: f32, y: f32| {
        let position = slint::LogicalPosition::new(x,y);
        window.dispatch_event(WindowEvent::PointerPressed { position, button: PointerEventButton::Left });
        window.dispatch_event(WindowEvent::PointerReleased { position, button: PointerEventButton::Left });
        slint::platform::update_timers_and_animations();
    };
    ui.set_external_taskbar(false);
    if ui.get_layout_mode().as_str() != "desktop" { return Err("smoke must start in default desktop layout".into()); }
    let home_count = ui.get_home_apps().row_count();
    if home_count < 2 || ui.get_favorites().row_count() < 2 { return Err("app discovery or favorites failed".into()); }
    render("01-cyberspaceos-workspace", 1280, 800)?;
    tap(47.0,37.0);
    if !ui.get_about_open() || ui.get_system_architecture().is_empty() || ui.get_screenshot_available() { return Err("About system info or availability incorrect".into()); }
    render("01a-cyberspaceos-about",1280,800)?;
    tap(20.0,700.0);
    if ui.get_about_open() { return Err("About dismiss failed".into()); }
    tap(640.0,25.0);
    if !ui.get_quick_open() { return Err("landscape status notch tap failed".into()); }
    render("01b-notch-controls",1280,800)?;
    tap(640.0,25.0);
    if ui.get_quick_open() { return Err("landscape status notch close failed".into()); }
    // Native start panel button rather than a fake test callback.
    tap(82.0,754.0);
    if !ui.get_menu_open() { return Err("bottom Apps button failed".into()); }
    render("02-app-library",1280,800)?;
    ui.invoke_search_changed(SharedString::from("__cyberdeck_no_such_app__"));
    if ui.get_apps().row_count()!=0 || ui.get_home_apps().row_count()!=home_count { return Err("search corrupted the home grid".into()); }
    ui.set_menu_search(SharedString::from("AAA Smoke App"));
    ui.invoke_search_changed(SharedString::from("AAA Smoke App"));
    if ui.get_apps().row_count()!=1 { return Err("fixture search did not resolve one installed app".into()); }
    render("02b-app-search",1280,800)?;
    tap(420.0,350.0);
    if ui.get_menu_open() || !ui.get_feedback().as_str().starts_with("Launching") { return Err("native app row tap did not launch fixture".into()); }
    ui.set_menu_search(SharedString::from(""));
    ui.invoke_search_changed(SharedString::from(""));
    ui.invoke_category_selected(SharedString::from("All"));
    // Actual mailbox parse, consume once, and route the same existing UI.
    let mailbox = out.join("test-panel-action");
    fs::write(&mailbox, "controls\n")?;
    let action = consume_panel_action(&mailbox).ok_or("mailbox action lost")?;
    apply_panel_action(ui, &action);
    if mailbox.exists() || !ui.get_quick_open() { return Err("single-instance Controls mailbox failed".into()); }
    fs::write(&mailbox, "untrusted arbitrary command\n")?;
    if consume_panel_action(&mailbox).is_some() { return Err("invalid mailbox token accepted".into()); }
    render("03-controls",1280,800)?;
    let dark = ui.global::<Theme>().get_dark_mode();
    tap(1022.0,218.0);
    if ui.global::<Theme>().get_dark_mode()==dark { return Err("theme tap failed".into()); }
    tap(1040.0,272.0);
    if ui.get_layout_mode().as_str() != "dock" { return Err("dock layout toggle failed".into()); }
    tap(1040.0,272.0);
    if ui.get_layout_mode().as_str() != "tablet" { return Err("tablet layout toggle failed".into()); }
    tap(1215.0,110.0);
    if ui.get_quick_open() { return Err("Controls close failed".into()); }
    render("04-optional-tablet-home",1280,800)?;
    apply_panel_action(ui, "controls");
    tap(1040.0,272.0);
    if ui.get_layout_mode().as_str() != "desktop" { return Err("return to workspace failed".into()); }
    apply_panel_action(ui, "home");
    if ui.get_menu_open() || ui.get_quick_open() || ui.get_notif_open() { return Err("Home mailbox did not restore clean workspace".into()); }
    render("04a-workspace-light",1280,800)?;
    tap(47.0,37.0);
    if !ui.get_about_open() { return Err("light About brand control failed".into()); }
    render("04b-about-light",1280,800)?;
    tap(20.0,700.0);
    if ui.get_about_open() { return Err("light About dismiss failed".into()); }
    window.set_size(slint::PhysicalSize::new(800,1280));
    render("05-workspace-portrait",800,1280)?;
    tap(400.0,25.0);
    if !ui.get_quick_open() { return Err("portrait status notch tap failed".into()); }
    render("05b-notch-portrait",800,1280)?;
    tap(400.0,25.0);
    if ui.get_quick_open() { return Err("portrait status notch close failed".into()); }
    window.set_size(slint::PhysicalSize::new(1280,800));
    ui.set_external_taskbar(true);
    ui.invoke_toggle_theme();
    render("06-workspace-external-taskbar",1280,800)?;
    ui.set_external_taskbar(false);
    tap(963.0,36.0);
    if !ui.get_studio_open(){return Err("Screens header touch failed".into());}
    ui.set_studio_page(0);
    render("07-screen-studio-appearance",1280,800)?;
    // Touch the real options row; confirm settings propagate to desktop.
    tap(230.0,650.0);
    if ui.get_personal_wallpaper()!=1 {return Err("wallpaper customization touch failed".into());}
    tap(640.0,650.0);
    if ui.get_personal_clock()!=1 {return Err("clock customization touch failed".into());}
    tap(1050.0,650.0);
    if !ui.get_personal_widgets(){return Err("widget customization touch failed".into());}
    render("08-screen-studio-customized",1280,800)?;
    tap(640.0,100.0);
    if ui.get_studio_page()!=1 {return Err("standby tab touch failed".into());}
    tap(640.0,705.0);
    if !ui.get_personal_motion(){return Err("motion toggle failed".into());}
    render("09-standby-editor",1280,800)?;
    // Opt-in event-driven motion: capture a held native pointer and release.
    // A control changes only on release; repeated motion frames aren't scheduled at rest.
    let held = slint::LogicalPosition::new(278.0,650.0);
    window.dispatch_event(WindowEvent::PointerPressed {position:held,button:PointerEventButton::Left});
    slint::platform::update_timers_and_animations();
    std::thread::sleep(Duration::from_millis(300));
    render("09b-kinetic-glass-held",1280,800)?;
    window.dispatch_event(WindowEvent::PointerMoved {position:slint::LogicalPosition::new(330.0,655.0)});
    slint::platform::update_timers_and_animations();
    std::thread::sleep(Duration::from_millis(300));
    render("09c-kinetic-glass-shifted",1280,800)?;
    let before = ui.get_personal_wallpaper();
    window.dispatch_event(WindowEvent::PointerReleased {position:slint::LogicalPosition::new(330.0,655.0),button:PointerEventButton::Left});
    if ui.get_personal_wallpaper() != (before+1)%4 {return Err("touch gesture did not complete exactly one preference change".into());}
    slint::platform::update_timers_and_animations();
    std::thread::sleep(Duration::from_millis(300));
    render("09d-kinetic-glass-release",1280,800)?;
    tap(1090.0,41.0);
    if !ui.get_studio_immersive(){return Err("standby fullscreen touch failed".into());}
    render("09a-standby-fullscreen",1280,800)?;
    window.set_size(slint::PhysicalSize::new(800,1280));
    render("10-standby-portrait",800,1280)?;
    tap(400.0,600.0);
    if ui.get_studio_immersive(){return Err("standby return touch failed".into());}
    window.set_size(slint::PhysicalSize::new(1280,800));
    tap(1050.0,100.0);
    if ui.get_studio_page()!=2 {return Err("home tab failed".into());}
    tap(230.0,705.0);
    if !ui.get_personal_compact() {return Err("grid density touch failed".into());}
    tap(1210.0,41.0);
    if ui.get_studio_open() {return Err("Done touch failed".into());}
    ui.invoke_cycle_layout(); ui.invoke_cycle_layout();
    render("11-home-personalized",1280,800)?;
    ui.hide()?;
    println!("PASS: CyberspaceOS native branded workspace and real About info, bottom Apps tap, category/search preserves home, real XDG fixture launch, single-instance panel mailbox, theme/layout cycle, status-notch taps, 1280x800 and 800x1280");
    Ok(())
}
