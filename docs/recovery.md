# How recovery works

The [README](../README.md#how-recovery-works) has the short version. This page
has every case.

Insomnia records pending changes in a recovery journal. On session end, the app
attempts to undo them. An independent `launchd` agent checks every minute and
can attempt recovery after the app exits unexpectedly, once the saved deadline
has passed. It leaves a valid, unexpired session alone.

### Starting and recovering a session

The live name `session.json` commits a start. While holding the recovery
lock the app arms the agent, records the sleep change in `state.json`,
disables sleep and immediately checks for `SleepDisabled 1` in `pmset -g`.
It publishes the live name last,
after checking the deadline and any cancellation. A new session would
make the agent skip recovery. After arming the agent and before disabling
sleep, the app therefore retries unfinished work under the same lock. A
failed retry blocks the start and preserves outstanding entries. Audio
devices confirmed disconnected and brightness settings whose private API
is unavailable can wait across sessions.

A zero, a missing value or a failed command during the immediate check
triggers recovery. A successful start or resume releases the lock and
continues with a background check after five seconds. Ending the session
cancels its pending check. A result from a previous session cannot
authorize a change to the next one.

If a check finds sleep enabled, Insomnia takes the lock, confirms the
session and journal still belong together, and reads the setting again.
If it still reads zero, Insomnia journals the change, sets it again and
checks the result immediately. Five seconds after a successful correction
it checks once more without writing. If sleep is back on again, the menu
shows **Sleep is not held** and Insomnia requests a notification once per
session. Regular 30-second checks continue. A failed background read alone
cannot authorize a write or clear a warning.

The journal records which setting Insomnia owes the user on exit. The
running app keeps the verification result separately for each session.
The menu distinguishes an enabled setting awaiting its first recheck
from a hold confirmed at the last check. Opening the menu does not run a
power command. A failed first read shows **Sleep status unavailable** unless
a known failure already takes precedence. After an earlier failure, an
immediate successful correction changes the warning to **Sleep correction
awaiting verification**. The next successful independent check clears it.
The running app also includes these warnings in the single-line CLI status.
An offline CLI has no live verification result. When no session is live,
it also reads the journal. Both paths report `sleep not restored` or
`sleep restoration awaiting verification` alongside the idle status.
**Retry recovery** remains available after the session ends. A pending
verification repeats only the sleep check and leaves Workday enabled.

| Records under the lock | Recovery decision |
|---|---|
| No session, no pending entries | Idle |
| Journal entries without a live session | Undo pending changes, including an interrupted start |
| Committed, live session | Resume in the app, leave running in the agent |
| Expired, invalid or retired session | Retire the live name and finish recovery |
| Temporarily blocked startup check | Show **Recovery pending** in the menu and `recovery pending` in the CLI. Retry the check |

If the journal disappears during a session, the app checks the session
identity under the lock before restoring the last saved snapshot. It
checks for loss at the periodic sleep check and at the start of a recovery
transaction, including End. A failed write blocks completion. A damaged
or inaccessible journal stays in place.

If both live files disappear together, the process that committed the
current session can still end it. Under the lock it checks that both
entries are absent, no retirement marker exists and its UUID, confirmed
sleep claim and journal snapshot still belong to that session. It writes
the snapshot back before undo. It cannot restart the session from memory
or use this fallback after a relaunch.

After a crash, the only remaining evidence may be a valid session UUID
and its `sleepClaim` flag. When recovery is due, the app or agent first
writes a sleep entry and then retires the session. The flag alone cannot
recover lost device settings, process identities or app preferences.
Review those manually if the journal was lost. Legacy sessions have no
such flag. The agent never infers ownership from their deadlines alone.

The app and agent reject a saved session if its end is at or before its
start, its duration exceeds 365 days, or its start is more than five
minutes ahead of the local clock. Both compare whole seconds against the
saved start. A clock correction from 10:30 to 10:10 during a session
started at 10:00 keeps it running. A correction to 09:54 ends it.
Changing only the time zone does not change the absolute timestamps.

When the app discovers a rollback at launch, it quarantines the rejected
session and handles the end like a timer expiry. As during a running
session, the app restores sleep first and releases the lock before checking
the lid and external displays. An invalid duration, a retired record or
unreadable bytes alone cannot trigger a request to put the Mac to sleep.

The app checks during startup, when resuming a saved session, on clock
changes and display wake, and at the regular 30-second sleep check. An
invalid active session follows the normal end and retry path under the
recovery lock. The rejected file is moved aside for inspection. If the
agent has already removed or quarantined the file, the app stops its
session services and restores only outstanding journal entries. A failed
file lookup alone does not establish that the file is gone. During a read
failure, new session mutations and reminders are blocked. The existing
display assertion retains its timeout. The next successful recheck of the
same live session refreshes the assertion and reminder schedule. An
already scheduled five-minute reminder retries an unavailable session
read every three seconds for the remainder of its original minute. An
end request or replacement session cancels it.

Only one GUI can use a support directory. The recovery agent and command
line still run independently. A new session gets a UUID. If an old end
request finds a replacement under the recovery lock, it stops local
monitoring and leaves that session and its journal intact. Relaunch the
app to resume the replacement.

### When the clock changes during recovery

Once recovery starts, correcting the clock must never turn the same
session back into a running session. The app and agent use the recovery
lock to retire the live name before changing system settings. The journal
remains the list of work to finish, including brightness or audio changes
that need the app.

- The agent moves a session with an invalid time range to
  `session.json.unreadable-<time>`. For a normal expiry or forced end
  it uses `session.json.ended-<time>`, even if the journal is clean or
  missing. Both paths record a failed move in the same way. It removes
  that ended copy on success in the same run. An interrupted or incomplete
  run leaves the copy for inspection. Neither kind of copy can resume.
- If a regular file cannot be retired, for example because it is immutable,
  an empty `session.json.retired` directory records the decision. The app
  and agent reject that session even if its dates become valid again.
  A retry can clear the marker once the live file has gone. A new start
  cannot overwrite a marked session.
- If a damaged journal blocks recovery after an end decision, the app
  and agent keep both files and record retirement separately. Preserve
  the journal for repair. It may contain the only remaining evidence of
  pending work. Once repaired, the next recovery can finish the undo.
  The app retries a failed move even when no settings remain to restore.
- If the directory also refuses writes, no process can persist this
  decision there. Recovery still attempts to restore sleep. Resolve the
  file permissions and retry recovery before relying on the saved session.

### Actions during recovery

The app can learn about an agent cleanup after a lid or battery event
has already arrived. Before a new lid action, a session power change or a
sleep reassertion, it checks the saved start and deadline under the lock
against the running session at whole-second precision. A missing, replaced,
retired or unreadable session cannot authorize these changes. The same
check protects queued lid undo, audio reconnects, delayed brightness
writes and changes to Low Power Mode. The end and launch recovery paths
can still undo outstanding entries after retiring the session. A warning about lost sleep protection can be shown even
when a busy lock prevents the corrective write.

A configured screen lock runs when the lid observer accepts a close.
It needs no journal entry, so it can run even if the journal is unreadable
or a recovery command is still running. Replaying deferred changes skips
the screen lock.

### Checking the sleep setting

After the sleep restore command succeeds, the app and the recovery agent
save `sleepRestorePendingVerification` before querying `pmset -g`. With
that marker on disk, even an interrupted check resumes by reading the
setting without repeating the write. A confirmed `SleepDisabled 0` clears
the sleep entry before other recovery work starts. If the journal cannot
be written, a later run may have to repeat a command.
If this persists, check `pmset -g` and other power managers. Resolve any
conflict before re-enabling sleep. Once the value reads 0, the next check
clears the entry. Commands that actually failed remain eligible for retry.

While verification is pending, the menu reports that the result is
unknown. Opening the menu after the agent clears the sleep entry removes
the corresponding warning and preserves unrelated errors.

The backstop can restore sleep even if it cannot write its diagnostic log.
It skips unsafe destinations such as symlinks, hard-linked files, directories
and named pipes. The recovery journal still records outstanding changes.
A missing log line alone cannot confirm whether recovery succeeded.

Use UTF-8 JSON objects without a byte order mark for session and journal
files. Swift and the system property list tool can disagree about a
repeated field. Both paths reject duplicate recovery keys, including
escaped spellings, at the root and within each frozen process, audio
output or App Nap entry. Different entries can use the same keys. The
scripts compare array lengths with the original JSON and check every
entry before undo. They also check which power flags are present in the
original file. Missing and null flags default to false. If the system
tool cannot read the type or value of a present flag, recovery stops
before issuing commands and keeps the journal for another attempt.
The uninstaller repeats this check even when recovery reported success.
Invalid journal data blocks automatic undo.

Insomnia checks the file size before loading configuration, session and
journal files. Each has a 1 MiB limit. An oversized journal stays in place
for inspection and blocks automatic recovery. A journal within that byte
limit can contain up to 256 entries per list. If an older build wrote more,
the backstop still respects a valid session. Once recovery is due, it can
restore sleep when the top-level checks pass and `sleepDisabledByUs` is
true. It clears that flag only after success, leaves the other items for
the app and reports incomplete recovery. Open Insomnia to finish recovery.

A symlink at `session.json` cannot keep a session alive. The backstop
leaves the link untouched, attempts recovery from the regular journal and
reports the link. A symlink at the journal, support directory or recovery
lock blocks recovery. For regular session and journal files, hard links
and files owned by another account trigger the same handling as symlinks.
Installation and removal stop if either recovery file fails these checks.
Check the paths before retrying.

The app and backstop use the same lock so they do not restore and rewrite the
journal over one another. Failed restoration keeps the relevant entries;
unreadable journals are preserved instead of treated as clean. A regular session file
that does not parse counts as expired and is renamed to
`session.json.unreadable-<time>` beside it, never deleting or overwriting
anything: the app does this at launch, before restoring whatever the journal
holds, and says where the file went. The agent also archives malformed and unreadable regular files
before attempting any undo. Restoring read access later cannot turn the
archived copy into an active session. A nonregular entry such as a FIFO
is never opened and the agent moves it aside only after cleanup succeeds.
The app says where it went. If the rename fails, the
app keeps trying it and will not quit until the file is gone.
`uninstall.sh --purge` removes the renamed copies that are regular files;
without `--purge` they stay. Purge skips a linked or unowned Insomnia log
directory. Scratch files must match the complete generated name, including
the expected suffix. In owned recovery directories named
`.backstop-resume.XXXXXX`, cleanup removes only the regular, single-link
files `in` and `out` owned by this user and removes the directory if empty.

**Recovery is not "everything always gets undone."** The backstop does not
monitor battery or temperature. Saved audio needs the app to reopen, and
unconfirmed process freezes may need manual inspection. If a warning remains,
resolve it before leaving the Mac unattended. macOS manages all network
connections independently. The real-Mac crash, reboot
and installation checks are listed in [Contributing](../CONTRIBUTING.md).

## Recovery limits and manual attention

- **Low Power Mode retries.** A failed change or a busy recovery lock
  schedules a fresh check. The app rechecks ownership and evaluates the
  latest battery, thermal, settings and confirmed lid inputs. An expired
  or replaced session cannot authorize a queued change.
- **Process ownership:** automatic resume checks the recorded process start
  time and boot session. Each failed or unverifiable result retains the
  original entry and its identity, even when another entry has the same
  PID. The app journals each pid before it sends SIGSTOP,
  and sends nothing when that write fails. The identity is added only after
  the kernel accepts Insomnia's own stop. If the stop was not yet visible,
  this run remembers that exact identity. On lid open or session end it
  checks the identity again and cancels the stop even if the target still
  looks running. A failed cancellation remains journaled for retry. After a
  restart, automatic recovery requires a matching, stopped process.
  If the confirming write fails, the app sends
  SIGCONT at once to each pid it just stopped whose identity still matches,
  even one that does not show as stopped yet: SIGCONT also cancels a stop
  that is still pending. It then drops those entries from the journal,
  shows the failure in the status menu, and stops counting them as frozen
  even if the disk refuses that write too. If the app dies between the stop and that write,
  the stopped pids stay journaled without identity, like entries from builds
  that recorded the pid alone, and are not automatically resumed while
  stopped. Verify the live process and whether it should be resumed; never
  blindly signal a PID from an old log.
- **Identity is not an atomic guarantee:** the app checks start time to the
  microsecond, and the backstop asks the app binary in its own bundle
  (`Insomnia --resume-frozen`, the installed app's for a checkout's copy of
  the script) to do the same check and send the signal for
  every entry that records microseconds, all such entries in one call with a
  30-second limit. The entries go to the binary on standard input, so a long
  journal cannot exceed the argument size limit. The backstop never signals those entries itself. It keeps
  them when the binary is missing, does not finish in time, or answers
  anything but one expected line per entry. It runs the binary only when
  that bundle declares `InsomniaResumeFrozenVersion` in its
  `Info.plist`, so it never starts an older build. The binary holds the
  recovery lock while it can still send a signal and ends itself after the
  same limit, so a backstop run that is killed mid-call leaves no helper
  that could act later without the lock. For a different protocol version,
  `uninstall.sh` prefers the installed bundle's verified, sealed backstop.
  Without that copy, use a trusted checkout. Its backstop keeps entries
  requiring an incompatible binary and blocks removal. A writable script
  in Application Support is never executed. Entries written by builds before
  microseconds were recorded keep the one-second `ps` comparison in the
  shell. A lookup and a signal are still separate operations, one pid at a
  time.
- **Script timeouts.** The recovery, install and uninstall scripts measure
  command deadlines and grace periods using the system Perl
  `Time::HiRes` monotonic clock with an empty environment. If that clock
  cannot be read, a finite number of relative sleeps bounds the polling.
  Slow polls can extend that fallback. Clock corrections do not reset it.
- **Stuck power commands:** a `sudo pmset` that has not finished after 20 s
  is sent SIGTERM, never SIGKILL: killing sudo could leave a root pmset
  changing power settings after the journal has moved on. If it is still
  running 3 s later the transaction stops where it is, as the backstop's
  does. The journal retains unfinished entries and the
  recovery lock stays held until the command exits. The command holds the
  lock itself (its stdin is a descriptor on the lock file), so if Insomnia
  crashes or is force-quit meanwhile, the backstop still waits for the
  command instead of running an undo the command would then override. A
  notification and a menu warning give the pid and `sudo kill <pid>`; the
  warning goes away when the command exits. The pid is also written to
  `unfinished-command.json` with the command's start time and boot
  session. A relaunch that finds the lock busy names the command in the
  menu. It gives the pid and `sudo kill`, in one notification as well,
  only while that pid still has the recorded start time and boot session;
  otherwise it says the command has exited, since the pid may now belong
  to another process. The relaunch tries again 30 s after each refusal.
  Once the command has exited, it resumes a session that has not expired,
  with its battery floors, and checks Low Power Mode the way it does after
  its own command exits, described below. A session the user starts
  before that next try gets the same check. Until the command exits,
  Insomnia refuses to quit or start a session, and records any end or lid
  event it refuses. For a late successful exit, sleep restoration still
  requires the readback described above. Low Power Mode restoration
  completes on exit 0. Insomnia clears confirmed entries under the lock. If that journal write fails, the menu says so and the
  undo runs again; the line goes once a later write clears the entry. Any
  other exit counts as a failure. Then a pending end runs again.
  Otherwise Insomnia reads Low Power Mode. If it reads off, Insomnia runs
  its own `lowpowermode 0` and forgets the mode only once that succeeds.
  A refused lid event waits for a fresh reading and the 2 s debounce.
  Battery and thermal rules can retry during that wait and run again
  after the lid event settles. If the mode cannot be read or
  switched off, or the journal cannot be written, it tries again every
  30 s while the session lasts.
- **Audio:** the backstop preserves volume/mute entries but cannot restore
  CoreAudio. Reopen the app for recovery. An output device that is not
  connected keeps its entry until it reconnects, and uninstall stops while
  one is waiting: connect it and open Insomnia, or choose "Stop waiting for
  <device>" in the menu.
- **Sleep disabled by something else:** at launch, with no session and no
  journal entry, a `SleepDisabled 1` in `pmset -g` is left alone: Insomnia
  did not set it and only its owner should undo it. The menu shows a warning
  and a notification gives the command, `sudo pmset -a disablesleep 0`.
  Ending an Insomnia session sets it to 0 whoever set it.
- **Low Power Mode:** Insomnia checks the existing setting so it does not
  claim ownership of an already-enabled preference.
- **App Nap:** off by default. When the setting is on, Insomnia journals each
  agent app's previous `NSAppSleepDisabled` value before writing it and puts
  it back at session end, in the backstop, and in uninstall. An invalid
  identifier, including a path or the global preferences domain, stays
  in the journal. Other valid entries can still be restored. Values an older
  build wrote without a record are not guessed at: uninstall prints the
  `defaults delete` command for each one and continues. This check skips
  invalid domains, including the global domain and multi-line entries,
  before reading preferences or printing any suggested command.
- **Uninstall:** refuses to remove recovery machinery while unresolved changes
  remain. A failed uninstall is not confirmation that power settings are normal.
