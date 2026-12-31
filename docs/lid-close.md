# What happens when the lid closes

The [README](../README.md#what-happens-when-the-lid-closes) lists the
defaults. This page has the details.

During a session, Insomnia turns the display and keyboard backlight off
(saving their brightness first), pauses the apps on the freeze list (and, if
you opt in, other eligible Dock apps), and saves the audio state before
muting the output.
Reopening the lid attempts to undo those actions.
**The timer keeps counting down while the lid is
closed**; only its on-screen redraw pauses, also for a session started with
the lid already closed.

Insomnia samples the lid when you request a start, before waiting for
recovery work. A lid already closed without an external display starts
with the redraw paused and causes no new lock or freeze. If you close
the lid during startup, the two-second confirmation can run while the
app prepares the session. Insomnia checks the lid again when the session
starts. A confirmed close that still applies runs once, including the
optional screen lock. A failed or cancelled start discards the pending
event. A resumed session keeps any earlier close recorded for that session.

A system wake, a display wake and the existing 30-second session timer
also sample the lid. If macOS missed a notification or returned the old
position, the new reading follows the same two-second confirmation as a
hinge event. Repeated checks of an unchanged position do nothing. A check
queued by an earlier session cannot run actions in the next one.

If you reopen and quickly close the lid again, the newer confirmed change
supersedes any queued restore. Insomnia checks again after acquiring the
recovery lock, before waking the display, changing audio, resuming apps
or restarting the redraw. The same rule prevents a queued close from
darkening the display after a confirmed open. A screen lock already
requested for a confirmed close stays in effect.

A MacBook used closed on an external display is in use at a desk, so
Insomnia does not act on that lid: the countdown keeps running and nothing
is paused, muted or darkened. Unplug the last display and the lid actions
run. macOS already keeps the built-in panel dark. Reconnecting a display
undoes the close after confirmation, even if Insomnia relaunched in
between or the display was already back at launch. If the panel or
keyboard still needs its brightness restored, open the lid to finish.
A lid that closed in a bag stays closed for Insomnia when you plug in
a display, until you open it.

Insomnia records which session handled the close and whether losing
the display caused it. A headset still awaiting restore from an older
session cannot suppress a new close or its optional screen lock.
Older journals without this history keep the previous conservative
behavior until the lid opens or the session ends.

If macOS cannot list the displays when the lid closes, Insomnia waits.
It checks the list again every 2 seconds and decides once it can tell
whether a display is connected. This also applies when starting or
resuming a session. Until a reliable reading arrives, Insomnia keeps
the session's last handled lid state. If the first reliable
reading finds an external display, unplugging it later still delivers the
close.

Workday mode checks the physical hinge independently. A physical open
during the workday can start a waiting session even if the external
display has stayed connected throughout. If a check inside the window
finds the lid closed, Insomnia checks once more after two seconds. This
covers a close and reopen too short to deliver a separate open event.
A lid still closed then waits for a physical open or the next scheduled
start. An unreadable hinge keeps the existing 30-second retry policy.

If the lid state is unknown when a session resumes, the app preserves
pending lid actions. The first confirmed open triggers their undo even
if the countdown was running. A busy recovery lock or a temporary error
reading the session or journal defers reversible work. Insomnia samples
the lid again before retrying. A newer event supersedes the old one,
and a retry never locks the screen again. This also covers a temporary
failure to open the recovery lock. Two consecutive missed samples on a
known laptop trigger a warning. Lock manually until monitoring recovers.

The menu can show a momentary reading before the two-second confirmation.
Only confirmed lid changes affect the Low Power Mode rule. A menu refresh
during a brief flap cannot leave that rule enabled. A delayed lid retry
does not block the battery and thermal rules. A previous close alone
cannot switch Low Power Mode back on while the retry awaits confirmation.

## Display and keyboard backlight

The display step exists because the sleep guard stops macOS from doing it:
with sleep disabled, closing the lid no longer turns the panel or the keys off
by itself. Insomnia sets both to zero and restores them when the lid opens.
Both go through private macOS frameworks. The display calls run only on a
macOS major version they were measured on (26 and 27). The keyboard calls run only
while the private keyboard class has the method signatures measured on 26,
on whatever version. If either check refuses a device, Insomnia leaves it
alone and Settings says why under the toggle. A level saved before an update
that the check now refuses stays saved for a version that can restore it, and
the menu says to set it with the brightness keys meanwhile. That version leaves
a level you set by hand alone, and decides only on a reading taken with the
display awake and the keys not dimmed. Once Insomnia's own Low Power Mode has
been on over the saved display level, it leaves that level undecided until the
Mac restarts, through relaunches of the app, and until then a lid close leaves
that display lit and only asks it to sleep. The same goes when the recovery
agent switches that mode off before Insomnia starts again, and when Insomnia
switches off a mode still claimed from before a restart. That mode may read
off then, yet it may have gone off only a moment before, so the level waits
for the next restart even when the mode has been off for days. Once it has seen
that display lit above zero, it never writes the saved level over a zero you
set by hand, also after a relaunch or a restart. It cannot tell that zero
from one auto-brightness left under a closing lid, so the saved level stays
undecided, with nothing written, until you raise the display above zero. If Insomnia cannot record that it saw the display lit, or that the
saved level is settled, Quit waits until it can.
The display returns to its last trusted open-lid brightness. Each start or
resume takes a fresh sample when possible, before waiting for the recovery
lock. An ended session or failed start cannot supply that sample. A saved
restore still takes priority. If Insomnia enabled Low Power Mode, the panel
may need another write when that mode ends.

After opening, macOS can override the first restore, so Insomnia normally
repeats it after two seconds. It checks each light separately. Recent input
after the restore and a substantial change on an awake, open device suggest
a manual adjustment. Insomnia then skips that device's second write. This
uses elapsed idle time only and cannot tell exactly which control you used.
If Insomnia is not running when you open the lid, press the brightness-up key.

## Lock the screen

"Lock the screen" in Settings, under When the lid closes, locks the screen when
the lid closes during a session, so opening the lid asks for your login
password. It is off by default, and a config.json from an earlier build keeps
it off. The Mac stays awake and apps keep running, but agents that work
through the screen, such as computer use, wait until you sign in: while the
screen is locked, screenshots come back black and posted clicks and keypresses
reach no app. Browser automation over the Chrome DevTools Protocol keeps
working. Off, the Mac stays signed in with the lid closed. A lid closed on an
external display counts as open (see above), so it does not lock; unplugging
the display runs the lid actions, the lock with them, and plugging it in again
does not unlock.

If Settings cannot be read, Insomnia keeps the file intact, blocks edits
and retries automatically. Lock manually while the warning is visible.
A malformed lock preference or a corrupt configuration triggers a
persistent review warning. In **Settings → When the lid closes**, turn
on **Lock the screen** or choose **Confirm current lock setting** to
accept the displayed value. Changing another preference leaves the
warning in place.

The lock calls `SACLockScreenImmediate` in Apple's private login framework,
the call behind Ctrl+Cmd+Q. A private API can change or disappear with a macOS
update. If the call cannot be loaded or returns an error, Insomnia logs it and
shows a line in the menu, and the rest of the lid close still runs. The lock is
not journaled and has no undo: opening the lid does not unlock anything, you
sign in.

## Defaults

The defaults are worth knowing:

- **Selected apps:** Slack, WhatsApp, and Discord are on the freeze list.
  Configured agent apps are excluded from this ordinary list.
- **Every other app:** "All other apps" in Edit Apps is set to keep running,
  so a fresh install pauses the freeze list only. Set it to freeze to also pause
  every Dock app that is not an agent app, an Apple app or a
  built-in protected app (editors, terminals, browsers, AI apps, password
  managers, local databases, Tailscale, local model servers; JetBrains IDEs by
  bundle-id prefix), so only agents keep running with the lid shut. Menu-bar
  apps are never picked up automatically; add them in Edit Apps and set them
  to freeze if you want them paused. Edit Apps then shows a "Would freeze now"
  line listing what the automatic scope would pause at that moment.
- **Meeting, recording and dictation apps:** never frozen by "All other
  apps", with their helper apps: Zoom, Microsoft Teams (new and classic),
  Webex (and the older Webex Meetings app), FaceTime, Wispr Flow, Granola,
  Otter, OBS and Loom. Freezing one ends the call, the recording or the
  meeting notes when the lid closes. Setting one to freeze in Edit Apps
  still freezes it, except FaceTime, which is an Apple app.
- **Apps launched by other apps** keep their protection. The freeze list
  cannot indirectly pause an Apple app, a configured agent or
  Insomnia by selecting its parent. The same protection covers their
  helpers. In automatic mode it also applies to built-in protected apps
  unless you explicitly select them for freezing.
- **App list limits** apply separately to Keep running and Freeze when
  lid closes. New additions stop at 128 entries per list,
  including saved apps that are no longer installed. Older lists with up
  to 1,024 entries keep their valid rules. App identifiers must be 1–256
  UTF-8 bytes and free of control and bidirectional formatting characters.
  Insomnia rejects invalid additions and skips invalid entries on load.
  Truncating an identifier could change which app a rule affects.
  If a list is full, reduce it below 128 by removing an entry or moving one to
  the other list before adding another. A refused move keeps the old rule.
- **Recovery capacity** is 256 process entries across all selected apps,
  including helpers. Insomnia skips a group that would exceed the limit
  before sending any stop signals to it. Smaller groups can still fit.
- **Mute on close:** on, so sound stops when the lid closes. Lid open
  restores each output that was muted, even if another one is in use by then.
  An output that is not connected stays muted until it reconnects: Insomnia
  restores it then if it is running, or at the next launch. Ending or
  quitting a session does not wait for it. The end notification and the menu
  name it, and the menu's "Stop waiting for <device>" leaves it as it is. A
  restore that fails on a connected output is retried by Insomnia while it
  runs, and at the next launch.
- **Microphone:** on Mac laptops with Apple silicon or a T2 chip, closing the
  lid disconnects the built-in microphone in hardware. Recording a meeting
  with the lid closed needs AirPods or an external mic; Settings says the same
  next to the lid-close options.
- **Display and keyboard backlight:** on ("Turn off the display and keyboard
  backlight" in Settings). Both values are saved to the journal before they
  are changed.
- **Low Power Mode while the lid is closed** is on by default. Lid and heat
  rules change the battery profile (`pmset -b`) even while plugged in.
  They leave the adapter profile unchanged. Opening the lid releases the
  battery setting unless a battery or thermal rule still needs it.
- **Battery rules:** below 40% on battery, request Low Power Mode; below 10%,
  end the session. A battery that is present but cannot be read on two
  consecutive reads while on battery also ends the session, with a
  notification saying why: the floor cannot be applied to a level nobody can
  read. One failed read is tolerated, and the level is re-read every 30 s
  until it is readable again. Insomnia checks battery and charger changes
  every 30 seconds and on wake even with an active subscription. It retries
  registration if the subscription failed. A
  previously detected battery that disappears counts as unreadable.
  A desktop has no battery floor. These rules require the app to be running.
  Setting the end floor to Never turns the battery end off. Otherwise the
  end floor stays below the Low Power Mode floor. The Settings menus move the
  other floor when the two would cross, and a hand-edited `config.json` with
  the floors out of order is corrected at launch, and logged, by raising the
  Low Power Mode floor.
- **Sleep after an automatic end.** When the timer or a battery or heat rule
  ends a session, the app checks the hinge and external displays again.
  It asks macOS to sleep only after confirming a closed lid with no
  external display. A missing laptop reading restarts confirmation on
  the next retry. Missing readings and refused requests share a limit
  of ten attempts. Opening the lid cancels the request.
- **Heat:** Serious heat requests Low Power Mode. Critical heat ends the session.
  Low Power Mode turned on for a serious thermal state stays on
  until the state is back to nominal, or until the session ends if it stays
  at fair. Switched off at fair, it would bring back the load that made the
  Mac serious, and go on and off as the Mac heats up again. Settings can
  turn this hold off ("Keep Low Power Mode on until the Mac fully cools"):
  the mode then goes off at fair and full speed comes back sooner. During a
  session, a floor, the thermal rules or the hold changed in Settings apply
  at once.

## Upgrading from an earlier build

Upgrading from an earlier build changes two of these once. On the first
launch of this version, a config.json saved by an earlier build gets "All
other apps" set to keep running and "Mute audio" turned on, and Insomnia
posts a notification naming what changed and where. Settings shows the same
line at the top of When the lid closes until you dismiss it, for anyone with
notifications off. Mute audio is right below it, and All other apps is in
Edit Apps. config.json records that
the update ran (`lidCloseDefaultsApplied`), so a setting you turn back stays
the way you set it. A fresh install starts with the new defaults and no
notice.

## Testing lid actions without closing the lid

To exercise the lid actions without closing the lid, run
`scripts/simulate-lid.sh closed` and then `scripts/simulate-lid.sh open` during
a session; the app runs the same actions it would on a real lid event. Only a
build with the file watcher compiled in reads that trigger: a debug build, or
a release build installed with `INSOMNIA_LID_SIMULATION=1 ./scripts/install.sh`.
The script checks the private file before renaming it. Success means the
event was published. The watcher may already have taken it by the time
the script returns. Use the log to confirm delivery. The watcher accepts
only regular files owned by the current user with one link, up to 4 KiB.
A normal install has no watcher, so no program running as your user can replay
the lid actions by writing a file. A build that has it logs "Lid simulation
build" at launch and shows the same line in the status menu and in Settings.
