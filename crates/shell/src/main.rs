//! CyberDeck OS native Rust + Slint shell binary.
//!
//! Runs as a non-root Wayland client under Cage on Linux (software renderer).
//! Blocking IPC and child-exit waiting stay off the UI thread; UI updates are
//! marshaled safely through `slint::invoke_from_event_loop`.

use cyberdeck_shell::cli::{parse_args, usage_text, CliAction, ShellView};
use cyberdeck_shell::ipc::{configured_endpoint_label, IpcEvent, IpcWorker};
use cyberdeck_shell::launcher::{default_app_specs, spawn_app};
use cyberdeck_shell::state::{AppEntry, ShellState};
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::process::ExitCode;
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

    {
        let guard = state.lock().unwrap_or_else(|e| e.into_inner());
        sync_ui(&ui, &guard);
    }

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
