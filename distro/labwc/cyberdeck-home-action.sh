#!/bin/sh
# Return to the existing Home window and send a fixed panel action to it, without spawning a duplicate.
set -eu
case "${1:-}" in home|apps|controls|notices) action="$1" ;; *) exit 2 ;; esac
[ "$(id -u)" -ne 0 ] || exit 1
[ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] && [ -O "$XDG_RUNTIME_DIR" ] || exit 1
umask 077
# The launcher reads only this bounded, atomic command file within the user's runtime directory.
tmp="$(mktemp "$XDG_RUNTIME_DIR/.cyberdeck-panel.XXXXXX")"
trap 'rm -f "$tmp"' EXIT HUP INT TERM
printf '%s\n' "$action" > "$tmp"
mv -f "$tmp" "$XDG_RUNTIME_DIR/cyberdeck-panel-action"
wlrctl toplevel focus 'title:CyberspaceOS Desktop'
