#!/bin/bash
# Insomnia backstop: restore the machine from the recovery records.
# Runs from launchd (RunAtLoad + StartInterval 60, installed by install.sh)
# and from install.sh / uninstall.sh. Needs no Insomnia process and no Swift.
#
# Where it lives: install.sh copies this file into the app bundle at
# Insomnia.app/Contents/Resources/backstop.sh before signing the bundle, so
# the signature's resource seal covers it. The LaunchAgent's command line
# runs `codesign --verify --strict` on the bundle against the requirement
# pinned in the plist (for an ad-hoc build, the cdhash of that build) and
# execs this file only when that passes; an edited copy makes the check fail
# and the agent logs one line and runs nothing. Nothing executable is kept in
# Application Support (installs before this layout ran a writable copy from
# there; install.sh removes it once the new agent is loaded).
#
# Every run is one transaction under APP_SUPPORT/.recovery.lock, an flock(2)
# exclusive lock on the same file the app locks: read session.json and
# state.json, decide, undo, publish the new journal atomically, release. If
# the lock is not free within LOCK_TIMEOUT_SECONDS the run does nothing and
# exits 75; launchd retries a minute later. The lock file is never unlinked
# or replaced here, so every party locks the same inode. The one run that
# skips the lock is the idle one (see Idle below).
#
# Locking detail: the script opens the lock file on fd 9 and locks that fd
# with `lockf <fd>`. If a caller (uninstall.sh) already holds the lock and
# passes its handle down as fd 9, locking fd 9 again shares the caller's lock
# instead of deadlocking against it; fd 9 is accepted only if its inode is
# the lock file's inode.
#
# Decision under the recovery lock:
#   - session.json valid (endsAt in the future) and no --force: exit 0.
#   - Missing state.json and a committed sleep claim: rebuild that entry
#     before retiring the session. Legacy deadlines alone carry no claim.
#   - Otherwise, state.json missing or clean: nothing is undone and nothing privileged
#     runs; an expired session.json is removed. Exit 0. Entries in
#     savedAudioOutputs alone count as clean (see below).
#   - state.json dirty: undo each journaled entry from the journal alone:
#       sleepDisabledByUs   -> sudo -n pmset -a disablesleep 0 once, then
#                              verify only while sleepRestorePendingVerification is set
#       lowPowerSetByUs     -> sudo -n pmset -b lowpowermode 0
#       frozenProcesses     -> SIGCONT, but only to a pid verified to be the
#                              process the app froze. Entries that record
#                              startedAtMicros are handed to the app
#                              binary (INSOMNIA_BIN --resume-frozen
#                              <seconds>) in one call with a time limit, one
#                              line per entry on its standard input. For
#                              each entry in turn it does one kernel lookup
#                              (start time to the microsecond, boot session,
#                              stopped state) immediately followed by that
#                              entry's SIGCONT; this script never signals
#                              such an entry itself. The binary runs only
#                              when the bundle's Info.plist declares the
#                              interface version this script speaks
#                              (InsomniaResumeFrozenVersion), and it keeps
#                              the lock on fd 9 until it exits, which it does
#                              by itself after <seconds>. When the binary is
#                              missing, does not declare that version, cannot
#                              run, times out, or answers anything but one
#                              documented line per entry, those entries are
#                              kept and not signaled. An entry
#                              without startedAtMicros (an older build) is
#                              only observed here: a pid gone, running, or
#                              not matching on start second, boot session or
#                              uid is cleared without a signal. One that is
#                              stopped and matches has only a one-second
#                              identity, so it is kept, not signaled: a pid
#                              reused within that second could be someone
#                              else's process. A pid that cannot be observed
#                              (ps fails or prints something unparseable) is
#                              kept too. An entry from another boot session
#                              is cleared without a lookup.
#       frozenPids (legacy)  -> never signaled and never cleared here, even if
#                              the pid is gone: nothing proves the stopped
#                              process is ours. Only the app resolves them.
#       savedOutputVolume / savedMuted -> CoreAudio; only the app can restore
#                              these. Kept for the app's reconcile.
#       savedAudioOutputs   -> CoreAudio volume and mute of each output
#                              device a lid close muted, by device UID (volume
#                              0 and noVolume true for a device without a
#                              volume); only
#                              the app can restore these, and only while the
#                              device is connected. Kept for the app, and on
#                              their own they leave the journal clean: an
#                              entry can wait days for its device, the app's
#                              menu shows it, and an error every minute here
#                              would only fill the log. They are logged once
#                              when this run removes a session or undoes
#                              something else.
#       savedDisplayBrightness / savedKeyboardBrightness -> display brightness
#                              and keyboard backlight the app set to 0 on lid
#                              close; only the app can restore these (private
#                              frameworks). Kept for the app's reconcile.
#                              With displayRestoreRefused / keyboardRestore-
#                              Refused true, the app's private-call guard
#                              refused that restore on this macOS: kept, and
#                              not dirty, since no run here or of that app
#                              build can restore it.
#       displayRestoredUnderLowPower, keptDisplayUnderLowPower,
#       keptDisplayUnderLowPowerBoot, keptDisplayReadLit -> the app's own
#                              records about a display restore under its Low
#                              Power Mode and about a kept display entry.
#                              Nothing to undo and not dirty: never read for
#                              an undo here, and kept as they are for the
#                              app, with one change. Before this run
#                              switches Low Power Mode off, a record of the
#                              kept entry gets this boot's
#                              kern.bootsessionuuid (empty if it cannot be
#                              read) as keptDisplayUnderLowPowerBoot, in a
#                              journal published first, so the app takes no
#                              reading of that entry in this boot as the
#                              user's level while the panel comes back from
#                              the mode, even if the journal written after
#                              the undo is lost. If that journal cannot be
#                              published, the mode is left on and kept for
#                              retry. Their types are checked, and the three
#                              keys about the kept entry are also read from
#                              the file's text as the app reads it
#                              (record_text_problems): at the top level, with
#                              escapes in keys decoded. A number the app
#                              cannot decode, one of these keys found twice
#                              there, or text the check cannot follow makes
#                              the journal malformed.
#       appNapOverrides     -> NSAppSleepDisabled the app set to YES in an
#                              agent app's preferences, with the value it had
#                              before: defaults write <bundleId>
#                              NSAppSleepDisabled -bool <previous>, or
#                              defaults delete <bundleId> NSAppSleepDisabled
#                              when the key was absent. A delete that fails
#                              counts as done only when defaults read then
#                              says the key is not there ("does not exist"
#                              up to macOS 26, "Could not find key" or
#                              "Domain ... not found" on macOS 27); a read
#                              that fails any other way proves nothing and
#                              the entry stays.
#     A flag is cleared only after its undo succeeded. Unknown keys survive.
#     Exit 0 only when the journal is clean afterwards; otherwise exit 1 so
#     the failure is visible and the next periodic run retries.
#   - state.json unreadable, not a JSON object, or with a known key of the
#     wrong type: keep both files, mark a due regular session retired,
#     run no undo commands and exit 1.
#   - A time-invalid session is quarantined before undo. Expired and
#     forced sessions move to session.json.ended-<stamp> until success.
#     A later clock correction cannot revive a partially undone session.
#   - Malformed and unreadable regular sessions are treated as expired.
#     Move them to session.json.unreadable-<local stamp> before undo,
#     even when the journal will stay dirty. Preserve the bytes.
#     Nonregular entries are never opened and move only after success.
#     A nonregular state.json is malformed.
#   - Both files are bounded while this run holds the lock, before any
#     per-entry plutil fork: session.json may be at most MAX_SESSION_BYTES
#     bytes with at most MAX_SESSION_ENTRIES extensions, and state.json at
#     most MAX_STATE_BYTES bytes with at most MAX_JOURNAL_ENTRIES entries in
#     each array. An oversized or too-long session.json is malformed (moved
#     aside before undo). A journal above the byte limit is
#     never parsed. For an overlong array only a validated sleep claim
#     is handled. The other entries stay for the app.
#
# For an entry without startedAtMicros the shell never signals: a start
# second is not enough to rule out a reused pid, and the app does not signal
# such an entry either. For entries with microseconds a lookup and a signal
# are still two operations, in the app binary; the binary does each entry's
# lookup right before that entry's signal, never all lookups first.
#
# --force: treat the session as expired even if endsAt is in the future
# (used by install.sh / uninstall.sh to end a stale session deliberately).
#
# Production scripts reject relocated homes. Only private test copies
# with substituted system commands may operate on a fixture.
set -euo pipefail
# Preserve the caller/OS time zone for human-readable log lines, logged endsAt
# and unreadable stamps. Internal date parsing and process start stamps below
# still use TZ=UTC.
LOG_TZ="${TZ-}"
LOG_TZ_WAS_SET=0
if [[ -n "${TZ+x}" ]]; then LOG_TZ_WAS_SET=1; fi
export LC_ALL=C TZ=UTC
# This constant is patched in the same private copy as the fake tools.
# Environment variables alone must never enable real system operations.
FIXTURE_SCRIPT=0
if [[ -n "${INSOMNIA_HOME:-}" || "${INSOMNIA_RELOCATED_HOME:-}" == 1 ]]; then
  if [[ "$FIXTURE_SCRIPT" != 1 || "${INSOMNIA_RELOCATED_HOME:-}" != 1 || -z "${INSOMNIA_HOME:-}" ]]; then
    echo "Refusing INSOMNIA_HOME outside an isolated test copy. Nothing was changed." >&2
    exit 1
  fi
fi
# Everything this run creates (log lines, the lock file, the published
# journal, the directories) is owner-only, like the files the app writes.
umask 077

# Fixed tool paths: never taken from PATH or the environment. Tests patch
# these lines in a private copy of the script.
PMSET=/usr/bin/pmset
SUDO=/usr/bin/sudo
PLUTIL=/usr/bin/plutil
LOCKF=/usr/bin/lockf
PS=/bin/ps
KILL=/bin/kill
SYSCTL=/usr/sbin/sysctl
ID=/usr/bin/id
CHMOD=/bin/chmod
DEFAULTS=/usr/bin/defaults
DATE=/bin/date
MKDIR=/bin/mkdir
RM=/bin/rm
MV=/bin/mv
CP=/bin/cp
MKTEMP=/usr/bin/mktemp
CAT=/bin/cat
GREP=/usr/bin/grep
HEAD=/usr/bin/head
TR=/usr/bin/tr
SLEEP=/bin/sleep
# A journal and a session are small by design. Refuse an oversized file or an
# array with too many entries before any per-entry fork, so a local file
# cannot keep the recovery lock for an unbounded amount of work.
MAX_STATE_BYTES=1048576
MAX_SESSION_BYTES=1048576
MAX_JOURNAL_ENTRIES=256
MAX_SESSION_ENTRIES=256
# BSD stat: GNU coreutils stat, first on PATH in many Homebrew setups, reads
# -f as --file-system, so `-f %i` and `-f %z` print no inode or size.
STAT=/usr/bin/stat
# The app binary, for the microsecond identity check of frozenProcesses
# entries (see above), and the bundle's Info.plist, which must declare
# InsomniaResumeFrozenVersion RESUME_FROZEN_VERSION before the binary is
# run: an older build has no such mode and would open the menu bar app
# instead. Fixed paths like the tools, never PATH. install.sh puts the
# bundle here, copying the binary before Info.plist.
RELOCATED_APP=""
if [[ "${INSOMNIA_RELOCATED_HOME:-}" == 1 && -n "${INSOMNIA_HOME:-}" ]]; then RELOCATED_APP="${INSOMNIA_HOME%/}/Insomnia.app"; fi
INSOMNIA_BIN="${RELOCATED_APP:-${HOME:-}/Applications/Insomnia.app}/Contents/MacOS/Insomnia"
INSOMNIA_INFO="${RELOCATED_APP:-${HOME:-}/Applications/Insomnia.app}/Contents/Info.plist"
# The same real uid install.sh grants. From PATH or effective uid here, a
# wrong value could misjudge a frozen process and leave it stopped.
UID_NUM="$("$ID" -ru)"
if [[ ! "$UID_NUM" =~ ^[0-9]+$ ]]; then
  printf 'backstop: could not read a numeric uid from %s -ru; nothing was changed\n' "$ID" >&2
  exit 1
fi
# The copy sealed in a bundle uses that bundle's binary and Info.plist
# instead. Everything that runs that copy (the LaunchAgent, install.sh,
# uninstall.sh) verifies the whole bundle first, and the app pins the bundle
# it runs from, so a bundle moved out of ~/Applications resumes its entries
# with its own sealed binary, not with another install's or with none. A
# checkout's copy keeps the paths above.
case "${BASH_SOURCE[0]}" in
  /*.app/Contents/Resources/backstop.sh)
    BUNDLED_APP="${BASH_SOURCE[0]%/Contents/Resources/backstop.sh}"
    INSOMNIA_BIN="$BUNDLED_APP/Contents/MacOS/Insomnia"
    INSOMNIA_INFO="$BUNDLED_APP/Contents/Info.plist"
    ;;
esac
RESUME_FROZEN_VERSION=1
LOCK_TIMEOUT_SECONDS=10
# Longest a single undo command (sudo pmset, defaults) may run before it is
# sent SIGTERM, and how long it then gets to exit before this run fails closed.
COMMAND_TIMEOUT_SECONDS=30
KILL_GRACE_SECONDS=3

force=0
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    -h|--help) echo "usage: $0 [--force]"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ -n "${INSOMNIA_HOME:-}" ]]; then
  APP_SUPPORT="$INSOMNIA_HOME"
  LOG_DIR="$INSOMNIA_HOME/Logs"
else
  APP_SUPPORT="$HOME/Library/Application Support/Insomnia"
  LOG_DIR="$HOME/Library/Logs/Insomnia"
fi
SESSION="$APP_SUPPORT/session.json"
RETIRED="$SESSION.retired"
STATE="$APP_SUPPORT/state.json"
LOCK="$APP_SUPPORT/.recovery.lock"
LOG="$LOG_DIR/insomnia.log"

log_timestamp() {
  if (( LOG_TZ_WAS_SET )); then
    TZ="$LOG_TZ" "$DATE" +%Y-%m-%d\ %H:%M:%S
  else
    /usr/bin/env -u TZ "$DATE" +%Y-%m-%d\ %H:%M:%S
  fi
}
# Human-readable local time for an epoch second, in the caller/OS time zone.
local_time_at() { # epoch
  if (( LOG_TZ_WAS_SET )); then
    TZ="$LOG_TZ" "$DATE" -r "$1" +%Y-%m-%d\ %H:%M:%S
  else
    /usr/bin/env -u TZ "$DATE" -r "$1" +%Y-%m-%d\ %H:%M:%S
  fi
}
# Short local stamp for a moved-aside file, in the caller/OS time zone.
local_stamp() {
  if (( LOG_TZ_WAS_SET )); then
    TZ="$LOG_TZ" "$DATE" +%Y%m%d-%H%M%S
  else
    /usr/bin/env -u TZ "$DATE" +%Y%m%d-%H%M%S
  fi
}

# Logs are optional. A failed append must never terminate a recovery under
# set -e. Only the logging subprocess changes directory or opens a log fd.
log() { # level message
  local message="$2" short_home='~/' stamp
  if [[ -n "${HOME:-}" ]]; then message="${message//"$HOME"\//$short_home}"; fi
  stamp="$(log_timestamp)" || return 0
  [[ ! -L "$LOG_DIR" ]] || return 0
  "$MKDIR" -p "$LOG_DIR" 2>/dev/null || return 0
  # macOS zsh exposes O_NOFOLLOW and O_NONBLOCK via sysopen. Pass data
  # separately from the fixed program, including paths containing quotes.
  /bin/zsh -dfc '
    zmodload zsh/system && zmodload zsh/stat || exit 1
    [[ ! -L $1 && -d $1 && -O $1 ]] && cd -P -- "$1" || exit 1
    [[ -O . ]] || exit 1
    zstat -H dir . || exit 1
    if (( dir[mode] & 8#77 )); then /bin/chmod go-rwx . || exit 1; fi
    file=insomnia.log
    typeset -i 10 fd
    open_log() {
      [[ ! -L $file && ( ! -e $file || ( -f $file && -O $file ) ) ]] || return 1
      sysopen -a -o nofollow,nonblock,creat -m 600 -u fd "$file" || return 1
      zstat -H held -f $fd || return 1
      (( (held[mode] & 8#170000) == 8#100000 && held[nlink] == 1 && held[uid] == EUID )) || return 1
      if (( held[mode] & 8#177 )); then /bin/chmod u-x,go-rwx "$file" || return 1; fi
    }
    open_log || exit 1
    if (( held[size] > 1048576 )); then
      # Coordinate rotation with OwnerOnly.swift without waiting for a lock.
      /usr/bin/lockf -t 0 8 8>&$fd || exit 1
      [[ ! -L $file && $file -ef /dev/fd/$fd && ! -L $file.1 ]] || exit 1
      if [[ -e $file.1 ]]; then
        [[ -f $file.1 && -O $file.1 ]] && zstat -H copy "$file.1" || exit 1
        (( copy[nlink] == 1 )) || exit 1
      fi
      /bin/mv -f "$file" "$file.1" || exit 1
      open_log || exit 1
    fi
    print -r -u $fd -- "$2"
  ' insomnia-log "$LOG_DIR" "$stamp [$1] backstop: ${message//[[:cntrl:]]/ }" 2>/dev/null || :
}

# --- Idle ---------------------------------------------------------------------
# launchd runs this every 60 s, and between sessions there is nothing to do:
# no session.json, and the clean journal the app leaves behind. That run ends
# here, before the lock after a size check. The journal must match
# token for token; anything else, and every --force run, goes the full way.
#
# No lock is needed: the app publishes each file with one rename, and this
# pair means nothing to undo on either side of a transaction. tighten is
# skipped too; install.sh's --force run and every non-idle run still do it.
# Never read or chmod an unrelated file through a hard link.
unsafe_regular() {
  [[ ! -L "$1" && -f "$1" && ( ! -O "$1" || "$(/usr/bin/stat -f %l "$1" 2>/dev/null)" != 1 ) ]]
}

if [[ -L "$APP_SUPPORT" || -L "$STATE" ]] || unsafe_regular "$STATE"; then
  log error "refusing unsafe recovery directory or journal (link or unexpected owner)"
  exit 1
fi
if (( force == 0 )) && [[ ! -L "$SESSION" && ! -e "$SESSION" && -f "$STATE" ]] &&
   idle_size="$("$STAT" -f %z "$STATE")" && (( idle_size <= MAX_STATE_BYTES )); then
  idle_ws=$'[ \t\r\n]*'
  idle_clean="^$idle_ws"
  for idle_token in '\{' \
      '"appNapOverrides"' : '\[' '\]' ',' \
      '"frozenProcesses"' : '\[' '\]' ',' \
      '"lowPowerSetByUs"' : false ',' \
      '"savedAudioOutputs"' : '\[' '\]' ',' \
      '"sleepDisabledByUs"' : false \
      '\}'; do
    idle_clean+="$idle_token$idle_ws"
  done
  idle_clean+='$'
  idle_journal=""
  # read returns non-zero at end of file; zero means it stopped at a NUL byte.
  if ! { IFS= read -r -n $((MAX_STATE_BYTES + 1)) -d '' idle_journal < "$STATE"; } 2>/dev/null && [[ "$idle_journal" =~ $idle_clean ]]; then
    exit 0
  fi
fi

# --- Lock --------------------------------------------------------------------
"$MKDIR" -p "$APP_SUPPORT"
# An upgrade over an older build: tighten what it left loose (0644 files,
# 0755 directories), since this run may write to them before the upgraded
# app has opened them. umask only covers what this run creates. go-rwx
# only takes group and other access away and never adds a permission, so a
# file its owner cannot read stays unreadable. A symlink is left alone, as
# the app leaves it, and so is an access control list: removing entries
# changes what recovery can read, such as a 0200 journal its owner reads
# through an allow entry, or a session a deny entry keeps unreadable, which
# recovery treats as ended. A chmod that fails is logged as an error and
# recovery goes on: a loose mode is no reason to leave the machine changed.
tighten() { # path...
  local p
  for p in "$@"; do
    if [[ -e "$p" && ! -L "$p" && -O "$p" ]] && ! unsafe_regular "$p"; then
      if ! "$CHMOD" go-rwx "$p" 2>/dev/null; then
        log error "could not make $p owner-only: chmod failed" || true
      fi
    fi
  done
}
tighten "$APP_SUPPORT"
if [[ -d "$LOG_DIR" && ! -L "$LOG_DIR" ]]; then
  tighten "$LOG_DIR"
  for log_file in "$LOG" "$LOG.1"; do
    if [[ -f "$log_file" && -O "$log_file" && ! -L "$log_file" && "$("$STAT" -f %l "$log_file" 2>/dev/null)" == 1 ]]; then
      tighten "$log_file"
    fi
  done
fi
if [[ -L "$LOCK" || ( -e "$LOCK" && ( ! -f "$LOCK" || ! -O "$LOCK" || "$(/usr/bin/stat -f %l "$LOCK" 2>/dev/null)" != 1 ) ) ]]; then
  echo "Unsafe recovery lock. Nothing will be recovered through this path." >&2
  exit 1
fi
tighten "$LOCK" "$STATE" "$SESSION"
inode() { "$STAT" -f %i "$1" 2>/dev/null; }
lock_shared=0
if [[ -e /dev/fd/9 && -e "$LOCK" && -n "$(inode "$LOCK")" && "$(inode /dev/fd/9)" == "$(inode "$LOCK")" ]]; then
  lock_shared=1 # fd 9 is the caller's handle on the lock file; share its lock.
else
  exec 9<>"$LOCK"
fi
# macOS exposes /dev/fd on a different device. Compare inode numbers,
# as for the inherited lock, instead of Bash's device-sensitive -ef.
if [[ -L "$LOCK" || ! -f /dev/fd/9 ]] ||
   ! named_inode="$(/usr/bin/stat -f %i "$LOCK")" ||
   ! held_inode="$(/usr/bin/stat -f %i /dev/fd/9)" ||
   [[ "$named_inode" != "$held_inode" ]]; then
  echo "Recovery lock changed while opening it." >&2
  exit 1
fi
lock_rc=0
"$LOCKF" -t "$LOCK_TIMEOUT_SECONDS" 9 2>/dev/null || lock_rc=$?
if (( lock_rc != 0 )); then
  log error "recovery lock $LOCK still held after ${LOCK_TIMEOUT_SECONDS}s (lockf exit $lock_rc); nothing changed, will retry"
  exit 75
fi
# From here on this process holds the lock until it exits (fd 9 closes).

# --- Helpers -----------------------------------------------------------------

# plutil -extract <key> raw prints the scalar; returns non-zero if missing.
extract() { # file keypath
  "$PLUTIL" -extract "$2" raw -o - "$1" 2>/dev/null
}
extract_json() { # file keypath
  "$PLUTIL" -extract "$2" json -o - "$1" 2>/dev/null
}
# Type name of a keypath (bool, integer, float, string, array, dictionary,
# "(any)" for null); empty if the key is absent.
type_of() { # file keypath
  "$PLUTIL" -type "$2" -o - "$1" 2>/dev/null || true
}
is_true() { # file key
  [[ "$(extract "$1" "$2" || true)" == "true" ]]
}
is_positive_int() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 > 0 ))
}

# Each caller has its own deadline. Bash SECONDS follows wall time.
# Strip the environment before loading system Perl modules. If this
# optional clock is unavailable, keep a finite budget of relative sleeps.
monotonic_ms() {
  /usr/bin/env -i /usr/bin/perl -T -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC \
    -e 'print int(1000 * clock_gettime(CLOCK_MONOTONIC))' 2>/dev/null
}
begin_wait() { # seconds polls-per-second
  local now
  polls_left=$(( $1 * $2 ))
  deadline=""
  if now="$(monotonic_ms)" && [[ "$now" =~ ^[0-9]+$ ]]; then
    deadline=$(( now + $1 * 1000 ))
  fi
}
within_wait() {
  local now
  (( polls_left > 0 )) || return 1
  polls_left=$(( polls_left - 1 ))
  [[ -n "$deadline" ]] || return 0
  if ! now="$(monotonic_ms)" || [[ ! "$now" =~ ^[0-9]+$ ]]; then
    deadline=""
    return 0
  fi
  (( now <= deadline ))
}

# The caller and supervisor each check once more after the last poll.
wait_for_status() { # file seconds
  local deadline polls_left
  begin_wait "$2" 10
  while [[ ! -s "$1" ]] && within_wait; do
    "$SLEEP" 0.1
  done
  [[ -s "$1" ]]
}

# Run one undo command (sudo -n pmset ..., defaults ...) inside the locked
# transaction with a time limit. supervise_command (below) starts it in the
# background, enforces the limit and writes one status line; this run waits
# for that line and never signals the command itself. Returns the command's
# exit status; 124 when it did not finish within COMMAND_TIMEOUT_SECONDS and
# ended within KILL_GRACE_SECONDS of the SIGTERM it then got; 125, with
# command_alive=1, when it was still running after that, or when no status
# came in time.
# A command still running after SIGTERM is never SIGKILLed: killing sudo
# would orphan a root pmset that could change power state later, outside any
# transaction. Its supervisor keeps waiting and so keeps the lock, and the
# pid is logged for manual intervention. The caller must then end the
# transaction (stop_transaction): no later undo command may run beside a live
# one. Published recovery steps stand. Every later app start and backstop
# run is refused as "lock held" until that command ends. A missing status
# ends the transaction the same way: nothing here can tell whether the
# command still runs, and stopping is the safe side.
# Each call gets its own status files (.backstop.<this run's pid>.<call>.pid
# and .rc), so a status can never be read as another command's. The .pid file
# is for the log only. Nothing signals the pid read from it: by the time it
# is read the supervisor may have reaped the command, and the number may
# belong to another process. A call that ended removes its files; a call that
# returned 125 leaves them to its live supervisor. The first call of a run
# that took the lock on its own handle removes what earlier runs left: their
# supervisors kept the lock while they lived, so all of them have ended. A
# run that shares its caller's lock (fd 9) skips that: an earlier run under
# the same lock may still have a supervisor waiting for its command.
# The supervisor's stdio is detached so a caller capturing this script's
# output gets EOF when the script exits, not when the command does.
bounded_calls=0
command_alive=0
bounded_output=""   # file for the next bounded command's output; empty: discarded
run_bounded() { # command args...
  local base status="" rc cpid="" supervisor answer_within
  # The supervisor inherits the label. Only defaults receives the domain.
  local log_command="$*"
  if [[ "$1" == "$DEFAULTS" ]]; then log_command="defaults $2 [private] NSAppSleepDisabled"; fi
  bounded_calls=$((bounded_calls + 1))
  base="$APP_SUPPORT/.backstop.$$.$bounded_calls"
  if (( bounded_calls == 1 && ! lock_shared )); then
    local old status_re='^\.backstop\.[0-9]+\.[0-9]+\.(pid|rc)$'
    for old in "$APP_SUPPORT"/.backstop.*.pid "$APP_SUPPORT"/.backstop.*.rc; do
      [[ "${old##*/}" =~ $status_re && ! -L "$old" && -f "$old" ]] || continue
      unsafe_regular "$old" || "$RM" -f "$old"
    done
  fi
  # O_EXCL through noclobber, owner-only permissions, and no symlink: the
  # supervisor writes its status only into files this run created.
  if [[ -L "$base.pid" || -L "$base.rc" ]]; then
    log error "the bounded call's status path for '$log_command' is a symlink; refusing to write it"
    return 1
  fi
  if ! ( set -C; umask 077; : > "$base.pid"; : > "$base.rc" ); then
    "$RM" -f "$base.pid" "$base.rc" 2>/dev/null || true
    log error "could not create owner-only status files for '$log_command'; refusing to run it"
    return 1
  fi
  supervise_command "$base" "$@" </dev/null >/dev/null 2>&1 &
  supervisor=$!
  # Each of the supervisor's two waits can end up to a second after its
  # limit, plus the poll in progress then (see wait_for_status), and the
  # supervisor takes a moment to start and to write its status. Four seconds
  # cover that at the usual 0.1 s poll. A supervisor slower than that gets
  # the 125 below, the safe side.
  answer_within=$(( COMMAND_TIMEOUT_SECONDS + KILL_GRACE_SECONDS + 4 ))
  if wait_for_status "$base.rc" "$answer_within"; then
    read -r status < "$base.rc" || true
  fi
  # A regular file only: a FIFO there could block this run under the lock.
  if [[ -f "$base.pid" ]]; then
    read -r cpid < "$base.pid" || true
    [[ "$cpid" =~ ^[0-9]+$ ]] || cpid=""
  fi
  case "$status" in
    "exit "*) rc="${status#exit }" ;;
    term)
      log error "'$log_command' did not finish within ${COMMAND_TIMEOUT_SECONDS}s; terminated with SIGTERM (pid ${cpid:-?})"
      rc=124 ;;
    alive)
      log error "'$log_command' (pid ${cpid:-?}) did not finish within ${COMMAND_TIMEOUT_SECONDS}s and did not stop on SIGTERM. It is not killed, because that could leave a root pmset running outside the transaction. It keeps the recovery lock until it ends, so Insomnia cannot start and recovery cannot run until then; stop it by hand (sudo kill ${cpid:-<pid>}, after 'ps -p ${cpid:-<pid>}' shows that pid is still this command) and the next run will retry"
      command_alive=1
      return 125 ;;
    *)
      log error "'$log_command' (pid ${cpid:-?}): its supervisor reported no result within ${answer_within}s, so the command may still be running. Nothing is signaled from here; while the supervisor waits for the command it keeps the recovery lock. The journal is kept and the next run will retry"
      command_alive=1
      return 125 ;;
  esac
  wait "$supervisor" 2>/dev/null || true
  "$RM" -f "$base.pid" "$base.rc"
  [[ "$rc" =~ ^[0-9]+$ ]] || rc=1
  return "$rc"
}

# The supervisor of one run_bounded call; it runs in the background and is
# the only process that signals the command. It keeps fd 9 (the recovery
# lock) until its command has exited and been reaped. sudo drops extra
# descriptors before running pmset, so pmset itself never holds the lock:
# the supervisor does, until sudo reports that the command finished. Both
# limits are measured here (see wait_for_job), so they hold even if this run
# is killed while it waits.
# The supervisor ignores SIGTERM and SIGHUP, so neither the end of this run,
# killed or not, nor either signal sent to its whole process group frees the
# lock while the command runs. launchd signals what is left of a job's
# process group once the job's main process has exited, unless the job sets
# AbandonProcessGroup, which this agent does not. SIGINT and SIGQUIT are
# ignored already, as in every background job of a script. SIGKILL cannot be
# ignored: a supervisor killed with it frees the lock even if its command is
# still running. The command gets back the SIGTERM and SIGHUP actions this
# script started with (the defaults, under launchd), so it still stops on
# SIGTERM.
# The command is the supervisor's only job, so it stays in the supervisor's
# job list until the supervisor has reaped it, and signal_job (see
# run_app_bounded) sends SIGTERM by jobspec: to the command or, once bash has
# reaped it, to nothing, never to a process that reused its pid. At the limit
# the command gets SIGTERM (sudo relays it to pmset and waits for it), then
# KILL_GRACE_SECONDS; it never gets SIGKILL. <base>.rc gets one line:
# "exit <status>" when the command ended within the limit, "term" when it
# ended within the grace, "alive" when it was still running then. After
# "alive" the supervisor goes on waiting and logs the command's exit.
# errexit is off here: a failed write must not end the supervisor while its
# command still runs.
supervise_command() { # base command args...
  local base="$1" cpid rc
  shift
  set +e
  trap '' TERM HUP
  ( trap - TERM HUP; exec "$@" ) </dev/null >"${bounded_output:-/dev/null}" 2>&1 &
  cpid=$!
  echo "$cpid" > "$base.pid"
  if wait_for_job "$cpid" "$COMMAND_TIMEOUT_SECONDS"; then
    wait "$cpid"
    echo "exit $?" > "$base.rc"
    return
  fi
  signal_job TERM "$cpid"
  if wait_for_job "$cpid" "$KILL_GRACE_SECONDS"; then
    wait "$cpid"
    echo term > "$base.rc"
    return
  fi
  echo alive > "$base.rc"
  wait "$cpid"
  rc=$?
  log info "'$log_command' (pid $cpid), left running after SIGTERM, has exited (wait status $rc); its supervisor now lets go of the recovery lock, and the next run will retry"
}

# Run the app binary's --resume-frozen check (see resume_via_app) with the
# same time limit, standard input from app_answer_dir/in and standard output
# to app_answer_dir/out. This shell starts the binary as its own background
# job and is the only process that signals it; no supervisor stands between
# them. Bash reaps a finished child on its own (in its SIGCHLD handler), so a
# signal sent by pid could reach whatever process gets that pid next. Each
# signal therefore names the job (%+) once signal_job has checked that %+ is
# this pid: bash's kill looks the job up with SIGCHLD blocked and signals it
# only if bash has not reaped it yet, and a child that has not been reaped
# keeps its pid, as a zombie at worst. The exit status is read with wait only
# after the job has left bash's running list. Unlike a power command this is
# our own unprivileged binary, so when SIGTERM does not end it within
# KILL_GRACE_SECONDS it gets SIGKILL: from then on it runs no more of its own
# code and so cannot send another signal.
# The binary inherits fd 9, so the recovery lock stays held for as long as it
# runs, also after this shell is gone: a run killed mid-call leaves no helper
# that could resume a process a later session froze while the lock was free.
# The binary ends itself after its lifetime argument (resume_via_app passes
# COMMAND_TIMEOUT_SECONDS + KILL_GRACE_SECONDS), so such a helper frees the
# lock on its own. Returns the binary's exit status, or 124 when it did not
# finish in time. The function's stderr is /dev/null because bash reports a
# job that a signal ended ("Terminated: 15") on its own stderr; the log says
# what happened instead.
app_answer_dir=""
job_running() { # pid
  local p
  for p in $(jobs -rp); do
    [[ "$p" == "$1" ]] && return 0
  done
  return 1
}
# True once job pid $1 has left bash's running list; waits at least $2
# seconds for that unless it happens first, on the same clock as
# wait_for_status (and within the same bounds), and checks once more after
# the limit.
wait_for_job() { # pid seconds
  local deadline polls_left
  begin_wait "$2" 10
  while job_running "$1" && within_wait; do
    "$SLEEP" 0.1
  done
  ! job_running "$1"
}
signal_job() { # signal pid
  [[ "$(jobs -p %+)" == "$2" ]] || return 1
  kill -"$1" %+
}
run_app_bounded() { # command args...
  local cpid rc=0
  "$@" <"$app_answer_dir/in" >"$app_answer_dir/out" &
  cpid=$!
  if wait_for_job "$cpid" "$COMMAND_TIMEOUT_SECONDS"; then
    wait "$cpid" || rc=$?
    return "$rc"
  fi
  signal_job TERM "$cpid" || true
  if wait_for_job "$cpid" "$KILL_GRACE_SECONDS"; then
    wait "$cpid" || rc=$?
    log error "'$1 --resume-frozen' (pid $cpid) did not answer within ${COMMAND_TIMEOUT_SECONDS}s; sent SIGTERM, and it ended (wait status $rc)"
    return 124
  fi
  signal_job KILL "$cpid" || true
  if wait_for_job "$cpid" "$KILL_GRACE_SECONDS"; then
    wait "$cpid" || rc=$?
    log error "'$1 --resume-frozen' (pid $cpid) did not answer within ${COMMAND_TIMEOUT_SECONDS}s and was still running ${KILL_GRACE_SECONDS}s after SIGTERM; sent SIGKILL, and it ended (wait status $rc)"
  else
    log error "'$1 --resume-frozen' (pid $cpid) did not answer within ${COMMAND_TIMEOUT_SECONDS}s and has not exited ${KILL_GRACE_SECONDS}s after SIGKILL; it runs no further code, and it keeps the recovery lock until the kernel ends it"
  fi
  return 124
} 2>/dev/null

# End this run right after a timed-out undo command that is still alive:
# nothing else is undone, earlier checkpoints remain on disk, and
# the lock stays with the live command's supervisor.
stop_transaction() { # what
  log error "recovery stopped after '$1' (still running); no further undo this run, keeping the last published journal and session until it ends"
  exit 1
}

# Prints one line per way the app's records about a kept display entry would
# not decode, or nothing. Read from the text of state.json $1 itself, not
# through plutil, which turns a number too small for a Double, such as
# 1e-400, into 0.0, reads 1., .5, +1 and other JSON5 forms the app refuses,
# and keeps the last of two copies of a key where the app's JSONDecoder keeps
# the first. The text is read the way the app reads it. Only keys of the
# top-level object count, with their \u escapes decoded, so
# "keptDisplayReadL\u0069t" is that key. Every value is stepped over whole: a
# string to its closing quote, an object or array to its closing bracket. So
# a saved audio name or UID, or a nested object, that holds such a key, a \u
# escape or a bad number holds no record. Each of the two numbers must be
# null or a JSON number a Swift Float holds: not above about 3.4028236e38, and
# either 0 in every digit or not so small that it rounds to 0 (below about
# 7.0065e-46). The range is read from the decimal exponent and the first 9
# significant digits, a little stricter than the app (from 3.40282356e38 and
# up to 7.01e-46), where no brightness lies. A string, object or array there
# is left to the type check. Also refused: one of the three keys found more
# than once at the top level, since plutil checks and republishes the last
# copy; a key with an escape JSON does not have, such as \x41, which plutil
# reads as A; and a top level this reader cannot follow, such as a key
# without quotes, a comment, a byte order mark other than UTF-8's, or a NUL
# byte. UTF-16 and UTF-32 encodings of these keys have NUL bytes, and the
# shell drops them from the text, which would turn such a file into other
# characters. Text outside ASCII cannot spell the keys, even under the
# decoder's Unicode equivalence. Also check for duplicate top-level
# recovery keys before trusting plutil's view of a session or journal.
# Only fixed schema keys can appear in diagnostics.
record_text_problems() { # file
  local LC_ALL=C
  local text rest raw key c token depth str plain scalar number esc hex lost
  local n_low=0 n_lit=0 n_boot=0 digits sig exp e10 lead
  local kind="${2:-state}" keys seen=" " scan=0
  if [[ "$kind" == session ]]; then
    keys="id startedAt endsAt extensions sleepClaim"
  else
    keys="sleepDisabledByUs sleepRestorePendingVerification lowPowerSetByUs lidSessionID lidClosedByDisplayLoss frozenProcesses frozenPids appNapOverrides savedAudioOutputs savedMuted savedOutputVolume savedDisplayBrightness savedKeyboardBrightness displayRestoreRefused keyboardRestoreRefused displayRestoredUnderLowPower"
  fi
  str='^"([^"\\]|\\.)*"'
  plain='^[^]["{}]+'
  scalar='^[^],}[:space:]]+'
  number='^-?(0|[1-9][0-9]*)(\.([0-9]+))?([eE]([-+]?)([0-9]+))?$'
  esc='^u00(4[1-9A-Fa-f]|5[0-9Aa]|6[1-9A-Fa-f]|7[0-9Aa])'
  hex='^u[0-9A-Fa-f]{4}'
  lost="the top level of state.json cannot be followed here, so its records about a kept display entry cannot be checked"
  if [[ "$kind" == session ]]; then lost="session.json has unreadable top-level fields"; fi
  # Read to EOF once. A NUL ends read successfully and must be rejected
  # before the shortcut, even for files with no display records.
  if IFS= read -r -d '' text < "$1" || [[ -z "${text:-}" ]]; then
    echo "$lost"
    return 0
  fi
  # Skip the structural walk for unambiguous, unescaped keys, including
  # large arrays. A possible match inside a string or array is checked below.
  if [[ "$text" != *keptDisplay* && "$text" != *\\* ]]; then
    for key in $keys; do
      if [[ "$text" == *\""$key"\"*\""$key"\"* ]]; then scan=1; break; fi
    done
    (( scan )) || return 0
  fi
  rest="${text#$'\xef\xbb\xbf'}"
  rest="${rest#"${rest%%[![:space:]]*}"}"
  [[ "${rest:0:1}" == "{" ]] || { echo "$lost"; return 0; }
  rest="${rest:1}"
  while :; do
    rest="${rest#"${rest%%[![:space:]]*}"}"
    # An empty object, or a comma before the end, which the app accepts.
    [[ "${rest:0:1}" == "}" ]] && break
    [[ "$rest" =~ $str ]] || { echo "$lost"; return 0; }
    raw="${BASH_REMATCH[0]}"
    rest="${rest:${#raw}}"
    raw="${raw:1:${#raw}-2}"
    # The key as the app reads it. Of the escapes JSON has, only a \u of a
    # letter can be part of a recovery key; the others stand for no
    # letter.
    key=""
    while [[ "$raw" == *\\* ]]; do
      key+="${raw%%\\*}"
      raw="${raw#*\\}"
      if [[ "$raw" =~ $esc ]]; then
        printf -v c '%b' "\\x${BASH_REMATCH[1]}"
        key+="$c"
        raw="${raw:5}"
      elif [[ "$raw" =~ $hex ]]; then
        key+="?"
        raw="${raw:5}"
      else
        case "${raw:0:1}" in
          '"'|\\|/|b|f|n|r|t) key+="?"; raw="${raw:1}" ;;
          *) echo "a key in state.json has an escape JSON does not have, so its records about a kept display entry cannot be checked"; return 0 ;;
        esac
      fi
    done
    key+="$raw"
    rest="${rest#"${rest%%[![:space:]]*}"}"
    [[ "${rest:0:1}" == : ]] || { echo "$lost"; return 0; }
    rest="${rest:1}"
    rest="${rest#"${rest%%[![:space:]]*}"}"
    token=""
    case "${rest:0:1}" in
      '"')
        [[ "$rest" =~ $str ]] || { echo "$lost"; return 0; }
        rest="${rest:${#BASH_REMATCH[0]}}"
        ;;
      '{'|'[')
        depth=0
        while :; do
          case "${rest:0:1}" in
            '{'|'[') depth=$((depth + 1)); rest="${rest:1}" ;;
            '}'|']') depth=$((depth - 1)); rest="${rest:1}"; (( depth > 0 )) || break ;;
            '"')
              [[ "$rest" =~ $str ]] || { echo "$lost"; return 0; }
              rest="${rest:${#BASH_REMATCH[0]}}"
              ;;
            '') echo "$lost"; return 0 ;;
            *)
              [[ "$rest" =~ $plain ]] || { echo "$lost"; return 0; }
              rest="${rest:${#BASH_REMATCH[0]}}"
              ;;
          esac
        done
        ;;
      *)
        [[ "$rest" =~ $scalar ]] || { echo "$lost"; return 0; }
        token="${BASH_REMATCH[0]}"
        rest="${rest:${#token}}"
        ;;
    esac
    if [[ "$key" == *" "* ]]; then key=""; fi
    case " $keys " in
      *" $key "*)
        if [[ "$seen" == *" $key "* ]]; then
          echo "duplicate recovery field in $kind.json"
          return 0
        fi
        seen+="$key "
        ;;
    esac
    if [[ "$kind" == session ]]; then key=""; fi
    case "$key" in
      keptDisplayUnderLowPower) n_low=$((n_low + 1)) ;;
      keptDisplayReadLit) n_lit=$((n_lit + 1)) ;;
      # The boot is a string, whose type plutil checks.
      keptDisplayUnderLowPowerBoot) n_boot=$((n_boot + 1)); token="" ;;
      *) token="" ;;
    esac
    if [[ -n "$token" && "$token" != null ]]; then
      if [[ "$token" =~ $number ]]; then
        digits="${BASH_REMATCH[1]}${BASH_REMATCH[3]}"
        sig="${digits#"${digits%%[1-9]*}"}"
        if [[ -n "$sig" ]]; then
          exp="${BASH_REMATCH[6]#"${BASH_REMATCH[6]%%[1-9]*}"}"
          if (( ${#exp} > 18 )); then
            e10=1000000000000000000
          else
            e10=$((10#0$exp))
          fi
          [[ "${BASH_REMATCH[5]}" == - ]] && e10=$((-e10))
          e10=$((e10 + ${#BASH_REMATCH[1]} - 1 - (${#digits} - ${#sig})))
          lead="${sig}00000000"
          lead=$((10#${lead:0:9}))
          if (( e10 < -46 || (e10 == -46 && lead < 701000000) )); then
            echo "$key is too small a number for the app to read"
          elif (( e10 > 38 || (e10 == 38 && lead > 340282355) )); then
            echo "$key is too large a number for the app to read"
          fi
        fi
      else
        echo "$key is not a valid JSON number"
      fi
    fi
    rest="${rest#"${rest%%[![:space:]]*}"}"
    case "${rest:0:1}" in
      ,) rest="${rest:1}" ;;
      '}') break ;;
      *) echo "$lost"; return 0 ;;
    esac
  done
  (( n_low > 1 )) && echo "keptDisplayUnderLowPower is in the top level of state.json $n_low times; JSONDecoder reads the first and plutil the last"
  (( n_lit > 1 )) && echo "keptDisplayReadLit is in the top level of state.json $n_lit times; JSONDecoder reads the first and plutil the last"
  (( n_boot > 1 )) && echo "keptDisplayUnderLowPowerBoot is in the top level of state.json $n_boot times; JSONDecoder reads the first and plutil the last"
  return 0
}

# plutil collapses duplicate object keys and a failed extraction does not
# establish end-of-array. Index the original, size-bounded JSON once, after
# syntax validation. Return only counts and the names of present power flags.
journal_array_index() { # file
  LC_ALL=C /usr/bin/awk '
    BEGIN {
      fields["frozenProcesses"]=" pid startedAt startedAtMicros bootSession "
      fields["appNapOverrides"]=" bundleId previous "
      fields["savedAudioOutputs"]=" deviceUID name volume noVolume muted saveID "
      fields["frozenPids"]=" "
      digits="0123456789abcdef"
    }
    {
      for (i=1; i<=length($0); i++) {
        c=substr($0,i,1)
        if (quoted) {
          if (c=="\\") {
            c=substr($0,++i,1)
            if (c=="u") {
              hex=tolower(substr($0,i+1,4)); i+=4
              n=(index(digits,substr(hex,3,1))-1)*16+index(digits,substr(hex,4,1))-1
              c=(substr(hex,1,2)=="00" && n>=65 && n<=122) ? sprintf("%c",n) : "?"
            } else c="?"
          } else if (c=="\"") { quoted=0; continue }
          if (length(word)<40) word=word c
          continue
        }
        if (c ~ /[[:space:]]/) continue
        if (depth==2 && list!="" && first && c!="]") {
          count[list]++; first=0
        }
        if (c=="\"") { quoted=1; word=""; continue }
        if (c==":") {
          if (depth==1) {
            root=word
            if (root=="sleepDisabledByUs" || root=="lowPowerSetByUs" || root=="sleepRestorePendingVerification")
              present[root]=1
          }
          if (depth==3 && list!="" && word ~ /^[a-zA-Z]+$/ && index(fields[list]," " word " ")) {
            if (seen[word]==entry) bad=1
            seen[word]=entry
          }
        } else if (c=="[" || c=="{") {
          if (++depth==2) { list=(c=="[" && (root in fields)) ? root : ""; first=1 }
          if (depth==3) entry++
        } else if (c=="]" || c=="}") {
          if (depth==2) list=""
          depth--
        } else if (depth==2 && c==",") first=1
      }
    }
    END {
      if (bad || quoted || depth!=0 || !NR) exit 1
      for (key in present) flags=flags " " key
      print count["frozenProcesses"]+0, count["frozenPids"]+0, count["savedAudioOutputs"]+0, count["appNapOverrides"]+0, flags
    }
  ' "$1"
}

# Check the independent counts against plutil before any system change.
# Missing or null arrays are optional. An occupied array cannot disappear.
read_journal_arrays() { # file
  local index key t count raw
  index="$(journal_array_index "$1")" || return 1
  read -r frozen_count legacy_count output_count app_nap_count power_keys <<< "$index" || return 1
  over_limit=""
  for key in frozenProcesses frozenPids savedAudioOutputs appNapOverrides; do
    case "$key" in
      frozenProcesses) count=$frozen_count ;;
      frozenPids) count=$legacy_count ;;
      savedAudioOutputs) count=$output_count ;;
      appNapOverrides) count=$app_nap_count ;;
    esac
    t="$(type_of "$1" "$key")"
    if [[ "$t" == array ]]; then
      raw="$(extract "$1" "$key")" || return 1
      [[ "$raw" == "$count" ]] || return 1
    elif (( count != 0 )); then
      return 1
    fi
    if (( count > MAX_JOURNAL_ENTRIES )); then
      over_limit="$key has more than $MAX_JOURNAL_ENTRIES entries"
    fi
  done
  return 0
}

# The index distinguishes absence from a failed plutil lookup. Read each
# present flag once, before any undo, and use this snapshot throughout.
read_power_flags() { # file
  local key t value
  sleep_held=false; low_power=false; verify_only=0
  for key in $power_keys; do
    t="$("$PLUTIL" -type "$key" -o - "$1" 2>/dev/null)" || return 1
    [[ "$t" == "(any)" ]] && continue  # JSON null, as in decodeIfPresent
    [[ "$t" == bool ]] || return 1
    value="$(extract "$1" "$key")" || return 1
    [[ "$value" == true || "$value" == false ]] || return 1
    case "$key" in
      sleepDisabledByUs) sleep_held=$value ;;
      lowPowerSetByUs) low_power=$value ;;
      sleepRestorePendingVerification) if [[ "$value" == true ]]; then verify_only=1; fi ;;
    esac
  done
  return 0
}

# plutil also reads XML and binary property lists, which the app's
# JSONDecoder refuses. Check the file's own bytes as well as plutil's JSON
# view, the same way session_shape_problems checks session.json, so an
# undone journal is one the app can read back.
is_json_object_file() { # file
  [[ "$(LC_ALL=C "$TR" -d ' \t\r\n' < "$1" 2>/dev/null | "$HEAD" -c 1)" == "{" ]] || return 1
  [[ "$("$PLUTIL" -convert json -o - "$1" 2>/dev/null | "$HEAD" -c 1)" == "{" ]]
}

# Prints one line per way the journal does not have the shape the app writes
# (RuntimeState.swift). Present keys must have the right type; a JSON null is
# the same as an absent optional (Swift decodeIfPresent). The caller checks
# array limits first. Overlong arrays bypass all per-entry operations.
journal_shape_problems() { # file
  local f="$1" key t i n
  if ! is_json_object_file "$f"; then
    echo "state.json is not a JSON object"
    return 0
  fi
  t="$(type_of "$f" lidSessionID)"
  [[ -z "$t" || "$t" == string || "$t" == "(any)" ]] || echo "lidSessionID is a $t, not a string"
  for key in lidClosedByDisplayLoss savedMuted displayRestoreRefused keyboardRestoreRefused; do
    t="$(type_of "$f" "$key")"
    [[ -z "$t" || "$t" == bool || "$t" == "(any)" ]] || echo "$key is a $t, not a bool"
  done
  for key in savedOutputVolume savedDisplayBrightness savedKeyboardBrightness displayRestoredUnderLowPower; do
    t="$(type_of "$f" "$key")"
    [[ -z "$t" || "$t" == float || "$t" == integer || "$t" == "(any)" ]] || echo "$key is a $t, not a number"
  done
  # The app's records about a kept display entry: kept for the app, never
  # read for an undo here. Each must still decode, or the app cannot read
  # the journal at all.
  for key in keptDisplayUnderLowPower keptDisplayReadLit; do
    t="$(type_of "$f" "$key")"
    [[ -z "$t" || "$t" == float || "$t" == integer || "$t" == "(any)" ]] || echo "$key is a $t, not a number"
  done
  t="$(type_of "$f" keptDisplayUnderLowPowerBoot)"
  [[ -z "$t" || "$t" == string || "$t" == "(any)" ]] || echo "keptDisplayUnderLowPowerBoot is a $t, not a string"
  record_text_problems "$f"
  # Only the top-level power claim is used for an over-capacity journal.
  [[ -z "$over_limit" ]] || return 0
  t="$(type_of "$f" frozenProcesses)"
  if (( frozen_count > 0 )) || [[ -n "$t" && "$t" != "(any)" ]]; then
    if [[ "$t" != array ]]; then
      echo "frozenProcesses is a $t, not an array"
    else
      i=0
      while (( i < frozen_count )); do
        if ! extract_json "$f" "frozenProcesses.$i" >/dev/null; then
          echo "frozenProcesses[$i] could not be read"
          return 0
        fi
        if [[ "$(type_of "$f" "frozenProcesses.$i")" != dictionary ]]; then
          echo "frozenProcesses[$i] is not an object"
        else
          [[ "$(type_of "$f" "frozenProcesses.$i.pid")" == integer ]] || echo "frozenProcesses[$i].pid is not an integer"
          for n in startedAt startedAtMicros; do
            t="$(type_of "$f" "frozenProcesses.$i.$n")"
            [[ -z "$t" || "$t" == integer || "$t" == "(any)" ]] || echo "frozenProcesses[$i].$n is a $t, not an integer"
          done
          t="$(type_of "$f" "frozenProcesses.$i.bootSession")"
          [[ -z "$t" || "$t" == string || "$t" == "(any)" ]] || echo "frozenProcesses[$i].bootSession is a $t, not a string"
        fi
        i=$((i + 1))
        (( i <= MAX_JOURNAL_ENTRIES )) || break
      done
    fi
  fi
  t="$(type_of "$f" frozenPids)"
  if (( legacy_count > 0 )) || [[ -n "$t" && "$t" != "(any)" ]]; then
    if [[ "$t" != array ]]; then
      echo "frozenPids is a $t, not an array"
    else
      i=0
      while (( i < legacy_count )); do
        if ! extract "$f" "frozenPids.$i" >/dev/null; then
          echo "frozenPids[$i] could not be read"
          return 0
        fi
        [[ "$(type_of "$f" "frozenPids.$i")" == integer ]] || echo "frozenPids[$i] is not an integer"
        i=$((i + 1))
        (( i <= MAX_JOURNAL_ENTRIES )) || break
      done
    fi
  fi
  t="$(type_of "$f" savedAudioOutputs)"
  if (( output_count > 0 )) || [[ -n "$t" && "$t" != "(any)" ]]; then
    if [[ "$t" != array ]]; then
      echo "savedAudioOutputs is a $t, not an array"
    else
      i=0
      while (( i < output_count )); do
        if ! extract_json "$f" "savedAudioOutputs.$i" >/dev/null; then
          echo "savedAudioOutputs[$i] could not be read"
          return 0
        fi
        if [[ "$(type_of "$f" "savedAudioOutputs.$i")" != dictionary ]]; then
          echo "savedAudioOutputs[$i] is not an object"
        else
          [[ "$(type_of "$f" "savedAudioOutputs.$i.deviceUID")" == string ]] || echo "savedAudioOutputs[$i].deviceUID is not a string"
          t="$(type_of "$f" "savedAudioOutputs.$i.volume")"
          [[ "$t" == float || "$t" == integer ]] || echo "savedAudioOutputs[$i].volume is not a number"
          t="$(type_of "$f" "savedAudioOutputs.$i.noVolume")"
          [[ -z "$t" || "$t" == bool || "$t" == "(any)" ]] || echo "savedAudioOutputs[$i].noVolume is a $t, not a bool"
          [[ "$(type_of "$f" "savedAudioOutputs.$i.muted")" == bool ]] || echo "savedAudioOutputs[$i].muted is not a bool"
          t="$(type_of "$f" "savedAudioOutputs.$i.name")"
          [[ -z "$t" || "$t" == string || "$t" == "(any)" ]] || echo "savedAudioOutputs[$i].name is a $t, not a string"
          t="$(type_of "$f" "savedAudioOutputs.$i.saveID")"
          [[ -z "$t" || "$t" == string || "$t" == "(any)" ]] || echo "savedAudioOutputs[$i].saveID is a $t, not a string"
        fi
        i=$((i + 1))
        (( i <= MAX_JOURNAL_ENTRIES )) || break
      done
    fi
  fi
  t="$(type_of "$f" appNapOverrides)"
  if (( app_nap_count > 0 )) || [[ -n "$t" && "$t" != "(any)" ]]; then
    if [[ "$t" != array ]]; then
      echo "appNapOverrides is a $t, not an array"
    else
      i=0
      while (( i < app_nap_count )); do
        if ! extract_json "$f" "appNapOverrides.$i" >/dev/null; then
          echo "appNapOverrides[$i] could not be read"
          return 0
        fi
        if [[ "$(type_of "$f" "appNapOverrides.$i")" != dictionary ]]; then
          echo "appNapOverrides[$i] is not an object"
        else
          [[ "$(type_of "$f" "appNapOverrides.$i.bundleId")" == string ]] || echo "appNapOverrides[$i].bundleId is not a string"
          t="$(type_of "$f" "appNapOverrides.$i.previous")"
          [[ -z "$t" || "$t" == bool || "$t" == "(any)" ]] || echo "appNapOverrides[$i].previous is a $t, not a bool"
        fi
        i=$((i + 1))
        (( i <= MAX_JOURNAL_ENTRIES )) || break
      done
    fi
  fi
}

# Seconds since the epoch for a date in the one form session.json may hold,
# or nothing. Store.parseDate in the app reads exactly this form:
# 2027-01-15T08:00:00Z, which is what Store.swift writes, or the same with
# an offset such as +02:00 or -05:30 in place of Z. Whole seconds, a date
# and time that exist, years 1970 to 9999, offsets up to 23:59. `date -j -f`
# rolls an impossible day or second over, so the result is formatted back
# and must match.
epoch_of() { # string
  local form='^([0-9]{4})-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|([+-])([0-9]{2}):([0-9]{2}))$'
  local clock offset=0 e
  [[ "$1" =~ $form ]] || return 0
  (( 10#${BASH_REMATCH[1]} >= 1970 )) || return 0
  if [[ "${BASH_REMATCH[2]}" != Z ]]; then
    (( 10#${BASH_REMATCH[4]} <= 23 && 10#${BASH_REMATCH[5]} <= 59 )) || return 0
    offset=$(( 10#${BASH_REMATCH[4]} * 3600 + 10#${BASH_REMATCH[5]} * 60 ))
    if [[ "${BASH_REMATCH[3]}" == - ]]; then offset=$(( -offset )); fi
  fi
  clock="${1:0:19}"
  e="$("$DATE" -j -u -f '%Y-%m-%dT%H:%M:%S' "$clock" +%s 2>/dev/null)" || return 0
  if [[ "$("$DATE" -u -r "$e" +%Y-%m-%dT%H:%M:%S 2>/dev/null)" == "$clock" ]]; then
    echo $(( e - offset ))
  fi
  return 0
}

# epoch_of the string at a keypath, read exactly as the app's decoder sees
# it. Command substitution strips every trailing newline, stored ones too,
# so a sentinel follows plutil's output and only plutil's own newline is
# cut: "...Z\n" in the file is refused here as it is in the app.
epoch_at() { # file keypath
  local v
  v="$(extract "$1" "$2"; echo .)"
  v="${v%.}"
  epoch_of "${v%$'\n'}"
}

# Prints one line per way session.json does not have the shape the app's
# Session decoder needs (Session.swift): a JSON object whose startedAt and
# endsAt are dates as Store.swift writes them and whose extensions is an
# array of at most MAX_SESSION_ENTRIES numbers. All three are required; extra
# keys are ignored, as in Swift. The app refuses a file with any of these
# problems, so the shell does not act on its endsAt either. The extensions
# loop stops at the limit so a long array cannot fork plutil without bound.
session_shape_problems() { # file
  local f="$1" key t i
  # plutil also reads XML and binary property lists, which the app's
  # JSONDecoder refuses, so the file itself must start with "{" too.
  if [[ "$(LC_ALL=C "$TR" -d ' \t\r\n' < "$f" 2>/dev/null | "$HEAD" -c 1)" != "{" ]] \
     || [[ "$("$PLUTIL" -convert json -o - "$f" 2>/dev/null | "$HEAD" -c 1)" != "{" ]]; then
    echo "session.json is not a JSON object"
    return 0
  fi
  record_text_problems "$f" session
  t="$(type_of "$f" id)"
  if [[ -n "$t" ]]; then
    local uuid='^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'
    local raw
    raw="$(extract "$f" id; printf .)"
    raw="${raw%.}"
    if [[ "$t" != string || ! "${raw%$'\n'}" =~ $uuid ]]; then echo "invalid session id"; fi
  fi
  if [[ -n "$(type_of "$f" sleepClaim)" ]] &&
     [[ -z "$t" || "$(type_of "$f" sleepClaim)" != bool || "$(extract "$f" sleepClaim || true)" != true ]]; then
    echo "invalid sleep claim"
  fi
  for key in startedAt endsAt; do
    t="$(type_of "$f" "$key")"
    if [[ -z "$t" ]]; then
      echo "$key is missing"
    elif [[ "$t" != string ]]; then
      echo "$key is a JSON $t, not a date string"
    elif [[ -z "$(epoch_at "$f" "$key")" ]]; then
      echo "$key is not a date in the form 2027-01-15T08:00:00Z or 2027-01-15T10:00:00+02:00"
    fi
  done
  t="$(type_of "$f" extensions)"
  if [[ -z "$t" ]]; then
    echo "extensions is missing"
  elif [[ "$t" != array ]]; then
    echo "extensions is a JSON $t, not an array"
  else
    i=0
    local length
    if ! length="$(extract "$f" extensions)" || [[ ! "$length" =~ ^[0-9]+$ ]]; then
      echo "extensions array length could not be read"
      return 0
    fi
    while (( i < length )); do
      t="$(type_of "$f" "extensions.$i")"
      [[ "$t" == integer || "$t" == float ]] || echo "extensions[$i] is a JSON $t, not a number"
      i=$((i + 1))
      if (( i > MAX_SESSION_ENTRIES )); then
        echo "extensions has more than $MAX_SESSION_ENTRIES entries"
        break
      fi
    done
  fi
}

# --- Read the session --------------------------------------------------------
# session_state: none | valid | expired | malformed | unreadable
session_state=none
committed_sleep=0
unreadable_why=""
session_problems=""
retire_before_undo=0
if [[ -L "$SESSION" ]] || unsafe_regular "$SESSION"; then
  session_state=linked
elif [[ -e "$SESSION" ]]; then
  # Only a regular file is opened: open(2) on a FIFO with no writer, or on
  # some devices, blocks, and this run holds the recovery lock.
  if [[ -e "$RETIRED" || -L "$RETIRED" ]]; then
    session_problems="session already retired"
    session_state=malformed
    retire_before_undo=1
  elif [[ ! -f "$SESSION" ]]; then
    session_state=unreadable
    unreadable_why="it is not a regular file, so it is not opened"
  elif ! bytes="$("$STAT" -f %z "$SESSION")"; then
    session_state=unreadable
    unreadable_why="size unavailable"
  elif (( bytes > MAX_SESSION_BYTES )); then
    session_state=malformed
    session_problems="session.json exceeds $MAX_SESSION_BYTES bytes"
  elif ! "$CAT" "$SESSION" >/dev/null 2>&1; then
    session_state=unreadable
    unreadable_why="permissions or I/O"
  else
    session_problems="$(session_shape_problems "$SESSION")"
    if [[ -n "$session_problems" ]]; then
      session_state=malformed
    else
      # Keep in sync with Store.loadSession(validatingAt:).
      start_epoch="$(epoch_at "$SESSION" startedAt)" || start_epoch=""
      end_epoch="$(epoch_at "$SESSION" endsAt)" || end_epoch=""
      if [[ -n "$start_epoch" && -n "$end_epoch" ]] &&
         (( end_epoch > start_epoch && end_epoch - start_epoch <= 365 * 86400 )) &&
         is_true "$SESSION" sleepClaim; then
        committed_sleep=1
      fi
      now_epoch="$("$DATE" -u +%s)"
      if [[ -z "$start_epoch" || -z "$end_epoch" ]] ||
         (( end_epoch <= start_epoch || end_epoch - start_epoch > 365 * 86400 || start_epoch > now_epoch + 300 )); then
        retire_before_undo=1
        session_problems="invalid session time range"
        session_state=malformed
      elif (( end_epoch > now_epoch )); then
        session_state=valid
      else
        session_state=expired
      fi
    fi
  fi
fi

if [[ "$session_state" == valid ]] && (( force == 0 )); then
  exit 0
fi

# A private file for this run: mktemp picks an unpredictable name and opens
# it O_EXCL 0600. Refuse a symlink before anything writes through it.
private_tmp() { # template
  local path
  path="$("$MKTEMP" "$1")" || return 1
  if [[ ! -f "$path" || -L "$path" ]]; then
    "$RM" -f "$path" 2>/dev/null || true
    return 1
  fi
  printf '%s\n' "$path"
}

# The live file is the last step of a successful start. Preserve this
# independent claim before removing the only remaining evidence. A crash
# after this point follows the normal journal-only recovery path.
if (( committed_sleep )) && [[ ! -e "$STATE" && ! -L "$STATE" ]]; then
  claim_tmp="$(private_tmp "$APP_SUPPORT/.state.json.backstop-claim.XXXXXX")" || exit 1
  if ! printf '%s\n' '{"sleepDisabledByUs":true}' > "$claim_tmp" ||
     ! "$MV" -n "$claim_tmp" "$STATE" || [[ -e "$claim_tmp" ]]; then
    "$RM" -f "$claim_tmp"
    log error "could not rebuild missing sleep journal, keeping the session for retry"
    exit 1
  fi
  log warn "rebuilt missing sleep journal from committed session, other entries unavailable"
fi

# --- Read the journal --------------------------------------------------------
# journal_state: missing | malformed | clean | dirty
over_limit=""
sleep_held=false; low_power=false; verify_only=0
frozen_count=0; legacy_count=0; app_nap_count=0; output_count=0
if [[ -L "$STATE" ]] || unsafe_regular "$STATE"; then
  journal_state=malformed
  shape_problems="journal has a link or unexpected owner"
elif [[ ! -e "$STATE" ]]; then
  journal_state=missing
elif [[ ! -f "$STATE" ]]; then
  # Never opened, for the same reason as session.json above.
  journal_state=malformed
  shape_problems="not a regular file"
elif ! bytes="$("$STAT" -f %z "$STATE")" || (( bytes > MAX_STATE_BYTES )); then
  journal_state=malformed
  shape_problems="journal exceeds $MAX_STATE_BYTES bytes"
elif ! "$PLUTIL" -convert json -o /dev/null "$STATE" >/dev/null 2>&1; then
  journal_state=malformed
  shape_problems="not valid JSON"
else
  if ! is_json_object_file "$STATE"; then
    shape_problems="state.json is not a JSON object"
  elif ! read_journal_arrays "$STATE"; then
    shape_problems="duplicate recovery field or unreadable journal array"
  elif ! read_power_flags "$STATE"; then
    shape_problems="could not read recovery power flags"
  else
    shape_problems="$(journal_shape_problems "$STATE")"
  fi
  if [[ -n "$shape_problems" ]]; then journal_state=malformed; else journal_state=clean; fi
fi

# Keep both files untouched when the journal fails validation. The end
# decision is independent: an expired, forced or time-invalid session
# must stay retired if the clock changes before the journal is repaired.
mark_retired() {
  if [[ ! -e "$RETIRED" && ! -L "$RETIRED" ]] && ! "$MKDIR" "$RETIRED" 2>/dev/null; then
    log error "could not record session retirement; move session.json aside before correcting the clock"
  fi
}

if [[ "$journal_state" == malformed ]]; then
  if [[ -f "$SESSION" && ! -L "$SESSION" && "$session_state" != linked ]]; then
    mark_retired
  fi
  while IFS= read -r line; do
    [[ -n "$line" ]] && log error "$STATE: $line"
  done <<< "$shape_problems"
  log error "$STATE is unreadable or malformed; nothing undone, evidence kept. Open Insomnia or repair the file, then rerun"
  exit 1
fi

has_audio=0
has_display=0; has_keyboard=0; refused_display=0; refused_keyboard=0
if [[ -n "$over_limit" ]]; then
  # Only the sleep claim and verification marker may change. Leave
  # all other keys for the app, and report incomplete recovery even on success.
  journal_state=dirty
  frozen_count=0; legacy_count=0; app_nap_count=0; output_count=0
  low_power=false
elif [[ "$journal_state" == clean ]]; then
  extract "$STATE" savedOutputVolume >/dev/null && has_audio=1
  extract "$STATE" savedMuted >/dev/null && has_audio=1
  if extract "$STATE" savedDisplayBrightness >/dev/null; then
    if is_true "$STATE" displayRestoreRefused; then refused_display=1; else has_display=1; fi
  fi
  if extract "$STATE" savedKeyboardBrightness >/dev/null; then
    if is_true "$STATE" keyboardRestoreRefused; then refused_keyboard=1; else has_keyboard=1; fi
  fi
  if [[ "$sleep_held" == true || "$low_power" == true ]] \
     || (( has_audio == 1 || has_display == 1 || has_keyboard == 1 || frozen_count > 0 || legacy_count > 0 || app_nap_count > 0 )); then
    journal_state=dirty
  fi
fi

# Brightness the app kept after its private-call guard refused the
# restore: it stays in the journal for a build that can make the call, and
# is not dirty, since neither this script nor that app build can restore it.
refused_note=""
if (( refused_display == 1 || refused_keyboard == 1 )); then
  refused=()
  (( refused_display == 1 )) && refused+=("saved display brightness")
  (( refused_keyboard == 1 )) && refused+=("saved keyboard backlight")
  refused_note="$(IFS=,; echo "${refused[*]}") kept: the app's private-call guard refused that restore on this macOS, so nothing here or in that app build can restore it; set the level with the brightness keys"
fi

# Keep rejected bytes for inspection. For an ordinary expiry or forced
# end, discard the archived copy only on success. mv -n may exit zero
# without moving, so verify both paths before proceeding.
quarantine_session() {
  local base dest n line what
  while IFS= read -r line; do
    [[ -n "$line" ]] && log warn "$SESSION: $line"
  done <<< "$session_problems"
  what="session.json unreadable"
  [[ "$session_state" == unreadable ]] && what="session.json cannot be read ($unreadable_why)"
  base="$SESSION.unreadable-$(local_stamp)"
  if [[ "$session_state" == expired || "$session_state" == valid ]]; then
    base="$SESSION.ended-$(local_stamp)"
    what="session ended"
  fi
  dest="$base"; n=0
  while [[ -e "$dest" || -L "$dest" ]]; do n=$((n + 1)); dest="$base-$n"; done
  if "$MV" -n "$SESSION" "$dest" 2>/dev/null && [[ ! -e "$SESSION" && ! -L "$SESSION" ]] && [[ -e "$dest" || -L "$dest" ]]; then
    if [[ -d "$RETIRED" && ! -L "$RETIRED" && -O "$RETIRED" ]]; then
      /bin/rmdir "$RETIRED" 2>/dev/null || log warn "could not clear the retirement marker"
    fi
    if [[ "$session_state" == expired || "$session_state" == valid ]]; then
      ended_evidence="$dest"
    else
      log warn "$what; moved to $dest and treated as no session"
    fi
    return 0
  fi
  if (( retire_before_undo )); then
    # An immutable file may still have a writable parent. Reserve an empty
    # directory without following or replacing any existing entry.
    mark_retired
  fi
  if [[ "$session_state" == unreadable ]]; then
    log error "$what and could not be moved to $dest; kept in place, and the next run tries again. Remove it or move it out of $APP_SUPPORT: if it became readable there, the app could resume it: $SESSION"
  else
    log error "$what and could not be moved to $dest; kept in place"
  fi
  return 1
}

local_ends_at="unknown"
if [[ "$session_state" == valid || "$session_state" == expired ]]; then
  if ends_epoch="$(epoch_at "$SESSION" endsAt)" && [[ -n "$ends_epoch" ]]; then
    local_ends_at="$(local_time_at "$ends_epoch")"
  fi
fi
case "$session_state" in
  linked)     session_note="session.json has a link or unexpected owner, ignored and left in place" ;;
  none)       session_note="no session" ;;
  valid)      session_note="forced end of session (endsAt=$local_ends_at)" ;;
  expired)    session_note="session expired (endsAt=$local_ends_at)" ;;
  malformed)  session_note="session.json unreadable" ;;
  unreadable) session_note="session.json cannot be read ($unreadable_why), so its end time is unknown; treated as expired" ;;
esac

outputs_note="saved audio for $output_count output device(s), kept for the app, which restores each once it is connected"

failures=()   # what is still journaled after this run
# Retire the live name under the recovery lock before any side effect,
# including an undo that times out or needs the app to finish. Never let
# a rename failure prevent emergency sleep restoration.
ended_evidence=""
# A regular file rejected for any reason can become readable again.
# Never leave it resumable across even a partially successful undo.
case "$session_state" in
  valid|expired) retire_before_undo=1 ;;
  malformed|unreadable) if [[ -f "$SESSION" && ! -L "$SESSION" ]]; then retire_before_undo=1; fi ;;
esac
if (( retire_before_undo )); then
  if ! quarantine_session; then
    failures+=("could not move retired session.json; will retry")
  fi
fi

# The journal decides which changes to undo, never whether an expired
# session may resume. Both clean and dirty paths finish the same retirement.
finish_session() {
  if (( retire_before_undo )); then
    if [[ -n "$ended_evidence" ]]; then "$RM" -f "$ended_evidence"; fi
  elif [[ "$session_state" == malformed || "$session_state" == unreadable ]]; then
    quarantine_session
  fi
}

if [[ "$journal_state" != dirty ]]; then
  if [[ "$session_state" == linked ]]; then
    log error "$session_note"
    exit 1
  fi
  # Nothing journaled: nothing to undo, and nothing privileged runs.
  if [[ "$session_state" != none ]] && (( output_count > 0 )); then
    log info "journal clean apart from $outputs_note"
  fi
  if [[ "$session_state" == unreadable ]]; then
    log info "$session_note; nothing journaled to undo"
  fi
  if [[ "$session_state" == malformed || "$session_state" == unreadable ]]; then
    [[ -n "$refused_note" ]] && log info "$refused_note"
  elif [[ "$session_state" != none ]]; then
    if [[ "$journal_state" == missing ]]; then
      log warn "$session_note; no journal on disk, nothing recorded to undo"
    else
      log info "$session_note; journal already clean"
    fi
    [[ -n "$refused_note" ]] && log info "$refused_note"
  fi
  (( ${#failures[@]} == 0 )) || exit 1
  finish_session || exit 1
  exit 0
fi

# --- Undo --------------------------------------------------------------------
log info "$session_note; restoring from journal"

changed=0     # whether the journal needs republishing
if [[ -n "$over_limit" ]]; then failures+=("$over_limit; only sleep recovery attempted, open Insomnia"); fi
if [[ "$session_state" == linked ]]; then failures+=("$session_note"); fi

# A successful write alone does not prove that sleep is restored.
verify_sleep_restored() {
  local probe rc attempt
  probe="$(private_tmp "$APP_SUPPORT/.backstop.XXXXXX")" || return 1
  for attempt in 1 2; do
    rc=0
    bounded_output="$probe"
    run_bounded "$PMSET" -g || rc=$?
    bounded_output=""
    if (( command_alive )); then "$RM" -f "$probe"; stop_transaction "pmset -g"; fi
    if (( rc != 0 )); then break; fi
    if /usr/bin/awk '$1 == "SleepDisabled" { found=1; ok=($2 ~ /^0$/); exit } END { exit !(found && ok) }' "$probe"; then
      "$RM" -f "$probe"
      return 0
    fi
    if (( attempt == 1 )); then "$SLEEP" 0.25; fi
  done
  "$RM" -f "$probe"
  return 1
}

# Commit the sleep step separately. A probe or a later undo can stop the
# transaction before the final publish. Never discard other recovery work.
publish_sleep() { # pending | confirmed
  local tmp
  tmp="$(private_tmp "$APP_SUPPORT/.state.json.backstop-sleep.XXXXXX")" || return 1
  if "$CP" "$STATE" "$tmp" && {
    if [[ "$1" == pending ]]; then
      "$PLUTIL" -replace sleepRestorePendingVerification -bool true "$tmp"
    else
      "$PLUTIL" -replace sleepDisabledByUs -bool false "$tmp" &&
        { (( ! verify_only )) ||
          "$PLUTIL" -remove sleepRestorePendingVerification "$tmp"; }
    fi
  } >/dev/null 2>&1 && is_json_object_file "$tmp" && "$MV" -f "$tmp" "$STATE"; then
    return 0
  fi
  "$RM" -f "$tmp"
  return 1
}

if [[ "$sleep_held" == true ]]; then
  if (( verify_only )) || run_bounded "$SUDO" -n "$PMSET" -a disablesleep 0; then
    if (( ! verify_only )); then
      if publish_sleep pending; then
        verify_only=1
      else
        log error "could not checkpoint sleep restoration before verification"
      fi
    fi
    if verify_sleep_restored; then
      log info "pmset -a disablesleep 0 ok"
      if ! publish_sleep confirmed; then
        failures+=("could not publish the updated journal to $STATE; previous journal kept, will retry")
      fi
    else
      if (( verify_only )) || publish_sleep pending; then
        log error "could not confirm SleepDisabled 0; check other power managers, retrying observation only"
      else
        log error "could not record pending verification; a later run may repeat the sleep restore"
      fi
      failures+=("sleep restoration unconfirmed")
    fi
  else
    if (( command_alive )); then stop_transaction "pmset -a disablesleep 0"; fi
    log error "pmset -a disablesleep 0 failed (sudoers rule missing? run install.sh); keeping journal entry for retry"
    failures+=("sleep is still disabled: pmset -a disablesleep 0 failed")
  fi
fi

# The app's record of a kept display entry the mode was over
# (keptDisplayUnderLowPower). The mode may have been on in this boot until
# now, and the panel comes back from it over a time nobody has measured, so
# the record is given this boot before the mode goes off, in a journal
# published on its own. The app then takes no reading of that entry in this
# boot as the user's level, as when it switches the mode off itself. That
# holds also when the journal written after the undo below never lands: the
# file then still says lowPowerSetByUs, next to a record from this boot,
# which the app reads as its own mode on in this boot. A boot that cannot be
# read is written empty, which the app reads as this boot's too, and a
# record that already has this boot is left as it is. Returns non-zero when
# the record could not be published; the caller then leaves the mode on,
# since switched off with the old boot on disk, the app could take the panel
# on its way back for the level the user set. A journal with no record, or a
# null one, gets none.
prepare_low_power_off() {
  local t boot recorded tmp ok=1
  t="$(type_of "$STATE" keptDisplayUnderLowPower)"
  [[ "$t" == float || "$t" == integer ]] || return 0
  boot="$("$SYSCTL" -n kern.bootsessionuuid 2>/dev/null || true)"
  recorded="$(extract "$STATE" keptDisplayUnderLowPowerBoot || true)"
  [[ "$recorded" == "$boot" ]] && return 0
  tmp="$(private_tmp "$APP_SUPPORT/.state.json.backstop-boot.XXXXXX")" || return 1
  "$CP" "$STATE" "$tmp" || ok=0
  if (( ok == 1 )); then
    "$PLUTIL" -replace keptDisplayUnderLowPowerBoot -string "$boot" "$tmp" >/dev/null 2>&1 || ok=0
  fi
  if (( ok == 1 )); then
    [[ "$("$PLUTIL" -convert json -o - "$tmp" 2>/dev/null | "$HEAD" -c 1)" == "{" ]] || ok=0
    [[ "$("$HEAD" -c 1 "$tmp")" == "{" ]] || ok=0
  fi
  if (( ok == 1 )); then
    "$MV" -f "$tmp" "$STATE" || ok=0
  fi
  if (( ok == 0 )); then
    "$RM" -f "$tmp"
    return 1
  fi
  log info "kept display entry's record given this boot (${boot:-unreadable, written empty}) before Low Power Mode is switched off"
}

new_low="$low_power"
if [[ "$low_power" == true ]]; then
  if ! prepare_low_power_off; then
    log error "could not publish this boot for the kept display entry's record to $STATE; Low Power Mode left on, keeping journal entry for retry"
    failures+=("Low Power Mode is still set: state.json could not take this boot for the kept display entry's record, so the mode was not switched off")
  elif run_bounded "$SUDO" -n "$PMSET" -b lowpowermode 0; then
    log info "pmset -b lowpowermode 0 ok"
    new_low=false; changed=1
  else
    if (( command_alive )); then stop_transaction "pmset -b lowpowermode 0"; fi
    log error "pmset -b lowpowermode 0 failed; keeping journal entry for retry"
    failures+=("Low Power Mode is still set: pmset -b lowpowermode 0 failed")
  fi
fi

# Frozen processes. Each entry is kept verbatim (unknown fields included)
# unless it is observed gone, running, or mismatched, or successfully resumed.
# kept[i] marks entry i as kept; the kept entries are republished in journal
# order whatever order they were settled in.
kept=()
keep_entry() { # index
  kept[$1]=1
}
# Observe one pid. Sets observation to one of:
#   gone      ps exited 1 and printed nothing (the only absence signal ps gives)
#   seen      p_epoch, p_stat, p_uid are filled in
#   unknown   ps failed some other way or printed something unparseable
observe() { # pid
  local out rc=0
  observation=unknown; p_epoch=""; p_stat=""; p_uid=""
  out="$("$PS" -o lstart=,stat=,uid= -p "$1" 2>&1)" || rc=$?
  if (( rc == 1 )) && [[ -z "$out" ]]; then
    observation=gone
    return 0
  fi
  (( rc == 0 )) || return 0
  local w mon day time year stat uid rest
  read -r w mon day time year stat uid rest <<< "$out"
  [[ -n "$w" && -n "$mon" && -n "$day" && -n "$time" && -n "$year" && -n "$stat" && -n "$uid" ]] || return 0
  p_epoch="$("$DATE" -j -u -f '%a %b %d %H:%M:%S %Y' "$w $mon $day $time $year" +%s 2>/dev/null || true)"
  [[ -n "$p_epoch" ]] && [[ "$uid" =~ ^[0-9]+$ ]] || return 0
  p_stat="$stat"; p_uid="$uid"
  observation=seen
}
# Entries that record microseconds, collected in journal order during the
# loop below and handed to the app binary together after it: app_index holds
# each entry's index, app_pid its pid, app_args its four fields.
app_index=()
app_pid=()
app_args=()
# Removes only regular files Insomnia wrote; anything else is left and named,
# as in uninstall.sh's remove_owned. Used for scratch files beside the private
# answer directory below.
remove_owned() { # path...
  local f
  for f in "$@"; do
    if [[ -f "$f" && ! -L "$f" ]] && ! unsafe_regular "$f"; then
      if ! "$RM" -f "$f"; then
        log error "could not remove $f; left in place" || true
      fi
    elif [[ -e "$f" || -L "$f" ]]; then
      log info "left $f: it is not a regular file, so Insomnia did not write it" || true
    fi
  done
  return 0
}
# Ask the app binary about every collected entry in one bounded call (see
# the frozenProcesses rule in the header). It answers one line per entry, in
# input order, "<pid> <word>", and exits 0 when every word is resumed or
# gone and 1 otherwise. The answer is checked whole: exactly one line per
# entry, each with that entry's pid, one space and a known word and nothing
# else, and an exit status that agrees with the words. Anything else, a
# timeout included, keeps every entry of the call unsignaled by this run. The
# binary may have resumed some of them before it went wrong; the next run
# finds those running and clears them.
resume_via_app() {
  local n=${#app_pid[@]} k rc=0 valid=1 settled=1 expected=0 size line word p answer declared
  local -a words
  words=()
  if [[ ! -x "$INSOMNIA_BIN" ]]; then
    for (( k = 0; k < n; k++ )); do
      log error "pid ${app_pid[k]} needs the app binary for its microsecond identity check, but $INSOMNIA_BIN is missing or not executable; kept, not signaled"
      failures+=("pid ${app_pid[k]} was not resumed: app binary missing at $INSOMNIA_BIN")
      keep_entry "${app_index[k]}"
    done
    return 0
  fi
  # A regular file only: a FIFO there could block this run under the lock.
  declared=""
  if [[ -f "$INSOMNIA_INFO" ]]; then
    declared="$(extract "$INSOMNIA_INFO" InsomniaResumeFrozenVersion || true)"
  fi
  if [[ "$declared" != "$RESUME_FROZEN_VERSION" ]]; then
    for (( k = 0; k < n; k++ )); do
      log error "pid ${app_pid[k]} needs the app binary for its microsecond identity check, but the app does not declare InsomniaResumeFrozenVersion $RESUME_FROZEN_VERSION; the binary was not run; kept, not signaled"
      failures+=("pid ${app_pid[k]} was not resumed: the installed app does not declare --resume-frozen version $RESUME_FROZEN_VERSION")
      keep_entry "${app_index[k]}"
    done
    return 0
  fi
  # A private directory with a fresh name for the binary's input and answer,
  # after removing any left by an earlier run that was itself killed
  # mid-call. Remove only in/out from owned directories and legacy
  # numeric scratch files. One line per entry on standard input: no limit on
  # size, unlike the binary's argument list.
  resume_re='^\.backstop-resume\.[A-Za-z0-9]{6}$'
  for f in "$APP_SUPPORT"/.backstop-resume.*; do
    [[ -e "$f" || -L "$f" ]] || continue
    if [[ ! -L "$f" && -d "$f" && -O "$f" && "${f##*/}" =~ $resume_re ]]; then
      remove_owned "$f/in" "$f/out"
      /bin/rmdir "$f" 2>/dev/null || true
    elif [[ "${f##*/}" =~ ^\.backstop-resume\.[0-9]+$ ]]; then
      remove_owned "$f"
    fi
  done
  if ! app_answer_dir="$("$MKTEMP" -d "$APP_SUPPORT/.backstop-resume.XXXXXX" 2>/dev/null)"; then
    app_answer_dir=""
    log error "could not create a private directory in $APP_SUPPORT for the app binary's input and answer"
    rc=125
  elif ! printf '%s %s %s %s\n' "${app_args[@]}" > "$app_answer_dir/in" 2>/dev/null; then
    log error "could not write the app binary's input in $app_answer_dir"
    rc=125
  else
    run_app_bounded "$INSOMNIA_BIN" --resume-frozen "$((COMMAND_TIMEOUT_SECONDS + KILL_GRACE_SECONDS))" || rc=$?
  fi
  if (( rc == 125 )) || [[ ! -f "$app_answer_dir/out" ]]; then
    valid=0
  else
    answer="$app_answer_dir/out"
    size="$("$STAT" -f %z "$answer" 2>/dev/null || echo 0)"
    # A valid line is at most 24 bytes ("<10-digit pid> unverifiable\n").
    if (( size > n * 32 )); then
      valid=0
    else
      k=0
      while IFS= read -r line || [[ -n "$line" ]]; do
        if (( k >= n )) || [[ "$line" != "${app_pid[k]} "* ]]; then valid=0; break; fi
        word="${line#"${app_pid[k]} "}"
        case "$word" in
          resumed|gone) ;;
          failed|unobserved|unverifiable) settled=0 ;;
          *) valid=0; break ;;
        esac
        words+=("$word")
        k=$((k + 1))
      done < "$answer"
      (( k == n )) || valid=0
    fi
  fi
  if [[ -n "$app_answer_dir" ]]; then "$RM" -rf "$app_answer_dir"; fi
  (( settled )) || expected=1
  (( rc == expected )) || valid=0
  if (( valid == 0 )); then
    log error "unexpected answer from $INSOMNIA_BIN for pid(s) ${app_pid[*]} (exit $rc); all kept, not signaled"
    for (( k = 0; k < n; k++ )); do
      failures+=("pid ${app_pid[k]} was not resumed: unexpected answer from the app binary")
      keep_entry "${app_index[k]}"
    done
    return 0
  fi
  for (( k = 0; k < n; k++ )); do
    p="${app_pid[k]}"
    case "${words[k]}" in
      resumed)
        log info "SIGCONT sent to pid $p by the app binary after a microsecond identity check"
        changed=1 ;;
      gone)
        log info "pid $p is gone, running, or not the process we froze (app binary: gone); cleared without signal"
        changed=1 ;;
      failed)
        log error "SIGCONT to pid $p failed (app binary: failed); keeping journal entry for retry"
        failures+=("pid $p is still stopped: SIGCONT failed")
        keep_entry "${app_index[k]}" ;;
      *)
        log error "pid $p could not be verified (app binary: ${words[k]}); kept, not signaled"
        failures+=("pid $p could not be verified and was not resumed")
        keep_entry "${app_index[k]}" ;;
    esac
  done
}
if (( frozen_count > 0 )); then
  boot_now="$("$SYSCTL" -n kern.bootsessionuuid 2>/dev/null || true)"
  uid_now="$UID_NUM"
  i=0
  while (( i < frozen_count )); do
    pid="$(extract "$STATE" "frozenProcesses.$i.pid" || true)"
    started="$(extract "$STATE" "frozenProcesses.$i.startedAt" || true)"
    micros="$(extract "$STATE" "frozenProcesses.$i.startedAtMicros" || true)"
    boot="$(extract "$STATE" "frozenProcesses.$i.bootSession" || true)"
    if ! is_positive_int "$pid"; then
      log error "frozen entry $i has no valid pid (${pid:-?}); kept, not signaled"
      failures+=("frozen entry $i has an invalid pid")
      keep_entry "$i"
    elif [[ -z "$started" || -z "$boot" ]]; then
      log error "pid $pid was journaled without identity; not signaled, kept for the app to resolve"
      failures+=("pid $pid has no recorded identity and was not resumed")
      keep_entry "$i"
    elif [[ -z "$boot_now" ]]; then
      log error "cannot read kern.bootsessionuuid; pid $pid not verified, kept"
      failures+=("pid $pid could not be verified (boot session unknown)")
      keep_entry "$i"
    elif [[ "$boot" != "$boot_now" ]]; then
      log info "pid $pid belongs to a previous boot; cleared without signal"
      changed=1
    elif [[ -n "$micros" ]]; then
      # The binary accepts a pid that fits in 32 bits, a non-negative start
      # second and microseconds below one million; anything else would make
      # it reject the whole call, so such an entry is kept here instead.
      if [[ "$micros" =~ ^[0-9]{1,6}$ && "$started" =~ ^[0-9]{1,18}$ ]] && (( ${#pid} <= 10 && 10#$pid <= 2147483647 )); then
        app_index+=("$i")
        app_pid+=("$pid")
        app_args+=("$pid" "$started" "$micros" "$boot")
      else
        log error "pid $pid has an invalid startedAt ($started) or startedAtMicros ($micros); kept, not signaled"
        failures+=("pid $pid has an invalid identity and was not resumed")
        keep_entry "$i"
      fi
    else
      observe "$pid"
      case "$observation" in
        gone)
          log info "pid $pid is gone; cleared without signal"
          changed=1 ;;
        unknown)
          log error "pid $pid could not be observed (ps failed or unparseable); kept, not signaled"
          failures+=("pid $pid could not be observed and was not resumed")
          keep_entry "$i" ;;
        seen)
          if [[ "$p_epoch" != "$started" || "$p_uid" != "$uid_now" ]]; then
            log info "pid $pid is not the process we froze (start $p_epoch vs $started, uid $p_uid); cleared without signal"
            changed=1
          elif [[ "$p_stat" != T* ]]; then
            log info "pid $pid is running (stat $p_stat); cleared without signal"
            changed=1
          else
            # A second-resolution start time cannot rule out a pid reused
            # within that second. Never signal on that alone: keep the entry
            # and let the user resume it from the app, which never signals
            # an entry without a microsecond identity either.
            log error "pid $pid has only a one-second identity; not signaled, kept for the app"
            failures+=("pid $pid has only a one-second identity and was not resumed")
            keep_entry "$i"
          fi ;;
      esac
    fi
    i=$((i + 1))
  done
  if (( ${#app_pid[@]} > 0 )); then
    resume_via_app
  fi
fi

kept_frozen=""
for (( i = 0; i < frozen_count; i++ )); do
  [[ -n "${kept[i]:-}" ]] || continue
  if ! entry="$(extract_json "$STATE" "frozenProcesses.$i")" || [[ -z "$entry" ]]; then
    log error "could not read frozen entry $i back from $STATE; previous journal kept, will retry"
    exit 1
  fi
  if [[ -n "$kept_frozen" ]]; then kept_frozen="$kept_frozen,$entry"; else kept_frozen="$entry"; fi
done

if (( legacy_count > 0 )); then
  legacy_json="$(extract_json "$STATE" frozenPids || true)"
  log error "legacy frozenPids $legacy_json have no identity; not signaled and not cleared here, the app must resolve them"
  failures+=("legacy frozenPids $legacy_json were not resumed (identity unknown; only the app resolves these)")
fi

# App Nap. The app set NSAppSleepDisabled to YES in each listed agent app's
# preferences and journaled what the key was before. Put that back with the
# tool a person would use. Each entry is kept verbatim (unknown fields
# included) unless its restore succeeded.
kept_app_nap=""
kept_app_nap_count=0
keep_app_nap_entry() { # index
  local entry
  if ! entry="$(extract_json "$STATE" "appNapOverrides.$1")" || [[ -z "$entry" ]]; then
    log error "could not read App Nap entry $1; previous journal kept, will retry"
    exit 1
  fi
  if [[ -n "$kept_app_nap" ]]; then kept_app_nap="$kept_app_nap,$entry"; else kept_app_nap="$entry"; fi
  kept_app_nap_count=$((kept_app_nap_count + 1))
}
if (( app_nap_count > 0 )); then
  i=0
  while (( i < app_nap_count )); do
    # Preserve trailing newlines so command substitution cannot turn an
    # invalid identifier into a different, valid preferences domain.
    bundle="$(extract "$STATE" "appNapOverrides.$i.bundleId" && printf .)" || bundle=""
    bundle="${bundle%$'\n'.}"
    # A read error must never turn an explicit previous value into an
    # instruction to delete the key. plutil raw lists dictionary keys.
    previous=""
    if ! keys="$(extract "$STATE" "appNapOverrides.$i")"; then
      log error "could not read App Nap keys at entry $i; previous journal kept"
      exit 1
    fi
    if [[ $'\n'"$keys"$'\n' == *$'\nprevious\n'* ]] &&
       [[ "$(type_of "$STATE" "appNapOverrides.$i.previous")" != "(any)" ]]; then
      if ! previous="$(extract "$STATE" "appNapOverrides.$i.previous")" ||
         [[ "$previous" != true && "$previous" != false ]]; then
        log error "could not read App Nap entry $i; previous journal kept"
        exit 1
      fi
    fi
    if [[ "$bundle" == NSGlobalDomain || ! "$bundle" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      log error "App Nap entry $i has no usable bundle id; kept, nothing written"
      failures+=("App Nap entry $i has no usable bundle id")
      keep_app_nap_entry "$i"
    elif [[ "$previous" == true || "$previous" == false ]]; then
      if run_bounded "$DEFAULTS" write "$bundle" NSAppSleepDisabled -bool "$previous"; then
        log info "defaults write [private] NSAppSleepDisabled -bool $previous ok"
        changed=1
      else
        if (( command_alive )); then stop_transaction "defaults write [private] NSAppSleepDisabled"; fi
        log error "defaults write [private] NSAppSleepDisabled -bool $previous failed; keeping journal entry for retry"
        failures+=("App Nap is still off for entry $i: defaults write failed")
        keep_app_nap_entry "$i"
      fi
    else
      # The key was absent before, so it goes. `defaults delete` fails when
      # the key is already gone, which is the wanted state. A failed delete
      # clears the entry only when `defaults read` then says in so many
      # words that the key is not there: "does not exist" up to macOS 26,
      # "Could not find key" for an existing domain and "Domain ... not
      # found" for a missing one on macOS 27. A read that succeeds means the
      # key is still set; one that fails any other way (cfprefsd not
      # answering, a timeout) proves nothing, so the entry stays for the
      # next run.
      if run_bounded "$DEFAULTS" delete "$bundle" NSAppSleepDisabled; then
        log info "defaults delete [private] NSAppSleepDisabled ok"
        changed=1
      else
        if (( command_alive )); then stop_transaction "defaults delete [private] NSAppSleepDisabled"; fi
        probe="$(private_tmp "$APP_SUPPORT/.backstop.XXXXXX")" || stop_transaction "defaults read [private] NSAppSleepDisabled"
        bounded_output="$probe"
        read_rc=0
        run_bounded "$DEFAULTS" read "$bundle" NSAppSleepDisabled || read_rc=$?
        bounded_output=""
        if (( command_alive )); then "$RM" -f "$probe"; stop_transaction "defaults read [private] NSAppSleepDisabled"; fi
        if (( read_rc == 0 )); then
          log error "defaults delete [private] NSAppSleepDisabled failed and the key is still set; keeping journal entry for retry"
          failures+=("App Nap is still off for entry $i: defaults delete failed")
          keep_app_nap_entry "$i"
        elif "$GREP" -qE "does not exist|Could not find key 'NSAppSleepDisabled' in domain '|Domain '[^']*' not found\." "$probe" 2>/dev/null; then
          log info "defaults delete [private] NSAppSleepDisabled: the key is already absent"
          changed=1
        else
          log error "defaults delete [private] NSAppSleepDisabled failed and defaults read could not tell whether the key is still set (exit $read_rc); keeping journal entry for retry"
          failures+=("App Nap may still be off for entry $i: defaults delete failed and the key could not be read")
          keep_app_nap_entry "$i"
        fi
        "$RM" -f "$probe"
      fi
    fi
    i=$((i + 1))
  done
fi

# Display brightness and keyboard backlight are set through private
# frameworks the shell has no access to; the keys stay for the app's reconcile.
if (( has_audio == 1 || has_display == 1 || has_keyboard == 1 )); then
  pending=()
  (( has_audio == 1 )) && pending+=("saved audio (volume/mute)")
  (( has_display == 1 )) && pending+=("saved display brightness")
  (( has_keyboard == 1 )) && pending+=("saved keyboard backlight")
  log error "$(IFS=,; echo "${pending[*]}") can only be restored by the app; kept. Open Insomnia"
  failures+=("saved audio, display brightness or keyboard backlight settings need the app: open Insomnia to restore them")
fi
[[ -n "$refused_note" ]] && log info "$refused_note"

# --- Publish -----------------------------------------------------------------
# Edit a private copy, verify it, then rename it over state.json so readers
# only ever see a complete journal. Keys we do not own survive untouched.
if (( changed == 1 )); then
  tmp="$(private_tmp "$APP_SUPPORT/.state.json.backstop.XXXXXX")" || {
    log error "could not make a private journal copy; previous journal kept, will retry"
    exit 1
  }
  publish_ok=1
  "$CP" "$STATE" "$tmp" || publish_ok=0
  if (( publish_ok == 1 )) && [[ "$new_low" != "$low_power" ]]; then
    "$PLUTIL" -replace lowPowerSetByUs -bool "$new_low" "$tmp" >/dev/null 2>&1 || publish_ok=0
  fi
  if (( publish_ok == 1 && frozen_count > 0 )); then
    "$PLUTIL" -replace frozenProcesses -json "[$kept_frozen]" "$tmp" >/dev/null 2>&1 || publish_ok=0
  fi
  if (( publish_ok == 1 && app_nap_count > 0 )); then
    "$PLUTIL" -replace appNapOverrides -json "[$kept_app_nap]" "$tmp" >/dev/null 2>&1 || publish_ok=0
  fi
  if (( publish_ok == 1 )); then
    # plutil keeps JSON files as JSON; make sure the result is still one,
    # including the file's own bytes, not just plutil's converted view.
    is_json_object_file "$tmp" || publish_ok=0
  fi
  if (( publish_ok == 1 )); then
    "$MV" -f "$tmp" "$STATE" || publish_ok=0
  fi
  if (( publish_ok == 0 )); then
    "$RM" -f "$tmp"
    log error "could not publish the updated journal to $STATE; previous journal kept, will retry"
    exit 1
  fi
fi

# --- Report ------------------------------------------------------------------
if (( ${#failures[@]} > 0 )); then
  for f in "${failures[@]}"; do log error "still journaled: $f"; done
  log error "journal kept dirty (${#failures[@]} item(s)); will retry on the next run"
  exit 1
fi

if (( output_count > 0 )); then
  log info "journal cleared apart from $outputs_note"
else
  log info "journal cleared"
fi
finish_session || exit 1
exit 0
