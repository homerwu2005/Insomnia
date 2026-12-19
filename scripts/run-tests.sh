#!/bin/bash
# Test tiers for Insomnia. No network, no release channel.
#
# Usage:
#   scripts/run-tests.sh fast
#   scripts/run-tests.sh ui
#   scripts/run-tests.sh integration
#   scripts/run-tests.sh slow
#   scripts/run-tests.sh all
#
# `fast`, `ui` and `integration` are the daily gates. `slow` holds the
# script/recovery tests that dominate runtime. `all` is the release gate and
# checks that the run left no real sleep-prevention state behind.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SWIFT=/usr/bin/swift
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR

FAST_FILTER='ConfigTests|SessionMathTests|FloorRulesTests|PmsetParsingTests|HardwarePortsParserTests|RecoveryLockTests|ReleaseCheckTests|BrandingTests|LocalInstallTests'
UI_FILTER='SettingsTests|MenuClickEventTests|OneClickStartTests|UIStatusTests|PopoverStyleTests|MinimalModeTests|CompactModeTests|EndSessionMenuTests|StatusMenuWarningTests|StatusMenuGeometryTests|LidCloseCopyTests'
INTEGRATION_FILTER='ReconcileTests|StillRunningCommandTests|RecoverySafetyTests|PrivilegedCommandLockTests|SleepCheckTests|LaunchdBackstopTests|StoreTests|SessionCommandTests'
SLOW_FILTER='RecoveryScriptTests|AppEncodedJournalScriptTests'

usage() { echo "usage: $0 fast|ui|integration|slow|all" >&2; }

hygiene() {
  local rc=0
  local state="$HOME/Library/Application Support/Insomnia/state.json"
  local session="$HOME/Library/Application Support/Insomnia/session.json"

  if [[ -e "$session" ]]; then
    echo "test hygiene: session.json still exists: $session" >&2
    rc=1
  fi
  if [[ -f "$state" ]]; then
    local sleep_held low_power
    sleep_held="$(/usr/bin/plutil -extract sleepDisabledByUs raw -o - "$state" 2>/dev/null || echo false)"
    low_power="$(/usr/bin/plutil -extract lowPowerSetByUs raw -o - "$state" 2>/dev/null || echo false)"
    if [[ "$sleep_held" != "false" ]]; then
      echo "test hygiene: state.json still has sleepDisabledByUs=$sleep_held" >&2
      rc=1
    fi
    if [[ "$low_power" != "false" ]]; then
      echo "test hygiene: state.json still has lowPowerSetByUs=$low_power" >&2
      rc=1
    fi
  fi
  local disabled
  disabled="$(/usr/bin/pmset -g custom 2>/dev/null | /usr/bin/grep -i 'disablesleep' | /usr/bin/grep -v 'disablesleep[[:space:]]*0' || true)"
  if [[ -n "$disabled" ]]; then
    echo "test hygiene: pmset still has disablesleep set:" >&2
    echo "$disabled" >&2
    rc=1
  fi
  return "$rc"
}

mode="${1:-}"
[[ -n "$mode" ]] || { usage; exit 2; }

cd "$ROOT"
case "$mode" in
  fast)
    "$SWIFT" build --disable-sandbox
    "$SWIFT" test --disable-sandbox --filter "$FAST_FILTER"
    ;;
  ui)
    "$SWIFT" test --disable-sandbox --filter "$UI_FILTER"
    ;;
  integration)
    "$SWIFT" test --disable-sandbox --filter "$INTEGRATION_FILTER"
    ;;
  slow)
    "$SWIFT" test --disable-sandbox --filter "$SLOW_FILTER"
    ;;
  all)
    "$SWIFT" test --disable-sandbox
    hygiene
    ;;
  *)
    usage
    exit 2
    ;;
esac
