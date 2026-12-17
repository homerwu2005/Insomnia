# Security

Insomnia is experimental software. There is no security-response SLA. Report
suspected vulnerabilities against the current main branch
or a release tag, including the affected revision and a minimal,
non-destructive reproduction.

Do not publish passwords, Keychain data, personal logs, or weaponized exploit
details in a public issue. If GitHub shows a **Report a vulnerability** action
on this repository's Security page, use that private channel. Otherwise open a
public issue containing only a request for a private security contact, without
the sensitive details, and wait for the maintainer to arrange one.

The installer grants the user account passwordless access to four exact pmset
commands listed in the README. This grant is not exclusive to the Insomnia app:
other processes running as that user can invoke them too. The app is not
sandboxed; local logs can contain SSIDs, process metadata, and tmux target names.
The lines the app writes to `insomnia.log` also reach the unified log with the
body marked private, so programs reading `log show` see `<private>` instead of
those names unless private data logging is enabled on the Mac. The files
Insomnia creates (logs, journal, session, config, recovery lock) are mode 0600
and its directories 0700; the backstop runs with `umask 077`. Insomnia sets
only these modes and leaves any access control list (ACL) on these files as it
is, so an ACL someone added can still give another account access. Logs are capped at
1 MiB with one older copy kept. A log the user replaced with a symlink is not
rotated: the file it points to is the user's to manage. Location
Services access is requested only when a hotspot is saved or a session starts
with one configured; it is used to read Wi-Fi network names and the app never
requests location updates. With the App Nap setting on (off by default), the
app writes `NSAppSleepDisabled` into the preferences of each app on the agent
list, after recording the previous value in its journal, and puts it back at
session end.

The hotspot password is a generic-password item in the login Keychain
(service `insomnia-hotspot`). Its access list names only the Insomnia build
that saved it, so any other program asking for it gets the system Keychain
prompt, which you can refuse. Insomnia itself reads the item with prompts
switched off: an item it may not read is reported in the menu and in Settings
instead of being prompted for or silently ignored. Two limits remain. Ad-hoc
signing gives every install a new code identity, so the access list pins one
build and the password must be entered again after a reinstall; a stable
signing identity (Developer ID) would let the access list name every build
signed with it. And the item lives in the file-based login Keychain, which
ignores the data-protection accessibility classes (this device only, when
unlocked); using that Keychain needs an access-group entitlement, which needs
a team id. Builds are ad-hoc signed, so both limits stay. `uninstall.sh --purge`
best-effort deletes the `insomnia-hotspot` item for the configured SSID; a
failed deletion is reported, so it can be removed in Keychain Access. Insomnia
does not journal or undo a CoreWLAN hotspot association: after a crash or
uninstall, choose another network yourself if the Mac is still associated.

In builds of the current source, the recovery LaunchAgent runs only the
`backstop.sh` sealed inside the
signed app bundle, after strict signature and resource validation against the
code requirement pinned in its plist (the build's cdhash for an ad-hoc
signature). The native command uses the Security framework and directly
executes `/bin/bash` with the sealed script path; the external fallback uses
`codesign --verify --strict`.
For current ad-hoc builds, launchd first enforces a `SpawnConstraint` with
those cdhashes before starting `Insomnia --backstop`. A different binary,
even one re-signed ad-hoc that skips the script verifier, is rejected before
its entry point. This uses macOS launch-constraint enforcement, with System
Integrity Protection enabled. The installer and every `arm()` require an
affirmative `csrutil status` result before selecting native execution;
disabled, custom, unreadable or timed-out status uses the external
system-shell verifier, as do older bundles and requirements that cannot
be represented entirely as cdhashes. After changing SIP, a previously
registered native job depends on the new OS enforcement state until the
app next arms it; changing SIP does not itself rewrite the stored plist.
An edited bundle or script is refused and logged. The app pins the code it is
running (its own designated requirement, after confirming that the bundle on
disk is still that code and passes the agent's check), so a bundle edited or
re-signed under the running app is refused, not re-pinned. The plist itself
lives in `~/Library/LaunchAgents` and, like every per-user LaunchAgent, can be
edited by any program running as that user. With ad-hoc signatures these
checks are integrity against accidents and against the app relaying a
tampered bundle; they are not a boundary against a process running as the
same user, which can edit the plist, load its own agent, replace and relaunch
the app, and invoke the four pmset commands directly.

Insomnia is built from a checkout of this repository. `scripts/install.sh`
runs `build-app.sh` beside it, checks the signature, identifier and version of
the bundle it built, and then asks for a password only for the sudoers step.
There are no release zips, channels, checksums or attestations involved, and
nothing is downloaded by the installer. A local ad-hoc signature proves that
the bundle was not changed after someone signed it, not who built it or that
the code is free of defects. Builds are ad-hoc signed and not notarized, so
macOS can block the first launch until you allow it in System Settings >
Privacy & Security.

## Before distributing to others

The current model is one user building from a local checkout: no release
artifacts, no remote package dependencies, no hosted CI and no signing
identity. These gates are not implemented because they need distribution
infrastructure and an Apple Developer account. If that changes, add them
before anyone installs a build they did not compile:

- Pin the exact source commit in the install instructions and verify its
  commit signature (`git verify-commit`) before running `install.sh`; do not
  install from a mutable branch head.
- Sign with a Developer ID Application identity, enable the hardened runtime,
  notarize and staple the ticket. Recheck that the Keychain access list can
  trust every build from that identity.
- Publish immutable checksums and build provenance for each artifact, and
  require the installer to verify them rather than relying on a user
  declaration such as `--allow-unverified-origin`.
- Re-run this audit with distribution and multi-user hosts in the threat
  model; the same-user trust boundary above is not sufficient there.

Passing automated checks or a secret scan does not establish the absence of
vulnerabilities. Do not probe recovery by disrupting someone else's processes,
power settings, network, or data.
