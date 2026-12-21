//! `systemd-logind` power capability checks and confirmed power actions.
//!
//! Uses fixed `busctl` arguments over system D-Bus on Linux. Fails closed on
//! non-Linux hosts or when confirmation is missing.

use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PowerAction {
    Reboot,
    PowerOff,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PowerCapabilities {
    pub can_reboot: bool,
    pub can_poweroff: bool,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PowerError {
    ConfirmationRequired,
    Unsupported(String),
    Denied(String),
    ExecutionFailed(String),
}

impl fmt::Display for PowerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ConfirmationRequired => {
                f.write_str("explicit user confirmation is required before power action")
            }
            Self::Unsupported(msg) => write!(f, "power action unsupported: {msg}"),
            Self::Denied(msg) => write!(f, "power action denied: {msg}"),
            Self::ExecutionFailed(msg) => write!(f, "power request failed: {msg}"),
        }
    }
}

impl std::error::Error for PowerError {}

/// Queries `org.freedesktop.login1.Manager` capabilities (`CanReboot`, `CanPowerOff`).
pub fn query_power_capabilities() -> PowerCapabilities {
    #[cfg(target_os = "linux")]
    {
        let can_reboot = query_logind_capability("CanReboot");
        let can_poweroff = query_logind_capability("CanPowerOff");
        let detail = if can_reboot || can_poweroff {
            "systemd-logind D-Bus power interface ready".to_string()
        } else {
            "systemd-logind reported reboot/poweroff unavailable or unauthorized".to_string()
        };
        PowerCapabilities {
            can_reboot,
            can_poweroff,
            detail,
        }
    }

    #[cfg(not(target_os = "linux"))]
    {
        PowerCapabilities {
            can_reboot: false,
            can_poweroff: false,
            detail: "systemd-logind D-Bus power control is supported on Linux only".to_string(),
        }
    }
}

/// Executes an explicitly confirmed `Reboot` or `PowerOff` request via `systemd-logind`.
pub fn request_power_action(action: PowerAction, confirmed: bool) -> Result<(), PowerError> {
    if !confirmed {
        return Err(PowerError::ConfirmationRequired);
    }

    #[cfg(target_os = "linux")]
    {
        let method = match action {
            PowerAction::Reboot => "Reboot",
            PowerAction::PowerOff => "PowerOff",
        };
        let out = std::process::Command::new("/usr/bin/busctl")
            .args([
                "--system",
                "call",
                "org.freedesktop.login1",
                "/org/freedesktop/login1",
                "org.freedesktop.login1.Manager",
                method,
                "b",
                "true",
            ])
            .output()
            .map_err(|e| PowerError::ExecutionFailed(e.to_string()))?;

        if out.status.success() {
            return Ok(());
        }
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        if stderr.contains("AccessDenied") || stderr.contains("Interactive authentication") {
            return Err(PowerError::Denied(stderr));
        }
        if stderr.contains("NotSupported") || stderr.contains("No such") {
            return Err(PowerError::Unsupported(stderr));
        }
        Err(PowerError::ExecutionFailed(stderr))
    }

    #[cfg(not(target_os = "linux"))]
    {
        let _ = action;
        Err(PowerError::Unsupported(
            "systemd-logind is supported on Linux only".to_string(),
        ))
    }
}

#[cfg(target_os = "linux")]
fn query_logind_capability(method: &str) -> bool {
    let Ok(out) = std::process::Command::new("/usr/bin/busctl")
        .args([
            "--system",
            "call",
            "org.freedesktop.login1",
            "/org/freedesktop/login1",
            "org.freedesktop.login1.Manager",
            method,
        ])
        .output()
    else {
        return false;
    };
    if !out.status.success() {
        return false;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    stdout.contains("\"yes\"") || stdout.contains("\"challenge\"")
}
