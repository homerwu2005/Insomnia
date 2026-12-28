#!/bin/bash
# Test tiers for Insomnia. No network, no release channel.
#
# Usage:
#   scripts/run-tests.sh core
#   scripts/run-tests.sh ui
#   scripts/run-tests.sh session
#   scripts/run-tests.sh scripts
#   scripts/run-tests.sh full
#
# `core`, `ui` and `session` are the daily gates. `scripts` holds the
# shell/recovery tests that dominate runtime. `full` is the release gate and
# checks that the run left no real sleep-prevention state behind.
set -euo pipefail

DIRNAME=/usr/bin/dirname
SCRIPT_DIR="$(cd "$("$DIRNAME" "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SWIFT=/usr/bin/swift
SLEEP=/bin/sleep
LS=/bin/ls
SORT=/usr/bin/sort
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR

CORE_FILTER='^InsomniaTests\.AppNapTests($|/)|^InsomniaTests\.AppServicesBatteryTests($|/)|^InsomniaTests\.BrandingTests($|/)|^InsomniaTests\.BrightnessSamplerTests($|/)|^InsomniaTests\.BrowserThrottleTests($|/)|^InsomniaTests\.CommandCancellationTests($|/)|^InsomniaTests\.ConfigLoadTests($|/)|^InsomniaTests\.ConfigTests($|/)|^InsomniaTests\.DeadlineTimerTests($|/)|^InsomniaTests\.DisplayPowerTests($|/)|^InsomniaTests\.DisplaySleepTests($|/)|^InsomniaTests\.FloorRuleDriverTests($|/)|^InsomniaTests\.FloorRulesTests($|/)|^InsomniaTests\.FreezerTests($|/)|^InsomniaTests\.HandoffsLogPermissionTests($|/)|^InsomniaTests\.LidObserverTests($|/)|^InsomniaTests\.LidSimulationGateTests($|/)|^InsomniaTests\.LocalInstallTests($|/)|^InsomniaTests\.LogPrivacyTests($|/)|^InsomniaTests\.LoginItemTests($|/)|^InsomniaTests\.MinimalConfigTests($|/)|^InsomniaTests\.NetworkMonitorTests($|/)|^InsomniaTests\.OwnerOnlyTests($|/)|^InsomniaTests\.PackagingTests($|/)|^InsomniaTests\.PmsetParsingTests($|/)|^InsomniaTests\.PowerMonitorTests($|/)|^InsomniaTests\.PrivateDisplayGuardTests($|/)|^InsomniaTests\.ProcessExitTests($|/)|^InsomniaTests\.ProcessIdentityTests($|/)|^InsomniaTests\.RecoveryLockTests($|/)|^InsomniaTests\.ScreenAwakeTests($|/)|^InsomniaTests\.ScreenLockTests($|/)|^InsomniaTests\.SessionMathTests($|/)|^InsomniaTests\.SessionScreenAwakeTests($|/)|^InsomniaTests\.ShellTimeoutTests($|/)|^InsomniaTests\.SleepGuardReadBackTests($|/)|^InsomniaTests\.StoreTests($|/)|^InsomniaTests\.TestFilterHygieneTests($|/)|^InsomniaTests\.TimeChangeTests($|/)'
UI_FILTER='^InsomniaTests\.SettingsTests($|/)|^InsomniaTests\.MenuClickEventTests($|/)|^InsomniaTests\.UIStatusTests($|/)|^InsomniaTests\.MenuBarCountdownOptionTests($|/)|^InsomniaTests\.StatusMenuWarningTests($|/)|^InsomniaTests\.StatusMenuGeometryTests($|/)|^InsomniaTests\.LidCloseCopyTests($|/)|^InsomniaTests\.WorkdayWaitingIconTests($|/)|^InsomniaTests\.UndoClearFailureTests($|/)|^InsomniaTests\.UIFeedbackTests($|/)|^InsomniaTests\.TestStatusItemTests($|/)'
SESSION_FILTER='^InsomniaTests\.ReconcileTests($|/)|^InsomniaTests\.ReconcileLidGatingTests($|/)|^InsomniaTests\.StillRunningCommandTests($|/)|^InsomniaTests\.RecoverySafetyTests($|/)|^InsomniaTests\.PrivilegedCommandLockTests($|/)|^InsomniaTests\.SleepCheckTests($|/)|^InsomniaTests\.LaunchdBackstopTests($|/)|^InsomniaTests\.SessionCommandTests($|/)|^InsomniaTests\.SessionManagerCleanupTests($|/)|^InsomniaTests\.ResumeFrozenCommandTests($|/)|^InsomniaTests\.LidActionsTests($|/)|^InsomniaTests\.LidSimulationTests($|/)|^InsomniaTests\.KeyboardBrightnessRestoreTests($|/)|^InsomniaTests\.IntegrationWiringTests($|/)|^InsomniaTests\.AgentModeExitInANewBootTests($|/)|^InsomniaTests\.WorkdayRaceTests($|/)|^InsomniaTests\.ClosedLidSleepTests($|/)|^InsomniaTests\.ClosedDisplayModeTests($|/)|^InsomniaTests\.OwedKeptClearQuitTests($|/)|^InsomniaTests\.EarlierBootLowPowerClaimTests($|/)|^InsomniaTests\.RefusedDarkeningTests($|/)'
SCRIPTS_FILTER='^InsomniaTests\.RecoveryScriptTests($|/)|^InsomniaTests\.LogRecoveryScriptTests($|/)|^InsomniaTests\.AppEncodedJournalScriptTests($|/)|^InsomniaTests\.LidSimulationGateScriptTests($|/)'

usage() { echo "usage: $0 core|ui|session|scripts|full" >&2; }

app_support_dir() {
  if [[ -n "${INSOMNIA_HOME:-}" ]]; then
    printf '%s\n' "$INSOMNIA_HOME"
  else
    printf '%s\n' "$HOME/Library/Application Support/Insomnia"
  fi
}

# Decode with the same model as the app. A missing file is clean. An
# unreadable file must never look like a pair of absent optional keys.
STATE_MODEL="$ROOT/Sources/Insomnia/Model/RuntimeState.swift"
journal_flags() {
  local dir="$1" state="$1/state.json" flags
  if [[ -L "$dir" || ( -e "$dir" && ( ! -d "$dir" || ! -x "$dir" ) ) ]]; then
    echo "test hygiene: unsafe or inaccessible support directory" >&2
    return 1
  fi
  if [[ ! -e "$state" && ! -L "$state" ]]; then
    echo 'false|false|false'
    return
  fi
  if ! flags="$(/bin/cat "$STATE_MODEL" - <<'SWIFT' | /usr/bin/swift - "$state"
import Darwin

func flags(_ path: String) throws -> String {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    let limit = 1 << 20
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= limit else {
        throw POSIXError(.EINVAL)
    }
    var data = Data()
    while let bytes = try handle.read(upToCount: limit + 1 - data.count), !bytes.isEmpty {
        data.append(bytes)
        guard data.count <= limit else { throw POSIXError(.EFBIG) }
    }
    let state = try JSONDecoder().decode(RuntimeState.self, from: data)
    try RecoveryJSON.checkKeys(data, fields: RuntimeState.recoveryFields)
    return "\(state.sleepDisabledByUs)|\(state.lowPowerSetByUs)|\(state.isDirty)"
}
do { print(try flags(CommandLine.arguments[1])) } catch { exit(1) }
SWIFT
  )" || [[ ! "$flags" =~ ^(true|false)\|(true|false)\|(true|false)$ ]]; then
    echo "test hygiene: state.json is unreadable, unsafe or malformed" >&2
    return 1
  fi
  echo "$flags"
}

pmset_disablesleep_lines() {
  # SleepGuard reads the global SleepDisabled line from `pmset -g`;
  # `pmset -g custom` can omit it when the bit is set outside a power-source
  # setting. Match what the app itself considers sleep prevention.
  /usr/bin/pmset -g 2>/dev/null | /usr/bin/awk '
    $1 == "SleepDisabled" { value = $2; exit }
    END {
      if (value !~ /^[01]$/) exit 1
      if (value == "1") print "SleepDisabled 1"
    }'
}

pmset_lowpower_state() {
  # Match SleepGuard: the first explicit battery lowpowermode wins over
  # powermode. A failed query or an unsupported value cannot prove "off".
  local output
  if ! output="$(/usr/bin/pmset -g custom 2>/dev/null)"; then
    echo unknown
    return
  fi
  /usr/bin/awk '
    /:[[:space:]]*$/ { battery = ($0 ~ /^[[:space:]]*Battery Power:[[:space:]]*$/); next }
    !battery { next }
    $1 == "lowpowermode" { value = $2; exit }
    $1 == "powermode" && !seen { seen = 1; value = $2 }
    END { print (value ~ /^1$/ ? "on" : (value ~ /^0$/ ? "off" : "unknown")) }
  ' <<< "$output"
}

# session.json exists | sleepDisabledByUs | lowPowerSetByUs | journal dirty | pmset disablesleep non-zero | pmset low power state
hygiene_snapshot() {
  local dir="$1" session_exists=false flags pmset_held=false pmset_low disabled
  if [[ -e "$dir/session.json" || -L "$dir/session.json" ]]; then
    session_exists=true
  fi
  flags="$(journal_flags "$dir")" || return 1
  if ! disabled="$(pmset_disablesleep_lines)"; then
    echo "test hygiene: cannot read sleep prevention state" >&2
    return 1
  fi
  if [[ -n "$disabled" ]]; then pmset_held=true; fi
  pmset_low="$(pmset_lowpower_state)"
  printf '%s|%s|%s|%s\n' "$session_exists" "$flags" "$pmset_held" "$pmset_low"
}

snapshot_has_active_sleep_prevention() {
  local snapshot="$1"
  local session_exists sleep_held low_power dirty pmset_held pmset_low
  IFS='|' read -r session_exists sleep_held low_power dirty pmset_held pmset_low <<< "$snapshot"
  # A stale session.json alone is not active sleep prevention and should fail
  # hygiene like any other leftover test state.
  [[ "$sleep_held" != false || "$low_power" != false || "$pmset_held" == true ]]
}

# Sorted names of the real app-support directory's top-level entries, so an
# active session can still be checked for files a test left behind.
dir_entries() {
  local dir="$1"
  if [[ -d "$dir" ]]; then
    LC_ALL=C "$LS" -A "$dir" 2>/dev/null | LC_ALL=C "$SORT"
  fi
}

# Check session.json and state.json in one app-support directory.
hygiene() {
  local dir="${1:-$(app_support_dir)}"
  local rc=0
  local session="$dir/session.json"

  if [[ -e "$session" || -L "$session" ]]; then
    echo "test hygiene: session.json still exists: $session" >&2
    rc=1
  fi
  local flags
  flags="$(journal_flags "$dir")" || return 1
  if [[ "$flags" != 'false|false|false' ]]; then
    echo "test hygiene: state.json still contains pending recovery entries" >&2
    rc=1
  fi
  return "$rc"
}

hygiene_pmset() {
  local rc=0 disabled
  if ! disabled="$(pmset_disablesleep_lines)"; then
    echo "test hygiene: could not read pmset state ('pmset -g' failed or returned no usable SleepDisabled value)" >&2
    return 1
  fi
  if [[ -n "$disabled" ]]; then
    echo "test hygiene: pmset still has disablesleep set:" >&2
    echo "$disabled" >&2
    rc=1
  fi
  return "$rc"
}

run_full() {
  local real_support="$HOME/Library/Application Support/Insomnia"
  local before after entries_before entries_after
  before="$(hygiene_snapshot "$real_support")"
  entries_before="$(dir_entries "$real_support")"

  local test_rc=0
  "$SWIFT" test --disable-sandbox || test_rc=$?

  after="$(hygiene_snapshot "$real_support")"
  # User-selected Low Power Mode is independent of Insomnia ownership.
  # Compare it even for an active session and never skip directory checks
  # solely because the user already had it on.
  if [[ "${before##*|}" == unknown || "${after##*|}" == unknown ]]; then
    echo "test hygiene: could not determine battery Low Power Mode" >&2
    test_rc=1
  elif [[ "${before##*|}" != "${after##*|}" ]]; then
    echo "test hygiene: battery Low Power Mode changed during the test run" >&2
    test_rc=1
  fi

  if [[ -n "${INSOMNIA_HOME:-}" ]]; then
    # Fixtures live in INSOMNIA_HOME; check that path, not the real ~/Library.
    hygiene "$INSOMNIA_HOME"
    # The tests must not touch the real user's sleep-prevention state or
    # session/journal even when their fixtures live in INSOMNIA_HOME.
    if [[ "$before" != "$after" ]]; then
      echo "test hygiene: INSOMNIA_HOME run changed the real user's sleep-prevention state" >&2
      echo "  before: $before" >&2
      echo "  after:  $after" >&2
      return 1
    fi
    # Only inspect real pmset when the user had no active sleep prevention.
    if ! snapshot_has_active_sleep_prevention "$before"; then
      hygiene_pmset
    fi
  elif snapshot_has_active_sleep_prevention "$before"; then
    # An active session's session.json and state.json are expected, but the
    # run must not leave any new files in the real support directory either.
    entries_after="$(dir_entries "$real_support")"
    if [[ "$before" == "$after" && "$entries_before" == "$entries_after" ]]; then
      echo "test hygiene: skipped real-state check; pre-existing active sleep prevention and real directory entries unchanged ($before)"
      return "$test_rc"
    fi
    if [[ "$before" != "$after" ]]; then
      echo "test hygiene: real user sleep-prevention state changed during the test run" >&2
      echo "  before: $before" >&2
      echo "  after:  $after" >&2
    fi
    if [[ "$entries_before" != "$entries_after" ]]; then
      echo "test hygiene: real user support directory entries changed during the test run" >&2
      echo "  before: ${entries_before//$'\n'/ }" >&2
      echo "  after:  ${entries_after//$'\n'/ }" >&2
    fi
    return 1
  else
    hygiene "$real_support"
    hygiene_pmset
  fi
  return "$test_rc"
}

mode="${1:-}"
[[ -n "$mode" ]] || { usage; exit 2; }

cd "$ROOT"
case "$mode" in
  core)
    "$SWIFT" build --disable-sandbox
    "$SWIFT" test --disable-sandbox --filter "$CORE_FILTER"
    ;;
  ui)
    "$SWIFT" test --disable-sandbox --filter "$UI_FILTER"
    ;;
  session)
    "$SWIFT" test --disable-sandbox --filter "$SESSION_FILTER"
    ;;
  scripts)
    "$SWIFT" test --disable-sandbox --filter "$SCRIPTS_FILTER"
    ;;
  full)
    run_full
    ;;
  *)
    usage
    exit 2
    ;;
esac
