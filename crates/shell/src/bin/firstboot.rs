//! CyberDeck OS touch-first graphical first-boot setup and login/lock binary.
//!
//! Runs strictly unprivileged (user `cyberdeck-setup` during first-boot, `cyber`
//! when locked). Never reads `/etc/shadow`, never logs passwords, never exposes
//! an unrestricted shell, and delegates first-boot provisioning strictly over a
//! SO_PEERCRED-verified Unix socket to the one-shot `cyberdeck-provision` helper.

use cyberdeck_shell::keyboard::{
    KeyKind, KeyOutput, KeyboardLayout, KeyboardState, BACKSPACE_REPEAT_INTERVAL_MS,
};
use cyberdeck_shell::touchscreen::{probe_touchscreen_devices, TouchDiagnosticState, TouchOrientation};
use slint::{ComponentHandle, SharedString, Timer, TimerMode};
#[cfg(unix)]
use std::io::Read;
use std::io::Write;
#[cfg(unix)]
use std::os::unix::net::UnixStream;
use std::process::{Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;

slint::include_modules!();

#[derive(Clone, Copy, PartialEq, Eq)]
enum AppMode {
    FirstBoot,
    Login,
}

struct SecretState {
    password: String,
    confirm: String,
    hostname: String,
    orientation: String,
    timezone: String,
    kb: KeyboardState,
    touch: TouchDiagnosticState,
    active_field: i32,
    show_password: bool,
    step: i32,
}

impl SecretState {
    fn new(mode: AppMode) -> Self {
        let mut kb = KeyboardState::new();
        kb.password_mode = true;
        let probe = probe_touchscreen_devices();
        let mut touch = TouchDiagnosticState::new();
        touch.apply_probe(&probe);
        Self {
            password: String::new(),
            confirm: String::new(),
            hostname: "cyberdeck".to_owned(),
            orientation: "normal".to_owned(),
            timezone: "UTC".to_owned(),
            kb,
            touch,
            active_field: 0,
            show_password: false,
            step: if mode == AppMode::Login { 5 } else { 0 },
        }
    }

    fn clear_secrets(&mut self) {
        zero_string(&mut self.password);
        zero_string(&mut self.confirm);
    }
}

impl Drop for SecretState {
    fn drop(&mut self) {
        self.clear_secrets();
    }
}

fn zero_string(s: &mut String) {
    // Best-effort scrub before releasing heap bytes.
    let len = s.len();
    s.clear();
    for _ in 0..len {
        s.push('\0');
    }
    s.clear();
}

fn validate_account_inputs(password: &str, confirm: &str) -> Result<(), &'static str> {
    if password.len() < 8 {
        return Err("Password must be at least 8 characters.");
    }
    if password.len() > 128 {
        return Err("Password must be at most 128 characters.");
    }
    if password.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err("Password contains unsupported control characters.");
    }
    if password != confirm {
        return Err("Passwords do not match.");
    }
    Ok(())
}

fn validate_hostname(h: &str) -> bool {
    if h.is_empty() || h.len() > 63 || h.starts_with('-') || h.ends_with('-') {
        return false;
    }
    h.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

#[cfg(unix)]
fn submit_provision_request(
    sock_path: &str,
    password: &str,
    hostname: &str,
    orientation: &str,
    layout: &str,
    timezone: &str,
) -> Result<(), String> {
    if !validate_hostname(hostname) {
        return Err("Device name may only contain letters, digits, and hyphens.".to_owned());
    }
    let mut stream = UnixStream::connect(sock_path)
        .map_err(|e| format!("Provisioning helper unavailable ({sock_path}): {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    let mut req = format!(
        "user=cyber\npassword={password}\nhostname={hostname}\norientation={orientation}\nlayout={layout}\ntimezone={timezone}\n"
    );
    let write_res = stream.write_all(req.as_bytes());
    zero_string(&mut req);
    write_res.map_err(|e| format!("Failed sending setup request: {e}"))?;
    let _ = stream.shutdown(std::net::Shutdown::Write);

    let mut resp = String::new();
    stream
        .read_to_string(&mut resp)
        .map_err(|e| format!("Failed reading provisioning response: {e}"))?;
    let trimmed = resp.trim();
    if trimmed == "OK" {
        Ok(())
    } else {
        Err(format!("Setup rejected: {trimmed}"))
    }
}

#[cfg(not(unix))]
fn submit_provision_request(
    _sock_path: &str,
    _password: &str,
    hostname: &str,
    _orientation: &str,
    _layout: &str,
    _timezone: &str,
) -> Result<(), String> {
    if !validate_hostname(hostname) {
        return Err("Device name may only contain letters, digits, and hyphens.".to_owned());
    }
    Err("Provisioning Unix socket is supported only on Linux targets.".to_owned())
}

/// Authenticate user `cyber` via system `su`/`pam` without reading `/etc/shadow`.
fn authenticate_via_system_pam(username: &str, password: &str) -> Result<bool, String> {
    if username != "cyber" {
        return Err("Unsupported login user.".to_owned());
    }
    // Use `su -c /bin/true cyber`? On non-root tty, su reads PAM over stdin/pty;
    // prefer `pamtester` if installed, else return honest unavailable error.
    if std::path::Path::new("/usr/bin/pamtester").is_file() {
        let mut child = Command::new("/usr/bin/pamtester")
            .args(["login", username, "authenticate"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("PAM helper failed: {e}"))?;
        if let Some(mut stdin) = child.stdin.take() {
            let mut buf = format!("{password}\n");
            let _ = stdin.write_all(buf.as_bytes());
            zero_string(&mut buf);
        }
        let status = child.wait().map_err(|e| format!("PAM wait failed: {e}"))?;
        return Ok(status.success());
    }
    Err("System PAM helper (/usr/bin/pamtester) not installed in this RAM-only image.".to_owned())
}

fn sync_kb_and_fields(ui: &FirstBootWindow, st: &SecretState) {
    let layout_str = match st.kb.layout {
        KeyboardLayout::Qwerty => "qwerty",
        KeyboardLayout::Symbols => "symbols",
        KeyboardLayout::Numeric => "numeric",
        KeyboardLayout::Terminal => "terminal",
    };
    ui.set_kb_layout(SharedString::from(layout_str));
    ui.set_kb_shift(st.kb.shift_active);
    ui.set_kb_caps(st.kb.caps_lock);
    ui.set_kb_ctrl(st.kb.ctrl_active);
    ui.set_kb_alt(st.kb.alt_active);
    ui.set_show_password(st.show_password);
    ui.set_active_field(st.active_field);
    let pw_disp = if st.show_password {
        st.password.clone()
    } else {
        KeyboardState::mask_password(&st.password)
    };
    let cf_disp = if st.show_password {
        st.confirm.clone()
    } else {
        KeyboardState::mask_password(&st.confirm)
    };
    ui.set_password_display(SharedString::from(pw_disp));
    ui.set_confirm_display(SharedString::from(cf_disp));
    ui.set_hostname_display(SharedString::from(st.hostname.as_str()));
}

fn sync_touch_ui(ui: &FirstBootWindow, touch: &TouchDiagnosticState) {
    let status_label = if touch.error_reason.is_some() {
        "UNAVAILABLE"
    } else if touch.all_targets_hit() {
        "VERIFIED"
    } else {
        "DETECTED"
    };
    ui.set_touch_device_name(SharedString::from(touch.device_name.as_str()));
    ui.set_touch_status_label(SharedString::from(status_label));
    ui.set_touch_error_reason(SharedString::from(
        touch.error_reason.as_deref().unwrap_or(""),
    ));
    ui.set_touch_x(touch.last_x);
    ui.set_touch_y(touch.last_y);
    ui.set_touch_count(touch.active_touch_count() as i32);
    ui.set_touch_rate_text(SharedString::from(format!("{:.1} ev/s", touch.events_per_sec)));
    ui.set_target_tl(touch.targets_hit[0]);
    ui.set_target_tr(touch.targets_hit[1]);
    ui.set_target_bl(touch.targets_hit[2]);
    ui.set_target_br(touch.targets_hit[3]);
    ui.set_target_center(touch.targets_hit[4]);
}

fn active_buffer_mut(st: &mut SecretState) -> &mut String {
    match st.active_field {
        1 => &mut st.confirm,
        2 => &mut st.hostname,
        _ => &mut st.password,
    }
}

struct BrandingPreviewPlatform(std::rc::Rc<slint::platform::software_renderer::MinimalSoftwareWindow>);
impl slint::platform::Platform for BrandingPreviewPlatform {
    fn create_window_adapter(&self) -> Result<std::rc::Rc<dyn slint::platform::WindowAdapter>, slint::PlatformError> { Ok(self.0.clone()) }
}
fn branding_preview(path: &std::path::Path) -> Result<(), Box<dyn std::error::Error>> {
    use slint::platform::{WindowAdapter, software_renderer::{MinimalSoftwareWindow, RepaintBufferType}};
    let window = MinimalSoftwareWindow::new(RepaintBufferType::NewBuffer);
    slint::platform::set_platform(Box::new(BrandingPreviewPlatform(window.clone())))?;
    let ui = FirstBootWindow::new()?;
    ui.set_step(0);
    ui.set_kb_visible(false);
    ui.show()?;
    window.set_size(slint::PhysicalSize::new(1280,800));
    slint::platform::update_timers_and_animations();
    window.request_redraw();
    let mut frame = vec![slint::Rgb8Pixel::new(0,0,0); 1280*800];
    if !window.draw_if_needed(|renderer| { renderer.render(&mut frame, 1280); }) { return Err("firstboot frame was not drawn".into()); }
    let mut file = std::fs::File::create(path)?;
    write!(file, "P6\n1280 800\n255\n")?;
    for px in frame { file.write_all(&[px.r,px.g,px.b])?; }
    ui.hide()?;
    println!("PASS: native CyberspaceOS firstboot branding preview (no provisioning)");
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "--headless-brand-preview") {
        let Some(path) = args.get(1) else { eprintln!("Preview output path required"); return ExitCode::FAILURE; };
        return match branding_preview(std::path::Path::new(path)) { Ok(()) => ExitCode::SUCCESS, Err(e) => { eprintln!("Firstboot preview failed: {e}"); ExitCode::FAILURE } };
    }
    let mode = if args.iter().any(|a| a == "--login" || a == "--lock") {
        AppMode::Login
    } else {
        AppMode::FirstBoot
    };
    let sock_path = std::env::var("CYBERDECK_PROVISION_SOCK")
        .unwrap_or_else(|_| "/run/cyberdeck-provision/setup.sock".to_owned());

    let ui = match FirstBootWindow::new() {
        Ok(u) => u,
        Err(e) => {
            eprintln!("cyberdeck-firstboot: failed to initialize UI: {e}");
            return ExitCode::FAILURE;
        }
    };

    let state = Arc::new(Mutex::new(SecretState::new(mode)));
    ui.set_login_mode(mode == AppMode::Login);
    {
        let guard = state.lock().unwrap_or_else(|e| e.into_inner());
        ui.set_step(guard.step);
        sync_kb_and_fields(&ui, &guard);
        sync_touch_ui(&ui, &guard.touch);
    }

    // Backspace long-press repeat timer (starts on press-hold, stops on release).
    let repeat_timer = Timer::default();
    let hold_active = Arc::new(Mutex::new(false));
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        let hold_active = Arc::clone(&hold_active);
        ui.on_kb_backspace_hold(move |holding| {
            *hold_active.lock().unwrap_or_else(|e| e.into_inner()) = holding;
            if holding {
                let ui_weak = ui_weak.clone();
                let state = Arc::clone(&state);
                let hold_active = Arc::clone(&hold_active);
                repeat_timer.start(
                    TimerMode::Repeated,
                    Duration::from_millis(BACKSPACE_REPEAT_INTERVAL_MS),
                    move || {
                        if !*hold_active.lock().unwrap_or_else(|e| e.into_inner()) {
                            return;
                        }
                        if let Some(ui) = ui_weak.upgrade() {
                            let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                            let mut kb_copy = st.kb.clone();
                            let buf = active_buffer_mut(&mut st);
                            kb_copy.apply_to_buffer(buf, &KeyOutput::Backspace);
                            st.kb = kb_copy;
                            sync_kb_and_fields(&ui, &st);
                        }
                    },
                );
            } else {
                repeat_timer.stop();
            }
        });
    }

    // Touch validation callbacks
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_touch_recorded(move |nx, ny, down| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                let w = ui.window().size().width.max(1) as i32;
                let h = ui.window().size().height.max(1) as i32;
                let px = (nx.clamp(0.0, 1.0) * w as f32) as i32;
                let py = (ny.clamp(0.0, 1.0) * h as f32) as i32;
                st.touch.record_touch(px, py, w, h, 0, down);
                ui.set_touch_marker_visible(down);
                ui.set_touch_marker_x(nx.clamp(0.0, 1.0));
                ui.set_touch_marker_y(ny.clamp(0.0, 1.0));
                sync_touch_ui(&ui, &st.touch);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_target_hit(move |idx| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                if let Ok(i) = usize::try_from(idx) {
                    if i < st.touch.targets_hit.len() {
                        st.touch.targets_hit[i] = true;
                    }
                }
                sync_touch_ui(&ui, &st.touch);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_re_probe_touch(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                let probe = probe_touchscreen_devices();
                st.touch.apply_probe(&probe);
                sync_touch_ui(&ui, &st.touch);
            }
        });
    }

    // Navigation callbacks
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_next_step(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                if st.step == 3 {
                    // Submit account provisioning to restricted helper on leaving Device Setup.
                    let layout = match st.kb.layout {
                        KeyboardLayout::Symbols => "symbols",
                        KeyboardLayout::Numeric => "numeric",
                        _ => "qwerty",
                    };
                    match submit_provision_request(
                        &sock_path,
                        &st.password,
                        &st.hostname,
                        &st.orientation,
                        layout,
                        &st.timezone,
                    ) {
                        Ok(()) => {
                            st.clear_secrets();
                            st.step = 4;
                            ui.set_account_error(SharedString::from(""));
                            ui.set_step(4);
                            sync_kb_and_fields(&ui, &st);
                        }
                        Err(err) => {
                            ui.set_account_error(SharedString::from(err));
                            st.step = 2;
                            ui.set_step(2);
                        }
                    }
                    return;
                }
                if st.step < 4 {
                    st.step += 1;
                    if st.step == 2 {
                        st.active_field = 0;
                        ui.set_kb_visible(true);
                    } else if st.step == 3 {
                        st.active_field = 2;
                    }
                    ui.set_step(st.step);
                    sync_kb_and_fields(&ui, &st);
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_prev_step(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                if st.step > 0 && st.step < 4 {
                    st.step -= 1;
                    ui.set_step(st.step);
                    sync_kb_and_fields(&ui, &st);
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_submit_account(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                match validate_account_inputs(&st.password, &st.confirm) {
                    Ok(()) => {
                        ui.set_account_error(SharedString::from(""));
                        st.step = 3;
                        st.active_field = 2;
                        ui.set_step(3);
                        sync_kb_and_fields(&ui, &st);
                    }
                    Err(msg) => ui.set_account_error(SharedString::from(msg)),
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_submit_login(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                match authenticate_via_system_pam("cyber", &st.password) {
                    Ok(true) => {
                        st.clear_secrets();
                        let _ = ui.hide();
                        let _ = slint::quit_event_loop();
                    }
                    Ok(false) => {
                        zero_string(&mut st.password);
                        ui.set_account_error(SharedString::from("Authentication failed. Try again."));
                        sync_kb_and_fields(&ui, &st);
                    }
                    Err(err) => {
                        ui.set_account_error(SharedString::from(err));
                    }
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_finish_setup(move || {
            let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
            st.clear_secrets();
            if let Some(ui) = ui_weak.upgrade() {
                let _ = ui.hide();
            }
            let _ = slint::quit_event_loop();
        });
    }

    // Virtual keyboard callbacks
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_toggle_password_visibility(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                st.show_password = !st.show_password;
                sync_kb_and_fields(&ui, &st);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_orientation_selected(move |ori| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                st.orientation = ori.to_string();
                st.touch.orientation = TouchOrientation::from_str_name(ori.as_str()).unwrap_or(TouchOrientation::Normal);
                ui.set_selected_orientation(ori);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_timezone_selected(move |tz| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                st.timezone = tz.to_string();
                ui.set_selected_timezone(tz);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_kb_text(move |txt| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                let out = st.kb.press_key(KeyKind::Char, txt.as_str());
                let active = st.active_field;
                let mut kb_copy = st.kb.clone();
                let buf = active_buffer_mut(&mut st);
                if active == 2 {
                    // Hostname field accepts ASCII alnum + hyphen only.
                    if let KeyOutput::Text(ref s) = out {
                        for ch in s.chars() {
                            if (ch.is_ascii_alphanumeric() || ch == '-') && buf.len() < 63 {
                                buf.push(ch.to_ascii_lowercase());
                            }
                        }
                    }
                } else {
                    kb_copy.apply_to_buffer(buf, &out);
                }
                st.kb = kb_copy;
                sync_kb_and_fields(&ui, &st);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_kb_action(move |action| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                match action.as_str() {
                    "shift" => { let _ = st.kb.press_key(KeyKind::Shift, ""); }
                    "caps" => { let _ = st.kb.press_key(KeyKind::CapsLock, ""); }
                    "ctrl" => { let _ = st.kb.press_key(KeyKind::Ctrl, ""); }
                    "alt" => { let _ = st.kb.press_key(KeyKind::Alt, ""); }
                    "backspace" => {
                        let mut kb_copy = st.kb.clone();
                        let buf = active_buffer_mut(&mut st);
                        kb_copy.apply_to_buffer(buf, &KeyOutput::Backspace);
                        st.kb = kb_copy;
                    }
                    "space" => {
                        if st.active_field != 2 {
                            let buf = active_buffer_mut(&mut st);
                            buf.push(' ');
                        }
                    }
                    "tab" => {
                        if st.step == 2 {
                            st.active_field = if st.active_field == 0 { 1 } else { 0 };
                        }
                    }
                    "enter" | "confirm" => {
                        if st.step == 2 {
                            if st.active_field == 0 {
                                st.active_field = 1;
                            } else {
                                drop(st);
                                ui.invoke_submit_account();
                                return;
                            }
                        } else if st.step == 5 {
                            drop(st);
                            ui.invoke_submit_login();
                            return;
                        } else {
                            ui.set_kb_visible(false);
                        }
                    }
                    "hide" => {
                        ui.set_kb_visible(false);
                    }
                    _ => {}
                }
                sync_kb_and_fields(&ui, &st);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_kb_layout_selected(move |layout_name| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                let layout = match layout_name.as_str() {
                    "symbols" => KeyboardLayout::Symbols,
                    "numeric" => KeyboardLayout::Numeric,
                    "terminal" => KeyboardLayout::Terminal,
                    _ => KeyboardLayout::Qwerty,
                };
                st.kb.set_layout(layout);
                ui.set_selected_layout(layout_name);
                sync_kb_and_fields(&ui, &st);
            }
        });
    }

    match ui.run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("cyberdeck-firstboot: runtime error: {e}");
            ExitCode::FAILURE
        }
    }
}
