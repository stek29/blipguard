# BlipGuard

Keeps a closed-lid MacBook awake through the second or two of power loss when a USB-C charger renegotiates
power delivery (PD), for example when another device is plugged into or unplugged from the same charger.

## How it works

On battery with the lid closed, macOS sleeps (and so locks) immediately. Power assertions such as
`caffeinate` don't stop that. Only the system `SleepDisabled` flag does, the same one
`pmset disablesleep 1` sets, and setting it needs root.

- **Root helper** (`/Library/PrivilegedHelperTools/io.github.stek29.blipguard.helper`, a LaunchDaemon):
  - Sets `SleepDisabled=1` while the lid is **closed and on AC**, so it is already in place when the charger blips.
  - If AC drops, it keeps the flag for a **grace period** (default 30 s, max 120 s).
  - If power returns within the grace period, nothing happens. If it doesn't, it clears the flag and the Mac sleeps as usual.
  - Opening the lid or turning protection off clears the flag.
  - It clears the flag at startup and on exit, so a crash can't leave the Mac unable to sleep.
- **Menu bar app** (`~/Applications/BlipGuard.app`):
  - Shows status and a countdown during the grace period.
  - Has an on/off toggle, the grace period, recent events, Sleep Now and Open at login.
  - It only talks to the helper. Quitting it doesn't change the helper's behaviour.

Side effect: while the lid is closed on AC, the Mac doesn't idle-sleep and Apple menu → Sleep
doesn't work. Use **Sleep Now** in BlipGuard instead.

## Install

```bash
brew tap stek29/blipguard https://github.com/stek29/blipguard
brew install --cask stek29/blipguard/blipguard
```

Requires an Apple Silicon Mac on macOS 15 or later. On first launch the app asks for your admin password through
the standard macOS prompt and installs its helper. The helper and its launchd plist are bundled inside the app.
After an upgrade, the app sees that the installed helper differs from its bundled copy and offers
**Update Helper…**. **Uninstall Helper…** in the menu, or `brew uninstall --cask blipguard`, removes the helper
and runs `pmset disablesleep 0`.

The app isn't signed with a Developer ID, so the cask removes the download quarantine flag after install.

## Build

SwiftPM only; no Xcode project and no signing certificate.

```bash
swift test
swift package --allow-writing-to-package-directory bundle   # → build/BlipGuard.app
open build/BlipGuard.app
```

## Release

```bash
git tag v0.1.0 && git push origin v0.1.0
```

`.github/workflows/release.yml` then runs the tests and builds the app with the same `bundle` command
(`--version` taken from the tag). It publishes `BlipGuard-<version>.zip` as a GitHub release and commits the new
version and sha256 to `Casks/blipguard.rb` on `main`.

## Debug

```bash
swift test                                  # decision logic, scripted scenarios
./build/io.github.stek29.blipguard.helper --dry-run    # watch real lid/power, never touches the flag
log stream --predicate 'subsystem == "io.github.stek29.blipguard"'
pmset -g | grep SleepDisabled
```

## Security

The helper has no certificate to pin the calling app, so it accepts XPC connections only from root and the
logged-in console user. Everything it exposes is low-impact: on/off, a grace period clamped to 1–120 s, and
sleep now.

## License

[0BSD](LICENSE)
