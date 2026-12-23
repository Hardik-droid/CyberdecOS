//! Safe session launcher with fixed argument arrays (no shell strings)
//! and capped restart backoff for display-safe fallback.

use std::fmt;
use std::path::{Component, Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// Fixed candidate executable and literal arguments for one launcher entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CommandCandidate {
    pub program: &'static str,
    pub args: &'static [&'static str],
}

/// Static allowlisted descriptor for one of the 8 CyberDeck OS shell destinations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppSpec {
    pub id: &'static str,
    pub name: &'static str,
    pub subtitle: &'static str,
    pub category: &'static str,
    pub icon_kind: &'static str,
    pub is_optional: bool,
    pub candidates: &'static [CommandCandidate],
    pub policy_summary: &'static str,
    pub unavailable_note: &'static str,
}

impl AppSpec {
    /// Built-in inline shell views (`terminal`, `files`, `network`, `settings`, `gaming`, `diagnostics`).
    pub fn is_builtin_view(&self) -> bool {
        matches!(self.id, "terminal" | "files" | "network" | "settings" | "gaming" | "diagnostics")
    }
}

/// Resolution result after validating candidate executables on the local host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResolvedApp {
    Found {
        path: PathBuf,
        args: &'static [&'static str],
    },
    NotFound {
        reason: String,
    },
}

/// Validation and launch failures.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LaunchError {
    EmptyProgram,
    ForbiddenShellInterpreter(String),
    InvalidProgramPath(String),
    InvalidArgument(String),
    ExecutableNotFound(String),
    SpawnFailed(String),
}

impl fmt::Display for LaunchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyProgram => f.write_str("program path is empty"),
            Self::ForbiddenShellInterpreter(prog) => {
                write!(f, "refusing to invoke shell interpreter directly: {prog}")
            }
            Self::InvalidProgramPath(msg) => write!(f, "invalid program path: {msg}"),
            Self::InvalidArgument(msg) => write!(f, "invalid argument: {msg}"),
            Self::ExecutableNotFound(msg) => write!(f, "executable not found: {msg}"),
            Self::SpawnFailed(msg) => write!(f, "failed to launch process: {msg}"),
        }
    }
}

impl std::error::Error for LaunchError {}

const GAMING_CANDIDATES: &[CommandCandidate] = &[CommandCandidate {
    program: "retroarch",
    args: &["--fullscreen"],
}];

const SECURITY_CANDIDATES: &[CommandCandidate] = &[];

const TERMINAL_CANDIDATES: &[CommandCandidate] = &[
    CommandCandidate {
        program: "foot",
        args: &[],
    },
    CommandCandidate {
        program: "alacritty",
        args: &[],
    },
    CommandCandidate {
        program: "weston-terminal",
        args: &[],
    },
];

const DEV_CANDIDATES: &[CommandCandidate] = &[CommandCandidate {
    program: "foot",
    args: &["--title", "CyberDeck Dev", "nvim"],
}];

const HOMELAB_CANDIDATES: &[CommandCandidate] = &[];

const FILES_CANDIDATES: &[CommandCandidate] = &[
    CommandCandidate {
        program: "thunar",
        args: &[],
    },
    CommandCandidate {
        program: "pcmanfm",
        args: &[],
    },
];

const NETWORK_CANDIDATES: &[CommandCandidate] = &[CommandCandidate {
    program: "nm-connection-editor",
    args: &[],
}];

const SETTINGS_CANDIDATES: &[CommandCandidate] = &[];

const APP_SPECS: &[AppSpec] = &[
    AppSpec {
        id: "gaming",
        name: "Gaming",
        subtitle: "RetroArch library",
        category: "optional",
        icon_kind: "gaming",
        is_optional: true,
        candidates: GAMING_CANDIDATES,
        policy_summary: "Module: optional Phase 07 (fixed args, no ROMs bundled)",
        unavailable_note: "Optional module not installed. Gaming profile is planned for Phase 07.",
    },
    AppSpec {
        id: "security",
        name: "Security",
        subtitle: "Authorized lab tools",
        category: "optional",
        icon_kind: "security",
        is_optional: true,
        candidates: SECURITY_CANDIDATES,
        policy_summary: "Module: optional Phase 08A (authorized scope only)",
        unavailable_note: "Optional toolkit pending Phase 08A. No automatic scanning enabled.",
    },
    AppSpec {
        id: "terminal",
        name: "Terminal",
        subtitle: "Wayland shell console",
        category: "core",
        icon_kind: "terminal",
        is_optional: false,
        candidates: TERMINAL_CANDIDATES,
        policy_summary: "Candidates: foot, alacritty, weston-terminal (no shell wrap)",
        unavailable_note:
            "No supported Wayland terminal found in PATH (foot, alacritty, weston-terminal).",
    },
    AppSpec {
        id: "development",
        name: "Development",
        subtitle: "Editor and toolchains",
        category: "optional",
        icon_kind: "dev",
        is_optional: true,
        candidates: DEV_CANDIDATES,
        policy_summary: "Module: optional Phase 08B (foot + nvim fixed args)",
        unavailable_note: "Development workstation profile not installed (planned for Phase 08B).",
    },
    AppSpec {
        id: "home-lab",
        name: "Home Lab",
        subtitle: "Explicit SSH hosts",
        category: "optional",
        icon_kind: "homelab",
        is_optional: true,
        candidates: HOMELAB_CANDIDATES,
        policy_summary: "Module: optional Phase 08C (known_hosts enforced, no passwords)",
        unavailable_note:
            "Home Lab module pending Phase 08C. Configure authorized SSH hosts first.",
    },
    AppSpec {
        id: "files",
        name: "Files",
        subtitle: "Local file browser",
        category: "core",
        icon_kind: "files",
        is_optional: false,
        candidates: FILES_CANDIDATES,
        policy_summary:
            "Built-in Phase 06 user folder browser (ordinary nav + safe managed shortcuts)",
        unavailable_note: "Built-in folder browser.",
    },
    AppSpec {
        id: "network",
        name: "Network",
        subtitle: "Interfaces and status",
        category: "core",
        icon_kind: "network",
        is_optional: false,
        candidates: NETWORK_CANDIDATES,
        policy_summary: "Built-in Phase 06 network status & D-Bus provider view",
        unavailable_note: "Built-in network status view.",
    },
    AppSpec {
        id: "settings",
        name: "Settings",
        subtitle: "System configuration",
        category: "core",
        icon_kind: "settings",
        is_optional: false,
        candidates: SETTINGS_CANDIDATES,
        policy_summary: "Built-in Phase 06 versioned TOML settings & logind power view",
        unavailable_note: "Built-in settings view.",
    },
];

/// Return the canonical 8 launcher descriptors required by CyberDeck OS Phase 05.
pub fn default_app_specs() -> &'static [AppSpec] {
    APP_SPECS
}

/// Reject shell wrappers, empty commands, NUL bytes, whitespace-only strings, and traversal paths.
pub fn validate_command_spec(program: &str, args: &[&str]) -> Result<(), LaunchError> {
    if program.trim().is_empty() {
        return Err(LaunchError::EmptyProgram);
    }
    if program.contains('\0') || program.chars().any(char::is_whitespace) {
        return Err(LaunchError::InvalidProgramPath(
            "program must not contain NUL or whitespace".to_owned(),
        ));
    }

    let path = Path::new(program);
    if path.components().any(|c| matches!(c, Component::ParentDir)) {
        return Err(LaunchError::InvalidProgramPath(
            "program must not contain '..' path traversal".to_owned(),
        ));
    }

    let base_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(program)
        .to_ascii_lowercase();
    let base_stripped = base_name.strip_suffix(".exe").unwrap_or(&base_name);

    const FORBIDDEN_SHELLS: &[&str] = &[
        "sh",
        "bash",
        "dash",
        "zsh",
        "ksh",
        "fish",
        "ash",
        "cmd",
        "powershell",
        "pwsh",
    ];
    if FORBIDDEN_SHELLS.contains(&base_stripped) {
        return Err(LaunchError::ForbiddenShellInterpreter(program.to_owned()));
    }

    for arg in args {
        if arg.contains('\0') {
            return Err(LaunchError::InvalidArgument(
                "argument must not contain NUL byte".to_owned(),
            ));
        }
    }

    Ok(())
}

/// Resolve an [`AppSpec`] by checking candidate executables without spawning a shell.
pub fn resolve_app(spec: &AppSpec) -> ResolvedApp {
    for candidate in spec.candidates {
        if validate_command_spec(candidate.program, candidate.args).is_err() {
            continue;
        }
        if let Some(resolved) = find_executable(candidate.program) {
            // Secondary guard for composite candidates such as `foot --title ... nvim`.
            if spec.id == "development" && find_executable("nvim").is_none() {
                continue;
            }
            return ResolvedApp::Found {
                path: resolved,
                args: candidate.args,
            };
        }
    }
    ResolvedApp::NotFound {
        reason: spec.unavailable_note.to_owned(),
    }
}

/// Launch an allowlisted [`AppSpec`] directly via `std::process::Command` with fixed args.
///
/// Never passes arguments through a shell. Child stdin is detached cleanly and stdout/stderr
/// are nulled so terminal programs open in their own Wayland window without corrupting logs.
pub fn spawn_app(spec: &AppSpec) -> Result<(PathBuf, Child), LaunchError> {
    let resolved = resolve_app(spec);
    let ResolvedApp::Found { path, args } = resolved else {
        return Err(LaunchError::ExecutableNotFound(
            spec.unavailable_note.to_owned(),
        ));
    };

    let path_str = path.to_string_lossy();
    validate_command_spec(&path_str, args)?;

    let mut cmd = Command::new(&path);
    cmd.args(args).stdin(Stdio::null());
    // Capture external app stderr into bounded volatile diag log instead of swallowing errors.
    if let Ok(log_file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(format!("/run/cyberdeck-diag/{}.log", spec.id))
    {
        if let Ok(err_file) = log_file.try_clone() {
            cmd.stdout(Stdio::from(log_file));
            cmd.stderr(Stdio::from(err_file));
        } else {
            cmd.stdout(Stdio::null()).stderr(Stdio::null());
        }
    } else {
        cmd.stdout(Stdio::null()).stderr(Stdio::null());
    }
    let child = cmd
        .spawn()
        .map_err(|e| LaunchError::SpawnFailed(format!("{}: {e}", path.display())))?;

    Ok((path, child))
}

/// Locate an executable by absolute path or `PATH` lookup without shell expansion.
pub fn find_executable(program: &str) -> Option<PathBuf> {
    let candidate = Path::new(program);
    if candidate.is_absolute() {
        return is_runnable_file(candidate).then(|| candidate.to_path_buf());
    }
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        if dir.as_os_str().is_empty() {
            continue;
        }
        let full = dir.join(program);
        if is_runnable_file(&full) {
            return Some(full);
        }
        #[cfg(windows)]
        {
            let with_exe = dir.join(format!("{program}.exe"));
            if is_runnable_file(&with_exe) {
                return Some(with_exe);
            }
        }
    }
    None
}

fn is_runnable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Outcome of deciding whether a crashed shell/session process may restart.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RestartDecision {
    Restart { delay: Duration, attempt: u32 },
    FallbackToTerminal { failures: u32 },
}

/// Capped restart-backoff tracker preventing infinite UI crash loops.
#[derive(Debug, Clone)]
pub struct RestartTracker {
    max_restarts: u32,
    reset_window: Duration,
    base_backoff: Duration,
    max_backoff: Duration,
    failure_count: u32,
    last_failure_at: Option<Instant>,
}

impl RestartTracker {
    pub fn new(
        max_restarts: u32,
        reset_window: Duration,
        base_backoff: Duration,
        max_backoff: Duration,
    ) -> Self {
        Self {
            max_restarts,
            reset_window,
            base_backoff,
            max_backoff,
            failure_count: 0,
            last_failure_at: None,
        }
    }

    /// Record an unexpected exit at `now` and return either a bounded retry delay or
    /// `FallbackToTerminal` once the cap is exceeded inside `reset_window`.
    pub fn record_failure(&mut self, now: Instant) -> RestartDecision {
        if let Some(prev) = self.last_failure_at {
            if now.saturating_duration_since(prev) >= self.reset_window {
                self.failure_count = 0;
            }
        }
        self.last_failure_at = Some(now);
        self.failure_count = self.failure_count.saturating_add(1);

        if self.failure_count > self.max_restarts {
            return RestartDecision::FallbackToTerminal {
                failures: self.failure_count,
            };
        }

        let shift = self.failure_count.saturating_sub(1).min(8);
        let factor = 1u32.checked_shl(shift).unwrap_or(u32::MAX);
        let scaled = self
            .base_backoff
            .checked_mul(factor)
            .unwrap_or(self.max_backoff);
        let delay = scaled.min(self.max_backoff);
        RestartDecision::Restart {
            delay,
            attempt: self.failure_count,
        }
    }
}
