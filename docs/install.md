# Install, upgrade and uninstall

The [README](../README.md#install) has the short version. This page has every
step and what each one checks. A coding agent can follow
[skills/install-insomnia](../skills/install-insomnia/SKILL.md), which uses the
steps on this page.

Requires **macOS 26 or later on an Apple Silicon Mac**, and Xcode with Swift
6.2 or later. Insomnia is installed from a checkout of this repository. There
are no release archives, nightly builds or channels: `scripts/install.sh`
builds the app from the source beside it and ad-hoc signs it.

## Install from source

```bash
git clone https://github.com/homerwu2005/Insomnia.git
cd Insomnia
./scripts/install.sh
open "$HOME/Applications/Insomnia.app"
```

`scripts/install.sh` builds only when it runs from a checkout's `scripts`
folder, with `Package.swift` one level up. It then runs the `build-app.sh`
beside it. Read the installer before running it.

Run the installer as the desktop user without a `sudo` or `su` prefix.
It checks the bundle's signature, identifier and version. The system
`sudo` command may then prompt for the macOS administrator password to
install a narrowly scoped sudoers rule. The installer then sets up the app
and recovery agent. The rule grants **your user account**
passwordless access to four power-setting commands. Review that permission
before installing.

If the build stops in `Package.swift` with "reference to member 'v26' cannot
be resolved" or "has no member 'swiftLanguageMode'" although `swift --version`
reports 6.2 or later, the toolchain read a PackageDescription interface from an
older Swift. An update of the Command Line Tools or Xcode can leave the
previous version's `.private.swiftinterface` files beside the new ones, and
Swift reads those first. After a failed build, `build-app.sh` lists any it finds
and prints the `sudo rm` command that deletes exactly those files; reinstalling
the Command Line Tools or Xcode removes them too.

## What gets installed

| Location | Purpose |
| --- | --- |
| `~/Applications/Insomnia.app` | The menu bar app, with `backstop.sh` sealed inside it at `Contents/Resources` |
| `~/Library/Application Support/Insomnia/` | Configuration and the session/recovery journals |
| `~/Library/LaunchAgents/com.insomnia.backstop.plist` | Per-user recovery agent: verifies the app's code signature, then runs the sealed `backstop.sh` |
| `~/Library/Logs/Insomnia/` | `insomnia.log` and `handoffs.log`, rotation after 1 MiB with one older copy as `.1`. Symlinked logs are skipped |
| `/etc/sudoers.d/insomnia-<uid>` | Permission for the four commands below |

```text
/usr/bin/pmset -a disablesleep 1
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset -b lowpowermode 1
/usr/bin/pmset -b lowpowermode 0
```

The installer substitutes your numeric user ID for `<uid>`. Each account
has its own rule. To migrate `/etc/sudoers.d/insomnia`, the installer checks
the exact four commands and your numeric UID or macOS short name. It leaves
another account's grant alone. After verifying the replacement, it moves
your matching old file to `/etc/sudoers.d/.insomnia-<uid>.migrating` and
checks all four permissions for your UID again without running `pmset`.
It removes the backup on success and restores the old file on a failed
check. If interrupted, rerun the installer to finish the migration.
Migration may prompt again if sudo authorization has expired.

The installer ignores cached sudo credentials during policy checks.
It checks each command individually and looks for all four explicit
`NOPASSWD` grants in the policy listing. A missing grant, an unrecognized
listing or a later password requirement for these commands can stop
installation. A separate literal command such as `pmset -g` does not
override the four grants. Ambiguous lists or wildcard overrides can still
stop installation. Check local sudo policy with your administrator in that
case. These checks do not execute power commands or guarantee that a
custom policy will allow a later invocation.

An unexpected file at your new rule path stops installation. The underlying sleep and
Low Power Mode settings still apply to the whole Mac. Avoid overlapping
sessions across user accounts.

The grant is available to other processes running as your user. Insomnia is not
sandboxed. The installer uses sudo for administrator authorization. Insomnia
does not store the administrator password or access Keychain passwords.
Even `--purge` leaves credentials saved by older releases untouched.
See [network monitoring and manual cleanup](extras.md#network-monitoring).

Installation and removal stop if the recovery directory, journal, session
or lock is a symlink. The lock must be a regular file owned by the current
user with a single hard link. Check these paths if a script reports an
unsafe lock. Keep the journal until [recovery](recovery.md) finishes.

The recovery agent runs at login and every 60 seconds. Its command line pins
the installed bundle's code requirement (for an ad-hoc build, the cdhash of
that build) and verifies its signature and resources before executing the
`backstop.sh` sealed inside the bundle. The native command uses the Security
framework and directly executes `/bin/bash` with that script path; the external
fallback runs `codesign --verify --strict`. Current ad-hoc builds start the
app's headless recovery command, with a `SpawnConstraint` that launchd checks
against the pinned cdhashes before the binary executes. Restoring an old
binary or replacing it with one that skips verification is rejected by
launchd, with a code-signing diagnostic in the system log. This enforcement
requires System Integrity Protection to be enabled. The installer and each
session's `arm()` check `csrutil status`; disabled, custom or unavailable
status selects the external shell verifier instead. That agent runs
`/bin/sh`, so Login Items & Extensions lists it as `sh` with a generic icon,
not as Insomnia. After changing SIP,
open the app and start a session or reinstall to replace a previously
registered native agent. An edited sealed script
is refused by the subsequent full-bundle check and logged in `insomnia.log`.
Older bundles and other code-requirement formats keep the external shell
verifier. Reinstall to restore the matching bundle/agent pair.
So no other account can edit it, the installer removes group
and other write permission and every ACL from the bundle it installs. The
signature covers neither, so the bundle still verifies, and extended
attributes such as a download's quarantine flag are kept. No executable is
kept in a writable support directory. The plist in `~/Library/LaunchAgents`
is still a per-user file that any program running as you can edit, like
every LaunchAgent; the app rewrites it at the next session start when it does
not match, which is a repair, not a tamper check.

What the app pins is the requirement of the code it is itself running, read
through the Security framework after checking that the bundle on disk is still
that code and still passes the agent's check. A bundle whose sealed script was
edited, or that was re-signed under the running app, is refused rather than
pinned: the app does not start a session, or reports the end as incomplete,
and names the reason, until you reinstall. With ad-hoc signatures this guards
against accidental edits and against the app relaying a tampered bundle into
the agent, not against a process running as you: that process can edit the
plist, load its own agent, quit the app and launch a replacement, and run the
four `pmset` commands itself.

## Upgrades

Before replacing or deleting an existing app or its backup, both scripts
check that the bundle, `Contents` and `Info.plist` belong to the current
user and are not symbolic links. The identifier must be
`com.kgarg.insomnia`. If another application occupies the path, move it
to a separate location before rerunning the script. Check the identity of
any backup before moving it.

An upgrade is a new checkout of the source with `./scripts/install.sh` run
again. It asks the running app to quit and stops if it refuses. The new
bundle is built in a staging directory next to the app and moved into place in
the same step that replaces the recovery agent. That step starts only after
`launchctl print` confirms the previous agent is unloaded; otherwise nothing is
replaced. If the new agent cannot be loaded, or its plist cannot be saved, the
installer unloads it, waits for `launchctl print` to confirm that, and puts the
previous bundle back, so the loaded agent always matches the installed app. A
bundle that cannot be moved during that step is handled the same way: the
previous bundle goes back and its agent is loaded again. If the previous bundle
itself cannot be moved back, nothing is deleted: it stays at
`~/Applications/.Insomnia.app.previous`, the installer prints the two commands
that put it back and load its agent, and until then the agent finds no app, so
run them or rerun the installer before you log out. If
the unload is not confirmed, the new bundle stays with the agent that pins it
and the installer asks you to rerun it. After that, or after an install killed
in the middle of that step, the next run keeps whichever bundle the agent's
plist on disk pins. It does that only after its own recovery step succeeds:
while recovery is unresolved, an agent the earlier run left loaded may be the
one retrying it, so the installer stops without unloading that agent or
moving either bundle. Once recovery succeeds, it unloads that agent, moves the
bundle back and loads the plist on disk again, and it stops if `launchctl
print` does not confirm the unload or the reload. Unresolved recovery prevents
replacing either; follow the reported instructions before retrying. The
installer checks the sudoers rule again once it holds the recovery lock, and
stops if the rule is gone, as after an `uninstall.sh` that took the lock first.

During replacement or removal the scripts hold an exclusive lock on the
app support directory. A new GUI launch exits with status 75. The recovery
commands remain available. For older builds the uninstaller checks again
before unloading the agent and before deleting the app. If it detects a
restart after unloading the agent, it keeps the files and attempts to
reload the agent. Quit the app and retry.

Each call the installer makes to `sudo`, `pgrep`, `launchctl` or `codesign` while it
holds the lock has a 30 s limit, which a supervising process enforces even
if the installer is killed meanwhile. The call keeps the lock until it has
exited or been stopped, so no `launchctl bootout` it started is still
running once the lock is released. A call that does not answer in time gets SIGTERM, then SIGKILL
one to two seconds later, and the install stops, so the lock is released and the app
and the agent's backstop can take it again to undo a session. `sudo` only
ever gets SIGTERM: one that ignores it keeps the lock until it ends, and the
installer prints its pid.

## Uninstall

Run the script from a trusted checkout as your desktop user. Both
scripts reject a real or effective root user ID. Let the script request
administrator authorization when it needs to manage the rule.

```bash
./scripts/uninstall.sh
# Also remove Insomnia-owned configuration and logs:
./scripts/uninstall.sh --purge
```

The uninstaller requests cleanup before removing the app, agent, and sudoers
rule. If recovery is incomplete or the app refuses to quit, it stops; resolve
the reported problem and retry. Its pending recovery summary gives counts
for frozen processes, audio outputs and App Nap changes. Open Insomnia to
identify a disconnected output or inspect a pending process. Reconnect the
output and let the app restore it before trying again. Manual cleanup
guidance for legacy App Nap settings can still include bundle identifiers.
If the uninstaller cannot verify the saved power settings, it leaves the
app, agent, permission rule and recovery data in place, including with
`--purge`. Retry after the journal is readable again.

It removes a recognized backup at
`~/Applications/.Insomnia.app.previous`. In a stopped installer's staging
directory it removes only recognized app bundles and leaves unrelated
files in place. It removes the directory only when empty. The recovery
lock file stays in place to coordinate concurrent operations.

The app and agent are removed before the permission cleanup. If the script can
confirm that the directory or all rule files (including any migration backup) are absent, no password is
needed. Otherwise the script asks sudo to check the exact grants and verify
removal of yours. Each file is checked independently, so an edited old file
cannot prevent removal of a valid current grant. Another account's
recognized legacy rule stays in place.
An edited rule, failed authorization, timeout or unconfirmed removal stops
the uninstall before purging settings or logs. Check the paths in the
diagnostic and rerun from the checkout even if the app is already gone.
Never delete another user's rule.

Kong's Insomnia API client also runs a process named `Insomnia`. The
installer and the uninstaller tell it apart by checking the code signature
of the running process against a code requirement (`codesign --verify
-R=<requirement> <pid>`), not by its path. A process whose code is signed
with a certificate Apple issued, with the identifier `com.insomnia.app` and
Kong's team ID `FX44YY62GV`, is the client: they print its pid, ignore it,
and do not ask it to quit. Any other process, including one that codesign
cannot check, counts as this app, so they still stop if it does not quit.
