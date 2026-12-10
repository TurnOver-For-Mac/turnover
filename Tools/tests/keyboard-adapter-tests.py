#!/usr/bin/env python3
"""Run real tap callback bodies with OS posting, speech and main-thread decisions isolated.
Requires a matching build of TurnOverCore. Never starts a tap or a reader.
"""
from pathlib import Path
import subprocess, tempfile, os, shutil
repo = Path(__file__).resolve().parents[2]
build = Path(os.environ.get('TURNOVER_BUILD', Path.home() / 'Library/Developer/TurnOver/build'))
product = build / 'out/Products' / ('Debug' if '--tsan' in os.sys.argv or '--debug' in os.sys.argv else 'Release')
probe_build = Path('/private/tmp/agents/codex/turnover-keyboard-adapters')
probe_build.mkdir(parents=True, exist_ok=True)
def body(s, marker, replacement):
    a=s.index('{',s.index(marker)); i=a+1; depth=1
    while depth:
        depth+=(s[i]=='{')-(s[i]=='}'); i+=1
    return s[:a]+'{\n'+replacement+'\n}'+s[i:]
def use_fixture_clock(source):
    for method in ('quartzNanoseconds', 'quartzTicks'):
        call = f'KeyboardEventTime.{method}(event.timestamp)'
        source = source.replace(call, f'KeyboardEventTime.{method}(event.timestamp, uptime: Audit.clockFor(event.timestamp))')
    return source

with tempfile.TemporaryDirectory(prefix='probe-', dir=probe_build) as tmp:
    p=Path(tmp)
    windows=(repo/'Sources/TurnOver/WindowsKeys.swift').read_text()
    windows=body(windows,'private static func postChord(_ t:', '''Audit.posts.value.append(t.code)
Audit.targets.value.append(.init(code: t.code, flags: t.flags, times: t.times))''')
    windows=body(windows,'private static func submitBrowseCommand(_ name:', 'Audit.browseCommands.value.append(name)')
    windows=windows.replace('posting.async { postChord(t) }', 'postChord(t)')
    windows=windows.replace('Self.posting.async { [self] in', 'do {')
    windows=windows.replace('let now = ContinuousClock.now', 'let now = Audit.browseClock.value')
    windows=windows.replace('VoiceOverSettings.appleScriptEnabled()', 'Audit.readAppleScriptPreference()')
    windows=body(windows,'private static func unavailable()', 'Audit.unavailable.value += 1')
    windows=body(windows,'static func say(_ text:', 'Audit.messages.value.append(text)')
    windows=windows.replace('if owned, connect != 0 { IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), KeySettings.current.insertIsTurnOver ? realCapsOn : false) }',
                            'if owned { Audit.lockStates.value.append(KeySettings.current.insertIsTurnOver ? realCapsOn : false) }')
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
    @MainActor func auditWatchFocus() {
        if let layer { lifecycle.lock.withLock { _ = lifecycle.unsafeValue.session.report(layer.generation, ready: true) } }
        foregroundChanged()
    }
    @MainActor func auditNotifyFocus() { browseFocus.focusChanged() }
    @MainActor func auditReadFocus() { browseFocus.pendingRead?.perform() }
    @MainActor func auditBrowseFocusChanged() { auditNotifyFocus(); auditReadFocus() }
''')
    windows=windows.replace('static var frontApp: FrontApp { foreground.value }', 'static var frontApp: FrontApp { get { foreground.value } set { foreground.value = newValue } }')
    windows=body(windows,'static func sendVoiceOverMessage(_ text:', 'Audit.messages.value.append(text)') if 'static func sendVoiceOverMessage(_ text:' in windows else windows
    windows=windows.replace('DispatchQueue.global(qos: .userInitiated).async { [self] in', 'Audit.pendingAvailability.value.append { [self] in')
    p.joinpath('WindowsKeys.swift').write_text(use_fixture_clock(windows))
    browse_focus=(repo/'Sources/TurnOver/WindowsBrowseFocus.swift').read_text()
    # 10 Dec 2026, the CoExist audit review: replay pids have no kernel notification source.
    # Deliver the notification here. The observer's bounded AX query and the tap's snapshot are production code.
    browse_focus=body(browse_focus,'private func observe(', 'observesBoth = true')
    browse_focus=browse_focus.replace('private func focusChanged()', 'func focusChanged()')
    browse_focus=browse_focus.replace('private var pendingRead:', 'var pendingRead:')
    browse_focus=browse_focus.replace('DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)', 'Audit.focusDelays.value.append(delay)')
    p.joinpath('WindowsBrowseFocus.swift').write_text(browse_focus)
    handler=(repo/'Sources/TurnOver/KeyboardHandler.swift').read_text()
    handler=body(handler,'    init()', '')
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
nonisolated enum Audit {
 struct Delivery: Sendable { var code: Int64; var type: CGEventType; var pid: Int32 }
 struct Target: Equatable, Sendable { var code: Int64; var flags: CGEventFlags; var times: Int = 1 }
 static let deliveries = Locked<[Delivery]>([])
 static let posts = Locked<[Int64]>([])
 static let targets = Locked<[Target]>([])
 static let browseCommands = Locked<[String]>([])
 static let browseClock = Locked(ContinuousClock.now)
 static let appleScriptEnabled = Locked<Bool?>(true)
 static let appleScriptReads = Locked(0)
 static func readAppleScriptPreference() -> Bool? {
  appleScriptReads.value += 1
  return appleScriptEnabled.value
 }
 static let unavailable = Locked(0)
 static let messages = Locked<[String]>([])
 static let focusDelays = Locked<[TimeInterval]>([])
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
 func openSettings() { Audit.commands.value.append("settings") }
}
nonisolated enum InputManager {
 static var isAsleep: Bool { Audit.asleep.value }
 static func isAsleep(bundle: String) -> Bool { Audit.asleep.value }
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
 static func orderedKeySeen() { Audit.orderedTrace.value.append("ack"); Audit.orderedAcknowledgements.value += 1 }
 enum KeyDecision { case taken, passed, deferred, passedAs(Int64) }
 static func askMain(_ g: KeyboardGesture, prepareAfterSwitcher: (@MainActor @Sendable (KeyboardGesture) -> KeyboardGesture)? = nil) -> KeyDecision {
  if prepareAfterSwitcher != nil { Audit.callbacks.value.append("switcher preparation supplied") }
  Audit.calls.value += 1
  Audit.gestureTimes.value.append(g.timestamp)
  if Audit.promptSpaceKey.value == g.keyCode { return .passedAs(49) }
  if g.keyCode == 6 && g.modifiers == [.turnover,.shift] { Audit.asleep.value = false; return .taken }
  if InputManager.passNextKey { InputManager.passNextKey = false; return .passed }
  return Audit.help.value || g.modifiers.contains(.turnover) ? .taken : .passed
 }
 static func mainHasScript(for g: KeyboardGesture) -> Bool? { false }
 @MainActor static func findScript(named: String) -> Script? { nil }
 @MainActor static func findScript(for gesture: KeyboardGesture) -> Script? { nil }
 @MainActor static func queueScript(_ s: Script, gesture: KeyboardGesture) {}
}
nonisolated enum Keypad {
 static let codes = TurnOverCore.Keypad.codes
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
 check(coexistKeys.handle(.keyDown,event(.keyDown,37,flags:.maskControl)) == nil && Audit.posts.value == [37],
       "CoExist Control L is translated into the browser's address-bar command")
 check(coexistKeys.handle(.keyUp,event(.keyUp,37,flags:.maskAlternate)) == nil,
       "CoExist adding Option before release cannot pass the translated L release")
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
check(coexistKeys.handle(.keyDown,event(.keyDown,37,flags:.maskAlternate)) == nil && Audit.posts.value == [12],
      "CoExist Option L still locks when VoiceOver uses the default shortcut")
check(coexistKeys.handle(.keyUp,event(.keyUp,37,flags:.maskAlternate)) == nil,
      "CoExist Lock also consumes its matching release")
Audit.posts.value = []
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
   .init(id:7,attrs:["AXRole":.string("AXButton"),"AXParent":.element(6),"AXReplayReadOnlyAttributes":readOnly])]
  AXReplay.load(AXFixture(app:"Browser",bundle:"test.browser",recorded:"",root:2,application:1,focus:id,nodes:nodes))
 }
 func heading(_ taken: Bool) {
  AXReplay.reads = []
  let before = Audit.posts.value.count
  let down = keys.handle(.keyDown,event(.keyDown,4))
  let up = keys.handle(.keyUp,event(.keyUp,4))
  check((down == nil) == taken && (up == nil) == taken && Audit.posts.value.count == before + (taken ? 1 : 0),
        "CoExist browse snapshot routes the heading press and release")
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
 keys.auditReadFocus(); heading(true)
 focus(5); keys.auditBrowseFocusChanged(); heading(true)
 Audit.focusDelays.value = []
 focus(99); keys.auditBrowseFocusChanged(); heading(true)
 for _ in 0..<4 { keys.auditReadFocus(); heading(true) }
 check(Audit.focusDelays.value == [0, 0.25, 0.5, 1.0], "CoExist retries unknown focus three times with backoff and stops")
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
 keys.stop()
 AXReplay.reads = nil
 AXReplay.unload()
}
for style in ["jaws", "windows"] {
 settings()
 config.general.keyboardStyle = style
 config.general.turnOverKey = "caps"
 KeySettings.refresh()
 WindowsKeyLayer.buildStyleChords()
 let keys = WindowsKeyLayer()
 keys.auditPrepare()
 let vo: CGEventFlags = [.maskControl, .maskAlternate]
 let status = (Int64(119), CGEventFlags.maskShift, nil as Audit.Target?, true, "status bar")
 let rotor = (Int64(98), CGEventFlags(), Audit.Target(code: 32, flags: vo) as Audit.Target?, false, "F7 rotor")
 let vectors: [(Int64, CGEventFlags, Audit.Target?, Bool, String)] = style == "jaws" ? [
  status, rotor,
  (43, [], .init(code: 8, flags: vo), false, "character"),
  (0, .maskShift, .init(code: 97, flags: vo), false, "selection"),
  (45, [], .init(code: 121, flags: vo.union(.maskCommand)), false, "next sentence"),
  (16, [], .init(code: 116, flags: vo.union(.maskCommand)), false, "previous sentence"),
  (45, .maskShift, nil, true, "status bar alias"),
  (96, [], .init(code: 32, flags: vo), false, "links rotor"),
  (97, [], .init(code: 32, flags: vo), false, "headings rotor"),
  (109, [], .init(code: 122, flags: vo, times: 2), false, "application chooser"),
  (103, [], .init(code: 46, flags: vo, times: 2), false, "status menus"),
  (8, [.maskAlternate, .maskShift], .init(code: 8, flags: vo), false, "column header"),
  (15, [.maskAlternate, .maskShift], .init(code: 15, flags: vo), false, "row header"),
  (9, .maskAlternate, nil, true, "braille mode"),
  (7, .maskAlternate, nil, true, "clipboard"),
 ] : [status, rotor, (45, [], nil, false, "menu")]
 for (code, flags, target, unavailable, name) in vectors {
  let label = "CoExist \\(style) \\(name)"
  Audit.targets.value = []; Audit.unavailable.value = 0; Audit.commands.value = []
  keys.auditCapsDown(true)
  check(keys.handle(.keyDown, event(.keyDown, code, flags: flags)) == nil, label + " consumes the press")
  keys.auditCapsDown(false)
  check(keys.handle(.keyDown, event(.keyDown, code, repeatKey: true)) == nil &&
        keys.handle(.keyUp, event(.keyUp, code)) == nil, label + " keeps repeat and release after lifting Caps")
  check(Audit.targets.value == (target.map { [$0] } ?? []) &&
        Audit.unavailable.value == (unavailable ? 1 : 0) &&
        Audit.commands.value == (name == "menu" ? ["menu"] : []), label + " sends only the requested action")
  if flags.contains(.maskAlternate) {
   let down = event(.keyDown, code, flags: flags)
   let up = event(.keyUp, code, flags: flags)
   check(keys.handle(.keyDown, down)?.takeUnretainedValue() === down &&
         keys.handle(.keyUp, up)?.takeUnretainedValue() === up && down.flags == flags,
         label + " leaves a plain Option chord untouched")
  }
 }
 Audit.targets.value = []
 check(keys.handle(.keyDown, event(.keyDown, 15, flags: .maskAlternate)) == nil &&
       keys.handle(.keyUp, event(.keyUp, 15, flags: .maskAlternate)) == nil &&
       Audit.targets.value == [.init(code: 49, flags: .maskCommand)], "CoExist Option+R still opens Spotlight")
 for shiftCode in [Int64(56), 60] {
  Audit.targets.value = []
  let down = event(.flagsChanged, shiftCode, flags: .maskShift)
  let up = event(.flagsChanged, shiftCode)
  check(keys.handle(.flagsChanged, down)?.takeUnretainedValue() === down &&
        keys.handle(.flagsChanged, up)?.takeUnretainedValue() === up && down.flags == .maskShift && up.flags.isEmpty,
        "CoExist passes the physical Shift events unchanged")
  check(Audit.targets.value.isEmpty, "CoExist lone Shift posts no synthetic key")
 }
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
