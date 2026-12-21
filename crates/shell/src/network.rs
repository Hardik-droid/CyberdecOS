//! Honest D-Bus network provider detection for Phase 06.
//!
//! Live interface counters come from `cyberdeckd` (`/sys/class/net`).
//! Wi-Fi/connection management is enabled ONLY when a verified D-Bus provider
//! (`NetworkManager`, `systemd-networkd`, or `iwd`) is actually present.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkProviderStatus {
    pub provider: String,
    pub wifi_available: bool,
    pub detail: String,
}

/// Probes known Linux D-Bus network providers without invoking shells or inventing state.
pub fn probe_network_provider() -> NetworkProviderStatus {
    #[cfg(target_os = "linux")]
    {
        if let Ok(out) = std::process::Command::new("/usr/bin/busctl")
            .args(["--system", "list", "--no-pager", "--no-legend"])
            .output()
        {
            if out.status.success() {
                let text = String::from_utf8_lossy(&out.stdout);
                if text.contains("org.freedesktop.NetworkManager") {
                    return NetworkProviderStatus {
                        provider: "NetworkManager (D-Bus)".to_string(),
                        wifi_available: std::path::Path::new("/sys/class/net/wlan0").exists(),
                        detail: "org.freedesktop.NetworkManager active on system D-Bus".to_string(),
                    };
                }
                if text.contains("org.freedesktop.network1") {
                    return NetworkProviderStatus {
                        provider: "systemd-networkd (D-Bus)".to_string(),
                        wifi_available: false,
                        detail: "org.freedesktop.network1 active; no Wi-Fi manager installed"
                            .to_string(),
                    };
                }
                if text.contains("net.connman.iwd") {
                    return NetworkProviderStatus {
                        provider: "iwd (D-Bus)".to_string(),
                        wifi_available: std::path::Path::new("/sys/class/net/wlan0").exists(),
                        detail: "net.connman.iwd active on system D-Bus".to_string(),
                    };
                }
            }
        }
        NetworkProviderStatus {
            provider: "Unavailable".to_string(),
            wifi_available: false,
            detail:
                "No D-Bus network manager installed; showing live kernel interface counters only"
                    .to_string(),
        }
    }

    #[cfg(not(target_os = "linux"))]
    {
        NetworkProviderStatus {
            provider: "Unavailable".to_string(),
            wifi_available: false,
            detail: "Linux D-Bus network provider check is unsupported on this OS".to_string(),
        }
    }
}
