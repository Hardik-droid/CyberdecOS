#![forbid(unsafe_code)]
//! CyberDeck OS Phase 05 shell library modules.
//!
//! Kept decoupled from the Slint runtime so state transitions, protocol framing,
//! launcher safety, and restart-cap backoff can be unit-tested on any host.

pub mod cli;
pub mod dev;
pub mod files;
pub mod gaming;
pub mod homelab;
pub mod ipc;
pub mod launcher;
pub mod network;
pub mod power;
pub mod protocol;
pub mod security;
pub mod settings;
pub mod state;

#[cfg(test)]
mod tests {
    use crate::cli::{parse_args, CliAction, CliError, ShellView};
    use crate::ipc::retry_backoff_secs;
    use crate::launcher::{
        default_app_specs, validate_command_spec, LaunchError, RestartDecision, RestartTracker,
    };
    use crate::protocol::{
        decode_response_line, encode_request_line, Action, NetworkInterface, Request, ResponseData,
        SystemSnapshot, MAX_MESSAGE_BYTES, PROTOCOL_VERSION, SNAPSHOT_SCHEMA_VERSION,
    };
    use crate::state::{
        format_battery, format_bytes, format_cpu, format_memory, format_temperature, format_uptime,
        AppEntry, ConnectionState, ShellState,
    };
    use std::time::{Duration, Instant};

    fn sample_entries() -> Vec<AppEntry> {
        vec![
            AppEntry {
                id: "terminal",
                slot_label: "01",
                name: "Terminal",
                subtitle: "Wayland shell console",
                category: "core",
                icon_kind: "terminal",
                is_optional: false,
                is_available: false,
                availability_label: "UNAVAILABLE".to_owned(),
                command_summary: "test".to_owned(),
                status_detail: "not found".to_owned(),
            },
            AppEntry {
                id: "files",
                slot_label: "02",
                name: "Files",
                subtitle: "Local file browser",
                category: "core",
                icon_kind: "files",
                is_optional: false,
                is_available: false,
                availability_label: "UNAVAILABLE".to_owned(),
                command_summary: "test".to_owned(),
                status_detail: "not found".to_owned(),
            },
        ]
    }

    fn live_snapshot_with_nulls() -> SystemSnapshot {
        SystemSnapshot {
            schema_version: SNAPSHOT_SCHEMA_VERSION,
            sampled_at_unix_ms: 1_766_280_000_000,
            cpu_percent: Some(24.6),
            memory_total_bytes: Some(2 * 1024 * 1024 * 1024),
            memory_available_bytes: Some(1_280 * 1024 * 1024),
            uptime_seconds: Some(3_725),
            battery_percent: None,
            temperature_celsius: None,
            network: vec![NetworkInterface {
                name: "eth0".to_owned(),
                operstate: Some("up".to_owned()),
                rx_bytes: Some(2048),
                tx_bytes: Some(512),
                rx_bytes_per_sec: Some(100.0),
                tx_bytes_per_sec: Some(25.0),
                counter_reset: false,
            }],
            warnings: vec!["No battery present".to_owned()],
        }
    }

    #[test]
    fn state_transitions_loading_live_unknown_retry_offline() {
        let mut st = ShellState::with_entries("Socket: test".to_owned(), sample_entries());
        assert_eq!(st.connection, ConnectionState::Loading);
        assert_eq!(st.cpu_metric().text, "Unknown");
        assert!(!st.cpu_metric().known);
        assert_eq!(st.battery_metric().text, "Unknown");
        assert_eq!(st.activity_line(0), "No session events recorded yet.");

        st.apply_snapshot(live_snapshot_with_nulls());
        assert!(st.connection.is_live());
        assert_eq!(st.connection.label(), "LIVE");
        assert_eq!(st.cpu_metric().text, "25%");
        assert!(st.cpu_metric().known);
        assert_eq!(st.memory_metric().text, "0.8/2.0G");
        assert_eq!(st.uptime_metric().text, "1h 02m");
        // Missing VM battery and thermal readings MUST remain Unknown, never faked.
        assert_eq!(st.battery_metric().text, "Unknown");
        assert!(!st.battery_metric().known);
        assert_eq!(st.temperature_metric().text, "Unknown");
        assert!(!st.temperature_metric().known);
        assert_eq!(st.formatted_networks().len(), 1);
        assert_eq!(st.formatted_networks()[0].name, "eth0");
        assert_eq!(st.warning_info(), "Warning: No battery present");

        st.mark_retry("connection refused", 2, 4);
        assert_eq!(st.connection.label(), "RETRY");
        assert!(st.connection.is_warning());
        assert!(st.snapshot.is_none());
        assert_eq!(st.cpu_metric().text, "Unknown");

        st.mark_offline("unsupported host");
        assert_eq!(st.connection.label(), "OFFLINE");
        assert!(st.connection.is_warning());
        assert!(st.activity_line(0).contains("IPC offline"));
    }

    #[test]
    fn metric_formatters_reject_invalid_values() {
        assert_eq!(format_cpu(Some(f32::NAN)).text, "Unknown");
        assert_eq!(format_cpu(Some(-1.0)).text, "Unknown");
        assert_eq!(format_cpu(Some(105.0)).text, "Unknown");
        assert_eq!(format_memory(Some(0), Some(0)).text, "Unknown");
        assert_eq!(format_memory(Some(100), Some(200)).text, "Unknown");
        assert_eq!(format_memory(Some(512 * 1024 * 1024), None).text, "?/512M");
        assert_eq!(format_battery(Some(101)).text, "Unknown");
        assert_eq!(format_battery(Some(88)).text, "88%");
        assert_eq!(format_temperature(Some(f32::INFINITY)).text, "Unknown");
        assert_eq!(format_temperature(Some(42.25)).text, "42.2C");
        assert_eq!(format_uptime(None).text, "Unknown");
        assert_eq!(format_uptime(Some(45)).text, "45s");
        assert_eq!(format_uptime(Some(125)).text, "2m 05s");
        assert_eq!(format_bytes(None), "Unknown");
        assert_eq!(format_bytes(Some(1536)), "1.5 KiB");
    }

    #[test]
    fn default_catalog_has_all_eight_required_entries_and_no_shell_specs() {
        let specs = default_app_specs();
        let names: Vec<&str> = specs.iter().map(|s| s.name).collect();
        assert_eq!(
            names,
            vec![
                "Gaming",
                "Security",
                "Terminal",
                "Development",
                "Home Lab",
                "Files",
                "Network",
                "Settings",
            ]
        );
        for spec in specs {
            for cand in spec.candidates {
                assert!(
                    validate_command_spec(cand.program, cand.args).is_ok(),
                    "spec {} candidate {} failed safety validation",
                    spec.id,
                    cand.program
                );
            }
        }
    }

    #[test]
    fn launcher_rejects_shell_interpreters_and_traversal() {
        assert_eq!(
            validate_command_spec("", &[]),
            Err(LaunchError::EmptyProgram)
        );
        assert!(matches!(
            validate_command_spec("/bin/sh", &["-c", "echo hi"]),
            Err(LaunchError::ForbiddenShellInterpreter(_))
        ));
        assert!(matches!(
            validate_command_spec("bash", &["-lc", "id"]),
            Err(LaunchError::ForbiddenShellInterpreter(_))
        ));
        assert!(matches!(
            validate_command_spec("cmd.exe", &["/C", "dir"]),
            Err(LaunchError::ForbiddenShellInterpreter(_))
        ));
        assert!(matches!(
            validate_command_spec("powershell", &["-Command", "ls"]),
            Err(LaunchError::ForbiddenShellInterpreter(_))
        ));
        assert!(matches!(
            validate_command_spec("../evil", &[]),
            Err(LaunchError::InvalidProgramPath(_))
        ));
        assert!(matches!(
            validate_command_spec("foot; id", &[]),
            Err(LaunchError::InvalidProgramPath(_))
        ));
        assert!(matches!(
            validate_command_spec("foot", &["ok\0bad"]),
            Err(LaunchError::InvalidArgument(_))
        ));
        // Benign shell metacharacters inside a literal arg are safe because no shell runs.
        assert!(validate_command_spec("foot", &["--title", "a;b && $(c)"]).is_ok());
    }

    #[test]
    fn restart_tracker_caps_failures_and_resets_after_window() {
        let mut tracker = RestartTracker::new(
            3,
            Duration::from_secs(60),
            Duration::from_secs(1),
            Duration::from_secs(5),
        );
        let t0 = Instant::now();
        assert_eq!(
            tracker.record_failure(t0),
            RestartDecision::Restart {
                delay: Duration::from_secs(1),
                attempt: 1
            }
        );
        assert_eq!(
            tracker.record_failure(t0 + Duration::from_secs(2)),
            RestartDecision::Restart {
                delay: Duration::from_secs(2),
                attempt: 2
            }
        );
        assert_eq!(
            tracker.record_failure(t0 + Duration::from_secs(5)),
            RestartDecision::Restart {
                delay: Duration::from_secs(4),
                attempt: 3
            }
        );
        assert_eq!(
            tracker.record_failure(t0 + Duration::from_secs(10)),
            RestartDecision::FallbackToTerminal { failures: 4 }
        );
        // After the reset window passes without failure, counter resets cleanly.
        assert_eq!(
            tracker.record_failure(t0 + Duration::from_secs(80)),
            RestartDecision::Restart {
                delay: Duration::from_secs(1),
                attempt: 1
            }
        );
    }

    #[test]
    fn ipc_retry_backoff_is_bounded() {
        assert_eq!(retry_backoff_secs(1), 2);
        assert_eq!(retry_backoff_secs(2), 4);
        assert_eq!(retry_backoff_secs(3), 8);
        assert_eq!(retry_backoff_secs(4), 15);
        assert_eq!(retry_backoff_secs(5), 30);
        assert_eq!(retry_backoff_secs(99), 30);
    }

    #[test]
    fn protocol_framing_matches_phase_04_v1_contract() {
        let req = Request::new("shell-1", Action::GetSnapshot);
        let line = encode_request_line(&req).expect("request must encode");
        assert!(line.ends_with(b"\n"));
        assert!(line.len() <= MAX_MESSAGE_BYTES);
        let decoded_req: serde_json::Value = serde_json::from_slice(&line).unwrap();
        assert_eq!(decoded_req["version"], PROTOCOL_VERSION);
        assert_eq!(decoded_req["action"], "get_snapshot");
        assert_eq!(decoded_req["request_id"], "shell-1");

        let raw_resp = r#"{"request_id":"shell-1","ok":true,"data":{"type":"snapshot","snapshot":{"schema_version":1,"sampled_at_unix_ms":1000,"cpu_percent":null,"memory_total_bytes":2048,"memory_available_bytes":1024,"uptime_seconds":12,"battery_percent":null,"temperature_celsius":null,"network":[],"warnings":[]}}}"#;
        let resp = decode_response_line(raw_resp.as_bytes()).expect("snapshot must decode");
        assert!(resp.ok);
        match resp.data {
            Some(ResponseData::Snapshot { snapshot }) => {
                assert_eq!(snapshot.schema_version, SNAPSHOT_SCHEMA_VERSION);
                assert!(snapshot.battery_percent.is_none());
            }
            other => panic!("unexpected payload: {other:?}"),
        }

        let err_resp = r#"{"request_id":"shell-1","ok":false,"error":{"code":"snapshot_unavailable","message":"warming up"}}"#;
        let decoded_err = decode_response_line(err_resp.as_bytes()).expect("error must decode");
        assert!(!decoded_err.ok);
        assert_eq!(
            decoded_err.error.unwrap().code,
            crate::protocol::ProtocolErrorCode::SnapshotUnavailable
        );

        let oversized = vec![b'a'; MAX_MESSAGE_BYTES + 1];
        assert!(decode_response_line(&oversized).is_err());
    }

    #[test]
    fn cli_parses_supported_views_and_help() {
        assert_eq!(
            parse_args([] as [&str; 0]),
            Ok(CliAction::Run {
                view: ShellView::Overview
            })
        );
        assert_eq!(
            parse_args(["--view", "overview"]),
            Ok(CliAction::Run {
                view: ShellView::Overview
            })
        );
        assert_eq!(
            parse_args(["--view", "settings"]),
            Ok(CliAction::Run {
                view: ShellView::Settings
            })
        );
        assert_eq!(
            parse_args(["--view", "network"]),
            Ok(CliAction::Run {
                view: ShellView::Network
            })
        );
        assert_eq!(
            parse_args(["--view=settings"]),
            Ok(CliAction::Run {
                view: ShellView::Settings
            })
        );
        assert_eq!(parse_args(["--help"]), Ok(CliAction::Help));
        assert_eq!(parse_args(["-h"]), Ok(CliAction::Help));
        assert_eq!(ShellView::Overview.initial_app_id(), None);
        assert_eq!(ShellView::Settings.initial_app_id(), Some("settings"));
        assert_eq!(ShellView::Network.initial_app_id(), Some("network"));
    }

    #[test]
    fn cli_rejects_invalid_missing_duplicate_and_unknown_flags() {
        assert_eq!(parse_args(["--view"]), Err(CliError::MissingViewValue));
        assert_eq!(
            parse_args(["--view", "--help"]),
            Err(CliError::MissingViewValue)
        );
        assert_eq!(parse_args(["--view="]), Err(CliError::MissingViewValue));
        assert_eq!(
            parse_args(["--view", "bogus"]),
            Err(CliError::InvalidViewValue("bogus".to_owned()))
        );
        assert_eq!(
            parse_args(["--view=admin"]),
            Err(CliError::InvalidViewValue("admin".to_owned()))
        );
        assert_eq!(
            parse_args(["--view", "settings", "--view", "network"]),
            Err(CliError::DuplicateViewFlag)
        );
        assert_eq!(
            parse_args(["--unknown"]),
            Err(CliError::UnknownArgument("--unknown".to_owned()))
        );
        assert_eq!(
            parse_args(["unexpected"]),
            Err(CliError::UnknownArgument("unexpected".to_owned()))
        );
    }

    #[test]
    fn select_app_id_updates_selection_for_cli_views() {
        let mut st = ShellState::with_entries("Socket: test".to_owned(), sample_entries());
        assert!(st.select_app_id("files"));
        assert_eq!(st.selected_index, 1);
        assert!(!st.select_app_id("missing"));
        assert_eq!(st.selected_index, 1);
        assert_eq!(
            parse_args(["--view", "files"]),
            Ok(CliAction::Run {
                view: ShellView::Files
            })
        );
        assert_eq!(ShellView::Files.initial_app_id(), Some("files"));
    }

    #[test]
    fn phase06_settings_validation_and_atomic_write_preserve_prior_on_error() {
        use crate::settings::{
            atomic_write_settings, load_settings, parse_and_validate_settings, ShellSettings,
        };

        let tmp = std::env::temp_dir().join(format!("cd_shell_cfg_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let cfg_path = tmp.join("settings.toml");

        let cfg = ShellSettings {
            poll_interval_ms: 1500,
            compact_mode: true,
            ..Default::default()
        };
        atomic_write_settings(&cfg_path, &cfg).unwrap();

        let reloaded = load_settings(&cfg_path).unwrap();
        assert_eq!(reloaded.poll_interval_ms, 1500);
        assert!(reloaded.compact_mode);

        // Invalid settings must fail and preserve the prior valid file untouched.
        let mut bad = cfg.clone();
        bad.poll_interval_ms = 50;
        assert!(atomic_write_settings(&cfg_path, &bad).is_err());
        let still_valid = load_settings(&cfg_path).unwrap();
        assert_eq!(still_valid.poll_interval_ms, 1500);

        // Reject forbidden keys and missing confirmation.
        assert!(parse_and_validate_settings("schema_version = 1\npassword = \"x\"\n").is_err());
        assert!(parse_and_validate_settings(
            "schema_version = 1\n[power]\nallow_reboot = true\nrequire_confirmation = false\n"
        )
        .is_err());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn phase06_files_managed_subpath_blocks_traversal_and_lists_dirs() {
        use crate::files::{list_directory, validate_managed_subpath};

        let tmp = std::env::temp_dir().join(format!("cd_shell_files_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(tmp.join("Projects")).unwrap();
        std::fs::write(tmp.join("notes.txt"), b"hello").unwrap();

        let ok = validate_managed_subpath(&tmp, "Projects").unwrap();
        assert!(ok.ends_with("Projects"));
        assert!(validate_managed_subpath(&tmp, "../secret").is_err());
        assert!(validate_managed_subpath(&tmp, "/etc/passwd").is_err());
        assert!(validate_managed_subpath(&tmp, "a\\b").is_err());

        let entries = list_directory(&tmp).unwrap();
        assert_eq!(entries.len(), 2);
        assert!(entries[0].is_dir);
        assert_eq!(entries[0].name, "Projects");
        assert!(!entries[1].is_dir);
        assert_eq!(entries[1].name, "notes.txt");

        #[cfg(unix)]
        {
            let managed_root = tmp.join("Projects");
            let outside = tmp.join("outside.txt");
            std::fs::write(&outside, b"secret").unwrap();
            let escape_link = managed_root.join("escape");
            std::os::unix::fs::symlink(&outside, &escape_link).unwrap();
            assert!(validate_managed_subpath(&managed_root, "escape").is_err());
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn phase06_literal_metacharacters_and_immediate_exit_handled_safely() {
        assert!(validate_command_spec(
            "/usr/bin/foot",
            &["--title", "notes; $(echo literal) && | `safe` 'quoted'"]
        )
        .is_ok());
        assert!(validate_command_spec("/bin/sh", &["-c", "echo pwn"]).is_err());

        #[cfg(unix)]
        {
            let status = std::process::Command::new("/bin/false").status().unwrap();
            assert!(!status.success());
        }
    }

    #[test]
    fn phase07_gaming_library_boundary_missing_duplicate_and_argv_safety() {
        use crate::gaming::{
            atomic_save_library, build_retroarch_argv, detect_input_devices, filter_entries,
            load_library, parse_and_validate_library, probe_moonlight_status, resolve_game_entry,
            validate_rom_subpath, EntryStatus, GameEntry, GameFilter, GameLibrary,
        };

        let tmp = std::env::temp_dir().join(format!("cd_gaming_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let roms = tmp.join("roms");
        let saves = tmp.join("saves");
        std::fs::create_dir_all(&roms).unwrap();
        std::fs::create_dir_all(&saves).unwrap();

        let demo_gb = roms.join("homebrew.gb");
        std::fs::write(&demo_gb, b"GB_HOMEBREW_FIXTURE").unwrap();
        let bad_ext = roms.join("readme.txt");
        std::fs::write(&bad_ext, b"not a rom").unwrap();

        assert!(validate_rom_subpath(&roms, "../escape.gb").is_err());
        assert!(validate_rom_subpath(&roms, "/etc/passwd").is_err());
        assert!(validate_rom_subpath(&roms, "a\\b.gb").is_err());

        #[cfg(unix)]
        {
            let outside = tmp.join("outside.gb");
            std::fs::write(&outside, b"OUTSIDE").unwrap();
            let link = roms.join("escape_link.gb");
            std::os::unix::fs::symlink(&outside, &link).unwrap();
            assert!(validate_rom_subpath(&roms, "escape_link.gb").is_err());
        }

        let lib = GameLibrary {
            schema_version: 1,
            library_root: roms.display().to_string(),
            saves_dir: saves.display().to_string(),
            entries: vec![
                GameEntry {
                    id: "homebrew-demo".to_string(),
                    title: "Homebrew Demo".to_string(),
                    relative_path: "homebrew.gb".to_string(),
                    core_id: "libretro-gambatte".to_string(),
                    favorite: true,
                    last_played_unix_ms: Some(1_700_000_000_000),
                    cover_art_relative_path: None,
                },
                GameEntry {
                    id: "deleted-rom".to_string(),
                    title: "Deleted ROM".to_string(),
                    relative_path: "missing.gb".to_string(),
                    core_id: "libretro-gambatte".to_string(),
                    favorite: false,
                    last_played_unix_ms: None,
                    cover_art_relative_path: None,
                },
                GameEntry {
                    id: "bad-ext".to_string(),
                    title: "Text File".to_string(),
                    relative_path: "readme.txt".to_string(),
                    core_id: "libretro-gambatte".to_string(),
                    favorite: false,
                    last_played_unix_ms: None,
                    cover_art_relative_path: None,
                },
            ],
        };

        let idx_path = tmp.join("games.toml");
        atomic_save_library(&idx_path, &lib).unwrap();
        let reloaded = load_library(&idx_path).unwrap();
        assert_eq!(reloaded.entries.len(), 3);

        let dup_toml = "schema_version = 1\nlibrary_root = \"/tmp\"\nsaves_dir = \"/tmp/s\"\n\
                        [[entries]]\nid = \"dup\"\ntitle = \"A\"\nrelative_path = \"a.gb\"\ncore_id = \"libretro-gambatte\"\n\
                        [[entries]]\nid = \"dup\"\ntitle = \"B\"\nrelative_path = \"b.gb\"\ncore_id = \"libretro-gambatte\"\n";
        assert!(parse_and_validate_library(dup_toml).is_err());

        let r0 = resolve_game_entry(&reloaded, &reloaded.entries[0]);
        assert!(matches!(
            r0.status,
            EntryStatus::Ready | EntryStatus::CoreUnavailable
        ));
        let r1 = resolve_game_entry(&reloaded, &reloaded.entries[1]);
        assert_eq!(r1.status, EntryStatus::Missing);
        let r2 = resolve_game_entry(&reloaded, &reloaded.entries[2]);
        assert_eq!(r2.status, EntryStatus::UnsupportedExtension);

        let all = vec![r0, r1, r2];
        assert_eq!(filter_entries(&all, GameFilter::Favorites).len(), 1);
        assert_eq!(filter_entries(&all, GameFilter::Recent).len(), 1);

        let argv = build_retroarch_argv(
            std::path::Path::new("/usr/lib/x86_64-linux-gnu/libretro/gambatte_libretro.so"),
            &demo_gb,
        )
        .unwrap();
        assert_eq!(argv[0], "-L");
        assert_eq!(argv[2], "--");

        let _ = detect_input_devices();
        let _ = probe_moonlight_status();
        assert_eq!(
            parse_args(["--view", "gaming"]),
            Ok(CliAction::Run {
                view: ShellView::Gaming
            })
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn phase06_power_and_network_fail_closed_when_unconfirmed_or_unsupported() {
        use crate::network::probe_network_provider;
        use crate::power::{request_power_action, PowerAction, PowerError};

        assert_eq!(
            request_power_action(PowerAction::Reboot, false),
            Err(PowerError::ConfirmationRequired)
        );
        let net = probe_network_provider();
        assert!(!net.provider.is_empty());
    }

    #[test]
    fn phase08_security_dev_and_homelab_safety_and_parsers() {
        use crate::dev::{
            build_editor_terminal_argv, list_projects, probe_dev_tools, validate_project_dir,
        };
        use crate::homelab::{
            atomic_save_hosts, build_ssh_readonly_argv, parse_and_validate_hosts, HostKeyPolicy,
            ReadOnlyCheck, SshHostRecord,
        };
        use crate::security::{
            build_nmap_probe_argv, build_tcpdump_offline_argv, probe_security_tools,
            validate_lab_target, WIFI_MONITOR_MODE_STATUS, WIFI_PACKET_INJECTION_STATUS,
        };

        assert_eq!(WIFI_MONITOR_MODE_STATUS, "UNTESTED");
        assert_eq!(WIFI_PACKET_INJECTION_STATUS, "UNTESTED");
        assert!(validate_lab_target("192.0.2.10").is_ok());
        assert!(validate_lab_target("lab.local; rm -rf /").is_err());
        assert!(validate_lab_target("-oX").is_err());
        assert!(build_nmap_probe_argv("192.0.2.10", false).is_err());
        let nmap_argv = build_nmap_probe_argv("192.0.2.10", true).unwrap();
        assert_eq!(nmap_argv, vec!["-sn", "-n", "192.0.2.10"]);
        assert!(!probe_security_tools().is_empty());

        let tmp = std::env::temp_dir().join(format!("cd_phase08_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let caps = tmp.join("Captures");
        let projs = tmp.join("Projects");
        std::fs::create_dir_all(&caps).unwrap();
        std::fs::create_dir_all(projs.join("My Rust App")).unwrap();
        std::fs::write(projs.join("My Rust App").join("Cargo.toml"), b"[package]\n").unwrap();
        let cap_file = caps.join("sample.pcap");
        std::fs::write(&cap_file, b"\xd4\xc3\xb2\xa1").unwrap();

        let td_argv = build_tcpdump_offline_argv(&caps, "sample.pcap", 50).unwrap();
        assert_eq!(td_argv[0], "-nn");
        assert_eq!(td_argv[2], "50");
        assert!(build_tcpdump_offline_argv(&caps, "../outside.pcap", 10).is_err());

        let listed = list_projects(&projs).unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].name, "My Rust App");
        assert_eq!(listed[0].project_kind, "Rust");
        assert!(validate_project_dir(&projs, "My Rust App").is_ok());
        assert!(validate_project_dir(&projs, "../Captures").is_err());
        assert_eq!(
            build_editor_terminal_argv("/usr/bin/nvim")[2],
            "/usr/bin/nvim"
        );
        assert!(!probe_dev_tools().is_empty());

        let hosts_path = tmp.join("hosts.toml");
        let rec = SshHostRecord {
            id: "lab-node".to_string(),
            display_name: "Lab Node".to_string(),
            hostname: "lab-node.local".to_string(),
            port: 2222,
            username: "cyber".to_string(),
            key_ref: Some("~/.ssh/id_ed25519".to_string()),
            host_key_policy: HostKeyPolicy::StrictYes,
        };
        atomic_save_hosts(&hosts_path, std::slice::from_ref(&rec)).unwrap();
        let raw_hosts = std::fs::read_to_string(&hosts_path).unwrap();
        assert_eq!(parse_and_validate_hosts(&raw_hosts).unwrap().len(), 1);
        let ssh_argv = build_ssh_readonly_argv(&rec, ReadOnlyCheck::Uptime).unwrap();
        assert!(ssh_argv.contains(&"StrictHostKeyChecking=yes".to_string()));
        assert!(ssh_argv.contains(&"BatchMode=yes".to_string()));

        assert!(parse_and_validate_hosts(
            "schema_version = 1\n[[hosts]]\nid = \"a\"\ndisplay_name = \"A\"\nhostname = \"h\"\nusername = \"u\"\nhost_key_policy = \"no\"\n"
        ).is_err());
        assert!(parse_and_validate_hosts(
            "schema_version = 1\n[[hosts]]\nid = \"a\"\ndisplay_name = \"A\"\nhostname = \"h\"\nusername = \"u\"\npassword = \"secret\"\n"
        ).is_err());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn phase08_security_dev_and_homelab_safety_and_parsers() {
        use crate::dev::{build_editor_terminal_argv, list_projects, probe_dev_tools, validate_project_dir};
        use crate::homelab::{
            atomic_save_hosts, build_ssh_readonly_argv, parse_and_validate_hosts, HostKeyPolicy,
            ReadOnlyCheck, SshHostRecord,
        };
        use crate::security::{
            build_nmap_probe_argv, build_tcpdump_offline_argv, probe_security_tools,
            validate_lab_target, WIFI_MONITOR_MODE_STATUS, WIFI_PACKET_INJECTION_STATUS,
        };

        assert_eq!(WIFI_MONITOR_MODE_STATUS, "UNTESTED");
        assert_eq!(WIFI_PACKET_INJECTION_STATUS, "UNTESTED");
        assert!(validate_lab_target("192.0.2.10").is_ok());
        assert!(validate_lab_target("lab.local; rm -rf /").is_err());
        assert!(validate_lab_target("-oX").is_err());
        assert!(build_nmap_probe_argv("192.0.2.10", false).is_err());
        let nmap_argv = build_nmap_probe_argv("192.0.2.10", true).unwrap();
        assert_eq!(nmap_argv, vec!["-sn", "-n", "192.0.2.10"]);
        assert!(!probe_security_tools().is_empty());

        let tmp = std::env::temp_dir().join(format!("cd_phase08_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let caps = tmp.join("Captures");
        let projs = tmp.join("Projects");
        std::fs::create_dir_all(&caps).unwrap();
        std::fs::create_dir_all(projs.join("My Rust App")).unwrap();
        std::fs::write(projs.join("My Rust App").join("Cargo.toml"), b"[package]\n").unwrap();
        let cap_file = caps.join("sample.pcap");
        std::fs::write(&cap_file, b"\xd4\xc3\xb2\xa1").unwrap();

        let td_argv = build_tcpdump_offline_argv(&caps, "sample.pcap", 50).unwrap();
        assert_eq!(td_argv[0], "-nn");
        assert_eq!(td_argv[2], "50");
        assert!(build_tcpdump_offline_argv(&caps, "../outside.pcap", 10).is_err());

        let listed = list_projects(&projs).unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].name, "My Rust App");
        assert_eq!(listed[0].project_kind, "Rust");
        assert!(validate_project_dir(&projs, "My Rust App").is_ok());
        assert!(validate_project_dir(&projs, "../Captures").is_err());
        assert_eq!(build_editor_terminal_argv("/usr/bin/nvim")[2], "/usr/bin/nvim");
        assert!(!probe_dev_tools().is_empty());

        let hosts_path = tmp.join("hosts.toml");
        let rec = SshHostRecord {
            id: "lab-node".to_string(),
            display_name: "Lab Node".to_string(),
            hostname: "lab-node.local".to_string(),
            port: 2222,
            username: "cyber".to_string(),
            key_ref: Some("~/.ssh/id_ed25519".to_string()),
            host_key_policy: HostKeyPolicy::StrictYes,
        };
        atomic_save_hosts(&hosts_path, std::slice::from_ref(&rec)).unwrap();
        let raw_hosts = std::fs::read_to_string(&hosts_path).unwrap();
        assert_eq!(parse_and_validate_hosts(&raw_hosts).unwrap().len(), 1);
        let ssh_argv = build_ssh_readonly_argv(&rec, ReadOnlyCheck::Uptime).unwrap();
        assert!(ssh_argv.contains(&"StrictHostKeyChecking=yes".to_string()));
        assert!(ssh_argv.contains(&"BatchMode=yes".to_string()));

        assert!(parse_and_validate_hosts(
            "schema_version = 1\n[[hosts]]\nid = \"a\"\ndisplay_name = \"A\"\nhostname = \"h\"\nusername = \"u\"\nhost_key_policy = \"no\"\n"
        ).is_err());
        assert!(parse_and_validate_hosts(
            "schema_version = 1\n[[hosts]]\nid = \"a\"\ndisplay_name = \"A\"\nhostname = \"h\"\nusername = \"u\"\npassword = \"secret\"\n"
        ).is_err());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
