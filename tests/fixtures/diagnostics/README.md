# Synthetic Diagnostics Test Fixtures (FAKE TEST DATA ONLY)

Every identifier in this directory is **100% synthetic FAKE TEST DATA** crafted solely to test `scripts/windows/Sanitize-Diagnostics.ps1` offline. None of these values correspond to any physical tablet, network, person, or account.

- `synthetic-raw.txt`: FAKE raw diagnostic dump containing synthetic serials, IMEI-like digit runs, MAC/BSSID addresses, RFC1918/TEST-NET IPv4 and RFC3849/link-local IPv6 addresses, fake Wi-Fi SSIDs, fake `.invalid` email addresses, and fake JWT/API/OAuth/bearer tokens, alongside benign diagnostic lines (architecture, kernel string, `/proc/meminfo`, `/proc/partitions`, ISO UTC timestamp) that must remain intact.
- `Test-SanitizeDiagnostics.ps1`: Offline verification script checking PowerShell AST syntax for both Phase 10 scripts, verifying raw input immutability, verifying UTF-8 without BOM output, asserting ZERO fake sensitive tokens survive sanitization, asserting benign diagnostic fields survive, and verifying `Collect-DeviceDiagnostics.ps1 -DryRun` runs without invoking `adb.exe` or `fastboot.exe`.
