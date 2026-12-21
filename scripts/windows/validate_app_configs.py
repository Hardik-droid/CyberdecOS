#!/usr/bin/env python3
"""Validate CyberDeck OS Phase 06 application descriptors and user settings.

Uses Python standard library only (tomllib, json, os, tempfile, pathlib, re,
ipaddress). Performs NO shell execution, NO fake D-Bus power/network calls,
and NO host mutation outside explicit atomic_write_settings() calls.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import pathlib
import re
import sys
import tempfile
import tomllib
from typing import Any

APP_SCHEMA_VERSION = 1
SETTINGS_SCHEMA_VERSION = 1

VALID_CATEGORIES = frozenset(
    {
        "system",
        "terminal",
        "files",
        "settings",
        "network",
        "gaming",
        "security",
        "development",
        "home-lab",
        "utility",
    }
)

# Canonical target architecture tags matching config/targets/*.toml.
# Debian equivalents: x86_64 <-> amd64, aarch64 <-> arm64.
VALID_ARCHITECTURES = frozenset({"x86_64", "aarch64"})

VALID_WORKING_DIR_POLICIES = frozenset({"user_home", "authorized_dir", "none"})
VALID_AVAILABILITY_STATUSES = frozenset({"candidate_unverified", "verified", "unavailable"})

FORBIDDEN_SHELL_KEYS = frozenset(
    {
        "command",
        "cmd",
        "shell",
        "shell_command",
        "exec",
        "exec_string",
        "cmdline",
        "script",
        "sh",
        "bash_command",
        "raw_command",
    }
)

FORBIDDEN_SETTINGS_KEYS = frozenset(
    {
        "password",
        "passwd",
        "passphrase",
        "secret",
        "token",
        "access_token",
        "api_key",
        "private_key",
        "ssh_key",
        "credential",
        "credentials",
        "ip",
        "ip_address",
        "ipv4",
        "ipv6",
        "mac",
        "mac_address",
        "bssid",
        "ssid",
    }
)

SHELL_INTERPRETERS = frozenset({"sh", "bash", "dash", "zsh", "ash", "ksh", "fish"})
VALID_SHELL_VIEWS = frozenset({"overview", "settings", "network", "files", "gaming"})

ALLOWED_APP_KEYS = frozenset(
    {
        "schema_version",
        "id",
        "name",
        "description",
        "exec_path",
        "args",
        "categories",
        "architectures",
        "icon",
        "working_dir_policy",
        "desktop_entry_hint",
        "availability",
    }
)
REQUIRED_APP_KEYS = frozenset(
    {"schema_version", "id", "name", "exec_path", "args", "categories", "architectures"}
)
ALLOWED_AVAILABILITY_KEYS = frozenset(
    {"status", "verification_required", "candidate_package", "requires_session", "run_as_root"}
)
REQUIRED_AVAILABILITY_KEYS = frozenset({"status", "verification_required"})

ID_RE = re.compile(r"^[a-z][a-z0-9_-]{1,63}$")
ABS_POSIX_EXEC_RE = re.compile(r"^/[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*$")
ICON_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
DESKTOP_HINT_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\.desktop$")
DEBIAN_PKG_RE = re.compile(r"^[a-z0-9][a-z0-9+.-]{1,63}$")
HARDCODED_HOME_RE = re.compile(r"(?:^|[\s'\"=])/home/[^/\s]+")
MAC_RE = re.compile(r"\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b")
SHELL_META_RE = re.compile(r"[;&|`$<>()\\'\n\r]")
SHORT_C_FLAG_RE = re.compile(r"^-[A-Za-z]*c[A-Za-z]*$")

SETTINGS_REQUIRED_SECTIONS = frozenset(
    {"paths", "display", "telemetry", "launcher", "power", "network", "logging"}
)
SETTINGS_ALLOWED_KEYS = frozenset({"schema_version"}) | SETTINGS_REQUIRED_SECTIONS

POWER_PROVIDERS = frozenset({"systemd-logind", "none"})
IDLE_ACTIONS = frozenset({"none", "suspend"})
NETWORK_PROVIDERS = frozenset({"auto", "network-manager", "systemd-networkd", "iwd", "none"})
LOG_LEVELS = frozenset({"error", "warn", "info", "debug"})

# Documented D-Bus contracts (specification only — zero runtime execution here).
PROVIDER_CONTRACTS: dict[str, Any] = {
    "schema_version": 1,
    "runtime_status": "NOT_EXECUTED_REQUIRES_LINUX_DBUS_VM",
    "power": {
        "provider": "systemd-logind",
        "bus": "system",
        "service": "org.freedesktop.login1",
        "object_path": "/org/freedesktop/login1",
        "interface": "org.freedesktop.login1.Manager",
        "capability_methods": {
            "poweroff": "CanPowerOff() -> 'yes' | 'challenge' | 'no' | 'na'",
            "reboot": "CanReboot() -> 'yes' | 'challenge' | 'no' | 'na'",
            "suspend": "CanSuspend() -> 'yes' | 'challenge' | 'no' | 'na'",
        },
        "action_methods": {
            "poweroff": "PowerOff(interactive: bool)",
            "reboot": "Reboot(interactive: bool)",
            "suspend": "Suspend(interactive: bool)",
        },
        "safety_rules": [
            "Require explicit user confirmation (interactive=true) before every power action.",
            "Surface Polkit denials and 'no'/'na' capability results honestly.",
            "Never fall back to sudo, su, or shell shutdown/reboot commands.",
            "Test approved shutdown only on a disposable VM.",
        ],
    },
    "network": {
        "bus": "system",
        "readonly_state_source": "/sys/class/net (Phase 04 telemetry counters; no MAC persisted)",
        "candidate_providers": [
            {
                "id": "network-manager",
                "service": "org.freedesktop.NetworkManager",
                "object_path": "/org/freedesktop/NetworkManager",
                "status": "CANDIDATE_UNVERIFIED_PENDING_PHASE_02_05",
            },
            {
                "id": "systemd-networkd",
                "service": "org.freedesktop.network1",
                "object_path": "/org/freedesktop/network1",
                "status": "CANDIDATE_UNVERIFIED_PENDING_PHASE_02_05",
            },
            {
                "id": "iwd",
                "service": "net.connman.iwd",
                "object_path": "/net/connman/iwd",
                "status": "CANDIDATE_UNVERIFIED_PENDING_PHASE_02_05",
            },
        ],
        "safety_rules": [
            "Report missing provider, offline state, and absent Wi-Fi hardware honestly as unavailable.",
            "Do not store SSIDs, passphrases, raw IP addresses, or MAC addresses in settings or logs.",
            "Do not expose arbitrary privileged network configuration endpoints.",
        ],
    },
}


def _is_strict_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _has_control_chars(value: str) -> bool:
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in value)


def _walk_forbidden_keys(
    obj: Any, forbidden: frozenset[str], path: str, errors: list[str], label: str
) -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            key_lower = str(k).lower()
            child = f"{path}.{k}" if path else str(k)
            if key_lower in forbidden:
                errors.append(f"{label}: forbidden key '{child}' is not allowed")
            _walk_forbidden_keys(v, forbidden, child, errors, label)
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            _walk_forbidden_keys(item, forbidden, f"{path}[{idx}]", errors, label)


def _is_safe_posix_abs_path(value: Any) -> bool:
    if not isinstance(value, str) or not ABS_POSIX_EXEC_RE.match(value):
        return False
    segments = value.split("/")[1:]
    return all(seg not in ("", ".", "..") for seg in segments)


def _is_safe_relative_posix_path(value: Any) -> bool:
    if not isinstance(value, str) or not value:
        return False
    if _has_control_chars(value) or "\x00" in value:
        return False
    if value.startswith(("/", "\\")) or "\\" in value:
        return False
    if re.match(r"^[A-Za-z]:", value):
        return False
    parts = value.split("/")
    return all(part not in ("", ".", "..") for part in parts)


def _contains_ip_address(value: str) -> bool:
    for token in re.split(r"[\s,;/\[\]]+", value):
        candidate = token.strip()
        if not candidate:
            continue
        # Only test tokens that could plausibly be IPv4 (dots) or IPv6 (colons).
        if "." not in candidate and ":" not in candidate:
            continue
        try:
            ipaddress.ip_address(candidate)
            return True
        except ValueError:
            continue
    return False


def _validate_shell_flag_safety(exec_path: str, args: list[str], label: str, errors: list[str]) -> None:
    basename = pathlib.PurePosixPath(exec_path).name.lower()
    if basename not in SHELL_INTERPRETERS:
        return
    for idx, arg in enumerate(args):
        if arg in ("-c", "-lc", "-ec") or SHORT_C_FLAG_RE.match(arg):
            errors.append(
                f"{label}: args[{idx}]='{arg}' attempts shell command-string execution via '{basename}'"
            )


def _validate_cyberdeck_shell_args(
    exec_path: str, args: list[str], label: str, errors: list[str]
) -> None:
    """Validate args targeting cyberdeck-shell against crates/shell/src/cli.rs."""
    if pathlib.PurePosixPath(exec_path).name != "cyberdeck-shell":
        return
    seen_view = False
    idx = 0
    while idx < len(args):
        arg = args[idx]
        if arg in ("-h", "--help"):
            idx += 1
            continue
        if arg == "--view":
            if seen_view:
                errors.append(f"{label}: cyberdeck-shell --view may only be specified once")
                return
            if idx + 1 >= len(args):
                errors.append(
                    f"{label}: missing value for cyberdeck-shell --view "
                    f"(expected one of {sorted(VALID_SHELL_VIEWS)})"
                )
                return
            val = args[idx + 1]
            if not val or val.startswith("-"):
                errors.append(
                    f"{label}: missing value for cyberdeck-shell --view "
                    f"(expected one of {sorted(VALID_SHELL_VIEWS)})"
                )
                return
            if val not in VALID_SHELL_VIEWS:
                errors.append(
                    f"{label}: invalid cyberdeck-shell --view value {val!r} "
                    f"(expected one of {sorted(VALID_SHELL_VIEWS)})"
                )
                return
            seen_view = True
            idx += 2
            continue
        if arg.startswith("--view="):
            if seen_view:
                errors.append(f"{label}: cyberdeck-shell --view may only be specified once")
                return
            val = arg[len("--view=") :]
            if not val:
                errors.append(
                    f"{label}: missing value for cyberdeck-shell --view= "
                    f"(expected one of {sorted(VALID_SHELL_VIEWS)})"
                )
                return
            if val not in VALID_SHELL_VIEWS:
                errors.append(
                    f"{label}: invalid cyberdeck-shell --view value {val!r} "
                    f"(expected one of {sorted(VALID_SHELL_VIEWS)})"
                )
                return
            seen_view = True
            idx += 1
            continue
        errors.append(f"{label}: unknown cyberdeck-shell argument {arg!r}")
        return


def validate_descriptor_data(
    data: Any,
    source_label: str,
    *,
    check_exec_exists: bool = False,
    target_arch: str | None = None,
) -> list[str]:
    """Validate a parsed application descriptor dict against schema v1."""
    errors: list[str] = []
    if not isinstance(data, dict):
        return [f"{source_label}: descriptor root must be a TOML table/object"]

    _walk_forbidden_keys(data, FORBIDDEN_SHELL_KEYS, "", errors, source_label)

    unknown_keys = sorted(set(data.keys()) - ALLOWED_APP_KEYS - FORBIDDEN_SHELL_KEYS)
    if unknown_keys:
        errors.append(f"{source_label}: unknown descriptor key(s): {', '.join(unknown_keys)}")

    missing_keys = sorted(REQUIRED_APP_KEYS - set(data.keys()))
    if missing_keys:
        errors.append(f"{source_label}: missing required key(s): {', '.join(missing_keys)}")

    version = data.get("schema_version")
    if "schema_version" in data and (not _is_strict_int(version) or version != APP_SCHEMA_VERSION):
        errors.append(
            f"{source_label}: schema_version must be integer {APP_SCHEMA_VERSION}, got {version!r}"
        )

    app_id = data.get("id")
    if "id" in data and (not isinstance(app_id, str) or not ID_RE.match(app_id)):
        errors.append(
            f"{source_label}: id must match {ID_RE.pattern}, got {app_id!r}"
        )

    name = data.get("name")
    if "name" in data:
        if not isinstance(name, str) or not (1 <= len(name.strip()) <= 80) or _has_control_chars(name):
            errors.append(f"{source_label}: name must be a 1..80 char string without control chars")

    if "description" in data:
        desc = data["description"]
        if not isinstance(desc, str) or not (1 <= len(desc.strip()) <= 240) or _has_control_chars(desc):
            errors.append(
                f"{source_label}: description must be a 1..240 char string without control chars"
            )

    exec_path = data.get("exec_path")
    exec_path_valid = False
    if "exec_path" in data:
        if not isinstance(exec_path, str):
            errors.append(f"{source_label}: exec_path must be a string")
        elif not _is_safe_posix_abs_path(exec_path):
            errors.append(
                f"{source_label}: exec_path '{exec_path}' must be a clean absolute POSIX path "
                "(no relative paths, traversal segments, whitespace, or shell strings)"
            )
        else:
            exec_path_valid = True
            if check_exec_exists:
                candidate = pathlib.Path(exec_path)
                if not candidate.exists():
                    errors.append(f"{source_label}: exec_path does not exist on host: '{exec_path}'")
                elif os.name == "posix" and not (candidate.is_file() and os.access(candidate, os.X_OK)):
                    errors.append(f"{source_label}: exec_path is not an executable file: '{exec_path}'")

    if "args" in data:
        args = data["args"]
        if not isinstance(args, list):
            errors.append(f"{source_label}: args must be an array of strings")
        else:
            string_args: list[str] = []
            for idx, arg in enumerate(args):
                if not isinstance(arg, str):
                    errors.append(
                        f"{source_label}: args[{idx}] must be a string, got {type(arg).__name__}"
                    )
                elif "\x00" in arg:
                    errors.append(f"{source_label}: args[{idx}] must not contain NUL byte")
                else:
                    string_args.append(arg)
            if exec_path_valid and isinstance(exec_path, str):
                _validate_shell_flag_safety(exec_path, string_args, source_label, errors)
                _validate_cyberdeck_shell_args(exec_path, string_args, source_label, errors)

    if "categories" in data:
        cats = data["categories"]
        if not isinstance(cats, list) or not cats:
            errors.append(f"{source_label}: categories must be a non-empty array of strings")
        else:
            seen_cats: set[str] = set()
            for idx, cat in enumerate(cats):
                if not isinstance(cat, str) or cat not in VALID_CATEGORIES:
                    errors.append(f"{source_label}: categories[{idx}] invalid value {cat!r}")
                elif cat in seen_cats:
                    errors.append(f"{source_label}: duplicate category {cat!r}")
                else:
                    seen_cats.add(cat)

    if "architectures" in data:
        archs = data["architectures"]
        if not isinstance(archs, list) or not archs:
            errors.append(f"{source_label}: architectures must be a non-empty array of strings")
        else:
            seen_archs: set[str] = set()
            for idx, arch in enumerate(archs):
                if not isinstance(arch, str) or arch not in VALID_ARCHITECTURES:
                    errors.append(
                        f"{source_label}: architectures[{idx}] invalid architecture tag {arch!r}; "
                        f"expected one of {sorted(VALID_ARCHITECTURES)}"
                    )
                elif arch in seen_archs:
                    errors.append(f"{source_label}: duplicate architecture tag {arch!r}")
                else:
                    seen_archs.add(arch)
            if target_arch is not None and seen_archs and target_arch not in seen_archs:
                errors.append(
                    f"{source_label}: descriptor architectures {sorted(seen_archs)} incompatible "
                    f"with target_arch '{target_arch}'"
                )

    if "icon" in data:
        icon = data["icon"]
        if not isinstance(icon, str) or not ICON_RE.match(icon):
            errors.append(f"{source_label}: icon must match {ICON_RE.pattern}, got {icon!r}")

    if "working_dir_policy" in data:
        wdp = data["working_dir_policy"]
        if not isinstance(wdp, str) or wdp not in VALID_WORKING_DIR_POLICIES:
            errors.append(
                f"{source_label}: working_dir_policy must be one of "
                f"{sorted(VALID_WORKING_DIR_POLICIES)}, got {wdp!r}"
            )

    if "desktop_entry_hint" in data:
        hint = data["desktop_entry_hint"]
        if not isinstance(hint, str) or not DESKTOP_HINT_RE.match(hint):
            errors.append(
                f"{source_label}: desktop_entry_hint must be a safe *.desktop filename, got {hint!r}"
            )

    if "availability" in data:
        avail = data["availability"]
        if not isinstance(avail, dict):
            errors.append(f"{source_label}: availability must be a table/object")
        else:
            unknown_av = sorted(set(avail.keys()) - ALLOWED_AVAILABILITY_KEYS - FORBIDDEN_SHELL_KEYS)
            if unknown_av:
                errors.append(
                    f"{source_label}: unknown availability key(s): {', '.join(unknown_av)}"
                )
            missing_av = sorted(REQUIRED_AVAILABILITY_KEYS - set(avail.keys()))
            if missing_av:
                errors.append(
                    f"{source_label}: availability missing required key(s): {', '.join(missing_av)}"
                )
            if "status" in avail and avail["status"] not in VALID_AVAILABILITY_STATUSES:
                errors.append(
                    f"{source_label}: availability.status invalid value {avail['status']!r}"
                )
            if "verification_required" in avail:
                vr = avail["verification_required"]
                if not isinstance(vr, str) or not (1 <= len(vr.strip()) <= 240) or _has_control_chars(vr):
                    errors.append(
                        f"{source_label}: availability.verification_required must be a 1..240 char string"
                    )
            if "candidate_package" in avail:
                pkg = avail["candidate_package"]
                if not isinstance(pkg, str) or not DEBIAN_PKG_RE.match(pkg):
                    errors.append(
                        f"{source_label}: availability.candidate_package invalid name {pkg!r}"
                    )
            if "requires_session" in avail and not isinstance(avail["requires_session"], bool):
                errors.append(f"{source_label}: availability.requires_session must be a boolean")
            if "run_as_root" in avail and avail["run_as_root"] is not False:
                errors.append(
                    f"{source_label}: availability.run_as_root must be false "
                    "(GUI/launcher apps must never run as root)"
                )

    return errors


def validate_descriptor_file(
    path: pathlib.Path,
    *,
    check_exec_exists: bool = False,
    target_arch: str | None = None,
) -> tuple[list[str], dict[str, Any] | None]:
    label = path.name
    if not path.is_file():
        return [f"{label}: file not found: {path}"], None
    try:
        raw = path.read_bytes()
        data = tomllib.loads(raw.decode("utf-8"))
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
        return [f"{label}: failed to parse TOML descriptor: {exc}"], None

    errs = validate_descriptor_data(
        data, label, check_exec_exists=check_exec_exists, target_arch=target_arch
    )
    return errs, data if not errs else None


def validate_descriptors_dir(
    directory: pathlib.Path,
    *,
    check_exec_exists: bool = False,
    target_arch: str | None = None,
) -> tuple[list[str], list[dict[str, Any]]]:
    errors: list[str] = []
    descriptors: list[dict[str, Any]] = []
    if not directory.is_dir():
        return [f"Missing app descriptors directory: {directory}"], descriptors

    files = sorted(directory.glob("*.toml"))
    if not files:
        return [f"No *.toml application descriptors found in {directory}"], descriptors

    seen_ids: dict[str, str] = {}
    for path in files:
        errs, parsed = validate_descriptor_file(
            path, check_exec_exists=check_exec_exists, target_arch=target_arch
        )
        errors.extend(errs)
        if parsed is not None:
            app_id = parsed["id"]
            if app_id in seen_ids:
                errors.append(
                    f"{path.name}: duplicate application id '{app_id}' "
                    f"(already defined in {seen_ids[app_id]})"
                )
            else:
                seen_ids[app_id] = path.name
                descriptors.append(parsed)

    return errors, descriptors


def _check_int_range(
    section: dict[str, Any],
    key: str,
    lo: int,
    hi: int,
    label: str,
    errors: list[str],
) -> int | None:
    if key not in section:
        return None
    val = section[key]
    if not _is_strict_int(val):
        errors.append(f"{label}.{key}: must be an integer, got {type(val).__name__}")
        return None
    if val < lo or val > hi:
        errors.append(f"{label}.{key}: value {val} out of allowed range [{lo}, {hi}]")
        return None
    return val


def _check_bool(section: dict[str, Any], key: str, label: str, errors: list[str]) -> bool | None:
    if key not in section:
        return None
    val = section[key]
    if not isinstance(val, bool):
        errors.append(f"{label}.{key}: must be a boolean, got {type(val).__name__}")
        return None
    return val


def _check_section_keys(
    section: Any,
    section_name: str,
    required_keys: frozenset[str],
    label: str,
    errors: list[str],
) -> dict[str, Any] | None:
    if not isinstance(section, dict):
        errors.append(f"{label}: [{section_name}] must be a TOML table")
        return None
    unknown = sorted(set(section.keys()) - required_keys - FORBIDDEN_SETTINGS_KEYS)
    if unknown:
        errors.append(f"{label}: [{section_name}] has unknown key(s): {', '.join(unknown)}")
    missing = sorted(required_keys - set(section.keys()))
    if missing:
        errors.append(f"{label}: [{section_name}] missing required key(s): {', '.join(missing)}")
    return section


def _scan_settings_strings(obj: Any, path: str, label: str, errors: list[str]) -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            child = f"{path}.{k}" if path else str(k)
            _scan_settings_strings(v, child, label, errors)
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            _scan_settings_strings(item, f"{path}[{idx}]", label, errors)
    elif isinstance(obj, str):
        if HARDCODED_HOME_RE.search(obj):
            errors.append(
                f"{label}: {path} must not hardcode a /home/<user> path; use relative/XDG paths"
            )
        if MAC_RE.search(obj):
            errors.append(f"{label}: {path} appears to contain a MAC address, which is forbidden")
        if _contains_ip_address(obj):
            errors.append(f"{label}: {path} appears to contain an IP address, which is forbidden")


def validate_settings_data(data: Any, source_label: str) -> list[str]:
    """Validate a parsed CyberDeck OS settings TOML dict against schema v1."""
    errors: list[str] = []
    if not isinstance(data, dict):
        return [f"{source_label}: settings root must be a TOML table/object"]

    _walk_forbidden_keys(data, FORBIDDEN_SETTINGS_KEYS, "", errors, source_label)
    _walk_forbidden_keys(data, FORBIDDEN_SHELL_KEYS, "", errors, source_label)
    _scan_settings_strings(data, "", source_label, errors)

    unknown_top = sorted(
        set(data.keys()) - SETTINGS_ALLOWED_KEYS - FORBIDDEN_SETTINGS_KEYS - FORBIDDEN_SHELL_KEYS
    )
    if unknown_top:
        errors.append(f"{source_label}: unknown top-level key(s): {', '.join(unknown_top)}")

    missing_top = sorted(SETTINGS_ALLOWED_KEYS - set(data.keys()))
    if missing_top:
        errors.append(f"{source_label}: missing required top-level key(s): {', '.join(missing_top)}")

    if "schema_version" in data:
        sv = data["schema_version"]
        if not _is_strict_int(sv) or sv != SETTINGS_SCHEMA_VERSION:
            errors.append(
                f"{source_label}: schema_version must be integer {SETTINGS_SCHEMA_VERSION}, got {sv!r}"
            )

    paths = _check_section_keys(
        data.get("paths"),
        "paths",
        frozenset(
            {
                "use_xdg_user_dirs",
                "apps_system_dir",
                "apps_user_subdir",
                "projects_subdir",
                "games_subdir",
                "captures_subdir",
            }
        ),
        source_label,
        errors,
    ) if "paths" in data else None
    if paths is not None:
        _check_bool(paths, "use_xdg_user_dirs", f"{source_label}: paths", errors)
        sys_dir = paths.get("apps_system_dir")
        if "apps_system_dir" in paths and not _is_safe_posix_abs_path(sys_dir):
            errors.append(
                f"{source_label}: paths.apps_system_dir must be a clean absolute POSIX path"
            )
        for rel_key in ("apps_user_subdir", "projects_subdir", "games_subdir", "captures_subdir"):
            if rel_key in paths and not _is_safe_relative_posix_path(paths[rel_key]):
                errors.append(
                    f"{source_label}: paths.{rel_key} must be a safe relative POSIX subpath"
                )

    display = _check_section_keys(
        data.get("display"),
        "display",
        frozenset(
            {"scale_percent", "brightness_percent", "screen_timeout_seconds", "reduced_motion"}
        ),
        source_label,
        errors,
    ) if "display" in data else None
    if display is not None:
        _check_int_range(display, "scale_percent", 50, 300, f"{source_label}: display", errors)
        _check_int_range(display, "brightness_percent", 1, 100, f"{source_label}: display", errors)
        _check_int_range(
            display, "screen_timeout_seconds", 0, 86400, f"{source_label}: display", errors
        )
        _check_bool(display, "reduced_motion", f"{source_label}: display", errors)

    telemetry = _check_section_keys(
        data.get("telemetry"),
        "telemetry",
        frozenset(
            {"poll_interval_ms", "hidden_poll_interval_ms", "socket_path", "request_timeout_ms"}
        ),
        source_label,
        errors,
    ) if "telemetry" in data else None
    if telemetry is not None:
        poll_ms = _check_int_range(
            telemetry, "poll_interval_ms", 500, 60000, f"{source_label}: telemetry", errors
        )
        hidden_ms = _check_int_range(
            telemetry, "hidden_poll_interval_ms", 1000, 300000, f"{source_label}: telemetry", errors
        )
        if poll_ms is not None and hidden_ms is not None and hidden_ms < poll_ms:
            errors.append(
                f"{source_label}: telemetry.hidden_poll_interval_ms ({hidden_ms}) "
                f"must be >= poll_interval_ms ({poll_ms})"
            )
        if "socket_path" in telemetry and not _is_safe_posix_abs_path(telemetry["socket_path"]):
            errors.append(
                f"{source_label}: telemetry.socket_path must be a clean absolute POSIX path"
            )
        _check_int_range(
            telemetry, "request_timeout_ms", 100, 30000, f"{source_label}: telemetry", errors
        )

    launcher = _check_section_keys(
        data.get("launcher"),
        "launcher",
        frozenset(
            {
                "enable_user_app_descriptors",
                "verify_exec_exists",
                "allow_shell_strings",
                "max_restart_attempts",
                "restart_backoff_ms",
            }
        ),
        source_label,
        errors,
    ) if "launcher" in data else None
    if launcher is not None:
        _check_bool(
            launcher, "enable_user_app_descriptors", f"{source_label}: launcher", errors
        )
        _check_bool(launcher, "verify_exec_exists", f"{source_label}: launcher", errors)
        if "allow_shell_strings" in launcher and launcher["allow_shell_strings"] is not False:
            errors.append(
                f"{source_label}: launcher.allow_shell_strings must be false"
            )
        _check_int_range(
            launcher, "max_restart_attempts", 0, 10, f"{source_label}: launcher", errors
        )
        _check_int_range(
            launcher, "restart_backoff_ms", 100, 60000, f"{source_label}: launcher", errors
        )

    power = _check_section_keys(
        data.get("power"),
        "power",
        frozenset(
            {
                "provider",
                "require_confirmation",
                "allow_suspend",
                "allow_reboot",
                "allow_poweroff",
                "idle_action",
            }
        ),
        source_label,
        errors,
    ) if "power" in data else None
    if power is not None:
        if "provider" in power and power["provider"] not in POWER_PROVIDERS:
            errors.append(
                f"{source_label}: power.provider must be one of {sorted(POWER_PROVIDERS)}"
            )
        req_conf = _check_bool(power, "require_confirmation", f"{source_label}: power", errors)
        _check_bool(power, "allow_suspend", f"{source_label}: power", errors)
        allow_reboot = _check_bool(power, "allow_reboot", f"{source_label}: power", errors)
        allow_poweroff = _check_bool(power, "allow_poweroff", f"{source_label}: power", errors)
        if req_conf is False and (allow_reboot is True or allow_poweroff is True):
            errors.append(
                f"{source_label}: power.require_confirmation must be true when reboot/poweroff is allowed"
            )
        if "idle_action" in power and power["idle_action"] not in IDLE_ACTIONS:
            errors.append(
                f"{source_label}: power.idle_action must be one of {sorted(IDLE_ACTIONS)}"
            )

    network = _check_section_keys(
        data.get("network"),
        "network",
        frozenset({"provider", "wifi_enabled_by_default", "show_unavailable_adapters"}),
        source_label,
        errors,
    ) if "network" in data else None
    if network is not None:
        if "provider" in network and network["provider"] not in NETWORK_PROVIDERS:
            errors.append(
                f"{source_label}: network.provider must be one of {sorted(NETWORK_PROVIDERS)}"
            )
        _check_bool(network, "wifi_enabled_by_default", f"{source_label}: network", errors)
        _check_bool(network, "show_unavailable_adapters", f"{source_label}: network", errors)

    logging_cfg = _check_section_keys(
        data.get("logging"),
        "logging",
        frozenset({"level", "max_log_size_kib", "max_log_files"}),
        source_label,
        errors,
    ) if "logging" in data else None
    if logging_cfg is not None:
        if "level" in logging_cfg and logging_cfg["level"] not in LOG_LEVELS:
            errors.append(
                f"{source_label}: logging.level must be one of {sorted(LOG_LEVELS)}"
            )
        _check_int_range(logging_cfg, "max_log_size_kib", 64, 65536, f"{source_label}: logging", errors)
        _check_int_range(logging_cfg, "max_log_files", 1, 20, f"{source_label}: logging", errors)

    return errors


def validate_settings_file(path: pathlib.Path) -> tuple[list[str], dict[str, Any] | None]:
    label = path.name
    if not path.is_file():
        return [f"{label}: settings file not found: {path}"], None
    try:
        raw = path.read_bytes()
        data = tomllib.loads(raw.decode("utf-8"))
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
        return [f"{label}: failed to parse settings TOML: {exc}"], None

    errs = validate_settings_data(data, label)
    return errs, data if not errs else None


def atomic_write_settings(
    target_path: pathlib.Path,
    toml_content: str,
    *,
    simulate_failure_before_replace: bool = False,
) -> pathlib.Path:
    """Validate and atomically replace a settings TOML file (temp + os.replace).

    If TOML parsing, schema validation, temp write, or replacement fails, the
    prior valid target_path is left untouched and any temporary file is removed.
    """
    try:
        parsed = tomllib.loads(toml_content)
    except tomllib.TOMLDecodeError as exc:
        raise ValueError(f"Refusing to write corrupted TOML settings: {exc}") from exc

    errors = validate_settings_data(parsed, target_path.name)
    if errors:
        raise ValueError("Refusing to write invalid settings: " + "; ".join(errors))

    target_path.parent.mkdir(parents=True, exist_ok=True)
    payload = toml_content.replace("\r\n", "\n").encode("utf-8")

    tmp_path: pathlib.Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=target_path.parent,
            prefix=f".{target_path.name}.",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp_path = pathlib.Path(tmp.name)
            tmp.write(payload)
            tmp.flush()
            os.fsync(tmp.fileno())
        if os.name == "posix":
            os.chmod(tmp_path, 0o600)
        if simulate_failure_before_replace:
            raise OSError("Simulated interrupted write before os.replace")
        os.replace(tmp_path, target_path)
        tmp_path = None
        return target_path
    finally:
        if tmp_path is not None:
            try:
                tmp_path.unlink(missing_ok=True)
            except OSError:
                pass


def validate_managed_subpath(base_dir: pathlib.Path, user_relative: str) -> pathlib.Path:
    """Resolve a user-supplied relative path safely inside a managed directory."""
    if not _is_safe_relative_posix_path(user_relative):
        raise ValueError(f"Unsafe managed subpath rejected: {user_relative!r}")
    base_resolved = base_dir.resolve()
    candidate = (base_resolved / user_relative).resolve()
    if not candidate.is_relative_to(base_resolved):
        raise ValueError(f"Managed subpath escapes base directory: {user_relative!r}")
    return candidate


def demonstrate_literal_arg_safety(descriptor: dict[str, Any]) -> dict[str, Any]:
    """Build a safe argv representation proving metacharacters stay literal.

    Never invokes a shell and never spawns a subprocess.
    """
    errors = validate_descriptor_data(descriptor, descriptor.get("id", "descriptor"))
    if errors:
        raise ValueError("Cannot build argv for invalid descriptor: " + "; ".join(errors))

    exec_path: str = descriptor["exec_path"]
    args: list[str] = list(descriptor["args"])
    argv = [exec_path, *args]
    metachar_indices = [idx for idx, item in enumerate(args) if SHELL_META_RE.search(item)]
    return {
        "id": descriptor["id"],
        "exec_path": exec_path,
        "argv": argv,
        "arg_types": [type(item).__name__ for item in argv],
        "shell_used": False,
        "execution_performed": False,
        "literal_metachar_arg_indices": metachar_indices,
    }


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Validate CyberDeck OS Phase 06 app descriptors and settings TOML."
    )
    parser.add_argument("--apps-dir", help="Directory containing *.toml app descriptors")
    parser.add_argument("--settings", help="Path to settings TOML file")
    parser.add_argument(
        "--check-exec-exists",
        action="store_true",
        help="Verify exec_path exists on the current host (for Linux VM checks)",
    )
    parser.add_argument(
        "--target-arch",
        choices=sorted(VALID_ARCHITECTURES),
        help="Verify descriptors support the specified target architecture",
    )
    parser.add_argument(
        "--demo-literal-args",
        help="Show safe fixed argv array for a descriptor without executing it",
    )
    parser.add_argument(
        "--print-contracts",
        action="store_true",
        help="Print documented systemd-logind D-Bus power and network provider contracts",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON output to stdout")
    return parser


def main() -> int:
    parser = _build_parser()
    args = parser.parse_args()

    if not any([args.apps_dir, args.settings, args.demo_literal_args, args.print_contracts]):
        parser.error(
            "Specify at least one of --apps-dir, --settings, --demo-literal-args, or --print-contracts"
        )

    errors: list[str] = []
    result: dict[str, Any] = {"ok": True, "errors": errors}

    if args.apps_dir:
        app_errs, apps = validate_descriptors_dir(
            pathlib.Path(args.apps_dir),
            check_exec_exists=args.check_exec_exists,
            target_arch=args.target_arch,
        )
        errors.extend(app_errs)
        result["apps"] = [
            {
                "id": app["id"],
                "exec_path": app["exec_path"],
                "architectures": app["architectures"],
                "availability_status": app.get("availability", {}).get("status"),
            }
            for app in apps
        ]

    if args.settings:
        set_errs, parsed_settings = validate_settings_file(pathlib.Path(args.settings))
        errors.extend(set_errs)
        if parsed_settings is not None:
            result["settings_schema_version"] = parsed_settings["schema_version"]

    if args.demo_literal_args:
        demo_path = pathlib.Path(args.demo_literal_args)
        demo_errs, demo_desc = validate_descriptor_file(
            demo_path,
            check_exec_exists=args.check_exec_exists,
            target_arch=args.target_arch,
        )
        errors.extend(demo_errs)
        if demo_desc is not None:
            result["literal_arg_demo"] = demonstrate_literal_arg_safety(demo_desc)

    if args.print_contracts:
        result["provider_contracts"] = PROVIDER_CONTRACTS

    result["ok"] = len(errors) == 0

    if args.json:
        print(json.dumps(result, indent=2))
    else:
        if errors:
            for err in errors:
                print(f"ERROR: {err}", file=sys.stderr)
        else:
            if args.apps_dir:
                print(f"App descriptors OK: {len(result.get('apps', []))} valid descriptor(s).")
            if args.settings:
                print("Settings OK: schema_version=1 validated.")
            if "literal_arg_demo" in result:
                demo = result["literal_arg_demo"]
                print(
                    f"Literal argv demo (shell_used={demo['shell_used']}, "
                    f"executed={demo['execution_performed']}): {demo['argv']!r}"
                )
            if args.print_contracts:
                print(json.dumps(PROVIDER_CONTRACTS, indent=2))

    return 0 if result["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
