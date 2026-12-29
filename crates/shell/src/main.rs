//! CyberDeck OS native Rust + Slint shell binary.
//!
//! Runs as a non-root Wayland client under Cage on Linux (software renderer).
//! Blocking IPC and child-exit waiting stay off the UI thread; UI updates are
//! marshaled safely through `slint::invoke_from_event_loop`.

use cyberdeck_shell::cli::{parse_args, usage_text, CliAction, ShellView};
use cyberdeck_shell::files::{
    list_directory, resolve_user_home, validate_managed_subpath, DirEntryInfo,
};
use cyberdeck_shell::gaming::{
    atomic_save_library, detect_input_devices, filter_entries, load_library,
    probe_moonlight_status, resolve_game_entry, resolve_library_index_path,
    resolve_retroarch_binary, GameFilter, GameLibrary, ResolvedGameEntry,
};
use cyberdeck_shell::ipc::{configured_endpoint_label, IpcEvent, IpcWorker};
use cyberdeck_shell::keyboard::{KeyKind, KeyOutput, KeyboardLayout, KeyboardState};
use cyberdeck_shell::launcher::{default_app_specs, spawn_app};
use cyberdeck_shell::network::probe_network_provider;
use cyberdeck_shell::power::{query_power_capabilities, request_power_action, PowerAction};
use cyberdeck_shell::settings::{
    atomic_write_settings, load_settings, resolve_settings_path, ShellSettings,
    MAX_HIDDEN_POLL_INTERVAL_MS, MAX_POLL_INTERVAL_MS, MIN_POLL_INTERVAL_MS,
};
use cyberdeck_shell::state::{format_bytes, AppEntry, ShellState};
use cyberdeck_shell::terminal::{TerminalAction, TerminalSession};
use cyberdeck_shell::touchscreen::probe_touchscreen_devices;
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::process::{Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::thread;

slint::include_modules!();

fn main() -> ExitCode {
    let raw_args: Vec<String> = match std::env::args_os()
        .skip(1)
        .map(|arg| arg.into_string())
        .collect()
    {
        Ok(args) => args,
        Err(bad) => {
            eprintln!("error: non-UTF-8 argument: {:?}", bad);
            eprint!("{}", usage_text());
            return ExitCode::from(2);
        }
    };

    let view = match parse_args(&raw_args) {
        Ok(CliAction::Help) => {
            print!("{}", usage_text());
            return ExitCode::SUCCESS;
        }
        Ok(CliAction::Run { view }) => view,
        Err(err) => {
            eprintln!("error: {err}");
            eprint!("{}", usage_text());
            return ExitCode::from(2);
        }
    };

    if let Err(err) = run_shell(view) {
        eprintln!("error: {err}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

fn run_shell(view: ShellView) -> Result<(), Box<dyn std::error::Error>> {
    let ui = CyberDeckShell::new()?;
    let endpoint_label = configured_endpoint_label();
    let mut initial_state = ShellState::new(endpoint_label);
    if let Some(app_id) = view.initial_app_id() {
        if initial_state.select_app_id(app_id) {
            initial_state
                .record_activity(format!("Opened shell focused on {} view.", view.label()));
        }
    }
    let state = Arc::new(Mutex::new(initial_state));

    // Phase 06 view states (files browser, network provider, settings & power).
    let current_dir = Arc::new(Mutex::new(resolve_user_home()));
    let current_entries: Arc<Mutex<Vec<DirEntryInfo>>> = Arc::new(Mutex::new(Vec::new()));
    let settings_path = resolve_settings_path();
    let (initial_settings, initial_settings_err) = match settings_path.as_deref() {
        Some(p) => match load_settings(p) {
            Ok(cfg) => (cfg, None),
            Err(err) => (ShellSettings::default(), Some(err.to_string())),
        },
        None => (ShellSettings::default(), None),
    };
    if let Some(err) = &initial_settings_err {
        state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .record_activity(format!("Settings load failed (using defaults): {err}"));
    }
    let cfg_state = Arc::new(Mutex::new(initial_settings));

    let game_lib_path = resolve_library_index_path();
    let initial_games = game_lib_path
        .as_deref()
        .and_then(|p| load_library(p).ok())
        .unwrap_or_else(cyberdeck_shell::gaming::default_user_library);
    let game_lib = Arc::new(Mutex::new(initial_games));
    let game_filter = Arc::new(Mutex::new(GameFilter::All));
    let game_resolved: Arc<Mutex<Vec<ResolvedGameEntry>>> = Arc::new(Mutex::new(Vec::new()));
    let term_session = Arc::new(Mutex::new(TerminalSession::new()));
    let term_input = Arc::new(Mutex::new(String::new()));
    let files_name_input = Arc::new(Mutex::new(String::new()));
    let files_selected_idx: Arc<Mutex<Option<usize>>> = Arc::new(Mutex::new(None));
    let delete_armed: Arc<Mutex<Option<cyberdeck_shell::files::DeleteIdentity>>> = Arc::new(Mutex::new(None));
    let shell_kb = Arc::new(Mutex::new(KeyboardState::new()));

    {
        let guard = state.lock().unwrap_or_else(|e| e.into_inner());
        sync_ui(&ui, &guard);
    }
    {
        let dir = current_dir
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        refresh_files_ui(&ui, &dir, &current_entries);
        refresh_network_ui(&ui);
        let cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner()).clone();
        refresh_settings_ui(&ui, &cfg, settings_path.as_deref());
        if let Some(err) = initial_settings_err {
            ui.set_cfg_settings_status(SharedString::from(format!(
                "Invalid settings.toml (using defaults): {err}"
            )));
        }
        let lib = game_lib.lock().unwrap_or_else(|e| e.into_inner()).clone();
        refresh_gaming_ui(&ui, &lib, GameFilter::All, &game_resolved);
    }
    let start_view = match view {
        ShellView::Overview => "overview",
        ShellView::Files => "files",
        ShellView::Network => "network",
        ShellView::Settings => "settings",
        ShellView::Gaming => "gaming",
    };
    ui.set_active_view(SharedString::from(start_view));

    let trace_ipc = std::env::var("CYBERDECK_SMOKE_IPC").as_deref() == Ok("1");
    let ipc_worker = IpcWorker::start({
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        move |event| {
            {
                let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                match event {
                    IpcEvent::Loading => guard.mark_loading(),
                    IpcEvent::Snapshot(snapshot) => guard.apply_snapshot(snapshot),
                    IpcEvent::Offline { reason } => guard.mark_offline(reason),
                    IpcEvent::Retrying {
                        reason,
                        attempt,
                        next_retry_secs,
                    } => guard.mark_retry(reason, attempt, next_retry_secs),
                }
            }
            let ui_weak = ui_weak.clone();
            let state = Arc::clone(&state);
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak.upgrade() {
                    let guard = state.lock().unwrap_or_else(|e| e.into_inner());
                    sync_ui(&ui, &guard);
                    if trace_ipc {
                        eprintln!("CYBERDECK_UI_IPC:{}", guard.connection.label());
                    }
                }
            });
        }
    });

    // Selection change (arrows / keyboard).
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        ui.on_app_selected(move |index| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                if let Ok(idx) = usize::try_from(index) {
                    guard.select_index(idx);
                    guard.notice.clear();
                }
                sync_ui(&ui, &guard);
            }
        });
    }

    // Activation (tile click/tap, Enter/Space, or Launch/Inspect button).
    {
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let cfg_state = Arc::clone(&cfg_state);
        let settings_path_act = settings_path.clone();
        let game_lib_act = Arc::clone(&game_lib);
        let game_filter_act = Arc::clone(&game_filter);
        let game_resolved_act = Arc::clone(&game_resolved);
        let term_session_act = Arc::clone(&term_session);
        let term_input_act = Arc::clone(&term_input);
        let shell_kb_act = Arc::clone(&shell_kb);
        ui.on_app_activated(move |index| {
            let Some(ui) = ui_weak.upgrade() else {
                return;
            };
            let Ok(idx) = usize::try_from(index) else {
                return;
            };
            let Some(spec) = default_app_specs().get(idx) else {
                return;
            };

            if spec.is_builtin_view() {
                {
                    let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                    guard.select_index(idx);
                    guard.record_activity(format!("Opened built-in {} view.", spec.name));
                    sync_ui(&ui, &guard);
                }
                match spec.id {
                    "files" => {
                        let dir = current_dir
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .clone();
                        refresh_files_ui(&ui, &dir, &current_entries);
                        ui.set_active_view(SharedString::from("files"));
                    }
                    "network" => {
                        refresh_network_ui(&ui);
                        ui.set_active_view(SharedString::from("network"));
                    }
                    "settings" => {
                        let cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner()).clone();
                        refresh_settings_ui(&ui, &cfg, settings_path_act.as_deref());
                        ui.set_active_view(SharedString::from("settings"));
                    }
                    "gaming" => {
                        let lib = game_lib_act
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .clone();
                        let flt = *game_filter_act.lock().unwrap_or_else(|e| e.into_inner());
                        refresh_gaming_ui(&ui, &lib, flt, &game_resolved_act);
                        ui.set_active_view(SharedString::from("gaming"));
                    }
                    "terminal" => {
                        let ts = term_session_act.lock().unwrap_or_else(|e| e.into_inner());
                        let inp = term_input_act.lock().unwrap_or_else(|e| e.into_inner());
                        sync_terminal_ui(&ui, &ts, &inp);
                        let mut kb = shell_kb_act.lock().unwrap_or_else(|e| e.into_inner());
                        kb.set_layout(KeyboardLayout::Terminal);
                        sync_shell_kb_ui(&ui, &kb);
                        ui.set_kb_visible(true);
                        ui.set_active_view(SharedString::from("terminal"));
                    }
                    "diagnostics" => {
                        refresh_diagnostics_ui(&ui);
                        ui.set_active_view(SharedString::from("diagnostics"));
                    }
                    _ => {}
                }
                return;
            }

            let spawn_result = {
                let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                guard.select_index(idx);
                spawn_app(spec)
            };

            match spawn_result {
                Ok((path, mut child)) => {
                    let pid = child.id();
                    {
                        let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                        guard.notice = format!("Launched {} (pid {pid}).", spec.name);
                        guard.record_activity(format!(
                            "Launched {} ({}) pid {pid}.",
                            spec.name,
                            path.display()
                        ));
                        sync_ui(&ui, &guard);
                    }

                    // Reap child off the UI thread and report real exit status back to shell.
                    let app_name = spec.name;
                    let ui_weak = ui_weak.clone();
                    let state = Arc::clone(&state);
                    let _ = thread::Builder::new()
                        .name(format!("cyberdeck-wait-{}", spec.id))
                        .spawn(move || {
                            let msg = match child.wait() {
                                Ok(status) => match status.code() {
                                    Some(code) => format!("{app_name} exited with status {code}."),
                                    None => format!("{app_name} terminated by signal."),
                                },
                                Err(err) => format!("{app_name} wait error: {err}."),
                            };
                            {
                                let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                                guard.notice = msg.clone();
                                guard.record_activity(msg);
                            }
                            let _ = slint::invoke_from_event_loop(move || {
                                if let Some(ui) = ui_weak.upgrade() {
                                    let guard = state.lock().unwrap_or_else(|e| e.into_inner());
                                    sync_ui(&ui, &guard);
                                }
                            });
                        });
                }
                Err(err) => {
                    let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                    let msg = format!("{}: {err}", spec.name);
                    guard.notice = msg.clone();
                    guard.record_activity(format!("Launch skipped for {msg}"));
                    sync_ui(&ui, &guard);
                }
            }
        });
    }

    // Phase 06 view callbacks (Overview, Files, Network, Settings/Power) + Phase 14C nav/term/diag/kb.
    {
        let ui_weak = ui.as_weak();
        ui.on_back_to_overview(move || {
            if let Some(ui) = ui_weak.upgrade() {
                ui.set_active_view(SharedString::from("overview"));
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let term_session = Arc::clone(&term_session);
        let term_input = Arc::clone(&term_input);
        let shell_kb = Arc::clone(&shell_kb);
        let current_dir_nav = Arc::clone(&current_dir);
        let current_entries_nav = Arc::clone(&current_entries);
        let cfg_state_nav = Arc::clone(&cfg_state);
        let settings_path_nav = settings_path.clone();
        ui.on_nav_open_view(move |view_id| {
            let Some(ui) = ui_weak.upgrade() else { return };
            match view_id.as_str() {
                "terminal" => {
                    let ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                    let inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                    sync_terminal_ui(&ui, &ts, &inp);
                    let mut kb = shell_kb.lock().unwrap_or_else(|e| e.into_inner());
                    kb.set_layout(KeyboardLayout::Qwerty);
                    sync_shell_kb_ui(&ui, &kb);
                    ui.set_kb_visible(true);
                    ui.set_active_view(SharedString::from("terminal"));
                }
                "diagnostics" => {
                    refresh_diagnostics_ui(&ui);
                    ui.set_active_view(SharedString::from("diagnostics"));
                }
                "files" => {
                    let dir = current_dir_nav.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    refresh_files_ui(&ui, &dir, &current_entries_nav);
                    ui.set_active_view(SharedString::from("files"));
                }
                "settings" => {
                    let cfg = cfg_state_nav.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    refresh_settings_ui(&ui, &cfg, settings_path_nav.as_deref());
                    ui.set_active_view(SharedString::from("settings"));
                }
                _ => ui.set_active_view(SharedString::from("overview")),
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let term_session = Arc::clone(&term_session);
        let term_input = Arc::clone(&term_input);
        ui.on_term_quick_command(move |cmd| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                let action = ts.execute_line(cmd.as_str());
                let inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                sync_terminal_ui(&ui, &ts, &inp);
                if matches!(action, TerminalAction::Close) {
                    ui.set_kb_visible(false);
                    ui.set_active_view(SharedString::from("overview"));
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let term_session = Arc::clone(&term_session);
        let term_input = Arc::clone(&term_input);
        ui.on_term_run(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let line = {
                    let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                    std::mem::take(&mut *inp)
                };
                let mut ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                let action = ts.execute_line(&line);
                sync_terminal_ui(&ui, &ts, "");
                if matches!(action, TerminalAction::Close) {
                    ui.set_kb_visible(false);
                    ui.set_active_view(SharedString::from("overview"));
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let term_session = Arc::clone(&term_session);
        let term_input = Arc::clone(&term_input);
        ui.on_term_clear(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                ts.clear();
                let inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                sync_terminal_ui(&ui, &ts, &inp);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        ui.on_diag_refresh(move || {
            if let Some(ui) = ui_weak.upgrade() {
                refresh_diagnostics_ui(&ui);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        ui.on_diag_export(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let _ = Command::new("/usr/local/bin/cyberdeck-diag-collect")
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
                refresh_diagnostics_ui(&ui);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let shell_kb = Arc::clone(&shell_kb);
        let term_input = Arc::clone(&term_input);
        let term_session = Arc::clone(&term_session);
        let files_name_input = Arc::clone(&files_name_input);
        ui.on_kb_text(move |txt| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut kb = shell_kb.lock().unwrap_or_else(|e| e.into_inner());
                let out = kb.press_key(KeyKind::Char, txt.as_str());
                if ui.get_active_view().as_str() == "files" {
                    let mut fi = files_name_input.lock().unwrap_or_else(|e| e.into_inner());
                    kb.apply_to_buffer(&mut fi, &out);
                    ui.set_files_name_input(SharedString::from(fi.as_str()));
                } else {
                    let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                    kb.apply_to_buffer(&mut inp, &out);
                    let ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                    sync_terminal_ui(&ui, &ts, &inp);
                }
                sync_shell_kb_ui(&ui, &kb);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let shell_kb = Arc::clone(&shell_kb);
        let term_input = Arc::clone(&term_input);
        let term_session = Arc::clone(&term_session);
        ui.on_kb_action(move |action| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut kb = shell_kb.lock().unwrap_or_else(|e| e.into_inner());
                match action.as_str() {
                    "shift" => { let _ = kb.press_key(KeyKind::Shift, ""); }
                    "caps" => { let _ = kb.press_key(KeyKind::CapsLock, ""); }
                    "ctrl" => { let _ = kb.press_key(KeyKind::Ctrl, ""); }
                    "alt" => { let _ = kb.press_key(KeyKind::Alt, ""); }
                    "backspace" => {
                        let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                        kb.apply_to_buffer(&mut inp, &KeyOutput::Backspace);
                        let ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                        sync_terminal_ui(&ui, &ts, &inp);
                    }
                    "space" => {
                        let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                        inp.push(' ');
                        let ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                        sync_terminal_ui(&ui, &ts, &inp);
                    }
                    "enter" | "confirm" => {
                        drop(kb);
                        ui.invoke_term_run();
                        return;
                    }
                    "up" => {
                        let mut ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                        if let Some(prev) = ts.history_prev() {
                            let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                            *inp = prev;
                            sync_terminal_ui(&ui, &ts, &inp);
                        }
                    }
                    "down" => {
                        let mut ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                        let next = ts.history_next().unwrap_or_default();
                        let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                        *inp = next;
                        sync_terminal_ui(&ui, &ts, &inp);
                    }
                    "hide" => ui.set_kb_visible(false),
                    _ => {}
                }
                sync_shell_kb_ui(&ui, &kb);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let shell_kb = Arc::clone(&shell_kb);
        ui.on_kb_layout_selected(move |layout_name| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut kb = shell_kb.lock().unwrap_or_else(|e| e.into_inner());
                let layout = KeyboardLayout::from_id(layout_name.as_str()).unwrap_or(KeyboardLayout::Qwerty);
                kb.set_layout(layout);
                sync_shell_kb_ui(&ui, &kb);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let shell_kb = Arc::clone(&shell_kb);
        let term_input = Arc::clone(&term_input);
        let term_session = Arc::clone(&term_session);
        let files_name_input = Arc::clone(&files_name_input);
        ui.on_kb_backspace_hold(move |active| {
            if !active { return; }
            if let Some(ui) = ui_weak.upgrade() {
                let mut kb = shell_kb.lock().unwrap_or_else(|e| e.into_inner());
                if ui.get_active_view().as_str() == "files" {
                    let mut fi = files_name_input.lock().unwrap_or_else(|e| e.into_inner());
                    kb.apply_to_buffer(&mut fi, &KeyOutput::Backspace);
                    ui.set_files_name_input(SharedString::from(fi.as_str()));
                } else {
                    let mut inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
                    kb.apply_to_buffer(&mut inp, &KeyOutput::Backspace);
                    let ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
                    sync_terminal_ui(&ui, &ts, &inp);
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let files_selected_idx = Arc::clone(&files_selected_idx);
        let delete_armed = Arc::clone(&delete_armed);
        ui.on_files_navigate_up(move || {
            if let Some(ui) = ui_weak.upgrade() {
                *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
                *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner()) = None;
                ui.set_files_selected_index(-1);
                current_entries.lock().unwrap_or_else(|e| e.into_inner()).clear();
                ui.set_file_entries(ModelRc::from(Rc::new(VecModel::<FileRowData>::from(Vec::new()))));
                let next = {
                    let mut d = current_dir.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(parent) = d.parent() {
                        *d = parent.to_path_buf();
                    }
                    d.clone()
                };
                ui.set_files_current_path(SharedString::from(next.display().to_string()));
                if let Ok(list) = list_directory(&next) {
                    let rows: Vec<FileRowData> = list
                        .iter()
                        .map(|e| FileRowData {
                            name: SharedString::from(e.name.as_str()),
                            kind_label: SharedString::from(if e.is_dir { "DIR" } else { "FILE" }),
                            size_text: SharedString::from(if e.is_dir {
                                "-".to_owned()
                            } else {
                                format_bytes(Some(e.size_bytes))
                            }),
                            is_dir: e.is_dir,
                        })
                        .collect();
                    *current_entries.lock().unwrap_or_else(|e| e.into_inner()) = list;
                    ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(rows))));
                    ui.set_files_status_text(SharedString::from(""));
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let files_selected_idx = Arc::clone(&files_selected_idx);
        let delete_armed = Arc::clone(&delete_armed);
        ui.on_files_open_home(move || {
            if let Some(ui) = ui_weak.upgrade() {
                *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
                *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner()) = None;
                ui.set_files_selected_index(-1);
                current_entries.lock().unwrap_or_else(|e| e.into_inner()).clear();
                ui.set_file_entries(ModelRc::from(Rc::new(VecModel::<FileRowData>::from(Vec::new()))));
                let home = resolve_user_home();
                *current_dir.lock().unwrap_or_else(|e| e.into_inner()) = home.clone();
                ui.set_files_current_path(SharedString::from(home.display().to_string()));
                if let Ok(list) = list_directory(&home) {
                    let rows: Vec<FileRowData> = list
                        .iter()
                        .map(|e| FileRowData {
                            name: SharedString::from(e.name.as_str()),
                            kind_label: SharedString::from(if e.is_dir { "DIR" } else { "FILE" }),
                            size_text: SharedString::from(if e.is_dir {
                                "-".to_owned()
                            } else {
                                format_bytes(Some(e.size_bytes))
                            }),
                            is_dir: e.is_dir,
                        })
                        .collect();
                    *current_entries.lock().unwrap_or_else(|e| e.into_inner()) = list;
                    ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(rows))));
                    ui.set_files_status_text(SharedString::from(""));
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let cfg_state = Arc::clone(&cfg_state);
        let files_selected_idx = Arc::clone(&files_selected_idx);
        let delete_armed = Arc::clone(&delete_armed);
        ui.on_files_open_managed(move |kind| {
            if let Some(ui) = ui_weak.upgrade() {
                *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
                *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner()) = None;
                ui.set_files_selected_index(-1);
                current_entries.lock().unwrap_or_else(|e| e.into_inner()).clear();
                ui.set_file_entries(ModelRc::from(Rc::new(VecModel::<FileRowData>::from(Vec::new()))));
                let home = resolve_user_home();
                let sub = {
                    let cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner());
                    match kind.as_str() {
                        "projects" => cfg.projects_dir.clone(),
                        "games" => cfg.games_dir.clone(),
                        "captures" => cfg.captures_dir.clone(),
                        _ => return,
                    }
                };
                match validate_managed_subpath(&home, &sub) {
                    Ok(target) => {
                        if let Err(err) = std::fs::create_dir_all(&target) {
                            ui.set_files_status_text(SharedString::from(err.to_string()));
                            return;
                        }
                        *current_dir.lock().unwrap_or_else(|e| e.into_inner()) = target.clone();
                        ui.set_files_current_path(SharedString::from(target.display().to_string()));
                        if let Ok(list) = list_directory(&target) {
                            let rows: Vec<FileRowData> = list
                                .iter()
                                .map(|e| FileRowData {
                                    name: SharedString::from(e.name.as_str()),
                                    kind_label: SharedString::from(if e.is_dir {
                                        "DIR"
                                    } else {
                                        "FILE"
                                    }),
                                    size_text: SharedString::from(if e.is_dir {
                                        "-".to_owned()
                                    } else {
                                        format_bytes(Some(e.size_bytes))
                                    }),
                                    is_dir: e.is_dir,
                                })
                                .collect();
                            *current_entries.lock().unwrap_or_else(|e| e.into_inner()) = list;
                            ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(rows))));
                            ui.set_files_status_text(SharedString::from(""));
                        }
                    }
                    Err(err) => ui.set_files_status_text(SharedString::from(err.to_string())),
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let files_selected_idx = Arc::clone(&files_selected_idx);
        let files_name_input = Arc::clone(&files_name_input);
        let delete_armed = Arc::clone(&delete_armed);
        ui.on_files_entry_clicked(move |idx| {
            let Some(ui) = ui_weak.upgrade() else { return };
            *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
            let Ok(i) = usize::try_from(idx) else { return };
            let prev_sel = *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner());
            let (is_dir, dir_opt, entry_name) = {
                let entries = current_entries.lock().unwrap_or_else(|e| e.into_inner());
                match entries.get(i) {
                    Some(e) => (e.is_dir, e.is_dir.then(|| e.path.clone()), e.name.clone()),
                    None => return,
                }
            };
            // First tap selects item for CRUD actions; second tap on a folder opens it.
            if prev_sel != Some(i) || !is_dir {
                *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner()) = Some(i);
                ui.set_files_selected_index(idx);
                *files_name_input.lock().unwrap_or_else(|e| e.into_inner()) = entry_name.clone();
                ui.set_files_name_input(SharedString::from(entry_name.as_str()));
                ui.set_files_status_text(SharedString::from(format!("Selected: {entry_name}")));
                return;
            }
            if let Some(dir) = dir_opt {
                *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner()) = None;
                ui.set_files_selected_index(-1);
                *current_dir.lock().unwrap_or_else(|e| e.into_inner()) = dir.clone();
                ui.set_files_current_path(SharedString::from(dir.display().to_string()));
                current_entries.lock().unwrap_or_else(|e| e.into_inner()).clear();
                ui.set_file_entries(ModelRc::from(Rc::new(VecModel::<FileRowData>::from(Vec::new()))));
                match list_directory(&dir) {
                    Ok(list) => {
                        let rows: Vec<FileRowData> = list
                            .iter()
                            .map(|e| FileRowData {
                                name: SharedString::from(e.name.as_str()),
                                kind_label: SharedString::from(if e.is_dir {
                                    "DIR"
                                } else {
                                    "FILE"
                                }),
                                size_text: SharedString::from(if e.is_dir {
                                    "-".to_owned()
                                } else {
                                    format_bytes(Some(e.size_bytes))
                                }),
                                is_dir: e.is_dir,
                            })
                            .collect();
                        *current_entries.lock().unwrap_or_else(|e| e.into_inner()) = list;
                        ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(rows))));
                        ui.set_files_status_text(SharedString::from(""));
                    }
                    Err(err) => ui.set_files_status_text(SharedString::from(err.to_string())),
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let files_name_input = Arc::clone(&files_name_input);
        let files_selected_idx = Arc::clone(&files_selected_idx);
        let refresh_files = {
            let ui_weak = ui_weak.clone();
            let current_dir = Arc::clone(&current_dir);
            let current_entries = Arc::clone(&current_entries);
            let files_selected_idx = Arc::clone(&files_selected_idx);
            let delete_armed = Arc::clone(&delete_armed);
            move |msg: String| {
                *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
                let Some(ui) = ui_weak.upgrade() else { return };
                let dir = current_dir.lock().unwrap_or_else(|e| e.into_inner()).clone();
                if let Ok(list) = list_directory(&dir) {
                    let rows: Vec<FileRowData> = list
                        .iter()
                        .map(|e| FileRowData {
                            name: SharedString::from(e.name.as_str()),
                            kind_label: SharedString::from(if e.is_dir { "DIR" } else { "FILE" }),
                            size_text: SharedString::from(if e.is_dir { "-".to_owned() } else { format_bytes(Some(e.size_bytes)) }),
                            is_dir: e.is_dir,
                        })
                        .collect();
                    *current_entries.lock().unwrap_or_else(|e| e.into_inner()) = list;
                    ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(rows))));
                }
                *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner()) = None;
                ui.set_files_selected_index(-1);
                ui.set_files_status_text(SharedString::from(msg));
            }
        };

        {
            let current_dir = Arc::clone(&current_dir);
            let files_name_input = Arc::clone(&files_name_input);
            let rf = refresh_files.clone();
            ui.on_files_create_folder(move || {
                let base = current_dir.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let name = files_name_input.lock().unwrap_or_else(|e| e.into_inner()).trim().to_owned();
                if name.is_empty() { rf("Enter folder name using KB first.".to_owned()); return; }
                match cyberdeck_shell::files::create_directory(&base, "", &name) {
                    Ok(_) => rf(format!("Created folder: {name}")),
                    Err(e) => rf(e.to_string()),
                }
            });
        }
        {
            let current_dir = Arc::clone(&current_dir);
            let current_entries = Arc::clone(&current_entries);
            let files_selected_idx = Arc::clone(&files_selected_idx);
            let files_name_input = Arc::clone(&files_name_input);
            let rf = refresh_files.clone();
            ui.on_files_rename_selected(move || {
                let base = current_dir.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let sel = *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner());
                let new_name = files_name_input.lock().unwrap_or_else(|e| e.into_inner()).trim().to_owned();
                let Some(old_name) = sel.and_then(|i| current_entries.lock().unwrap_or_else(|e| e.into_inner()).get(i).map(|e| e.name.clone())) else {
                    rf("Select an item first.".to_owned()); return;
                };
                match cyberdeck_shell::files::rename_entry(&base, &old_name, &new_name) {
                    Ok(_) => rf(format!("Renamed to: {new_name}")),
                    Err(e) => rf(e.to_string()),
                }
            });
        }
        {
            let current_dir = Arc::clone(&current_dir);
            let current_entries = Arc::clone(&current_entries);
            let files_selected_idx = Arc::clone(&files_selected_idx);
            let rf = refresh_files.clone();
            ui.on_files_copy_selected(move || {
                let base = current_dir.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let sel = *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner());
                let Some(ent) = sel.and_then(|i| current_entries.lock().unwrap_or_else(|e| e.into_inner()).get(i).cloned()) else {
                    rf("Select a file first.".to_owned()); return;
                };
                if ent.is_dir { rf("Copy supports files only.".to_owned()); return; }
                let dst_name = format!("{}.copy", ent.name);
                match cyberdeck_shell::files::copy_file_managed(&base, &ent.name, &dst_name) {
                    Ok(_) => rf(format!("Copied to: {dst_name}")),
                    Err(e) => rf(e.to_string()),
                }
            });
        }
        {
            let ui_weak_d = ui_weak.clone();
            let current_dir = Arc::clone(&current_dir);
            let current_entries = Arc::clone(&current_entries);
            let files_selected_idx = Arc::clone(&files_selected_idx);
            let delete_armed = Arc::clone(&delete_armed);
            let rf = refresh_files;
            ui.on_files_delete_selected(move || {
                let base = current_dir.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let sel = *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner());
                let Some(ent) = sel.and_then(|i| current_entries.lock().unwrap_or_else(|e| e.into_inner()).get(i).cloned()) else {
                    rf("Select an item first.".to_owned()); return;
                };
                let identity = match cyberdeck_shell::files::delete_identity(&base, &ent.name) {
                    Ok(identity) => identity,
                    Err(err) => { rf(err.to_string()); return; }
                };
                let armed = delete_armed.lock().unwrap_or_else(|e| e.into_inner()).clone();
                if armed.as_ref() != Some(&identity) {
                    *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = Some(identity);
                    if let Some(ui) = ui_weak_d.upgrade() {
                        ui.set_files_status_text(SharedString::from(format!("Tap Delete again to confirm: {}", ent.name)));
                    }
                    return;
                }
                *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
                match cyberdeck_shell::files::delete_entry_managed(&base, &ent.name, true) {
                    Ok(_) => rf(format!("Deleted: {}", ent.name)),
                    Err(e) => rf(e.to_string()),
                }
            });
        }
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let current_entries = Arc::clone(&current_entries);
        let files_selected_idx = Arc::clone(&files_selected_idx);
        let delete_armed = Arc::clone(&delete_armed);
        ui.on_files_open_selected(move || {
            let Some(ui) = ui_weak.upgrade() else { return };
            *delete_armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
            let base = current_dir.lock().unwrap_or_else(|e| e.into_inner()).clone();
            let sel = *files_selected_idx.lock().unwrap_or_else(|e| e.into_inner());
            let Some(entry) = sel.and_then(|i| current_entries.lock().unwrap_or_else(|e| e.into_inner()).get(i).cloned()) else {
                ui.set_files_status_text(SharedString::from("Select a file first."));
                return;
            };
            let mut cmd = match cyberdeck_shell::files::open_file_command(&base, &entry.name) {
                Ok(cmd) => cmd,
                Err(err) => { ui.set_files_status_text(SharedString::from(err.to_string())); return; }
            };
            match cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn() {
                Ok(mut child) => {
                    ui.set_files_status_text(SharedString::from(format!("Opening {}…", entry.name)));
                    thread::spawn(move || { let _ = child.wait(); });
                }
                Err(err) => ui.set_files_status_text(SharedString::from(format!("Unable to open: {err}"))),
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let current_dir = Arc::clone(&current_dir);
        let term_session = Arc::clone(&term_session);
        let term_input = Arc::clone(&term_input);
        let shell_kb = Arc::clone(&shell_kb);
        ui.on_files_open_terminal_here(move || {
            let Some(ui) = ui_weak.upgrade() else { return };
            let dir = current_dir
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            let mut ts = term_session.lock().unwrap_or_else(|e| e.into_inner());
            let _ = ts.execute_line(&format!("cd '{}'", dir.display()));
            let inp = term_input.lock().unwrap_or_else(|e| e.into_inner());
            sync_terminal_ui(&ui, &ts, &inp);
            let mut kb = shell_kb.lock().unwrap_or_else(|e| e.into_inner());
            kb.set_layout(KeyboardLayout::Qwerty);
            sync_shell_kb_ui(&ui, &kb);
            ui.set_kb_visible(true);
            ui.set_active_view(SharedString::from("terminal"));
        });
    }
    {
        let ui_weak = ui.as_weak();
        ui.on_net_refresh(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let net = probe_network_provider();
                ui.set_net_provider_name(SharedString::from(net.provider));
                ui.set_net_provider_detail(SharedString::from(net.detail));
                ui.set_net_wifi_available(net.wifi_available);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let cfg_state = Arc::clone(&cfg_state);
        ui.on_cfg_adjust_poll(move |delta| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner());
                let next = (cfg.poll_interval_ms as i64 + delta as i64)
                    .clamp(MIN_POLL_INTERVAL_MS as i64, MAX_POLL_INTERVAL_MS as i64)
                    as u64;
                cfg.poll_interval_ms = next;
                if cfg.hidden_poll_interval_ms < next {
                    cfg.hidden_poll_interval_ms = next;
                }
                ui.set_cfg_poll_interval_ms(cfg.poll_interval_ms as i32);
                ui.set_cfg_hidden_poll_interval_ms(cfg.hidden_poll_interval_ms as i32);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let cfg_state = Arc::clone(&cfg_state);
        ui.on_cfg_adjust_hidden_poll(move |delta| {
            if let Some(ui) = ui_weak.upgrade() {
                let mut cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner());
                let next = (cfg.hidden_poll_interval_ms as i64 + delta as i64).clamp(
                    cfg.poll_interval_ms as i64,
                    MAX_HIDDEN_POLL_INTERVAL_MS as i64,
                ) as u64;
                cfg.hidden_poll_interval_ms = next;
                ui.set_cfg_hidden_poll_interval_ms(cfg.hidden_poll_interval_ms as i32);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let cfg_state = Arc::clone(&cfg_state);
        ui.on_cfg_toggle_compact(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let mut cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner());
                cfg.compact_mode = !cfg.compact_mode;
                ui.set_cfg_compact_mode(cfg.compact_mode);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let cfg_state = Arc::clone(&cfg_state);
        let settings_path_save = settings_path.clone();
        ui.on_cfg_save(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let cfg = cfg_state.lock().unwrap_or_else(|e| e.into_inner()).clone();
                match settings_path_save.as_deref() {
                    Some(path) => match atomic_write_settings(path, &cfg) {
                        Ok(()) => ui.set_cfg_settings_status(SharedString::from(format!(
                            "Saved atomically to {}",
                            path.display()
                        ))),
                        Err(err) => ui.set_cfg_settings_status(SharedString::from(err.to_string())),
                    },
                    None => ui.set_cfg_settings_status(SharedString::from(
                        "Cannot determine XDG_CONFIG_HOME/HOME path".to_owned(),
                    )),
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let cfg_state = Arc::clone(&cfg_state);
        let settings_path_reload = settings_path.clone();
        ui.on_cfg_reload(move || {
            if let Some(ui) = ui_weak.upgrade() {
                if let Some(path) = settings_path_reload.as_deref() {
                    match load_settings(path) {
                        Ok(loaded) => {
                            *cfg_state.lock().unwrap_or_else(|e| e.into_inner()) = loaded.clone();
                            ui.set_cfg_poll_interval_ms(loaded.poll_interval_ms as i32);
                            ui.set_cfg_hidden_poll_interval_ms(
                                loaded.hidden_poll_interval_ms as i32,
                            );
                            ui.set_cfg_compact_mode(loaded.compact_mode);
                            ui.set_cfg_settings_status(SharedString::from(
                                "Reloaded validated TOML settings.".to_owned(),
                            ));
                        }
                        Err(err) => ui.set_cfg_settings_status(SharedString::from(err.to_string())),
                    }
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        ui.on_cfg_confirm_power(move |action| {
            if let Some(ui) = ui_weak.upgrade() {
                let act = match action.as_str() {
                    "reboot" => PowerAction::Reboot,
                    "poweroff" => PowerAction::PowerOff,
                    _ => return,
                };
                match request_power_action(act, true) {
                    Ok(()) => ui.set_cfg_settings_status(SharedString::from(format!(
                        "Requested {action} via systemd-logind."
                    ))),
                    Err(err) => ui.set_cfg_settings_status(SharedString::from(err.to_string())),
                }
            }
        });
    }

    // Phase 07 Gaming view callbacks.
    {
        let ui_weak = ui.as_weak();
        let game_lib = Arc::clone(&game_lib);
        let game_filter = Arc::clone(&game_filter);
        let game_resolved = Arc::clone(&game_resolved);
        ui.on_game_filter_changed(move |f| {
            if let Some(ui) = ui_weak.upgrade() {
                let flt = match f.as_str() {
                    "favorites" => GameFilter::Favorites,
                    "recent" => GameFilter::Recent,
                    _ => GameFilter::All,
                };
                *game_filter.lock().unwrap_or_else(|e| e.into_inner()) = flt;
                let lib = game_lib.lock().unwrap_or_else(|e| e.into_inner()).clone();
                refresh_gaming_ui(&ui, &lib, flt, &game_resolved);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let game_lib = Arc::clone(&game_lib);
        let game_filter = Arc::clone(&game_filter);
        let game_resolved = Arc::clone(&game_resolved);
        let game_lib_path_reload = game_lib_path.clone();
        ui.on_game_reload(move || {
            if let Some(ui) = ui_weak.upgrade() {
                if let Some(p) = game_lib_path_reload.as_deref() {
                    match load_library(p) {
                        Ok(loaded) => {
                            *game_lib.lock().unwrap_or_else(|e| e.into_inner()) = loaded.clone();
                            let flt = *game_filter.lock().unwrap_or_else(|e| e.into_inner());
                            refresh_gaming_ui(&ui, &loaded, flt, &game_resolved);
                            ui.set_game_status_text(SharedString::from("Reloaded games.toml."));
                        }
                        Err(err) => ui.set_game_status_text(SharedString::from(err.to_string())),
                    }
                }
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let game_lib = Arc::clone(&game_lib);
        let game_filter = Arc::clone(&game_filter);
        let game_resolved = Arc::clone(&game_resolved);
        let game_lib_path_fav = game_lib_path.clone();
        ui.on_game_toggle_favorite(move |idx| {
            let Some(ui) = ui_weak.upgrade() else { return };
            let Ok(i) = usize::try_from(idx) else { return };
            let target_id = {
                let list = game_resolved.lock().unwrap_or_else(|e| e.into_inner());
                list.get(i).map(|r| r.entry.id.clone())
            };
            if let Some(id) = target_id {
                let updated = {
                    let mut lib = game_lib.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(e) = lib.entries.iter_mut().find(|x| x.id == id) {
                        e.favorite = !e.favorite;
                    }
                    lib.clone()
                };
                if let Some(p) = game_lib_path_fav.as_deref() {
                    let _ = atomic_save_library(p, &updated);
                }
                let flt = *game_filter.lock().unwrap_or_else(|e| e.into_inner());
                refresh_gaming_ui(&ui, &updated, flt, &game_resolved);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let game_lib = Arc::clone(&game_lib);
        let game_resolved = Arc::clone(&game_resolved);
        ui.on_game_launch(move |idx| {
            let Some(ui) = ui_weak.upgrade() else { return };
            let Ok(i) = usize::try_from(idx) else { return };
            let item = {
                let list = game_resolved.lock().unwrap_or_else(|e| e.into_inner());
                list.get(i).cloned()
            };
            let Some(entry) = item else { return };
            let (Some(rom), Some(core_so), Some(ra_bin)) = (
                entry.rom_path,
                entry.core_so_path,
                resolve_retroarch_binary(),
            ) else {
                ui.set_game_status_text(SharedString::from(entry.detail));
                return;
            };
            let saves_dir = {
                let lib = game_lib.lock().unwrap_or_else(|e| e.into_inner());
                std::path::PathBuf::from(&lib.saves_dir)
            };
            let Ok(argv) = cyberdeck_shell::gaming::build_retroarch_argv(&core_so, &rom) else {
                return;
            };
            let _ = std::fs::create_dir_all(&saves_dir);
            match Command::new(&ra_bin)
                .args(&argv)
                .current_dir(&saves_dir)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(mut child) => {
                    ui.set_game_status_text(SharedString::from(format!(
                        "Launched {} via RetroArch (pid {}).",
                        entry.entry.title,
                        child.id()
                    )));
                    let ui_weak2 = ui_weak.clone();
                    let title = entry.entry.title.clone();
                    let started = std::time::Instant::now();
                    let _ = thread::spawn(move || {
                        let code = child.wait().ok().and_then(|s| s.code());
                        let secs = started.elapsed().as_secs();
                        let _ = slint::invoke_from_event_loop(move || {
                            if let Some(ui) = ui_weak2.upgrade() {
                                ui.set_game_status_text(SharedString::from(format!(
                                    "{title} exited (code {:?}, {secs}s).",
                                    code
                                )));
                            }
                        });
                    });
                }
                Err(err) => ui.set_game_status_text(SharedString::from(err.to_string())),
            }
        });
    }

    // Explicit Retry/Refresh control (top bar button or R key).
    {
        let ipc_tx_trigger = Arc::new(Mutex::new(Some(ipc_worker)));
        let ui_weak = ui.as_weak();
        let state = Arc::clone(&state);
        let worker_for_retry = Arc::clone(&ipc_tx_trigger);
        ui.on_retry_requested(move || {
            {
                let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                guard.mark_loading();
                guard.record_activity("Manual telemetry refresh requested.".to_owned());
                if let Some(ui) = ui_weak.upgrade() {
                    sync_ui(&ui, &guard);
                }
            }
            if let Some(worker) = worker_for_retry
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .as_ref()
            {
                worker.refresh_now();
            }
        });

        // Clean display-safe exit back to local terminal/session.
        let ui_weak_exit = ui.as_weak();
        ui.on_exit_requested(move || {
            if let Some(ui) = ui_weak_exit.upgrade() {
                let _ = ui.hide();
            }
            let _ = slint::quit_event_loop();
        });

        let run_result = ui.run();
        if let Some(worker) = ipc_tx_trigger
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            worker.shutdown();
        }
        run_result?;
    }

    Ok(())
}

fn to_app_entry_data(entry: &AppEntry) -> AppEntryData {
    AppEntryData {
        id: SharedString::from(entry.id),
        slot_label: SharedString::from(entry.slot_label),
        name: SharedString::from(entry.name),
        subtitle: SharedString::from(entry.subtitle),
        availability_label: SharedString::from(entry.availability_label.as_str()),
        is_available: entry.is_available,
        is_optional: entry.is_optional,
        command_summary: SharedString::from(entry.command_summary.as_str()),
        status_detail: SharedString::from(entry.status_detail.as_str()),
        category: SharedString::from(entry.category),
        icon_kind: SharedString::from(entry.icon_kind),
    }
}

fn refresh_files_ui(
    ui: &CyberDeckShell,
    dir: &std::path::Path,
    current_entries: &Arc<Mutex<Vec<DirEntryInfo>>>,
) {
    ui.set_files_current_path(SharedString::from(dir.display().to_string()));
    match list_directory(dir) {
        Ok(list) => {
            let rows: Vec<FileRowData> = list
                .iter()
                .map(|e| FileRowData {
                    name: SharedString::from(e.name.as_str()),
                    kind_label: SharedString::from(if e.is_dir { "DIR" } else { "FILE" }),
                    size_text: SharedString::from(if e.is_dir {
                        "-".to_owned()
                    } else {
                        format_bytes(Some(e.size_bytes))
                    }),
                    is_dir: e.is_dir,
                })
                .collect();
            *current_entries.lock().unwrap_or_else(|e| e.into_inner()) = list;
            ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(rows))));
            ui.set_files_status_text(SharedString::from(""));
        }
        Err(err) => {
            ui.set_file_entries(ModelRc::from(Rc::new(VecModel::from(Vec::new()))));
            ui.set_files_status_text(SharedString::from(err.to_string()));
        }
    }
}

fn refresh_network_ui(ui: &CyberDeckShell) {
    let net = probe_network_provider();
    ui.set_net_provider_name(SharedString::from(net.provider));
    ui.set_net_provider_detail(SharedString::from(net.detail));
    ui.set_net_wifi_available(net.wifi_available);
}

fn refresh_settings_ui(
    ui: &CyberDeckShell,
    cfg: &ShellSettings,
    settings_path: Option<&std::path::Path>,
) {
    ui.set_cfg_poll_interval_ms(cfg.poll_interval_ms as i32);
    ui.set_cfg_hidden_poll_interval_ms(cfg.hidden_poll_interval_ms as i32);
    ui.set_cfg_compact_mode(cfg.compact_mode);
    ui.set_cfg_settings_path(SharedString::from(
        settings_path
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| "Unavailable".to_owned()),
    ));
    let pwr = query_power_capabilities();
    ui.set_cfg_can_reboot(pwr.can_reboot && cfg.allow_reboot);
    ui.set_cfg_can_poweroff(pwr.can_poweroff && cfg.allow_poweroff);
    ui.set_cfg_power_detail(SharedString::from(pwr.detail));
}

fn refresh_gaming_ui(
    ui: &CyberDeckShell,
    lib: &GameLibrary,
    filter: GameFilter,
    resolved_store: &Arc<Mutex<Vec<ResolvedGameEntry>>>,
) {
    let all: Vec<ResolvedGameEntry> = lib
        .entries
        .iter()
        .map(|e| resolve_game_entry(lib, e))
        .collect();
    let filtered = filter_entries(&all, filter);
    let rows: Vec<GameRowData> = filtered
        .iter()
        .map(|r| GameRowData {
            id: SharedString::from(r.entry.id.as_str()),
            title: SharedString::from(r.entry.title.as_str()),
            core_id: SharedString::from(r.entry.core_id.as_str()),
            status_label: SharedString::from(r.status.label()),
            is_ready: r.status == cyberdeck_shell::gaming::EntryStatus::Ready,
            favorite: r.entry.favorite,
            detail: SharedString::from(r.detail.as_str()),
        })
        .collect();
    *resolved_store.lock().unwrap_or_else(|e| e.into_inner()) = filtered;
    ui.set_game_library_root(SharedString::from(lib.library_root.as_str()));
    ui.set_game_entries(ModelRc::from(Rc::new(VecModel::from(rows))));

    let inputs = detect_input_devices();
    let input_summary = if inputs.is_empty() {
        "No physical controller detected".to_owned()
    } else {
        inputs.join(", ")
    };
    ui.set_game_input_summary(SharedString::from(input_summary));

    let ml = probe_moonlight_status();
    ui.set_game_moonlight_installed(ml.installed);
    ui.set_game_moonlight_detail(SharedString::from(ml.detail));
}

fn sync_ui(ui: &CyberDeckShell, state: &ShellState) {
    let app_models: Vec<AppEntryData> = state.apps.iter().map(to_app_entry_data).collect();
    ui.set_apps(ModelRc::from(Rc::new(VecModel::from(app_models))));
    ui.set_selected_index(state.selected_index as i32);
    if let Some(selected) = state.selected_app() {
        ui.set_selected_app(to_app_entry_data(selected));
    }

    ui.set_conn_label(SharedString::from(state.connection.label()));
    ui.set_conn_live(state.connection.is_live());
    ui.set_conn_warning(state.connection.is_warning());
    ui.set_conn_detail(SharedString::from(state.connection.detail()));
    ui.set_ipc_endpoint(SharedString::from(state.ipc_endpoint.as_str()));
    ui.set_sample_info(SharedString::from(state.sample_info()));
    ui.set_warning_info(SharedString::from(state.warning_info()));

    let cpu = state.cpu_metric();
    ui.set_cpu_text(SharedString::from(cpu.text));
    ui.set_cpu_known(cpu.known);

    let mem = state.memory_metric();
    ui.set_mem_text(SharedString::from(mem.text));
    ui.set_mem_known(mem.known);

    let bat = state.battery_metric();
    ui.set_bat_text(SharedString::from(bat.text));
    ui.set_bat_known(bat.known);

    let temp = state.temperature_metric();
    ui.set_temp_text(SharedString::from(temp.text));
    ui.set_temp_known(temp.known);

    let uptime = state.uptime_metric();
    ui.set_uptime_text(SharedString::from(uptime.text));
    ui.set_uptime_known(uptime.known);

    ui.set_activity_line_0(SharedString::from(state.activity_line(0)));
    ui.set_activity_line_1(SharedString::from(state.activity_line(1)));
    ui.set_activity_line_2(SharedString::from(state.activity_line(2)));

    let net_models: Vec<NetworkEntryData> = state
        .formatted_networks()
        .into_iter()
        .map(|n| NetworkEntryData {
            name: SharedString::from(n.name),
            state_label: SharedString::from(n.state_label),
            traffic_summary: SharedString::from(n.traffic_summary),
        })
        .collect();
    ui.set_networks(ModelRc::from(Rc::new(VecModel::from(net_models))));
    ui.set_notice_text(SharedString::from(state.notice.as_str()));
}

fn sync_terminal_ui(ui: &CyberDeckShell, ts: &TerminalSession, input: &str) {
    ui.set_term_cwd(SharedString::from(ts.cwd_display()));
    ui.set_term_output(SharedString::from(ts.transcript_text()));
    ui.set_term_input(SharedString::from(input));
    let has_err = ts.lines().last().is_some_and(|l| l.kind == "err");
    ui.set_term_has_error(has_err);
    ui.set_term_status(SharedString::from(if has_err { "Error" } else { "Ready" }));
}

fn sync_shell_kb_ui(ui: &CyberDeckShell, kb: &KeyboardState) {
    ui.set_kb_layout(SharedString::from(kb.layout.as_str()));
    ui.set_kb_shift(kb.shift_active);
    ui.set_kb_caps(kb.caps_lock);
    ui.set_kb_ctrl(kb.ctrl_active);
    ui.set_kb_alt(kb.alt_active);
}

fn refresh_diagnostics_ui(ui: &CyberDeckShell) {
    let touch = probe_touchscreen_devices();
    ui.set_diag_touch_status(SharedString::from(touch.status_label));
    let drm_ok = std::path::Path::new("/dev/dri/card0").exists();
    ui.set_diag_drm_status(SharedString::from(if drm_ok { "card0 OK (sw)" } else { "NO DRM" }));
    let usb_ok = std::path::Path::new("/run/cyberdeck-dev/dev.key").exists();
    ui.set_diag_usb_status(SharedString::from(if usb_ok {
        "Key present (verify gadget bind)"
    } else {
        "Disabled"
    }));
    let mem = std::fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|s| s.lines().find(|l| l.starts_with("MemAvailable:")).map(str::to_owned))
        .unwrap_or_else(|| "Unknown".to_owned());
    ui.set_diag_mem_status(SharedString::from(mem));
    ui.set_diag_services_status(SharedString::from("See snapshot"));
    let summary = std::fs::read_to_string("/run/cyberdeck-diag/latest.txt")
        .unwrap_or_else(|_| "No /run/cyberdeck-diag/latest.txt snapshot yet. Tap 'Export Snapshot'.".to_owned());
    ui.set_diag_summary(SharedString::from(summary));
}
