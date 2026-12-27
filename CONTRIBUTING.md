# Contributing

Insomnia is a native Swift macOS app. Build and test it locally on macOS 26
with an Xcode toolchain that supports the package's Swift 6.2 tools version:

```bash
swift build
swift test
bash -n scripts/*.sh
```

There are no hosted CI jobs. Run the checks yourself before sharing a change,
and add regression tests for changed behavior. Simulate network path changes
with synthetic events. Tests must never access Keychain passwords.

Use injected system dependencies and temporary journals for automated tests.
The test bundle links the InsomniaTestHome target (Tests/InsomniaTestHome),
whose constructor points `INSOMNIA_HOME` at a throwaway directory when the
bundle loads, before XCTest runs anything and whatever `--filter` is used,
so no test writes to the real ~/Library/Logs or ~/Library/Application
Support. TestIsolationTests fails if INSOMNIA_HOME is unset or missing, or
if any path the app resolves, such as the log a default-argument line goes
to, falls outside it or inside the real ~/Library.
Do not execute installation, uninstallation, power-setting changes, process
freezing, or network switching against a working machine as part of the test
suite. Never embed credentials or personal SSIDs in fixtures or logs.

The shipped install, uninstall and recovery scripts refuse relocated paths,
even with the harness marker. Recovery tests enable relocation only in
private script copies with the system tools and paths replaced.

`scripts/run-tests.sh full` compares battery Low Power Mode before and after
testing. It accepts a pre-existing setting that stays on and still checks
for stale sessions. A changed setting, failed query or unrecognized battery
mode fails verification. The first `SleepDisabled` field in `pmset -g`
must explicitly read 0 or 1. Missing or invalid values fail verification.
The checks also run after a test failure.
The gate reads existing journals with the app's `RuntimeState` decoder.
A missing file is clean. Unreadable, unsafe, oversized or malformed files
fail the check. A clean test run must leave no pending recovery entries.
An already active session is checked against its pre-test state.

For lifecycle changes, test suspension at asynchronous boundaries, shutdown
during in-flight work, failed restoration, persistence failures, and recovery
after interruption. Assert observable settings and journal consistency, not
only that a mock method was called.

Automated checks are not a safety certification. Behavior that changes sleep,
recovery, lid handling, displays, audio or the installer still needs a
supervised real-Mac check on a stable, ventilated surface, with recoverable
work and no unsaved documents open. Never stress or heat a machine in a bag.
Record the exact revision, macOS and hardware versions, the observed result,
and any limitations that remain.

A useful real-Mac report contains:

- `git rev-parse HEAD` and `git status --short` (the latter should print
  nothing) for the revision you installed with `./scripts/install.sh`;
- `sw_vers`, `sysctl -n hw.model` and
  `sysctl -n machdep.cpu.brand_string`;
- the exact steps and times for each check, with pass or fail;
- the relevant lines of `~/Library/Logs/Insomnia/insomnia.log`;
- pmset samples from a sampler started before the check and left running:

  ```sh
  while :; do date '+%T'; pmset -g | grep SleepDisabled; pmset -g custom | sed -n '/Battery Power/,/AC Power/p' | grep -E 'powermode|lowpowermode'; sleep 5; done | tee -a ~/insomnia-samples.txt
  ```

- `pmset -g log | grep -E ' (Sleep|Wake|DarkWake) '` for that time window,
  which shows whether the Mac slept;
- anything you could not run, and why.

Put long logs in a gist and link them. Work with the Mac present while the
check runs.

The app icon is the menu bar's open eye on a charcoal tile.
[AppIconArtwork](Sources/Insomnia/UI/AppIconArtwork.swift) draws it from the
same [vector geometry](Sources/Insomnia/UI/EyeMarkGeometry.swift) as the menu
bar's closed eye, which opens while a session runs. After changing the
artwork, run `./scripts/generate-app-icon.sh`. It regenerates the packaged PNG
and ICNS assets and the README's SVG offline, with Xcode's swiftc and
iconutil.
