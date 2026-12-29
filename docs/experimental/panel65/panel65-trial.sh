#!/bin/sh
# Physical test ONLY after an independently matched experimental RAM boot,
# never automatically run. No custom modes, voltage, flash or persistent config.
set -eu
fail() { printf 'BLOCKED: %s\n' "$*" >&2; exit 2; }
[ "$#" -eq 1 ] || fail 'usage: panel65-trial.sh DSI-output-name'
output="$1"
printf '%s\n' "$output" | grep -Eq '^DSI-[0-9]+$' || fail 'provide exact DSI output, not another monitor'
[ "$(id -u)" -ne 0 ] || fail 'run as actual non-root Wayland session user'
[ "$(uname -m)" = aarch64 ] || fail 'ARM64 tablet required'
case "$(uname -r)" in *-cyberdeck-tbx304l-panel65-exp) ;; *) fail 'only separately versioned panel65 experiment allowed';; esac
[ -r /proc/device-tree/model ] || fail 'cannot verify model'
case "$(tr -d '\000' </proc/device-tree/model)" in *TB-X304L*) ;; *) fail 'wrong tablet';; esac
[ -r /run/cyberdeck-ramboot-info ] || fail 'verified RAM-only boot marker required'
[ -r /sys/module/panel_lenovo_tbx304x_nt35521s_boe/parameters/experimental_65hz ] || fail 'driver opt-in evidence absent'
case "$(cat /sys/module/panel_lenovo_tbx304x_nt35521s_boe/parameters/experimental_65hz)" in Y|1) ;; *) fail 'driver opt-in not enabled';; esac
command -v wlr-randr >/dev/null || fail 'wlr-randr unavailable'
command -v timeout >/dev/null || fail 'timeout unavailable'
[ -n "${WAYLAND_DISPLAY:-}" ] || fail 'no active Wayland session'
[ -t 0 ] || fail 'interactive confirmation required'
# Require compositor acceptance of advertised modes only; do not invent a custom mode.
timeout 5s wlr-randr --dryrun --output "$output" --mode 800x1280@60Hz || fail '60 Hz dry-run rejected'
timeout 5s wlr-randr --dryrun --output "$output" --mode 800x1280@65Hz || fail '65 Hz dry-run rejected'
printf '%s\n' 'Only continue if display is currently stable at 60Hz, external recovery path and p14b-b07 rollback are ready.' \
 'The test ends at 60Hz; user-space watchdog cannot recover a kernel/DSI hang. Power-cycle to stock RAM boot if needed.' \
 'Type TEST65 to start a brief experiment:'
IFS= read -r answer
[ "$answer" = TEST65 ] || fail 'confirmation not given'
restore() { timeout 5s wlr-randr --output "$output" --mode 800x1280@60Hz; }
restore || fail 'cannot establish stock 60 Hz'
# Arm independent watchdog before trying 65; no persistent selection.
( trap '' HUP; sleep 15; restore ) &
watchdog=$!
trap 'restore || printf "%s\n" "WARNING: 60Hz restore failed; use verified rollback" >&2' EXIT
trap 'exit 130' HUP INT TERM
if timeout 5s wlr-randr --output "$output" --mode 800x1280@65Hz; then
  printf '%s\n' '65 Hz request accepted by compositor; physical display still needs observation. Returning to 60 Hz.'
  sleep 8
else
  printf '%s\n' '65 Hz request failed. Returning to 60 Hz.' >&2
fi
restore || fail '60Hz restore call failed; use verified rollback'
if ! wait "$watchdog"; then fail 'independent 60Hz restore failed; use verified rollback'; fi
trap - EXIT HUP INT TERM
printf '%s\n' '60 Hz restore requests accepted. Visually verify panel and touch. No persistent change. No physical PASS inferred.'
