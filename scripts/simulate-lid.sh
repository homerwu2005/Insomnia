#!/bin/bash
# Drive Insomnia's lid-close action path without touching the hinge, for
# the real-Mac checks listed in CONTRIBUTING.md on a machine whose lid has
# to stay open. Writes "closed" or "open" to APP_SUPPORT/simulate-lid; the
# running app (LidSimulation.swift) reads and deletes the file and runs the
# same actions a real lid event would: darken the display and keyboard
# backlight, mute, freeze, and the reverse on "open".
#
# Only a build that compiled the watcher in reads the file: debug builds
# (`swift build`, `swift run`) and a release build installed with
#   INSOMNIA_LID_SIMULATION=1 ./scripts/install.sh
# A normal install has no watcher (LidSimulationBuild in LidSimulation.swift),
# so this script writes a file nothing reads. Such a build logs "Lid
# simulation build" at launch and shows the same line in the status menu
# and in Settings; check for it before relying on this script.
#
# Same trust boundary as config.json: anyone who can write the support
# directory already controls the app. The app only acts on the trigger
# while a session is active; otherwise the file is consumed and ignored at
# the next session start, so run this only during a session.
#
# Honours INSOMNIA_HOME with the same layout as the app (see Paths.swift),
# but only for an explicitly marked test harness.
set -euo pipefail
if [[ -n "${INSOMNIA_HOME:-}" && "${INSOMNIA_RELOCATED_HOME:-}" != 1 ]]; then
  echo "INSOMNIA_HOME is set ($INSOMNIA_HOME) without INSOMNIA_RELOCATED_HOME=1; refusing to write to a relocated tree." >&2
  exit 1
fi

APP_SUPPORT="${INSOMNIA_HOME:-$HOME/Library/Application Support/Insomnia}"
TRIGGER="$APP_SUPPORT/simulate-lid"
MKTEMP=/usr/bin/mktemp
MV=/bin/mv
CAT=/bin/cat
RM=/bin/rm

usage() {
  "$CAT" >&2 <<USAGE
usage: $(/usr/bin/basename "$0") closed|open

Writes the lid event to "$TRIGGER" for a running Insomnia
session to act on. Only a marked test harness (INSOMNIA_RELOCATED_HOME=1) may
set INSOMNIA_HOME to target a relocated support dir.

Only a build with the watcher compiled in reads it: a debug build, or a
release build installed with INSOMNIA_LID_SIMULATION=1 ./scripts/install.sh.
A normal install ignores the file.
USAGE
  exit 2
}

[[ $# -eq 1 ]] || usage
case "$1" in
  closed|open) event="$1" ;;
  *) usage ;;
esac

[[ -d "$APP_SUPPORT" && ! -L "$APP_SUPPORT" && -O "$APP_SUPPORT" ]] || { echo "no support directory at $APP_SUPPORT; is Insomnia installed?" >&2; exit 1; }

# Write next to the target and rename, so the watcher never reads a
# half-written or empty file. mktemp creates the private path with O_EXCL and
# 0600; refuse a symlink in its place before writing through it.
tmp="$("$MKTEMP" "$APP_SUPPORT/.simulate-lid.tmp.XXXXXX")" || {
  echo "could not make a private trigger file in $APP_SUPPORT" >&2
  exit 1
}
safe_file() {
  [[ ! -L "$1" && -f "$1" && -O "$1" && "$(/usr/bin/stat -f %l "$1")" == 1 ]]
}
if ! safe_file "$tmp"; then
  echo "the private trigger path $tmp is not a regular file" >&2
  exit 1
fi
printf '%s\n' "$event" > "$tmp"
# Validate before publishing. The watcher can claim the name immediately.
if ! safe_file "$tmp" || ! IFS= read -r written < "$tmp" || [[ "$written" != "$event" ]]; then
  "$RM" -f "$tmp"
  echo "could not verify the private trigger" >&2
  exit 1
fi
if [[ -e "$TRIGGER" || -L "$TRIGGER" ]] && ! safe_file "$TRIGGER"; then
  "$RM" -f "$tmp"
  echo "the trigger path $TRIGGER is not a regular file; refusing to overwrite it" >&2
  exit 1
fi
if ! "$MV" -f "$tmp" "$TRIGGER"; then
  "$RM" -f "$tmp"
  echo "could not write the trigger to $TRIGGER" >&2
  exit 1
fi
echo "lid $event: trigger written to $TRIGGER"
echo "note: only a build with the watcher compiled in acts on it (INSOMNIA_LID_SIMULATION=1 install, or a debug build); a normal install ignores the file"
