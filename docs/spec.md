# Insomnia — keep the Mac awake and working with the lid closed

These are design notes, not a certification. The
[README](../README.md) describes supported use and recovery limits, and
[Contributing](../CONTRIBUTING.md) lists the real-Mac checks to run for a
change. Historical model sketches and UI proposals below are not exhaustive
descriptions of the current code.

## Purpose

Insomnia is a menu bar app for timed awake sessions on a MacBook, used on a
stable, well-ventilated surface. It must not be used to keep a Mac awake in a
closed bag. Its design goals are to:

1. Prevent lid-close sleep for a fixed, user-chosen duration. Never a toggle.
2. Reduce battery waste while the lid is closed without slowing the agents.
3. Report network outages and recovery during active sessions.
4. Journal changes and support recovery after interruption, while reporting
   incomplete restoration rather than promising unconditional success.

## Non-goals

- Not a kernel extension, not a signed privileged helper, not a notarized
  download. Built from source, ad-hoc signed, installed by a script.
- Does not restart agents or send keystrokes to terminals.
- Does not touch sleep behaviour outside an active session.
- Prefer OS events for live observations; recovery retries and countdown redraws
  require bounded recurring work.

## Platform

- macOS 26 on Apple Silicon (built and tested on MacBook Pro M5).
- Swift 6, SwiftUI content hosted in a custom `NSStatusItem`, Swift Package.
  No Xcode project.
- `build-app.sh` assembles a minimal `Insomnia.app` bundle (`LSUIElement =
  true`, no Dock icon) with `backstop.sh` sealed under `Contents/Resources`
  and signs it ad-hoc.
  `install.sh` builds and installs that checkout to `~/Applications`. Builds
  are ad-hoc signed and arm64 only. `install.sh` and `uninstall.sh` take
  sibling scripts (`build-app.sh`, `backstop.sh`) only from a source
  checkout's `scripts/` folder, with `Package.swift` one level up, and never
  from a folder above their own or any other directory someone may have
  prepared. Anywhere else, `install.sh` stops and runs no `build-app.sh` it
  finds, and `uninstall.sh` runs only the verified
  bundle's sealed `backstop.sh`, or stops when the bundle has none. The
  staged copy of the bundle loses group and other write permission and
  every ACL before it is verified and installed (neither is part of the
  signature); extended attributes, the quarantine flag among them, stay.

## Core model

The recovery agent starts the app's headless `--backstop` command only when
the bundle advertises that command in `InsomniaBackstopCommand` and its
pinned requirement consists entirely of cdhash clauses, and a bounded
`csrutil status` call reports SIP enabled. `SpawnConstraint`
lets launchd enforce those hashes before any app code executes; the command
then runs the existing full-bundle verifier before the sealed script. Both
the installer and `arm()` use the external shell verifier for older bundles
or other requirement formats, or disabled, custom or unreadable SIP status,
including a `swift run` build targeting an
older installed app. The executable name comes from `CFBundleExecutable`.
The native bundle path gives Background Task Management the app identity;
`AssociatedBundleIdentifiers` also names the app, but is not proof of
attribution for ad-hoc signatures with no Team ID. Appearance still needs
the real-Mac check, and no Developer ID identity is implied.

```
Session {
  id:          UUID?         // absent on legacy sessions
  sleepClaim:  Bool?         // true on committed starts with an id
  startedAt:   Date
  endsAt:      Date
  extensions:  []            // empty on disk for recovery agent compatibility
}

RuntimeState {                // everything Insomnia changed and must undo
  sleepDisabledByUs:  Bool
  sleepRestorePendingVerification: Bool // optional on disk, defaults to false
  lidSessionID: String?          // session UUID for the handled lid state
  lidClosedByDisplayLoss: Bool? // absent when open, false for hinge, true for display loss
  lowPowerSetByUs:    Bool
  frozenProcesses:    [{pid, startedAt, startedAtMicros, bootSession}]
  savedAudioOutputs:  [{deviceUID, name?, volume, noVolume?, muted, saveID?}]  // each output device a lid close muted, with what it had; saveID is a UUID drawn for each save; empty when mute is off or every device is restored
  savedOutputVolume:  Float?  // legacy: an earlier build's entry, restored on the default output; never written now
  savedMuted:         Bool?   // legacy, the same
  savedDisplayBrightness:  Float?  // nil when darkening is off or lid is open
  savedKeyboardBrightness: Float?  // nil when there is no backlight, too
  displayRestoreRefused:   Bool    // written only when true: the guard refused this restore; see section 4
  keyboardRestoreRefused:  Bool    // the same for the keyboard backlight
  displayRestoredUnderLowPower: Float?  // restored on open under our Low Power Mode; written again when it ends
  keptDisplayUnderLowPower:     Float?   // the kept (refused) display entry our Low Power Mode was on over; see section 4
  keptDisplayUnderLowPowerBoot: String?  // kern.bootsessionuuid of the boot that record was written in, or that backstop.sh switches the mode off in (published before it does)
  keptDisplayReadLit:           Float?   // the kept display entry, read above 0 with the lid open and the panel awake; see section 4
  appNapOverrides:    [{bundleId, previous?}]  // previous absent when the app had no NSAppSleepDisabled key
}
```

Both are written to `~/Library/Application Support/Insomnia/` as JSON on every
change. They are the source of truth for reconcile and for the backstop.
Legacy `frozenPids` entries lack ownership identity and need conservative
recovery; newly written journals use `frozenProcesses`.

## Features

### 1. Timed sessions (the only way to keep the Mac awake)

- Session length is configured in Settings as **Time** (Hours mode) or
  **Workday** (07:00 to the configured end hour in the OS time zone,
  Monday to Friday).
  After obtaining the recovery lock, an automatic start recomputes the
  remaining time. After arming the backstop and again after disabling
  sleep, it checks the open lid, current Workday mode, local window and
  deadline including the duration cap. A stale attempt rolls back before
  the power change or runs normal recovery if power already changed.
  Manual starts also check the deadline after both steps and use the
  same rollback and recovery paths if the requested time has elapsed.
  Starts and resumes also reject a start more than 300 whole seconds
  ahead of the clock, using the persisted timestamp precision. An expired
  or invalid resumed session follows the timer end path. The app rechecks
  active sessions on clock changes, display wake and the 30-second tick.
  Before undoing a timed session, the recovery agent moves its live
  file aside under the recovery lock. A clock correction cannot revive
  the session during partial recovery. An empty `session.json.retired`
  directory records a failed move or an end blocked by a damaged
  journal. A subsequent repair cannot make that session live again.
  See [recovery](recovery.md#when-the-clock-changes-during-recovery).
  A manual start is visible and cancellable while queued for the lock.
  An end invalidates queued starts and callbacks from the old session.
  A one-shot Workday check clears its scheduled date before evaluating
  the window so a clock step can rearm the same 07:00.
  A closed hinge during the window schedules one confirmation after the
  two-second debounce. It covers a brief close that yields no open event,
  including a close that cancelled an automatic start. The menu and CLI
  show Workday waiting in the meantime. This check does not consume a
  retry attempt and stopping Workday invalidates the callback.
  An unreadable lid state during the window schedules another check.
  Failed starts and unknown lid readings share up to 20 short retries
  spaced 30 seconds apart. After exhaustion the next timed check is the
  next workday at 07:00. Workday watches physical hinge changes even
  with an external display. A confirmed closed lid waits for an open event
  or the next scheduled check. Only changes to Workday mode, its end
  hour or the duration cap re-evaluate the schedule from Settings. Lid,
  wake and clock events can still trigger a check.
  There is no duration entry panel in the menu bar.
- The menu bar shows the eye alone (section 11). The right-click menu leads
  with the countdown while a session runs: minute-granularity time left, or
  the clock time the session ends at when **Countdown** is set to End time.
  End session is there, as for every running session.
- Right-click opens the status, browser actions, Settings, and Quit menu.
  With "Start or end a session with a double click" on, a double click
  starts the configured mode when idle and ends a running session; a plain
  single click and Option-click do nothing (sections 10 and 11).
- The start transaction arms the launchd backstop, removes any expired
  session, writes the recovery journal, and runs `sudo pmset -a disablesleep 1`.
  It immediately reads `pmset -g` and publishes `session.json` only after
  seeing `SleepDisabled 1` and rechecking eligibility. Until publication,
  a crash leaves the journal ready for undo.
  A failed power change or failed publication follows normal recovery.
  The app and backstop use the same [commit rules](recovery.md#starting-and-recovering-a-session).
- After a successful start or resume, `SessionManager` schedules a sleep
  check in five seconds without holding the recovery lock. Ending the
  session cancels the check. A read that finishes after the session has
  changed cannot trigger a correction in the new session.
  `SessionManager.checkSleepHeld` also reads `pmset -g` every 30 s on the
  same timer as the brightness sample.
  A missing journal triggers a separate repair under the recovery lock.
  The first power read takes no lock. A missing or invalid SleepDisabled value
  is a read failure. It cannot justify a power change or clear a warning.
  When SleepDisabled reads 0 while the session holds sleep and nothing is
  ending it, the app takes the session lock, reads the journal from disk
  and the bit again, checks once more that nothing is ending the session,
  writes `sleepDisabledByUs` to the journal, and only then runs
  `sudo pmset -a disablesleep 1`, the command a start runs, so no new
  sudoers entry is needed. It sets nothing if, at that last check, an end
  or a quit has been asked for (one waiting for its retry included), the
  deadline has passed, a restore was refused, or the backstop restored
  sleep (the journal cleared or session.json gone). The last check comes
  after the read under the lock, so an end, a quit or a deadline that
  arrives during that read counts too. An end or a quit asked for after
  it, while sudo is about to start or pmset runs, does not stop the set:
  the end waits for it, then runs `disablesleep 0` and restores sleep.
  Every corrective write has an immediate read-back. A successful write
  gets one read-only check five seconds later. If it reads zero again,
  warn and leave the next attempt to the regular checks.
  A set that fails is logged, posts "Sleep is back on" once per session
  and shows "Sleep is not held" in the status menu; the next check
  tries again. So does a read of 0 that the check cannot follow with a
  set, because the session lock is busy or the read under it fails. Only
  a successful independent read of 1 clears an existing warning.
  The menu distinguishes a pending check, last confirmed hold, unavailable
  reading, failed hold and correction awaiting confirmation. The running
  app appends the corresponding warnings to CLI status. The journal's
  sleep claim remains available for undo regardless of verification.
- Session end (timer, End session, Quit, battery floor, thermal critical):
  `sudo pmset -a disablesleep 0`, undo every RuntimeState entry, delete
  session, notify. Clear the sleep claim only after `pmset -g` reports
  `SleepDisabled 0`. Both the app and the agent persist
  `sleepRestorePendingVerification` after a successful write and before
  the first readback. Automatic retries with this marker check
  the value again without repeating the write. A new sleep claim resets
  that marker.
- An end that cannot finish stays pending until a retry finishes it. One
  that changed nothing (a busy recovery lock, an unreadable state.json, a
  `sudo pmset` still holding the lock) leaves the session active. While an
  end is pending, a new start is refused immediately because a retry
  could end the new session. The reason goes away once the
  end restores sleep or leaves the rest to the recovery agent, unless a
  newer error has replaced it.
  A broken lock file requires manual repair. The original end request
  still prevents new sleep holds, dimming, muting and freezing after
  repair. An enabled screen lock continues to protect a closed lid
  while the old session is still in memory.
  **Retry recovery** and the automatic retry use the pending end reason.
  Retrying a timer end keeps Workday enabled. An explicit CLI end or
  manual stop closes Workday mode.
- Quitting Insomnia always ends the session. There is no "keep awake after quit".
- `Insomnia --session start <seconds> | end | status` runs
  the same actions from a script or an agent (`SessionCommand.swift`). Each
  command line writes its own request file, `session-command.<id>.request`
  in the support directory, holding `start <seconds>`, `status`
  or `end`, so no two command lines share a path. The running app watches
  the directory, claims each file by renaming it, runs the requests oldest
  first like the matching menu action (`end` is always a full end, which
  also abandons a start in flight), and answers in
  `session-command.<id>.reply`. Successful replies include the app's live
  status after the action. For older `start` and `end` replies without
  status, the CLI reads `session.json`. An unreadable file or a missing
  session after `start` returns exit code 1 and an explicit warning that
  the action succeeded but its result could not be confirmed. A missing
  file after `end` is normal. A request that nothing claims within 2 s
  is taken back. If the app claims a request older than 5 s it replies
  with an expiry error without executing it, so a suspended caller can
  learn the result immediately on resume. Requests and replies more than
  1 s ahead of the local clock are rejected after a clock rollback. A
  reply older than 60 s cannot confirm a command. The app uses a
  continuous clock to reject commands that waited 60 s after claim.
  A start checks again after waiting for the recovery lock. End commits
  when it invalidates pending starts and releases the display hold.
  In-progress changes finish even after a client timeout. Check status
  before retrying an unconfirmed action. At startup and on each
  request batch the watcher removes only replies outside that time window.
  A CLI caller can still collect a recent reply after an app restart. In protocol version 2, `status` asks the running app for
  the active session, Workday waiting, startup in progress, a failed start
  awaiting retry, or idle. The menu and CLI share the same session phase.
  Manual starts and launch resumes report `session starting`. A deadline
  reached or an end in flight reports `session ending`. If the end cannot
  complete in process, `recovery pending` replaces the running or idle
  status and the menu offers **Retry recovery**, even after the in-memory
  session was cleared. An incomplete startup check also reports recovery
  pending. Its Retry action repeats the check and can resume the session.
  An armed reminder can retry an inaccessible session within the original
  minute. Delivery requires the same live session and deadline. A blocked
  end cancels it even while the session object remains in memory.
  During a pending automatic start they show “Workday starting” and
  `workday starting`, respectively. An unavailable lid reading has a
  distinct CLI status of `workday lid state unknown; retry at …`.
  Retry timestamps use the same short local format (`yyyy-MM-dd HH:mm`) as
  the rest of the UI, and are shown only while no session runs and the retry
  is still in the future. If an armed agent is retrying sleep recovery after
  the end, idle and Workday status include `sleep not restored` or `sleep
  restoration awaiting verification`. **Retry recovery** keeps the usual
  Workday controls and respects the verification checkpoint. Without a
  compatible running app the CLI reads session.json and checks state.json
  for outstanding sleep recovery when no session is live. Workday mode is
  never persisted.
  Requests are limited to 4 KiB and JSON replies to 1 MiB. The app checks
  for a regular file owned by the current user with one link before
  opening it, verifies the opened file and bounds the actual read.
  Cleanup skips directories. Command files share the trust boundary of
  config.json. Only this user can write
  the directory, and anyone who can write it already controls the app. The
  bundle declares the interface as `InsomniaSessionCommandVersion` in its
  Info.plist, because an older build opens the menu bar app instead.

### 2. Sleep guard and root access

- `install.sh` writes `/etc/sudoers.d/insomnia-<uid>` allowing the user to run,
  without a password, exactly:
  - `/usr/bin/pmset -a disablesleep 1`
  - `/usr/bin/pmset -a disablesleep 0`
  - `/usr/bin/pmset -b lowpowermode 1`
  - `/usr/bin/pmset -b lowpowermode 0`
- Both scripts run as the desktop user. Only rule management needs
  administrator authorization. The installer migrates an identical legacy
  grant after verifying its replacement with the old file set aside. A
  failed check restores the old file. Removal checks each grant separately
  and requires verified cleanup before a purge.
- Only one menu bar process can hold the exclusive app support directory
  lock. A second launch or an unsafe lock failure exits before AppKit starts.
  Install and uninstall need the same exclusive access. One-shot recovery
  and session commands bypass this lifetime lock.
- New sessions carry a UUID. Older records match by whole-second start and
  end times. Under the recovery lock, an end or retry that finds a different
  session stops local services and leaves the replacement and its journal
  alone. A start cannot overwrite another live session. Queued session
  work checks the identity before flushing pending edits. This includes
  opening the lid, switching Low Power Mode off, restoring audio and the
  delayed second write of a brightness restore.
- Before replacing the recovery job the app reads its plist as a regular
  file with a 1 MiB limit. A read error leaves the loaded job alone.
- `disablesleep` stops system sleep only. The display still sleeps after
  `displaysleep` minutes, and with Lock Screen set to require a password
  immediately the screen locks then, which stops agents that drive the
  screen. With "Keep the screen on and unlocked" on (`keepScreenAwake`,
  default off), `SessionManager` holds a `PreventUserIdleDisplaySleep`
  assertion (`ScreenAwake`, the one `caffeinate -d` holds) while a session
  is active, and Settings applies the toggle to a running session. The
  hold stops only the idle lock: with "Lock the screen"
  (`lockScreenOnLidClose`) on, a lid close still locks the screen, and
  LidActions then skips only the display sleep request. An end
  request releases it before the recovery lock or the journal can refuse
  the end, so a refused end never keeps the screen unlocked past the
  deadline. A release macOS refuses keeps the hold and says so in the
  menu; quitting Insomnia releases it. A hold or a timeout move macOS
  refuses says so in the menu too, and turning the toggle off and on
  tries again. A resume at launch that fails, or stops at a `sudo pmset`
  still running, drops the session and any hold the toggle took
  meanwhile, before the restore waits on a command. The
  assertion uses a relative timeout. A system clock change recreates it
  using the remaining wall time, including when the previous assertion
  timed out but still has an ID. A time-zone or locale change leaves it
  alone. The assertion also times out at the session's deadline (`TimeoutActionTurnOff`),
  so an app that hangs can't keep the screen unlocked past the
  deadline while the backstop restores sleep. No
  root, no journal entry: the assertion belongs to the process, so macOS
  drops it when the app quits or crashes, and the backstop has nothing to
  undo. The lock setting is never read or written. Lid close then darkens
  without asking the display to sleep (section 4).

### 3. Lid observer

- IOKit interest notification on `IOPMrootDomain` for `AppleClamshellState`.
  Register before checking the caller’s initial state. On registration
  failure warn once, continue sampling and retry every two seconds.
  During a session, system wake, display wake and the 30-second power
  check also feed the same observer so a missed change can be recovered.
  A stale timer callback is ignored after the session changes.
- Debounce for two seconds. A missing lid sample at startup, on an event
  or at confirmation preserves the last delivered state and any pending
  candidate. Retry without waiting for another event. Once a hinge is
  known, retry every two seconds. On hardware that has never reported a
  hinge or battery, back off to one read per minute. On a known laptop
  two consecutive missing samples trigger a warning. Clear it once
  registration and sampling both work. Stop cancels all retries.
  Power rules use the accepted lid state independently of any
  instantaneous reading displayed by the menu.
- A failed screen lock posts a notification and keeps its own menu warning
  until the next successful lock, even if journal recovery also fails.
- A start or launch recovery samples the lid before queue and lock waits.
  With an open baseline the observer can debounce a close while the agent
  and sleep guard start. Delivery waits for successful activation and a
  fresh reading. A failed start stops the observer and drops its candidate.
  Losing the last external display during the wait retains its cause.
- The observer starts from the handled lid state independently of the
  countdown. An unknown sample at launch preserves pending undo until a
  confirmed open. A refused lock or temporarily unreadable record defers
  reversible work for the next confirmed state. Replay skips screen lock.
- A new session records its UUID and an open baseline with the sleep
  claim. A handled close records its cause under the recovery lock.
  An open clears the cause even if disconnected audio still needs undo.
  These fields do not count as recovery work. Only the matching session
  inherits the cause. Older journals without a lid owner infer a physical
  close from outstanding lid actions. A display return at relaunch goes
  through the same debounce and brightness checks as a live return.
- Lid close and open each run a fixed, reversible action list (below).
- A closed lid with an external display connected (closed-display mode:
  an online display that is neither built in nor of vendor
  `kDisplayVendorIDUnknown`) keeps the state delivered before it. Closed
  at a desk, the lid stays open: no lid actions, the countdown keeps
  running and the lid is no Low Power Mode cause. Unplugging the last
  external display then delivers the close, and plugging one in again the
  open, unless a saved display or keyboard brightness waits for the lid to
  open. Closed in a bag, the lid stays closed when a display is plugged
  in, until it opens, so the built-in panel and keyboard are only lit
  again once they are uncovered.
- A closed lid whose display list cannot be read (`CGGetOnlineDisplayList`
  fails) may be at a desk or in a bag, so it is neither a close nor an
  open: the lid keeps the state delivered before it, and the observer
  drops a change waiting out the debounce. The observer then reads the lid
  again every 2 s, with no event needed, until the list reads or the lid
  opens, and the rules above take that reading: with no display, the close
  comes one debounce later. A read that finds no lid at all changes
  nothing either, and the reads go on. An
  unreadable read does not replace the reading before it, so a lid closed
  at a desk whose display then goes away is still a display loss. A
  session that starts or resumes with unknown displays keeps the prior
  state recorded for that session. Without a prior close the countdown
  redraw continues and the lid alone cannot enable Low Power Mode. A later
  confirmed close still triggers the normal actions.
- A close darkens the display and keyboard backlight only while the
  built-in display is online. Under a lid closed at a desk, and after its
  external display is unplugged, it is offline and macOS keeps both dark,
  so the close leaves them alone, a close replayed after a power command
  included.
  `NSApplication.didChangeScreenParametersNotification` reads the lid
  again when displays come and go. A display asleep stays online. With the
  lid closed and nothing plugged in, macOS keeps a stand-in display online
  (vendor `unkn`, model `virt`), which does not count. The kernel's
  `AppleClamshellCausesSleep` is no substitute: on Apple Silicon it is set
  at lid changes only, and stays No after the display is unplugged.
- Lid events do nothing when no session is active.
- Each lid event is numbered as it arrives. If enabled, screen locking
  runs immediately for an accepted close before the queue or recovery
  lock. Replaying deferred work does not lock again. Only the latest
  event can apply or undo reversible changes. Check the number before
  queuing recovery work and again under the lock. An open restores the
  journal and resumes redraw in the same transaction. A lid-based power
  decision is checked again after any wait before changing the mode.

### 4. Lid-close actions (battery)

Reversible system changes are recorded in RuntimeState and undone on lid
open, session end, Quit, or reconcile. Under the recovery lock the app
checks that the running session matches the saved start and deadline before
adding work. A changed or retired file cannot authorize new freezes, muting,
dimming, or session power settings. See [recovery](recovery.md#actions-during-recovery).

| action | on close | on open |
|---|---|---|
| Screen lock (optional, default off) | lock the login session first, before any other action, with `SACLockScreenImmediate` (a private login.framework call); not journaled; a failure shows in the menu and the other actions still run | nothing: the login password unlocks it |
| Display (optional, default on) | save brightness, set it to 0, request display sleep (best effort) | wake the display, restore the saved brightness |
| Keyboard backlight (optional, same toggle) | save brightness, set it to 0 | restore the saved brightness |
| Freeze scope | `SIGSTOP` every process whose responsible app is in the freeze scope (rules below) | `SIGCONT` the recorded pids only |
| Mute (optional, default on) | journal the default output's UID, name, volume and mute state as its own entry, unless that device already has one, then mute that device; another device's entry never stops it. A device without a settable volume (a monitor's speakers) is journaled with volume 0 and `noVolume: true`; a device without a settable mute is skipped with an info line | restore each entry on its own device, never on another output, and clear only that entry; a device the user unmuted meanwhile is left as it is; a device that is not connected keeps its entry (see below) |
| Low Power Mode | on (optional, default on) | off unless a battery or thermal floor still wants it |
| Countdown redraw | stop timer | restart timer; with the end time, no redraw timer runs |

The display and keyboard rows go through private frameworks with no ABI
contract: the DisplayServices C functions and CoreBrightness's
`KeyboardBrightnessClient`. Two guards run once per launch, before the
first call. The DisplayServices functions are called only on a macOS major
version they were measured on (26 and 27, `DisplayPower.measuredDisplayServicesMajors`);
a C symbol carries no type information, so on any other major the display
is left alone until someone measures again. The `KeyboardBrightnessClient`
methods are read through the Objective-C runtime and compared with the type
encodings measured on macOS 26 (`DisplayPower.measuredKeyboardClientEncodings`,
stack offsets removed); a missing required method or a changed encoding
refuses the keyboard backlight before anything is instantiated. A refused
device is skipped at lid close with a log line, nothing is journaled for
it, and Settings shows the reason under the darken toggle. With nothing
journaled for either device the close does not request display sleep,
since lid open and reconcile wake the display only for a journaled
brightness, as section 4 describes.

A brightness journaled before an update that the guard now refuses is not
written on open or reconcile, and it is not dropped either: an entry is
cleared only after its undo. It stays in the journal with
`displayRestoreRefused` or `keyboardRestoreRefused` set. One error names
each such device with its saved level, says it could not be restored on
this macOS build, and says to set the level with the brightness keys or
Control Center; Settings also shows each saved level under the darken
toggle. That error goes into one report with every other failure of the
same undo, such as a failed resume, audio restore or write on the other
device, since it comes up at every lid open. A flagged entry is not dirty
for backstop.sh or uninstall.sh, nor for the app while the guard refuses
its device. Nothing on that build can restore it, and counting it would
post "Restore incomplete" at every end and launch, fail the backstop every
minute, and stop uninstall for good. It also does not hold back a new
session or Quit. The app tries again at every lid open during a session,
at every end, and at every launch, with or without a session. On a build
or macOS where the guard allows the call, it reads the device first. Only
a reading taken with the lid known to be open, and that macOS is not
holding down, counts. A closed lid leaves the device at 0 or turned off,
and a write would light what the close keeps dark, so an end or a launch
under a closed lid reads nothing and leaves the entry waiting. A display
asleep reads its idle-dim value, and a keyboard backlight suppressed after
the wake, or idle-dimmed, reads 0 at any level. Such a reading decides
nothing, and neither does a read that fails or a keyboard that reads as
absent. The entry then stays as it is. The app reads it again every 3 s,
20 times, and then every minute for as long as it waits and the app runs,
since outside a session nothing else acts on a lid open. While the lid is
not known to be open it reads nothing, and the 3 s reads start again once
it is. A busy recovery lock skips one read, not the rest. An end does not
count a waiting entry as not restored, since nothing failed. The close
left the device at 0, so a reading above 0 is a level set since, as the
error asked: the darkening is already undone, and the entry is cleared
without a write rather than overwrite that level. A display reading above
0 taken while Insomnia's own Low Power Mode is on is the mode's rescaled
value and not that level, and once the mode is off the panel comes back
over a time nobody has measured. So no display reading above 0 taken
under the mode, or after it in the same boot of the Mac, decides the
entry: it would become the sample a later close journals. A relaunch is
no sign that the panel is back, so the journal records the entry as one
the mode was on over (`keptDisplayUnderLowPower`, with the boot session),
and a relaunch reads it with the same doubt. The entry waits for a launch
after a restart; until then it stays flagged, the panel is read again
every minute, and a lid close leaves it lit and only asks it to sleep
(below). That a restart ends the mode's rescale is assumed, not measured.
The record is about that entry alone: settled, replaced or unflagged, it
is dropped, one with no boot session holds until the next restart, and a
journal written before the record existed carries no doubt. While the
journal still claims the mode (`lowPowerSetByUs`), the record keeps the
boot it was written in, so a launch after a restart can tell that the
claim is from before it. Such a claim says nothing about the mode in this
boot, and neither does a read of the mode. Before its `lowpowermode 0` the
app reads the mode (`pmset -g custom`, the battery setting the claim is
about) for the log only. On, the switch-off ends the mode in this boot.
Off, the user or another tool may have switched it off a moment before,
with the panel still on its way back. Either way, and when the mode cannot
be read, the switch-off counts as the mode's end in this boot: the record
is written for this boot and the entry waits for the next restart, as
above. That holds for every route that switches such a claim off: an end,
a launch, the menu or a floor, and the check after a power command. It
also holds when state.json refuses the clear, in this process and in a
relaunch in the same boot. The cost falls on a mode that went off long
before the launch, which no reading tells apart: until a launch after the
next restart the entry stays in state.json, the display is not sampled,
and a close leaves it lit and only asks it to sleep. The level the user
set is never written over. A claim with no record, a
record with no boot or an empty one, or a launch that cannot read its own
boot is taken as this boot's, so the entry waits, at the cost of one more
restart. backstop.sh, before its own `lowpowermode 0`, gives a record of
another boot, or with none, its own boot (empty if it cannot read it),
after a restart or not, and publishes that journal on its own first: the
mode may have been on in that boot until then, before Insomnia launched in
it. A launch in that boot then reads the entry with the same doubt and
waits for the next restart, even when the mode was already off before the
agent's switch-off. The record has that boot before the mode goes off, so
a command that fails, or a journal of the undo that cannot be published
after it, leaves the claim next to a record of this boot, which a launch
reads as its own mode on in this boot, with the same doubt. If the journal
with the boot cannot be published, the agent leaves the mode on and keeps
its entry for the retry: switched off next to a record of an earlier boot,
the panel on its way back could be taken for the user's level. A journal
with no record has nothing to give a boot, so one written before the
record existed still carries no doubt. A display still at 0 under or after the
mode gets the saved value, written once more after the mode as for any
restore under it, unless a reading of that entry above 0, with the lid
known open and the panel awake, showed the darkening undone. That reading
is journaled (`keptDisplayReadLit`), so it holds through relaunches and
restarts, which do not darken the panel again. A 0 read after it may be a
level the user set, or one macOS still holds the panel at: auto-brightness
can pull the panel down to 0 under a closing lid, and the panel can still
read that 0 once the lid is open again, for a time nobody has measured. No
reading of 0 tells the two apart, however late it comes, so the saved
value is not written and the entry is not cleared. It stays flagged, the
display sample stays held, and the app reads the panel again every 3 s,
20 times, then every minute, through relaunches and restarts, until it
reads above 0. A 0 the user set stays as set until then. A reading above
0 with no doubt above left is the level set since, and the entry is
cleared without a write. A lid close with a sample of 0, or 0 as the value
owed after the mode, journals that 0 in place of the kept value. A current
read of 0 at the close is no such level, since it may be the closing
lid's. The close leaves the entry flagged and the panel as it is, and only
asks it to sleep. A reading at a lid close, under the closing lid or of a panel
asleep, shows no such thing, and neither does a reading of an earlier
entry: the record goes with its entry, as the record of the mode does. If
state.json refuses the record, this process holds it and the next write
records it. An end does not let Quit go before then: "Restore incomplete"
says Insomnia retries in 30 s and not to quit until state.json can be
written, and Quit waits, as for a failed restore whose flag is owed. A
crash, a forced quit or a lost disk before the record lands loses it, and
the next launch writes the saved value over a 0, as before any reading.
If state.json cannot
take that clear, the entry still counts as done in this process. The clear
is owed: it goes into the journal ahead of any later write, and at the
start of every lid close, lid open, end and launch, so none of them works
from the old entry. A lid close then journals the level the device reads,
not the old saved one. The app also retries the clear at the same pace,
and reads and writes nothing for it, so a level the user lowers to 0
meanwhile stays at 0. Quit waits for that clear: a launch after the quit
would read the entry again, and would write the saved value over a 0 the
user set since. "Restore incomplete" says Insomnia retries in 30 s and not
to quit until state.json can be written, and Start is refused until the
end goes through. A crash, a forced quit or a lost disk before the clear
lands leaves the entry to the next launch, which reads the device again.
A device still at 0 there gets the saved value and both keys are cleared. A failed write there clears the
flag, and the entry is retried like any failed restore. If the flag cannot
be cleared either, the disk still shows a flagged entry, which backstop.sh
and uninstall.sh pass over, so the app keeps the end itself. "Restore
incomplete" says Insomnia retries in 30 s, the app retries the write and
the owed flag together, and Quit waits until one of them lands. A write
that lands while state.json still refuses the clear settles the entry in
this process, with only the clear owed, and Quit waits for that clear as
above. A launch or
re-read with no session whose write fails is ended as for a dirty journal,
so the agent is armed for it, or the app keeps it while the flag is still
owed. A write whose clear is owed is done all the same: the second write
2 s later is still scheduled, and a display written under Insomnia's Low Power
Mode still owes its write after the mode, as the clear would have
journaled. A lid close that can read the device clears the flag too: it
keeps the earlier saved value while the device reads 0, and saves the new
level when it reads above 0. For the keyboard the reading itself must be
trusted: a suppressed or dimmed reading, 0 or above, leaves the entry
flagged and the backlight as it is, and the last sample is no help, since
none is taken while an entry is journaled. A kept keyboard 0 from an older
version is obsolete: a close that reads 0 leaves it flagged, and the open
discards it without a write. For the display that level must be trusted:
the last sample, the value owed after the mode, or a current read taken
with the panel awake and Insomnia's Low Power Mode not on at any point in
the run, nor over the entry since the Mac last started. Without one, the close leaves the entry flagged and the panel as
it is. A rescaled, dimmed or asleep read is not the user's level, and the
saved value may not be either, since the user may have set one by hand.
A panel darkened to 0 would read at the open as the darkening never
undone and get the saved value, so the close only asks the display to
sleep, which macOS ignores while any process holds a display assertion;
the panel then stays lit under the closed lid until the open, which reads
the entry again as above. A close whose journal write fails
darkens nothing and asks the display to sleep only for an entry this
process has not settled. Uninstall goes ahead past a flagged entry, prints
the saved level, and keeps state.json, even with `--purge`, so a later
install that can make the call restores it.

The guards narrow the risk of calling a private function whose shape
changed; they do not replace the real-Mac checks in CONTRIBUTING.md.
An output device that is not connected when its entry is restored keeps the
entry, and the restore of everything else goes on. Each restore decides
again whether a device is connected: only a device CoreAudio reports as not
connected on that try counts as away. An away device does not hold up the
end of a session: End and Quit restore sleep and the rest, the end
notification names each device that is still muted, and the menu shows a
line for each with a "Stop waiting for <device>" item, which drops that
entry and leaves the device as it is. The item drops nothing if, when it
runs, the device reads as connected or the entry is a later lid close's
save rather than the one the menu showed. Each save has an ID of its own
(`saveID`, drawn by the lid close that writes the entry), and the item
compares it with the journal on disk under the lock, so a later save with
the same values, written by this or another copy of the app, is not
dropped. An entry written before entries had an ID has none and is
compared by its values. While Insomnia runs, a device that
connects again gets its volume back at once (a CoreAudio device-list
listener), or at the next lid open if a session is running with the lid
closed. Each device change reads the journal on disk under the lock, so a
copy of the app with nothing saved in memory also restores a save another
copy wrote. Before the launch reconcile has taken a session over, a session.json
that has not expired, or cannot be read, counts as a running session for
this. A later launch restores every connected device at reconcile.

A restore that fails on a connected device, or a cleared entry that cannot
be written, is reported and the entry stays. It makes the end incomplete,
as any failed restore does. The recovery agent keeps these entries but
cannot restore CoreAudio settings, so the incomplete-restore notification
says Insomnia tries again itself. That retry runs in process after 30 s,
reads the journal again and checks the lid again. A device change that
could not run at all (the recovery lock was busy, a `sudo pmset` left
running still held it, or state.json did not decode) is retried the same
way. The retry stops after 10 tries in a row; the next device change, lid
open, end or launch tries again. The menu line that a refused device change
or a failed restore put up goes once a later restore leaves nothing to
retry, unless a newer failure has taken its place.

A lid already closed at the start request or at launch can start with
the countdown redraw stopped without generating a new close event. A
new close during startup follows the confirmation rules above. The next
lid open restarts the redraw. A lid closed at a desk reads open then, unless
reconcile keeps lid-close actions from a close in that session.
Freeze scope rules:

- Two scopes. The explicit freeze list: apps the user picks by bundle id from
  a list of currently running apps, subject to the hard denylist. The automatic scope
  (`freezeAllApps`, default off, also for a config.json without the key):
  every running app with a regular activation policy (a Dock app) and a
  bundle id, so that only agents keep running while the lid is closed.
  Menu-bar (accessory) and background apps are never picked up
  automatically; they can be put on the explicit list by hand. With the
  toggle off the explicit list is the whole scope.
- Hard denylist that can never be frozen, from either scope: `com.apple.*`,
  Insomnia itself and any bundle
  id in the agent list (below). When walking a selected app’s descendants,
  the planner stops at each known denied app root and skips its subtree.
  In automatic mode it also skips built-in protected roots unless explicitly
  selected. The signal check independently excludes Insomnia’s own PID.
- Built-in protected set (`FreezePlanner.builtInProtected`, checked through
  `isBuiltInProtected`): editors and agent hosts (VS Code and Insiders,
  VSCodium, Cursor, Windsurf, Zed, Antigravity and Antigravity IDE, Android
  Studio, Sublime Text, Nova, Claude, ChatGPT/Codex, Conductor, T3 Code),
  every JetBrains IDE by the `com.jetbrains.` prefix
  (`builtInProtectedPrefixes`), terminals (Warp, Ghostty, iTerm, Alacritty,
  kitty, WezTerm, Tabby, Hyper), browsers (Arc, Chrome, Chromium, Edge, Brave,
  Vivaldi, Opera, Firefox with its Developer and Nightly editions, Zen,
  Comet), Tailscale, LM Studio, Ollama,
  1Password, Bitwarden, Postgres.app, OrbStack and Cua Spaces (the Dock app
  hosting the sandboxes a computer-use agent drives), and meeting, recording
  and dictation apps (`meetingApps`): Zoom, Microsoft Teams (new and
  classic), Webex, the older Webex Meetings app with its meeting window and
  plugin agent, Wispr Flow, Granola, Otter, OBS and Loom. Their helper apps
  are matched by prefix: each of those ids followed by a dot, plus `us.zoom.`
  and `com.cisco.webex.` (`meetingAppPrefixes`). Helpers an app starts are
  its child processes and are left out with it. FaceTime is
  `com.apple.FaceTime`, already on the hard denylist. Every id is verified
  against an installed copy, the Homebrew cask metadata or the page named in
  the comment next to it. The automatic scope leaves them alone even when they
  are not on the agent list. Code level and not persisted: an existing
  config.json already carries its own agent list, so new agent-list defaults
  never reach it. An explicit freeze-list entry overrides this set; the hard
  denylist does not.
- Order: the explicit list first, in its own order, then the automatic
  candidates by app name, de-duplicated. The log records the number of
  automatic candidates on each close.
- Each app's pids are journaled before the SIGSTOP, without identity; if
  that write fails the app is left running and the status menu shows the
  failure. Recovery never signals an entry without identity. After the
  SIGSTOP one write gives the pids the kernel stopped their identity (start
  time to the microsecond, boot session) and drops the pids it would not
  stop, so a process somebody else had stopped is never claimed. If that
  write fails, the app sends SIGCONT to each pid it just stopped whose
  identity still matches, stopped yet or not (SIGCONT also cancels a stop
  that is still pending), then removes that app's entries except for
  the pids it could not resume. The status
  menu shows the failure and counts only those pids as frozen, even while
  the disk refuses the removal; the next journal write that succeeds
  carries it. If the app dies before the confirming write, the stopped
  pids stay journaled without identity and are reported for a person to
  check.
- A successful SIGSTOP may still be pending on readback. After the
  confirming write, the sending app keeps those exact identities in memory.
  On undo it rechecks each identity and sends SIGCONT even if the stop is
  still pending. It forgets each successful cancellation immediately.
  A failed or unreadable cancellation retains its journal entry for retry.
  Recovery from disk alone still requires a matching stopped process.
- Only pids Insomnia stopped are resumed. An app launched while the lid is
  closed is left alone.
- Electron apps are stopped as a whole process tree (main + helpers), found
  via the responsible-pid relationship, so no helper keeps spinning.

Display and keyboard backlight are handled by Insomnia, not by the hardware.
A September 16, 2026 audit found that the sleep guard
(`pmset -a disablesleep 1`) removes the only path by which macOS
turns the built-in panel and keyboard backlight off on clamshell close: that
happens on the system-sleep path, which the guard disables. The earlier claim
here that both are "already off by hardware" was wrong under the guard, so
the panel and keys stayed lit for the whole closed period. A display sleep
request (`IORequestIdle` on `IODisplayWrangler`, what `pmset displaysleepnow`
does) is ignored while any process holds a display assertion, and agents
routinely do, so brightness 0 is the primary mechanism and the sleep request
is best effort. It is made only when a display or keyboard brightness is
journaled, because the wake that undoes it on open, or on reconcile after
a relaunch, runs only for such an entry. A keyboard that can be read but
journals no level is journaled as 0 for it when nothing else is, as
described below. With "Keep the screen on and
unlocked" on it is not made at all: a display that sleeps locks the screen,
and Insomnia's own assertion would refuse it anyway. Display brightness 0 does not
switch the keyboard backlight off; it is set separately. Both values are journaled before they are changed
and restored on open, session end, Quit, or reconcile with the lid open; the
backstop keeps the entries and only the app restores them (private
frameworks). An end that could not restore one says so in its
incomplete-restore notification, without promising the recovery agent's
retry: a later session's end or the next launch tries again. What is journaled is the user's value, not whatever the device
reads at that instant. A reading is trusted only when the last keyboard,
mouse or trackpad input was under 30 s ago (`CGEventSource`; the idle dim
never starts sooner) and the panel is awake (`CGDisplayIsAsleep`, else it
reads the idle-dim value) or the keyboard backlight is neither suppressed by
display sleep (it reads 0) nor idle-dimmed, and the app keeps the last trusted
reading of each, sampled every 30 s with the lid open, at start, 3 s after
each lid open, and just before Insomnia switches Low Power Mode on itself.
The request for a start or resume carries its own open-lid sample through
the recovery lock wait. Check each device against the loaded journal before
accepting that sample. Keep any restore performed during startup. Discard
the sample on failure or end. An unknown hinge cannot authorize a sample.
The display at the close event is never the user's value when it can be
avoided: the lid coming down covers the ambient light sensor and
auto-brightness has already pulled the panel down by the time the close is
reported (measured 0.75 to 0.335 with the user at the keyboard, so the idle
rule alone does not catch it), and Low Power Mode rescales it (0.75 reads
0.5). So the display journals the last open-lid sample; without one, the
value a lid open restored under Insomnia's own Low Power Mode if that is
still journaled as owed and the mode still ours (the app relaunched under
the mode, so the new sampler has nothing and is held); only without either
the current read,
dim or not, since a dim panel on open beats a black one.
While Low Power Mode is on because Insomnia switched it on (the journal's
`lowPowerSetByUs`), the display sample is held: the panel reads the mode's
value, and the sample taken just before the mode went on is the one to
restore. The hold follows the journal on disk: after a `lowpowermode 0`
that exited 0 with the ownership clear refused, the panel may still be on
its way back from the mode, so the display sample, by then the level
written after the mode, stays held until the clear lands, while the
keyboard is still sampled. Each device's sample is also held while the journal has a saved
brightness for it, since the device then reads the 0 a close left or a
level not yet decided. Each level the app writes from the journal, or
finds set since in place of a kept value, becomes that device's sample,
so a close soon after a restore that came late, from the re-read of a
kept value or after the mode, journals the restored level and not a 0
sampled before it. A keyboard already reading 0 is left to macOS entirely
(no new journal entry or write), unless a positive restore is already owed
from an earlier close. One exception keeps the display sleep request: when
a close reads the keyboard but journals no level for it, nothing else is
journaled, as when the display is refused or unreadable, and "Keep the
screen on and unlocked" is off, the close journals a 0 with no keyboard
write, so the open still wakes the display it asked to sleep. The open
discards that 0 as below. Ambient auto-off can read 0 with neither suppression
nor dimming flagged, while manual off can set the suppression flag; neither
is a reason to restore an older positive sample over it. For a positive
current reading, the keyboard journals that reading if trusted now, else a
positive last sample; without either, it is left alone, apart from the 0
journaled for the sleep request above. A positive value
kept after a refused restore is decided only by a trusted reading, as for
the display: a 0 keeps it and a level above 0 replaces it. A suppressed or
dimmed reading leaves it journaled and undecided, and the last sample is no
help, since none is taken while an entry is journaled. A kept 0 is the
older version's zero below: only a trusted level above 0 replaces it, and
otherwise the open discards it.
A saved zero, from an
older version or journaled for the sleep request, is cleared without a
keyboard write or reassertion, including
when the private-call guard refuses; a failed clear stays owed for retry.
This avoids committing automatic zero as a permanent off setting. It leaves
macOS free to relight a keyboard that was already off, even while the lid is
closed, and positive ambient-dimmed readings remain possible restore values.
On open the
restore is written, the entries cleared, and the same values written once
more 2 s later, because powerd re-applies its own remembered brightness
asynchronously after the wake and can override the first write; that second
write is canceled if another current lid close starts in the meantime, even
when an already-zero keyboard creates no new journal entry, and superseded
by any newer restore. Each device keeps its own write time on the uptime
clock. Skip its second write when the physical lid is open, the device is
awake and readable, the level moved by more than 0.05 and there has been
input since the write within the last 30 s. This is a heuristic. With no
new input, a change by powerd still gets the corrective write. An accepted
adjustment updates the sample except for a panel under Low Power Mode.
A display restore written while Insomnia's own Low Power Mode was on is journaled as
`displayRestoredUnderLowPower` and written once more, then re-asserted the
same way, right after Insomnia switches the mode off (lid open, charger,
thermal recovery or session end), because the mode's end rescales the panel
and can leave it elsewhere than the value written under it. That second
write is owed only while the panel still reads what was written (within
0.05, auto-brightness drift): a panel the user has moved with the keys
since the open is theirs and is left alone. It is dropped, too, if the lid
closed again meanwhile (the next open restores with the mode already off),
and if the mode turns out to have been cleared by someone else (the
backstop after a kill: it keeps the entry but never writes brightness);
taking the mode over discards any entry left from an earlier interval in
the same journal write. A Low Power Mode interval with no lid restore under
it writes nothing. If state.json refuses to clear the mode's ownership
after `lowpowermode 0` exits 0, the mode is off all the same: the clear is
owed, as for a kept brightness, the write after the mode goes at once, and
a later switch-off from the ownership still on disk compares nothing. If
state.json refuses to clear the owed write itself, written or dropped,
that clear is owed too, so no later journal write brings the value back. The
sample the display journals dates from the last 30 s window in which the
user was active with the lid open and the panel awake, and is held from
before Insomnia's own Low Power Mode: a brightness change made within 30 s
of closing the lid, or under that mode, is not seen. If Insomnia is not running when the lid
opens, the brightness-up key restores the panel. Bluetooth settings are unchanged.

Low Power Mode on lid close is decided by the same rule as the battery and
thermal floors (section 6), so the three causes never fight over the mode: it
stays on while any of them holds and is switched off when none does. All
three rules change only the battery profile (`pmset -b`). The lid and heat
rules can set this profile while plugged in. The adapter profile remains
unchanged. A lid-caused change is logged
but not announced: switching the mode off is announced only when the cause that
last held while it was on was the battery or thermal floor, not the lid.


### 5. Agent apps: keep them fast

- Agent list (bundle ids, default: T3 Code, Conductor, Terminal, iTerm,
  Ghostty, Warp, Chrome, Chromium, Arc, VS Code, Cursor, Zed,
  Antigravity, Claude, ChatGPT/Codex, Tailscale, LM Studio, Ollama). Editable.
- Built-in protection (section 4): the same editors, agent hosts, terminals,
  browsers, VPN and local model runtimes, plus password managers, local
  databases and OrbStack, are protected from the automatic lid-close scope
  even on an install whose config.json predates these defaults and never
  lists them. Only the agent list can also turn App Nap off; only an
  explicit freeze-list entry overrides the built-in protection.
- Turning App Nap off is opt-in (`disableAppNapForAgents`, default off). With
  it off Insomnia makes no new overrides. Existing records still need recovery. With it on, session
  start reads each listed app's `NSAppSleepDisabled`, journals the previous
  value (absent, true or false) in `appNapOverrides`, and only then writes
  `YES`. A journal write failure means no preference write. An app whose key
  is already `YES` is skipped: there is nothing to put back. So is an entry
  `defaults` would not read as that app's domain (a leading `-`, a path,
  `NSGlobalDomain`, anything but ASCII letters, digits, `.`, `-` and `_`),
  since the backstop could not put it back; it is logged. Session end,
  reconcile, the backstop and uninstall write the recorded value back
  (`defaults delete` when it was absent) and clear the entry only after that
  write succeeded. Restoration repeats the identifier check, keeps invalid
  entries for review and continues with valid ones.
  Settings shows the toggle, the list of apps it affects,
  and what it changes.
- Values written by builds before this were never recorded and are not
  guessed at: uninstall reads the key for every app on the shipped agent
  list and on config.json's (an app taken off the list may still carry one),
  lists each whose key is `YES` with no journal entry, prints the
  shell-quoted `defaults delete` command for it, and continues. The summary
  says how many apps were checked; an app whose key cannot be read is
  reported, not counted. Each read has a 30 s limit, like every other call
  uninstall makes under the recovery lock (`pgrep`, `launchctl`,
  `codesign`); a read that does not answer ends the check with the command
  to run by hand, and uninstall goes on. A call past its limit gets SIGTERM,
  then SIGKILL one to two seconds later. Each call keeps the lock until it has exited
  or been stopped, and a supervising process enforces the limit even if
  uninstall is killed while it waits, so its `launchctl bootout` is not
  still running when the app takes the lock and loads its agent.
- Browser throttling: Chromium browsers throttle windows macOS reports as
  occluded, which is every window once the lid is closed with no external
  display. Timers drop to 1 Hz, animation frames stop, pages report hidden.
  This can break computer-use and browser-use agents.
  - Insomnia inspects running Chromium processes for
    `--disable-backgrounding-occluded-windows` and
    `--disable-renderer-backgrounding`.
  - If a browser is running without them, the menu shows a warning and a
    "Relaunch <browser> unthrottled" item that quits and relaunches it with
    both flags and the same profile.
  - The item asks for confirmation first (the browser is quit; its windows
    return only through its own session restore). The item carries the
    browser's bundle id and name from when the menu was built, and
    confirming hands those on, so a browser scan that replaces the list
    while the alert is up cannot change or drop the browser; one that has
    quit by then is reported as not running. Relaunch requires exactly one
    instance before and after reading the kernel argument vector. Missing,
    truncated or invalid UTF-8 arguments stop the operation before quit.
    Only status scans may fall back to whitespace-split `ps` output.
    Process identity must still match the original `NSRunningApplication`
    and kernel start time. Require the PID and start time recorded when
    building the menu. Flag detection and profile selection stop at `--`.
    The quit request goes to that original object.
    After the quit request Insomnia waits up
    to 10 s, then reads the running list again: any instance still there
    means nothing is launched, and the notification says the browser may
    still quit later and then has to be opened by hand.
    After `open` returns 0 the running list is polled for up to 5 s; a
    browser not running by then is reported too. A session that ends during
    that wait cancels it at once and nothing is reported, since the user
    ended the session. Once committed, the quit and open steps finish
    together across cancellation. Normal application termination waits
    for committed pairs and blocks new ones. A failure then still triggers a
    notification without changing the next session's menu. Only the newest relaunch of a browser reports, so one
    that a newer relaunch of the same browser overtook reports nothing
    either. Every other outcome short of a relaunch is a "Browser not
    relaunched" notification naming the browser, and the same text stays
    in the menu as a warning line, one per browser, until that browser's
    next relaunch or the next session start, because notifications can be
    off for Insomnia.
    Insomnia is the notification center's delegate and asks for banners
    while it is frontmost, as it is right after the confirmation; without
    that, macOS drops a notification from the frontmost app. The process
    side (`BrowserProcessControlling`) is injected so the tests quit
    nothing.
  - Headless Playwright is unaffected and needs nothing.
  - **Must be verified on the real machine with the lid shut** (see test plan).
    If macOS 26 does not mark windows occluded in this state, the feature is
    reduced to the App Nap default and the warning is removed.

### 6. Battery and thermal floors

Event sources: `IOPSNotificationCreateRunLoopSource` (fires on every battery
percentage change) and `ProcessInfo.thermalStateDidChangeNotification`. While
the battery is unreadable the power source list is re-read every 30 s, since
IOKit sends no event for a read that keeps failing.

| condition | action | undo |
|---|---|---|
| battery below `lowPowerFloor` (default 40%) | `pmset -b lowpowermode 1` | charger connected, or session end |
| battery below `endFloor` (default 10%; 0 turns the end off) | end session, notify, sleep a closed lid | — |
| battery present but unreadable on two consecutive reads, on battery, `endFloor` above 0 | end session, notify, sleep a closed lid | — |
| thermal state `serious`, or `fair` with no `nominal` since a `serious` (the second only with `thermalHoldUntilNominal`, on by default) | `pmset -b lowpowermode 1` | thermal back to `nominal` (back to `fair` with the hold off), or session end |
| thermal state `critical` | end session, notify, sleep a closed lid | — |
| lid closed (if `lowPowerOnLidClose`, charging or not) | `pmset -b lowpowermode 1`, no notification | lid opened, or session end |

The battery monitor subscribes before its first read. If registration
fails, it samples every 30 seconds and retries the subscription. Once
the app has seen an internal battery, a disappearance from both IOKit
views counts as an unreadable battery. Invalid capacities count as
unreadable too.

During a session, the shared 30-second timer and system and display wakes
also read the battery, charger and `ProcessInfo.thermalState`. A change
in any of them runs the rules once with all three current readings. A
later notification for the same state does not repeat the action. These
checks catch a missed change that persists until the next reading.

`PowerMonitor` tells a machine with no internal battery (desktop: no floor
applies) from one whose battery is present but not reported, by checking for
the `AppleSmartBattery` service when the power source list has no battery
entry or cannot be read at all. On that laptop, charger or battery comes from
the driver's `ExternalConnected` property in the I/O Registry rather than the
list that failed; when that cannot be read either, the laptop is taken to be
on battery, so the session ends rather than holding sleep with no floor on a
battery that may be draining. One missed read is tolerated as transient; the
second ends the session, because the end floor cannot be applied to a level
nobody can read. Only the IOKit event and the dedicated 30 s re-read can
increment the miss count. Session checks, wake and menu refreshes preserve an
existing count, so a menu opened during a transient miss is not the second
one, and the count
never moves without the floor rules running. An unreadable level never counts
as below a floor, so it does not enable Low Power Mode by itself.

A non-zero `endFloor` stays below `lowPowerFloor`, which gives Low Power Mode
a chance to come on before the session ends. It is not a guarantee: a reading
already below both floors, or one that crosses both between evaluations, ends
the session without it. Settings enforces the order in 5% steps by moving the
other floor when the two would cross (`endFloor` at most 95). A `config.json`
that violates it is corrected at load by raising `lowPowerFloor` to `endFloor`
+ 5 (capped at 100), logged, and written back.

The thermal cause holds from a `serious` reading until a `nominal` one. A Mac
back at `fair` is still cooling down, and switching the mode off there brings
back the load that made it serious, so the mode would go on and off as the
Mac heats up and cools down. `FloorRuleDriver` keeps that history for the
session, in memory: after a relaunch a Mac at `fair` counts as cooled down.
The notifications name the battery setting and explain when it will turn
off and why it went off ("Thermal state is back to
nominal.", or "Thermal rules are off." when Settings turned them off). While
the mode is on for heat the display sample is held, as for any Low Power Mode
Insomnia switched on (section 4), so the hold can keep it longer than before.
Nothing but `nominal` and the session end bounds the hold: a Mac that stays at
`fair`, under a long build say, keeps the mode, and the display sample held,
until the session ends. That is deliberate. A Mac at `fair` after `serious` is
still carrying the heat, and a release on a timer would bring the cycling back
at a slower pace. The right-click menu shows the mode and the
thermal state meanwhile, and turning the thermal rules off in Settings
releases it at once.

Settings can turn the hold off ("Keep Low Power Mode on until the Mac fully
cools", `thermalHoldUntilNominal`, on by default and for a config.json without
the key). With this option off, the thermal cause ends at `fair`. The
battery setting can switch on and off again as the Mac heats up. Turning
the hold off at `fair` releases the setting at once. The notification
explains that the setting stays on until the Mac cools down.

Insomnia does not enable Low Power Mode merely because a session starts; the
causes are the battery floor, a serious thermal state, and (by default) a closed
lid. One evaluation owns the mode: it is switched off only when no cause holds.
Battery and thermal rules run only while the app is alive; they are not
provided by the standalone backstop. Performance effects depend on workload.

"Sleep a closed lid": macOS asks for a closed lid's sleep once, at the close,
and the sleep guard refuses it. `disablesleep 0` only clears the kernel's flag
(`kPowerEventUserDisabledSleep` in xnu's `IOPMrootDomain.cpp`) and does not
look at the lid again. So these ends and the timer end owe a sleep, as does
a launch reconcile that finds session.json expired (section 8: the app
relaunched before the recovery agent's next run removed it), and Insomnia
calls `IOPMSleepSystem` (no root needed) if
`AppleClamshellState` is true and the lid is not closed at a desk (section 3:
no external display online). It does not read `AppleClamshellCausesSleep`,
which stays false after the display at a desk is unplugged with the lid
still closed, when the Mac has to sleep. No external display has to hold
for the 2 s debounce with no display change in between: a change starts the
wait over (a display back drops the sleep), the display list is read again
at its end, and the request goes ahead only if it still shows none, so a
display that drops out for a moment, even again and again, does not put a
Mac at a desk to sleep. An unreadable display list or a missing hinge
sample on a known laptop counts as a refusal. The app waits 30 s before
rechecking both and starts a fresh confirmation interval. Desktops with
no hinge or battery history do not wait. The app asks for sleep
after an end, and only with no session, no lifecycle operation queued or
running, and no `sudo pmset` left running. An end owes the sleep only when it
finds the session, so the retry of an end that has run (session.json kept in
place, a restore left to the app) owes nothing new, and the sleep is asked
once. macOS refuses while sleep is still disabled, as after a failed
`disablesleep 0` that the recovery agent retries, so a refused or postponed
request is asked again every 30 s. The owed sleep is dropped once it is asked,
when the lid is open or closed at a desk, when a new start succeeds,
or after 10 refusals and unreadable samples in all. From the end that owes the sleep until it is
dropped, the app also watches the lid as in section 3, apart from the
session's own observer, which stops with the end. An open that holds for
the 2 s debounce drops the sleep, between two requests or while the end
waits for a `sudo pmset` left running; a lid already open at the end is
left to the request's own check. Closing the lid again does not bring
it back: macOS asks for that close's sleep itself, and sleep still disabled
by a failed restore refuses it, as after an end that owes nothing. Asked
every 30 s, that is at most about 5 minutes, while the agent tries to
restore sleep every 60 s; a quit or an end's retry asks too and its refusal
counts, while a postponed request does not. Only the app asks, so a quit
waits while a sleep is owed, at most until those refusals end it. Other
ends owe nothing.

### 7. Network monitoring

- One event-driven `NWPathMonitor` observes the default path during each
  active session. A satisfied path counts as available across interfaces.
  No external probes are sent. The path cannot prove service reachability.
- The first offline observation starts an outage and posts a notification.
  A first online observation is silent. Repeated states have no effect.
- Recovery posts the elapsed time and updates the last gap in the menu.
  Elapsed time uses Swift’s `ContinuousClock`, including time asleep.
  Wall-clock changes affect only the recorded dates.
  Each recovery appends only timestamps and duration to the owner-only
  `handoffs.log`, rotated at 1 MiB with one older copy retained.
- Ending the session cancels the monitor, discards pending outages and
  ignores late callbacks. No retry timers or terminal commands run.
- macOS controls all network selection and hotspot connections. Insomnia
  never requests location access or network names. The app and scripts
  never read, save or delete Keychain passwords. Legacy settings are
  ignored on decode and omitted on save.

### 8. Reconcile and backstop (recovery goals)

Invariants:

- Before disabling sleep the app arms the recovery agent and writes
  its claim to the journal. It publishes the session only after verification.
- Every reversible change is recorded in `RuntimeState` before it is made.
  If both files disappear, only the process that committed that session
  may republish its last saved snapshot, solely to end the session under
  the lock. See [conditions for recovery](recovery.md#starting-and-recovering-a-session).
- Recovery records are UTF-8 JSON objects. Swift and the shell scripts
  reject repeated top-level fields used by the recovery models.

Reconcile runs at every Insomnia launch:

1. Session file missing or expired → restore journaled changes: sleep,
   verified owned processes, Low Power Mode if we set it, saved audio, and
   recorded App Nap values.
   A session file that decodes and has expired also owes a closed lid's
   sleep (section 6). It is asked once the lock is free: after the
   reconcile, or by the end that runs again when a `sudo pmset` left running
   exits. A missing file owes none, and neither does one that does not
   decode or cannot be read, whose end time is unknown.
   Unverified entries and failed restoration remain unresolved, not successful.
   A session file that does not decode counts as expired: it is renamed under
   the lock to `session.json.unreadable-<local stamp>` (never deleted, never
   overwriting an earlier copy), the user is told where, and the journal is
   restored as with no session. `backstop.sh` does the same before undo
   for regular files. A session file that decodes as JSON but lacks a key or type
   the `Session` decoder needs (`startedAt`, `endsAt`, `extensions`) is not
   a session either. Swift and `backstop.sh` also require a positive
   duration of at most 365 days and a start no more than five minutes
   ahead of the current time. Lowering the configured maximum does
   not shorten a session already on disk. The app
   and both scripts read a date in one form only: `2027-01-15T08:00:00Z`,
   as Store writes it, or the same with an offset such as `+02:00` in place
   of `Z`, in whole seconds, naming a date and time that exist, years 1970
   to 9999 (`Store.parseDate`, `epoch_of` in the scripts). A session file that exists
   but cannot be read at all, or is not a regular file (never opened: a
   FIFO would block under the lock), has no end time that can be enforced,
   so it also counts as expired and the journal is restored. It may have
   been a valid session, so it is never opened or removed: it is renamed
   aside the same way (the agent defers nonregular entries until the journal
   is clean), which keeps it as evidence and keeps a later launch from
   resuming a session that was treated as ended. The app notifies with the
   new path. If either rename fails the file stays and a start is refused
   while it is there. Every end then restores the journal and tries the
   rename again; while it fails the end is not finished, so quit is refused
   and the end is retried. The launch that kept the file runs that end
   itself even if its only remaining task is to move the file.
   A retirement marker blocks reuse of a retained regular
   file. If even that marker could not be created, move the file out of
   the folder. `backstop.sh` tries the rename again on every run.
   An unreadable journal still refuses every transaction and leaves both
   files in place.
2. Session valid → establish the independent recovery agent before reapplying
   the sleep guard, then resume observers. If the lid is open, restore recorded
   lid-close actions. Arming or restoration errors must remain visible.
3. `pmset -g` reports `SleepDisabled 1` with no session and no journal
   entry → leave it. Step 1 has already undone a disable Insomnia journaled,
   so this one was set by something else (a hand-run `pmset`, another tool)
   and is not Insomnia's to undo. Log it, show it on the menu's warning line,
   and notify once per launch with `sudo pmset -a disablesleep 0`. A bit
   still journaled as ours after a failed restore is retried from the
   journal, not from this check. Nothing clears `SleepDisabled` without a
   journal entry, in the app or in the agent.

A reconcile refused for a busy lock or an unreadable journal changes
nothing and runs again after the retry delay until it goes through, unless
a start has made a session active or an end has been requested since. The
lock can stay busy for as long as a `sudo pmset` an earlier run left
running, and without the retry a session still live on disk would hold
sleep with no battery floor until its deadline. If `unfinished-command.json`
was on disk, that command has exited by the time the reconcile holds the
lock, so a session it resumes is checked against Low Power Mode as after a
command the app itself left running (below). The check stays owed when a
later attempt is refused for an unreadable journal, although that refusal
removes the record. If a start gets the lock first and finds a live
session, it runs the pending launch recovery and preserves that deadline.
If no live session remains, the next start retries outstanding restores
under the recovery lock after arming the agent. It can publish a session
only after recovery succeeds, except for disconnected audio and brightness
kept after a refusal. A rollback found on launch has the same timer-end
sleep decision as a rollback in a running session. A failed Low Power Mode
change schedules an ownership check and reevaluates the latest floor inputs.

Backstop, independent of the app:

- The agent reads the saved deadline; recurring recovery checks avoid replacing
  the loaded job between sessions and allow retries after a failure.
- The agent and uninstaller index the original JSON for the presence of
  `sleepDisabledByUs`, `lowPowerSetByUs` and `sleepRestorePendingVerification`.
  They validate and cache each present boolean before acting. A failed
  read blocks undo or removal. Absent and null flags default to false.
- The app limits each JSON file to 1 MiB and each new journal list to 256
  entries. The session decoder accepts up to 256 legacy extensions. Freeze
  groups that cannot fit stay running. An existing over-capacity journal
  can shrink during recovery. The backstop checks array bounds before
  iterating. For a journal within the byte limit with an overlong list,
  it can undo a validated sleep claim independently, preserving the lists
  and reporting incomplete recovery. See [recovery](recovery.md).
- Between sessions the agent's run ends early. With no `session.json` and a
  `state.json` that is exactly the clean journal the app writes,
  `backstop.sh` exits 0 before the lock and without `plutil`. Any other
  journal, any `session.json` and `--force` take the full run.
- The agent runs only the `backstop.sh` sealed in the signed bundle. Its
  command line verifies the bundle against the code requirement pinned in the
  plist (strict Security framework validation in the native command, or
  `codesign --verify --strict -R=...` in the external fallback; for an ad-hoc
  build, that build's cdhash) and directly execs `/bin/bash` with the sealed
  script path when that passes. On failure it attempts to log a fixed
  diagnostic and exits without executing the script. Recovery can run even
  when the log is unwritable or rotation fails. No executable lives in a
  writable directory. The plist is a per-user file like any LaunchAgent; at
  the next arm the app rewrites a plist that does not match, and reloads a
  loaded job whose command line or run interval (the `arguments` and `run
  interval` that `launchctl print` lists) differs from the plist's.
- What the app pins is the requirement of the code it is running
  (SecCodeCopySelf), read after SecCodeCheckValidity confirmed the bundle on
  disk is that code, and the bundle must pass the agent's own check against
  it at every arm. Otherwise arm() fails with the reason: a loaded agent
  whose bundle no longer verifies is never reported as armed, and a bundle
  re-signed under the running app is never re-pinned. A `swift run` build
  outside any bundle pins the installed bundle from disk.
- install.sh replaces the bundle and the agent in one locked step: the new
  bundle is staged next to the app and swapped in only after `launchctl
  print` confirms the previous job is unloaded, then the new job is loaded.
  So any job loaded after the swap is this run's and pins the new bundle.
  When the new job cannot be loaded or its plist cannot be published,
  install.sh unloads any job that may be loaded, confirms that with print,
  and puts the previous bundle back; if the unload is not confirmed, the
  new bundle stays, because that job pins it. Every bundle rename is checked
  (`mv`, refused when the destination exists): when one of the swap or its
  undo fails, the previous bundle goes back and its job is loaded again as
  after a failed load, and when the previous bundle cannot go back, no
  bundle is deleted, no job is loaded against an empty app path, and the
  message prints the `mv` and `launchctl bootstrap` that restore the pair.
  The same holds for the renames of the repair below. A rerun after an interrupted
  or failed swap keeps the bundle the plist on disk pins. It runs its
  forced recovery first, with the loaded job and the bundles as the earlier
  run left them, and stops there if recovery fails. Only then does it
  unload and confirm any loaded job, move a bundle and load the plist on
  disk again; it stops when print does not confirm the unload or that
  reload. A loaded job is never left pinning a bundle that was moved away,
  and no step after a failed bootstrap counts on a loaded job. Before
  recovery the run only puts a set-aside bundle back when nothing is at the
  app's path. It checks ownership and the bundle identifier before
  moving the backup. Stopped installers' staging directories are removed
  only when empty after cleaning recognized bundles. Right after taking the
  lock it checks the sudoers rule again with `sudo -n -l -k` for each of the
  four commands and stops if it no longer holds: an uninstall.sh that took
  the lock first removes the rule and leaves no journal, so the recovery
  alone would pass. Under the lock every `sudo -n -l -k`, `pgrep`, `launchctl`
  and `codesign --verify` call has a 30 s limit (the sudoers check before
  the lock has it too). A supervising process enforces it, even if the
  installer is killed while it waits, and the call keeps fd 9, so the lock
  is held until the call has exited or been stopped: no `launchctl bootout`
  or `bootstrap` it started is still running once the lock is released. A call past the
  limit gets SIGTERM, then SIGKILL one to two seconds later; `sudo` only ever gets
  SIGTERM, and one that ignores it keeps the lock until it ends, reported
  with its pid. A sudoers check or `pgrep` that does not answer stops the
  run, which releases the lock so the app and the agent can recover. A `launchctl print` that does not answer counts as unknown, never
  as unloaded. A `codesign --verify` that does not answer leaves it unknown
  which bundle the plist on disk pins, so the run stops and moves neither
  bundle. uninstall.sh runs the
  bundle's sealed backstop.sh only after `codesign --verify --strict`
  passes on the bundle (a bounded call, like its other calls under the
  lock). Once recovery is confirmed and print confirms the agent unloaded,
  it removes the app and `.Insomnia.app.previous` only after checking
  the current user's ownership and bundle ID `com.kgarg.insomnia`.
  Inside a stopped installer's `.Insomnia.app.staging.<pid>.<six letters
  and digits>` directory it removes only recognized bundles and leaves
  unrelated files in place. With the agent plist go
  the candidate plists install.sh and the app stage it from
  (`com.insomnia.backstop.candidate-*` in `.com.insomnia.backstop.staging`
  and, from older builds, in the LaunchAgents directory). Cleanup accepts
  only single-link regular files owned by the current user with a UUID
  suffix (with or without `.plist`), or a PID or six alphanumeric characters
  followed by `.plist`. Linked staging directories are refused. Subdirectories
  are never recursively removed by the candidate sweep.
- install.sh and uninstall.sh find the running app with `pgrep -x
  Insomnia`, which also finds Kong's Insomnia API client. They tell the two
  apart by the signature of the code each process runs, not by a path that
  argv[0] can set. A pid is skipped, with one line naming it, only when
  `codesign --verify -R='anchor apple generic and identifier
  "com.insomnia.app" and certificate leaf[subject.OU] = "FX44YY62GV"' <pid>`
  exits 0: the running code has a valid signature from a certificate Apple
  issued, with Kong's identifier and Kong's team (`FX44YY62GV`) in the leaf
  certificate. Any other exit counts as the app: 3 when the requirement is
  not met (this app's ad hoc signature, another identifier or team, a
  certificate Apple did not issue), 1 for a process that is gone or a
  signature that does not verify, any other status. Under the lock the call
  is bounded like `pgrep`, and one that does not answer counts as the app.
- App and script transactions must coordinate through a shared lock. Failure
  to acquire it must not permit an unprotected journal write or side effect.
- A `sudo pmset` is sent SIGTERM at its timeout (20 s in the app, 30 s in the
  agent), never SIGKILL: a killed sudo can orphan a root pmset that still
  changes power state later, outside any transaction. One still running 3 s
  after SIGTERM stops the transaction where it is, in the app as in the
  agent's `run_bounded`: nothing else is undone, the journal keeps every
  entry it had, and the recovery lock stays held until the command exits.
  In the app the command holds the lock itself, with a descriptor on the
  lock file as its stdin, so a crash or force quit of the app does not
  free the lock while the command runs; the agent's supervising subshell
  keeps it the same way. That subshell, not the script that started it,
  enforces the limit and is the only process that signals the command. It
  uses a monotonic clock for the limit and grace period, with a bounded
  relative polling fallback (see [recovery](recovery.md)). It sends SIGTERM by jobspec,
  which reaches the command or, once the command has been reaped, nothing:
  never a process that reused its pid. The pid the script logs is never
  signaled. The subshell ignores SIGTERM and SIGHUP, so neither the end of
  the agent's run nor launchd's signal to what is left of the job's process
  group frees the lock while the command runs; a SIGKILL to the subshell
  would. The app runs no `sudo pmset` outside a
  transaction. Every one goes through `PmsetSleepGuard.sudoPmset`,
  including a check that runs a sudoers command only to see whether it
  passes. It reports the pid with the `sudo kill` command, in a menu line
  of its own that the exit removes, and refuses to quit or start a
  session until then. It also records the command in
  `unfinished-command.json`, with the start time and boot session read
  from the process table when the command was left running. The exit
  removes the record, and so does the next transaction that takes the
  lock. A transaction refused for a busy lock names the recorded command.
  It gives the pid and `sudo kill` only while the live pid still has that
  start time and boot session, and the first such refusal for a pid also
  notifies; otherwise it says the command has exited, or that the pid
  cannot be confirmed, and names no process to stop. An end, lid close or
  lid open refused meanwhile is recorded at the refusal. An undo
  that exits 0 still requires a confirmed zero for `disablesleep 0`.
  For `lowpowermode 0` the successful exit suffices. The confirmed
  entry is cleared under the lock before the lock is released, and a
  display write owed for the end of the mode is done then. If the journal
  cannot be read or written then, the entry stays, the undo runs again,
  and the menu says so. For `lowpowermode 0` with a journal that cannot be
  written, the clear is also owed, so the app takes the mode as off and
  does the display write at once. With a journal that cannot be read and
  a display write owed after the mode, by the journal last read, the clear
  is owed the same way and the write waits for the first transaction that
  reads the journal again; it is made only if that journal, with the owed
  edits, still owes the same value with the mode not Insomnia's. The
  unreadable file is not written. Any other exit confirms nothing. When the command
  exits the app retries a pending end.
  Otherwise it reads Low Power Mode under the lock. A mode that reads on
  stays journaled as Insomnia's. A mode that reads off is switched off
  once more with the app's own `lowpowermode 0`, and the ownership is
  cleared only when that exits 0. A claim from before the Mac last started
  that it clears this way counts as the mode's end in this boot, as for
  any switch-off (section 4). A display write owed for the end of the
  mode is kept through the check and done then: with the mode already off,
  powerd's rescale of the panel cannot be told apart from a user's change,
  so the panel is compared with the owed value only before a switch-off,
  while the mode is still on. Then the app replays
  a refused lid event for the state of the latest lid event, after any
  change still in the 2 s lid debounce has settled, and runs the floor
  rules again. If replay must wait for the observer, the battery and
  thermal rules also run immediately. While waiting, a previously
  confirmed close can keep the mode on but cannot enable it by itself.
  A check that cannot take the lock, read the journal or the
  mode, switch the mode off, or write the journal runs again after the
  retry delay while the session lasts. After a `lowpowermode 0` that
  exited 0, the ownership clear the journal refused is owed: the retried
  check's transaction writes it first, and the check then has nothing to
  switch off.
- Successful restores may clear their entries; failures must stay journaled.
  A journal write that fails to clear the entry of a successful restore is
  shown in the menu as well as logged, and the restore is retried. The
  line goes once a later write clears that entry, unless a newer error
  has replaced it.
  Process recovery must verify identity and avoid resuming a process that
  Insomnia did not stop. The entries that record `startedAtMicros` go to
  the app binary in one call (`Insomnia --resume-frozen
  <seconds>`, with one line `<pid> <startedAt> <startedAtMicros>
  <bootSession>` per entry on standard input, which has no size limit,
  answered before AppKit starts),
  so the comparison is to the microsecond and each entry's signal follows
  its own lookup in one process. The binary prints one line per entry in
  input order, `<pid> <word>`, and exits 0 when every word is `resumed` or
  `gone`, 1 otherwise. A missing or malformed `<seconds>` (1 to 300), any
  further argument, empty input or a malformed line is a usage error (exit
  64) that checks nothing. When the script runs from
  `<name>.app/Contents/Resources`, the binary is the one in that bundle,
  which the LaunchAgent, install.sh and uninstall.sh each verify before
  they run the script. That holds after the user moves the bundle out of
  ~/Applications. A checkout's copy uses the installed app in
  ~/Applications. The script runs the binary only when the bundle's
  `Info.plist` declares `InsomniaResumeFrozenVersion` equal to the version
  the script speaks, because an older build would start the menu bar app
  instead; otherwise it keeps those entries. It runs it with the same
  30-second limit as a power command, then SIGTERM, then SIGKILL, and with
  the lock descriptor: the binary keeps the recovery lock while it can
  still send a signal, even if the script dies first, and ends itself with
  SIGALRM after `<seconds>` (the script's limit plus the SIGTERM grace), so
  the lock is freed without anyone waiting for it. The script starts the
  binary as its own background job and is the only process that signals
  it, by jobspec, so a signal never reaches a pid bash has already reaped. It checks the whole answer:
  one line per entry with that entry's pid and a known word and nothing
  else, and an exit status that agrees with the words. `resumed` and `gone`
  clear an entry, the other words keep it, and a missing binary, a timeout
  or any other answer keeps every entry of the call. Entries without
  microseconds keep the shell's one-second `ps` comparison. Old PID-only
  entries need conservative handling.
- The shell does not restore CoreAudio settings. Saved audio must remain in
  the journal for the app to restore. Legacy `savedOutputVolume` /
  `savedMuted` count as unresolved, so the run exits 1 and says to open
  Insomnia. `savedAudioOutputs` entries are checked for shape and kept, but
  on their own they leave the journal clean: an entry can wait days for its
  device, the app's menu shows it, and an error every minute would only
  fill the log. The backstop logs them once, when it removes a session or
  undoes something else. Uninstall must preserve recovery tools
  and state when restoration is incomplete, including saved audio. It runs
  the trusted checkout's backstop when the installed app declares a
  compatible `InsomniaResumeFrozenVersion`. Otherwise it prefers the sealed
  copy after `codesign --verify --strict`. If no sealed copy exists, the
  checkout can still recover legacy entries and keeps those requiring an
  unavailable binary. An unresolved entry or lack of a trusted script
  stops removal. The writable Application Support copy is never executed.
- The shell does not restore display or keyboard brightness either; both stay
  in the journal for the app. One flagged `displayRestoreRefused` or
  `keyboardRestoreRefused` is kept but does not make the journal dirty, so
  it neither fails the run nor stops uninstall, which keeps state.json for
  it (section 4).
- The shell puts `appNapOverrides` back with `defaults write <id>
  NSAppSleepDisabled -bool <previous>` or `defaults delete` when the key was
  absent. A delete that fails counts as done only when `defaults read` then
  says the key is not there ("does not exist" up to macOS 26, "Could not
  find key" or "Domain ... not found" on macOS 27); a read that succeeds or
  fails any other way keeps the entry.
- The agent is a recovery mechanism, not a guarantee of crash/reboot behavior
  or a replacement for battery/thermal observers. Their real-Mac checks are
  listed in CONTRIBUTING.md.

### 9. Notifications

`UNUserNotificationCenter`: session ended (with reason), session reminder 5
minutes before end, battery floor reached, battery unreadable twice in a row,
thermal action taken, network unavailable or recovered, sleep
restored by backstop, sleep disabled by something other than Insomnia
(reconcile step 3, once per launch), lid-close settings changed by the
one-time update (section 10, once).

The five-minute reminder checks its timer generation and the current
session deadline on delivery. Cancellation or replacement invalidates
queued callbacks. After sleep, a reminder delayed by a minute or more is
discarded.

### 10. Settings

JSON at `~/Library/Application Support/Insomnia/config.json`, edited through a
settings window: one page grouped by what happens (When the lid closes, Apps,
Battery, General), with Edit Apps in a sheet. Like `session.json`, `state.json` and the recovery
lock it is created mode 0600 in a 0700 directory, and a looser file from an
older build is tightened when the app reads it:

- An access error blocks edits and schedules a retry while preserving the
  original. Confirmed removal during a retry permits edits with defaults.
  That reset, a corrupt file or an invalid lock field sets `lockSettingNeedsReview`.
  The warning persists until the lock toggle changes or the user explicitly
  confirms the current setting. Missing legacy fields retain their defaults.
- presets (the choices for **Time**, the default session length), default
  preset, **Run Mode** (Hours or Workday). Hours writes
  `defaultEndsWorkday = false`; Workday writes `defaultEndsWorkday = true`
  and leaves the other settings alone.
  Workday end hour (08:00-23:00, 19:00 by default; the start is fixed at
  07:00 in the OS time zone), countdown (what the right-click menu shows
  during a session: the time left, or the end time; the time left by
  default). With "Time left", a 1 Hz timer calls `refreshCountdown` and
  updates the menu text only; it does not redraw the status item, and with
  "End time" there is no tick. The end time is short OS-local
  `yyyy-MM-dd HH:mm`, with no weekday, time-zone name or UTC offset. The
  right-click menu gains a "Countdown: %@" line. A change reaches a running
  session at once.
  A value this build does not know reads as the time left.
- `menuBarMode` is kept in config.json for compatibility but only `compact`
  exists; any older or unknown value reads as Compact, and the `compactMode`
  property always reads true and ignores writes (section 11).
- start or end a session with a double click (`doubleClickToggles`), default
  on, also for a config.json without the key. One line under the switch
  says what a click does with it on and off (section 11, Double-click
  toggle).
- keep the screen on and unlocked on/off (default off; section 2)
- play a sound when you start or end a session (`sessionSounds`), default
  off, also for a config.json without the key. Off, Insomnia generates,
  loads and plays nothing. On, a start or an end asked for in the menu bar
  plays a short tone, made in memory with no sound file. Nothing plays for
  an end the user did not ask for (the timer, the backstop, Quit, a battery
  or thermal floor, crash recovery at launch), for an end request that
  found the session already ended another way, for `--session` commands,
  while every display sleeps or while the lid is closed. The lid is read
  when the tone would play, so a start or an end in the 2 s after a close,
  before the lid observer reports it, plays nothing either.
- freeze list (bundle ids), freeze every other app on/off (default off),
  mute on lid close on/off (default on). Under the mute
  toggle: on Mac laptops with Apple silicon or a T2 chip, closing the lid
  disconnects the built-in microphone in hardware, so recording with the lid
  closed needs AirPods or an external mic.
- one-time lid-close update. A config.json without `lidCloseDefaultsApplied`
  was saved by an earlier build. At launch it gets `freezeAllApps` off and
  `muteOnLidClose` on, the mark set, and is written back. When either value
  changed, the launch reconcile posts one "Lid-close settings changed"
  notification naming each change and where to change it back (Settings,
  When the lid closes and Edit Apps). It posts before taking the recovery lock, so a busy
  lock or an unreadable journal does not hold it back, and after the app
  installs its notification delegate. The app keeps the change in `lidCloseDefaultsNotice` so Settings
  shows the same line at the top of When the lid closes until dismissed. The
  mark stays set, so a setting the user turns back is never changed again. A
  missing `muteOnLidClose` in a config without the mark reads as off, as the
  earlier builds read it. A fresh install writes a config.json with the mark
  and the new defaults and shows no notice.
- agent list (bundle ids), turn App Nap off for them on/off (default off).
  Edit Apps shows the agent list and the freeze list as one list with one
  rule per app, Keep running or Freeze when lid closes, so an app is on
  exactly one list; "All other apps" is `freezeAllApps`. An app an older
  config.json names on both lists keeps running, as the freeze planner
  treats it: Edit Apps and the summary lines on the page show it once, as
  Keep running, and picking either rule for it takes it off the other list.
  Each list accepts up to 128 entries. Edit Apps checks capacity before
  moving an entry, identifies the full list and leaves both lists intact
  on refusal. Removing or keeping an existing entry works at capacity.
  For older lists of 129 to 1,024 entries, saves allow existing entries
  and removals. Before the first rewrite in each run, the app preserves
  the original bytes in an owner-only `config.json.over-limit-<local stamp>`.
  Larger lists follow unreadable configuration recovery, preserving the
  original file. The existing 1 MiB file limit also applies.
  An Apple app or Insomnia on the freeze list alone shows as
  Keep running too, since the planner never freezes it from the list, and
  its row's Remove button clears the entry.
- `lowPowerFloor`, `endFloor`, thermal rules on/off, the heat hold
  (`thermalHoldUntilNominal`, default on). A change to any of
  them, or to the lid option, during a session runs the floors at once:
  `SessionManager.config` calls `floorInputsChanged` when `Config.floorInputs`
  changes, and `AppServices` runs `reevaluateFloors` for it.
- launch at login (`SMAppService.mainApp`). macOS ties the login item to
  the bundle's signature and location, and `install.sh` ad-hoc signs a
  fresh bundle on every run, so an upgrade can drop the registration.
  config.json keeps `launchAtLoginInstall`, the code directory hash,
  bundle path and executable file identity (inode and birth time) of the
  install whose registration macOS last accepted. install.sh deletes the
  bundle and copies the executable in fresh, so even an unchanged or
  unsigned build reinstalled at the same path reads as a new install. At
  launch, with the flag on and `SMAppService.mainApp.status` neither
  enabled nor waiting for approval, that record decides: a different
  install means the reinstall lost the registration and the app registers
  again; the same install means the user removed the item in System
  Settings, and the app turns the flag off rather than put it back; no
  record (a config from before the field) means this is the first launch
  of a build that keeps one, itself a reinstall, so the app registers once
  and records the install. A user who removed the item while Insomnia's
  switch stayed on gets it back that once.
  Every outcome is logged. The Settings switch shows what macOS has on
  file (enabled or waiting for approval), not the flag; a registration
  waiting for approval shows a note with a button that opens System
  Settings > General > Login Items, and turning the switch off withdraws
  it; a register or unregister that throws shows its error under the
  switch. The flag and the install are persisted only when macOS accepted
  the change. The status is re-read when the Settings window appears and
  whenever the app becomes active, so an approval or removal made in
  System Settings shows without a relaunch. With the flag off nothing is
  registered or unregistered at launch.
- version and project page (Settings > General). The version line shows
  `CFBundleShortVersionString` from the running bundle's Info.plist, and the
  launch log line carries the same, so a bug report can name the version.
  A binary from `swift run` has no Info.plist and says so. Clicking the
  version opens the fixed project page at
  `https://github.com/homerwu2005/Insomnia` in the browser. The URL is built
  into the app, never read from a network answer. Insomnia makes no network
  requests and never checks for updates on its own or on a
  click; nothing is downloaded or installed. The upgrade is the installer
  run again (docs/install.md, Upgrades), because the recovery agent pins
  the installed build's code requirement and the installer needs the
  administrator password.

### 11. Menu bar UI: Compact

Insomnia always presents Compact: the menu bar carries only the eye. There
is no style picker, no duration panel, no inline countdown, and no
hold-to-end control. `menuBarMode` is kept in config.json for compatibility
and is always `compact`; an older config.json naming Pills, Minimal or
Popover, or holding an unknown value, reads as Compact and keeps every other
setting. The `compactMode` compatibility property always reads true and its
setter does nothing. One persistent NSStatusItem serves every state; the app
never hides, removes or reinserts it, so macOS and menu-bar managers such as
Thaw keep the same item identity.

Write `NSStatusItem.length` once per layout change. Per-frame updates
blocked the main thread for 8–130 ms per write during Control Center
synchronization in local measurements. macOS moves neighboring items.

**Idle.** A closed eye, and nothing else in the bar. Workday armed but idle
keeps the eye closed with a small transparent hole inside it, so the status
is distinguishable from "not armed" without changing the status item width.

**Running.** The eye is open. The countdown is shown only in the right-click
menu, with the configured style: minute-granularity time left
("Countdown: 2h 14m") or the session end time as `yyyy-MM-dd HH:mm`. The
bar itself
does not redraw every second.

**Double-click toggle.** "Start or end a session with a double click"
(`doubleClickToggles`) is on by default. A plain double click on the eye
starts the configured mode when idle and ends a running session; a plain
single click and Option-click do nothing. The interval uses a continuous
clock so a wall-clock adjustment cannot join two unrelated taps or split
a double click. Right-click opens the status,
browser actions, Settings, and Quit menu. The event monitor takes the press,
its drags and its release before SwiftUI sees them, so a Control-click opens
the menu and never reaches the eye's click.

**Motion.** The eye opens and closes on a spring; the pupil scales and the
lashes hand over so the lid lift is seen. Reduce Motion turns springs into
short crossfades. Rendering uses the system font and no custom images.

## Event sources (complete list)

| input | mechanism | cost between events |
|---|---|---|
| lid | IOKit, display changes, system and display wake, shared session timer | one check per 30 s during a session, plus retries for unavailable samples or registration |
| battery % | IOPS run loop source, system and display wake, shared session timer | one check per 30 s during a session |
| battery unreadable or subscription unavailable | re-read and restore the subscription as needed | one wake per 30 s while active and affected |
| thermal | `ProcessInfo` notification, system and display wake, shared session timer | one check per 30 s during a session |
| network path | `NWPathMonitor` | none |
| sleep setting | immediate read-back, one background check after 5 s, then the shared brightness timer | one regular check every 30 s during a session |
| session deadline | one in-app timer plus independent launchd recovery | recovery checks may wake periodically |
| countdown redraw | 1 Hz timer, stopped while lid closed or displays asleep; none with the end time | one wake per second while active and visible; none with the end time |
| displays asleep | `NSWorkspace` screensDidSleep / screensDidWake, and `CGDisplayIsAsleep` once at launch | none |
| Settings version link | opens the fixed project page in the browser on click; no network request from Insomnia | none |

## Repository layout

```
Insomnia/
  Package.swift
  Sources/Insomnia/
    InsomniaApp.swift
    main.swift
    Model/
      Config.swift
      RuntimeState.swift
      Session.swift
      UnfinishedCommandRecord.swift
    Store/
      OwnerOnly.swift
      Paths.swift
      Store.swift
    Core/
      AppServices.swift
      BackstopCommand.swift
      FloorRules.swift
      LaunchdBackstop.swift
      LidActions.swift
      Log.swift
      ProcessControl.swift
      ProcessExit.swift
      RecoveryLock.swift
      ResumeFrozenCommand.swift
      SessionCommand.swift
      SessionManager.swift
      SessionMath.swift
      Shell.swift
      SleepGuard.swift
    System/
      AppNap.swift
      AudioControl.swift
      BrightnessSampler.swift
      BrowserThrottle.swift
      CancellableCommand.swift
      ClosedLidSleep.swift
      CodeRequirement.swift
      DisplayPower.swift
      DisplaySleepObserver.swift
      Freezer.swift
      LidObserver.swift
      LidSimulation.swift
      NetworkMonitor.swift
      Notifier.swift
      PowerMonitor.swift
      ScreenAwake.swift
      ScreenLock.swift
      ShellTimeout.swift
      TimeChangeObserver.swift
    UI/
      AppIconArtwork.swift
      AppsSheet.swift
      BrandPalette.swift
      EyeLensGeometry.swift
      EyeMark.swift
      EyeMarkGeometry.swift
      L10n.swift
      LiveStatusSource.swift
      LoginItem.swift
      Motion.swift
      ReminderScheduler.swift
      RunningApps.swift
      SessionManager+Settings.swift
      SessionSounds.swift
      SettingsView.swift
      SettingsWindow.swift
      StatusItemController.swift
      StatusMenu.swift
      StatusRootView.swift
      StatusSource.swift
  Tests/InsomniaTests/
    AppNapTests.swift
    AppServicesBatteryTests.swift
    BrandingTests.swift
    BrightnessSamplerTests.swift
    BrowserThrottleTests.swift
    ClosedDisplayModeTests.swift
    ClosedLidSleepTests.swift
    CommandCancellationTests.swift
    ConfigTests.swift
    DeadlineTimerTests.swift
    DisplayPowerTests.swift
    DisplaySleepTests.swift
    EarlierBootLowPowerClaimTests.swift
    FloorRulesTests.swift
    FreezerTests.swift
    IntegrationWiringTests.swift
    KeyboardBrightnessRestoreTests.swift
    LaunchdBackstopTests.swift
    LidActionsTests.swift
    LidCloseCopyTests.swift
    LidObserverTests.swift
    LidSimulationGateScriptTests.swift
    LidSimulationTests.swift
    LocalInstallTests.swift
    LoginItemTests.swift
    LogPrivacyTests.swift
    MenuBarCountdownOptionTests.swift
    MenuClickEventTests.swift
    MinimalConfigTests.swift
    NetworkMonitorTests.swift
    OwnerOnlyTests.swift
    PackagingTests.swift
    PmsetParsingTests.swift
    PowerMonitorTests.swift
    PrivateDisplayGuardTests.swift
    PrivilegedCommandLockTests.swift
    ProcessExitTests.swift
    ProcessIdentityTests.swift
    ReconcileLidGatingTests.swift
    ReconcileTests.swift
    RecoveryLockTests.swift
    RecoverySafetyTests.swift
    RecoveryScriptTests.swift
    ResumeFrozenCommandTests.swift
    ScreenAwakeTests.swift
    ScreenLockTests.swift
    SessionCommandTests.swift
    SessionManagerCleanupTests.swift
    SessionMathTests.swift
    SettingsTests.swift
    ShellTimeoutTests.swift
    SleepCheckTests.swift
    SleepGuardReadBackTests.swift
    StatusMenuGeometryTests.swift
    StatusMenuWarningTests.swift
    StillRunningCommandTests.swift
    StoreTests.swift
    TestFilterHygieneTests.swift
    TestIsolationTests.swift
    TestScripts.swift
    TestSupport.swift
    TimeChangeTests.swift
    TrapProbe.swift
    UIFeedbackTests.swift
    UIStatusTests.swift
    UndoClearFailureTests.swift
    WorkdayRaceTests.swift
    WorkdayWaitingIconTests.swift
  scripts/
    build-app.sh           build, bundle (backstop.sh sealed inside), codesign
    install.sh             build-app.sh, sudoers, launchd
    uninstall.sh           reverse all of the above, restore sleep
    backstop.sh            standalone restore from JSON
    simulate-lid.sh        file trigger for the lid-close action path (debug and
                           INSOMNIA_LID_SIMULATION=1 builds only)
    run-tests.sh           daily tiers and the full gate with state hygiene
    check-lid-simulation-gate.sh
                           verify the lid-simulation build gate
    generate-app-icon.sh   generate the app icon assets
                           (generate-app-icon.swift is its generator)
  docs/spec.md
  docs/install.md          install, upgrade and uninstall steps
  docs/lid-close.md        lid-close actions and their defaults
  docs/recovery.md         recovery details and manual attention
  docs/extras.md           network monitoring, Chrome, configuration and privacy
  skills/                  agent playbooks: install-insomnia, maintain-insomnia
  README.md                short overview that links the docs
```

## Install

```
git clone https://github.com/homerwu2005/Insomnia.git && cd Insomnia
./scripts/install.sh      # asks for sudo once, for the sudoers file
```

Then set up the app rules in Settings, and start a session.

## Manual test plan

Run under supervision on a ventilated surface using disposable work. The
checklist below is a test plan; record a release's results in the release
validation record.

1. **First launch.** Confirm the status item is visible to the right of the
   notch on first launch.
2. **Stays awake.** Start 30m session, close lid, wait 5 minutes, ping the Mac
   from the phone or check the heartbeat log. Open lid: session still running,
   sleep still disabled until end.
3. **Restores.** End session → `pmset -g` shows `SleepDisabled 0`. Quit → same.
   Timer expiry → same, plus notification.
4. **Backstop.** Force-quit a supervised disposable session, then verify
   deadline recovery and retry after an injected restore failure. Separately
   test reboot/login with valid, expired, and dirty journals; the polling
   agent honors a valid future deadline rather than unconditionally ending
   every session at login. Saved audio requires the app to reopen.
5. **Freeze.** Slack and WhatsApp on list, close lid, `ps -o stat` shows `T`
   for their whole trees. Open lid → running, reconnected, no relaunch.
6. **Protected apps.** Put a test app on both the agent and freeze lists.
   Verify the app and its helpers stay out of the freeze plan.
   An older journal still uses the normal identity checks for resumption.
7. **Mute.** Volume 60%, close lid → muted. Open → 60%, unmuted. With a
   headset as the output, close the lid, unplug the headset, open the lid
   and choose End: the notification and the menu name the headset as still
   muted. Plug it back in → its volume comes back and the menu line goes.
   Repeat, but Quit with the headset unplugged, plug it in, then launch
   Insomnia → restored at launch.
8. **Chrome occlusion.** Lid closed, Playwright attached to headed Chrome:
   read `document.visibilityState` and measure `setInterval` drift. Repeat with
   both flags. Decide whether feature 5's browser section stays.
9. **Network outage.** Simulate loss of the default path. Verify a single
   notification and an unavailable menu status, including on repeat events.
10. **Recovery.** Simulate restoration. Check the recovery notification,
    last gap and a single timing record in `handoffs.log`. Verify no network
    name, password prompt or terminal input appears.
11. **Floors.** Set `lowPowerFloor` above current charge → Low Power Mode on.
    Plug in charger → off. Set `endFloor` above current charge → session ends.
12. **Thermal.** Exercise injected thermal events first; verify responses to
    `serious`, `critical`, and recovery: Low Power Mode stays on at `fair`
    after `serious` and goes off at `nominal`. Do not intentionally overheat
    the Mac.
13. **Darken.** Brightness 70%, keyboard backlight on, close lid → both go to
    0 (check `state.json` has `savedDisplayBrightness` and
    `savedKeyboardBrightness`). Open → both back, journal entries gone. Repeat
    with the lid open using `scripts/simulate-lid.sh closed` then `open`
    during a session; the log shows `lid SIMULATED closed (file trigger)`.
    That needs a build with the watcher compiled in (installed with
    `INSOMNIA_LID_SIMULATION=1 ./scripts/install.sh`, which `build-app.sh`
    reads; it logs "Lid simulation build" at launch). A normal install ignores the trigger:
    the watcher is compiled out so a file written by any other program
    running as the user cannot replay the lid actions. Verify that locally
    with `scripts/check-lid-simulation-gate.sh`, which builds both ways and
    checks the watcher class and its log lines are absent from the plain
    binary and present with the define. A binary nm or
    strings cannot read fails the check rather than counting as absent.
    Quit while closed → both restored. Force-quit while closed, reopen the app
    → restored at reconcile, and `backstop.sh` alone leaves both keys in place.
14. **App Nap.** With the setting on and Terminal on the agent list, `defaults
    delete com.apple.Terminal NSAppSleepDisabled`, start a session → `defaults
    read` shows 1 and `state.json` has an `appNapOverrides` entry without
    `previous`. End → the key is gone, entry gone. Repeat with the key set to
    0 → put back to 0. Force-quit during a session → `backstop.sh` alone puts
    it back. Set the key to 1 by hand, empty `appNapOverrides`, run
    `uninstall.sh` → it prints the `defaults delete` command and continues.
15. **Meeting apps.** Freeze-all on, a Zoom or Teams call running on AirPods
    and Wispr Flow or Granola taking notes. Close the lid → none of their
    processes shows `T` in `ps -o stat`, the call and the notes continue,
    other Dock apps are frozen, sound is muted.
16. **Upgrade notice.** Install over a build whose config.json has
    `freezeAllApps: true` and `muteOnLidClose: false`. First launch → one
    "Lid-close settings changed" notification, the same line at the top of
    When the lid closes in Settings, both settings changed, config.json has
    `lidCloseDefaultsApplied: true`. Turn freeze-all back on, relaunch → no
    notice, still on. Dismiss removes the Settings line. A fresh install
    shows no notice.

## Open decisions (defaults chosen, change if you disagree)

- `pmset -a` (all power sources) rather than `-b` for `disablesleep`, so
  behaviour is identical whether or not a charger is attached.
- Default `lowPowerFloor` 40%, `endFloor` 10%.
- Turning App Nap off for agent apps is opt-in and the previous value is put
  back at session end. Values older builds wrote without a record are listed
  by uninstall, never deleted by it.
