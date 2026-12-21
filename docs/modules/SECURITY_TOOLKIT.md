# CyberDeck OS — Authorized Security Toolkit Spec (Phase 08A)

Status: **Design spec only** (package lock, local tool execution, offline pcap analysis, and network panel integration are `BLOCKED` / `NOT_STARTED` pending Phase 06 VM and Phase 01 package locks).

Profile definition: [security.toml](../../config/profiles/security.toml)

## 1. Scope and Authorization Rules
- Optional module layered on `desktop`; **strictly excluded** from `console.toml` and `desktop.toml`.
- **Authorized lab scope only**: Every diagnostic or active test runs strictly against targets explicitly configured by the user inside an authorized lab environment.
- **Prohibited behaviors**:
  - No automatic network discovery or background subnet scanning.
  - No external/unauthorized attacks, exploit automation, credential stuffing, or brute-force launchers.
  - No downloading or executing opaque external scripts.
  - No arbitrary shell command strings from UI fields or config files.
  - No exposure of captured traffic, payloads, credentials, or real home-network addresses in Git, CI artifacts, logs, or screenshots.
- Every active network test action requires explicit user confirmation showing the exact validated target, tool binary, and fixed argument array before execution.

## 2. Candidate Debian 13 (`trixie`) Package List
All candidates carry `lock_status = "PENDING_PHASE_01_VERIFICATION"`; versions and installed sizes are intentionally unset until Phase 01 verification and Phase 02/09 measurement:

| Package Candidate | Group | Intended Authorized Use | Special Guardrail |
| --- | --- | --- | --- |
| `nmap` | `network-diagnostics` | Authorized lab host/port diagnostics | Explicit scope + confirmation required |
| `tcpdump` | `packet-capture` | Bounded packet capture / loopback inspection | Privilege separation, size cap, stop control |
| `tshark` | `packet-analysis` | CLI packet dissection & offline `.pcap`/`.pcapng` | Prefer offline fixtures for tests |
| `wireshark-common` | `packet-analysis` | Optional `dumpcap` / dissector base | Restrict capture group; no broad root UI |
| `openssh-client` | `transport` | Authorized SSH connectivity checks | Strict `known_hosts`; no raw passwords |
| `openssl` | `tls-diagnostics` | Certificate chain and TLS inspection | Read-only inspection; bounded timeout |
| `curl` | `http-diagnostics` | HTTP(S) reachability checks | Explicit target, bounded timeout |
| `bind9-dnsutils` | `dns-diagnostics` | DNS lookup utilities (`dig`, `host`, `nslookup`) | Authorized resolver/target only |
| `iproute2` | `network-core` | Interfaces, routes, socket status (`ip`, `ss`) | Read-only local status |
| `python3` | `scripting` | Local offline fixture parsing and reporting | No untrusted script execution |
| `git` | `vcs` | Version control for user lab configs/scripts | Standard user permissions |

Unmaintained binaries, legacy cracking tools, and wireless attack suites are intentionally excluded.

## 3. Diagnostics Panel Contract
The panel displays **real observed values only** (or explicit `unavailable` / `unknown` states — never mock data):
- Local network interfaces and operational state (from OS / `iproute2` / daemon).
- IP addresses shown only to the local interactive user (never persisted into Git or CI logs).
- Current routing table and DNS resolver status.
- VPN interface/service status only when actually installed and detectable.
- User-defined authorized lab target list (validated syntax; no pre-populated private/public IP targets).
- Selected offline capture file path (canonicalized within configured capture directory).
- Actual tool installation status (checked via verified absolute paths; missing binaries stay disabled).

All tool launches use typed action definitions, fixed argument arrays (`std::process::Command` or `subprocess.run(..., shell=False)`), strict target/flag validation, and bounded timeouts with explicit cancellation.

## 4. Privilege Separation for Packet Capture & Offline Fixtures
- **Never run the CyberDeck UI or broad desktop session as `root`.**
- Live packet capture (when explicitly approved by the user) must use dedicated privilege separation — e.g., Debian's `wireshark-common` `dumpcap` capture group model or a narrowly scoped system helper with only `CAP_NET_RAW`/`CAP_NET_ADMIN` — rather than granting full root to `tshark` dissectors or the shell.
- Mandatory capture guardrails:
  1. Dedicated user-owned or capture-group-restricted directory (restrictive permissions, excluded from Git/CI).
  2. Bounded capture file size and packet count limits (e.g., explicit `-c` / `-a filesize:` style caps).
  3. Bounded stdout/log capture size.
  4. Visible, reliable stop/cancel control sending clean termination (`SIGTERM`, then bounded `SIGKILL` fallback if hung).
- **Offline pcap fixtures**: Automated verification uses small, legally generated synthetic local capture fixtures (e.g., synthetic loopback DNS/HTTP frames containing zero real credentials, zero real MACs, and zero real user traffic). Do not commit raw captures from live networks.

## 5. Wireless Monitor-Mode and Packet Injection Status
- **External Wi-Fi monitor mode:** `UNTESTED`
- **Packet injection:** `UNTESTED`
- Virtual Wi-Fi interfaces in QEMU **do not** prove monitor-mode or injection capability.
- Tablet USB OTG Wi-Fi adapter support additionally depends on verified kernel drivers, firmware licensing, and USB power delivery (Phases 13–14). Do not claim compatibility until tested on actual authorized hardware.

## 6. Planned Verification Matrix (Phase 08A Gates)
| Check | Type | Current Status | Notes |
| --- | --- | --- | --- |
| Profile TOML parse & base-exclusion check | Static validation | Executed | See [phase-08.md](../phase-reports/phase-08.md) |
| APT package lock on Debian 13 `trixie` (`amd64`/`arm64`) | Phase 01 Linux builder | `BLOCKED` | Pending verified Linux builder |
| Loopback & offline `.pcap` fixture analysis | VM runtime | `BLOCKED` | Pending Phase 06 VM + fixture generation |
| Invalid target rejection, missing binary, cancel/timeout, permissions | Unit + VM integration | `NOT_STARTED` | Requires Phase 08A launcher implementation |
| Capture privilege separation verification | VM runtime | `BLOCKED` | Pending Phase 06 VM |
| External Wi-Fi monitor-mode / injection | Physical hardware | `UNTESTED` | No authorized adapter validation performed |
