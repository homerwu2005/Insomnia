---
name: install-insomnia
description: Install or upgrade Insomnia, the macOS menu bar app that keeps a Mac awake for a timed session, from source. Use when the user asks to install, update or reinstall Insomnia.
---

# Install Insomnia

The exact commands are in
[docs/install.md](https://github.com/homerwu2005/Insomnia/blob/main/docs/install.md).
Read that page, then follow these steps. Never run `sudo` yourself and never
pass a password to it. When a step needs the administrator password, give the
user the exact command to run in Terminal and wait for them to say it finished.

1. **Check the Mac.** Insomnia needs macOS 26 or later
   (`sw_vers -productVersion`) on Apple Silicon (`sysctl -n hw.optional.arm64`
   prints `1`). Building needs Xcode with Swift 6.2 or later. An Intel build
   is untested.
2. **Build and install from source.** Clone this repository, change into the
   checkout, and read `./scripts/install.sh` before running it. Tell the user
   the installer builds the app from the checkout and ad-hoc signs it, then
   hand them the exact `./scripts/install.sh` command to run in Terminal and
   wait for them to confirm it finished.
3. **Explain the privilege change.** Before they run it, tell the user the
   installer adds a sudoers rule that lets their account run four `pmset`
   power commands without a password. The page's "What gets installed"
   section lists them.
4. **First launch.** macOS can block the first launch of a locally built app;
   tell the user to allow it in System Settings > Privacy & Security if asked.
5. **Confirm.** The eye shows in the menu bar, and
   `launchctl print gui/$(id -u)/com.insomnia.backstop` finds the recovery
   agent. Ask the user to review the lid-close options in Settings before the
   first session.

An upgrade is the same steps after pulling the new source. The installer asks
the running app to quit and stops if a session is still waiting to be undone.
Then use the maintain-insomnia skill to find out why.
