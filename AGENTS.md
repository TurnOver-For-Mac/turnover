# Repository Guidelines

## Project Structure & Module Organization

TurnOver is a Swift 6 macOS screen reader, a replacement for VoiceOver that hands back to it when it quits or hangs. `Package.swift` defines its targets:

- `Sources/TurnOver/`: app lifecycle, keyboard handling, menus, and VoiceOver coordination.
- `Sources/Core/`: shared reading, navigation, text, speech policy, keys, settings and plugins, grouped by responsibility.
- `Sources/Views/`: reusable window and document reading models. Core and Views still compile in TurnOverCore.
- `Sources/Experiments/`: shared investigation index and records, excluded from default builds. See `Sources/README.md` for the source map.
- `Sources/System/`: shared Mac menus, prompts, notifications, application chooser and built-in app registration. These files still compile in TurnOverCore.
- `Sources/Apps/`: app implementations and records. Implementations still belong to TurnOverCore: `Package.swift` discovers the `Core`, `Views` and `System` folders and explicitly lists app Swift files. Add new app files to that list; new shared Core, Views or System files are discovered automatically. Run `python3 Tools/build-app-index.py` after app-record or documentation changes; it generates the app index and the Apps exclusions in `Package.swift`. App tests, fixtures and experiments are excluded. See `Sources/Apps/README.md`, and `MODULE-GUIDE.md` for writing a module. A module that needs shared Core behaviour asks for a building block (`docs/BUILDING-BLOCKS.md`) rather than changing shared code in the module's pull request.
- `Sources/TurnOverAX/`, `TurnOverSpeech/`, `TurnOverBraille/`, and `TurnOverControl/`: accessibility, audio, braille, and local communication.
- `Sources/TurnOverTrustKeeper/` and `Sources/TurnOverPluginWire/`: the keeper, a small sandboxed XPC service inside the app (`Contents/XPCServices/TurnOverTrustKeeper.xpc`, product `turnover-trust-keeper`, only the App Sandbox entitlement) that holds the receipts for plugin scripts, so no program running as the person can write them. It answers only the app it sits in, signed by the same team, and refuses to touch a file unless it is really sandboxed. Its rule: every refusal fails closed. When it cannot be reached or refuses, no script is approved in that run and none can be, and nothing falls back to a file. Only a developer build (`Edition.isDevBuild`) keeps a sealed file instead. `build.sh` proves it with `Tools/check-trust-keeper.sh` and `turnover --check-trust-keeper`; no private API is involved. See `docs/PLUGIN-SCRIPTS-PLAN.md`, "The keeper".
- `Sources/TurnOverTests/`: test executable; `Tests/Fixtures/` and `Tests/Plugins/`: recorded windows and plugin samples.
- `Resources/`: bundle configuration, sounds, recipes, and keymaps. `Helpers/` contains separate Swift packages; `Tools/` contains development utilities.
- `Guides/` contains user documentation; `docs/` contains plans. Consult `ARCHITECTURE.md` and `PATTERNS.md` before changing shared behavior.

## Build, Test, and Development Commands

Use a Mac with full Xcode 27 and the macOS 27 SDK; the app targets macOS 14 onward.

- `./build.sh --no-install`: compile, run tests and helper self-tests, and assemble/sign `~/Library/Developer/TurnOver/build/TurnOver.app`.
- `./build.sh`: additionally replace `/Applications/TurnOver.app` and restart it.
- `~/Library/Developer/TurnOver/build/release/turnover-tests -v`: rerun tests verbosely; add a name substring to filter.

Both build commands check source membership, the generated app index and app-record exclusions, then compile and run tests; `./build.sh` is not an install-only step. Allow a minute or two, with longer builds possible after larger changes. The last displayed product name can remain unchanged while compilation continues; check compiler activity before treating it as a hang. On GitHub's machines (`GITHUB_ACTIONS=true`) a failing test gets one second try and fails only if it fails twice, and the pass is listed; on a developer's Mac every test is strict. `TURNOVER_TEST_SECOND_TRY=1` or `0` forces it on or off. Running `turnover-tests` directly only reruns tests and does not build anything.

For a byte-identical folder move, verify file hashes/modes, target membership, build and tests; no reinstall or listening trial is required. Behavior changes still require the installed-app loop and the owner's trial.

For real app testing, follow the README's Developing loop: `./build.sh --no-install`, then `./build.sh`, then exercise `/Applications/TurnOver.app` and inspect the newest log in `~/Library/Application Support/TurnOver/logs/`. Do not use `swift run turnover` for this: the app needs its bundle configuration, resources, embedded helpers, and the code signature its permissions are tied to. A bare executable does not reproduce the installed app's behavior.

## Coding Style & Naming Conventions

Match surrounding Swift: four-space indentation, `UpperCamelCase` types, and `lowerCamelCase` functions/properties. Name files for their primary type or responsibility. No formatter or linter configuration is checked in.

Edit resource JSON rather than generated `EmbeddedResources.swift`; `build.sh` regenerates it. Follow `TESTING.md` when regenerating key-reference guides.

## Swift House Rules

These rules apply to new work. Improve old code where the change touches it; keep wider cleanup in separate, focused pull requests.

### Concurrency and ownership

Keep app and reader state on the main actor. `TurnOver` and `TurnOverCore` use `.defaultIsolation(MainActor.self)` in `Package.swift`, as do several helper and test targets. This is a per-target setting: `TurnOverSpeech`, `TurnOverAX` and `TurnOverControl` do not inherit it, and `TurnOverBraille` is Objective-C. Check the target's settings and the declaration's isolation before moving work across a boundary. Preserve Swift 6 checking.

Use the existing owners for work that leaves main:

| Mechanism | Ownership and return path |
| --- | --- |
| Speech (`Sources/TurnOverSpeech/SpeechPlayer.swift`) | Playback requests enqueue onto the serial speech queue; renderer and player callbacks return there before touching playback state. Synthesizer calls have their own queue because they can hang; settings shared with main use `settingsLock`. Speech completions run on the speech queue: hop to main before changing reader state, as `Sources/Core/Speech/SayAll.swift` does. |
| Braille (`Sources/TurnOverBraille/TOAppleBraille.m`) | USB, HID and Bluetooth drivers live on the braille thread with its run loop. Polls and writes share `_driverBusy`, because driver waits pump that run loop. Pending frames coalesce; results return on main. `close` from main waits for the driver to unload before handing back to VoiceOver. Never wait for main from the braille thread. |
| Keyboard (`Sources/TurnOver/KeyboardHandler.swift`) | The tap and HID manager own a thread and run loop. Read the locked `KeySettings.current` snapshot there, never mutable `config`. `Sources/Core/Keys/ScriptHandler.swift` asks main for the decision with a 150 ms limit and handles late answers; preserve the timeout and replay order. |

For synchronous callbacks, `onMain` in `Sources/Core/Support/Locked.swift` accepts a `@MainActor` closure and schedules it on main. Async code can call an actor-isolated function with `await` or use `await MainActor.run`. `MainActor.assumeIsolated` only asserts an existing guarantee; it does not move execution. Use it only where the callback's main-actor execution is established.

`Task {}` created in main-actor-isolated code inherits that isolation; it does not move blocking work off main. Keep slow I/O, driver waits and large accessibility walks out of new main-actor work, with a deadline or cancellation path. Prefer structured concurrency for new async operations; retain the queues and run-loop threads needed by the existing framework bridges. Pass checked `Sendable` values or snapshots across boundaries. Do not hold a lock across `await`; after suspension or a delayed callback, recheck the focus, request generation or cancellation state before applying a result.

Every new `nonisolated(unsafe)` or `@unchecked Sendable` needs an adjacent comment explaining why checked isolation cannot express the boundary and what makes **every** access safe: the named lock, owning serial queue/thread, or exclusive transfer. Include setup, callbacks and teardown in that reasoning. These markers do not provide synchronization. Fix ownership first; do not use them, or `@preconcurrency`, just to silence a diagnostic. Existing uses are not permission to copy an unexplained exception.

### Private APIs

Keep private interfaces in their existing narrow bridges. The current dependencies and their purposes are:

| Interface | Where and why |
| --- | --- |
| VoiceOver braille driver bundles; `ScreenReaderOutput` and `ScreenReaderBrailleDriver` frameworks | `Sources/TurnOverBraille/TOAppleBraille.m` loads Apple's display drivers from `/System/Library/ScreenReader/BrailleDrivers` to exchange cells and keys with supported USB and Bluetooth displays. |
| `BrailleTranslation.framework` (`BRLTTableEnumerator`, `BRLTServiceTranslator`) | The same bridge uses VoiceOver's translation tables for output and braille input. Missing output translation falls back to TurnOver's computer braille; input translation returns no text when its table or translator is unavailable. |
| `MultitouchSupport.framework`, including `MTActuator` | `Helpers/trackpad-gestures/Sources/trackpad-gestures/main.swift` reads finger contacts for VoiceOver-style gestures; `Haptics.swift` plays Force Touch waveforms, with public `NSHapticFeedbackManager` as its fallback. The private interface stays in the helper. |
| `responsibility_spawnattrs_setdisclaim` | `Sources/Core/Support/DisclaimedSpawn.swift` asks macOS to separate a helper's permission responsibility from TurnOver's, so it does not borrow Accessibility and Input Monitoring access. Check the returned `disclaimed` flag: the current bridge can still launch when this call is unavailable or fails. |
| `sandbox_init` | `Sources/TurnOverPluginHost/Sandbox.swift` locks the plugin script host program in a sandbox (nothing allowed but reading the system's own libraries) before it reads a byte from TurnOver. Public but long deprecated; browsers still use it. Checked on macOS 27.2, 14 Nov 2026 and again 15 Nov 2026: a sandboxed host could not open a file in the home folder, write to /tmp, connect to 127.0.0.1 or start a program, and JavaScriptCore still ran. If it fails the host exits with status 3, scripts do not run, and everything else in TurnOver is unchanged. `turnover-plugin-host --self-test` repeats the check and `build.sh` runs it. |
| `AudioDeviceDuck` | `Sources/Core/Speech/Ducking.swift` lowers other audio clients while leaving TurnOver's voice at full volume. This avoids recording and replaying system audio, which needed recording permission and extra work. Missing symbols disable ducking; preserve restoration on speech end, handover, device changes and exit. |
| Optional `AXAttributedDescription` provider attribute | `Sources/Apps/SystemSettings/SystemSettingsLabels.swift` reads a bounded label through public AX calls when Settings buttons omit standard title, description and help. Observed on macOS 27.2, Settings 1.0 (2027.1.9.102), 29 Oct 2026. No private symbol or framework is loaded. Missing, malformed or oversized values use the existing object name. Keep this undocumented provider dependency confined to Settings. |
| Siri voice discovery | `Sources/Core/Settings/SiriVoices.swift` reads VoiceServices subscriptions, installed natural asset metadata and the SiriTTSService AssistantVoiceMap resource on macOS 27.2.1. Compiled AVSpeech clients omit Siri voices. No framework is loaded or preferences written. Missing metadata leaves the generic assistive voice and Manage Siri voices available. Selection uses public AX actions and verifies Read & Speak’s stored identifier. |

`Sources/Core/Keys/VoiceOverCommands.swift` and `Sources/Core/Speech/VoiceOverSounds.swift` also read private ScreenReader resources for copied command names and familiar event sounds. Preserve their missing-resource fallbacks. The `voiceover-quiet` helper's Core Audio process tap is a public API, separate from the private ducking call.

For any new private API, the pull request must name the public alternatives considered and explain why they cannot provide the required behavior. Document the reason beside the bridge, the macOS versions checked, and what happens when a symbol, class or resource is absent or changes. Keep runtime availability checks and cleanup local to that bridge, and update this inventory.

### Simplicity

- Keep one mechanism per file. Extend the existing owner; keep app-specific exceptions in that app's module and shared behavior in the core.
- Comments explain why a workaround or boundary exists and what was observed. Date the observation or measurement, with the app/macOS version when relevant, so someone can retest it later.
- Use the existing frameworks and helpers. Do not add dependencies as part of a routine change; obtain maintainer agreement first, as required by `CONTRIBUTING.md`.

## Testing Guidelines

Tests use a custom harness, not XCTest or `swift test`. Add regression cases to the relevant `*Tests.swift`, using descriptive `test("feature: behavior")` names and `check`/`expect`. No percentage coverage threshold is configured. Run the full build before submitting; check speech changes by ear. Record only public sample content in fixtures, never private mail, chats, or documents.

## Commit & Pull Request Guidelines

History uses descriptive subjects, often prefixed by an area, such as `CI: checkout v5`. Sign off every commit for the DCO: `git commit -s`.

Keep each PR to one change; describe the fix and verification. Link a relevant issue. Open an issue before larger features or changes to focus, speech, keys, or VoiceOver handover. Follow `CONTRIBUTING.md`.

Say what was checked and the result: build/test commands, named regression tests or recorded windows, and what was heard for speech changes. For live checks, name the apps and macOS version, keyboard style, and relevant modes (for example browse/focus mode or which reader leads with VoiceOver on). Name the display and USB/Bluetooth connection for braille changes. State anything untested; a passing build does not establish how speech sounds or a handover behaves. For documentation-only changes, say so and describe the checks that apply.

## Release notes: the donation ask

Every full build (a whole number: 25, 26, 27, the builds that bring new things) ends its release notes with the "Support TurnOver" section, word for word as `ASK` in `make-changes.py`. Point builds such as 25.1 and 25.2 never carry it. `make-changes.py notes` adds it for whole-number builds, so notes made from CHANGELOG.md get it by themselves; a hand-written `release-notes.md` must be passed through `make-changes.py ask CHANGELOG.md <build> <notes file>` before publishing. The notes reach the update window, the update feed and the GitHub release from the same file. Change the wording only on the maintainer's word.
