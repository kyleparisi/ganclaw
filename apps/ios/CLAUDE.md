# CLAUDE.md — Ganclaw iOS app

Native SwiftUI client for ganclaw's app channel (`internal/appchannel`).
Design reference: the "Relay" canvas (inbox, thread, attach sheet, drive
mode, copy blocks, scheduled-job thread).

## Build & test

The Xcode project is generated from `project.yml` with xcodegen and is not
committed. Everything runs through one script, locally or in CI
(`.github/workflows/ios.yml`):

```bash
brew install xcodegen
apps/ios/test/run.sh                     # build, unit tests, control-server tests
SKIP_UNIT=1 PYTEST_ARGS="-k drive" apps/ios/test/run.sh
```

Screenshots of every tested screen land in `apps/ios/test/artifacts/`
(CI uploads them as the `ios-artifacts` artifact). Look at them when you
change UI.

## Native Mac app (`GanclawMac` target)

A separate macOS target in the same `project.yml`. It compiles `Ganclaw/Model`, `Net`, `Platform`
(minus the UIKit composer) and the shared views (`MessageRow`,
`MessageContent`, `FileView`, `JobViews`, `InboxView`'s rows,
`VoiceSettingsView`, `Overlays`), plus `GanclawMac/`: a `NavigationSplitView`
window (agents sidebar + thread), an NSTextView composer (Return sends,
⇧Return adds a line, pasted images appear inline above the input box), a drag-and-drop attach sheet,
a light-theme desktop Voice Mode sheet (`MacDriveView`), a Settings window (including macOS local notifications and Dock badge status) and an Agent menu (⌘1–9, ⇧⌘D drive, ⌘. stop).

```bash
xcodebuild -project apps/ios/Ganclaw.xcodeproj -scheme GanclawMac -destination 'platform=macOS' build
```

On the Mac a sidebar selection *replaces* `state.path` (`AppStore.select`)
instead of pushing, so `path.last` is still the open page and read
tracking works unchanged. Shared views must build for both: use
`#if os(iOS)` / `canImport(UIKit)` and the helpers in
`Views/PlatformModifiers.swift` (`hidesNavigationBar()`,
`inlineNavigationBar()`) rather than navigation-bar APIs, and
`PlatformImage` instead of `UIImage`. `tools/gencap` writes usage strings
into both `Ganclaw/Info.plist` and `GanclawMac/Info.plist`. The native app
has the iOS app's bundle ID (`com.kyleparisi.ganclaw`): it is the macOS
half of the same App Store Connect record, uploaded with
`tools/testflight.sh --mac --upload`. It is sandboxed (the Mac App Store
requires it), so its pairing lives in its own container; a new file or network need means a
sandbox entitlement in `Capability.macSandboxEntitlements`. It has no
control server yet.

## Control server (Debug builds only)

Like bufflehead's, the app embeds an HTTP control server for tests,
compiled only when `CONTROL_SERVER` is set (Debug). It binds 127.0.0.1 on
`GANCLAW_CONTROL_PORT` (default: a free port) and prints on launch:

```
Control server: http://127.0.0.1:<port>
Control key: <key>
```

Every request needs `Authorization: Bearer <key>`. The key is minted per
launch unless `GANCLAW_CONTROL_KEY` pins it (the harness does). Both are also
written to `<app tmp>/ganclaw-control.json`. Other launch variables:
`GANCLAW_FAKE_SPEECH=1` (drive mode without mic/speaker; `/drive/say`
injects speech) and `GANCLAW_EPHEMERAL=1` (nothing saved to the Keychain).
Pass them through simctl with the `SIMCTL_CHILD_` prefix.

The simulator shares the Mac's loopback, so curl works directly:

```bash
curl -H "Authorization: Bearer $KEY" http://127.0.0.1:$PORT/state
curl -H "Authorization: Bearer $KEY" http://127.0.0.1:$PORT/ui-tree
curl -H "Authorization: Bearer $KEY" -d '{"id":"inbox.row.infra"}' http://127.0.0.1:$PORT/tap
curl -H "Authorization: Bearer $KEY" http://127.0.0.1:$PORT/screenshot > s.png
```

Routes (`Ganclaw/Control/ControlRoutes.swift`):

- UI, acting like a user: `GET /ui-tree` (controls on screen with ids,
  labels, frames, enabled), `POST /tap {"id"|"label"}` (runs a button's
  action; on the message box it focuses it), `POST /scroll {"id","to":
  "top"|"bottom"}` (scrolls a scroll view and runs what a user scroll
  does), `GET /screenshot`, `GET /clipboard`.
- Reply gestures: `POST /swipe {"id":"message.<id>","dx":-80,"dy":0}`
  runs the visible row's swipe-completion handler. Unit tests cover direction
  and distance thresholds; this route does not synthesize UIKit touch events.
  It returns 200 whenever the row is swipeable, even if the drag is too short
  to select it: read `reply_to` from `/state` to see whether it did. System
  notices aren't swipeable (404).
- State: `GET /state` (the whole `AppState` as snake_case JSON, plus
  `screen`, `inbox_rows`, and `speech` with fake speech), `GET /actions`.
- Intents (the same AppStore methods views call, for what a simulator
  can't tap): `/pair`, `/unpair`, `/refresh`, `/navigate`, `/notification`, `/filter`,
  `/type`, `/composer/paste`, `/send`, `/choose`, `/stop`, `/reset`, `/attach/open|add|note|send|close`,
  `/drive/start|say|mute|short|repeat|exit`.

Prefer `/tap` in tests: it runs the same closure as the real button, and
only while that button is on screen and enabled. Build tappable controls
with `CButton("id") { action } label: { … }` and mark other views the tests
read with `.control("id", label:)` (`Control/ControlRegistry.swift`); in
Release both are just an accessibility identifier. Ids look like
`inbox.row.<agent>`, `composer.send`, `action.<message id>.<label>`,
`copy.<message id>.<segment>`; keep them stable. Don't put an id on a whole
screen: in SwiftUI a container's identifier overrides its children's.
(The tree is not read from SwiftUI's accessibility elements: those only
exist while an assistive technology is attached.)

The tests run against `tools/fakeserver`: ganclaw's real app channel with
scripted agents (canned replies streamed in chunks), plus admin routes to
seed history, start job runs and post messages.

## Architecture: state, then render

Same rule as bufflehead's UI: the screen is a projection of state.

- `Model/AppState.swift` — all UI state in one value. `apply(_ Action)` is
  the only way it changes and is pure (no I/O); unit-tested in
  `GanclawTests` (the model files also compile on Linux).
- `Model/AppStore.swift` — owns the state; runs effects (HTTP, WebSocket,
  uploads, speech) and feeds results back as actions. Never assign
  `state` fields directly; add an action.
- Views read `store.state` and call `store.send(...)` or an intent method.
  Navigation (`path`), sheets (`attach.presented`) and drive mode
  (`drive.active`) are state, bound through `Binding(get:set:)` that
  dispatch actions.
- `Net/` — `APIClient` (REST), `EventStream` (WebSocket with reconnect),
  Keychain credentials, `ganclaw://pair` links.
- `Platform/` — the only code that touches the device (see below).

## Platform layer: device access through capability clients

Modelled on investor-be's server clients (`SNSClient`, `SendGridClient`):
each device API is a struct of closures (`SpeechClient`, `RecorderClient`,
`PasteboardClient`, `KeychainClient`, `DeviceClient`) grouped in `Platform`.
`Platform.live()` binds the real APIs; tests start from `Platform.inert` and
replace the closures they need inline (`GanclawTests/PlatformTests.swift`).
Nothing outside `Platform/` imports AVFoundation, Speech or Security, or uses
UIPasteboard/UIDevice/`isIdleTimerDisabled` directly. Keep it that way.

`Platform/Capability.swift` is the manifest of privacy-sensitive
capabilities: Info.plist usage key and text, Mac entitlement, and what each
requires. From it:

- `tools/gencap` writes the usage strings into `Info.plist` and generates
  `Generated/Ganclaw-mac.entitlements` on every build (pre-build phase in
  `project.yml`). `test/run.sh` and CI run `tools/gencap/run.sh --check`
  first, so committed files can't drift, and CI compares the signed Mac
  app's entitlements with the manifest.
- Live clients call `check.require(.capability)` before touching the API.
  `CapabilityCheck.live` reads the running binary's Info.plist and, on the
  Mac, its signed entitlements, so a missing declaration is a
  `PlatformError` shown to the user instead of the OS killing the app.

To use a new device API: add a `Capability` case, add or extend a client in
`Platform/`, call `check.require` in its live implementation, and run
`tools/gencap/run.sh`. Callbacks from Apple frameworks arrive off the main
thread: make them `@Sendable` and hop with `Task { @MainActor in … }`.

Drive mode's live speech (`Platform/Live/SpeechLive.swift`) starts the mic
once per session and swaps only the recognition task per utterance (restarting
the engine flickers the system mic indicator). Callbacks from a replaced task
are dropped by a generation check (`SpeechGate`), and quick failures back off
(`RecognitionRestarts`). Recognition pauses while TTS plays and for a
route-aware cooldown afterward on both iOS and macOS so the mic never hears
spoken replies (including speakerphone, Bluetooth, and CarPlay tail audio).
Pause (`drive.muted`) stops only the mic; replies are still spoken.

Presented views (`.sheet`, `.fullScreenCover`) get `.environment(store)`
explicitly: on the Mac a presented view doesn't inherit it, and reading a
missing `@Environment` object traps.

Server contract: `internal/appchannel` (Go). Replies may end with
`BUTTONS: A | B` (shown as buttons; a tap answers that message), and drive
mode sends `voice: true` so the agent answers briefly, with details after
a `---` line (spoken part before it).
