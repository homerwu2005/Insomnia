# Optional extras

The [README](../README.md#optional-extras) has a summary of each.

## Network monitoring

During a session, Insomnia watches the default network path reported by
macOS. If the session starts offline or the path becomes unavailable, it
posts one notification. When a path becomes available, it posts the outage
duration and records the start, end and duration in `handoffs.log`. The
menu shows availability and the last gap. Duration includes time asleep
and is independent of changes to the system clock. The recorded start and
end times can therefore differ by more or less than the measured gap.
Allow notifications for Insomnia
in System Settings to see the alerts.

A switch from Wi-Fi to Ethernet or a hotspot can keep the path available
throughout. Insomnia sends no test traffic, so it cannot detect every
Internet, captive portal or service failure. It never selects a network,
retries a connection or types commands into a terminal. To allow automatic
hotspot connections, review **System Settings → Wi-Fi → Ask to join hotspots**
and choose **Automatically** if available. macOS decides when to connect.

Insomnia does not request location permission, collect network names or
access Keychain passwords. Insomnia ignores settings for retired features
and drops them the next time it saves the configuration. Existing log files
and backups can still contain old names.

If an older release saved a hotspot password, upgrading or uninstalling
(even with `--purge`) leaves it untouched. To remove it yourself, open
**Keychain Access**, search the login keychain for `insomnia-hotspot`
and review any items with that service or `insomnia-hotspot.replacing`.
Delete only the old Insomnia entries you recognize. Leave macOS Wi-Fi
credentials in place if you want the system to reconnect.

## Chrome, Chromium, Arc and Comet throttling

Chromium browsers can throttle windows macOS considers occluded, including
when the lid is closed. Insomnia detects supported running browsers missing
`--disable-backgrounding-occluded-windows` or `--disable-renderer-backgrounding`
and offers **Relaunch [browser] unthrottled** in the right-click menu. The item
asks first, because the browser is quit and its windows and tabs come back only
if it is set to reopen them on startup. If the browser has quit by the time you
confirm, Insomnia reports that it is no longer running. Leave only one
instance of that browser running before you retry. Multiple windows in a
single instance are fine. Insomnia checks for other instances before and
after reading the process arguments. It carries over the profile options
with spaces and quotes intact. If it cannot read the full argument list
or verify the process identity, it leaves the browser open and explains why.
The status scan skips invalid or duplicate process IDs. A failed read can
reuse an earlier result only for the same verified process identity.
The menu captures the process ID and kernel start time. If the browser
restarts before confirmation, reopen the menu to select the new instance.
Insomnia ignores arguments after a standalone `--` when detecting flags
or carrying over profile options. Only the status scan can use flattened
`ps` output. If reading arguments or launching the browser fails, the
menu and notification use fixed messages with the browser name.
Command error text and profile paths stay out of these messages.
If the browser has not quit after 10 s, nothing is launched, and a notification says
so: a second copy beside the first would be worse than a throttled one. The
quit request stands, so a browser that closes later has to be opened again by
hand. After `open` returns, Insomnia waits up to 5 s for the browser to show up
as running and notifies if it does not. Each of these reasons also stays in the
right-click menu as a warning line, one per browser, until that browser's next
relaunch or the next session, so it is there even with notifications off. A
session ending before the quit cancels the request. Once the quit is
committed, Insomnia completes the quit and open steps even if the session
ends. Normal app quit waits for these steps, including up to 10 s for
the browser to quit and a 15 s timeout for `open`. Force Quit can interrupt
them. A failure during session shutdown still triggers a notification, without adding
a warning to a new session. Only the latest attempt for each browser reports. This is not a guarantee that every web
app will keep working while the lid is closed.

## Configuration and privacy

Configuration lives in `~/Library/Application Support/Insomnia/config.json`.
Use Settings for the app's controls; [Config.swift](../Sources/Insomnia/Model/Config.swift)
defines the full configuration and defaults. If the file is temporarily
inaccessible, Insomnia preserves it, blocks edits and retries automatically.
If a retry confirms that the file has been removed, edits become available
with defaults. Insomnia waits for an edit before saving them.
While the lock preference is unknown, lock the Mac manually. A malformed
preference or a reset to defaults leaves a review warning until you
[confirm your choice](lid-close.md#lock-the-screen).

If the file cannot be decoded,
Insomnia moves it to `config.json.unreadable-<local time>`, tells you where it
went, and uses defaults; if that move fails, the original is left untouched.
The app retries a failed move before saving any later change. If a write
fails before replacement, the previous settings and schedule stay active.
The app also tries to undo any login registration change and warns if
macOS refuses. If only the final directory flush fails, the new settings
are visible and applied, with a warning about persistence after power loss.
Startup safety corrections still apply in memory when saving fails.

New outage records contain only times and duration. Logs omit audio device names.
Process IDs, paths and times can still appear. Older logs remain unchanged.
Review current and rotated files before sharing publicly.
Lines the app writes to `insomnia.log` also go to the unified log with their
bodies marked private, so `log show` and other local programs see `<private>`
in place of the text unless private data logging is enabled on the Mac. The
backstop's lines go only to `insomnia.log`, which keeps the full text of both.
The files in Application Support/Insomnia and Logs/Insomnia (config, session,
journal, recovery lock, the record of a power command left running, the two
logs) are owner-only, mode 0600 with those two directories 0700, and one left
looser by an older build is tightened the next time the app or the backstop
opens it. Insomnia sets only these modes and
leaves any access control list (ACL) on these files and folders as it is, so
an ACL someone added, or one inherited from a parent folder, can still give
another account access (`ls -le` shows it). The LaunchAgent plist and the installed
scripts hold no private data and keep the modes the installer gives them.
When a log exceeds 1 MiB, the next append attempts to keep the old file as
`insomnia.log.1` or `handoffs.log.1` and start a fresh log. A busy or
unwritable destination can delay rotation. Insomnia skips logging through
a symlink at the log file or its directory. Log files must be regular files
owned by the current user with only one hard link. A failed log write
does not prevent the backstop from restoring sleep.

Insomnia makes no network requests. It never checks for updates on its own
or in response to a click. Clicking the version in Settings > General opens
the fixed project page at
`https://github.com/homerwu2005/Insomnia` in your browser, and nowhere else:
the URL is built into the app, never read from a network answer. Nothing is
downloaded or installed; an upgrade is the installer run again
(docs/install.md, Upgrades).

In-process tests use `INSOMNIA_HOME` with `INSOMNIA_RELOCATED_HOME=1` to
isolate their files. The GUI, `--session` commands and production install,
uninstall and recovery scripts reject a nonempty `INSOMNIA_HOME` or an
active harness marker. Unset both variables for normal use. The GUI
and its recovery agent must use the same session, journal and locks.
The test suite uses private script copies with simulated system commands
and temporary paths for the app, agent and sudoers rule. See [Paths.swift](../Sources/Insomnia/Store/Paths.swift)
for the layout.
