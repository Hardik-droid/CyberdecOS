# CyberDeck OS — Home Lab Client Spec (Phase 08C)

Status: **Design spec only** (OpenSSH host integration, status parsing tests, authorized remote host checks, and optional Docker read-only status are `BLOCKED` / `NOT_STARTED` pending Phase 06 VM and an authorized home-lab host).

Profile definition: [home-lab.toml](../../config/profiles/home-lab.toml)

## 1. Scope and Security Non-Negotiables
- Optional module layered on `desktop`; **strictly excluded** from `console.toml` and `desktop.toml`.
- **Never store raw passwords, private keys, API tokens, real home-network IP addresses, or personal emails** in repository configs, Git, logs, or CI artifacts.
- **Never disable OpenSSH host-key checking** (`StrictHostKeyChecking=no` and `UserKnownHostsFile=/dev/null` are strictly forbidden).
- **No automatic discovery** of production/home LAN servers and **no privileged remote changes** (no remote reboot/upgrade/firewall/container mutation actions).
- **No web-based arbitrary command API** and no local TCP daemon executing remote shell strings. Interactive SSH opens as a separate native OpenSSH terminal action initiated explicitly by the user.

## 2. Candidate Debian 13 (`trixie`) Package List
All candidates carry `lock_status = "PENDING_PHASE_01_VERIFICATION"`; versions and sizes remain unset:
- `openssh-client` — native SSH client using `known_hosts` and `ssh-agent`.
- `curl` (`required = false`) — optional read-only HTTP(S) client for explicitly documented metrics endpoints with timeouts.
- `jq` (`required = false`) — optional bounded JSON inspection.
- `python3` (`required = false`) — optional structured read-only output parser.
- `docker-cli` (`required = false`) — optional CLI-only candidate for authorized read-only container status. See Section 5 for the mandatory privileged-access caveat.

## 3. Explicit OpenSSH Host Record Contract
Host records live in a user-owned, mode-`0600` local config file (never committed to Git). Example schema using strictly synthetic placeholder values:

```toml
schema_version = 1

[[hosts]]
id = "lab-node-example"
display_name = "Authorized Lab Node (Example)"
hostname = "lab-node.example.invalid"
port = 22
username = "<configured-user>"
ssh_key_ref = "ssh-agent:<key-fingerprint-or-label>"
known_hosts_policy = "strict" # Only "strict" is permitted
connect_timeout_seconds = 5
command_timeout_seconds = 10
enabled_checks = ["uptime", "memory", "disk_summary"]
docker_status_enabled = false
```

Validation invariants:
- `hostname` must be a valid DNS name or explicitly entered address — reject whitespace, leading `-` (OpenSSH option injection!), shell metacharacters, and empty strings.
- `port` must be integer `1..=65535`.
- `username` must pass strict allowlist validation (no leading `-`, whitespace, or control chars).
- `known_hosts_policy` must be `"strict"`; reject any attempt to disable host-key verification.
- Reject any field attempting to embed a raw `password`, `passphrase`, `private_key_pem`, or arbitrary shell command string.
- Always invoke `ssh` via fixed argument arrays with `--` separator where applicable, `-o BatchMode=yes`, `-o StrictHostKeyChecking=yes`, `-o ConnectTimeout=<n>`, and an explicit subprocess timeout.
- Unknown host key or wrong credentials fail closed with an explicit status (`HOST_KEY_UNVERIFIED`, `AUTH_FAILED`) rather than auto-accepting or retrying blindly.

## 4. Read-Only Status Commands and Error States
Status polling uses a small allowlist of safe, read-only commands (or an explicitly documented authenticated read-only metrics endpoint) executed with bounded timeouts and bounded output byte caps:
- Examples of read-only allowlisted checks: uptime, memory summary, root filesystem usage summary, systemd failed-unit count.
- Never allow arbitrary user-typed remote command strings through the status poller.
- Output parsing must be structured and defensive, mapping failures honestly to distinct states:
  - `REACHABLE_OK` — real parsed metrics returned within timeout, with sample timestamp.
  - `UNAVAILABLE` / `UNREACHABLE` — connection refused, DNS failure, or offline host.
  - `TIMEOUT` — connect or command timeout exceeded; subprocess terminated cleanly.
  - `HOST_KEY_UNVERIFIED` — host missing or mismatched in user's `known_hosts`.
  - `AUTH_FAILED` — key-agent missing/rejected.
  - `STALE` — prior valid sample older than configured freshness window.
  - `UNKNOWN` / `PARSE_ERROR` — command succeeded but returned unexpected output format.
- Never substitute cached/placeholder values as fresh `REACHABLE_OK` telemetry.

## 5. Docker Socket Privileged Caveat
> **SECURITY WARNING:** Access to the Docker Engine Unix socket (`/var/run/docker.sock`) — locally or forwarded over SSH — is effectively **root-equivalent privileged access** on the target host.

Rules:
- CyberDeck OS **never** automatically adds users to the `docker` group, never enables unauthenticated Docker TCP endpoints, and never grants Docker socket access automatically.
- `docker_status_enabled` defaults to `false`.
- Optional container status runs **only** when the user explicitly authorizes a host and chooses a narrow read-only path (preferring a dedicated read-only proxy/metrics endpoint where available, or explicitly acknowledging the risk of `docker`-group membership on that host).
- Only read-only queries (e.g., container name/state listing) are allowed; no `exec`, `run`, `rm`, `stop`, volume mount, or image pull endpoints in the status panel.

## 6. Native SSH Terminal Launch
- Selecting "Open SSH Terminal" spawns the user's native Wayland terminal running `/usr/bin/ssh` with fixed arguments derived from the validated host record (e.g., `["-p", "<port>", "-o", "StrictHostKeyChecking=yes", "--", "<user>@<hostname>"]`).
- Interactive auth prompts (if a user intentionally uses a passphrase/2FA interactively) stay inside the real terminal session controlled by OpenSSH, never intercepted by CyberDeck UI or logged to disk.

## 7. Planned Verification Matrix (Phase 08C Gates)
| Check | Type | Current Status | Notes |
| --- | --- | --- | --- |
| Profile TOML parse & base-exclusion check | Static validation | Executed | See [phase-08.md](../phase-reports/phase-08.md) |
| Host record validation, option injection, password-field rejection, parsing | Unit tests | `NOT_STARTED` | Requires Phase 08C client implementation |
| Unavailable host, timeout, unknown host key, wrong credentials | Mock/local SSH tests | `NOT_STARTED` | Requires controlled local SSH test harness |
| Live read-only status against authorized server | Network / Authorized Host | `UNTESTED` | No authorized home-lab host configured |
| Optional Docker read-only status | Authorized Host | `UNTESTED` | Explicitly disabled by default |
