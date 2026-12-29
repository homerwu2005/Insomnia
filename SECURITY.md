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

Run both scripts as the desktop user. Each account gets a separate
`/etc/sudoers.d/insomnia-<uid>` file. Migration checks all four permissions with the
old grant set aside and restores it on a failed check. Policy checks
ignore cached authorization and require explicit passwordless entries.
Custom policies can affect whether subsequent commands succeed. Cleanup validates
each grant independently. An unverified result blocks the purge. Power
settings remain machine-wide. The install and uninstall scripts check
bundle ownership and identifier to avoid collisions with unrelated apps.
The uninstaller runs recovery from a trusted checkout or a verified
sealed bundle and refuses to execute legacy scripts in Application Support.

The installer grants the user account passwordless access to four exact pmset
commands listed in the README. This grant is not exclusive to the Insomnia app:
other processes running as that user can invoke them too. The app is not
sandboxed. Network outage records contain only times and duration.
Freeze, browser, audio and App Nap logs omit configured
app and device names. Recovery diagnostics can still include PIDs, paths,
system error messages and timestamps. Review logs before sharing, including
rotated copies that may contain older unredacted entries. Configuration and
recovery records retain identifiers needed for operation. If recovery
blocks uninstall, its journal summary contains category counts. The
separate manual cleanup instructions for legacy App Nap preferences can
still name the affected apps.
The app also marks message bodies private in the unified log, so `log show`
shows `<private>` unless private data logging is enabled on the Mac. The files
Insomnia creates (logs, journal, session, config, recovery lock) are mode 0600
and its directories 0700; the backstop runs with `umask 077`. Insomnia sets
only these modes and leaves any access control list (ACL) on these files as it
is, so an ACL someone added can still give another account access. Logs rotate
after 1 MiB when possible, keeping one older copy. Log writers skip symlinked
logs and log directories, special files and files with multiple hard links.
The app escapes control and bidirectional formatting characters in plain-text
diagnostics. Power, launch agent and notification command failures are logged
with an operation and status or error code. Power failures expose only
fixed diagnostics, exit status and, when relevant, permission repair
guidance to the menu, CLI and notifications. Raw command error output
from pmset, sudo and launchctl bootstrap stays out of these messages.
The verification fallback omits
raw signature diagnostics. A logging failure does not stop recovery.
The app checks JSON sizes before decoding and caps reads at 1 MiB plus
one byte to detect growth. The store checks file ownership and requires
a single hard link before reading or tightening regular files. Invalid date
and malformed numeric diagnostics omit the offending values. Original bytes
in local backups may still contain sensitive information.
The recovery scripts reject links at the journal
and lock. A linked session cannot postpone an otherwise valid recovery.
The GUI and session command entry points reject test directory overrides.
The application, recovery agent and uninstall checks reject duplicate
recovery fields at the top level and within each process, App Nap and audio
entry, including escaped spellings. The scripts verify array sizes against
the original JSON before processing entries. An extraction error cannot
authorize publication of a shortened list. A failed read of a present
sleep, sleep verification or Low Power Mode flag blocks both automated
undo and uninstall. A retirement marker can survive a failed journal read.
New sessions record a UUID and a sleep claim after the power change succeeds.
If the journal disappears, this claim permits recovery of sleep. It gives
no authority to signal a process. See the [recovery rules](docs/recovery.md#starting-and-recovering-a-session).
The journal also uses the UUID to associate a handled lid close with the
correct session. A disconnected audio device awaiting restoration cannot
suppress the next session's screen lock.
When the app cannot confirm the lock preference, it warns in Settings and
the status menu. Lock manually until the setting is confirmed.
Session requests and lid simulation triggers use the same file checks and
a 4 KiB limit. Command replies use the 1 MiB JSON limit. Each browser, power or
LaunchAgent command run by the app has a 1 MiB combined budget for
standard output and error. Its
deadline covers both child exit and pipe reads, including pipes inherited
by descendants. Only the direct child is targeted for termination.
Privileged power commands retain their recovery lock and SIGTERM-only
policy on timeout, cancellation or output failure.
The fallback verifier skips rotation while another writer holds the log lock.
With the App Nap setting on (off by default), the
app writes `NSAppSleepDisabled` into the preferences of each app on the agent
list, after recording the previous value in its journal, and puts it back at
session end. Both the app and the recovery script validate the domain
again during restoration. They keep invalid entries for inspection without
writing their preferences.

Insomnia and its installation, recovery and removal scripts do not query,
read, write or delete Keychain passwords. macOS handles Wi-Fi and hotspot
selection. Insomnia observes default path availability without collecting
network names, requesting location access, probing a remote host or sending
terminal input. The installer uses sudo for administrator authorization.
The app does not receive that password.

Upgrading and purging leave credentials from older releases untouched.
See [manual cleanup](docs/extras.md#network-monitoring).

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
The installer downloads nothing. A local ad-hoc signature proves that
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
  notarize and staple the ticket.
- Publish immutable checksums and build provenance for each artifact, and
  require the installer to verify them rather than relying on a user
  declaration by the person installing it.
- Re-run this audit with distribution and multi-user hosts in the threat
  model; the same-user trust boundary above is not sufficient there.

Passing automated checks or a secret scan does not establish the absence of
vulnerabilities. Do not probe recovery by disrupting someone else's processes,
power settings, network, or data.
