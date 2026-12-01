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
- Local installation must atomically replace that bundle and restart only
  `com.kuziukov.shepot.agent`.
- The LaunchAgent always points at the installed bundle, never at a build in
  DerivedData.
- Agents never launch any `.app` bundle, including Xcode builds. Exercise
  diagnostics through `scripts/self-test.sh` instead. A developer may Run the
  `Shepot` scheme in Xcode: it opens only the debug build's settings window,
  which replaces an open installed window and controls the installed agent.
  Debugging the agent itself is opt-in through the `Shepot Agent` scheme: it
  stops the installed agent and runs the debug build as the agent; Restart in
  the settings window or opening `/Applications/Shepot.app` restores the
  installed agent.
- The agent opens the settings window itself only when started outside
  launchd (`XPC_SERVICE_NAME` is not the agent label) or once per launch when
  macOS permissions are missing; at login with permissions granted it stays
  quiet.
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
  installed bundle, and restarts the background agent without opening
  another app window.

## Updates

- Updates are delivered only by Sparkle from `appcast.xml` on `main`
  (`SUFeedURL`). Automatic checks are opt-in (`SUEnableAutomaticChecks` is
  `NO`); the app makes no update request unless the user asks or opts in.
- Sparkle runs in the agent. The control panel asks it to check through the
  `com.kuziukov.shepot.check-for-updates` distributed notification, and
  restarts an agent still running a previous build.
- The EdDSA private key lives only in the publisher's login Keychain
  (`generate_keys --account shepot`). Never regenerate or replace it, and
  never change `SUPublicEDKey`: existing installs would reject every update.
