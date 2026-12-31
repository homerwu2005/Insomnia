<p align="center">
  <img src="docs/assets/eye-open.svg" alt="Insomnia: an open eye with a round pupil and five lashes above it" width="112">
</p>

<h1 align="center">Insomnia</h1>

<p align="center">
  <strong>Keep your Mac awake. Give the session an end time.</strong>
</p>

<p align="center">
  A macOS menu bar app for timed awake sessions. Insomnia is an eye icon that
  lives in your MacBook menu bar. It has no Dock icon and no main window. Set
  how long your Mac stays awake, choose what happens when the lid closes, and
  see when something could not be undone.
</p>

<p align="center">
  <a href="https://getinsomnia.app"><strong>Website</strong></a> ·
  <a href="#install"><strong>Install</strong></a> ·
  <a href="#using-it"><strong>Using it</strong></a> ·
  <a href="#what-happens-when-the-lid-closes"><strong>Lid close</strong></a> ·
  <a href="#how-recovery-works"><strong>Recovery</strong></a> ·
  <a href="SECURITY.md"><strong>Security</strong></a>
</p>

<p align="center">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/License-MIT-536D78?style=flat-square"></a>
  <img alt="macOS 26 or later" src="https://img.shields.io/badge/macOS-26%2B-303336?style=flat-square">
  <img alt="Experimental source build" src="https://img.shields.io/badge/Status-experimental-536D78?style=flat-square">
</p>

> **Use a stable, well-ventilated surface, not a closed bag.** Insomnia is
> experimental. Recovery can fail, and a running timer is not a safety
> guarantee.
> [Apple's ventilation guidance](https://support.apple.com/en-us/102336)

## Install

Requires macOS 26 or later on an Apple Silicon Mac, and Xcode with Swift 6.2
or later. Insomnia is installed from a checkout of this repository: there are
no release archives or nightly builds, and `scripts/install.sh` builds the app
from the source beside it.

```bash
git clone https://github.com/homerwu2005/Insomnia.git
cd Insomnia
./scripts/install.sh
open "$HOME/Applications/Insomnia.app"
```

Run the installer as the desktop user. During the sudoers step, `sudo` may
prompt for your macOS administrator password. Insomnia never receives it.
Keep the app closed while the scripts replace or remove it. If a launch
was blocked during maintenance, open the app again after installation. Read
[docs/install.md](docs/install.md) for the full steps and the files it changes.
To update, pull the new source and run `./scripts/install.sh` again. To remove
the app, run `./scripts/uninstall.sh` from the checkout.

<details>
<summary><strong>What the installer changes on your Mac</strong></summary>

The installer uses `sudo` to write the system sudoers rule. Run the script
from the desktop account that owns the app, without a `sudo` prefix.
The installer sets up the following components.

- The app, at `~/Applications/Insomnia.app`.
- A **recovery agent**, a `launchd` job that runs every minute. If the app is
  gone when a session should have ended, the agent tries to undo the
  session's changes.
- A **sudoers rule** at `/etc/sudoers.d/insomnia-<uid>`. A sudoers rule decides who
  can run what with `sudo`. This one lets your user account, not just
  Insomnia, run these four commands without a password. The account is named
  by the numeric uid the installer reads from the OS, not by the inherited
  `USER` variable:

```text
/usr/bin/pmset -a disablesleep 1
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset -b lowpowermode 1
/usr/bin/pmset -b lowpowermode 0
```

Any program running as you can use that rule too, so review it before you
install. [docs/install.md](docs/install.md#what-gets-installed) lists every
file and explains how upgrades replace them.

</details>

## Using it

1. **Start.** Configure **Time** and **Run Mode** in Settings, then start
   from the right-click menu (**Start session**) or by double-clicking the
   eye. In **Hours** mode, **Time** chooses the default session length.
   In **Workday** mode, starting turns on Workday mode: it runs Monday to
   Friday from 07:00 to the configured end hour (19:00 by default) in the
   OS time zone. It stays on until you stop it or quit;
   automatic starts require a physically open lid. Opening it during the
   window can start a session for the remaining time, even with an
   external display connected. If a scheduled check catches a brief close,
   Insomnia checks again after two seconds so a quick reopen can still
   start today's session. It rechecks the lid and schedule while starting.
   If macOS cannot report the lid
   state, Insomnia waits 30 seconds before checking again. It only starts
   once the lid is confirmed open. A manual start waiting for the recovery
   lock shows **Session starting**. Use **End session** or double-click
   again to cancel it.
2. **End early.** Double-click the eye or right-click the menu bar item and
   choose **End session**. Ending also closes Workday mode. The eye opens
   while a session runs and closes when it ends; Workday waiting is shown as
   a small hole inside the closed eye.
3. **Settings and status.** Right-click the eye. Settings > General has
   **Time** (the default session length), **Run Mode** (Hours or Workday),
   **Countdown** (time left or end time in the right-click menu), the
   double-click switch, and the version. Click the version to open the
   project page at `https://github.com/homerwu2005/Insomnia` in your browser.
   Insomnia makes no network requests; the URL is fixed in the app and only
   a click opens it. Quit asks Insomnia to undo the session first, and it
   refuses while a change is still waiting to be undone. Saved audio for an
   output that isn't connected doesn't hold it up. Insomnia restores that
   output if it reconnects while the app runs, or at the next launch.
4. **Double click.** "Start or end a session with a double click" is on by
   default in Settings > General. A plain double click on the eye starts the
   configured mode when idle and ends a running session. A plain single click
   and Option-click do nothing; right-click opens the menu. The menu also has
   **Start session** while idle.
5. **Sounds.** "Play a sound when you start or end a session" in Settings >
   General plays a short tone when you start or end a session from the
   menu bar. It is off by default, and while it is off Insomnia makes no
   sound and loads none. A session that ends without you asking (the
   timer, the recovery agent, Quit, a battery or heat rule, recovery after
   a crash) makes no sound. Nothing plays while the displays sleep or the
   lid is closed, and `--session` commands make no sound.
6. **From a script or an agent.** The app's binary drives the running app:

   ```bash
   INSOMNIA=~/Applications/Insomnia.app/Contents/MacOS/Insomnia
   "$INSOMNIA" --session start 7200    # two hours
   "$INSOMNIA" --session status
   "$INSOMNIA" --session end
   ```

   `start` takes a duration in seconds for one session and leaves the default
   settings alone. Both `start` and `end` require the app to be running.
   Only one menu bar instance can use the same support directory.
   Command-line calls and background recovery can still run alongside it.
   The usual battery and heat rules apply. Ending also turns off Workday mode.
   If the CLI times out waiting for a reply, check `--session status`
   before retrying. A change already in progress can finish after timeout.

   `status` prints one line. A running session shows its deadline and time
   remaining. The running app adds a warning if sleep prevention fails,
   a correction needs verification or the setting cannot be read.
   Between sessions, Workday mode reports `workday waiting` and
   includes the next scheduled check when available, for example
   `workday waiting until 2026-12-21 07:00`. While an automatic start is
   in progress the CLI reports `workday starting` and the menu shows
   **Workday starting**. If an automatic start fails,
   the menu and CLI show the same short local retry time
   (`yyyy-MM-dd HH:mm`), for example `workday start failed; retry at 2026-12-21 10:00`.
   A failed lid reading shows `workday lid state unknown; retry at …`
   with the same local retry time as the menu. Unrelated settings changes
   leave the retry time unchanged, and a retry is not shown while a session
   runs or after its time has passed.
   The running app reports `session starting` or `session ending` during
   transitions. If it reports `recovery pending`, check the menu warning
   and use **Retry recovery** after resolving the issue. At launch this
   retries the check for a saved session, as does a double-click on the eye
   while that check is pending. During cleanup it retries the end.
   The five-minute reminder can retry within its original minute if the
   file is temporarily inaccessible. An end request cancels the reminder. Retrying an
   automatic end keeps Workday enabled. An explicit `--session end`
   also turns Workday off.
   When idle with Workday off it reports `no session is running`. If sleep
   recovery is still pending, the idle or Workday line adds `sleep not restored`
   or `sleep restoration awaiting verification`. Choose **Retry recovery**
   in the menu. When verification is pending, the app checks the setting
   again without repeating the sleep command. With no compatible app running,
   `status` reads the saved session and checks the recovery journal if there
   is no live session. Workday mode ends when the app quits.

   Scripts can check `InsomniaSessionCommandVersion` in the bundle's
   `Info.plist` for version 2 before invoking these commands. Builds
   predating the command interface open the menu bar app instead.

You don't have to close the lid, and opening it doesn't end the session.
When the timer or a battery or heat rule ends a session, Insomnia asks
macOS to sleep after confirming that the lid is closed and there is no
external display. Missing laptop readings trigger bounded retries. See
[closed-lid behavior](docs/lid-close.md).

Insomnia stops system sleep, not display sleep, so the display still turns off
when idle. If your Mac then asks for a password, agents that drive the screen
stop at the lock screen. **Keep the screen on and unlocked** in Settings >
General holds the display awake during a session, like `caffeinate -d`, so the
screen saver never starts and the screen never locks while idle. With the lid
closed, the display goes to brightness 0 instead of sleeping. **Lock the
screen** under When the lid closes still locks the screen when you close the
lid. When the session ends or Insomnia quits or crashes, macOS drops the hold,
and the display sleeps and locks as before. Insomnia never changes the lock
setting. The switch is off by default because anyone who opens the Mac during a
session finds it unlocked, unless a lid close locked it.

On battery power, Insomnia turns on Low Power Mode below 40% and ends the
session below 10%. Those are the defaults. You can change both in Settings,
and an end floor of 0 turns the battery end off. During a session, Insomnia
rechecks the battery, charger and thermal state every 30 seconds and on wake,
even if notifications stop.
The heat rules enable Low Power Mode for battery use at serious heat and end
the session at critical heat on either power source.
They are on by default, and Settings can turn them off. All of these rules
only work while the app runs.

Before your first session, check Settings. Then run a short session you can
watch, and read `~/Library/Logs/Insomnia/insomnia.log` afterward.

## What happens when the lid closes

<p align="center">
  <img src="docs/assets/lid-actions.svg" alt="Illustrated Settings defaults: Slack, WhatsApp, and Discord on the freeze list, screen lock off, mute on. During a session, lid close applies configured actions; reopening attempts to resume verified owned freezes and restore saved audio. The session continues. Without an active session, lid changes do nothing." width="880">
</p>

During a session, closing the lid does each of these, and opening it tries
to undo them. The timer keeps counting down while the lid is closed.

If you close the lid while a manual start is in progress, Insomnia checks
that it is still closed before acting. The session must start successfully
and the lid change must pass the two-second confirmation. If you reopen
and close it again, a confirmed close cancels a queued restore.
Insomnia also checks the lid on wake and on its regular 30-second check
during a session. These checks can catch a missed notification after a
delay. For immediate protection, lock the screen before closing the lid.

- **Display and keyboard light go off.** Insomnia saves their brightness
  first. Each start takes its own open-lid brightness sample when possible.
  A recent adjustment can cancel the second brightness write after opening.
  With sleep turned off, macOS no longer does this by itself.
- **Apps on the freeze list are frozen.** Freezing sends an app's processes
  `SIGSTOP`, which pauses them until `SIGCONT` on lid open. The list starts
  with Slack, WhatsApp and Discord. Edit Apps in Settings sets each app to
  keep running or to freeze, and "All other apps" keeps running by default.
  Set to freeze, it still skips meeting, recording and dictation apps: Zoom,
  Teams, Webex, FaceTime, Wispr Flow, Granola, Otter, OBS and Loom.
  If a selected app launched an Apple app, a configured agent or Insomnia,
  freezing stops at that protected app and skips its helpers.
  Edit Apps accepts new entries up to 128 per list. Older lists can
  keep up to 1,024 existing entries. If a list is full, adding
  or moving an app into it leaves the original rules unchanged.
  Insomnia can record up to 256 frozen processes. If the next app and
  its helpers cannot all fit, that group keeps running.
- **The screen can lock.** Off by default. With "Lock the screen" on in
  Settings, closing the lid locks the screen and opening it asks for your
  login password. Apps, command-line agents and browser automation keep
  running, but agents that work through the screen, such as computer use, wait
  until you sign in. Off, the Mac stays signed in with the lid closed. A lid
  closed on an external display locks only once the display is unplugged. It
  requests the lock before waiting for recovery work, even if the recovery
  journal cannot be read. It uses a private macOS call that can fail.
  If Insomnia cannot read your lock preference, it warns you in the menu
  and Settings. Lock manually until you have checked the setting.
  If the lock fails, Insomnia requests a notification and keeps a menu
  warning until a lock succeeds. A missing lid reading is retried even
  without another system event. If monitoring cannot start, Insomnia
  warns you and retries. Lock manually when you need immediate protection.
- **Audio is muted.** Lid open unmutes each output Insomnia muted, even if you
  switched to another one.
- **Low Power Mode is enabled for battery use.** Even when plugged in,
  Insomnia changes only the battery setting. The power adapter setting
  stays unchanged. Opening the lid releases the battery setting unless a
  battery or heat rule still needs it.

On Mac laptops with Apple silicon or a T2 chip, closing the lid disconnects
the built-in microphone in hardware. Recording a meeting with the lid closed
needs AirPods or an external mic.

[docs/lid-close.md](docs/lid-close.md) covers brightness restoration, the
one-time settings change on upgrade, and how to test lid actions without closing the lid.

## How recovery works

<p align="center">
  <img src="docs/assets/recovery-flow.svg" alt="The app and a launchd backstop coordinate through a shared lock and recovery journal. The app handles normal cleanup. The backstop checks every minute and attempts due recovery, leaving valid active sessions alone. Failed or unreadable recovery evidence stays on disk; saved audio needs the app and unconfirmed stopped processes need inspection." width="880">
</p>

Insomnia checks the sleep setting immediately when starting or resuming a
session. It checks again in the background after five seconds, then every
30 seconds. If another tool turns sleep back on, Insomnia tries to restore
the setting. The menu shows whether a follow-up check is pending, the last
check succeeded or the setting could not be read. **Sleep is not held**
means the session is still running but sleep prevention failed. A warning
stays visible during a corrective retry until a check confirms recovery.

Insomnia writes each change to a **recovery journal**, a file on disk, before
it makes the change. It saves a resumable session only after the immediate
check succeeds. If startup is interrupted, the agent can start undoing
journaled changes on its next check. For a running session it waits until
the deadline. Ending the session asks the app to restore settings immediately. Both paths check `pmset -g` for
`SleepDisabled 0` before clearing the sleep entry. If the write succeeds
but the check fails, see [recovery guidance](docs/recovery.md).

Before starting another session, Insomnia retries unfinished recovery
under the same lock. If it still cannot restore a frozen process or other
pending change, it leaves the new session stopped. Reconnect missing audio
devices when convenient. They can wait across sessions.

If the recovery journal is damaged, preserve it for repair. Insomnia can
record that a session ended while leaving both files untouched. Correcting
the system clock alone cannot resume a session with that marker.
See [recovery after a clock change](docs/recovery.md#when-the-clock-changes-during-recovery).

Some things need you:

- The recovery agent can't restore audio. Open Insomnia again for that.
- The recovery agent doesn't watch the battery or the temperature.
- Insomnia only unfreezes a process it can prove it froze. A frozen process
  it can't prove stays frozen until you check it.

If the menu shows a recovery warning, deal with it before you leave the Mac
alone. [docs/recovery.md](docs/recovery.md) explains each case.

## Optional extras

<details>
<summary><strong>Network outage notifications</strong></summary>

During a session Insomnia shows network availability in the menu and sends
a notification when connectivity is lost or restored. It observes the
default macOS network path without contacting a test server. A usable path
does not guarantee that a particular website or agent is reachable.
Changing the system clock during an outage leaves its measured duration
unchanged.

Manage Wi-Fi and hotspot Auto-Join in **System Settings → Wi-Fi**. Insomnia
does not read, save or delete Keychain passwords, request Location Services,
or type into terminals. See [network monitoring and upgrades](docs/extras.md#network-monitoring)
for details about older versions.

</details>

<details>
<summary><strong>Chrome, Chromium, Arc and Comet throttling</strong></summary>

These browsers slow down windows that macOS reports as hidden, which includes
every window while the lid is closed. If a running browser lacks
`--disable-backgrounding-occluded-windows` or
`--disable-renderer-backgrounding`, the right-click menu offers "Relaunch
[browser] unthrottled". It asks first,
because relaunching quits the browser, and tabs come back only if the
browser reopens them on startup. Some web apps may still stop with the lid
closed.
[docs/extras.md](docs/extras.md#chrome-chromium-arc-and-comet-throttling) has the
details.

</details>

<details>
<summary><strong>Configuration and privacy</strong></summary>

Settings live in `~/Library/Application Support/Insomnia/config.json` and logs
in `~/Library/Logs/Insomnia/`. Insomnia sets both folders and their files to
owner-only permissions. It leaves symlinks and access control lists (ACLs,
extra per-account permission entries) as they are, so another account can
still have access through one. New log entries omit network names and audio
device names. If a log cannot be safely written, recovery still runs.
Check logs before sharing them. They can
still include process IDs, paths and timestamps. Older entries are unchanged. If `config.json`
cannot be decoded, Insomnia keeps the original as
`config.json.unreadable-<time>` and starts with defaults. If the move fails,
Insomnia retries it before saving any changes. A temporary read failure
blocks edits until Insomnia can read the file or confirm it is gone.
Check the lock preference if the file was removed. Settings shows a warning
when a save fails. Old lists above 128 entries are backed up in
`config.json.over-limit-<time>` before the first edit in each run.
[docs/extras.md](docs/extras.md#configuration-and-privacy) has the details.

</details>

## Uninstall

From your checkout:

```bash
./scripts/uninstall.sh          # removes the app, the agent and the sudoers rule
./scripts/uninstall.sh --purge  # also removes settings and logs
```

Run the uninstaller as the desktop user. It refuses to remove an
unrecognized bundle and stops if it cannot undo an open session. A failed
permission cleanup can leave a grant behind even after the app is gone.
Follow the diagnostic and rerun the script from your checkout.
[docs/install.md](docs/install.md#uninstall) has the details.

## Development

```bash
swift build
swift test
```

The tests use fakes and temporary folders, so they never change your power
settings. See [Contributing](CONTRIBUTING.md), [Security reporting](SECURITY.md)
and [Design notes](docs/spec.md).

## Star history

<a href="https://www.star-history.com/?repos=homerwu2005%2FInsomnia&amp;type=date&amp;legend=top-left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=homerwu2005/insomnia&amp;type=date&amp;theme=dark&amp;legend=top-left" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=homerwu2005/insomnia&amp;type=date&amp;legend=top-left" />
    <img alt="Star history for homerwu2005/Insomnia" src="https://api.star-history.com/svg?repos=homerwu2005/insomnia&amp;type=date&amp;legend=top-left" />
  </picture>
</a>

## License

[MIT](LICENSE)
