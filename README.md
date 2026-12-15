# tinyBell

Send a reminder to the family Mac, ring it from a phone, or check whether a routine is due before a break.

<p align="center"><img src="demo/phone.png" width="270" alt="Phone controls for a reminder, brightness, volume and an intercom call"></p>

The Ukrainian phone controls are shown with a simulated device state. The client needs a compatible home service for commands. The Swift package includes the rules and the processes that apply them. `swift test` passes 232 tests across 13 test files and 37 suites in `TinyBellCore`; the tests do not exercise the three executable targets.

## When to use it

- **Routine and chore gating**: distinguish currently due routines from future scheduled items before unlocking leisure time (`Routine.swift`, `RoutineStore.swift`).
- **Schedule and lock precedence**: enforce that parent locks outrank dismissible messages and sync cleanly with daemon snapshots (`OverlayState.swift`, `Schedule.swift`, `PolicyStore.swift`).
- **Intercom and consent state machines**: keep microphones closed during ringing until explicitly accepted with push-to-talk, and validate video consent transitions (`IntercomSession.swift`, `FamilyMessages.swift`, `RelayRules.swift`).
- **Study assignments and perimeter rules**: track assignment windows, power clamping, edge docking, and WebSocket/HTTP framing (`StudyAssignment.swift`, `Perimeter.swift`, `EdgeDock.swift`, `HTTP.swift`).

## What runs where

| Component | Role |
| --- | --- |
| [TinyBellCore](Sources/TinyBellCore) | Schedules, family messages, policy validation and intercom state |
| [tinybelld](Sources/tinybelld) | Local state, device policy and authenticated commands |
| [tinybell-screen](Sources/tinybell-screen) | Visible reminders, calls and the family panel in the signed-in desktop session |
| [tinybell-relay](Sources/tinybell-relay) | Optional relay for the companion client |
| [Phone controls](phone) | Draft browser interface (`GET /state`, `POST /cmd`, `POST /intercom`; see limitations below) |

## Build and test

```sh
swift build
swift test
```

This source distribution includes the three executable targets and excludes deployment secrets, real family settings and device records. Building the package does not install a daemon. The Swift targets use Foundation, AppKit and other Apple system frameworks.

Family-message wire IDs are `parent1` and `parent2`. Archives from earlier personal builds need a private mapping to these IDs before import; this public package does not include that mapping. To add an optional companion media app, set `TINYBELL_COMPANION_MEDIA_BUNDLE_ID` for `tinybell-screen`; no companion app is bundled or assumed by default.

## What you must provide yourself

- **Token and runtime configuration files**:
  - Daemon token file at `/Library/Application Support/tinybell/token` (or under `TINYBELL_HOME`) and optional delivery token at `family-delivery-token`, plus optional `schedule.json` and `tunnel.url` ([DeviceDaemon.swift](Sources/tinybelld/DeviceDaemon.swift), [FamilyMailbox.swift](Sources/tinybelld/FamilyMailbox.swift), [main.swift](Sources/tinybelld/main.swift)).
  - Relay token file (`<tokenFile>`) passed to `tinybell-relay`, plus `<daemonTokenFile>` when proxying `/api/*` ([tinybell-relay main.swift](Sources/tinybell-relay/main.swift)).
  - Screen intercom configuration at `/Library/Application Support/tinybell/intercom.json` (`{"url":"...","token":"..."}`) ([IntercomTransport.swift](Sources/tinybell-screen/IntercomTransport.swift)), and optional ring clips under `/Library/Application Support/tinybell/sounds/` ([AppControl.swift](Sources/tinybell-screen/AppControl.swift)).
- **launchd units**: No `LaunchDaemon` (`tinybelld`), `LaunchAgent` (`tinybell-screen`), or `tinybell-relay` service plists or installers are included.
- **HTTPS proxy in front of `tinybell-relay`**: The relay binds its phone HTTP listener to loopback only (`127.0.0.1:8897` by default, or `TINYBELL_RELAY_PAGE_PORT`) and expects an external HTTPS proxy such as `tailscale serve` ([Relay.swift](Sources/tinybell-relay/Relay.swift), [PageServer.swift](Sources/tinybell-relay/PageServer.swift)).
- **Optional Telegram notifier script**: `tinybell-relay` sends Telegram notices only when given a Python bridge path as its 5th argument or via `TINYBELL_TELEGRAM_BRIDGE` that accepts `<bridge> send --instance exampleBot --text <line>` and prints a final JSON line with `"ok": true` ([tinybell-relay main.swift](Sources/tinybell-relay/main.swift), [Notifier.swift](Sources/tinybell-relay/Notifier.swift), [RelayRules.swift](Sources/TinyBellCore/RelayRules.swift)).
- **Quest and study HTML assets**: `RoutineQuestWindow` and `StudyWindow` look for `/Library/Application Support/tinybell/quest/index.html` and `/Library/Application Support/tinybell/quest/study.html` ([RoutineQuestWindow.swift](Sources/tinybell-screen/RoutineQuestWindow.swift), [StudyWindow.swift](Sources/tinybell-screen/StudyWindow.swift)). Those files are not in this repository; without them, both windows display a static fallback notice.

## Current limitations

- **Missing design notes**: 18 comments in [Package.swift](Package.swift), `Sources/`, and `Tests/` refer to `docs/intercom-protocol.md` and `docs/features-v2.md`, which are not included in this repository.
- **Phone client route and asset mismatch**: [phone/app.js](phone/app.js) calls `GET /state`, `POST /cmd`, and `POST /intercom`. `tinybelld` serves `/state` and `/cmd` directly without `/intercom` ([DeviceRoutes.swift](Sources/tinybelld/DeviceRoutes.swift)); `tinybell-relay` forwards `/api/state` and `/api/cmd` (and `/api/family`, `/api/routine`, `/api/assignment`, `/api/voice`, `/api/history`, `/api/shot`), expects WebSocket `/ws` on port `8898` for intercom, and allow-lists optional static files (`control.js`, `manifest.webmanifest`, `icon.png`, `apple-touch-icon.png`) that are not present in [phone](phone) ([PageServer.swift](Sources/tinybell-relay/PageServer.swift), [RelayRules.swift](Sources/TinyBellCore/RelayRules.swift)).
- **Makefile target mismatch**: [Makefile](Makefile) sets `TARGET = x86_64-apple-macosx10.13` and does not embed [Info.plist](Sources/tinybell-screen/Info.plist) or build `tinybell-relay`, while [Package.swift](Package.swift) targets `.macOS(.v10_15)` (needed for `URLSessionWebSocketTask` and `Network.framework`) and links `Info.plist` into `tinybell-screen`.
- **Sample starter routine**: `RoutinePlan.starter` in [Routine.swift](Sources/TinyBellCore/Routine.swift) defines a hard-coded pet-care and after-school sample schedule until replaced via `/routine/cmd`.
- **Test coverage**: `swift test` covers only `TinyBellCore`; `tinybelld`, `tinybell-screen`, `tinybell-relay`, and [phone/app.js](phone/app.js) have no automated tests in this repository.

## Privacy and permissions

Use only on devices you administer with the knowledge and consent of the people using them. The daemon can change network settings, lock a session and read browsing history. Screen, microphone and camera functionality requires reviewing device permissions. Keep the service on a trusted network. Inspect the [daemon entry point](Sources/tinybelld/main.swift) before configuring it. This release has not been tested on another household’s devices.

## Authorship and rights

Original project code by [Edwin Novak](https://github.com/edwin0912-00). Publication grants no additional license to reuse, modify or redistribute this work. Existing licenses, contributor rights and third-party notices remain in effect.
