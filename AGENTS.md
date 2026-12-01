# Shepot Development Invariants

## Layout

- `Shepot.xcodeproj` is the single build definition. The `Shepot` target is
  the macOS app; its folder `Apps/macOS` is a synchronized group, so files
  added there join the target automatically.
- `ShepotKit/` is a local Swift package shared with the planned iOS app.
  It must not import AppKit, UIKit, or use launchd/process APIs; macOS-only
  code stays in `Apps/macOS`.
- An iOS app goes in `Apps/iOS` as a second target linking `ShepotKit`.

## One Installed Application

- The only installed bundle is `/Applications/Shepot.app`.
- Always use bundle identifier `com.kuziukov.shepot`.
- Local installation must atomically replace that bundle and relaunch Shepot
  only if it was running, with `--background` so no window opens.
- Shepot is one process: the dictation service and its settings window.
  Every launch (login, Finder, Sparkle's relaunch) converges on one instance
  that holds the instance lock; another launch shows the running instance's
  window and exits.
- Launch at login is `SMAppService.mainApp` (Login Items). Only Release
  builds register it, once on first launch; debug builds never touch Login
  Items. Shepot deletes the LaunchAgent plist of earlier builds
  (`com.kuziukov.shepot.agent`).
- Agents never launch any `.app` bundle, including Xcode builds. Exercise
  diagnostics through `scripts/self-test.sh` instead. A developer may Run the
  `Shepot` scheme in Xcode: the debug build quits the running instance and
  runs as Shepot until it stops; opening `/Applications/Shepot.app` restores
  the installed one.
- Shepot opens its settings window itself unless launched as a login item or
  with `--background`, and once per launch when macOS permissions are
  missing; at login with permissions granted it stays quiet.
- Never change the signing identity during an installation. Preserve the
  installed designated requirement: the existing Apple Development or
  Developer ID identity of team `3DX8D7L7Y6`.
- Never call `tccutil reset` automatically. Permission removal is an explicit
  user action.
- Never open more than one macOS privacy pane for a permission request.

## Build, Test, Install

- `scripts/self-test.sh [suite ...]` builds Debug with Xcode and runs the
  command-line self-tests (default suite: `all`).
- `scripts/install-local.sh` builds Release into a temporary directory, signs
  with the stable local identity when available, replaces the single
  installed bundle, and relaunches Shepot quietly if it was running.

## Updates

- Updates are delivered only by Sparkle from `appcast.xml` on `main`
  (`SUFeedURL`). Automatic checks are opt-in (`SUEnableAutomaticChecks` is
  `NO`); the app makes no update request unless the user asks or opts in.
- Sparkle runs in the app process; the settings window calls it directly.
- The EdDSA private key lives only in the publisher's login Keychain
  (`generate_keys --account shepot`). Never regenerate or replace it, and
  never change `SUPublicEDKey`: existing installs would reject every update.
