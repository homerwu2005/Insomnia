#!/bin/bash
# Build Insomnia and assemble an ad-hoc signed Insomnia.app. install.sh runs
# this for a source install.
#
# Usage: scripts/build-app.sh [--force] --output DIR
#   Writes DIR/Insomnia.app, replacing a bundle already at that path. DIR is
#   created if needed. Prints the bundle path last. Refuses to replace a
#   bundle whose app is running unless --force is passed.
#
# The signature is always ad-hoc (`codesign --sign -`): local builds are
# ad-hoc signed and not notarized. It identifies only this build (its
# cdhash), and macOS can block the first launch until the user allows it.
# The bundle has no nested code, so there is no --deep; backstop.sh under
# Contents/Resources is sealed as a resource.
set -euo pipefail

# Fixed tool paths: never taken from PATH. Tests patch these lines in a
# private copy of the script.
SWIFT=/usr/bin/swift
CODESIGN=/usr/bin/codesign
PLUTIL=/usr/bin/plutil
RM=/bin/rm
MKDIR=/bin/mkdir
CP=/bin/cp
CHMOD=/bin/chmod
DIRNAME=/usr/bin/dirname
CAT=/bin/cat
GREP=/usr/bin/grep
SED=/usr/bin/sed
PGREP=/usr/bin/pgrep
GIT=/usr/bin/git

ROOT="$(cd "$("$DIRNAME" "${BASH_SOURCE[0]}")/.." && pwd)"

# SwiftUI's @State/FocusState macros are implemented by a plugin shipped with
# full Xcode's macOS SDK. The Command Line Tools Swift can compile the source
# but does not provide that plugin, so a build with xcode-select pointed at
# /Library/Developer/CommandLineTools fails with "plugin for module
# SwiftUIMacros not found". Use the full Xcode developer dir when it is
# installed, even when the active developer dir is the CLT. An explicit
# DEVELOPER_DIR that already has the plugin is left alone.
MACOS_SWIFTUI_MACROS="Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
XCODE_APP_DEVELOPER=/Applications/Xcode.app/Contents/Developer
active_developer="${DEVELOPER_DIR:-}"
if [[ -z "$active_developer" ]]; then
  active_developer="$(/usr/bin/xcode-select -p 2>/dev/null || true)"
fi
if [[ ! -f "$active_developer/$MACOS_SWIFTUI_MACROS" ]]; then
  if [[ ! -f "$XCODE_APP_DEVELOPER/$MACOS_SWIFTUI_MACROS" ]]; then
    echo "A full Xcode installation with SwiftUI macro plugins is required (not just Command Line Tools)." >&2
    echo "Install Xcode, or set DEVELOPER_DIR to a Developer directory containing $MACOS_SWIFTUI_MACROS." >&2
    exit 1
  fi
  export DEVELOPER_DIR="$XCODE_APP_DEVELOPER"
fi

usage() { echo "usage: $0 [--force] --output DIR" >&2; }
OUTPUT=""
FORCE=0
while (( $# )); do
  case "$1" in
    --output) [[ $# -ge 2 ]] || { usage; exit 2; }; OUTPUT="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done
[[ -n "$OUTPUT" ]] || { usage; exit 2; }
# Resolved now, before the build changes into the checkout: a relative
# --output means relative to the caller's directory, not to the checkout.
"$MKDIR" -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
APP="$OUTPUT/Insomnia.app"

step() { printf '\n==> %s\n' "$*"; }

# The version and build number are written into the bundle's Info.plist below.
# Defaults come from Package.swift (0.2.0 / 2), overridden by a `v<version>`
# git tag reachable from HEAD and by INSOMNIA_VERSION / INSOMNIA_BUILD_NUMBER.
manifest_version() {
  "$GREP" -m 1 '^let insomniaMarketingVersion = "' "$ROOT/Package.swift" 2>/dev/null | "$SED" -n 's/^.*= "\([^"]*\)".*$/\1/p' || true
}
manifest_build() {
  "$GREP" -m 1 '^let insomniaBuildNumber = ' "$ROOT/Package.swift" 2>/dev/null | "$SED" -n 's/^.*= \([0-9][0-9]*\).*$/\1/p' || true
}
VERSION="${INSOMNIA_VERSION:-$(manifest_version)}"
VERSION="${VERSION:-0.2.0}"
BUILD_NUMBER="${INSOMNIA_BUILD_NUMBER:-$(manifest_build)}"
BUILD_NUMBER="${BUILD_NUMBER:-2}"
desc=""
if desc="$("$GIT" -C "$ROOT" describe --tags --match 'v[0-9]*' --long 2>/dev/null)"; then
  if [[ -z "${INSOMNIA_VERSION:-}" ]]; then
    tag="${desc%-*}"; tag="${tag#v}"
    if [[ "$tag" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then VERSION="$tag"; fi
  fi
  if [[ -z "${INSOMNIA_BUILD_NUMBER:-}" && "$desc" =~ -([0-9]+)-g[0-9a-f]+$ ]]; then
    BUILD_NUMBER="${BASH_REMATCH[1]}"
  fi
fi
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}([-.][A-Za-z0-9]+)*$ ]]; then
  echo "invalid version '$VERSION' (set INSOMNIA_VERSION to a version like 0.2.0)" >&2
  exit 2
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "invalid build number '$BUILD_NUMBER' (set INSOMNIA_BUILD_NUMBER to a number)" >&2
  exit 2
fi

# Never rm -rf a bundle that is currently launched from this output path:
# replacing the executable under a running app breaks its signature/resume
# check and can leave the app's backstop pinning a different build.
if (( ! FORCE )) && [[ -x "$APP/Contents/MacOS/Insomnia" ]]; then
  # pgrep -f takes an extended regular expression, so a path with regex
  # metacharacters must be escaped. An error exit (2) is not "not running".
  app_pattern="$("$SED" -e 's/[.[\*^$()+?{|\\]/\\&/g' -e 's/]/\\]/g' <<< "$APP/Contents/MacOS/Insomnia")"
  pgrep_rc=0
  "$PGREP" -f "$app_pattern" >/dev/null 2>&1 || pgrep_rc=$?
  if (( pgrep_rc == 0 )); then
    echo "Refusing to replace $APP: an Insomnia process is running from this bundle. Quit it first, or pass --force to build-app.sh." >&2
    exit 1
  elif (( pgrep_rc != 1 )); then
    echo "Could not determine whether Insomnia is running from $APP (pgrep exit $pgrep_rc); refusing to replace it. Quit it first, or pass --force." >&2
    exit 1
  fi
fi

# The Swift that wrote a .swiftinterface, from its first header line.
interface_compiler() {
  local line
  line="$("$GREP" -m 1 '^// swift-compiler-version: ' "$1" 2>/dev/null)" || return 0
  printf '%s\n' "${line#// swift-compiler-version: }"
}

# SwiftPM's PackageDescription and PackagePlugin interfaces that an older
# Swift wrote, one path per line: a .private.swiftinterface whose writer is
# not the writer of the .swiftinterface beside it. An update of the Command
# Line Tools or Xcode that does not delete files its new version no longer
# ships leaves them there, and the compiler reads a .private.swiftinterface
# first, so Package.swift is compiled against the old API. Looked up only
# after a failed build, in the toolchain this script's swift reports.
stale_package_interfaces() {
  local resources f
  resources="$("$SWIFT" -print-target-info 2>/dev/null | "$SED" -n 's|^ *"runtimeResourcePath": "\(.*\)",*$|\1|p')" || return 0
  [[ -n "$resources" ]] || return 0
  for f in "$resources"/pm/*/*.swiftmodule/*.private.swiftinterface; do
    [[ -f "$f" && -f "${f%.private.swiftinterface}.swiftinterface" ]] || continue
    if [[ "$(interface_compiler "$f")" != "$(interface_compiler "${f%.private.swiftinterface}.swiftinterface")" ]]; then
      printf '%s\n' "$f"
    fi
  done
}

# 1. Build -------------------------------------------------------------------
step "Building (release)"
cd "$ROOT"
# INSOMNIA_LID_SIMULATION=1 compiles the scripts/simulate-lid.sh file trigger
# (LidSimulation.swift) into this release build, for release validation on
# a machine whose lid stays open (install.sh passes it through from its own
# environment). A normal build has no watcher: nothing reads the trigger
# file. Such a build says so in the log at launch, in the status menu and in
# Settings. The release workflow never sets it.
BUILD_FLAGS=()
if [[ "${INSOMNIA_LID_SIMULATION:-}" == 1 ]]; then
  BUILD_FLAGS+=(-Xswiftc -DINSOMNIA_LID_SIMULATION)
  echo "lid simulation compiled in (INSOMNIA_LID_SIMULATION=1): scripts/simulate-lid.sh will drive the lid actions during sessions"
fi
# ${arr[@]+"${arr[@]}"}: an empty array expands to nothing under set -u on
# the bash 3.2 that ships with macOS.
build_rc=0
"$SWIFT" build -c release ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} || build_rc=$?
if (( build_rc != 0 )); then
  stale="$(stale_package_interfaces)"
  if [[ -n "$stale" ]]; then
    listed="" remove=""
    while IFS= read -r f; do
      listed+="  $f"$'\n'"    written by $(interface_compiler "$f")"$'\n'
      remove+=" $(printf '%q' "$f")"
    done <<< "$stale"
    "$CAT" >&2 <<STALE

The build failed. The Swift toolchain it used also holds package interfaces
written by an older Swift than the ones beside them:
$listed
Swift reads a .private.swiftinterface before the .swiftinterface beside it, so
Package.swift is compiled against that older PackageDescription. An error above
such as "reference to member 'v26' cannot be resolved" or "has no member
'swiftLanguageMode'" comes from them. An update of the Command Line Tools or
Xcode that did not delete the previous version's files leaves them behind.
Delete them (or reinstall the Command Line Tools or Xcode), then rerun:
  sudo rm$remove
STALE
  fi
  exit "$build_rc"
fi
BIN="$("$SWIFT" build -c release ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} --show-bin-path)/Insomnia"
[[ -x "$BIN" ]] || { echo "binary not found at $BIN" >&2; exit 1; }

# 2. Bundle ------------------------------------------------------------------
step "Assembling $APP (version $VERSION, build $BUILD_NUMBER)"
"$RM" -rf "$APP"
"$MKDIR" -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
"$CP" "$BIN" "$APP/Contents/MacOS/Insomnia"
"$CP" "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
"$PLUTIL" -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
"$PLUTIL" -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"
"$CP" "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# backstop.sh goes into the bundle before it is signed, so the signature's
# resource seal covers it. The LaunchAgent install.sh writes verifies the
# bundle and only then runs this copy; an edited script fails that check.
"$CP" "$ROOT/scripts/backstop.sh" "$APP/Contents/Resources/backstop.sh"
"$CHMOD" 755 "$APP/Contents/Resources/backstop.sh"
"$PLUTIL" -lint "$APP/Contents/Info.plist" >/dev/null

# 3. Sign --------------------------------------------------------------------
step "Signing ad-hoc (this build is identified only by its cdhash)"
"$CODESIGN" --force --sign - "$APP"
"$CODESIGN" --verify --strict "$APP"
"$CODESIGN" -dvv "$APP" 2>&1 | "$GREP" -E '^(Identifier|Signature|Authority|TeamIdentifier|CDHash)=' || true
echo "$APP"
