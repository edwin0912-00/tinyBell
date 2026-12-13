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
| [Phone controls](phone) | Browser interface for reminders and household controls |

## Build and test

```sh
swift build
swift test
```

This source distribution includes the three executable targets and excludes deployment secrets, real family settings and device records. Building the package does not install a daemon. The Swift targets use Foundation, AppKit and other Apple system frameworks.

Family-message wire IDs are `parent1` and `parent2`. Archives from earlier personal builds need a private mapping to these IDs before import; this public package does not include that mapping. To add an optional companion media app, set `TINYBELL_COMPANION_MEDIA_BUNDLE_ID` for `tinybell-screen`; no companion app is bundled or assumed by default.

## Privacy and permissions

Use only on devices you administer with the knowledge and consent of the people using them. The daemon can change network settings, lock a session and read browsing history. Screen, microphone and camera functionality requires reviewing device permissions. Keep the service on a trusted network. Inspect the [daemon entry point](Sources/tinybelld/main.swift) before configuring it. This release has not been tested on another household’s devices.

## Authorship and rights

Original project code by [Edwin Novak](https://github.com/edwin0912-00). Publication grants no additional license to reuse, modify or redistribute this work. Existing licenses, contributor rights and third-party notices remain in effect.
