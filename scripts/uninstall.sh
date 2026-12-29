#!/bin/bash
# Reverse install.sh. Quits the app, takes the recovery lock, runs the current
# backstop with --force under that same lock. Only a trusted checkout
# or a signature-verified sealed script can run. It checks that the
# journal is clean, and only then removes the LaunchAgent, the sudoers rule,
# the app bundle (backstop.sh included), and the journal. Keeps config.json
# and the logs unless --purge. Everything after the quit happens while this
# process holds APP_SUPPORT/.recovery.lock, so neither a queued periodic
# backstop nor a relaunched app can republish the journal while it is being
# removed.
#
# If anything Insomnia changed is still journaled, nothing is removed: the
# LaunchAgent keeps retrying every minute, the sudoers rule keeps pmset
# undoable, and state.json keeps the evidence. The message says what to do.
# A brightness the app kept because its private-call guard refused the
# restore on this macOS does not stop the uninstall, since nothing here can
# restore it; state.json is kept, even with --purge, so a later Insomnia
# that can make the call restores it at launch. The app's records about that
# entry and about a restore under its Low Power Mode (displayRestoredUnderLowPower,
# keptDisplayUnderLowPower, keptDisplayUnderLowPowerBoot, keptDisplayReadLit)
# are never undone here and stay or go with state.json; backstop.sh of this
# version gives the record of the kept entry this boot, in a journal it
# publishes before it switches Low Power Mode off. One of the wrong type, a
# number the app cannot decode, one of the three keys about the kept entry
# found twice at the top level of the file, or text the check cannot follow
# makes the journal malformed: the same text check as backstop.sh
# (record_text_problems), which reads keys at the top level only, with
# their escapes decoded, as the app does.
#
# Deletion is by exact owned file, never by directory tree. Only in/out
# are removed from owned .backstop-resume.XXXXXX directories, which are
# then removed if empty. Otherwise --purge removes
# the files Insomnia writes (see Paths.swift), the session.json/config.json
# copies the app or backstop.sh moved aside (<file>.unreadable-<stamp>, only
# that exact shape), and then rmdir's its own directories only if they are empty.
# Only regular files are removed from the owned-file paths; anything else at
# one of those paths is left with a message. The lock file is never unlinked, so --purge leaves
# APP_SUPPORT/.recovery.lock (and therefore APP_SUPPORT). The bundle trees
# removed are the installed app and install.sh's own leftovers beside it,
# matched by the exact names install.sh gives them, and the agent plist goes
# with the candidate plists install.sh and the app stage it from.
#
# Production scripts reject relocated homes. Only private test copies
# with substituted system commands may operate on a fixture.
set -euo pipefail

PURGE=0
for arg in "$@"; do
  case "$arg" in
    --purge) PURGE=1 ;;
    -h|--help) echo "usage: $0 [--purge]"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

# Fixed tool paths: never taken from PATH or the environment. Tests patch
# these lines in a private copy of the script.
PGREP=/usr/bin/pgrep
PS=/bin/ps
OSASCRIPT=/usr/bin/osascript
LAUNCHCTL=/bin/launchctl
SUDO=/usr/bin/sudo
PLUTIL=/usr/bin/plutil
ID=/usr/bin/id
CODESIGN=/usr/bin/codesign
LOCKF=/usr/bin/lockf
DEFAULTS=/usr/bin/defaults
KILL=/bin/kill
DATE=/bin/date
MKDIR=/bin/mkdir
RM=/bin/rm
RMDIR=/bin/rmdir
MKTEMP=/usr/bin/mktemp
DIRNAME=/usr/bin/dirname
CAT=/bin/cat
BASENAME=/usr/bin/basename
HEAD=/usr/bin/head
TR=/usr/bin/tr
AWK=/usr/bin/awk
SLEEP=/bin/sleep
# Same limits as backstop.sh: refuse an oversized journal or an array with
# too many entries before per-entry forks, so one local file cannot keep the
# recovery lock for an unbounded amount of work.
MAX_STATE_BYTES=1048576
MAX_SESSION_BYTES=1048576
MAX_SESSION_ENTRIES=256
MAX_JOURNAL_ENTRIES=256
# The folder this script is in. backstop.sh is taken from there only when it
# is the scripts/ folder of a source checkout, with Package.swift one level
# up (in_checkout). In a shared location another account could have
# supplied a script beside a standalone uninstaller or in its parent.
SCRIPT_DIR="$(cd "$("$DIRNAME" "${BASH_SOURCE[0]}")" && pwd)"
in_checkout() { [[ "${SCRIPT_DIR##*/}" == scripts && -f "${SCRIPT_DIR%/*}/Package.swift" ]]; }

LOCK_TIMEOUT_SECONDS=10
# How long to wait for the app to exit after asking it to quit.
QUIT_WAIT_SECONDS=10
# Longest one external call made by this script itself (pgrep, defaults,
# launchctl, codesign) may run before it is stopped with SIGTERM, then
# SIGKILL. A call made under the recovery lock keeps the lock until it has
# exited or been stopped, even if this run is killed first (see bounded()).
# backstop.sh bounds its own commands. The sudoers check and removal
# use one bounded call that may ask for administrator authorization.
CALL_TIMEOUT_SECONDS=30
# The whole --force recovery step gets its own ceiling, independent of how
# many journal entries it has to examine.
TOTAL_RECOVERY_TIMEOUT_SECONDS=120
RELOCATED_APP=""
if [[ "${INSOMNIA_RELOCATED_HOME:-}" == 1 && -n "${INSOMNIA_HOME:-}" ]]; then RELOCATED_APP="${INSOMNIA_HOME%/}/Insomnia.app"; fi
APP="${RELOCATED_APP:-$HOME/Applications/Insomnia.app}"
LEGACY_SUDOERS=/etc/sudoers.d/insomnia
# The --resume-frozen interface version this checkout's backstop.sh speaks
# (see step 3).
RESUME_FROZEN_VERSION=1

# A lone INSOMNIA_HOME must not make recovery check one tree while this
# script removes the real app and sudoers rule. Only the test harness, which
# sets the explicit marker, uses a fully relocated layout.
# This constant is patched in the same private copy as the fake tools.
# Environment variables alone must never enable real system operations.
FIXTURE_SCRIPT=0
if [[ -n "${INSOMNIA_HOME:-}" || "${INSOMNIA_RELOCATED_HOME:-}" == 1 ]]; then
  if [[ "$FIXTURE_SCRIPT" != 1 || "${INSOMNIA_RELOCATED_HOME:-}" != 1 || -z "${INSOMNIA_HOME:-}" ]]; then
    echo "Refusing INSOMNIA_HOME outside an isolated test copy. Nothing was changed." >&2
    exit 1
  fi
fi
if [[ -n "${INSOMNIA_HOME:-}" ]]; then
  APP_SUPPORT="$INSOMNIA_HOME"
  LOG_DIR="$INSOMNIA_HOME/Logs"
  LAUNCH_AGENTS="$INSOMNIA_HOME/LaunchAgents"
  OWN_LAUNCH_AGENTS_DIR=1
else
  APP_SUPPORT="$HOME/Library/Application Support/Insomnia"
  LOG_DIR="$HOME/Library/Logs/Insomnia"
  LAUNCH_AGENTS="$HOME/Library/LaunchAgents"
  OWN_LAUNCH_AGENTS_DIR=0
fi
LABEL="com.insomnia.backstop"
PLIST="$LAUNCH_AGENTS/$LABEL.plist"
SESSION="$APP_SUPPORT/session.json"
STATE="$APP_SUPPORT/state.json"
CONFIG="$APP_SUPPORT/config.json"
# The agent list the app ships with (Config.defaultAgentList in
# Sources/Insomnia/Model/Config.swift; a test keeps this copy in step). An
# older build may have set NSAppSleepDisabled for any of these, even one the
# user later took off the list in config.json, so the check below covers
# both lists.
DEFAULT_AGENTS=(
  com.t3tools.t3code              # T3 Code (Nightly)
  com.t3tools.t3code.reasoning    # T3 Code (Reasoning)
  com.conductor.app               # Conductor
  com.apple.Terminal              # Terminal
  com.googlecode.iterm2           # iTerm2
  com.mitchellh.ghostty           # Ghostty
  dev.warp.Warp-Stable            # Warp
  com.google.Chrome               # Google Chrome
  org.chromium.Chromium           # Chromium
  company.thebrowser.Browser      # Arc
  com.microsoft.VSCode            # Visual Studio Code
  com.todesktop.230313mzl4w4u92   # Cursor
  dev.zed.Zed                     # Zed
  com.google.antigravity          # Antigravity
  com.anthropic.claudefordesktop  # Claude
  com.openai.codex                # ChatGPT (hosts Codex and computer use)
  io.tailscale.ipn.macsys         # Tailscale
  ai.elementlabs.lmstudio         # LM Studio
  com.electron.ollama             # Ollama
)
LOCK="$APP_SUPPORT/.recovery.lock"
# The same real uid install.sh grants and launchd uses for the GUI domain.
UID_NUM="$("$ID" -ru)"
if [[ ! "$UID_NUM" =~ ^[0-9]+$ ]]; then
  echo "could not read a numeric uid from '$ID -ru' ('${UID_NUM:-<none>}'); nothing was removed." >&2
  exit 1
fi
if (( UID_NUM == 0 || EUID == 0 )); then
  echo "Run uninstall.sh as the user who owns Insomnia, not as root and not through sudo. Nothing was removed." >&2
  exit 1
fi
SUDOERS="$LEGACY_SUDOERS-$UID_NUM"

step() { printf '\n==> %s\n' "$*"; }

# Scratch space for bounded(): this run's own directory, emptied on exit.
WORK="$("$MKTEMP" -d "${TMPDIR:-/tmp}/insomnia-uninstall.XXXXXX")"
trap '"$RM" -f "$WORK"/call.* 2>/dev/null; "$RMDIR" "$WORK" 2>/dev/null || true' EXIT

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

# Run one external call with a time limit. Its combined output is left in
# BOUNDED_OUTPUT (trailing newline removed) and its exit status returned, or
# 124 when it did not finish within CALL_TIMEOUT_SECONDS and was stopped, or
# 125 when it is sudo and still running (pid in BOUNDED_PID). The same helper
# as install.sh's, which says more.
# supervise() enforces the limit itself, even if this run is killed while it
# waits: SIGTERM once the limit has passed on the monotonic clock, SIGKILL
# after the grace period, never SIGKILL for sudo. The supervisor and the
# call keep fd 9 (the recovery lock) until the call has exited, so a
# launchctl bootout made under the lock cannot unload
# an agent the app confirms after this run is gone.
BOUNDED_OUTPUT=""
BOUNDED_PID=""
bounded() { # command args...
  local base supervisor rc deadline polls_left
  base="$("$MKTEMP" "$WORK/call.XXXXXX")"
  BOUNDED_OUTPUT=""
  BOUNDED_PID=""
  supervise "$base" "$@" </dev/null >/dev/null 2>&1 &
  supervisor=$!
  if [[ "$1" == "$SUDO" ]]; then
    # The supervisor's limit (at most a second over), then at least two
    # seconds for sudo to stop on SIGTERM.
    begin_wait "$(( CALL_TIMEOUT_SECONDS + 3 ))" 100
    while [[ ! -s "$base.rc" ]] && within_wait; do
      "$SLEEP" 0.01
    done
    if [[ ! -s "$base.rc" ]]; then
      BOUNDED_PID="$(cat "$base.pid" 2>/dev/null || true)"
      return 125
    fi
  fi
  # Any other call gets SIGKILL at most two seconds after its SIGTERM, so
  # this wait ends.
  wait "$supervisor" 2>/dev/null || true
  rc=124
  if [[ -s "$base.rc" ]]; then read -r rc < "$base.rc"; fi
  IFS= read -r -d '' BOUNDED_OUTPUT < "$base.out" || true
  BOUNDED_OUTPUT="${BOUNDED_OUTPUT%$'\n'}"
  return "$rc"
}
# The supervising process of one bounded() call; it runs in the background.
# The call is its only job, so `kill %1` signals the call, and the shell
# skips a job it has already reaped: a reused pid is never signalled. The
# status file is written once the call has been reaped.
supervise() { # base command args...
  local base="$1" cpid rc=0 deadline polls_left
  shift
  "$@" </dev/null >"$base.out" 2>&1 &
  cpid=$!
  echo "$cpid" > "$base.pid"
  begin_wait "$CALL_TIMEOUT_SECONDS" 100
  while kill -0 "$cpid" 2>/dev/null && within_wait; do
    "$SLEEP" 0.01
  done
  # Past the limit, and the shell has not reaped the call: it is still there.
  if [[ -n "$(jobs -rp)" ]]; then
    kill -TERM %1 2>/dev/null || true
    if [[ "$1" != "$SUDO" ]]; then
      begin_wait 1 100
      while [[ -n "$(jobs -rp)" ]] && within_wait; do
        "$SLEEP" 0.01
      done
      if [[ -n "$(jobs -rp)" ]]; then kill -KILL %1 2>/dev/null || true; fi
    fi
    wait "$cpid" 2>/dev/null || true
    echo 124 > "$base.rc"
    return
  fi
  wait "$cpid" || rc=$?
  echo "$rc" > "$base.rc"
}
# The --force recovery step is one call with many internal bounded calls.
# Give the step a ceiling without SIGKILL: backstop.sh's supervisors hold
# fd 9 until their own commands end, so killing one could lose the lock.
recovery_supervise() { # base command args...
  local base="$1" cpid rc=0 deadline polls_left
  shift
  "$@" </dev/null >"$base.out" 2>&1 &
  cpid=$!
  echo "$cpid" > "$base.pid"
  begin_wait "$TOTAL_RECOVERY_TIMEOUT_SECONDS" 100
  while kill -0 "$cpid" 2>/dev/null && within_wait; do
    "$SLEEP" 0.01
  done
  if [[ -n "$(jobs -rp)" ]]; then
    kill -TERM %1 2>/dev/null || true
    echo 124 > "$base.rc"
    return
  fi
  wait "$cpid" || rc=$?
  echo "$rc" > "$base.rc"
}
bounded_recovery() { # command args...
  local base supervisor rc
  base="$("$MKTEMP" "$WORK/call.XXXXXX")"
  BOUNDED_OUTPUT=""
  recovery_supervise "$base" "$@" </dev/null >/dev/null 2>&1 &
  supervisor=$!
  wait "$supervisor" 2>/dev/null || true
  rc=124
  if [[ -s "$base.rc" ]]; then read -r rc < "$base.rc"; fi
  IFS= read -r -d '' BOUNDED_OUTPUT < "$base.out" || true
  BOUNDED_OUTPUT="${BOUNDED_OUTPUT%$'\n'}"
  return "$rc"
}

# Fail closed on paths that are not the exact things install.sh created.
case "$APP_SUPPORT" in /*) ;; *) echo "refusing: app support path is not absolute: $APP_SUPPORT" >&2; exit 1 ;; esac
[[ "$("$BASENAME" "$APP")" == "Insomnia.app" ]] || { echo "refusing: $APP is not an Insomnia.app bundle path" >&2; exit 1; }

extract() { # file keypath (raw scalar; non-zero if missing)
  "$PLUTIL" -extract "$2" raw -o - "$1" 2>/dev/null
}
extract_json() { # file keypath
  "$PLUTIL" -extract "$2" json -o - "$1" 2>/dev/null
}
type_of() { # file keypath -> bool|integer|float|string|array|dictionary|(any); empty if absent
  "$PLUTIL" -type "$2" -o - "$1" 2>/dev/null || true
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
# view, the same way session_shape_problems checks session.json.
is_json_object_file() { # file
  [[ "$(LC_ALL=C "$TR" -d ' \t\r\n' < "$1" 2>/dev/null | "$HEAD" -c 1)" == "{" ]] || return 1
  [[ "$("$PLUTIL" -convert json -o - "$1" 2>/dev/null | "$HEAD" -c 1)" == "{" ]]
}

# Shape check, same rules as backstop.sh: a JSON object whose known keys have
# the types RuntimeState.swift writes; null counts as absent.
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
  # The app's records about a kept display entry: never read for an undo
  # here, and they stay or go with state.json. Each must still decode, or
  # the app cannot read the journal at all.
  for key in keptDisplayUnderLowPower keptDisplayReadLit; do
    t="$(type_of "$f" "$key")"
    [[ -z "$t" || "$t" == float || "$t" == integer || "$t" == "(any)" ]] || echo "$key is a $t, not a number"
  done
  t="$(type_of "$f" keptDisplayUnderLowPowerBoot)"
  [[ -z "$t" || "$t" == string || "$t" == "(any)" ]] || echo "keptDisplayUnderLowPowerBoot is a $t, not a string"
  record_text_problems "$f"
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

is_refused() { # key
  [[ "$(extract "$STATE" "$1" || true)" == "true" ]]
}

# Brightness the app kept after its private-call guard refused the restore
# on this macOS, one line per device with the saved level. Not a problem
# for uninstall: no step here can restore it.
refused_brightness() {
  local value
  [[ -f "$STATE" && ! -L "$STATE" ]] && ! unsafe_regular "$STATE" || return 0
  if is_refused displayRestoreRefused && value="$(extract "$STATE" savedDisplayBrightness)"; then
    echo "display brightness $value"
  fi
  if is_refused keyboardRestoreRefused && value="$(extract "$STATE" savedKeyboardBrightness)"; then
    echo "keyboard backlight $value"
  fi
}

# Same rules as backstop.sh: a date in the form Store.parseDate reads, and
# the keys and types the app's Session decoder needs.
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

# Same as backstop.sh: epoch_of the string exactly as stored, with only
# plutil's own trailing newline cut.
epoch_at() { # file keypath
  local v
  v="$(extract "$1" "$2"; echo .)"
  v="${v%.}"
  epoch_of "${v%$'\n'}"
}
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
      if (( i >= MAX_SESSION_ENTRIES )); then
        echo "extensions has more than $MAX_SESSION_ENTRIES entries"
        break
      fi
      t="$(type_of "$f" "extensions.$i")"
      [[ "$t" == integer || "$t" == float ]] || echo "extensions[$i] is a JSON $t, not a number"
      i=$((i + 1))
    done
  fi
}

# Independent check of the journal: prints one line per unresolved item.
# Trusts nothing about the backstop that just ran (it may be an older copy).
journal_problems() {
  local key value shape i bytes
  if [[ -L "$SESSION" || -L "$STATE" ]] || unsafe_regular "$SESSION" || unsafe_regular "$STATE"; then
    echo "Recovery file has a link or unexpected owner"
    return 0
  fi
  if [[ -e "$SESSION" ]]; then
    shape=""
    # Only a regular file is opened: open(2) on a FIFO with no writer
    # blocks, and this check runs while the recovery lock is held.
    if [[ ! -f "$SESSION" ]]; then
      echo "session.json is still present and cannot be read: it is not a regular file, so it was not opened"
    elif ! bytes="$(/usr/bin/stat -f %z "$SESSION")" || (( bytes > MAX_SESSION_BYTES )); then
      echo "session.json exceeds $MAX_SESSION_BYTES bytes or cannot be inspected"
    elif ! "$CAT" "$SESSION" >/dev/null 2>&1; then
      echo "session.json is still present and cannot be read (permissions or I/O)"
    elif shape="$(session_shape_problems "$SESSION")" && [[ -n "$shape" ]]; then
      echo "session.json is still present and is not a session: ${shape%%$'\n'*}"
    else
      echo "session.json is still present"
    fi
  fi
  [[ -e "$STATE" ]] || return 0
  if [[ ! -f "$STATE" ]]; then
    echo "state.json is not a regular file, so it was not opened"
    return 0
  fi
  if ! bytes="$(/usr/bin/stat -f %z "$STATE")" || (( bytes > MAX_STATE_BYTES )); then
    echo "state.json exceeds $MAX_STATE_BYTES bytes, so it was not read"
    return 0
  fi
  if ! "$PLUTIL" -convert json -o /dev/null "$STATE" >/dev/null 2>&1; then
    echo "state.json is unreadable or malformed"
    return 0
  fi
  if ! is_json_object_file "$STATE"; then
    echo "state.json is malformed (unexpected shape): not a JSON object"
    return 0
  fi
  if ! read_journal_arrays "$STATE"; then
    echo "state.json is malformed (unexpected shape): duplicate recovery field or unreadable journal array"
    return 0
  fi
  if [[ -n "$over_limit" ]]; then echo "$over_limit"; return 0; fi
  if ! read_power_flags "$STATE"; then
    echo "state.json is malformed (unexpected shape): could not read recovery power flags"
    return 0
  fi
  shape="$(journal_shape_problems "$STATE")"
  if [[ -n "$shape" ]]; then
    echo "state.json is malformed (unexpected shape):"
    echo "$shape"
    return 0
  fi
  if [[ "$sleep_held" == true ]]; then echo "sleepDisabledByUs is still true"; fi
  if [[ "$low_power" == true ]]; then echo "lowPowerSetByUs is still true"; fi
  if (( frozen_count > 0 )); then
    echo "frozen processes are still journaled ($frozen_count entries)"
  fi
  if (( legacy_count > 0 )); then
    echo "legacy frozen pids (no identity; the backstop never signals or clears these, only the app does): $legacy_count entries"
  fi
  if extract "$STATE" savedOutputVolume >/dev/null || extract "$STATE" savedMuted >/dev/null; then
    echo "saved audio settings (volume/mute) are not restored; only the app can do that"
  fi
  if (( output_count > 0 )); then
    echo "Output devices still muted from a lid close: $output_count. Reconnect them and open Insomnia to restore volume."
  fi
  if extract "$STATE" savedDisplayBrightness >/dev/null && ! is_refused displayRestoreRefused; then
    echo "saved display brightness is not restored; only the app can do that"
  fi
  if extract "$STATE" savedKeyboardBrightness >/dev/null && ! is_refused keyboardRestoreRefused; then
    echo "saved keyboard backlight is not restored; only the app can do that"
  fi
  if (( app_nap_count > 0 )); then
    echo "App Nap settings (NSAppSleepDisabled) are not put back ($app_nap_count entries)"
  fi
}

# Agent apps whose NSAppSleepDisabled is YES with no journal entry: set by a
# build that did not record the previous value, or by the user. Nothing is
# known to put back, so nothing is changed; the exact command to undo each
# one is printed instead, shell-quoted, since the list editor takes any
# string. Checked: the shipped list plus config.json's agentList. Only a
# read that says the key is not there counts as clear ("does not exist" up
# to macOS 26, "Could not find key" or "Domain ... not found" on
# macOS 27); a read that fails any other way is reported, not counted.
# Each read is bounded; one that does not answer in time (cfprefsd stuck)
# ends the check, since the rest would wait the same way, and uninstall
# goes on.
list_unrecorded_app_nap() {
  local LC_ALL=C
  local ids="" i=0 id value rc found=0 checked=0 unreadable=0 stuck="" skipped=0
  for id in "${DEFAULT_AGENTS[@]}"; do ids="$ids$id"$'\n'; done
  local bytes
  if [[ -f "$CONFIG" && ! -L "$CONFIG" ]] && ! unsafe_regular "$CONFIG" &&
     bytes="$(/usr/bin/stat -f %z "$CONFIG")" && (( bytes <= MAX_STATE_BYTES )); then
    while (( i < 1024 )); do
      local key="agentList.$i" kind
      i=$((i + 1))
      kind="$(type_of "$CONFIG" "$key")"
      [[ -n "$kind" ]] || break
      [[ "$kind" == string ]] || continue
      # Check each complete value before joining the list with newlines.
      id="$(extract "$CONFIG" "$key" && printf .)" || continue
      id="${id%$'\n'.}"
      [[ "$id" != NSGlobalDomain && "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
      ids="$ids$id"$'\n'
    done
  fi
  while IFS= read -r id; do
    [[ "$id" != NSGlobalDomain && "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
    if [[ -n "$stuck" ]]; then skipped=$((skipped + 1)); continue; fi
    rc=0
    bounded "$DEFAULTS" read "$id" NSAppSleepDisabled || rc=$?
    value="$BOUNDED_OUTPUT"
    if (( rc == 124 )); then
      stuck="$id"
      unreadable=$((unreadable + 1))
      printf 'defaults read did not answer within %ss for %s; check it yourself with: defaults read %q NSAppSleepDisabled\n' "$CALL_TIMEOUT_SECONDS" "$id" "$id"
      continue
    fi
    if (( rc != 0 )); then
      if [[ "$value" == *"does not exist"* || "$value" == *"Could not find key 'NSAppSleepDisabled' in domain '"* || "$value" == *"Domain '"*"' not found."* ]]; then
        checked=$((checked + 1))
      else
        unreadable=$((unreadable + 1))
        printf 'could not read NSAppSleepDisabled for %s; check it yourself with: defaults read %q NSAppSleepDisabled\n' "$id" "$id"
      fi
      continue
    fi
    checked=$((checked + 1))
    [[ "$value" == 1 ]] || continue
    if (( found == 0 )); then
      found=1
      "$CAT" <<MSG
NSAppSleepDisabled is YES for these agent apps and Insomnia has no record of
what it was before (an older build set it without recording). They are left
as they are. To turn App Nap back on for one, run:
MSG
    fi
    printf '  defaults delete %q NSAppSleepDisabled\n' "$id"
  done < <(printf '%s' "$ids" | "$AWK" '!seen[$0]++')
  if (( found == 0 )); then
    echo "none of the $checked agent apps checked has NSAppSleepDisabled set"
  fi
  if (( unreadable > 0 )); then
    echo "$unreadable could not be read; see above"
  fi
  if (( skipped > 0 )); then
    echo "stopped after $stuck did not answer; $skipped more agent apps were not checked"
  fi
}

# Copies of session.json that the app or backstop.sh moved aside, taken
# straight from the glob into MOVED_ASIDE, so a path holding a newline stays
# one path. A copy is a regular file whose name has exactly the shape the
# move writes (prefix, local `YYYYMMDD-HHMMSS` or older UTC
# `YYYYMMDDTHHMMSSZ` time stamp, optional -n). Anything else with such a
# name (a directory, a FIFO, a symlink) goes to NOT_MOVED_ASIDE and is never
# removed, even when the app or backstop.sh renamed it there: a file that
# cannot be read is moved without being opened, whatever it is, and Insomnia
# did not create its contents. Other names under the prefix are not
# Insomnia's and are skipped.
collect_moved_aside() {
  local f prefix
  MOVED_ASIDE=()
  NOT_MOVED_ASIDE=()
  for prefix in session.json.unreadable session.json.ended config.json.unreadable config.json.over-limit; do
    for f in "$APP_SUPPORT"/"$prefix"-*; do
      [[ -e "$f" || -L "$f" ]] || continue
      [[ "${f##*/}" =~ ^${prefix//./\\.}-([0-9]{8}-[0-9]{6}|[0-9]{8}T[0-9]{6}Z)(-[0-9]+)?$ ]] || continue
      if [[ -f "$f" && ! -L "$f" ]] && ! unsafe_regular "$f"; then
        MOVED_ASIDE+=("$f")
      else
        NOT_MOVED_ASIDE+=("$f")
      fi
    done
  done
  return 0
}

# Removes files Insomnia wrote, one path per argument. Only a regular file
# is removed. Anything else at one of these paths is not something Insomnia
# wrote; it is left and named, so a stray directory never stops the run
# halfway. A removal that fails is named and counted, and the rest go on.
remove_failures=0
remove_owned() { # path...
  local f
  for f in "$@"; do
    if [[ -f "$f" && ! -L "$f" ]] && ! unsafe_regular "$f"; then
      if ! "$RM" -f "$f"; then
        echo "Could not remove $f; left in place." >&2
        remove_failures=$((remove_failures + 1))
      fi
    elif [[ -e "$f" || -L "$f" ]]; then
      echo "Left $f: it is not a regular file, so Insomnia did not write it."
    fi
  done
  return 0
}

abort_incomplete() { # backstop exit status, problem lines...
  local rc="$1"; shift
  "$CAT" >&2 <<MSG

Uninstall stopped BEFORE removing anything: Insomnia's changes are not fully
undone (backstop exit status $rc). Still journaled in $STATE:
MSG
  local p
  for p in "$@"; do printf '  - %s\n' "$p" >&2; done
  "$CAT" >&2 <<MSG

Nothing was removed on purpose: the LaunchAgent keeps retrying every minute,
the sudoers rule keeps pmset undoable, and the journal keeps the evidence.

What to do, then rerun this script:
  - Saved audio (volume/mute), display brightness or keyboard backlight:
    open Insomnia.app; it restores them from the journal at launch. If the
    display is dark, press the brightness-up key first.
  - An output device still muted from a lid close: connect it and open
    Insomnia.app, which restores its volume. If the device is gone for
    good, open Insomnia.app and choose "Stop waiting for <device>" in its
    menu; the device then stays as it is.
  - pmset failures (sleep / Low Power Mode): check $SUDOERS
    (rerun scripts/install.sh to reinstall it), or run
    'sudo pmset -a disablesleep 0' / 'sudo pmset -b lowpowermode 0' yourself.
  - Frozen or legacy pids: open Insomnia.app to resolve them, or inspect each
    with 'ps -o pid,stat,lstart,command -p <pid>' and 'kill -CONT <pid>' it
    yourself if it is a process you recognise.
  - App Nap (NSAppSleepDisabled): the recovery agent retries 'defaults write'
    or 'defaults delete' every minute, and Insomnia.app restores them at
    launch. If 'defaults' keeps failing, see the log.
  - Unreadable state.json: neither the app nor the recovery agent repairs or
    removes it. Repair it by hand from the log, or move it away yourself once
    you know its changes are undone.
  - session.json that does not parse: the recovery agent renames it to
    session.json.unreadable-<time> before undo for regular files, and the
    app does the same at launch. It needs no action of its own.
  - session.json that cannot be read at all: its end time is unknown, so
    the app and the agent treat it as expired. Before undo they try to
    rename it to session.json.unreadable-<time> without opening it. If it
    is still here, that rename failed (see the log): remove it or move it
    out of this folder, then rerun. Do not make it readable where it is:
    the app would then resume it.
  - config.json that does not parse: the app keeps the original at
    config.json.unreadable-<time>, starts with defaults and says so in a
    notification. If the original is still here, that rename failed (see
    the log): move it away yourself before installing again.
  - Log: $LOG_DIR/insomnia.log
MSG
  exit 1
}

# Kong's Insomnia API client runs an executable named Insomnia too, so
# `pgrep -x Insomnia` finds it as well. A pid pgrep found is skipped only
# when `codesign --verify` passes it against API_CLIENT_REQUIREMENT: the
# code the process runs is signed with a certificate Apple issued (such as
# Developer ID), with the client's identifier and Kong's team in the leaf
# certificate. codesign checks that signature on the running code, so
# neither an argv[0] or path made to look like the client's nor a signature
# that only claims that identifier and team passes. Any other exit counts
# as this app: 3 when the requirement is not met (this app, ad hoc signed,
# is one), 1 for a process that is gone or a signature that does not
# verify, anything else, and no answer in time. A misread the other way
# could remove the recovery agent and the sudoers rule while the app has
# sleep disabled.
API_CLIENT_ID=com.insomnia.app
API_CLIENT_TEAM=FX44YY62GV
API_CLIENT_REQUIREMENT="anchor apple generic and identifier \"$API_CLIENT_ID\" and certificate leaf[subject.OU] = \"$API_CLIENT_TEAM\""
# The pids already reported as the API client, so each is named once.
API_CLIENT_SEEN=" "
# 0 when the process with this pid is the API client (said once per pid),
# 1 when it counts as this app.
api_client() { # pid
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  bounded "$CODESIGN" --verify "-R=$API_CLIENT_REQUIREMENT" "$1" || return 1
  if [[ "$API_CLIENT_SEEN" != *" $1 "* ]]; then
    echo "Ignoring pid $1: it is Kong's Insomnia API client ($API_CLIENT_ID, team $API_CLIENT_TEAM), not this app."
    API_CLIENT_SEEN+="$1 "
  fi
  return 0
}
# 0 when every pid pgrep printed ($1, one per line) is the API client, 1
# when any one counts as this app, and when none was checked.
only_api_client() { # pgrep-output
  local pid checked=0
  while IFS= read -r pid; do
    api_client "$pid" || return 1
    checked=1
  done <<< "$1"
  (( checked == 1 ))
}

# A pgrep that does not answer in time counts as "running": fail closed.
# Finding only the API client is finding none.
app_running() {
  local rc=0
  bounded "$PGREP" -x Insomnia || rc=$?
  if (( rc == 0 )) && only_api_client "$BOUNDED_OUTPUT"; then
    return 1
  fi
  # Only pgrep's explicit "no processes matched" (rc=1) means the app is
  # gone. Anything else, including a pgrep error, is unknown: fail closed.
  if (( rc == 1 )); then
    return 1
  fi
  if (( rc == 124 )); then
    echo "pgrep did not answer within ${CALL_TIMEOUT_SECONDS}s; treating Insomnia as running." >&2
  else
    echo "pgrep failed (exit $rc); treating Insomnia as running: we cannot tell whether it is still open." >&2
  fi
  return 0
}

BUNDLE_ID=com.kgarg.insomnia
APP_DIR="$("$DIRNAME" "$APP")"
PREVIOUS_APP="$APP_DIR/.Insomnia.app.previous"
# Scripts also ship independently. Identify a bundle on disk separately
# from any running process. Never traverse a linked bundle or metadata path.
owned_bundle() {
  local bundle="$1" info="$1/Contents/Info.plist" id
  [[ ! -L "$bundle" && -d "$bundle" && -O "$bundle" &&
     ! -L "$bundle/Contents" && -d "$bundle/Contents" && -O "$bundle/Contents" &&
     ! -L "$info" && -f "$info" && -O "$info" &&
     "$(/usr/bin/stat -f %l "$info")" == 1 ]] || return 1
  id="$("$PLUTIL" -extract CFBundleIdentifier raw -o - "$info" 2>/dev/null && printf .)" || return 1
  [[ "$id" == "$BUNDLE_ID"$'\n'. ]]
}

check_bundle_paths() {
  local path
  for path in "$APP" "$PREVIOUS_APP"; do
    if [[ -L "$path" || -e "$path" ]] && ! owned_bundle "$path"; then
      echo "Refusing to replace or remove an unrecognized or unsafe bundle at $path. Expected $BUNDLE_ID." >&2
      exit 1
    fi
  done
}

# A stopped installer may have left an unrelated file in its staging
# directory. Remove only recognized bundles and then an empty directory.
clean_stage() {
  local dir="$1" bundle
  [[ ! -L "$dir" && -d "$dir" && -O "$dir" ]] || return 0
  for bundle in "$dir/Insomnia.app" "$dir/Interrupted.app"; do
    if owned_bundle "$bundle"; then "$RM" -rf "$bundle"; fi
  done
  "$RMDIR" "$dir" 2>/dev/null || true
}

check_bundle_paths

# 1. Quit the app --------------------------------------------------------------
# Ask politely and wait. The app refuses to quit while it has unresolved
# recovery work, and that refusal must stand: no pkill, no force.
step "Quitting Insomnia"
if app_running; then
  osascript_rc=0
  bounded "$OSASCRIPT" -e 'tell application id "com.kgarg.insomnia" to quit' >/dev/null 2>&1 || osascript_rc=$?
  if (( osascript_rc == 124 || osascript_rc == 125 )); then
    echo "'osascript' quit did not finish within ${CALL_TIMEOUT_SECONDS}s (exit $osascript_rc); whether Insomnia exited is unknown. Nothing was removed; quit it from its menu and rerun." >&2
    exit 1
  fi
  for (( i = 0; i < QUIT_WAIT_SECONDS; i++ )); do
    app_running || break
    "$SLEEP" 1
  done
  if app_running; then
    echo "Insomnia is still running (it may be refusing to quit until its own recovery finishes)." >&2
    echo "Let it finish or quit it from its menu, then rerun. Nothing was removed." >&2
    exit 1
  fi
fi

# 2. Take the recovery lock and keep it to the end ---------------------------
step "Taking the recovery lock"
"$MKDIR" -p "$APP_SUPPORT"
# Never read or chmod an unrelated file through a hard link.
unsafe_regular() {
  [[ ! -L "$1" && -f "$1" && ( ! -O "$1" || "$(/usr/bin/stat -f %l "$1" 2>/dev/null)" != 1 ) ]]
}

# Never sweep candidates through a redirected or foreign directory.
check_agent_dirs() {
  local dir
  for dir in "$LAUNCH_AGENTS" "$LAUNCH_AGENTS/.$LABEL.staging"; do
    if [[ -L "$dir" || ( -e "$dir" && ( ! -d "$dir" || ! -O "$dir" ) ) ]]; then
      echo "Unsafe LaunchAgent directory: $dir" >&2
      exit 1
    fi
  done
}

owned_candidate() {
  local suffix="${1##*/}"
  suffix="${suffix#"$LABEL.candidate-"}"
  local pattern='^([0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}(\.plist)?|([0-9]+|[A-Za-z0-9]{6})\.plist)$'
  [[ "$suffix" =~ $pattern && ! -L "$1" && -f "$1" ]] && ! unsafe_regular "$1"
}

check_agent_dirs
if [[ -L "$APP_SUPPORT" || -L "$APP_SUPPORT/session.json" || -L "$APP_SUPPORT/state.json" ]] ||
   unsafe_regular "$APP_SUPPORT/session.json" || unsafe_regular "$APP_SUPPORT/state.json"; then
  echo "Refusing a symlink, multiple links or unexpected owner in the recovery files. Check the Insomnia support directory." >&2
  exit 1
fi
if [[ -L "$LOCK" || ( -e "$LOCK" && ( ! -f "$LOCK" || ! -O "$LOCK" || "$(/usr/bin/stat -f %l "$LOCK" 2>/dev/null)" != 1 ) ) ]]; then
  echo "Unsafe recovery lock. Nothing will be recovered through this path." >&2
  exit 1
fi
exec 9<>"$LOCK"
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
  echo "The recovery lock $LOCK is held by another process (a running backstop or the app)." >&2
  echo "Wait a minute and rerun. Nothing was removed." >&2
  exit 75
fi
# Exclude new GUI launches until the swap or removal is complete.
# The process checks below also cover older builds without the directory lock.
exec 8<"$APP_SUPPORT"
if ! "$LOCKF" -t 0 8 2>/dev/null; then
  echo "Insomnia is running or maintenance is already in progress. Quit it and rerun." >&2
  exit 75
fi
if app_running; then
  echo "Insomnia started again; quit it and rerun. Nothing was removed." >&2
  exit 1
fi

check_bundle_paths
# 3. Undo everything via a backstop that matches the installed app ----------
# The backstop inherits fd 9 and shares this lock instead of waiting on it.
# From a source checkout, the checkout's backstop.sh hands frozen entries
# that record microseconds to the installed app binary, and runs that binary
# only when the bundle's Info.plist declares InsomniaResumeFrozenVersion
# RESUME_FROZEN_VERSION (the same value as in backstop.sh; a test keeps the
# two in step). So the checkout's copy runs when the app declares that
# version. For incompatible versions prefer the verified sealed copy.
# Without a sealed copy the checkout can still restore legacy journals.
# Entries requiring an unavailable binary stay journaled and block removal.
# A writable Application Support script has no trusted integrity reference.
# Outside a checkout only the sealed copy is eligible. That
# copy runs only while the bundle's signature still verifies: its resource
# seal covers the script, so this is the check the LaunchAgent runs (without
# the pinned requirement, which this script does not have), and an edited
# copy is refused the same way.
step "Restoring the machine via backstop --force"
if [[ -e "$SCRIPT_DIR/backstop.sh" ]] && ! in_checkout; then
  echo "not running $SCRIPT_DIR/backstop.sh: $SCRIPT_DIR is not the scripts folder of a source checkout." >&2
fi
CHECKOUT_BACKSTOP=""
if in_checkout && [[ ! -L "$SCRIPT_DIR/backstop.sh" && -f "$SCRIPT_DIR/backstop.sh" ]]; then
  CHECKOUT_BACKSTOP="$SCRIPT_DIR/backstop.sh"
fi
installed_version=""
if [[ -f "$APP/Contents/Info.plist" ]]; then
  installed_version="$(extract "$APP/Contents/Info.plist" InsomniaResumeFrozenVersion || true)"
fi
if [[ -n "$CHECKOUT_BACKSTOP" ]] && { [[ "$installed_version" == "$RESUME_FROZEN_VERSION" ]] || [[ ! -f "$APP/Contents/Resources/backstop.sh" ]]; }; then
  BACKSTOP="$CHECKOUT_BACKSTOP"
elif [[ -f "$APP/Contents/Resources/backstop.sh" ]]; then
  if [[ -L "$APP/Contents/Resources" || -L "$APP/Contents/Resources/backstop.sh" ]]; then
    echo "Refusing a linked recovery script or Resources directory. Nothing was removed." >&2
    exit 1
  fi
  verify_rc=0
  bounded "$CODESIGN" --verify --strict "$APP" || verify_rc=$?
  if (( verify_rc == 124 )); then
    echo "'codesign --verify --strict $APP' did not answer within ${CALL_TIMEOUT_SECONDS}s, so the backstop.sh sealed in it was not run." >&2
    echo "Nothing was removed. Rerun once codesign answers, or run scripts/uninstall.sh from a checkout of the source: it runs its own backstop.sh when this app declares InsomniaResumeFrozenVersion $RESUME_FROZEN_VERSION." >&2
    exit 1
  elif (( verify_rc != 0 )); then
    echo "$APP does not pass 'codesign --verify --strict' (exit $verify_rc: ${BOUNDED_OUTPUT:-no detail}), so the backstop.sh sealed in it was not run." >&2
    echo "Nothing was removed. Reinstall and rerun, or run scripts/uninstall.sh from a checkout of the source: it runs its own backstop.sh when this app declares InsomniaResumeFrozenVersion $RESUME_FROZEN_VERSION." >&2
    exit 1
  fi
  echo "$APP verifies"
  BACKSTOP="$APP/Contents/Resources/backstop.sh"
elif in_checkout; then
  echo "no backstop.sh found in $SCRIPT_DIR or $APP/Contents/Resources; refusing writable legacy copies; nothing was removed" >&2
  exit 1
else
  echo "no backstop.sh sealed in $APP/Contents/Resources, and outside a source checkout this script runs no other copy; nothing was removed." >&2
  echo "Run scripts/uninstall.sh from a checkout of the source." >&2
  exit 1
fi
if [[ -n "$CHECKOUT_BACKSTOP" && "$BACKSTOP" != "$CHECKOUT_BACKSTOP" ]]; then
  echo "$APP does not declare InsomniaResumeFrozenVersion $RESUME_FROZEN_VERSION; using the backstop installed with it, $BACKSTOP"
fi
echo "using $BACKSTOP"
recovery_rc=0
bounded_recovery /bin/bash "$BACKSTOP" --force || recovery_rc=$?

# 4. Verify independently ------------------------------------------------------
step "Verifying the recovery journal"
problems=()
while IFS= read -r line; do
  [[ -n "$line" ]] && problems+=("$line")
done < <(journal_problems)
if (( recovery_rc != 0 )) && (( ${#problems[@]} == 0 )); then
  problems+=("backstop exited $recovery_rc; see $LOG_DIR/insomnia.log")
fi
if (( ${#problems[@]} > 0 )); then
  abort_incomplete "$recovery_rc" "${problems[@]}"
fi
echo "journal clean"
kept_brightness=()
while IFS= read -r line; do
  [[ -n "$line" ]] && kept_brightness+=("$line")
done < <(refused_brightness)
if (( ${#kept_brightness[@]} > 0 )); then
  echo "Not restored, and kept in $STATE:"
  for line in "${kept_brightness[@]}"; do echo "  - $line"; done
  echo "Insomnia's private-call guard refused that restore on this macOS, so nothing here can"
  echo "make it. Set the level with the brightness keys or Control Center. The file stays so a"
  echo "later Insomnia that can make the call restores it at launch."
fi
if app_running; then
  echo "Insomnia started again; quit it and rerun. Nothing was removed." >&2
  exit 1
fi

step "Checking App Nap settings of agent apps"
list_unrecorded_app_nap

# 5. Remove, still under the lock -------------------------------------------
# bootout first: it stops a running instance of the agent and drops queued
# runs, so nothing is left to reopen the journal once the files go. Then
# prove the job is really gone; if launchd still lists it, stop here with
# every recovery file intact.
if app_running; then
  echo "Insomnia started again during preference checks. Quit it and rerun. Nothing was removed." >&2
  exit 1
fi
check_bundle_paths
step "Removing LaunchAgent"
bootout_rc=0
# Boot out by service target, not by plist path: launchctl returns EIO for a
# missing or damaged plist even when the job is loaded, and that would leave
# no way to unload it. UID_NUM is checked against $ID -ru above.
bounded "$LAUNCHCTL" bootout "gui/$UID_NUM/$LABEL" || bootout_rc=$?
# `launchctl print` exits 113 only when the service is not loaded; 0 means
# still loaded and anything else means launchd could not be asked. 124 from
# either call means it did not answer within CALL_TIMEOUT_SECONDS.
print_rc=0
bounded "$LAUNCHCTL" print "gui/$UID_NUM/$LABEL" || print_rc=$?
if (( print_rc != 113 )); then
  if (( print_rc == 0 )); then
    echo "launchctl bootout exited $bootout_rc and $LABEL is still loaded in gui/$UID_NUM." >&2
  elif (( print_rc == 124 )); then
    echo "launchctl bootout exited $bootout_rc and 'launchctl print' did not answer within ${CALL_TIMEOUT_SECONDS}s; cannot tell whether $LABEL is still loaded." >&2
  else
    echo "launchctl bootout exited $bootout_rc and 'launchctl print' exited $print_rc; cannot tell whether $LABEL is still loaded." >&2
  fi
  echo "Nothing was removed. Run 'launchctl bootout gui/$UID_NUM/$LABEL' yourself, then rerun." >&2
  exit 1
fi
# Remove the app bundle before the recovery agent and sudoers rule. If this
# run is interrupted or sudoers removal fails, the app cannot be left behind
# with no agent to undo a session and no rule to let the agent undo it; the
# sudoers rule (and, until the next step, the plist) is still there instead.
if app_running; then
  echo "Insomnia may have restarted during agent removal. Keeping the bundle and rules." >&2
  if (( bootout_rc == 0 )) && [[ ! -L "$PLIST" && -f "$PLIST" && -O "$PLIST" ]] && ! unsafe_regular "$PLIST"; then
    bounded "$LAUNCHCTL" bootstrap "gui/$UID_NUM" "$PLIST" ||
      echo "Could not reload the recovery agent. Rerun the installer." >&2
  fi
  exit 1
fi
check_bundle_paths
step "Removing app bundle"
"$RM" -rf "$APP"
# install.sh's leftovers beside the bundle, by the exact names it gives them.
# An upgrade sets the previous bundle aside at .Insomnia.app.previous during
# its swap and assembles the new one in .Insomnia.app.staging.<pid>.<six
# letters and digits> (mktemp). The swap runs under the recovery lock, which
# this script holds, so a set-aside bundle belongs to a run that was stopped.
# kill -0 only asks whether the pid exists (it sends no signal); a reused pid
# is corroborated with ps, and a directory whose owner cannot be confirmed is
# kept rather than deleting a live install's staging area. Symlinks and any
# other name are left.
if owned_bundle "$PREVIOUS_APP"; then
  "$RM" -rf "$PREVIOUS_APP"
  echo "removed $PREVIOUS_APP, the previous bundle an interrupted install set aside"
fi
staging_owner_alive() { # pid
  local info
  "$KILL" -0 "$1" 2>/dev/null || return 1
  info="$("$PS" -o lstart=,command= -p "$1" 2>/dev/null)" || return 0
  [[ -n "$info" ]] || return 0
  if [[ "$info" == *install.sh* || "$info" == *Insomnia* ]]; then return 0; fi
  return 1
}
staging_re='^\.Insomnia\.app\.staging\.([0-9]+)\.[A-Za-z0-9]{6}$'
for dir in "$APP_DIR"/.Insomnia.app.staging.*; do
  [[ -d "$dir" && ! -L "$dir" ]] || continue
  [[ "${dir##*/}" =~ $staging_re ]] || continue
  owner="${BASH_REMATCH[1]}"
  if staging_owner_alive "$owner"; then
    echo "kept $dir: the install.sh run that made it (pid $owner) is still running or unconfirmed"
    continue
  fi
  clean_stage "$dir"
  if [[ ! -d "$dir" ]]; then echo "removed $dir, left by an install.sh run that is gone"; fi
done

step "Removing LaunchAgent plist"
"$RM" -f "$PLIST"
# Candidate plists install.sh and the app write before a load and rename
# into place after it: in the staging directory beside the plist, and in
# $LAUNCH_AGENTS itself for older builds. Only files with the label's
# candidate prefix, the same ones both of them sweep; the staging directory
# goes only once empty.
check_agent_dirs
CANDIDATE_DIR="$LAUNCH_AGENTS/.$LABEL.staging"
for candidate in "$CANDIDATE_DIR/$LABEL.candidate-"* "$LAUNCH_AGENTS/$LABEL.candidate-"*; do
  if owned_candidate "$candidate"; then "$RM" -f "$candidate"; fi
done
if [[ -d "$CANDIDATE_DIR" && ! -L "$CANDIDATE_DIR" ]]; then "$RMDIR" "$CANDIDATE_DIR" 2>/dev/null || true; fi

step "Removing $SUDOERS (requires your password)"
# Absence is conclusive only in a searchable directory. Otherwise let one
# bounded administrator call inspect, compare, remove and verify both paths.
# A failed authorization or a missing acknowledgement is never success.
REMOVE_RULES='
  set -eu
  uid="$1"
  current="$2"
  legacy="$3"
  dir=${current%/*}
  backup="$dir/.insomnia-$uid.migrating"
  [ -d "$dir" ] && [ -x "$dir" ] && [ ! -L "$dir" ] || exit 1
  expected() {
    echo "# Installed by Insomnia install.sh. Exactly four commands, nothing else."
    for args in "-a disablesleep 1" "-a disablesleep 0" "-b lowpowermode 1" "-b lowpowermode 0"; do
      echo "$1 ALL=(root) NOPASSWD: /usr/bin/pmset $args"
    done
  }
  remove_rule() (
    rule="$1"
    [ ! -L "$rule" ] || exit 1
    [ -e "$rule" ] || exit 0
    [ -f "$rule" ] && [ -O "$rule" ] && [ "$(/usr/bin/stat -f %l "$rule")" = 1 ] || exit 1
    principal="#$uid"
    if [ "$rule" != "$current" ]; then
      principal="$(/usr/bin/sed -n "2s/^\\([^ ]*\\) ALL=.*/\\1/p" "$rule")"
    fi
    expected "$principal" | /usr/bin/cmp -s - "$rule" || exit 1
    case "$principal" in
      "#"*) owner=${principal#*#}
            case "$owner" in ""|*[!0-9]*) exit 1 ;; esac ;;
      ""|[!A-Za-z_]*|*[!A-Za-z0-9_.-]*) exit 1 ;;
      *) owner="$(/usr/bin/id -u "$principal" 2>/dev/null)" || exit 1 ;;
    esac
    [ "$owner" = "$uid" ] || exit 0
    /bin/rm -f "$rule" || exit 1
    [ ! -e "$rule" ] && [ ! -L "$rule" ] || exit 1
  )
  failed=0
  for file in "$current" "$legacy" "$backup"; do
    remove_rule "$file" || { echo "Could not validate or remove $file"; failed=1; }
  done
  [ "$failed" = 0 ] || exit 1
  echo verified
'
rules_absent() {
  local dir="${SUDOERS%/*}"
  [[ ! -L "$dir" && ! -e "$dir/.insomnia-$UID_NUM.migrating" && ! -L "$dir/.insomnia-$UID_NUM.migrating" ]] || return 1
  # A clean machine can lack the entire rule directory. Walk up only
  # through missing components. An inaccessible parent needs sudo.
  while [[ ! -e "$dir" && ! -L "$dir" && "$dir" == */* && "$dir" != / ]]; do
    dir="${dir%/*}"
    [[ -n "$dir" ]] || dir=/
  done
  [[ -d "$dir" && -x "$dir" &&
     ! -e "$SUDOERS" && ! -L "$SUDOERS" &&
     ! -e "$LEGACY_SUDOERS" && ! -L "$LEGACY_SUDOERS" ]]
}
if ! rules_absent; then
  sudoers_rc=0
  bounded "$SUDO" /bin/sh -c "$REMOVE_RULES" sh "$UID_NUM" "$SUDOERS" "$LEGACY_SUDOERS" || sudoers_rc=$?
  if (( sudoers_rc != 0 )) || [[ "$BOUNDED_OUTPUT" != verified || -e "$SUDOERS" || -L "$SUDOERS" ]]; then
    if (( sudoers_rc == 125 )); then
      echo "sudoers removal did not finish within ${CALL_TIMEOUT_SECONDS}s and is still running as pid ${BOUNDED_PID:-?} after SIGTERM." >&2
    fi
    if [[ "$BOUNDED_OUTPUT" == *"Could not validate or remove $LEGACY_SUDOERS"* ]]; then
      echo "The legacy rule could not be verified. Inspect $LEGACY_SUDOERS." >&2
    fi
    echo "Uninstall incomplete. Could not verify removal of the grant for UID $UID_NUM in $SUDOERS or $LEGACY_SUDOERS (exit $sudoers_rc). Check the files and retry. No further files were removed." >&2
    exit 1
  fi
fi

# $APP_SUPPORT/backstop.sh below is the writable copy of older installs; the
# current one went with the bundle.
if (( PURGE == 1 )); then
  step "Purging Insomnia's files in $APP_SUPPORT and $LOG_DIR"
  remove_owned "$SESSION" "$APP_SUPPORT/config.json" "$APP_SUPPORT/backstop.sh" \
        "$APP_SUPPORT/unfinished-command.json"
  if [[ ! -L "$LOG_DIR" && -d "$LOG_DIR" && -O "$LOG_DIR" ]]; then
    remove_owned "$LOG_DIR/insomnia.log" "$LOG_DIR/insomnia.log.1" \
                 "$LOG_DIR/handoffs.log" "$LOG_DIR/handoffs.log.1"
    "$RMDIR" "$LOG_DIR" 2>/dev/null || echo "Kept $LOG_DIR: it still holds files Insomnia did not create."
  elif [[ -L "$LOG_DIR" || -e "$LOG_DIR" ]]; then
    echo "Kept $LOG_DIR: it is not an owned directory or is a symlink."
  fi
  (( ${#kept_brightness[@]} > 0 )) || remove_owned "$STATE"
  if [[ ! -e "$SESSION" && ! -L "$SESSION" && ! -L "$SESSION.retired" &&
        -d "$SESSION.retired" && -O "$SESSION.retired" ]]; then
    "$RMDIR" "$SESSION.retired" 2>/dev/null || echo "Kept nonempty or inaccessible retirement marker."
  fi
  collect_moved_aside
  if (( ${#MOVED_ASIDE[@]} > 0 )); then
    remove_owned "${MOVED_ASIDE[@]}"
  fi
  if (( ${#NOT_MOVED_ASIDE[@]} > 0 )); then
    for f in "${NOT_MOVED_ASIDE[@]}"; do
      echo "Left $f: it is named like a moved-aside session.json but is not a regular file, so purge does not remove it. Remove it yourself if you do not need it."
    done
  fi
  # Globs only locate candidates. Match the entire name before removal.
  LC_ALL=C
  token='[A-Za-z0-9]{6}'
  uuid='[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}'
  command_id='session-command\.[0-9]+(-[0-9]+)?'
  command_re="^$command_id\.(request(\.claimed\.[0-9]+|\.tmp-$uuid|\.taken)?|reply)$"
  reply_tmp_re="^\.$command_id\.reply\.tmp-$uuid$"
  lid_re="^(simulate-lid(\.claimed\.[0-9]+)?|\.simulate-lid\.tmp\.([0-9]+|$token))$"
  backstop_re="^\.backstop\.([0-9]+\.[0-9]+\.(pid|rc)|[0-9]+\.read|$token)$"
  state_re="^\.state\.json\.backstop(\.([0-9]+|$token)|-(boot|sleep)\.$token)$"
  for f in "$APP_SUPPORT"/simulate-lid* "$APP_SUPPORT"/.simulate-lid.tmp.* \
           "$APP_SUPPORT"/session-command.* "$APP_SUPPORT"/.session-command.*.reply.tmp-* \
           "$APP_SUPPORT"/.backstop.* "$APP_SUPPORT"/.state.json.backstop*; do
    name="${f##*/}"
    [[ "$name" =~ $command_re || "$name" =~ $reply_tmp_re || "$name" =~ $lid_re ||
       "$name" =~ $backstop_re || "$name" =~ $state_re ]] || continue
    remove_owned "$f"
  done
  resume_re='^\.backstop-resume\.[A-Za-z0-9]{6}$'
  for f in "$APP_SUPPORT"/.backstop-resume.*; do
    [[ -e "$f" || -L "$f" ]] || continue
    if [[ ! -L "$f" && -d "$f" && -O "$f" && "${f##*/}" =~ $resume_re ]]; then
      remove_owned "$f/in" "$f/out"
      "$RMDIR" "$f" 2>/dev/null || true
    elif [[ "${f##*/}" =~ ^\.backstop-resume\.[0-9]+$ ]]; then
      remove_owned "$f"
    fi
  done
  # The lock file itself is kept, even on purge: this process still holds
  # it, and anything that opened it a moment ago (a queued agent run, an app
  # launched after the check above) waits on this inode. Unlinking it would
  # let the next opener create a second lock nobody else sees. A leftover
  # empty lock file and its directory are the accepted cost.
  (( OWN_LAUNCH_AGENTS_DIR == 1 )) && { "$RMDIR" "$LAUNCH_AGENTS" 2>/dev/null || true; }
  echo "Kept $LOCK (the recovery lock is never unlinked; delete $APP_SUPPORT by hand if you want it gone)."
else
  # unfinished-command.json names a sudo pmset that held the recovery lock;
  # this run holds it now, so that command has exited.
  remove_owned "$APP_SUPPORT/backstop.sh" "$SESSION" "$APP_SUPPORT/unfinished-command.json"
  (( ${#kept_brightness[@]} > 0 )) || remove_owned "$STATE"
  echo "Kept $APP_SUPPORT/config.json and $LOG_DIR (use --purge to remove)."
  collect_moved_aside
  if (( ${#MOVED_ASIDE[@]} > 0 )); then
    echo "Kept ${#MOVED_ASIDE[@]} unreadable session/config file(s) moved aside in $APP_SUPPORT (use --purge to remove)."
  fi
  if (( ${#NOT_MOVED_ASIDE[@]} > 0 )); then
    for f in "${NOT_MOVED_ASIDE[@]}"; do
      echo "Kept $f: it is named like a moved-aside session/config file but is not a regular file, so purge does not remove it either. Remove it yourself if you do not need it."
    done
  fi
fi
(( ${#kept_brightness[@]} == 0 )) || echo "Kept $STATE: it holds the brightness listed above."

if (( remove_failures > 0 )); then
  echo "Done, except $remove_failures file(s) that could not be removed (named above)." >&2
  exit 1
fi
echo "Done."
