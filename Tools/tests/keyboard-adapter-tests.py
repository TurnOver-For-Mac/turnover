#!/usr/bin/env python3
"""Run real tap callback bodies with OS posting, speech and main-thread decisions isolated.
Requires a matching build of TurnOverCore. Never starts a tap or a reader.
"""
from pathlib import Path
import subprocess, tempfile, os, shutil
repo = Path(__file__).resolve().parents[2]
build = Path(os.environ.get('TURNOVER_BUILD', Path.home() / 'Library/Developer/TurnOver/build'))
product = build / 'out/Products' / ('Debug' if '--tsan' in os.sys.argv or '--debug' in os.sys.argv else 'Release')
probe_build = Path(tempfile.gettempdir())
def body(s, marker, replacement):
    a=s.index('{',s.index(marker)); i=a+1; depth=1
    while depth:
        depth+=(s[i]=='{')-(s[i]=='}'); i+=1
    if callable(replacement):
        replacement=replacement(s[a+1:i-1])
    return s[:a]+'{\n'+replacement+'\n}'+s[i:]
def instrument_focus_worker(worker):
    captures, work = worker.split(' in\n', 1)
    return f'{captures} in\nAudit.withFocusQueries {{\n{work}\n}}'
def use_fixture_clock(source):
    for method in ('quartzNanoseconds', 'quartzTicks'):
        call = f'KeyboardEventTime.{method}(event.timestamp)'
        source = source.replace(call, f'KeyboardEventTime.{method}(event.timestamp, uptime: Audit.clockFor(event.timestamp))')
    return source

with tempfile.TemporaryDirectory(prefix='probe-', dir=probe_build) as tmp:
    p=Path(tmp)
    windows=(repo/'Sources/TurnOver/WindowsKeys.swift').read_text()
    windows=body(windows,'private static func emitChord(_ t:', '''Audit.posts.value.append(t.code)
Audit.targets.value.append(.init(code: t.code, flags: t.flags, times: t.times))''')
    windows=windows.replace('guard !CGEventSource.flagsState(.combinedSessionState).contains(.maskControl) else { return }',
                            'guard !Audit.controlHeld.value else { return }')
    windows=windows.replace('let time = ContinuousClock.now\n            let interval = Duration.seconds(max(1, NSEvent.doubleClickInterval))',
                            'let time = Audit.controlClock.value\n            let interval = Duration.seconds(max(1, Audit.doubleClickInterval.value))')
    windows=windows.replace('lastControlTap.value = ContinuousClock.now', 'lastControlTap.value = Audit.controlClock.value')
    # A real password field in the foreground must not change the simulated keyboard session.
    windows=windows.replace('IsSecureEventInputEnabled()', 'Audit.secureInput.value')
    windows=body(windows,'private static func submitBrowseCommand(_ name:', 'Audit.browseCommands.value.append(name)')
    windows=windows.replace('Self.posting.async { Self.postChord(t, source: source) }', 'Self.postChord(t, source: source)')
    windows=windows.replace('Self.posting.async { [self] in', 'do {')
    windows=windows.replace('Self.reportReads.async {', 'do {')
    for action in ['openHomeFolder', 'openDesktopFolder', 'openSystemSettings']:
        windows=windows.replace(f'GlobalCommands.{action}()', f'Audit.commands.value.append("{action}")')
    windows=windows.replace('NSPasteboard.general.string(forType: .string)', 'Audit.clipboard.value')
    windows=windows.replace('config.save()', 'Audit.commands.value.append("save settings")')
    windows=windows.replace('WindowsKeyReports.revertSettings()', 'Audit.commands.value.append("revert settings")')
    windows=windows.replace('_ = ProfileStore.shared.reload(force: true, quiet: true)', 'Audit.commands.value.append("reload plugins")')
    windows=windows.replace('Log.markOrCopy(announce: Self.say)', 'Audit.commands.value.append("mark log")')
    windows=windows.replace('let now = ContinuousClock.now', 'let now = Audit.browseClock.value')
    windows=windows.replace('VoiceOverSettings.appleScriptEnabled()', 'Audit.readAppleScriptPreference()')
    # 12 Dec 2026: a chord with no VoiceOver equivalent plays a tone, distinct from WrapBoundary.
    windows=windows.replace('Tones.unmappedReaderChord()', 'Audit.unmapped.value += 1')
    windows=body(windows,'private static func unavailable()', 'Audit.unavailable.value += 1')
    windows=body(windows,'static func say(_ text:', 'Audit.messages.value.append(text)')
    windows=windows.replace('Log.openInTextEdit()', 'Audit.openLog()')
    windows=windows.replace('NVDAMouse.click(right: right, announce: Self.say)', 'Audit.clickAtPointer(right: right)')
    windows=windows.replace('NVDAMouse.click(right: true, announce: Self.say)', 'Audit.clickAtPointer(right: true)')
    windows=windows.replace('NVDAMouse.lock(right: right, announce: Self.say)', 'Audit.lockAtPointer(right: right)')
    windows=body(windows,'private func setLock(', 'Audit.lockStates.value.append(on)')
    windows=windows.replace('private func handle(_ type:', 'func handle(_ type:')
    windows=windows.replace('static let shared = WindowsKeyLayer()', '''static let shared = WindowsKeyLayer()
    func auditPrepare() {
        lifecycle.lock.lock()
        let g = lifecycle.unsafeValue.session.requestStart()
        _ = lifecycle.unsafeValue.session.beginWorker()
        lifecycle.lock.unlock()
        layer = Layer(g)
    }
    func auditFinishWorker() {
        lifecycle.lock.lock()
        if let worker = lifecycle.unsafeValue.session.worker { _ = lifecycle.unsafeValue.session.finished(worker) }
        lifecycle.lock.unlock()
        layer = nil
    }
    func auditPassNext() { passNext = true }
    func auditCapsDown(_ down: Bool) { capsDown = down }
    @MainActor func auditStartWatchFocus() {
        if let layer { lifecycle.lock.withLock { _ = lifecycle.unsafeValue.session.report(layer.generation, ready: true) } }
        foregroundChanged()
    }
    @MainActor func auditWatchFocus() { auditStartWatchFocus(); auditFinishFocusRead() }
    @MainActor func auditNotifyFocus() { browseFocus.focusChanged() }
    @MainActor func auditScheduledFocusRead() -> DispatchWorkItem? { browseFocus.pendingRead }
    @MainActor func auditStartFocusRead() { browseFocus.pendingRead?.perform() }
    @MainActor func auditWaitForFocusRead() { browseFocus.reads.sync {} }
    @MainActor func auditFinishFocusRead() { auditWaitForFocusRead(); Audit.deliverFocusReply() }
    @MainActor func auditReadFocus() { auditStartFocusRead(); auditFinishFocusRead() }
    @MainActor func auditBrowseFocusChanged() { auditNotifyFocus(); auditReadFocus() }
''')
    windows=windows.replace('static var frontApp: FrontApp { foreground.value }', 'static var frontApp: FrontApp { get { foreground.value } set { foreground.value = newValue } }')
    windows=body(windows,'static func sendVoiceOverMessage(_ text:', 'Audit.messages.value.append(text)') if 'static func sendVoiceOverMessage(_ text:' in windows else windows
    windows=windows.replace('DispatchQueue.global(qos: .userInitiated).async { [self] in', 'Audit.pendingAvailability.value.append { [self] in')
    p.joinpath('WindowsKeys.swift').write_text(use_fixture_clock(windows))
    browse_focus=(repo/'Sources/TurnOver/WindowsBrowseFocus.swift').read_text()
    # Replay pids have no kernel notification source. Deliver notifications, timer work, and completed
    # replies explicitly so the main actor can see them in any order. Run the real AX walk on its worker.
    browse_focus=body(browse_focus,'private func observe(', 'observesBoth = Audit.focusObservesBoth.value')
    browse_focus=body(browse_focus,'reads.async { [self] in', instrument_focus_worker)
    browse_focus=browse_focus.replace('private let reads =', 'let reads =')
    browse_focus=browse_focus.replace('DispatchQueue.main.async { [self] in', 'Audit.enqueueFocusReply { [self] in')
    browse_focus=browse_focus.replace('private func focusChanged()', 'func focusChanged()')
    browse_focus=browse_focus.replace('private var pendingRead:', 'var pendingRead:')
    browse_focus=browse_focus.replace('DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)', 'Audit.focusDelays.value.append(delay)')
    browse_focus=browse_focus.replace('ContinuousClock.now', 'Audit.browseClock.value')
    p.joinpath('WindowsBrowseFocus.swift').write_text(browse_focus)
    handler=(repo/'Sources/TurnOver/KeyboardHandler.swift').read_text()
    handler=body(handler,'    @MainActor init()', '')
    handler=body(handler,'    func setLock(', 'Audit.lockStates.value.append(on)')
    handler=handler.replace('let nowNs = DispatchTime.now().uptimeNanoseconds', 'let nowNs = Audit.keyTime.value ?? DispatchTime.now().uptimeNanoseconds')
    handler=handler.replace('private func tapEvent(_ type:', 'func tapEvent(_ type:')
    handler=handler.replace('    static let marker:', '''    func auditPrepare() {
        lifecycle.lock.lock()
        let g = lifecycle.unsafeValue.session.requestStart()
        _ = lifecycle.unsafeValue.session.beginWorker()
        lifecycle.lock.unlock()
        layer = Layer(generation: g)
    }
    func auditTearDown() { if let layer { tearDown(layer) } }
    func auditCapsDown(_ down: Bool) { capsDown = down }
    func auditLoneState() -> Bool {
        controlAlone || loneShift.up(secureInput: false) || loneCommand.up(secureInput: false) || loneOption.up(secureInput: false)
    }
    static let marker:''')
    # The branches and routing are original; all external event delivery is a recording sink.
    for name, source in [('KeyboardHandler.swift',handler), ('KeyboardInsert.swift',(repo/'Sources/TurnOver/KeyboardInsert.swift').read_text()), ('KeyboardCaps.swift',(repo/'Sources/TurnOver/KeyboardCaps.swift').read_text())]:
        source=source.replace('event.postToPid(direct)', 'Audit.record(event, direct)')
        source=source.replace('event.postToPid(pid)', 'Audit.record(event, pid)')
        source=source.replace('replay.event.postToPid(replay.pid)', 'Audit.record(replay.event, replay.pid)').replace('event.postToPid(release.pid)', 'Audit.record(event, release.pid)')
        p.joinpath(name).write_text(use_fixture_clock(source))
    application=(repo/'Sources/TurnOver/KeyboardApplication.swift').read_text()
    application=application.replace('event.postToPid(pid)', 'Audit.record(event, pid)').replace('event.postToPid(owner)', 'Audit.record(event, owner)').replace('event.postToPid(destination)', 'Audit.record(event, destination)')
    application=application.replace('keypadRouter.passedToApplication(code: code)', 'if Audit.releaseAfterPublication.value { Audit.releaseAfterPublication.value=false; let up=event.copy()!; up.type = .keyUp; _=KeypadApplicationDelivery.continueEvent(owner:ObjectIdentifier(self),.keyUp,up) }; keypadRouter.passedToApplication(code: code)')
    p.joinpath('KeyboardApplication.swift').write_text(application)
    delivery=(repo/'Sources/TurnOver/KeypadApplicationDelivery.swift').read_text().replace('event.postToPid(pid)', 'Audit.record(event, pid)').replace('event.postToPid(destination)', 'Audit.record(event, destination)').replace('event.postToPid(release.pid)', 'Audit.record(event, release.pid)').replace('item.event.postToPid(item.pid)', 'Audit.record(item.event, item.pid)')
    p.joinpath('KeypadApplicationDelivery.swift').write_text(delivery)
    replay_source = (repo/'Sources/TurnOver/KeypadReplayDelivery.swift').read_text()
    replay_source = replay_source.replace('item.event.postToPid(item.pid)', 'Audit.record(item.event, item.pid)')
    replay_source = replay_source.replace('output.event.postToPid(pid)', 'Audit.record(output.event, pid)')
    replay_source = replay_source.replace('output.event.post(tap: .cghidEventTap)', 'Audit.record(output.event, 0)')
    replay_source = replay_source.replace('event.postToPid(pid)', 'Audit.record(event, pid)')
    replay_source = replay_source.replace('let (batch, retired) = reserveOutputBatch()', 'let (batch, retired) = reserveOutputBatch(); if let owner = Audit.retireDuringBatch.value { Audit.retireDuringBatch.value = nil; Audit.gateDuringBatch.value = hasPendingOutput; finishSleeping(owner: owner); finish(owner: owner) }')
    replay_source = replay_source.replace('postingQueue.async { drainOutputBatch() }', 'guard Audit.asynchronousOutput.value else { return }; postingQueue.async { Audit.workerBatches.value += 1; drainOutputBatch() }')
    replay_source = replay_source.replace('extension KeypadApplicationDelivery {', 'extension KeypadApplicationDelivery {\n nonisolated static func auditDrainBatch() { drainOutputBatch() }')
    p.joinpath('KeypadReplayDelivery.swift').write_text(replay_source)
    prompt=(repo/'Sources/TurnOver/KeyboardPromptKeys.swift').read_text().replace('event.post(tap: .cghidEventTap)', 'Audit.record(event, 0)')
    # 10 Dec 2026, the CoExist audit: synthesize the compensating release without opening a live HID event source.
    prompt=prompt.replace('keyboardEventSource: CGEventSource(stateID: .hidSystemState)', 'keyboardEventSource: nil')
    p.joinpath('KeyboardPromptKeys.swift').write_text(prompt)
    recovery=repo/'Sources/TurnOver/KeyboardRecovery.swift'
    if recovery.exists():
        s=recovery.read_text().replace('replay.event.postToPid(replay.pid)', 'Audit.record(replay.event, replay.pid)').replace('event.postToPid(release.pid)', 'Audit.record(event, release.pid)')
        p.joinpath('KeyboardRecovery.swift').write_text(s)
    hardware=(repo/'Sources/TurnOver/InsertHardware.swift').read_text()
    hardware=body(hardware,'static func start()', '')
    hardware=body(hardware,'static func overlapsDown(', 'return Audit.physicalHistory.value.overlapsDown(code:code,at:timestamp)')
    hardware=body(hardware,'static func observedDown(', 'return Audit.physicalHistory.value.observedDown(code:code,at:timestamp,currentDown:currentDown,after:capturedAt)')
    p.joinpath('InsertHardware.swift').write_text(hardware)
    modifier = repo/'Sources/TurnOver/InsertModifier.swift'
    if modifier.exists():
        text = modifier.read_text().replace('CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code))', 'Audit.hardwareDown.value.contains(code)')
        text = text.replace('nonisolated enum InsertModifier {', 'nonisolated enum InsertModifier {\n static func auditReset() { state.value = InsertKeyState() }')
        p.joinpath('InsertModifier.swift').write_text(use_fixture_clock(text))
    else:
        p.joinpath('InsertModifier.swift').write_text('nonisolated enum InsertModifier { static func auditReset() {} }')
    p.joinpath('Stubs.swift').write_text('''import Foundation
import AppKit
import CoreGraphics
import TurnOverCore
import TurnOverAX
nonisolated enum Audit {
 struct Delivery: Sendable { var code: Int64; var type: CGEventType; var pid: Int32 }
 struct Target: Equatable, Sendable { var code: Int64; var flags: CGEventFlags; var times: Int = 1 }
 static let deliveries = Locked<[Delivery]>([])
 static let posts = Locked<[Int64]>([])
 static let targets = Locked<[Target]>([])
 static let controlClock = Locked(ContinuousClock.now)
 static let controlHeld = Locked(false)
 static let doubleClickInterval = Locked<TimeInterval>(0.5)
 static let secureInput = Locked(false)
 static func openLog() -> Bool { commands.value.append("log"); return true }
 static func clickAtPointer(right: Bool) { commands.value.append(right ? "right click" : "left click") }
 static func lockAtPointer(right: Bool) { commands.value.append(right ? "right lock" : "left lock") }
 static let clipboard = Locked<String?>(nil)
 static let browseCommands = Locked<[String]>([])
 static let browseClock = Locked(ContinuousClock.now)
 static let appleScriptEnabled = Locked<Bool?>(true)
 static let appleScriptReads = Locked(0)
 static func readAppleScriptPreference() -> Bool? {
  appleScriptReads.value += 1
  return appleScriptEnabled.value
 }
 static let unavailable = Locked(0)
 static let unmapped = Locked(0)
 static let messages = Locked<[String]>([])
 static let focusDelays = Locked<[TimeInterval]>([])
 static let focusObservesBoth = Locked(true)
 static let focusReplies = Locked<[@MainActor @Sendable () -> Void]>([])
 static let focusQueryDelay = Locked<TimeInterval>(0)
 static let focusQueryWasOnMain = Locked<[Bool]>([])
 struct FocusQueryGate: Sendable {
  let entered = DispatchSemaphore(value: 0)
  let proceed = DispatchSemaphore(value: 0)
 }
 static let focusQueryGate = Locked<FocusQueryGate?>(nil)
 static func withFocusQueries(_ work: () -> Void) {
  if let gate = focusQueryGate.value {
   gate.entered.signal()
   _ = gate.proceed.wait(timeout: .now() + .seconds(2))
  }
  let delay = focusQueryDelay.value
  guard delay > 0 else { work(); return }
  AXReadScope.with(while: { true }, onQuery: {
   focusQueryWasOnMain.value.append(Thread.isMainThread)
   Thread.sleep(forTimeInterval: delay)
   return true
  }, work)
 }
 static func enqueueFocusReply(_ reply: @escaping @MainActor @Sendable () -> Void) {
  focusReplies.lock.withLock { focusReplies.unsafeValue.append(reply) }
 }
 @MainActor static func deliverFocusReply() {
  let reply = focusReplies.lock.withLock {
   focusReplies.unsafeValue.isEmpty ? nil : focusReplies.unsafeValue.removeFirst()
  }
  check(reply != nil, "CoExist focus worker supplies a reply")
  reply?()
 }
 static let asleep = Locked(false)
 static let hardwareDown = Locked<Set<Int64>>([82,114])
 static let voiceOverReading = Locked(true)
 static let pendingAvailability = Locked<[@Sendable () -> Void]>([])
 static let turnOverMessages = Locked<[String]>([])
 static let keyTime = Locked<UInt64?>(nil)
 static let eventUptime = Locked<UInt64?>(nil)
 // Original fixtures use explicit elapsed nanoseconds on their own timeline.
 static func clockFor(_ timestamp: UInt64) -> UInt64 { eventUptime.value ?? timestamp }
 static let lockStates = Locked<[Bool]>([])
 static let physicalHistory = Locked(InsertHardwareHistory())
 static let retireDuringBatch = Locked<ObjectIdentifier?>(nil)
 static let gateDuringBatch = Locked(false)
 static let asynchronousOutput = Locked(false)
 static let workerBatches = Locked(0)
 static let help = Locked(false)
 static let calls = Locked(0)
 static let commands = Locked<[String]>([])
 static let releaseAfterPublication = Locked(false)
 static let callbacks = Locked<[String]>([])
 static let orderedAcknowledgements = Locked(0)
 static let orderedTrace = Locked<[String]>([])
 static let findTimes = Locked<[UInt64]>([])
 static let gestureTimes = Locked<[UInt64]>([])
 static let lastDownWasApplicationRemap = Locked(false)
 static let promptSpaceKey = Locked<Int64?>(nil)
 static func record(_ e: CGEvent, _ pid: Int32) {
  deliveries.lock.lock()
  defer { deliveries.lock.unlock() }
  deliveries.unsafeValue.append(Delivery(code:e.getIntegerValueField(.keyboardEventKeycode), type:e.type, pid:pid))
 }
}
nonisolated enum HandOver {
 static var voiceOverReading: Bool { Audit.voiceOverReading.value }
 struct Shortcut {
  let keyCode: UInt16
  let flags: CGEventFlags
 }
 struct PersonToggle: Sendable {
  func listening(_ enabled: Bool) { Audit.callbacks.value.append(enabled ? "listening" : "stopped") }
  func pressed() { Audit.callbacks.value.append("person toggle") }
 }
 static let personToggle = PersonToggle()
 static func toggleShortcut() -> Shortcut {
  if CommandLine.arguments.contains("--option-l-toggle") { return Shortcut(keyCode: 37, flags: .maskAlternate) }
  return Shortcut(keyCode: 96, flags: .maskCommand)
 }
}
nonisolated enum Coexist { static var on: Bool { false } }
nonisolated enum AXHandler {
 static let anyMenuOpen = Locked(false)
}
// Probe callbacks are invoked synchronously on main; execute main-actor sinks there.
nonisolated func onMain(after delay: TimeInterval = 0, _ body: @escaping @MainActor () -> Void) { MainActor.assumeIsolated(body) }
@MainActor final class TurnOverMenu {
 static let shared = TurnOverMenu()
 nonisolated static let anyOpen = Locked(false)
 var isOpen: Bool { false }
 var quit: (() -> Void)? = { Audit.commands.value.append("quit") }
 func openSettings() { Audit.commands.value.append("settings") }
}
nonisolated enum InputManager {
 static var isAsleep: Bool { Audit.asleep.value }
 static func isAsleep(bundle: String) -> Bool { Audit.asleep.value }
 static func isAsleep(_ pid: pid_t) -> Bool { Audit.asleep.value }
 static var isCapturing: Bool { false }
 static var isInputHelpActive: Bool { Audit.help.value }
 static var passNextKey: Bool { get { pass.value } set { pass.value = newValue } }
 static let pass = Locked(false)
 static let direct = Locked<Int32?>(nil)
 static var directPid: Int32? { direct.value }
 static var turnOverKeyLocked: Bool { false }
 @MainActor static func handleInputHelp(_ g: KeyboardGesture, script: Script?) {}
}
// Record application side effects without invoking the live reader or Core UI.
@MainActor enum BrowseModeDocument {
 static func keyBypassedInputManager() { Audit.callbacks.value.append("browse bypass") }
}
nonisolated final class FindPrompt: Sendable {
 static let shared = FindPrompt()
 func close(because why: String, arrowAt time: UInt64) {
  Audit.callbacks.value.append("find close: " + why)
  Audit.findTimes.value.append(time)
 }
}
nonisolated enum ArrowQuickNav {
 static let applies = Locked(false)
 static let voiceOverMayBeOn = Locked(true)
 @MainActor static func single(_ name: String) { Audit.callbacks.value.append("arrow: " + name) }
 @MainActor static func chord(_ first: String, _ second: String) { Audit.callbacks.value.append("arrow chord: " + first + "+" + second) }
 @MainActor static func turnOnFromChord() { Audit.callbacks.value.append("quick nav on") }
}
nonisolated enum SwitcherCloseWatcher {
 static let isWatching = Locked(false)
 @MainActor static func commandReleased() { Audit.callbacks.value.append("switcher command released") }
}
nonisolated enum ScriptHandler {
 static let hasDeferredInput = Locked(false)
 static func frontChanged(to pid: pid_t) { TurnOverCore.ScriptHandler.frontChanged(to: pid) }
 static func bypassChanged(_ bypass: Bool) { TurnOverCore.ScriptHandler.bypassChanged(bypass) }
 static func captureArrival() -> TurnOverCore.ScriptHandler.Arrival { TurnOverCore.ScriptHandler.captureArrival() }
 static func orderedKeySeen() { Audit.orderedTrace.value.append("ack"); Audit.orderedAcknowledgements.value += 1 }
 enum KeyDecision { case taken, passed, deferred, passedAs(Int64) }
 static func askMain(_ g: KeyboardGesture, arrival: TurnOverCore.ScriptHandler.Arrival = captureArrival(), prepareAfterSwitcher: (@MainActor @Sendable (KeyboardGesture) -> KeyboardGesture)? = nil) -> KeyDecision {
  if prepareAfterSwitcher != nil { Audit.callbacks.value.append("switcher preparation supplied") }
  Audit.calls.value += 1
  Audit.gestureTimes.value.append(g.timestamp)
  Audit.lastDownWasApplicationRemap.value = g.isApplicationRemap
  if Audit.promptSpaceKey.value == g.keyCode { return .passedAs(49) }
  if g.keyCode == 6 && g.modifiers == [.turnover,.shift] { Audit.asleep.value = false; return .taken }
  if InputManager.passNextKey { InputManager.passNextKey = false; return .passed }
  return Audit.help.value || g.modifiers.contains(.turnover) ? .taken : .passed
 }
 static func mainHasScript(for g: KeyboardGesture, arrival: TurnOverCore.ScriptHandler.Arrival) -> Bool? { false }
 @MainActor static func findScript(named: String) -> Script? { nil }
 @MainActor static func findScript(for gesture: KeyboardGesture) -> Script? { nil }
 @MainActor static func queueScript(_ s: Script, gesture: KeyboardGesture) {}
}
nonisolated enum Keypad {
 static let codes = TurnOverCore.Keypad.codes
 static let zero = TurnOverCore.Keypad.zero
 static func toggleWindows(announce: (String) -> Void = { _ in }) {
  MainActor.assumeIsolated { config.keyboard.keypadCommands.toggle(); KeySettings.refresh() }
 }
 @MainActor static func run(_ g: KeyboardGesture, windows: Bool, action: String? = nil) { Audit.callbacks.value.append("keypad command"); Audit.commands.value.append(action ?? "") }
}
@MainActor final class MenuAnywhere {
 static let shared = MenuAnywhere()
 nonisolated static let listReturnRegistered = Locked(false)
 nonisolated static var hasListReturn: Bool { listReturnRegistered.value }
 func open() { Audit.commands.value.append("menu") }
 func openSettings(_ section: String? = nil) { Audit.commands.value.append(section ?? "settings") }
 func openProfiles() { Audit.commands.value.append("profiles") }
 func openShortcuts() { Audit.commands.value.append("shortcuts") }
 func recognize() {}
 func recognizeInterface() {}
}
extension KeyboardHandler {
 nonisolated func clearLeftoverModifiers(before: String) { Audit.orderedTrace.value.append("clear"); Audit.callbacks.value.append("clear: " + before) }
 nonisolated static func post(_ g: KeyboardGesture) {}
 nonisolated static func postTyped(_ g: KeyboardGesture) {}
 nonisolated static func postChord(_ codes: [Int64]) {}
 nonisolated static func postText(_ text: String) {}
}
''')
    p.joinpath('main.swift').write_text('''import Foundation
import AXFixtures
import CoreGraphics
import TurnOverCore
var failed = 0
var checked = 0
@MainActor func check(_ condition: Bool, _ name: String) { checked += 1; if !condition { failed += 1; print("FAIL " + name) } }
nonisolated func event(_ type: CGEventType, _ code: Int64, repeatKey: Bool = false, flags: CGEventFlags = []) -> CGEvent {
 if code==82 || code==114 {
  if type == .keyUp { Audit.hardwareDown.value.remove(code) }
  else if type == .keyDown && !repeatKey { Audit.hardwareDown.value.insert(code) }
 }
 let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: type == .keyDown)!
 e.type=type; e.flags=flags; e.setIntegerValueField(.keyboardEventAutorepeat,value:repeatKey ? 1 : 0); return e
}
@MainActor func settings(numbers: Bool = false) {
 SwitcherCloseWatcher.isWatching.value=false; ScriptHandler.hasDeferredInput.value=false
 Audit.orderedTrace.value=[]
 Audit.callbacks.value=[]; Audit.orderedAcknowledgements.value=0; Audit.findTimes.value=[]; Audit.gestureTimes.value=[]; ArrowQuickNav.applies.value=false
 Audit.promptSpaceKey.value = nil; Audit.eventUptime.value = nil; CapsLockRecovery.current.value = nil; InsertAvailability.current.value = InsertAvailability(); Audit.lockStates.value = []; Audit.keyTime.value = nil
 InsertModifier.auditReset(); Audit.hardwareDown.value = [82,114]; Audit.physicalHistory.value = InsertHardwareHistory(); Audit.retireDuringBatch.value = nil; Audit.gateDuringBatch.value = false
 KeypadApplicationDelivery.state.value = KeypadApplicationDelivery.State()
 config.general.keyboardStyle="jaws"; config.general.turnOverKey="insert"
 config.keyboard.layout="desktop"; config.keyboard.keypadCommands = !numbers; KeySettings.refresh()
 Audit.asleep.value=false; Audit.help.value=false; Audit.deliveries.value=[]; Audit.posts.value=[]
 InputManager.direct.value=nil; InputManager.passNextKey=false; KeyboardHandler.bypass=false; KeyboardHandler.redirectPid=nil
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"audit",pid:123)
 MenuAnywhere.listReturnRegistered.value = false
}
settings()
let coexistKeys=WindowsKeyLayer(); coexistKeys.auditPrepare()
// 10 Dec 2026, the CoExist audit review: the toggle shortcut is cached per process.
if CommandLine.arguments.contains("--option-l-toggle") {
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.finder",pid:123)
 _ = coexistKeys.handle(.flagsChanged,event(.flagsChanged,58,flags:.maskAlternate))
 let down=event(.keyDown,37,flags:.maskAlternate)
 check(coexistKeys.handle(.keyDown,down)?.takeUnretainedValue() === down && down.flags == .maskAlternate,
       "CoExist configured Option L passes untouched")
 _ = coexistKeys.handle(.flagsChanged,event(.flagsChanged,58))
 let up=event(.keyUp,37)
 check(coexistKeys.handle(.keyUp,up)?.takeUnretainedValue() === up,
       "CoExist configured Option L release survives lifting Option first")
 check(Audit.posts.value.isEmpty,"CoExist configured Option L posts neither Lock nor the Dock")
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.Safari",pid:123)
 let address = event(.keyDown,37,flags:.maskControl)
 check(coexistKeys.handle(.keyDown,address)?.takeUnretainedValue() === address && address.flags == .maskCommand,
       "CoExist Control L is translated into the browser's address-bar command")
 let release = event(.keyUp,37,flags:.maskAlternate)
 check(coexistKeys.handle(.keyUp,release)?.takeUnretainedValue() === release && release.flags == .maskCommand,
       "CoExist adding Option before release cannot change the translated L release")
 print("Option L adapter assertions: \\(checked); failures: \\(failed)")
 exit(failed == 0 ? 0 : 1)
}
WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.finder",pid:123)
_ = coexistKeys.handle(.flagsChanged,event(.flagsChanged,55,flags:.maskCommand))
let toggleDown=event(.keyDown,96,flags:.maskCommand)
check(coexistKeys.handle(.keyDown,toggleDown)?.takeUnretainedValue() === toggleDown && toggleDown.flags == .maskCommand,
      "CoExist default Command F5 passes untouched")
_ = coexistKeys.handle(.flagsChanged,event(.flagsChanged,55))
let toggleUp=event(.keyUp,96)
check(coexistKeys.handle(.keyUp,toggleUp)?.takeUnretainedValue() === toggleUp,
      "CoExist default Command F5 release survives lifting Command first")
check(Audit.posts.value.isEmpty,"CoExist default Command F5 does not post the menu-bar shortcut")
let optionL = event(.keyDown,37,flags:.maskAlternate)
check(coexistKeys.handle(.keyDown,optionL)?.takeUnretainedValue() === optionL &&
      optionL.flags == .maskAlternate && Audit.posts.value.isEmpty &&
      coexistKeys.handle(.keyUp,event(.keyUp,37,flags:.maskAlternate)) != nil,
      "CoExist leaves Option L available on every layout")
Audit.posts.value = []
// 11 Dec 2026: the Finder file-view aliases must leave Return and deletion alone in editable fields.
func finderFocus(role: String) {
 let nodes: [AXFixture.Node] = [
  .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedUIElement":.element(2)]),
  .init(id:2,attrs:["AXRole":.string(role),"AXWindow":.element(3),"AXParent":.element(3),"AXReplayReadOnlyAttributes":.strings(["AXValue"])]),
  .init(id:3,attrs:["AXRole":.string("AXWindow"),"AXSubrole":.string("AXStandardWindow")])]
 AXReplay.load(AXFixture(app:"Finder",bundle:"com.apple.finder",recorded:"",root:3,application:1,focus:2,nodes:nodes))
}
WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.finder",pid:AXReplay.floor + 1,visit:1)
finderFocus(role: "AXList")
coexistKeys.auditWatchFocus()
MenuAnywhere.listReturnRegistered.value = true
let listDown = event(.keyDown,36)
check(coexistKeys.handle(.keyDown,listDown)?.takeUnretainedValue() === listDown,
      "CoExist Return goes to the list's registered hotkey before Finder translation")
check(coexistKeys.handle(.keyDown,event(.keyDown,126)) != nil &&
      coexistKeys.handle(.keyUp,event(.keyUp,126)) != nil,"CoExist list Up Arrow still goes to its native hotkey")
MenuAnywhere.listReturnRegistered.value = false
check(coexistKeys.handle(.keyDown,event(.keyDown,36,repeatKey:true)) == nil,
      "CoExist held Return cannot repeat into Finder after the list closes")
check(coexistKeys.handle(.keyUp,event(.keyUp,36)) != nil && Audit.posts.value.isEmpty,
      "CoExist native Return release posts no Escape or Finder command")
check(coexistKeys.handle(.keyDown,event(.keyDown,36)) == nil && Audit.posts.value == [125],
      "CoExist fresh Return outside the list opens Finder's selection")
_ = coexistKeys.handle(.keyUp,event(.keyUp,36))
for (code, flags, nativeCode, nativeFlags) in [(Int64(120), CGEventFlags(), Int64(36), CGEventFlags()), (36, .maskShift, 36, []),
                                               (51, [], 126, [.maskCommand, .maskSecondaryFn, .maskNumericPad]), (117, [], 51, .maskCommand)] {
 Audit.targets.value = []
 let down = coexistKeys.handle(.keyDown,event(.keyDown,code,flags:flags))
 let held = coexistKeys.handle(.keyDown,event(.keyDown,code,repeatKey:true))
 let up = coexistKeys.handle(.keyUp,event(.keyUp,code))
 check(down == nil && held == nil && up == nil, "CoExist Finder file shortcut owns the press, repeat and release, key \\(code)")
 check(Audit.targets.value == [.init(code:nativeCode,flags:nativeFlags)],
       "CoExist Finder file shortcut sends its native target once, key \\(code), received \\(Audit.targets.value)")
}
finderFocus(role: "AXTextField")
coexistKeys.auditBrowseFocusChanged()
Audit.targets.value = []
for code in [Int64(36), 51, 117] {
 check(coexistKeys.handle(.keyDown,event(.keyDown,code)) != nil && coexistKeys.handle(.keyUp,event(.keyUp,code)) != nil,
       "CoExist Finder leaves Return and deletion alone in a search field")
}
finderFocus(role: "AXList")
coexistKeys.auditBrowseFocusChanged()
for (code, flags, target) in [(Int64(48), CGEventFlags.maskAlternate, Audit.Target(code:122,flags:[.maskControl,.maskAlternate],times:2)),
                              (15, .maskAlternate, Audit.Target(code:49,flags:.maskCommand)),
                              (47, .maskAlternate, Audit.Target(code:49,flags:[.maskControl,.maskCommand])),
                              (11, .maskAlternate, Audit.Target(code:46,flags:[.maskControl,.maskAlternate],times:2)),
                              (17, .maskAlternate, Audit.Target(code:2,flags:[.maskControl,.maskAlternate])),
                              (110, [], Audit.Target(code:46,flags:[.maskControl,.maskAlternate,.maskShift]))] {
 Audit.targets.value = []
 check(coexistKeys.handle(.keyDown,event(.keyDown,code,flags:flags)) == nil
       && coexistKeys.handle(.keyDown,event(.keyDown,code,repeatKey:true)) == nil
       && coexistKeys.handle(.keyUp,event(.keyUp,code)) == nil
       && Audit.targets.value == [target], "CoExist Windows system shortcut posts its VoiceOver action once")
 _ = coexistKeys.handle(.keyDown,event(.keyDown,53))
 _ = coexistKeys.handle(.keyUp,event(.keyUp,53))
}
AXReplay.unload()
WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.Safari",pid:123,visit:2)
let bookmark = event(.keyDown,2,flags:.maskCommand)
check(coexistKeys.handle(.keyDown,bookmark)?.takeUnretainedValue() === bookmark && bookmark.flags == .maskCommand,
      "CoExist leaves native Mac Command+D available for bookmarks")
_ = coexistKeys.handle(.keyUp,event(.keyUp,2))
for (passNext, expected) in [(false, CGEventFlags.maskCommand), (true, .maskControl)] {
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.Safari",pid:123,visit:2)
 if passNext { coexistKeys.auditPassNext() }
 let press = event(.keyDown,37,flags:.maskControl)
 check(coexistKeys.handle(.keyDown,press)?.takeUnretainedValue() === press && press.flags == expected,
       "CoExist routes the raw or translated address shortcut on its first down")
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"com.apple.Terminal",pid:123,visit:3)
 for type in [CGEventType.keyDown, .keyUp] {
  let tail = event(type,37,repeatKey:type == .keyDown,flags:.maskControl)
  check(coexistKeys.handle(type,tail)?.takeUnretainedValue() === tail && tail.flags == expected,
        "CoExist keeps the first routing choice across an app switch")
 }
}
@MainActor func browserAliasScope() {
 settings()
 config.general.turnOverKey = "caps"
 KeySettings.refresh()
 let keys = WindowsKeyLayer(); keys.auditPrepare()
 let primary = KeyboardHandler(); primary.auditPrepare()
 let controlDown = event(.keyDown, 125, flags: .maskControl)
 check(primary.tapEvent(.keyDown, controlDown)?.takeUnretainedValue() === controlDown &&
       controlDown.flags.contains(.maskAlternate) && Audit.lastDownWasApplicationRemap.value,
       "Control Down reaches normal lookup as application navigation")
 _ = primary.tapEvent(.keyUp, event(.keyUp, 125))
 SwitcherCloseWatcher.isWatching.value = true
 let prepare = KeyboardHandler.switcherPreparation(settings: KeySettings.current, modifiers: .control)
 let deferred = prepare?(KeyboardGesture(identifier: "kb:control+downArrow")!)
 check(deferred?.isApplicationRemap == true && deferred?.modifiers == .option,
       "Control Down has the same application-only lookup after the switcher")
 SwitcherCloseWatcher.isWatching.value = false
 let optionPress = event(.keyDown, 1, flags: .maskAlternate)
 check(primary.tapEvent(.keyDown, optionPress)?.takeUnretainedValue() === optionPress,
       "The application owns the initial Option-letter press")
 SwitcherCloseWatcher.isWatching.value = true
 check(primary.tapEvent(.keyDown, event(.keyDown, 1, repeatKey: true, flags: .maskAlternate)) == nil,
       "A remembered press cannot repeat into the application switcher")
 let optionRelease = event(.keyUp, 1, flags: .maskAlternate)
 check(primary.tapEvent(.keyUp, optionRelease)?.takeUnretainedValue() === optionRelease,
       "The switcher preserves the matching native release")
 SwitcherCloseWatcher.isWatching.value = false
 let safari = WindowsRemap.FrontApp(bundle: "com.apple.Safari", pid: AXReplay.floor + 1, visit: 101)
 WindowsRemap.frontApp = safari
 let cases: [(Int64, CGEventFlags, Int64)] = [(96, .maskSecondaryFn, 15), (97, [], 37), (2, .maskControl, 2), (4, .maskControl, 16)]
 func focus(_ focused: Int) {
  let readOnly: AXFixture.Value = .strings(["AXValue"])
  AXReplay.load(.init(app:"Browser",bundle:safari.bundle,recorded:"",root:2,application:1,focus:focused,nodes:[
   .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedUIElement":.element(focused)]),
   .init(id:2,attrs:["AXRole":.string("AXWebArea"),"AXParent":.element(5),"AXReplayReadOnlyAttributes":readOnly]),
   .init(id:3,attrs:["AXRole":.string("AXTextArea"),"AXParent":.element(2)]),
   .init(id:4,attrs:["AXRole":.string("AXTextField"),"AXSubrole":.string("AXSecureTextField"),"AXParent":.element(2)]),
   .init(id:5,attrs:["AXRole":.string("AXWindow")]),
   .init(id:6,attrs:["AXRole":.string("AXButton"),"AXParent":.element(5),"AXReplayReadOnlyAttributes":readOnly])]))
 }
 func checkAliases(_ translated: Bool, _ context: String) {
  for (code, flags, target) in cases {
   for (type, repeated) in [(CGEventType.keyDown, false), (.keyDown, true), (.keyUp, false)] {
    let input = event(type, code, repeatKey: repeated, flags: flags)
    check(keys.handle(type, input)?.takeUnretainedValue() === input &&
          input.getIntegerValueField(.keyboardEventKeycode) == (translated ? target : code) &&
          input.flags == (translated ? .maskCommand : flags),
          "CoExist browser key \\(code) preserves its delivery in " + context)
   }
  }
 }
 func toggleMode() {
  keys.auditCapsDown(true)
  _ = keys.handle(.keyDown, event(.keyDown, 49))
  keys.auditCapsDown(false)
  _ = keys.handle(.keyUp, event(.keyUp, 49))
 }
 focus(2)
 keys.auditWatchFocus()
 checkAliases(true, "a confirmed browser document")
 for (code, flags, _) in cases + [(37, .maskControl, 37)] {
  for type in [CGEventType.keyDown, .keyUp] {
   let input = event(type, code, flags: flags)
   check(primary.tapEvent(type, input)?.takeUnretainedValue() === input && input.flags == flags &&
         input.getIntegerValueField(.keyboardEventKeycode) == code,
         "TurnOver-led Windows style keeps the native browser key \\(code)")
  }
 }
 toggleMode()
 checkAliases(false, "document focus mode")
 toggleMode()
 checkAliases(true, "restored browse mode")
 Audit.secureInput.value = true
 checkAliases(false, "secure input")
 Audit.secureInput.value = false
 focus(3)
 keys.auditNotifyFocus()
 checkAliases(false, "pending focus classification")
 keys.auditReadFocus()
 checkAliases(false, "a browser text editor")
 focus(4)
 keys.auditBrowseFocusChanged()
 checkAliases(false, "a browser password field")
 focus(6)
 keys.auditBrowseFocusChanged()
 checkAliases(true, "known noneditable browser chrome")
 WindowsRemap.frontApp = .init(bundle:safari.bundle,pid:safari.pid,visit:safari.visit + 1)
 checkAliases(false, "an unknown foreground visit")
 AXReplay.unload()
 keys.stop()
 primary.auditTearDown()
}
browserAliasScope()
settings()
for (style, toggleCode, modifierCode) in [("windows", Int64(49), Int64(0)), ("windows", 49, 114), ("jaws", 6, 0), ("jaws", 6, 114), ("narrator", 49, 0), ("narrator", 49, 114)] {
 settings()
 config.general.turnOverKey = modifierCode == 0 ? "caps" : "insert"
 config.general.keyboardStyle = style
 KeySettings.refresh()
 let keys = WindowsKeyLayer()
 keys.auditPrepare()
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"test.browser",pid:AXReplay.floor + 1,visit:1)
 func focus(_ id: Int) {
  let readOnly: AXFixture.Value = .strings(["AXValue"])
  let nodes: [AXFixture.Node] = [
   .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedUIElement":.element(id)]),
   .init(id:2,attrs:["AXRole":.string("AXWebArea"),"AXReplayReadOnlyAttributes":readOnly,"AXEditableAncestor":.null]),
   .init(id:3,attrs:["AXRole":.string("AXTextArea"),"AXParent":.element(2)]),
   .init(id:4,attrs:["AXRole":.string("AXWebArea"),"AXParent":.element(2),"AXReplayReadOnlyAttributes":readOnly]),
   .init(id:5,attrs:["AXRole":.string("AXDocument"),"AXParent":.element(6),"AXReplayReadOnlyAttributes":readOnly]),
   .init(id:6,attrs:["AXRole":.string("AXWindow")]),
   .init(id:7,attrs:["AXRole":.string("AXButton"),"AXParent":.element(6),"AXReplayReadOnlyAttributes":readOnly]),
   .init(id:8,attrs:["AXRole":.string("AXTextField"),"AXSubrole":.string("AXSecureTextField"),"AXParent":.element(2)]),
   .init(id:9,attrs:["AXRole":.string("AXUnknown"),"AXParent":.element(6),"AXReplayReadOnlyAttributes":readOnly]),
   .init(id:10,attrs:["AXRole":.string("AXGroup"),"AXSubrole":.string("AXSecureTextField"),"AXParent":.element(2)]),
   .init(id:11,attrs:["AXRole":.string("AXGroup"),"AXContainsProtectedContent":.bool(true),"AXParent":.element(2)])]
  AXReplay.load(AXFixture(app:"Browser",bundle:"test.browser",recorded:"",root:2,application:1,focus:id,nodes:nodes))
 }
 func heading(_ taken: Bool, _ message: String = "CoExist browse snapshot routes the heading press and release") {
  AXReplay.reads = []
  let before = Audit.targets.value.count
  let down = event(.keyDown, 4)
  let up = event(.keyUp, 4)
  let routedDown = keys.handle(.keyDown, down)?.takeUnretainedValue()
  let routedUp = keys.handle(.keyUp, up)?.takeUnretainedValue()
  let routed = taken ? routedDown == nil && routedUp == nil : routedDown === down && routedUp === up
  let targets = Audit.targets.value.dropFirst(before)
  let translated = targets.count == 1 && targets.first?.code == 4 && targets.first?.flags == [.maskControl, .maskAlternate, .maskCommand]
  check(routed && (taken ? translated : targets.isEmpty), message)
  check(AXReplay.reads?.isEmpty == true,"CoExist heading makes no AX reads on the tap")
 }
 func quickNav(_ taken: Bool, scriptingEnabled: Bool? = true) {
  Audit.appleScriptEnabled.value = scriptingEnabled
  Audit.browseClock.value = Audit.browseClock.value.advanced(by: .seconds(2))
  Audit.appleScriptReads.value = 0
  let items: [(Int64, String)] = [(18, "heading level 1"), (19, "heading level 2"), (20, "heading level 3"),
                                (21, "heading level 4"), (23, "heading level 5"), (22, "heading level 6"),
                                (14, "text field"), (11, "button"), (7, "checkbox"), (15, "radio group"),
                                (2, "landmark"), (8, "combo box")]
  for (code, item) in items {
   for shift in [false, true] {
    AXReplay.reads = []
    Audit.targets.value = []; Audit.browseCommands.value = []; Audit.unavailable.value = 0
    let flags: CGEventFlags = shift ? .maskShift : []
    let down = event(.keyDown, code, flags: flags)
    let up = event(.keyUp, code, flags: flags)
    let routedDown = keys.handle(.keyDown, down)?.takeUnretainedValue()
    let repeatKey = event(.keyDown, code, repeatKey: true, flags: flags)
    let routedRepeat = code == 2 ? nil : keys.handle(.keyDown, repeatKey)?.takeUnretainedValue()
    let routedUp = keys.handle(.keyUp, up)?.takeUnretainedValue()
    let direction = shift ? "previous" : "next"
    let label = "CoExist \\(style) \\(direction) \\(item)"
    if !taken {
     check(routedDown === down && routedUp === up && down.flags == flags, label + " remains editor input")
    } else {
     check(routedDown == nil && routedUp == nil, label + " consumes both events")
    }
    if code != 2 {
     check(taken ? routedRepeat == nil : routedRepeat === repeatKey, label + " preserves repeat ownership")
    }
    let navigationFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
    let chordCode = code == 2 ? 45 : item.hasPrefix("heading") ? 4 : 38
    let postsChord = taken && (code == 2 || scriptingEnabled != true)
    let targets: [Audit.Target] = postsChord ? [.init(code: Int64(chordCode), flags: navigationFlags.union(flags))] : []
    let commands = taken && scriptingEnabled == true && code != 2 && code != 8 ? ["find \\(direction) \\(item)"] : []
    check(Audit.targets.value == targets && Audit.browseCommands.value == commands &&
          Audit.unavailable.value == (taken && scriptingEnabled == true && code == 8 ? 1 : 0),
          label + " sends only the intended VoiceOver command")
    check(AXReplay.reads?.isEmpty == true, label + " makes no AX reads on the tap")
   }
  }
  check(Audit.appleScriptReads.value == (taken ? 1 : 0), "CoExist reuses one preference read within each cache interval")
 }
 func toggle() {
  AXReplay.reads = []
  if modifierCode == 0 { keys.auditCapsDown(true) }
  else { _ = keys.handle(.keyDown,event(.keyDown,modifierCode)) }
  _ = keys.handle(.keyDown,event(.keyDown,toggleCode))
  _ = keys.handle(.keyDown,event(.keyDown,toggleCode,repeatKey:true))
  _ = keys.handle(.keyUp,event(.keyUp,toggleCode))
  if modifierCode == 0 { keys.auditCapsDown(false) }
  else { _ = keys.handle(.keyUp,event(.keyUp,modifierCode)) }
  check(AXReplay.reads?.isEmpty == true,"CoExist manual toggle makes no AX reads on the tap")
 }
 Audit.messages.value = []
 focus(2); keys.auditWatchFocus(); heading(true); quickNav(true)
 quickNav(true, scriptingEnabled: false)
 quickNav(true, scriptingEnabled: nil)
 let browseB = event(.keyDown, 11)
 check(keys.handle(.keyDown, browseB) == nil, "CoExist B starts as a browse command")
 focus(3); keys.auditBrowseFocusChanged()
 check(keys.handle(.keyDown, event(.keyDown, 11, repeatKey: true)) == nil &&
       keys.handle(.keyUp, event(.keyUp, 11)) == nil, "CoExist held browse B cannot type into the newly focused editor")
 let editorB = event(.keyDown, 11)
 check(keys.handle(.keyDown, editorB)?.takeUnretainedValue() === editorB, "CoExist editor B starts as typing")
 let editorH = event(.keyDown, 4)
 check(keys.handle(.keyDown, editorH)?.takeUnretainedValue() === editorH, "CoExist editor H starts as typing")
 focus(2); keys.auditBrowseFocusChanged()
 let heldH = event(.keyDown, 4, repeatKey: true)
 check(keys.handle(.keyDown, heldH)?.takeUnretainedValue() === heldH &&
       keys.handle(.keyUp, event(.keyUp, 4)) != nil, "CoExist browse letters preserve an editor's held H and release")
 let editorRepeat = event(.keyDown, 11, repeatKey: true)
 check(keys.handle(.keyDown, editorRepeat)?.takeUnretainedValue() === editorRepeat &&
       keys.handle(.keyUp, event(.keyUp, 11)) != nil, "CoExist focus change cannot seize an editor's repeat and release")
 focus(4); keys.auditBrowseFocusChanged(); heading(true)
 focus(6); keys.auditNotifyFocus()
 heading(false); toggle()
 keys.auditReadFocus(); heading(false)
 focus(5); keys.auditBrowseFocusChanged(); heading(true)
 focus(99); keys.auditBrowseFocusChanged(); heading(false)
 keys.auditReadFocus(); heading(false)
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"test.browser",pid:AXReplay.floor + 1,visit:2)
 heading(false); keys.auditWatchFocus(); heading(false)
 focus(5); keys.auditBrowseFocusChanged(); heading(true)
 toggle(); heading(false)
 focus(4); keys.auditBrowseFocusChanged(); heading(false)
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"test.browser",pid:AXReplay.floor + 1,visit:3)
 keys.auditWatchFocus(); heading(false)
 focus(3); keys.auditBrowseFocusChanged(); heading(false); quickNav(false)
 focus(2); keys.auditNotifyFocus()
 let beforePendingToggle = Audit.messages.value
 toggle(); heading(false)
 check(Audit.messages.value == beforePendingToggle, "CoExist never announces browse mode while the focus read is pending")
 keys.auditReadFocus(); heading(true)
 focus(3); keys.auditBrowseFocusChanged(); heading(false)
 toggle(); heading(true)
 keys.auditBrowseFocusChanged(); heading(true)
 focus(2); keys.auditBrowseFocusChanged(); heading(true)
 focus(7); keys.auditBrowseFocusChanged(); heading(false)
 check(Audit.messages.value == ["browse mode", "focus mode", "browse mode", "focus mode", "browse mode", "focus mode", "browse mode", "focus mode"],
       "CoExist automatic and manual mode changes are announced exactly once in order")
 if style == "windows" && modifierCode == 0 {
  // Hold a completed document reply while a notification invalidates it.
  focus(2); keys.auditNotifyFocus(); keys.auditStartFocusRead(); keys.auditWaitForFocusRead()
  focus(3); keys.auditNotifyFocus()
  let beforeStale = Audit.messages.value
  Audit.deliverFocusReply()
  heading(false)
  check(Audit.messages.value == beforeStale, "CoExist drops a completed reply invalidated by a newer focus notification")
  keys.auditReadFocus(); heading(false)

  // 11 Dec 2026: the foreground visit can advance before watch() adopts it, even for the same PID.
  focus(2); keys.auditNotifyFocus(); keys.auditStartFocusRead(); keys.auditWaitForFocusRead()
  WindowsRemap.frontApp = .init(bundle: "test.browser", pid: AXReplay.floor + 1, visit: 4)
  Audit.deliverFocusReply()
  heading(false)
  check(Audit.messages.value == beforeStale, "CoExist drops a completed reply from a previous visit to the same PID")
  focus(3); keys.auditWatchFocus(); heading(false)

  let gate = Audit.FocusQueryGate()
  Audit.focusQueryGate.value = gate
  focus(2); keys.auditNotifyFocus(); keys.auditStartFocusRead()
  check(gate.entered.wait(timeout: .now() + .seconds(1)) == .success, "CoExist starts the focus read on its worker")
  heading(false); toggle()
  check(Audit.messages.value == beforeStale, "CoExist passes input through and stays silent during a worker read")
  Audit.focusQueryGate.value = nil
  gate.proceed.signal()
  keys.auditFinishFocusRead(); heading(true)

  focus(3); keys.auditBrowseFocusChanged(); heading(false)
  Audit.focusQueryWasOnMain.value = []
  // 11 Dec 2026: a busy Safari page took 30–38 ms for each individual AX reply.
  Audit.focusQueryDelay.value = 0.035
  focus(4); keys.auditBrowseFocusChanged()
  Audit.focusQueryDelay.value = 0
  let slowQueries = Audit.focusQueryWasOnMain.value
  check(slowQueries.count >= 4 && !slowQueries.contains(true), "CoExist completes a multi-query AX walk over 35 ms off main")
  heading(true)

  let retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 5, 5, 5]
  Audit.focusDelays.value = []
  focus(99); keys.auditBrowseFocusChanged(); heading(false)
  for _ in retryDelays { keys.auditReadFocus(); heading(false) }
  check(Audit.focusDelays.value == [0] + retryDelays && keys.auditScheduledFocusRead() == nil,
        "CoExist stops unreadable focus retries after eight timers with a five-second maximum interval")

  Audit.focusDelays.value = []
  keys.auditBrowseFocusChanged(); heading(false)
  for _ in retryDelays.dropLast(3) { keys.auditReadFocus(); heading(false) }
  focus(2); keys.auditStartFocusRead(); keys.auditWaitForFocusRead()
  heading(false)
  Audit.deliverFocusReply(); heading(true)
  check(Audit.focusDelays.value == [0] + Array(retryDelays.prefix(6)) && keys.auditScheduledFocusRead() == nil,
        "CoExist restarts the timers on a notification and stops them when focus and both notifications are available")

  Audit.focusObservesBoth.value = false
  Audit.focusDelays.value = []
  WindowsRemap.frontApp = .init(bundle: "com.apple.Safari", pid: AXReplay.floor + 1, visit: 5)
  keys.auditWatchFocus(); heading(true)
  let pollGate = Audit.FocusQueryGate()
  Audit.focusQueryGate.value = pollGate
  keys.auditStartFocusRead()
  check(pollGate.entered.wait(timeout: .now() + .seconds(1)) == .success, "CoExist starts Safari's timed focus retry")
  heading(true)
  Audit.focusQueryGate.value = nil
  pollGate.proceed.signal()
  keys.auditFinishFocusRead(); heading(true)

  focus(3); keys.auditStartFocusRead(); keys.auditWaitForFocusRead(); heading(true)
  Audit.deliverFocusReply(); heading(false)
  focus(2); keys.auditReadFocus(); heading(true)
  focus(99); keys.auditReadFocus(); heading(false)
  focus(2); keys.auditReadFocus(); heading(true)
  for _ in retryDelays.dropFirst(5) { keys.auditReadFocus(); heading(true) }
  check(Audit.focusDelays.value == retryDelays && keys.auditScheduledFocusRead() == nil,
        "CoExist stops Safari polling after eight timers even with a missing notification")

  Audit.focusDelays.value = []
  keys.auditNotifyFocus(); heading(false)
  keys.auditReadFocus(); heading(true)
  let replacedPoll = keys.auditScheduledFocusRead()
  focus(3); keys.auditNotifyFocus(); heading(false)
  check(replacedPoll?.isCancelled == true, "CoExist cancels a waiting Safari timer when focus changes")
  keys.auditReadFocus(); heading(false)
  check(Audit.focusDelays.value == [0, 0.25, 0, 0.25], "CoExist starts a fresh Safari retry schedule for each notification")
  Audit.focusObservesBoth.value = true
 }
 if style != "narrator" {
  config.keyboard.keypadCommands = false; KeySettings.refresh()
  focus(2); keys.auditBrowseFocusChanged()
  let vo: CGEventFlags = [.maskControl, .maskAlternate]
  func press(_ code: Int64, _ flags: CGEventFlags = []) {
   _ = keys.handle(.keyDown, event(.keyDown, code, flags: flags))
   _ = keys.handle(.keyUp, event(.keyUp, code, flags: flags))
  }
  func readerPress(_ code: Int64, _ flags: CGEventFlags = []) {
   if modifierCode == 0 { keys.auditCapsDown(true) } else { _ = keys.handle(.keyDown,event(.keyDown,modifierCode)) }
   press(code, flags)
   if modifierCode == 0 { keys.auditCapsDown(false) } else { _ = keys.handle(.keyUp,event(.keyUp,modifierCode)) }
  }
  func readerSpace(_ flags: CGEventFlags) { readerPress(49, flags) }
  func nativePress(_ code: Int64, flags: CGEventFlags = []) {
   for (type, repeated) in [(CGEventType.keyDown, false), (.keyDown, true), (.keyUp, false)] {
    let physical = event(type, code, repeatKey: repeated, flags: flags)
    let routed = keys.handle(type, physical)?.takeUnretainedValue()
    check(routed === physical && routed?.flags == flags && routed?.getIntegerValueField(.keyboardEventKeycode) == code,
          "CoExist delivers the original physical key, modifiers, repeat and release")
   }
  }
  for id in [3, 8, 9, 10, 11, 99] {
   focus(id); keys.auditBrowseFocusChanged()
   Audit.commands.value = []; Audit.targets.value = []; Audit.browseCommands.value = []
   // 11 Dec 2026: US Option+E then E, Option+N then N, Option+S, and German Option+L.
   // macOS composes these sequences; both events of every keystroke must reach the input method.
   nativePress(14, flags: .maskAlternate); nativePress(14)
   nativePress(45, flags: .maskAlternate); nativePress(45)
   for code: Int64 in [1,37,34,0,17,15,2,11,46,47] { nativePress(code, flags: .maskAlternate) }
   nativePress(1, flags: [.maskAlternate,.maskShift])
   check(Audit.commands.value.isEmpty && Audit.targets.value.isEmpty && Audit.browseCommands.value.isEmpty,
         "Text, password and unknown focus pass accents, sharp S and German at-sign input without commands")
  }
  focus(2); keys.auditBrowseFocusChanged()
  Audit.secureInput.value = true
  Audit.targets.value = []
  nativePress(47, flags: .maskAlternate)
  check(Audit.targets.value.isEmpty, "Secure input keeps Option-period native even with a known document")
  Audit.secureInput.value = false
  readerSpace([]); nativePress(14, flags: .maskAlternate); readerSpace([])
  for (code, holdsReader, flags, target) in [(Int64(98), true, CGEventFlags(), Int64(32)),
                                             (48, false, .maskAlternate, 122), (34, false, vo, 34),
                                             (110, false, [], 46)] {
   func openMenu() {
    if holdsReader {
     if modifierCode == 0 { keys.auditCapsDown(true) } else { _ = keys.handle(.keyDown,event(.keyDown,modifierCode)) }
    }
    Audit.targets.value = []
    press(code, flags)
    if holdsReader {
     if modifierCode == 0 { keys.auditCapsDown(false) } else { _ = keys.handle(.keyUp,event(.keyUp,modifierCode)) }
    }
    check(flags == vo ? Audit.targets.value.isEmpty : Audit.targets.value.last?.code == target,
          "The rotor, application chooser, item chooser or shortcut menu receives its opening chord")
    Audit.targets.value = []; Audit.browseCommands.value = []
   }
   openMenu()
   for key: Int64 in [123,124,125,126,4,14,49] { nativePress(key) }
   if code == 48 { nativePress(48, flags: .maskAlternate) }
   nativePress(53)
   check(Audit.targets.value.isEmpty && Audit.browseCommands.value.isEmpty,
         "Menu navigation, type-ahead and Escape send no browse commands")
   heading(true)
   openMenu(); nativePress(36); heading(true)
   openMenu(); nativePress(76); heading(true, "Keypad Enter dismisses the VoiceOver menu")
   openMenu(); nativePress(49, flags: vo); heading(true, "Native VO+Space dismisses the VoiceOver menu")
   openMenu()
   let click = event(.leftMouseDown, 0)
   check(keys.handle(.leftMouseDown, click)?.takeUnretainedValue() === click, "Click dismisses the menu and passes through")
   heading(true)
   openMenu(); keys.auditBrowseFocusChanged(); heading(true)
  }
  nativePress(2, flags: vo)
  nativePress(124, flags: vo)
  heading(false, "Entering the Dock suspends document browse keys")
  nativePress(118, flags: vo.union(.maskShift))
  heading(true, "Returning the VoiceOver cursor from the Dock to keyboard focus resumes browsing")
  nativePress(2, flags: vo)
  Audit.targets.value = []
  readerPress(style == "jaws" ? 41 : 51)
  check(Audit.targets.value == [.init(code: 118, flags: vo.union(.maskShift))],
        "The layer posts VO+Shift+F4 to move the VoiceOver cursor to keyboard focus")
  heading(true, "Leaving the Dock with a layer-posted VoiceOver chord resumes browsing")
  nativePress(2, flags: vo)
  Audit.targets.value = []
  readerPress(style == "jaws" ? 4 : 5)
  check(Audit.targets.value == [.init(code: style == "jaws" ? 1 : 5, flags: vo)],
        "The reader posts a VoiceOver shortcut that does not open a menu")
  heading(true, "A layer-posted non-menu shortcut releases the suspension without a focus change")

  func advanceMenuClock(_ duration: Duration) {
   Audit.browseClock.value = Audit.browseClock.value.advanced(by: duration)
  }
  press(48, .maskAlternate)
  advanceMenuClock(.seconds(4))
  heading(true, "The VoiceOver menu suspension expires after four idle seconds")

  for (code, flags): (Int64, CGEventFlags) in [(48, .maskAlternate), (14, .maskControl)] {
   press(48, .maskAlternate)
   advanceMenuClock(.seconds(3))
   nativePress(code, flags: flags)
   advanceMenuClock(.seconds(1))
   heading(true, "Option+Tab and Control chords pass through without renewing the menu suspension")
  }
  press(48, .maskAlternate)
  advanceMenuClock(.seconds(3))
  nativePress(14)
  advanceMenuClock(.seconds(3))
  nativePress(14, flags: .maskShift)
  advanceMenuClock(.seconds(3))
  let menuDown = event(.keyDown, 4)
  check(keys.handle(.keyDown, menuDown)?.takeUnretainedValue() === menuDown,
        "Plain keys renew the VoiceOver menu suspension past the original deadline")
  advanceMenuClock(.seconds(4))
  let menuRepeat = event(.keyDown, 4, repeatKey: true)
  let menuUp = event(.keyUp, 4)
  check(keys.handle(.keyDown, menuRepeat)?.takeUnretainedValue() === menuRepeat &&
        keys.handle(.keyUp, menuUp)?.takeUnretainedValue() === menuUp,
        "A menu key keeps its native repeat and release across expiry")
  heading(true, "A held key leaves the menu idle timeout unchanged")

  press(48, .maskAlternate)
  let visit = WindowsRemap.frontApp.visit
  WindowsRemap.frontApp = .init(bundle:"test.browser",pid:AXReplay.floor + 1,visit:visit + 1)
  keys.auditWatchFocus(); heading(true)
  for shift in [false, true] {
   let flags: CGEventFlags = shift ? .maskShift : []
   for (code, key) in [(Int64(46), Int64(3)), (12, 12), (13, 14), (35, shift ? 116 : 121)] {
    Audit.targets.value = []; press(code, flags)
    let targetFlags = code == 35 ? vo.union(.maskShift) : vo.union(.maskCommand).union(flags)
    check(Audit.targets.value == [.init(code: key, flags: targetFlags)], "Document routes frame, quote, spelling and paragraph searches in both directions")
   }
   for code: Int64 in [25,26,28,32,0,45,1,31,34,43] {
    Audit.unavailable.value = 0
    let down = keys.handle(.keyDown, event(.keyDown,code,flags:flags))
    let held = keys.handle(.keyDown, event(.keyDown,code,repeatKey:true,flags:flags))
    let up = keys.handle(.keyUp, event(.keyUp,code))
    check(down == nil && held == nil && up == nil && Audit.unavailable.value == 1, "An unsupported browse target sounds once and owns its release")
   }
  }
  for (code, key, control, targetFlags): (Int64,Int64,Bool,CGEventFlags) in [
   (126,126,false,vo),(125,125,false,vo),(123,123,true,vo),(124,124,true,vo),
   (126,116,true,vo.union(.maskShift)),(125,121,true,vo.union(.maskShift)),(115,115,true,vo),(119,119,true,vo),
   (36,49,false,vo),(76,49,false,vo),(49,49,false,vo)] {
   Audit.targets.value = []; press(code, control ? .maskControl : [])
   check(Audit.targets.value == [.init(code:key,flags:targetFlags)], "Browse movement and activation follow the VoiceOver cursor")
  }
  for enabled in [true,false] {
   Audit.appleScriptEnabled.value = enabled
   Audit.browseClock.value = Audit.browseClock.value.advanced(by:.seconds(2))
   for (code,name) in [(Int64(123),"read previous character"),(124,"read next character")] {
    Audit.browseCommands.value = []; Audit.targets.value = []; Audit.unavailable.value = 0; press(code)
    check(Audit.browseCommands.value == (enabled ? [name] : []) && Audit.unavailable.value == 0 &&
          Audit.targets.value == (enabled ? [] : [.init(code:code,flags:[])]),
          "Character navigation uses the plain page arrow when VoiceOver scripting is off")
   }
  }
  for enabled in [true,false] {
   Audit.appleScriptEnabled.value = enabled
   Audit.browseClock.value = Audit.browseClock.value.advanced(by:.seconds(2))
   for (code,name) in [(Int64(116),"go up one page"),(121,"go down one page")] {
    Audit.browseCommands.value = []; Audit.targets.value = []; press(code)
    check(Audit.browseCommands.value == (enabled ? [name] : []) &&
          Audit.targets.value == (enabled ? [] : [.init(code:code,flags:[])]), "Page review falls back to the app's page key with scripting off")
   }
  }
  readerSpace(.maskShift); heading(false)
  Audit.targets.value = []; press(125)
  check(Audit.targets.value == [.init(code:125,flags:vo)], "Disabling single letters preserves document arrow navigation")
  readerSpace(.maskShift); heading(true)
  readerSpace([]); heading(false)
  let escape = keys.handle(.keyDown, event(.keyDown,53))
  let heldEscape = keys.handle(.keyDown, event(.keyDown,53,repeatKey:true))
  let escapeUp = keys.handle(.keyUp, event(.keyUp,53))
  check(escape == nil && heldEscape == nil && escapeUp == nil, "Document Escape restores browse mode and owns its release")
  heading(true)
  check(keys.handle(.keyDown,event(.keyDown,53)) != nil && keys.handle(.keyUp,event(.keyUp,53)) != nil,
        "Escape already in browse mode reaches the app")
  readerSpace([]); heading(false); readerSpace(.maskControl); heading(true)
  focus(3); keys.auditBrowseFocusChanged()
  readerSpace(.maskControl)
  for code: Int64 in [46,12,13,35,25,26,28,32,0,45,1,31,34,43,49,53] {
   let down = event(.keyDown,code)
   check(keys.handle(.keyDown,down)?.takeUnretainedValue() === down && keys.handle(.keyUp,event(.keyUp,code)) != nil,
         "Document searches and activation preserve ordinary editor input")
  }
 }
 keys.stop()
 AXReplay.reads = nil
 AXReplay.unload()
}
for style in ["windows", "jaws"] {
 settings(); config.general.keyboardStyle = style; config.general.turnOverKey = "caps"; KeySettings.refresh()
 WindowsKeyLayer.buildStyleChords()
 let layer = WindowsKeyLayer(); layer.auditPrepare(); layer.auditCapsDown(true)
 var choices: [(Int64,String)] = [(5,"settings"),(46,"settings"),(1,"Speech"),(0,"Braille"),(40,"Keyboard"),(11,"Web pages"),
                                  (2,"Documents"),(35,"profiles"),(8,"save settings"),(15,"revert settings"),(99,"reload plugins")]
 if style == "windows" { choices += [(9,"Speech"),(32,"Sounds"),(31,"Item details")] }
 func chord(_ code: Int64, _ flags: CGEventFlags) {
  _ = layer.handle(.keyDown,event(.keyDown,code,flags:flags))
  _ = layer.handle(.keyDown,event(.keyDown,code,repeatKey:true,flags:flags))
  _ = layer.handle(.keyUp,event(.keyUp,code))
 }
 for (code, name) in choices {
  Audit.commands.value = []; chord(code,.maskControl)
  check(Audit.commands.value == [name], "A reader settings shortcut opens or applies the requested setting once")
 }
 Audit.commands.value = []; chord(122,[.maskControl,.maskShift])
 check(Audit.commands.value == ["mark log"], "Reader Control Shift F1 marks or copies once")
 Audit.clipboard.value = "adapter sample"; Audit.messages.value = []; chord(8,[])
 check(Audit.messages.value == ["adapter sample"], "Reader C reads the clipboard once without pasting")
 Audit.messages.value = []; chord(111,[]); chord(111,[])
 check(Audit.messages.value.last == WindowsKeyReports.time(seconds:false,repeated:true), "A second physical F12 reports the date")
 if style == "jaws" {
  Audit.messages.value = []; chord(111,.maskControl); chord(111,.maskControl)
  check(Audit.messages.value.last == WindowsKeyReports.time(seconds:true,repeated:true), "A second physical JAWS Control F12 reports the ISO week")
 }
 check(WindowsKeyReports.clipboard(nil) == "There is no text on the clipboard" &&
       WindowsKeyReports.clipboard(String(repeating:"x",count:1024)).count == 1024 &&
       WindowsKeyReports.clipboard(String(repeating:"x",count:1025)).contains("1025"), "Clipboard announcements use the same privacy limit for both readers")
 layer.stop()
}
do {
 AXReplay.load(AXFixture(app:"Files",bundle:"audit",recorded:"",root:2,application:1,focus:3,nodes:[
  .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedWindow":.element(2)]),
  .init(id:2,attrs:["AXRole":.string("AXWindow"),"AXPosition":.point(0,0),"AXSize":.size(500,300),"AXChildren":.elements([3,4])]),
  .init(id:3,attrs:["AXRole":.string("AXStaticText"),"AXPosition":.point(0,22),"AXSize":.size(100,20),"AXValue":.string("Document body")]),
  .init(id:4,attrs:["AXRole":.string("AXStaticText"),"AXPosition":.point(0,280),"AXSize":.size(100,20),"AXValue":.string("12 items")])]))
 AXReplay.reads = []
 check(WindowsKeyReports.statusBar(pid:AXReplay.floor + 1) == "12 items", "Status reads only the bottom strip of the focused application window")
 check(AXReplay.reads?.contains { $0.id == 3 && $0.attribute == "AXValue" } == false,
       "A status report skips values elsewhere in the window")
 AXReplay.reads = nil
 AXReplay.unload()
}
for style in ["jaws", "windows"] {
 settings()
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle:"audit",pid:AXReplay.floor + 1)
 Audit.clipboard.value = "Public clipboard fixture"
 config.general.keyboardStyle = style
 config.general.turnOverKey = "caps"
 KeySettings.refresh()
 WindowsKeyLayer.buildStyleChords()
 let keys = WindowsKeyLayer()
 keys.auditPrepare()
 let vo: CGEventFlags = [.maskControl, .maskAlternate]
 let status = (Int64(119), CGEventFlags.maskShift, nil as Audit.Target?, false, "status bar")
 let desktopStatus = (Int64(119), CGEventFlags(), nil as Audit.Target?, false, "status bar")
 let rotor = (Int64(98), CGEventFlags(), Audit.Target(code: 32, flags: vo) as Audit.Target?, false, "F7 rotor")
 let vectors: [(Int64, CGEventFlags, Audit.Target?, Bool, String)] = style == "jaws" ? [
  status, desktopStatus, rotor,
  (43, [], .init(code: 8, flags: vo), false, "character"),
  (0, .maskShift, .init(code: 97, flags: vo), false, "selection"),
  (45, [], .init(code: 121, flags: vo.union(.maskCommand)), false, "next sentence"),
  (16, [], .init(code: 116, flags: vo.union(.maskCommand)), false, "previous sentence"),
  (4, [], .init(code: 1, flags: vo), false, "sentence"),
  (34, .maskControl, .init(code: 35, flags: vo), false, "paragraph"),
  (32, .maskControl, .init(code: 116, flags: vo.union(.maskShift)), false, "previous paragraph"),
  (31, .maskControl, .init(code: 121, flags: vo.union(.maskShift)), false, "next paragraph"),
  (41, [], .init(code: 118, flags: vo.union(.maskShift)), false, "reader cursor to focus"),
  (39, [], .init(code: 118, flags: vo.union(.maskCommand)), false, "focus to reader cursor"),
  (42, [], .init(code: 42, flags: vo), false, "disclosure"),
  (122, [], .init(code: 4, flags: vo.union(.maskShift)), false, "help tag"),
  (122, .maskShift, .init(code: 99, flags: vo), false, "description"),
  (45, .maskShift, nil, false, "status bar alias"),
  (43, .maskShift, nil, false, "focused shortcut"),
  (116, .maskShift, .init(code: 15, flags: vo, times: 2), false, "read row from here"),
  (121, .maskShift, .init(code: 8, flags: vo, times: 2), false, "read column from here"),
  (96, [], .init(code: 32, flags: vo), false, "forms rotor"),
  (97, [], .init(code: 32, flags: vo), false, "headings rotor"),
  (109, [], .init(code: 122, flags: vo, times: 2), false, "application chooser"),
  (103, [], .init(code: 46, flags: vo, times: 2), false, "status menus"),
  (8, [.maskAlternate, .maskShift], .init(code: 8, flags: vo), false, "column header"),
  (15, [.maskAlternate, .maskShift], .init(code: 15, flags: vo), false, "row header"),
  (9, .maskAlternate, nil, true, "braille mode"),
  (7, .maskAlternate, nil, false, "clipboard"),
  (9, .maskControl, nil, false, "app version"),
  (12, [], nil, false, "app module"),
  (118, [], nil, false, "quit"),
  (122, .maskControl, nil, false, "log"),
  (38, [.maskControl, .maskShift], nil, false, "menu"),
  (4, [.maskControl, .maskShift], nil, false, "shortcuts"),
  (28, [], nil, false, "left click"),
  (25, [], nil, false, "right click"),
  (30, [], nil, false, "inherited pointer right click"),
  (38, .maskShift, nil, true, "unsupported partial line"),
  (37, .maskShift, nil, true, "partial line blocks the inherited location report"),
  (34, [], .init(code: 37, flags: vo), false, "alias to base L"),
  (37, [], .init(code: 124, flags: .maskAlternate), false, "physical JAWS L"),
  (0, [], .init(code: 0, flags: vo), false, "inherited say all"),
 ] : [status, desktopStatus, rotor, (45, [], nil, false, "menu"), (12, [], nil, false, "quit"), (122, [], nil, false, "log"),
      (47, [.maskControl, .maskShift], nil, false, "focused shortcut"),
      (37, .maskShift, .init(code: 118, flags: vo, times: 2), false, "location report")]
 for (code, flags, target, unavailable, name) in vectors {
  let label = "CoExist \\(style) \\(name)"
  Audit.targets.value = []; Audit.unavailable.value = 0; Audit.commands.value = []; Audit.messages.value = []
  keys.auditCapsDown(true)
  check(keys.handle(.keyDown, event(.keyDown, code, flags: flags)) == nil, label + " consumes the press")
  keys.auditCapsDown(false)
  check(keys.handle(.keyDown, event(.keyDown, code, repeatKey: true)) == nil &&
        keys.handle(.keyUp, event(.keyUp, code)) == nil, label + " keeps repeat and release after lifting Caps")
  let command: String? = name == "inherited pointer right click" ? "right click" :
      (["menu", "quit", "log", "shortcuts", "left click", "right click"].contains(name) ? name : nil)
  check(Audit.targets.value == (target.map { [$0] } ?? []) &&
        Audit.unavailable.value == (unavailable ? 1 : 0) &&
        Audit.commands.value == (command.map { [$0] } ?? []),
        label + " sends only the requested action")
  switch name {
  case "status bar", "status bar alias": check(Audit.messages.value == ["no status bar found"], label + " reports a missing status bar once")
  case "clipboard": check(Audit.messages.value == ["Public clipboard fixture"], label + " reads clipboard text once")
  case "app version": check(Audit.messages.value == ["no app"], label + " runs the version report once")
  case "app module": check(Audit.messages.value == ["no application"], label + " runs the module report once")
  case "focused shortcut":
   check(Audit.messages.value == ["no shortcut key"], label + " reports a missing shortcut once")
   AXReplay.load(AXFixture(app:"Menu fixture",bundle:"audit",recorded:"",root:1,application:1,focus:2,nodes:[
    .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedUIElement":.element(2)]),
    .init(id:2,attrs:["AXRole":.string("AXMenuItem"),"AXMenuItemCmdChar":.string("N")])]))
   Audit.messages.value = []
   keys.auditCapsDown(true)
   _ = keys.handle(.keyDown, event(.keyDown, code, flags: flags))
   keys.auditCapsDown(false)
   _ = keys.handle(.keyUp, event(.keyUp, code))
   check(Audit.messages.value == ["command n"], label + " reports the current focused item’s shortcut")
   AXReplay.unload()
  default: break
  }
  if flags.contains(.maskAlternate) {
   let down = event(.keyDown, code, flags: flags)
   let up = event(.keyUp, code, flags: flags)
   check(keys.handle(.keyDown, down)?.takeUnretainedValue() === down &&
         keys.handle(.keyUp, up)?.takeUnretainedValue() === up && down.flags == flags,
         label + " leaves a plain Option chord untouched")
  }
 }
 if style == "jaws" {
  func loadEditor(_ caret: Int, text: String = "header\\nred blue\\nfooter", focus: Int = 2, protected: Bool = false, secure: Bool = false) {
   AXReplay.load(AXFixture(app:"Editor fixture",bundle:"audit",recorded:"",root:1,application:1,focus:focus,nodes:[
    .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedUIElement":.element(focus)]),
    .init(id:focus,attrs:["AXRole":.string("AXTextArea"),"AXSubrole":.string(secure ? "AXSecureTextField" : ""),
                     "AXValue":.string(text),"AXContainsProtectedContent":.bool(protected),
                     "AXNumberOfCharacters":.number(Double(text.utf16.count)),"AXSelectedTextRange":.range(caret,0)])]))
  }
  var partialTimestamp: UInt64 = 100_000_000
  func partial(_ code: Int64, flags: CGEventFlags, message: String?, afterMs: UInt64 = 20) {
   Audit.messages.value = []; Audit.targets.value = []; Audit.unavailable.value = 0
   partialTimestamp += afterMs * 1_000_000
   let down = event(.keyDown, code, flags: flags)
   down.timestamp = partialTimestamp
   keys.auditCapsDown(true)
   check(keys.handle(.keyDown, down) == nil, "JAWS partial line owns the press")
   _ = keys.handle(.keyDown, event(.keyDown, code, repeatKey: true, flags: flags))
   keys.auditCapsDown(false)
   check(keys.handle(.keyUp, event(.keyUp, code)) == nil, "JAWS partial line owns the release")
   check(Audit.messages.value == (message.map { [$0] } ?? []) &&
         Audit.unavailable.value == (message == nil ? 1 : 0) && Audit.targets.value.isEmpty &&
         AXReplay.sets.isEmpty, "JAWS reports partial text or a cue once without moving the editor")
  }
  loadEditor(11)
  partial(38, flags:.maskShift, message:"red ")
  partial(37, flags:.maskShift, message:"blue")
  partial(89, flags:.maskNumericPad, message:"red ")
  partial(92, flags:.maskNumericPad, message:"blue")
  loadEditor(7)
  partial(38, flags:.maskShift, message:"blank")
  loadEditor(11, protected:true)
  partial(37, flags:.maskShift, message:nil)
  loadEditor(11, secure:true)
  partial(37, flags:.maskShift, message:nil)
  let previousTimeout = config.keyboard.multiPressTimeoutMs
  let previousSayCap = config.speech.sayCapForCapitals
  config.keyboard.multiPressTimeoutMs = 50
  config.speech.sayCapForCapitals = true
  KeySettings.refresh()
  loadEditor(3, text:"A, blue")
  partial(38, flags:.maskShift, message:"A, ")
  partial(38, flags:.maskShift, message:"cap a, comma, space")
  partial(37, flags:.maskShift, message:"blue")
  partial(37, flags:.maskShift, message:"b, l, u, e")
  partial(89, flags:.maskNumericPad, message:"A, ")
  partial(89, flags:.maskNumericPad, message:"cap a, comma, space")
  partial(92, flags:.maskNumericPad, message:"blue")
  partial(92, flags:.maskNumericPad, message:"b, l, u, e")
  loadEditor(3, text:"A, blue", focus:3)
  partial(92, flags:.maskNumericPad, message:"blue")
  loadEditor(4, text:"A, blue", focus:3)
  partial(92, flags:.maskNumericPad, message:"lue")
  partial(92, flags:.maskNumericPad, message:"lue", afterMs:51)
  _ = keys.handle(.keyDown, event(.keyDown, 0))
  _ = keys.handle(.keyUp, event(.keyUp, 0))
  partial(92, flags:.maskNumericPad, message:"lue")
  config.keyboard.multiPressTimeoutMs = previousTimeout
  config.speech.sayCapForCapitals = previousSayCap
  KeySettings.refresh()
  AXReplay.unload()
 }
 Audit.targets.value = []
 check(keys.handle(.keyDown, event(.keyDown, 15, flags: .maskAlternate)) != nil &&
       keys.handle(.keyUp, event(.keyUp, 15, flags: .maskAlternate)) != nil &&
       Audit.targets.value.isEmpty, "CoExist leaves Option+R native with unconfirmed focus")
 func tapShift(_ shiftCode: Int64) {
  let down = event(.flagsChanged, shiftCode, flags: .maskShift)
  let up = event(.flagsChanged, shiftCode)
  check(keys.handle(.flagsChanged, down)?.takeUnretainedValue() === down &&
        keys.handle(.flagsChanged, up)?.takeUnretainedValue() === up && down.flags == .maskShift && up.flags.isEmpty,
        "CoExist passes the physical Shift events unchanged")
 }
 Audit.secureInput.value = true
 Audit.targets.value = []
 tapShift(56)
 check(Audit.targets.value.isEmpty, "Secure input prevents a lone Shift pause")
 Audit.secureInput.value = false
 for shiftCode in [Int64(56), 60] {
  Audit.controlClock.value = Audit.controlClock.value.advanced(by: .seconds(4))
  Audit.targets.value = []
  tapShift(shiftCode)
  check(Audit.targets.value == [.init(code: 59, flags: [])], "CoExist lone Shift posts native VoiceOver pause or resume")
 }
 Audit.doubleClickInterval.value = 1.5
 Audit.controlClock.value = Audit.controlClock.value.advanced(by: .milliseconds(1500))
 tapShift(56)
 check(Audit.targets.value == [.init(code: 59, flags: [])], "CoExist suppresses a second lone Control tap inside the configured interval")
 Audit.controlClock.value = Audit.controlClock.value.advanced(by: .milliseconds(1))
 Audit.controlHeld.value = true
 tapShift(60)
 check(Audit.targets.value == [.init(code: 59, flags: [])], "CoExist does not post lone Control while physical Control is held")
 Audit.controlHeld.value = false
 tapShift(56)
 check(Audit.targets.value == [.init(code: 59, flags: []), .init(code: 59, flags: [])],
       "CoExist allows a later lone Control tap after the cooldown")
 Audit.doubleClickInterval.value = 0.5
 Audit.targets.value = []
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56, flags: .maskShift))
 let capitalA = event(.keyDown, 0, flags: .maskShift)
 check(keys.handle(.keyDown, capitalA)?.takeUnretainedValue() === capitalA, "CoExist Shift+A reaches the app")
 _ = keys.handle(.keyUp, event(.keyUp, 0, flags: .maskShift))
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56))
 keys.auditCapsDown(true)
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56, flags: .maskShift))
 keys.auditCapsDown(false)
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56))
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56, flags: .maskShift))
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 60, flags: .maskShift))
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56, flags: .maskShift))
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 60))
 check(Audit.targets.value.isEmpty, "CoExist Shift chords do not pause speech")
 keys.stop()
}
settings()
config.general.keyboardStyle = "windows"
config.general.turnOverKey = "caps"
KeySettings.refresh()
WindowsKeyLayer.buildStyleChords()
let nvdaKeys = WindowsKeyLayer()
nvdaKeys.auditPrepare()
let nvdaVO: CGEventFlags = [.maskControl, .maskAlternate]
let nvdaControl: CGEventFlags = .maskControl
let nvdaShift: CGEventFlags = .maskShift
let nvdaTable: CGEventFlags = [.maskControl, .maskCommand]
Audit.appleScriptEnabled.value = true
Audit.browseClock.value = Audit.browseClock.value.advanced(by: .seconds(2))
func nvdaCheck(_ code: Int64, _ flags: CGEventFlags, _ target: Audit.Target? = nil,
               named: String? = nil, mouse: String? = nil, unavailable: Bool = false, unmapped: Bool = false, caps: Bool = true) {
 let label = "CoExist NVDA \\(config.keyboard.layout) code \\(code) flags \\(flags.rawValue)"
 Audit.targets.value = []
 Audit.browseCommands.value = []
 Audit.commands.value = []
 Audit.unavailable.value = 0
 Audit.unmapped.value = 0
 nvdaKeys.auditCapsDown(caps)
 check(nvdaKeys.handle(.keyDown, event(.keyDown, code, flags: flags)) == nil, label + " accepts the press")
 nvdaKeys.auditCapsDown(false)
 check(nvdaKeys.handle(.keyUp, event(.keyUp, code)) == nil, label + " owns the release")
 check(Audit.targets.value == (target.map { [$0] } ?? []) &&
       Audit.browseCommands.value == (named.map { [$0] } ?? []) &&
       Audit.commands.value == (mouse.map { [$0] } ?? []) &&
       Audit.unmapped.value == (unmapped ? 1 : 0) &&
       Audit.unavailable.value == (unavailable ? 1 : 0), label + " runs only the matching command")
}
func keypadShortcutReport(_ keys: WindowsKeyLayer) {
 let front = WindowsRemap.frontApp
 WindowsRemap.frontApp = .init(bundle: "audit", pid: AXReplay.floor + 1, visit: front.visit + 1)
 AXReplay.load(AXFixture(app:"Menu fixture",bundle:"audit",recorded:"",root:1,application:1,focus:2,nodes:[
  .init(id:1,attrs:["AXFrontmost":.bool(true),"AXFocusedUIElement":.element(2)]),
  .init(id:2,attrs:["AXRole":.string("AXMenuItem"),"AXMenuItemCmdChar":.string("N")])]))
 Audit.messages.value = []; Audit.targets.value = []; Audit.unavailable.value = 0
 Audit.controlClock.value = Audit.controlClock.value.advanced(by: .seconds(4))
 _ = keys.handle(.flagsChanged, event(.flagsChanged, 56, flags: .maskShift))
 check(keys.handle(.keyDown, event(.keyDown, 84, flags: nvdaShift)) == nil &&
       keys.handle(.flagsChanged, event(.flagsChanged, 56)) != nil &&
       keys.handle(.keyDown, event(.keyDown, 84, repeatKey: true, flags: nvdaShift)) == nil &&
       keys.handle(.keyUp, event(.keyUp, 84)) == nil &&
       Audit.messages.value == ["command n"] && Audit.targets.value.isEmpty && Audit.unavailable.value == 0,
       "Shift with keypad 2 reports the focused shortcut once without posting a Control tap")
 AXReplay.unload()
 WindowsRemap.frontApp = front
}
let sharedNVDAChords: [(Int64, CGEventFlags, Audit.Target)] = [
 (5, [], .init(code: 5, flags: nvdaVO)),
 (5, nvdaShift, .init(code: 5, flags: nvdaVO.union(nvdaShift))),
 (13, [], .init(code: 13, flags: nvdaVO)),
 (35, nvdaShift, .init(code: 35, flags: nvdaVO)),
 (14, [], .init(code: 14, flags: nvdaVO.union(.maskCommand))),
 (14, nvdaShift, .init(code: 14, flags: nvdaVO.union([.maskCommand, .maskShift]))),
 (44, [], .init(code: 4, flags: nvdaVO, times: 2)),
 (44, nvdaShift, .init(code: 4, flags: nvdaVO, times: 2)),
 (51, [], .init(code: 118, flags: nvdaVO.union(nvdaShift))),
 (51, nvdaShift, .init(code: 118, flags: nvdaVO.union(.maskCommand))),
 (117, [], .init(code: 118, flags: nvdaVO, times: 2)),
 (117, nvdaShift, .init(code: 99, flags: nvdaVO.union(.maskCommand))),
 (37, nvdaShift, .init(code: 118, flags: nvdaVO, times: 2)),
 (33, nvdaShift, .init(code: 123, flags: nvdaVO)),
 (30, nvdaShift, .init(code: 124, flags: nvdaVO)),
 (115, nvdaControl, .init(code: 115, flags: nvdaVO)),
 (119, nvdaControl, .init(code: 119, flags: nvdaVO)),
 (124, nvdaTable, .init(code: 15, flags: nvdaVO, times: 2)),
 (125, nvdaTable, .init(code: 8, flags: nvdaVO, times: 2)),
]
// Both and Control Option let the NVDA layer resolve collisions. Preserve unbound native
// commands, the verbosity control, speech arrows, an open rotor and explicit pass-next.
for modifier in ["both", "controlOption", "caps", "insert"] {
 config.general.turnOverKey = modifier
 KeySettings.refresh()
 let keys = WindowsKeyLayer()
 keys.auditPrepare()
 func nativeVO(_ code: Int64, _ flags: CGEventFlags) {
  Audit.targets.value = []
  check(keys.handle(.keyDown, event(.keyDown, code, flags: flags)) != nil &&
        keys.handle(.keyDown, event(.keyDown, code, repeatKey: true)) != nil &&
        keys.handle(.keyUp, event(.keyUp, code)) != nil && Audit.targets.value.isEmpty,
        "Unclaimed VoiceOver chord preserves down, repeat and up with " + modifier)
 }
 if modifier == "both" || modifier == "controlOption" {
  for (code, flags, target) in sharedNVDAChords where !flags.contains(.maskControl) {
   Audit.targets.value = []
   check(keys.handle(.keyDown, event(.keyDown, code, flags: nvdaVO.union(flags))) == nil &&
         keys.handle(.keyUp, event(.keyUp, code)) == nil && Audit.targets.value == [target],
         "Control Option resolves the same shared chord as Caps Lock with " + modifier + " key " + String(code))
   _ = keys.handle(.keyDown, event(.keyDown, 53))
   _ = keys.handle(.keyUp, event(.keyUp, 53))
  }
  Audit.targets.value = []
  check(keys.handle(.keyDown, event(.keyDown, 17, flags: nvdaVO)) == nil &&
        keys.handle(.keyDown, event(.keyDown, 17, repeatKey: true)) == nil &&
        keys.handle(.keyUp, event(.keyUp, 17)) == nil && Audit.targets.value == [.init(code:120,flags:nvdaVO)],
        "NVDA T owns a repeat and release after Control Option lifts")
  keys.auditPassNext()
  nativeVO(17, nvdaVO)
  Audit.targets.value = []
  check(keys.handle(.keyDown, event(.keyDown, 98, flags: nvdaVO)) == nil &&
        keys.handle(.keyUp, event(.keyUp, 98)) == nil && Audit.targets.value == [.init(code:32,flags:nvdaVO)],
        "Control Option F7 uses the NVDA elements list")
  nativeVO(49, nvdaVO)
 } else {
  nativeVO(17, nvdaVO)
  nativeVO(98, nvdaVO)
 }
 nativeVO(100, nvdaVO)
 nativeVO(126, nvdaVO.union([.maskShift,.maskCommand]))
 nativeVO(9, nvdaVO)
 keys.stop()
}
config.general.turnOverKey = "caps"
KeySettings.refresh()
for layout in ["laptop", "desktop"] {
 config.keyboard.layout = layout
 KeySettings.refresh()
 let desktop = layout == "desktop"
 for (code, flags, target) in sharedNVDAChords { nvdaCheck(code, flags, target) }
 nvdaCheck(46, [], named: "toggle voiceover cursor follows mouse on or off")
 nvdaCheck(1, [], named: "mute speech toggle")
 nvdaCheck(2, nvdaShift, named: "audio ducking toggle")
 nvdaCheck(123, [], named: "read previous character")
 nvdaCheck(124, [], named: "read next character")
 nvdaCheck(33, [], mouse: "left click")
 nvdaCheck(30, [], mouse: "right click")
 nvdaCheck(33, nvdaControl, mouse: "left lock")
 nvdaCheck(30, nvdaControl, mouse: "right lock")
 for modifier: CGEventFlags in [.maskAlternate, .maskCommand] {
  for code: Int64 in [38, 40, 37, 17, 115, 119] {
   nvdaCheck(code, modifier, unavailable: true)
  }
 }
 let initialFrontApp = WindowsRemap.frontApp
 WindowsRemap.frontApp.bundle = "com.microsoft.Word"
 nvdaCheck(4, [], .init(code: 4, flags: nvdaVO.union(.maskCommand)))
 nvdaCheck(4, nvdaShift, .init(code: 4, flags: nvdaVO.union([.maskCommand, nvdaShift])))
 WindowsRemap.frontApp.bundle = "com.apple.TextEdit"
 nvdaCheck(4, [], unmapped: true)
 nvdaCheck(4, nvdaShift, unmapped: true)
 for office in ["com.microsoft.Word", "com.microsoft.Excel"] {
  WindowsRemap.frontApp.bundle = office
  nvdaCheck(8, .maskAlternate, unavailable: true)
  nvdaCheck(8, .maskCommand, unavailable: true)
 }
 WindowsRemap.frontApp = initialFrontApp
 for modifier: CGEventFlags in [.maskAlternate, .maskCommand] {
  let code: Int64 = 38
  let appDown = event(.keyDown, code, flags: modifier)
  let appUp = event(.keyUp, code, flags: modifier)
  check(nvdaKeys.handle(.keyDown, appDown)?.takeUnretainedValue() === appDown &&
        nvdaKeys.handle(.keyUp, appUp)?.takeUnretainedValue() === appUp && appDown.flags == modifier,
        "CoExist NVDA reserves braille chords only with the reader modifier held")
 }
 nvdaCheck(123, nvdaTable, unavailable: true)
 nvdaCheck(126, nvdaTable, unavailable: true)
 nvdaCheck(116, desktop ? [] : nvdaShift, named: "go up one page")
 nvdaCheck(121, desktop ? [] : nvdaShift, named: "go down one page")
 nvdaCheck(116, desktop ? nvdaShift : [], unmapped: true)
 nvdaCheck(121, desktop ? nvdaShift : [], unmapped: true)
 nvdaCheck(126, [], .init(code: desktop ? 37 : 126, flags: nvdaVO))
 nvdaCheck(125, [], .init(code: desktop ? 0 : 125, flags: nvdaVO))
 nvdaCheck(126, nvdaShift, .init(code: desktop ? 97 : 126, flags: desktop ? nvdaVO : nvdaVO.union(nvdaShift)))
 nvdaCheck(6, nvdaShift, unavailable: true)
 if desktop { nvdaCheck(1, nvdaShift, unavailable: true) }
 else { nvdaCheck(1, nvdaShift, .init(code: 97, flags: nvdaVO)) }
 let ringFlags = nvdaVO.union([.maskCommand, .maskShift])
 for code in [Int64(123), 124, 126, 125] {
  if desktop { nvdaCheck(code, nvdaControl, .init(code: code, flags: ringFlags)) }
  else if code == 126 || code == 125 { nvdaCheck(code, nvdaControl, named: code == 126 ? "increase rate" : "decrease rate") }
  else { nvdaCheck(code, nvdaControl, .init(code: code, flags: nvdaVO)) }
 }
 let nativeCommand = event(.keyDown, 124, flags: nvdaTable)
 check(nvdaKeys.handle(.keyDown, nativeCommand)?.takeUnretainedValue() === nativeCommand &&
       nativeCommand.flags == nvdaTable, "CoExist NVDA leaves the Mac Control+Command+Right chord native")
 _ = nvdaKeys.handle(.keyUp, event(.keyUp, 124, flags: nvdaTable))
}

// 11 Dec 2026: a desktop layout opts in with Caps. Laptop and numbers modes must preserve ordinary digits.
config.keyboard.layout = "laptop"
KeySettings.refresh()
let nvdaDigit = event(.keyDown, 91)
check(nvdaKeys.handle(.keyDown, nvdaDigit)?.takeUnretainedValue() === nvdaDigit,
      "CoExist NVDA laptop does not acquire a keypad digit")
_ = nvdaKeys.handle(.keyUp, event(.keyUp, 91))
config.keyboard.layout = "desktop"
KeySettings.refresh()
let nvdaKeypadChords: [(Int64, CGEventFlags, Bool, Audit.Target)] = [
 (89, [], false, .init(code: 126, flags: nvdaVO)),
 (91, [], false, .init(code: 37, flags: nvdaVO)),
 (92, [], false, .init(code: 125, flags: nvdaVO)),
 (86, [], false, .init(code: 123, flags: nvdaVO)),
 (87, [], false, .init(code: 13, flags: nvdaVO)),
 (88, [], false, .init(code: 124, flags: nvdaVO)),
 (84, [], false, .init(code: 8, flags: nvdaVO)),
 (69, [], false, .init(code: 0, flags: nvdaVO)),
 (89, nvdaShift, false, .init(code: 115, flags: nvdaVO)),
 (92, nvdaShift, false, .init(code: 119, flags: nvdaVO)),
 (87, [], true, .init(code: 99, flags: nvdaVO)),
 (91, [], true, .init(code: 126, flags: nvdaVO.union(nvdaShift))),
 (86, [], true, .init(code: 123, flags: nvdaVO)),
 (88, [], true, .init(code: 124, flags: nvdaVO)),
 (92, [], true, .init(code: 123, flags: nvdaVO)),
 (85, [], true, .init(code: 124, flags: nvdaVO)),
 (84, [], true, .init(code: 125, flags: nvdaVO.union(nvdaShift))),
 (78, [], true, .init(code: 118, flags: nvdaVO.union(nvdaShift))),
 (76, [], true, .init(code: 49, flags: nvdaVO)),
 (65, [], true, .init(code: 118, flags: nvdaVO, times: 2)),
 (75, [], true, .init(code: 96, flags: nvdaVO.union(.maskCommand))),
 (67, [], true, .init(code: 96, flags: nvdaVO.union(nvdaShift))),
 (78, nvdaShift, true, .init(code: 118, flags: nvdaVO.union(.maskCommand))),
 (65, nvdaShift, true, .init(code: 99, flags: nvdaVO.union(.maskCommand))),
]
for (code, flags, caps, target) in nvdaKeypadChords { nvdaCheck(code, flags, target, caps: caps) }
nvdaCheck(83, [], named: "read previous character", caps: false)
nvdaCheck(85, [], named: "read next character", caps: false)
nvdaCheck(75, [], mouse: "left click", caps: false)
nvdaCheck(67, [], mouse: "right click", caps: false)
nvdaCheck(75, nvdaShift, mouse: "left lock", caps: false)
nvdaCheck(67, nvdaShift, mouse: "right lock", caps: false)
nvdaCheck(83, nvdaShift, unavailable: true, caps: false)
nvdaCheck(85, nvdaShift, unavailable: true, caps: false)
keypadShortcutReport(nvdaKeys)
Audit.controlClock.value = Audit.controlClock.value.advanced(by: .seconds(4))
Audit.targets.value = []
_ = nvdaKeys.handle(.flagsChanged, event(.flagsChanged, 56, flags: .maskShift))
check(nvdaKeys.handle(.keyDown, event(.keyDown, 82, flags: .maskShift)) == nil &&
      nvdaKeys.handle(.flagsChanged, event(.flagsChanged, 56)) != nil &&
      nvdaKeys.handle(.keyUp, event(.keyUp, 82)) == nil && Audit.targets.value.isEmpty,
      "CoExist keypad zero consumption cancels the lone Shift action")
nvdaCheck(89, [], unavailable: true)
nvdaCheck(83, [], unavailable: true)
Audit.appleScriptEnabled.value = false
Audit.browseClock.value = Audit.browseClock.value.advanced(by: .seconds(2))
nvdaCheck(83, [], unavailable: true, caps: false)
Audit.appleScriptEnabled.value = true
Audit.browseClock.value = Audit.browseClock.value.advanced(by: .seconds(2))
Audit.targets.value = []
check(nvdaKeys.handle(.keyDown, event(.keyDown, 82)) == nil &&
      nvdaKeys.handle(.keyDown, event(.keyDown, 87)) == nil &&
      nvdaKeys.handle(.keyUp, event(.keyUp, 82)) == nil &&
      nvdaKeys.handle(.keyDown, event(.keyDown, 87, repeatKey: true)) == nil &&
      nvdaKeys.handle(.keyUp, event(.keyUp, 87)) == nil &&
      Audit.targets.value == [.init(code: 99, flags: nvdaVO), .init(code: 99, flags: nvdaVO)],
      "CoExist NVDA keypad zero modifies the command and its release retains ownership")
nvdaKeys.auditCapsDown(true)
for code in [Int64(91), 115] {
 let nativeDown = event(.keyDown, code, flags: nvdaVO)
 let nativeUp = event(.keyUp, code)
 Audit.targets.value = []
 check(nvdaKeys.handle(.keyDown, nativeDown)?.takeUnretainedValue() === nativeDown &&
       nvdaKeys.handle(.keyUp, nativeUp)?.takeUnretainedValue() === nativeUp &&
       nativeDown.flags == nvdaVO && nativeUp.getIntegerValueField(.keyboardEventKeycode) == code &&
       Audit.targets.value.isEmpty, "CoExist NVDA preserves native VoiceOver down and up with Caps held")
}
nvdaKeys.auditCapsDown(false)
check(nvdaKeys.handle(.keyDown, event(.keyDown, 71)) == nil &&
      nvdaKeys.handle(.keyUp, event(.keyUp, 71)) == nil && !KeySettings.current.keypadCommands,
      "CoExist NVDA desktop Clear switches to numbers without Insert configured")
let nvdaNumber = event(.keyDown, 91)
check(nvdaKeys.handle(.keyDown, nvdaNumber)?.takeUnretainedValue() === nvdaNumber,
      "CoExist NVDA keypad numbers mode lets the app type digits")
_ = nvdaKeys.handle(.keyUp, event(.keyUp, 91))
nvdaKeys.stop()
for style in ["windows", "jaws"] {
 settings()
 config.general.keyboardStyle = style
 config.keyboard.layout = "laptop"
 KeySettings.refresh()
 let keys = WindowsKeyLayer(); keys.auditPrepare()
 func pressClear() {
  check(keys.handle(.keyDown, event(.keyDown, 71)) == nil &&
        keys.handle(.keyDown, event(.keyDown, 71, repeatKey: true)) == nil &&
        keys.handle(.keyUp, event(.keyUp, 71)) == nil,
        "Laptop Clear with configured Insert owns one complete unmodified press")
 }
 func passesKeypad(_ code: Int64, _ flags: CGEventFlags = []) -> Bool {
  let down = event(.keyDown, code, flags: flags)
  let repeated = event(.keyDown, code, repeatKey: true, flags: flags)
  let up = event(.keyUp, code)
  return keys.handle(.keyDown, down)?.takeUnretainedValue() === down &&
         keys.handle(.keyDown, repeated)?.takeUnretainedValue() === repeated &&
         keys.handle(.keyUp, up)?.takeUnretainedValue() === up && down.flags == flags
 }
 check(KeySettings.current.keypadCommands && passesKeypad(91),
       "Laptop keeps keypad digits before the user selects commands in CoExist")
 pressClear()
 check(!KeySettings.current.keypadCommands && passesKeypad(91) && passesKeypad(82),
       "Laptop Clear still selects numbers and restores an ordinary zero")
 pressClear()
 keypadShortcutReport(keys)
 Audit.targets.value = []
 check(passesKeypad(91, nvdaVO) && passesKeypad(82, nvdaVO) && Audit.targets.value.isEmpty,
       "Opted-in Laptop preserves native VoiceOver keypad presses, repeats and releases")
 Audit.targets.value = []
 check(keys.handle(.keyDown, event(.keyDown, 82)) == nil &&
       keys.handle(.keyDown, event(.keyDown, 87)) == nil &&
       keys.handle(.keyUp, event(.keyUp, 87)) == nil &&
       keys.handle(.keyUp, event(.keyUp, 82)) == nil &&
       Audit.targets.value == [.init(code: 99, flags: nvdaVO)],
       "Opted-in Laptop keeps keypad zero as the configured Insert modifier")
 Audit.targets.value = []
 check(keys.handle(.keyDown, event(.keyDown, 91)) == nil &&
       Audit.targets.value == [.init(code: 37, flags: nvdaVO)],
       "Laptop command mode uses the NVDA review mapping for both styles")
 pressClear()
 check(keys.handle(.keyUp, event(.keyUp, 91)) == nil && passesKeypad(91),
       "After leaving Laptop command mode, the held command retains its release and new digits pass")
 pressClear()
 keys.stop(); keys.auditFinishWorker(); keys.auditPrepare()
 check(KeySettings.current.keypadCommands && passesKeypad(91),
       "A new CoExist session requires fresh Laptop keypad opt-in")
 keys.stop()
}
for main in [false,true] {
 settings(numbers:true)
 let primary=KeyboardHandler(); primary.auditPrepare()
 let windows=WindowsKeyLayer(); windows.auditPrepare()
 func feed(_ t: CGEventType, _ c: Int64, _ repeatKey: Bool = false) -> Bool {
  let e=event(t,c,repeatKey:repeatKey)
  return (main ? primary.tapEvent(t,e) : windows.handle(t,e)) != nil
 }
 check(feed(.keyDown,91), "R1 initial application down \\(main)")
 config.keyboard.keypadCommands=true; KeySettings.refresh()
 _=feed(.keyDown,82)
 check(feed(.keyDown,91,true), "R1 application repeat after Insert \\(main)")
 check(feed(.keyUp,91), "R1 paired application up \\(main)")
 _=feed(.keyUp,82)
 Audit.posts.value=[]; Audit.commands.value=[]
 _=feed(.keyDown,82)
 _=feed(.keyDown,91)
 check(main ? Audit.commands.value == ["run:reportCurrentLine"] : Audit.posts.value == [37], "R1 next fresh press resolves its command \\(main)")
 _=feed(.keyUp,91); _=feed(.keyUp,82)
}
for delivery in ["direct","redirect"] {
 settings(numbers:true)
 let h=KeyboardHandler(); h.auditPrepare()
 if delivery=="direct" { InputManager.direct.value=123 } else { KeyboardHandler.redirectPid=123 }
 _=h.tapEvent(.keyDown,event(.keyDown,91))
 InputManager.direct.value=nil; KeyboardHandler.redirectPid=nil
 WindowsRemap.frontApp=WindowsRemap.FrontApp(bundle:"other",pid:456)
 config.keyboard.keypadCommands=true; KeySettings.refresh()
 _=h.tapEvent(.keyDown,event(.keyDown,82))
 Audit.commands.value=[]
 _=h.tapEvent(.keyDown,event(.keyDown,91,repeatKey:true))
 _=h.tapEvent(.keyUp,event(.keyUp,91))
 check(Audit.deliveries.value.filter { $0.code==91 && $0.pid==123 }.map(\\.type)==[.keyDown,.keyDown,.keyUp],"R1 " + delivery + " repeat and up retain original PID")
 check(Audit.commands.value.isEmpty,"R1 " + delivery + " repeat cannot become command")
 _=h.tapEvent(.keyUp,event(.keyUp,82))
}
for delivery in ["direct","redirect"] {
 settings(numbers:true)
 let h=KeyboardHandler(); h.auditPrepare()
 if delivery=="direct" { InputManager.direct.value=123 } else { KeyboardHandler.redirectPid=123 }
 _=h.tapEvent(.keyDown,event(.keyDown,91))
 h.auditTearDown()
 InputManager.direct.value=nil; KeyboardHandler.redirectPid=nil
 WindowsRemap.frontApp=WindowsRemap.FrontApp(bundle:"other",pid:456)
 let replacement=WindowsKeyLayer(); replacement.auditPrepare()
 check(replacement.handle(.keyDown,event(.keyDown,91,repeatKey:true)) == nil,"R1 " + delivery + " late repeat suppressed after teardown")
 check(replacement.handle(.keyUp,event(.keyUp,91)) == nil,"R1 " + delivery + " late up suppressed after teardown")
 check(Audit.deliveries.value.filter { $0.code==91 && $0.pid==123 }.map(\\.type)==[.keyDown,.keyUp],"R1 " + delivery + " teardown completes original PID")
}
for teardownFirst in [false,true] {
 settings(numbers:true)
 let h=KeyboardHandler(); h.auditPrepare()
 check(h.tapEvent(.keyDown,event(.keyDown,91)) != nil,"R1 session down passes")
 if teardownFirst { h.auditTearDown() }
 config.keyboard.keypadCommands=true; KeySettings.refresh()
 let replacement=WindowsKeyLayer(); replacement.auditPrepare()
 _=replacement.handle(.keyDown,event(.keyDown,82))
 check(replacement.handle(.keyDown,event(.keyDown,91,repeatKey:true)) != nil,"R1 session repeat survives reader replacement")
 check(replacement.handle(.keyUp,event(.keyUp,91)) != nil,"R1 session release survives reader replacement")
 _=replacement.handle(.keyUp,event(.keyUp,82))
 if !teardownFirst { h.auditTearDown() }
}
settings(numbers:true)
let oldWindows=WindowsKeyLayer(); oldWindows.auditPrepare()
_=oldWindows.handle(.keyDown,event(.keyDown,91))
config.keyboard.keypadCommands=true; KeySettings.refresh()
let newPrimary=KeyboardHandler(); newPrimary.auditPrepare()
_=newPrimary.tapEvent(.keyDown,event(.keyDown,82))
check(newPrimary.tapEvent(.keyDown,event(.keyDown,91,repeatKey:true)) != nil,"R1 session repeat survives Windows-to-primary replacement")
check(newPrimary.tapEvent(.keyUp,event(.keyUp,91)) != nil,"R1 session up survives Windows-to-primary replacement")
_=newPrimary.tapEvent(.keyUp,event(.keyUp,82))
settings(numbers:true)
let firstOwner=KeyboardHandler(); firstOwner.auditPrepare()
let secondOwner=KeyboardHandler(); secondOwner.auditPrepare()
InputManager.direct.value=123
_=firstOwner.tapEvent(.keyDown,event(.keyDown,91))
InputManager.direct.value=456
_=secondOwner.tapEvent(.keyDown,event(.keyDown,92))
firstOwner.auditTearDown()
_=secondOwner.tapEvent(.keyDown,event(.keyDown,92,repeatKey:true))
_=secondOwner.tapEvent(.keyUp,event(.keyUp,92))
check(Audit.deliveries.value.filter { $0.code==91 && $0.pid==123 }.map(\\.type)==[.keyDown,.keyUp],"R1 retiring owner closes only its own press")
check(Audit.deliveries.value.filter { $0.code==92 && $0.pid==456 }.map(\\.type)==[.keyDown,.keyDown,.keyUp],"R1 retiring owner preserves replacement press")
secondOwner.auditTearDown()
settings(numbers:true)
let ordinary=KeyboardHandler(); ordinary.auditPrepare()
_=ordinary.tapEvent(.keyDown,event(.keyDown,91))
KeyboardHandler.redirectPid=456
check(ordinary.tapEvent(.keyDown,event(.keyDown,91,repeatKey:true)) != nil,"R1 session repeat must not adopt later redirect")
check(ordinary.tapEvent(.keyUp,event(.keyUp,91)) != nil,"R1 session up must not adopt later redirect")
check(Audit.deliveries.value.isEmpty,"R1 no orphan redirected continuation")
for sleepingState in ["pending","forwarded","wake"] {
 settings(); Audit.asleep.value=true
 let old=KeyboardHandler(); old.auditPrepare()
 _=old.tapEvent(.keyDown,event(.keyDown,82))
 if sleepingState=="forwarded" { _=old.tapEvent(.keyDown,event(.keyDown,0)) }
 if sleepingState=="wake" { _=old.tapEvent(.keyDown,event(.keyDown,6,flags:.maskShift)) }
 old.stop()
 let replacement=WindowsKeyLayer(); replacement.auditPrepare()
 let codes: [Int64] = sleepingState=="forwarded" ? [82,0] : sleepingState=="wake" ? [82,6] : [82]
 for code in codes {
  for type in [CGEventType.keyDown,.keyUp] {
   let e=event(type,code,repeatKey:type == .keyDown)
   let next=replacement.handle(type,e)
   let final=next == nil ? nil : old.tapEvent(type,e)
   check(final == nil,"R3 overlapping reader preserves " + sleepingState + " ownership")
  }
 }
 old.auditTearDown()
 if sleepingState=="wake" { check(Audit.deliveries.value.isEmpty,"R3 overlapping wake never types") }
 else {
  for code in codes {
   check(Audit.deliveries.value.filter { $0.code==code && $0.pid==123 }.map(\\.type)==[.keyDown,.keyDown,.keyUp],"R3 overlapping " + sleepingState + " retains complete original-PID stream")
  }
 }
}
for type in [CGEventType.keyDown,.keyUp] {
 settings(); Audit.asleep.value=true
 let old=KeyboardHandler(); old.auditPrepare()
 _=old.tapEvent(.keyDown,event(.keyDown,82)); old.stop()
 let replacement=WindowsKeyLayer(); replacement.auditPrepare()
 let passed=replacement.handle(type,event(type,82,repeatKey:type == .keyDown))
 old.auditTearDown() // the old tap disappears before any downstream callback can happen
 check(passed == nil,"R3 replacement cannot defer to a disappearing tap")
 let expected: [CGEventType] = type == .keyDown ? [.keyDown,.keyDown,.keyUp] : [.keyDown,.keyUp]
 check(Audit.deliveries.value.filter { $0.code==82 && $0.pid==123 }.map(\\.type)==expected,"R3 replacement resolves sleeping input before old tap disappears")
}
settings()
Audit.asleep.value=true
let sleeping=KeyboardHandler(); sleeping.auditPrepare()
_=sleeping.tapEvent(.keyDown,event(.keyDown,82))
_=sleeping.tapEvent(.keyDown,event(.keyDown,82,repeatKey:true))
_=sleeping.tapEvent(.keyDown,event(.keyDown,6,flags:.maskShift))
check(!Audit.asleep.value,"R2 repeat then wake through primary adapter")
check(Audit.deliveries.value.isEmpty,"R2 wake must not type zero")
for transition in ["bypass","direct","stop","stop-request"] {
 settings(); Audit.asleep.value=true
 let h=KeyboardHandler(); h.auditPrepare()
 _=h.tapEvent(.keyDown,event(.keyDown,82))
 if transition=="bypass" { KeyboardHandler.bypass=true }
 if transition=="direct" { InputManager.direct.value=456; WindowsRemap.frontApp=WindowsRemap.FrontApp(bundle:"direct",pid:456) }
 if transition=="stop" { h.auditTearDown() }
 if transition=="stop-request" { h.stop() }
 let release=h.tapEvent(.keyUp,event(.keyUp,82))
 if transition=="stop-request" {
  check(release == nil,"R3 retiring callback retains pending release")
  h.auditTearDown()
  check(!KeypadApplicationDelivery.state.value.retired.contains(82),"R3 real release prevents stale handover quarantine")
 }
 let d=Audit.deliveries.value.filter { $0.code==82 && $0.pid==123 }
 check(d.map(\\.type)==[.keyDown,.keyUp],"R3 original PID paired across " + transition)
 check(!Audit.deliveries.value.contains { $0.code==82 && $0.pid==456 },"R3 no orphan up to direct app")
}
settings(numbers:true)
let publishing=KeyboardHandler(); publishing.auditPrepare()
InputManager.direct.value=123; Audit.releaseAfterPublication.value=true
_=publishing.tapEvent(.keyDown,event(.keyDown,91))
check(Audit.deliveries.value.map(\\.type)==[.keyDown,.keyUp],"R1 initial publication and explicit down cannot be separated by replacement up")
for _ in 0..<100 {
 settings()
 let h=KeyboardHandler(); let owner=ObjectIdentifier(h)
 let down=event(.keyDown,91)
 _ = KeypadApplicationDelivery.deliverDown(owner:owner,code:91,flags:[],event:down,pid:123)
 DispatchQueue.concurrentPerform(iterations:2) { worker in
  if worker==0 {
   for _ in 0..<20 { _=KeypadApplicationDelivery.continueEvent(owner:owner,.keyDown,event(.keyDown,91,repeatKey:true)) }
  } else { KeypadApplicationDelivery.finish(owner:owner) }
 }
 let types=Audit.deliveries.value.map(\\.type)
 check(types.first == .keyDown && types.last == .keyUp && types.filter { $0 == .keyUp }.count==1,"R1 concurrent retirement cannot be overtaken by repeats")
 settings()
 let foreign=WindowsKeyLayer(); let foreignOwner=ObjectIdentifier(foreign)
 _=KeypadApplicationDelivery.routeSleeping(owner:owner,type:.keyDown,event:event(.keyDown,82),asleep:true,enabled:true,keypadEnabled:true,pid:123)
 DispatchQueue.concurrentPerform(iterations:2) { worker in
  if worker==0 { _=KeypadApplicationDelivery.continueEvent(owner:foreignOwner,.keyUp,event(.keyUp,82)) }
  else { KeypadApplicationDelivery.finishSleeping(owner:owner) }
 }
 check(Audit.deliveries.value.map(\\.type)==[.keyDown,.keyUp],"R3 concurrent sleeping release/retirement completes exactly once")
}
// REVIEW_VECTORS
print("Adapter assertions: \\(checked); failures: \\(failed)")
exit(failed == 0 ? 0 : 1)
''')
    main = p/'main.swift'
    main.write_text(main.read_text().replace('// REVIEW_VECTORS', (repo/'Tools/tests/keyboard-review-vectors.swift').read_text() + (repo/'Tools/tests/keyboard-followup-vectors.swift').read_text()))
    # Match SwiftPM's package identity for package-scoped prompt code.
    package_name = repo.name.lower().replace('-', '_')
    args=['swiftc','-sdk','/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk','-swift-version','6','-package-name',package_name,'-default-isolation','MainActor','-I',str(product),'-L',str(product),'-lTurnOverCore','-Xlinker','-rpath','-Xlinker',str(product)]
    for module in ['TurnOverObjC','TurnOverBraille']:
        args += ['-Xcc','-fmodule-map-file='+str(build/'out/Intermediates.noindex/GeneratedModuleMaps'/f'{module}.modulemap')]
    if '--tsan' in os.sys.argv: args += ['-sanitize=thread']
    binary=p/'adapters'
    try:
        subprocess.run(args+[str(product/'AXFixtures.o')]+list(map(str,p.glob('*.swift')))+['-o',str(binary)],check=True)
        replay_env = dict(os.environ, DYLD_INSERT_LIBRARIES=str(product/'libAXReplayShim.dylib'))
        subprocess.run([str(binary)],env=replay_env,check=True)
        subprocess.run([str(binary),'--option-l-toggle'],check=True)
    finally:
        binary.unlink(missing_ok=True)
