// SPDX-License-Identifier: GPL-3.0-or-later
// The Windows keyboard style's translations (WINDOWS-MODE.md): Windows keys rewritten, as they are typed, into the
// Mac keys that do the same, matched by position (the PC's Alt is where the Mac's Command is; its Control is the Mac's
// Control). Used by TurnOver's own key layer where TurnOver leads, and, with "NVDA and JAWS keys where VoiceOver reads too", by a small
// layer of its own while VoiceOver leads, so the whole Mac answers to Windows keys (6 Oct 2026).
//
// Never touched: anything with Control and Option together (VoiceOver's keys), anything already with Command (Mac
// shortcuts), and Terminal's keys (Control C and the rest belong to the shell there).
import Foundation
import AppKit
import CoreGraphics
import IOKit
import IOKit.hid
import Carbon
import TurnOverCore
import TurnOverAX

// The remap and the layer run on the key tap's own thread: nothing here is the main actor's.
nonisolated enum WindowsRemap {
    // The application in front, kept up to date from the main thread; read on the key threads.
    struct FrontApp: Sendable {
        var bundle: String = ""
        var pid: Int32 = 0
        var visit: UInt64 = 0
    }
    private static let foreground = Locked(FrontApp())
    static var frontApp: FrontApp { foreground.value }
    static var front: String { frontApp.bundle }
    @MainActor private static var token: NSObjectProtocol?

    @MainActor static func watchFrontApp() {
        guard token == nil else { return }
        @Sendable func set(_ app: NSRunningApplication?) {
            let previous = foreground.value
            let pid = app?.processIdentifier ?? 0
            foreground.value = FrontApp(bundle: app?.bundleIdentifier ?? "", pid: pid,
                                        visit: pid == previous.pid ? previous.visit : previous.visit &+ 1)
            if pid != previous.pid {
                ScriptHandler.frontChanged(to: pid)
                MainActor.assumeIsolated { WindowsKeyLayer.shared.foregroundChanged() }
            }
        }
        set(NSWorkspace.shared.frontmostApplication)
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            set(n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
    }

    static let browsers: Set<String> = ["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.brave.Browser"]
    /// Apps whose grid already takes the Windows keys: Home, End and Control with the arrows or Home go to the row's
    /// start, A1 and the edge of the data, as on a PC. Translated, Control Home became Command Up and went to the top
    /// of the column (Excel, Day 2, 10 Oct 2026). The Control letters (copy, paste) are still translated.
    static let windowsGrid: Set<String> = ["com.microsoft.Excel"]
    static let keepControl: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "co.zeit.hyper", "net.kovidgoyal.kitty"]

    // Key codes.
    static let left: Int64 = 123, right: Int64 = 124, down: Int64 = 125, up: Int64 = 126
    static let home: Int64 = 115, end: Int64 = 119, backspace: Int64 = 51, forwardDelete: Int64 = 117, f4: Int64 = 118
    /// Control with these letters becomes Command with them (copy, cut, paste, select all, undo, save, open, new,
    /// print, find, close, new tab).
    static let commandLetters: Set<Int64> = [8, 7, 9, 0, 6, 1, 31, 45, 35, 3, 13, 17]
    static let letterY: Int64 = 16, letterZ: Int64 = 6, letterQ: Int64 = 12, letterW: Int64 = 13
    static func isF4(_ code: Int64) -> Bool { code == f4 || code == 177 || code == 131 }

    /// 11 Dec 2026: the initial rewrite also supplies the key and flags for repeats and its release.
    static func delivery(code: Int64, flags: CGEventFlags, frontApp: String? = nil) -> WindowsKeyPress.Delivery? {
        let ctrl = flags.contains(.maskControl), opt = flags.contains(.maskAlternate), cmd = flags.contains(.maskCommand)
        if ctrl && opt { return nil }   // VoiceOver's keys
        func set(_ newCode: Int64, add: CGEventFlags, remove: CGEventFlags) -> WindowsKeyPress.Delivery {
            var delivered = flags.subtracting(remove).union(add)
            if [left, right, up, down].contains(newCode) { delivered.insert([.maskSecondaryFn, .maskNumericPad]) }
            return .rewritten(code: newCode, flags: delivered)
        }
        // Alt F4 (Command F4) quits; Control F4 closes the window.
        // F4 as the top row sends it by default: Spotlight (177), or Launchpad (131) on older keyboards (7 Nov 2026).
        let mods = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        if isF4(code), mods == .maskCommand { return set(letterQ, add: [], remove: [.maskSecondaryFn]) }
        if isF4(code), mods == .maskControl { return set(letterW, add: .maskCommand, remove: [.maskControl, .maskSecondaryFn]) }
        if cmd { return nil }   // a Mac shortcut already
        let app = frontApp ?? front
        let terminal = keepControl.contains(app)
        // Home and End: line start and end (Command Left, Right), with Control the document's (Command Up, Down). Not in
        // a browser: Command Left there is Back, and on a page Home and End already go to the top and bottom.
        let grid = windowsGrid.contains(app)
        if (code == home || code == end), !browsers.contains(app), !terminal, !grid {
            return set(code == home ? (ctrl ? up : left) : (ctrl ? down : right), add: .maskCommand, remove: .maskControl)
        }
        guard ctrl, !terminal else { return nil }
        if [left, right, up, down, backspace, forwardDelete].contains(code) { return grid ? nil : set(code, add: .maskAlternate, remove: .maskControl) }
        if commandLetters.contains(code) { return set(code, add: .maskCommand, remove: .maskControl) }
        if code == letterY { return set(letterZ, add: [.maskCommand, .maskShift], remove: .maskControl) }   // redo
        return nil
    }
}

/// NVDA's keys where VoiceOver reads (docs/KEYBOARD-STYLES-PLAN.md step 2, 19 Oct 2026; Windy folded in).
/// In a Windows-family style, wherever VoiceOver is the reader, this layer turns the keys into VoiceOver's: Caps Lock
/// held is the NVDA key, and each NVDA command with a VoiceOver twin is sent as VoiceOver's own chord (NVDA+A is VO-A,
/// NVDA+Tab VO-F4, NVDA+F7 the rotor, and so on); Caps Lock and Space turn browse mode on and off, where NVDA's
/// single letters (H, K, T…) become VoiceOver's Quick Nav finds. The Windows key's chords are on Option (Option E
/// Finder outside text fields), the Windows editing keys are rewritten (Control C to Command C, Home and End), and the
/// lone taps open the menu bar, the Dock and the shortcut menu. VoiceOver does all the reading; words of the layer's
/// own (browse mode, the time) are said through VoiceOver.
///
/// A tap at the head of the HID level, so it sees keys before VoiceOver does (the finding of 16 Oct 2026); chords
/// are posted as a hand presses them, each modifier down in turn: VoiceOver ignored a key carrying the flags alone
/// (Windy, 17 Oct 2026). Caps Lock's presses are read from the HID manager. Two taps change the system's lock state.
/// Where TurnOver reads, TurnOver's own key tap has the keys and this layer is stopped.
nonisolated final class WindowsKeyLayer: @unchecked Sendable {   // callbacks and key state belong to one worker; lifecycle transitions use lifecycle.lock
    static let shared = WindowsKeyLayer()
    private struct Lifecycle {
        var session = KeyboardSessionState()
        var runLoop: CFRunLoop?
    }
    private let lifecycle = Locked(Lifecycle())
    /// What one tap thread set up, torn down by that thread and no other: a stop and a start at once (a style change,
    /// or the layer refreshed on activation) had the old thread's tear-down clear the new thread's tap (issue 53;
    /// KeyboardHandler's Layer did the same for TurnOver's own tap, 8 Oct 2026).
    private final class Layer {
        let generation: UInt64
        var tap: CFMachPort?
        var manager: IOHIDManager?
        var connect: io_connect_t = 0
        var keypadRouter = KeypadEventRouter()
        let laptopKeypadOptIn = Locked(false)
        var lastClock: (time: UInt64, seconds: Bool, visit: UInt64)?
        var keySequence: UInt64 = 0

        init(_ generation: UInt64) { self.generation = generation }
    }
    private var layer: Layer?
    private var tap: CFMachPort? { layer?.tap }
    private var connect: io_connect_t { layer?.connect ?? 0 }
    private var capsDown = false
    private var capsPress = CapsPressState()
    private var capsTaps = CapsTapPair()
    private var realCapsOn = false
    private var capsStateTimestamp: UInt64 = 0
    private var swallowedUps = Set<Int64>()
    private let browseFocus = WindowsBrowseFocus()
    private var nativeToggle = VoiceOverKeyPolicy.NativeToggle()
    private var listReturn = VoiceOverKeyPolicy.ListReturn()
    private var passNext = false
    private var loneCommand = LoneModifier()
    private var loneShift = LoneModifier()
    private var shiftCode: Int64?
    private var loneOption = LoneModifier(), optionCode: Int64 = 0
    private var oneShotKeys = Set<Int64>()
    private var windowsPresses = WindowsKeyPress()

    var isOn: Bool {
        lifecycle.lock.lock()
        defer { lifecycle.lock.unlock() }
        return lifecycle.unsafeValue.session.requested != nil
    }

    private func isRequested(_ generation: UInt64) -> Bool {
        lifecycle.lock.lock()
        defer { lifecycle.lock.unlock() }
        return lifecycle.unsafeValue.session.isRequested(generation)
    }

    @MainActor func start() {
        _ = KeyboardHandler.toggleKeyCode
        InsertHardware.start()
        Self.buildStyleChords()
        WindowsRemap.watchFrontApp()
        lifecycle.lock.lock()
        _ = lifecycle.unsafeValue.session.requestStart()
        let worker = lifecycle.unsafeValue.session.beginWorker()
        lifecycle.lock.unlock()
        if let worker { startWorker(worker) }
        foregroundChanged()
    }

    private func startWorker(_ generation: UInt64) {
        let t = Thread { [self] in
            let rl = CFRunLoopGetCurrent()!   // Core Foundation always creates a run loop for the calling thread.
            lifecycle.lock.lock()
            lifecycle.unsafeValue.runLoop = rl
            lifecycle.lock.unlock()
            let mine = Layer(generation)
            layer = mine
            if isRequested(generation) { setUp(mine) }
            let workerHasTap = mine.tap != nil
            if workerHasTap {
                lifecycle.lock.lock()
                let active = lifecycle.unsafeValue.session.report(generation, ready: true)
                lifecycle.lock.unlock()
                if active {
                    onMain { self.foregroundChanged() }
                    CFRunLoopRun()
                }
            }
            if let tp = mine.tap {
                CGEvent.tapEnable(tap: tp, enable: false)
                CFMachPortInvalidate(tp)
            }
            if let m = mine.manager {
                IOHIDManagerUnscheduleFromRunLoop(m, rl, CFRunLoopMode.defaultMode.rawValue)
                IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            if mine.connect != 0 { IOServiceClose(mine.connect) }
            layer = nil
            capsDown = false; capsPress = CapsPressState(); capsTaps = CapsTapPair()
            nativeToggle = .init()
            listReturn = .init()
            passNext = false
            swallowedUps.removeAll()
            oneShotKeys.removeAll()
            windowsPresses = .init()
            cancelLoneModifiers()
            shiftCode = nil
            lifecycle.lock.lock()
            lifecycle.unsafeValue.runLoop = nil
            lifecycle.unsafeValue.session.finished(generation)
            let next = lifecycle.unsafeValue.session.beginWorker()
            lifecycle.lock.unlock()
            onMain { self.foregroundChanged() }
            if let next { startWorker(next) }
        }
        t.name = "turnover.windowskeys"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func setUp(_ mine: Layer) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        if service != 0 {
            IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &mine.connect)
            IOObjectRelease(service)
        }
        openHID(mine)
        let events: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tp = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            return Unmanaged<WindowsKeyLayer>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.error("NVDA keys where VoiceOver reads: no event tap")
            return
        }
        mine.tap = tp
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tp, 0), .defaultMode)
    }

    @MainActor func stop() {
        browseFocus.end()
        lifecycle.lock.lock()
        lifecycle.unsafeValue.session.requestStop()
        let rl = lifecycle.unsafeValue.runLoop
        lifecycle.lock.unlock()
        guard let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(rl) }
        CFRunLoopWakeUp(rl)
    }

    @MainActor fileprivate func foregroundChanged() {
        let session = lifecycle.value.session
        let style = KeySettings.current.keyboardStyle
        if let generation = session.requested, session.isReady(generation), style.family == .windows {
            browseFocus.watch(WindowsRemap.frontApp)
        } else {
            browseFocus.end()
        }
    }

    private func openHID(_ mine: Layer) {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard] as CFDictionary)
        IOHIDManagerSetInputValueMatching(m, [kIOHIDElementUsagePageKey: kHIDPage_KeyboardOrKeypad, kIOHIDElementUsageKey: kHIDUsage_KeyboardCapsLock] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(m, { context, _, _, value in
            guard let context else { return }
            Unmanaged<WindowsKeyLayer>.fromOpaque(context).takeUnretainedValue().caps(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        mine.manager = m
        if let on = lockState() {
            realCapsOn = CapsInitialState.resolve(systemOn: on)
            if on != realCapsOn { Log.io("keyboard: stale system Caps Lock ignored at startup") }
            capsStateTimestamp = DispatchTime.now().uptimeNanoseconds
        }
    }

    private func caps(_ value: IOHIDValue) {
        guard let layer,
              isRequested(layer.generation) else { return }
        capsChanged(pressed: IOHIDValueGetIntegerValue(value) != 0,
                    timestamp: KeyboardEventTime.quartzNanoseconds(IOHIDValueGetTimeStamp(value)),
                    standalone: CapsTapPair.allowsStandalonePress)
    }

    func capsChanged(pressed: Bool, timestamp: UInt64, standalone: Bool = true) {
        let settings = KeySettings.current
        let edge = pressed != capsPress.down
        if pressed, !capsPress.down, settings.insertIsTurnOver, settings.capsIsTurnOver,
           let snapshot = CapsLockRecovery.current.value,
           snapshot.timestamp > capsStateTimestamp, snapshot.timestamp <= timestamp {
            realCapsOn = snapshot.on
            capsStateTimestamp = snapshot.timestamp
        }
        let owned = capsPress.update(down: pressed, timestamp: timestamp, settings: settings)
        capsDown = pressed && owned
        guard owned else { capsTaps.interrupt(); return }
        capsStateTimestamp = max(capsStateTimestamp, timestamp)
        let toggled = edge && capsTaps.update(pressed: pressed, timestamp: timestamp, standalone: standalone)
        if toggled { realCapsOn.toggle() }
        if edge && !pressed && standalone && !toggled {
            Log.io("keyboard: Caps released without toggle, keeping lock \(realCapsOn ? "on" : "off")")
        }
        setLock(realCapsOn)
        if edge && !pressed { checkCapsRelease() }
        if toggled {
            Log.io("keyboard: double tap requested Caps Lock \(realCapsOn ? "on" : "off")")
            Self.say(realCapsOn ? String(localized: "caps lock on", comment: "Spoken message")
                                : String(localized: "caps lock off", comment: "Spoken message"))
        }
    }

    private func checkCapsRelease() {
        guard let generation = layer?.generation, connect != 0 else { return }
        let request = capsStateTimestamp
        let target = realCapsOn
        CapsRelease.check(wantsOn: target) { [weak self] in
            guard let self, self.isRequested(generation), KeySettings.current.capsIsTurnOver,
                  !IsSecureEventInputEnabled(), self.realCapsOn == target,
                  CapsRelease.needsRetry(request: request, latest: self.capsStateTimestamp,
                                         held: self.capsPress.down, wantsOn: self.realCapsOn,
                                         systemOn: self.lockState(),
                                         hardware: CGEventSource.flagsState(.hidSystemState),
                                         session: CGEventSource.flagsState(.combinedSessionState)) else { return }
            self.setLock(target)
            Log.io("keyboard: corrected late Caps Lock change to \(target ? "on" : "off")")
        }
    }

    private func lockState() -> Bool? {
        guard connect != 0 else { return nil }
        var on = false
        guard IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &on) == KERN_SUCCESS else { return nil }
        return on
    }
    private func setLock(_ on: Bool) {
        guard connect != 0 else { return }
        IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), on)
    }

    // MARK: The keys

    struct Chord: Hashable { let code: Int64; let shift: Bool; let control: Bool }
    struct Target {
        let code: Int64
        let flags: CGEventFlags
        var times: Int = 1

        private var modifiers: CGEventFlags {
            flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
        }

        var endsVoiceOverMenuVisit: Bool {
            // 11 Dec 2026: activating an item or returning the VO cursor to keyboard focus can leave AX focus in place.
            (code == Int64(kVK_Space) && modifiers == WindowsKeyLayer.vo) ||
                (code == Int64(kVK_F4) && modifiers == WindowsKeyLayer.vo.union(.maskShift))
        }

        // 11 Dec 2026: match the destination, so aliases and both readers' key tables share menu ownership.
        var opensVoiceOverMenu: Bool {
            switch modifiers {
            case WindowsKeyLayer.vo:
                switch Int(code) {
                case kVK_ANSI_U, kVK_ANSI_I, kVK_ANSI_M, kVK_ANSI_H, kVK_ANSI_F, kVK_ANSI_V,
                     kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_D:
                    return true
                case kVK_F1, kVK_F2: return times == 2
                default: return false
                }
            case WindowsKeyLayer.vo.union(.maskShift):
                return [kVK_ANSI_M, kVK_ANSI_F, kVK_ANSI_X, kVK_ANSI_O].contains(Int(code))
            case WindowsKeyLayer.vo.union(.maskCommand):
                return code == Int64(kVK_Space)
            default: return false
            }
        }
    }

    private struct VoiceOverDispatch: Sendable {
        let codeForLog: Int64?
        let isRepeat: Bool

        init(code: Int64, isRepeat: Bool) {
            // 11 Dec 2026: secure input may end before the posting queue dispatches this key.
            self.codeForLog = IsSecureEventInputEnabled() ? nil : code
            self.isRepeat = isRepeat
        }
    }
    static let vo: CGEventFlags = [.maskControl, .maskAlternate]

    static let keyCodes: [String: Int64] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
        "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwardDelete": 117,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "home": 115, "end": 119, "pageUp": 116, "pageDown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
    ]
    static func chord(_ s: String) -> Chord? {
        let parts = s.split(separator: "+").map(String.init)
        guard let key = parts.last, let code = keyCodes[key] else { return nil }
        return Chord(code: code, shift: parts.contains("shift"), control: parts.contains("control"))
    }
    static func target(_ s: String, times: Int = 1) -> Target? {
        let parts = s.split(separator: "+").map(String.init)
        guard let key = parts.last, let code = keyCodes[key] else { return nil }
        var f: CGEventFlags = []
        if parts.contains("vo") { f.formUnion(vo) }
        if parts.contains("shift") { f.insert(.maskShift) }
        if parts.contains("command") { f.insert(.maskCommand) }
        if parts.contains("control") { f.insert(.maskControl) }
        if parts.contains("option") { f.insert(.maskAlternate) }
        return Target(code: code, flags: f, times: times)
    }

    /// A JAWS or Narrator table's aliases take the NVDA key's VoiceOver twin or post the plain key.
    /// Reading keys post their arrows from StyleKeymap.voiceOverStandIns. Built on the main thread
    /// as the layer starts (28 Oct 2026: JAWS keys where VoiceOver reads too).
    enum StyleChord { case target(Target), unavailable }
    nonisolated static let styleChords = Locked<[Chord: StyleChord]>([:])
    @MainActor static func buildStyleChords() {
        var d: [Chord: StyleChord] = [:]
        let style = config.general.style
        if style == .jaws || style == .narrator {
            // The layer's names: canonical "delete" is forward delete, "backspace" the key this layer calls delete.
            let names = ["leftArrow": "left", "rightArrow": "right", "upArrow": "up", "downArrow": "down", "enter": "return", "backspace": "delete", "delete": "forwardDelete"]
            func parse(_ id: String) -> Chord? {
                var p = normalizeGestureIdentifier(id)
                guard p.hasPrefix("kb:turnover+") else { return nil }
                p = String(p.dropFirst("kb:turnover+".count))
                let parts = p.split(separator: "+").map { names[String($0)] ?? String($0) }
                // Only Shift and Control are chord modifiers here: an alias with Command or Option would collapse onto
                // another chord (JAWS Shift Page Up, a review, 28 Oct 2026).
                guard !parts.contains("command"), !parts.contains("option") else { return nil }
                return chord(parts.joined(separator: "+"))
            }
            // 11 Dec 2026: an explicit JAWS binding owns its chord even when there is no VoiceOver twin.
            // Without the placeholder, a failed alias or named command can inherit an unrelated NVDA action.
            if style == .jaws {
                for key in StyleKeymap.keys(for: style).keys {
                    if let chord = parse(key) { d[chord] = .unavailable }
                }
            }
            for (k, standIn) in StyleKeymap.voiceOverStandIns(for: style) {
                guard let from = parse(k) else { continue }
                if standIn.hasPrefix("kb:turnover+") {
                    if let to = parse(standIn), let target = chords[to] { d[from] = .target(target) }
                } else {
                    // 10 Dec 2026, the CoExist audit review: JAWS F10 and F11 have VoiceOver commands in the policy.
                    if style == .jaws, k == "kb:turnover+f10" || k == "kb:turnover+f11" { continue }
                    let key = standIn.dropFirst("kb:".count).split(separator: "+").map { names[String($0)] ?? String($0) }.joined(separator: "+")
                    if let target = target(key) { d[from] = .target(target) }
                }
            }
        }
        styleChords.value = d
        if !d.isEmpty { Log.info("NVDA keys where VoiceOver reads: \(d.count) \(style.rawValue) keys added") }
    }
    static let chords: [Chord: Target] = {
        var d: [Chord: Target] = [:]
        for (n, v, times) in StyleKeymap.nvdaChords { if let c = chord(n), let t = target(v, times: times) { d[c] = t } }
        return d
    }()

    /// 11 Dec 2026: these layout bindings come before their ordinary NVDA counterparts.
    private func performNVDAReaderCommand(_ chord: Chord, desktop: Bool, isRepeat: Bool) -> Bool {
        let source = VoiceOverDispatch(code: chord.code, isRepeat: isRepeat)
        let key: String
        switch (chord.code, chord.shift, chord.control) {
        case (4, let shift, false) where WindowsRemap.front == "com.microsoft.Word":
            key = shift ? "vo+command+shift+h" : "vo+command+h"
        case (126, false, false) where desktop: key = "vo+l"
        case (125, false, false) where desktop: key = "vo+a"
        case (126, true, false) where desktop: key = "vo+f6"
        case (123, false, true) where desktop: key = "vo+command+shift+left"
        case (124, false, true) where desktop: key = "vo+command+shift+right"
        case (126, false, true) where desktop: key = "vo+command+shift+up"
        case (125, false, true) where desktop: key = "vo+command+shift+down"
        case (1, true, false) where desktop, (6, true, false):
            // 11 Dec 2026: VoiceOver has no per-app sleep command. Muting the entire reader would
            // also silence apps that have never been put to sleep.
            if !isRepeat { Self.unavailable() }
            return true
        case (126, false, true), (125, false, true):
            performNamedCommand(chord.code == 126 ? "increase rate" : "decrease rate", source: source)
            return true
        case (116, let shift, false) where shift != desktop, (121, let shift, false) where shift != desktop:
            performNamedCommand(chord.code == 116 ? "go up one page" : "go down one page", source: source)
            return true
        case (123, false, false), (124, false, false):
            performNamedCommand(chord.code == 123 ? "read previous character" : "read next character", source: source)
            return true
        case (46, false, false):
            // 11 Dec 2026: the VoiceOver toggle follows its own cursor and mouse preference.
            if !isRepeat { performNamedCommand("toggle voiceover cursor follows mouse on or off", source: source) }
            return true
        case (1, false, false):
            if !isRepeat { performNamedCommand("mute speech toggle", source: source) }
            return true
        case (2, true, false):
            if !isRepeat { performNamedCommand("audio ducking toggle", source: source) }
            return true
        case (33, false, false), (30, false, false):
            let right = chord.code == 30
            if !isRepeat { onMain { NVDAMouse.click(right: right, announce: Self.say) } }
            return true
        case (33, false, true), (30, false, true):
            let right = chord.code == 30
            if !isRepeat { onMain { NVDAMouse.lock(right: right, announce: Self.say) } }
            return true
        default: return false
        }
        if let target = Self.target(key) { post(target, source: source) }
        return true
    }

    private func performNVDAKeypadCommand(_ action: String, source: VoiceOverDispatch, generation: UInt64) {
        let isRepeat = source.isRepeat
        let key: String
        switch action {
        case "run:nvda_reviewPreviousLine": key = "vo+up"
        case "run:nvda_reviewCurrentLine": key = "vo+l"
        case "run:nvda_reviewNextLine": key = "vo+down"
        case "run:nvda_reviewPreviousWord": key = "vo+left"
        case "run:nvda_reviewCurrentWord": key = "vo+w"
        case "run:nvda_reviewNextWord": key = "vo+right"
        case "run:keypad_reviewPreviousCharacter": performNamedCommand("read previous character", source: source); return
        case "run:nvda_reviewCurrentCharacter": key = "vo+c"
        case "run:keypad_reviewNextCharacter": performNamedCommand("read next character", source: source); return
        case "run:nvda_reviewSayAll": key = "vo+a"
        case "run:nvda_reviewTop": key = "vo+home"
        case "run:nvda_reviewBottom": key = "vo+end"
        case "run:nvda_leftClick", "run:nvda_rightClick":
            let right = action == "run:nvda_rightClick"
            if !isRepeat { onMain { NVDAMouse.click(right: right, announce: Self.say) } }
            return
        case "run:nvda_leftLock", "run:nvda_rightLock":
            let right = action == "run:nvda_rightLock"
            if !isRepeat { onMain { NVDAMouse.lock(right: right, announce: Self.say) } }
            return
        case "run:nvda_reportShortcut":
            if !isRepeat { readAXReport(generation: generation, report: WindowsKeyReports.focusedShortcut(pid:)) }
            return
        case "run:reviewCurrent": key = "vo+f3"
        case "run:reviewParent": key = "vo+shift+up"
        // 11 Dec 2026: VoiceOver's item order depends on its current interaction and grouping.
        case "run:reviewPrevious", "run:nvda_previousFlattened": key = "vo+left"
        case "run:reviewNext", "run:nvda_nextFlattened": key = "vo+right"
        case "run:reviewFirstChild": key = "vo+shift+down"
        case "run:reviewToFocus": key = "vo+shift+f4"
        case "run:reviewActivate": key = "vo+space"
        case "run:reportCaretLocation":
            if let target = Self.target("vo+f4", times: 2) { post(target, source: source) }
            return
        case "run:nvda_mouseToNavigator": key = "vo+command+f5"
        case "run:nvda_navigatorToMouse": key = "vo+shift+f5"
        case "run:reviewMoveFocus": key = "vo+command+f4"
        case "run:nvda_reviewLocation": key = "vo+command+f3"
        default:
            if !isRepeat { Self.unavailable() }
            return
        }
        if let target = Self.target(key) { post(target, source: source) }
    }

    /// Browse keys with VO-Command equivalents. Shift goes backwards.
    static let letters: [Int64: Int64] = {
        var d: [Int64: Int64] = [:]
        for (l, t) in [("h", "h"), ("k", "l"), ("l", "x"), ("t", "t"), ("g", "g"), ("f", "j"), ("v", "v"),
                       ("m", "f"), ("q", "q"), ("w", "e")] {
            if let a = keyCodes[l], let b = keyCodes[t] { d[a] = b }
        }
        return d
    }()

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            browseFocus.closedVoiceOverMenu()
            cancelLoneModifiers()
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == KeyboardHandler.marker { return Unmanaged.passUnretained(event) }
        capsTaps.observe(type, event)
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if type == .keyUp, oneShotKeys.remove(code) != nil { return nil }
        if type == .keyDown {
            if isRepeat, oneShotKeys.contains(code) { return nil }
            if !isRepeat {
                oneShotKeys.remove(code)
                layer?.keySequence &+= 1
            }
        }
        // 10 Dec 2026, the CoExist audit: a configured VoiceOver toggle is still the system's key, even on Option L.
        if code == KeyboardHandler.toggleKeyCode,
           nativeToggle.passes(type, isToggle: KeyboardHandler.isVoiceOverToggle(code: code, flags: flags),
                               isRepeat: isRepeat) {
            cancelLoneModifiers()
            return Unmanaged.passUnretained(event)
        }
        if code == Int64(kVK_Return) {
            let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
            let decision = listReturn.route(type, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                            canSelect: MenuAnywhere.hasListReturn && flags.intersection(modifiers).isEmpty)
            if decision != .normal {
                cancelLoneModifiers()
                return decision == .consume ? nil : Unmanaged.passUnretained(event)
            }
        }
        if let continuation = KeypadApplicationDelivery.continuePromptKey(type, event) {
            cancelLoneModifiers()
            return continuation
        }
        if InsertModifier.continueEvent(type, event: event) {
            if type == .keyDown, !isRepeat { layer?.keySequence &-= 1 }
            cancelLoneModifiers()
            return nil
        }
        if let continuation = KeypadApplicationDelivery.continueEvent(owner: ObjectIdentifier(self), type, event) {
            cancelLoneModifiers()
            return continuation
        }
        let result = dispatchEvent(type, event)
        if type == .keyDown,
           let delivered = result?.takeUnretainedValue() {
            let queued = KeypadApplicationDelivery.deliverDown(owner: ObjectIdentifier(self), code: code, flags: flags, event: delivered)
            layer?.keypadRouter.passedToApplication(code: code)
            if queued { return nil }
        }
        if let delivered = result?.takeUnretainedValue(),
           KeypadApplicationDelivery.deferSession(delivered) { return nil }
        return result
    }

    private func dispatchEvent(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard let generation = layer?.generation,
              isRequested(generation) else { return Unmanaged.passUnretained(event) }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            layer?.keypadRouter.reset()
            browseFocus.closedVoiceOverMenu()
            layer?.keySequence &+= 1
            nativeToggle = .init()
            windowsPresses = .init()
            cancelLoneModifiers()
            shiftCode = nil
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == KeyboardHandler.marker { return Unmanaged.passUnretained(event) }
        let settings = KeySettings.current
        guard settings.windowsKeys else {
            layer?.keypadRouter.reset()
            return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if event.flags.contains(.maskAlphaShift), !capsPress.down,
           CapsTypingState.removeUnexpectedLock(type, event: event, ownsCaps: settings.capsIsTurnOver, wantsOn: realCapsOn) {
            setLock(false)
            Log.io("keyboard: corrected an unexpected Caps Lock while typing")
        }
        let flags = event.flags
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        var source: VoiceOverDispatch { VoiceOverDispatch(code: code, isRepeat: isRepeat) }
        if type == .keyDown, realCapsOn, settings.capsIsTurnOver, !capsPress.down,
           !isRepeat, code != 57, !event.flags.contains(.maskAlphaShift), !IsSecureEventInputEnabled() {
            let time = KeyboardEventTime.quartzNanoseconds(event.timestamp)
            if CapsTypingState.released(at: time, after: capsStateTimestamp, flags: event.flags) {
                realCapsOn = false
                capsStateTimestamp = time
                Log.io("keyboard: typing confirmed Caps Lock released")
            }
        }
        if let delivery = windowsPresses.continuation(type, code: code, isRepeat: isRepeat) {
            cancelLoneModifiers()
            delivery.apply(to: event)
            return Unmanaged.passUnretained(event)
        }
        let insertEnabled = settings.insertIsTurnOver
            && !passNext
        var insertSettings = settings
        // 11 Dec 2026: leave VoiceOver's physical keypad-zero chord intact before Insert can acquire it.
        if code == Keypad.zero, flags.contains(Self.vo) { insertSettings.keypadCommands = false }
        let insert = InsertModifier.handle(type, event: event, enabled: insertEnabled, settings: insertSettings)
        if insert.consumed {
            // 11 Dec 2026: a physical Insert down used as the reader modifier is part of the chord.
            if type == .keyDown, !isRepeat { layer?.keySequence &-= 1 }
            cancelLoneModifiers()
            return nil
        }
        let capsModifierDown = capsDown
            && (settings.capsIsTurnOver || capsPress.retainedFallback(settings: settings))
        var readerModifierDown = capsModifierDown
            || insert.held
        if type == .keyDown, code != 111, !settings.insertIsTurnOver || (code != 82 && code != 114) {
            layer?.lastClock = nil
        }
        if let mine = layer {
            // 11 Dec 2026: Desktop opts in by layout. For Laptop, Clear must select commands in this session.
            let reviewKeypad = settings.keyboardStyle == .nvda || settings.keyboardStyle == .jaws
            let laptopClear = reviewKeypad && !settings.desktopLayout && settings.insertIsTurnOver
            let optIn = mine.laptopKeypadOptIn
            let keypadCommands = reviewKeypad && (settings.desktopLayout || (laptopClear && optIn.value))
            switch mine.keypadRouter.route(type, code: code, flags: flags,
                                           isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                           settings: settings, modifierHeld: readerModifierDown, passNext: passNext,
                                           modeOnly: !keypadCommands, preserveVoiceOverModifier: true) {
            case .unhandled: break
            case .consume:
                cancelLoneModifiers()
                return nil
            case .toggleNumbers:
                cancelLoneModifiers()
                onMain { [self] in
                    guard isRequested(generation) else { return }
                    Keypad.toggleWindows(announce: { Self.say($0) })
                    if laptopClear { optIn.value = KeySettings.current.keypadCommands }
                }
                return nil
            case .command(let gesture, let action):
                cancelLoneModifiers()
                let source = VoiceOverDispatch(code: code, isRepeat: gesture.isRepeat)
                if let key = JAWSKeypad.voiceOverKey(for: action),
                   let target = Self.target(key) { post(target, source: source) }
                else if let toCursor = JAWSKeypad.partialLineDirection(for: action) {
                    if !gesture.isRepeat { readPartialLine(toCursor: toCursor, event: event, settings: settings, generation: generation) }
                }
                else { performNVDAKeypadCommand(action, source: source, generation: generation) }
                return nil
            }
        }
        if type == .flagsChanged {
            if code == 57 {
                let timestamp = KeyboardEventTime.quartzNanoseconds(event.timestamp)
                if capsPress.capturesFlags(at: timestamp, settings: settings) { return nil }
                if timestamp >= capsStateTimestamp {
                    realCapsOn = event.flags.contains(.maskAlphaShift)
                    capsStateTimestamp = timestamp
                }
            }   // Caps Lock's own event: the NVDA key
            // 11 Dec 2026: secure input hides the keys between modifier events, so it rules out the lone tap.
            let secure = IsSecureEventInputEnabled()
            let commandKey = code == 55
                || code == 54
            if commandKey {
                if flags.contains(.maskCommand) {
                    let commandAlone = flags.intersection([.maskControl, .maskAlternate, .maskShift]).isEmpty
                        && !readerModifierDown
                    loneCommand.down(alone: commandAlone, secureInput: secure)
                }
                else if loneCommand.up(secureInput: secure) { post(Target(code: Int64(kVK_ANSI_M), flags: Self.vo), source: source) }
                else if loneCommand.setAsideForSecureInput { Log.io("NVDA keys where VoiceOver reads: command released alone with secure input on: not taken") }
            } else { loneCommand.cancel() }
            let optionKey = code == 58
                || code == 61
            if optionKey {
                if flags.contains(.maskAlternate) {
                    let optionAlone = flags.intersection([.maskControl, .maskCommand, .maskShift]).isEmpty
                        && !readerModifierDown
                        && optionCode == 0
                    loneOption.down(alone: optionAlone, secureInput: secure)
                    optionCode = code
                } else {
                    if loneOption.up(secureInput: secure) {
                        post(optionCode == 61 ? Target(code: 46, flags: Self.vo.union(.maskShift)) : Target(code: Int64(kVK_ANSI_D), flags: Self.vo), source: source)
                    } else if loneOption.setAsideForSecureInput {
                        Log.io("NVDA keys where VoiceOver reads: option \(optionCode == 61 ? "right" : "left") released alone with secure input on: not taken")
                    }
                    optionCode = 0
                }
            } else { loneOption.cancel() }
            if code == Int64(kVK_Shift) || code == Int64(kVK_RightShift) {
                if flags.contains(.maskShift) {
                    // 11 Dec 2026: Quartz keeps its aggregate Shift flag until both Shift keys come up.
                    if shiftCode == nil {
                        let alone = flags.intersection([.maskControl, .maskCommand, .maskAlternate]).isEmpty
                            && !readerModifierDown
                        loneShift.down(alone: alone, secureInput: secure)
                        shiftCode = code
                    } else {
                        loneShift.cancel()
                    }
                } else {
                    if shiftCode == code, loneShift.up(secureInput: secure) {
                        post(Target(code: Int64(kVK_Control), flags: []), source: source)
                    }
                    shiftCode = nil
                }
            } else { loneShift.cancel() }
            return Unmanaged.passUnretained(event)
        }
        cancelLoneModifiers()
        if type == .keyUp {
            if swallowedUps.contains(code) { swallowedUps.remove(code); return nil }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        if !isRepeat { swallowedUps.remove(code) }
        let passingNext = passNext && !isRepeat
        if passingNext { passNext = false }
        func nativeVoiceOverPress() -> Unmanaged<CGEvent>? {
            if isRepeat, swallowedUps.contains(code) { return nil }
            if !isRepeat {
                updateVoiceOverMenu(for: Target(code: code, flags: flags), postedByLayer: false)
                windowsPresses.remember(.unchanged, for: code)
            }
            return Unmanaged.passUnretained(event)
        }
        // Control Option may itself be the NVDA key. Resolve it with the same command table as
        // Caps Lock, falling back to the original VoiceOver chord if the layer has no binding.
        let vo = flags.contains(Self.vo)
        if vo {
            guard settings.keyboardStyle == .nvda, settings.controlOptionIsTurnOver,
                  !flags.contains(.maskCommand), !passingNext, !Keypad.codes.contains(code),
                  !browseFocus.passesVoiceOverMenuKey(dismisses: false, renews: false)
            else { return nativeVoiceOverPress() }
            readerModifierDown = true
        }
        let shift = flags.contains(.maskShift), control = !vo && flags.contains(.maskControl)
        let plain = vo || (!flags.contains(.maskCommand) && !flags.contains(.maskAlternate))
        if isRepeat, swallowedUps.contains(code), !readerModifierDown { return nil }
        // 11 Dec 2026: a chooser takes plain typing and navigation, including the key that dismisses it.
        // Keep that entire physical press native even if browsing resumes before its repeat or release.
        if !readerModifierDown, plain || (code == Int64(kVK_Tab) && flags.contains(.maskAlternate)),
           browseFocus.passesVoiceOverMenuKey(dismisses: !isRepeat && [kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(code)),
                                             renews: !isRepeat && plain && !control) {
            if isRepeat, swallowedUps.contains(code) { return nil }
            if !isRepeat { windowsPresses.remember(.unchanged, for: code) }
            return Unmanaged.passUnretained(event)
        }
        if passingNext {
            windowsPresses.remember(.unchanged, for: code)
            return Unmanaged.passUnretained(event)
        }
        if readerModifierDown, control, !shift, flags.contains(.maskCommand), !flags.contains(.maskAlternate),
           (WindowsRemap.left...WindowsRemap.up).contains(code),
           settings.keyboardStyle == .nvda || settings.keyboardStyle == .jaws {
            guard !isRepeat else { return swallowedUps.contains(code) ? nil : Unmanaged.passUnretained(event) }
            oneShotKeys.insert(code)
            switch code {
            case WindowsRemap.right: post(Target(code: 15, flags: Self.vo, times: 2), source: source)
            case WindowsRemap.down: post(Target(code: 8, flags: Self.vo, times: 2), source: source)
            default: Self.unavailable() // No native command starts at the beginning of the whole row or column.
            }
            return nil
        }
        if readerModifierDown, !flags.contains(.maskCommand) {
            var mods: Modifiers = .turnover
            if shift { mods.insert(.shift) }
            if control { mods.insert(.control) }
            if !plain { mods.insert(.option) }
            if let action = VoiceOverKeyPolicy.command(
                style: settings.keyboardStyle, code: code, modifiers: mods, desktop: settings.desktopLayout
            ) {
                if isRepeat {
                    return swallowedUps.contains(code) ? nil : Unmanaged.passUnretained(event)
                }
                // 10 Dec 2026: keep the release and repeats even if the reader modifier lifts first.
                oneShotKeys.insert(code)
                switch action {
                case .settings: onMain { MenuAnywhere.shared.openSettings() }
                case .settingsSection(let section): onMain { MenuAnywhere.shared.openSettings(section) }
                case .profiles: onMain { MenuAnywhere.shared.openProfiles() }
                case .clipboard, .appVersion, .appModule:
                    let front = WindowsRemap.frontApp
                    onMain { [self] in
                        guard isRequested(generation), HandOver.voiceOverReading, front.visit == WindowsRemap.frontApp.visit else { return }
                        switch action {
                        case .clipboard: Self.say(WindowsKeyReports.clipboard(NSPasteboard.general.string(forType: .string)))
                        case .appVersion: Self.say(WindowsKeyReports.version(of: NSRunningApplication(processIdentifier: front.pid)))
                        default: Self.say(WindowsKeyReports.module(for: front.pid))
                        }
                    }
                case .statusBar:
                    readAXReport(generation: generation) { WindowsKeyReports.statusBar(pid: $0) }
                case .focusedShortcut:
                    readAXReport(generation: generation, report: WindowsKeyReports.focusedShortcut(pid:))
                case .partialLine(let toCursor):
                    readPartialLine(toCursor: toCursor, event: event, settings: settings, generation: generation)
                case .time, .timeWithSeconds:
                    let seconds = action == .timeWithSeconds
                    let time = KeyboardEventTime.quartzNanoseconds(event.timestamp)
                    let previous = layer?.lastClock
                    let visit = WindowsRemap.frontApp.visit
                    layer?.lastClock = (time, seconds, visit)
                    onMain { [self] in
                        guard isRequested(generation), HandOver.voiceOverReading, WindowsRemap.frontApp.visit == visit else { return }
                        let repeated = previous.map { $0.seconds == seconds && $0.visit == visit && time >= $0.time
                            && (time - $0.time) / 1_000_000 <= UInt64(max(0, config.keyboard.multiPressTimeoutMs)) } ?? false
                        Self.say(WindowsKeyReports.time(seconds: seconds, repeated: repeated))
                    }
                case .saveSettings, .revertSettings, .reloadPlugins, .markLog:
                    onMain { [self] in
                        guard isRequested(generation), HandOver.voiceOverReading else { return }
                        switch action {
                        case .saveSettings: config.save(); Self.say(String(localized: "Configuration saved", comment: "Spoken message"))
                        case .revertSettings: WindowsKeyReports.revertSettings(); Self.say(String(localized: "Configuration applied", comment: "Spoken message"))
                        case .reloadPlugins:
                            _ = ProfileStore.shared.reload(force: true, quiet: true)
                            Self.say(String(localized: "Plugins reloaded", comment: "Spoken message"))
                        default: Log.markOrCopy(announce: Self.say)
                        }
                    }
                case .passNext:
                    passNext = true
                    Self.say(String(localized: "pass next key through", comment: "Spoken message"))
                case .menu: onMain { MenuAnywhere.shared.open() }
                case .quit: onMain { TurnOverMenu.shared.quit?() }
                case .openLog:
                    onMain { if !Log.openInTextEdit() { Self.say(String(localized: "no log", comment: "Spoken message")) } }
                case .shortcuts: onMain { MenuAnywhere.shared.openShortcuts() }
                case .clickAtPointer(let right): onMain { NVDAMouse.click(right: right, announce: Self.say) }
                case .unavailable: Self.unavailable()
                case .voiceOver(let key, let times):
                    if let target = Self.target(key, times: times) { post(target, source: source) }
                }
                return nil
            }
        }
        if readerModifierDown, !vo, !control, !shift,
           flags.contains(.maskCommand) != flags.contains(.maskAlternate),
           settings.keyboardStyle == .nvda || settings.keyboardStyle == .jaws {
            // 11 Dec 2026: keep owned NVDA chords from editing text or triggering app shortcuts.
            // 11 Dec 2026: office comment and note commands only own the chord in Word and Excel.
            let officeComment = code == 8
                && (WindowsRemap.front == "com.microsoft.Word" || WindowsRemap.front == "com.microsoft.Excel")
            if officeComment || [38, 40, 37, 17, 115, 119].contains(code) {
                guard !isRepeat else { return Unmanaged.passUnretained(event) }
                oneShotKeys.insert(code)
                Self.unavailable()
                return nil
            }
        }
        if readerModifierDown,
           plain {
            swallowedUps.insert(code)
            if !shift && !control && (code == 49 || (settings.keyboardStyle == .jaws && code == 6)) {
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { browseFocus.toggle() }
                return nil
            }
            if code == 49, shift != control {
                if !isRepeat {
                    if shift { browseFocus.toggleLetters() } else { browseFocus.returnToDocument() }
                }
                return nil
            }
            switch (code, shift, control) {
            case (111, false, false):
                let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short
                Self.say(f.string(from: Date()))
                return nil
            case (15, false, false):   // NVDA+R: TurnOver's screen recognition, stepping in for the result (28 Oct 2026)
                DispatchQueue.main.async { MainActor.assumeIsolated { MenuAnywhere.shared.recognize() } }
                return nil
            case (15, true, false) where Edition.isDevBuild:    // NVDA+Shift+R: the screen interface (experimental; developer builds)
                DispatchQueue.main.async { MainActor.assumeIsolated { MenuAnywhere.shared.recognizeInterface() } }
                return nil
            default: break
            }
            let c = Chord(code: code, shift: shift, control: control)
            if let command = Self.styleChords.value[c] {
                switch command {
                case .target(let target): post(target, source: source)
                case .unavailable:
                    if !isRepeat { oneShotKeys.insert(code); Self.unavailable() }
                }
                return nil
            }
            if settings.keyboardStyle == .nvda || settings.keyboardStyle == .jaws,
               performNVDAReaderCommand(c, desktop: settings.desktopLayout, isRepeat: isRepeat) { return nil }
            if let target = Self.chords[c] { post(target, source: source); return nil }
            if vo {
                swallowedUps.remove(code)
                return nativeVoiceOverPress()
            }
            if let code = source.codeForLog {
                Log.io("NVDA keys where VoiceOver reads: key \(code) has no VoiceOver twin")
            }
            if !isRepeat { onMain { Tones.unmappedReaderChord() } }
            return nil
        }
        // 11 Dec 2026: Escape restores a manually suspended document. An editor or sheet still needs its own Escape.
        if code == 53, !isRepeat, !readerModifierDown, plain, !control, !shift,
           browseFocus.returnToDocument(onlyFromFocusMode: true) { oneShotKeys.insert(code); return nil }
        // 11 Dec 2026: move VoiceOver's reading cursor only while this document owns browse navigation.
        if !readerModifierDown, plain, !shift, browseFocus.isBrowsing {
            var target: Target?
            switch (code, control) {
            case (126, false), (125, false), (123, true), (124, true):
                target = Target(code: code, flags: Self.vo)
            case (126, true), (125, true):
                target = Target(code: code == 126 ? 116 : 121, flags: Self.vo.union(.maskShift))
            case (36, false), (76, false), (49, false):
                target = Target(code: 49, flags: Self.vo)
            case (115, true), (119, true):
                target = Target(code: code, flags: Self.vo)
            case (123, false), (124, false), (116, false), (121, false):
                guard !isRepeat || swallowedUps.contains(code) else { return Unmanaged.passUnretained(event) }
                swallowedUps.insert(code)
                if code == 116 || code == 121 {
                    performNamedCommand(code == 116 ? "go up one page" : "go down one page",
                                        source: source, fallback: Target(code: code, flags: []), requiresBrowse: true)
                } else {
                    performNamedCommand(code == 123 ? "read previous character" : "read next character",
                                        source: source, fallback: Target(code: code, flags: []), requiresBrowse: true)
                }
                return nil
            default: break
            }
            if let target {
                guard !isRepeat || swallowedUps.contains(code) else { return Unmanaged.passUnretained(event) }
                swallowedUps.insert(code)
                post(target, source: source)
                return nil
            }
        }
        if browseFocus.takesLetters,
           !readerModifierDown,
           plain,
           !control {
            let navFlags = Self.vo.union(.maskCommand).union(shift ? .maskShift : [])
            if let command = VoiceOverKeyPolicy.browseCommand(code: code, backwards: shift) {
                if isRepeat, !swallowedUps.contains(code) { return Unmanaged.passUnretained(event) }
                switch command {
                case .landmark:
                    swallowedUps.insert(code)
                    post(Target(code: 45, flags: navFlags), source: source)
                case .search(let name, let fallbackKey):
                    if isRepeat { return nil }
                    oneShotKeys.insert(code)
                    performNamedCommand(name, source: source, fallback: Target(code: fallbackKey, flags: navFlags), requiresBrowse: true, requiresLetters: true)
                }
                return nil
            }
            if let target = Self.letters[code] {
                if isRepeat, !swallowedUps.contains(code) { return Unmanaged.passUnretained(event) }
                swallowedUps.insert(code)
                post(Target(code: target, flags: navFlags), source: source)
                return nil
            }
            if code == 35 {
                guard !isRepeat || swallowedUps.contains(code) else { return Unmanaged.passUnretained(event) }
                swallowedUps.insert(code)
                post(Target(code: shift ? 116 : 121, flags: Self.vo.union(.maskShift)), source: source)
                return nil
            }
            // 11 Dec 2026: these are browse commands, but VoiceOver has no search for their exact target.
            if [25, 26, 28, 32, 0, 45, 1, 31, 34, 43].contains(code), !isRepeat {
                oneShotKeys.insert(code)
                Self.unavailable()
                return nil
            }
        }
        if isRepeat, swallowedUps.contains(code) { return nil }
        if !isRepeat, !readerModifierDown {
            if performWindowsSystemKey(code: code, flags: flags, generation: generation) {
                oneShotKeys.insert(code)
                return nil
            }
            if let target = finderAlias(code: code, flags: flags) {
                oneShotKeys.insert(code)
                post(Target(code: target.keyCode, flags: target.flags))
                return nil
            }
        }
        if !isRepeat, !readerModifierDown, let delivery = applicationDelivery(code: code, flags: flags) {
            windowsPresses.remember(delivery, for: code)
            delivery.apply(to: event)
        } else if !isRepeat {
            windowsPresses.remember(.unchanged, for: code)
        }
        return Unmanaged.passUnretained(event)
    }

    private func cancelLoneModifiers() {
        loneCommand.cancel()
        loneOption.cancel()
        loneShift.cancel()
    }

    private func applicationDelivery(code: Int64, flags: CGEventFlags) -> WindowsKeyPress.Delivery? {
        let front = WindowsRemap.frontApp
        if WindowsRemap.browsers.contains(front.bundle) {
            if let target = WindowsApplicationKeys.browserPageTarget(code: code, flags: flags, bundle: front.bundle),
               !IsSecureEventInputEnabled(), browseFocus.allowsApplicationShortcuts(in: front.visit) {
                return target
            }
            if let target = WindowsApplicationKeys.browserTarget(code: code, flags: flags, bundle: front.bundle) {
                return target
            }
        }
        return WindowsRemap.delivery(code: code, flags: flags, frontApp: front.bundle)
    }

    private func performWindowsSystemKey(code: Int64, flags: CGEventFlags, generation: UInt64) -> Bool {
        let identifier = WindowsSystemKeys.identifier(code: code, flags: flags)
        if WindowsSystemKeys.isOptionTypingChord(code: code, flags: flags),
           IsSecureEventInputEnabled() || !browseFocus.allowsApplicationShortcuts(in: WindowsRemap.frontApp.visit) { return false }
        var source: VoiceOverDispatch { VoiceOverDispatch(code: code, isRepeat: false) }
        if let target = WindowsSystemKeys.nativeTarget(for: identifier) {
            post(Target(code: target.keyCode, flags: target.flags))
            return true
        }
        if WindowsSystemKeys.forceQuit.contains(identifier) {
            post(Target(code: Int64(kVK_Escape), flags: [.maskCommand, .maskAlternate]))
            return true
        }
        if WindowsSystemKeys.dock.contains(identifier) {
            // 11 Dec 2026: this preserves VoiceOver's right-Option commander for date and time.
            if identifier == "kb:option+t", optionCode == Int64(kVK_RightOption) { return false }
            post(Target(code: Int64(kVK_ANSI_D), flags: Self.vo), source: source)
            return true
        }
        if WindowsRemap.isF4(code) {
            let mods = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            if mods == .maskCommand {
                let front = WindowsRemap.frontApp
                onMain { [self] in
                    guard isRequested(generation), HandOver.voiceOverReading,
                          WindowsRemap.frontApp.visit == front.visit else { return }
                    GlobalCommands.quitApp(NSRunningApplication(processIdentifier: front.pid), announce: Self.say)
                }
                return true
            }
            if mods == .maskControl {
                post(Target(code: Int64(kVK_ANSI_W), flags: .maskCommand))
                return true
            }
        }
        switch identifier {
        case "kb:option+e", "kb:option+d", "kb:option+i":
            let visit = WindowsRemap.frontApp.visit
            let revision = browseFocus.focusRevision
            onMain { [self] in
                guard isRequested(generation), HandOver.voiceOverReading, !IsSecureEventInputEnabled(),
                      browseFocus.focusRevision == revision, browseFocus.allowsApplicationShortcuts(in: visit) else { return }
                switch identifier {
                case "kb:option+e": GlobalCommands.openHomeFolder()
                case "kb:option+d": GlobalCommands.openDesktopFolder()
                default: GlobalCommands.openSystemSettings()
                }
            }
        case "kb:option+tab": post(Target(code: Int64(kVK_F1), flags: Self.vo, times: 2), source: source)
        case "kb:option+b": post(Target(code: Int64(kVK_ANSI_M), flags: Self.vo, times: 2), source: source)
        case "kb:option+a": post(Target(code: Int64(kVK_ANSI_O), flags: Self.vo.union(.maskShift)), source: source)
        case "kb:option+n": post(Target(code: Int64(kVK_ANSI_O), flags: Self.vo), source: source)
        case "kb:f10": post(Target(code: Int64(kVK_ANSI_M), flags: Self.vo), source: source)
        case WindowsSystemKeys.contextMenu, WindowsSystemKeys.applications:
            post(Target(code: Int64(kVK_ANSI_M), flags: Self.vo.union(.maskShift)), source: source)
        default: return false
        }
        return true
    }

    private func finderAlias(code: Int64, flags: CGEventFlags) -> KeyboardGesture? {
        guard WindowsRemap.front == "com.apple.finder", browseFocus.finderFilesHaveFocus,
              let target = WindowsApplicationKeys.finderTarget(code: code, flags: flags) else { return nil }
        return KeyboardGesture(identifier: "kb:" + target)
    }

    // 11 Dec 2026: read the current application away from the tap and discard reports from a previous visit.
    private static let reportReads = DispatchQueue(label: "turnover.windowskeys.reports")
    private struct PartialLinePress {
        let sequence: UInt64
        let generation: UInt64
        let visit: UInt64
        let focusRevision: UInt64
        let toCursor: Bool
        let time: UInt64
        let editor: AXUIElement
        let selection: CFRange
    }
    // 11 Dec 2026: only reportReads touches this record, and it holds no editor text.
    private var lastPartialLine: PartialLinePress?

    private func readPartialLine(toCursor: Bool, event: CGEvent, settings: KeySettings, generation: UInt64) {
        guard let sequence = layer?.keySequence else { return }
        let time = KeyboardEventTime.quartzNanoseconds(event.timestamp)
        let visit = WindowsRemap.frontApp.visit
        let focusRevision = browseFocus.focusRevision
        readAXReport(generation: generation, cueIfUnavailable: true) { [self] pid in
            let previous = lastPartialLine
            lastPartialLine = nil
            guard visit == WindowsRemap.frontApp.visit, focusRevision == browseFocus.focusRevision,
                  let part = WindowsKeyReports.partialLine(pid: pid, toCursor: toCursor),
                  focusRevision == browseFocus.focusRevision else { return nil }
            lastPartialLine = PartialLinePress(sequence: sequence, generation: generation, visit: visit,
                                               focusRevision: focusRevision, toCursor: toCursor, time: time,
                                               editor: part.editor, selection: part.selection)
            if part.blank { return Phrases.blank }
            guard let previous, previous.generation == generation, previous.visit == visit,
                  previous.focusRevision == focusRevision, previous.toCursor == toCursor,
                  previous.sequence &+ 1 == sequence, time >= previous.time,
                  Double(time - previous.time) / 1_000_000 <= Double(settings.multiPressTimeoutMs),
                  CFEqual(previous.editor, part.editor), previous.selection.location == part.selection.location,
                  previous.selection.length == part.selection.length else { return part.text }
            return Speech.spellingText(part.text, sayCap: settings.sayCapForCapitals)
        }
    }

    private func readAXReport(generation: UInt64, cueIfUnavailable: Bool = false,
                              report: @escaping @Sendable (pid_t) -> String?) {
        let front = WindowsRemap.frontApp
        let valid: @Sendable () -> Bool = { [self] in
            isRequested(generation) && HandOver.voiceOverReading && WindowsRemap.frontApp.visit == front.visit
        }
        let deadline = DispatchTime.now() + .milliseconds(200)
        Self.reportReads.async {
            guard valid(), DispatchTime.now() < deadline else { return }
            let message = AXReadScope.with(while: { valid() && DispatchTime.now() < deadline }) {
                report(front.pid)
            }
            guard valid() else { return }
            if let message, !cueIfUnavailable || !IsSecureEventInputEnabled() { Self.sendVoiceOverMessage(message) }
            else if cueIfUnavailable { Self.unavailable() }
        }
    }

    /// Availability reports belong to this reader generation, not to a later handover.
    @MainActor func sayAvailability(_ text: String, fallback: Bool) {
        guard let generation = lifecycle.value.session.requested else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let settings = KeySettings.current
            guard isRequested(generation), settings.insertIsTurnOver, settings.windowsKeys,
                  settings.capsIsTurnOver == fallback, HandOver.voiceOverReading else { return }
            Self.sendVoiceOverMessage(text)
        }
    }

    /// Words said through VoiceOver, the reader here: its own `output` command, as a bare Apple event.
    private static let announcements = DispatchQueue(label: "turnover.windowskeys.announcements")
    static func say(_ text: String) {
        announcements.async { sendVoiceOverMessage(text) }
    }

    private static func sendVoiceOverMessage(_ text: String) {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.VoiceOver")
        let event = NSAppleEventDescriptor(eventClass: 0x564F4153 /* VOAS */, eventID: 0x6F757470 /* outp */, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: text), forKeyword: AEKeyword(keyDirectObject))
        _ = try? event.sendEvent(options: [.noReply, .neverInteract, .dontRecord], timeout: 1)
    }

    private static let posting = DispatchQueue(label: "turnover.windowskeys.post")
    private static let voiceCommands = DispatchQueue(label: "turnover.voiceover.commands")
    // 10 Dec 2026, the CoExist audit review: the posting queue owns the cache; the tap never reads preferences.
    private var appleScriptPreference: (enabled: Bool, expiresAt: ContinuousClock.Instant)?

    private static func unavailable() {
        onMain { VoiceOverSounds.play("WrapBoundary.aiff") }
    }

    // 10 Dec 2026, the CoExist audit review: AppleScript control gates VoiceOver's commander events.
    // Submit without a reply so VoiceOver cannot delay later chords on the posting queue.
    private func performNamedCommand(_ name: String?, source: VoiceOverDispatch, fallback: Target? = nil,
                                     requiresBrowse: Bool = false, requiresLetters: Bool = false) {
        guard let generation = layer?.generation else { return }
        let front = WindowsRemap.frontApp
        Self.posting.async { [self] in
            let now = ContinuousClock.now
            if appleScriptPreference.map({ $0.expiresAt <= now }) ?? true {
                appleScriptPreference = (VoiceOverSettings.appleScriptEnabled() == true, now.advanced(by: .seconds(1)))
            }
            guard isRequested(generation), (!requiresBrowse || browseFocus.isBrowsing), (!requiresLetters || browseFocus.takesLetters),
                  WindowsRemap.frontApp.visit == front.visit, HandOver.voiceOverReading else { return }
            if appleScriptPreference?.enabled == true, let name { Self.submitBrowseCommand(name, source: source) }
            else if appleScriptPreference?.enabled != true, let fallback {
                updateVoiceOverMenu(for: fallback, postedByLayer: true, in: front.visit)
                Self.postChord(fallback, source: source, fallback: true)
            }
            else { Self.unavailable() }
        }
    }

    private static func commanderEvent(_ name: String, target: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let receiver = NSAppleEventDescriptor.record()
        receiver.setDescriptor(.init(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
        receiver.setDescriptor(.init(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        receiver.setDescriptor(.init(typeCode: 0x636D6D64 /* cmmd */), forKeyword: AEKeyword(keyAEKeyData))
        receiver.setDescriptor(.null(), forKeyword: AEKeyword(keyAEContainer))
        guard let commander = receiver.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else { return nil }
        let event = NSAppleEventDescriptor(eventClass: 0x564F4153 /* VOAS */, eventID: 0x70657243 /* perC */,
                                           targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setAttribute(commander, forKeyword: AEKeyword(keySubjectAttr))
        event.setParam(.init(string: name), forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    static func sendVoiceOverCommand(_ name: String, voice: pid_t, whileCurrent: @escaping @Sendable () -> Bool,
                                     onSuccess: @escaping @MainActor () -> Void,
                                     onFailure: @escaping @MainActor () -> Void) {
        let expires = ContinuousClock.now + .milliseconds(450)
        voiceCommands.async {
            guard whileCurrent() else { return }
            guard ContinuousClock.now < expires else {
                onMain { if whileCurrent() { onFailure() } }
                return
            }
            let target = NSAppleEventDescriptor(processIdentifier: voice)
            if VoiceOverSettings.appleScriptEnabled() != false,
               let event = commanderEvent(name, target: target), whileCurrent(),
               let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: 0.45),
               (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 {
                onMain { if whileCurrent() { onSuccess() } }
                return
            }
            onMain { if whileCurrent() { onFailure() } }
        }
    }

    private static func submitBrowseCommand(_ name: String, source: VoiceOverDispatch) {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.VoiceOver")
        guard let event = commanderEvent(name, target: target) else { unavailable(); return }
        do {
            _ = try event.sendEvent(options: [.noReply, .neverInteract, .dontRecord], timeout: 1)
            Log.nvdaVoiceOverDispatch(physicalCode: source.codeForLog, route: "command", destination: name, isRepeat: source.isRepeat)
        } catch { unavailable() }
    }

    private func updateVoiceOverMenu(for target: Target, postedByLayer: Bool, in visit: UInt64 = WindowsRemap.frontApp.visit) {
        guard target.flags.contains(Self.vo) else { return }
        if target.opensVoiceOverMenu { browseFocus.openedVoiceOverMenu(in: visit) }
        // 11 Dec 2026: a translated VoiceOver command can leave the menu or Dock without changing AX focus.
        else if postedByLayer || target.endsVoiceOverMenuVisit { browseFocus.closedVoiceOverMenu(in: visit) }
    }

    private func post(_ t: Target, source: VoiceOverDispatch? = nil) {
        updateVoiceOverMenu(for: t, postedByLayer: true)
        Self.posting.async { Self.postChord(t, source: source) }
    }

    private static let lastControlTap = Locked<ContinuousClock.Instant?>(nil)

    private static func postChord(_ t: Target, source: VoiceOverDispatch?, fallback: Bool = false) {
        if t.code == Int64(kVK_Control), t.flags.isEmpty {
            // 11 Dec 2026: Dictation can be assigned to double Control. Space synthetic taps on the
            // posting queue, where a backlog cannot bring two taps close together.
            guard !CGEventSource.flagsState(.combinedSessionState).contains(.maskControl) else { return }
            let time = ContinuousClock.now
            let interval = Duration.seconds(max(1, NSEvent.doubleClickInterval))
            if let last = lastControlTap.value, time - last <= interval { return }
            emitChord(t, source: source, fallback: fallback)
            lastControlTap.value = ContinuousClock.now
        } else {
            emitChord(t, source: source, fallback: fallback)
        }
    }

    /// Posted as a hand presses it: each modifier down as its own event, the key, then the modifiers up. VoiceOver
    /// follows the modifier keys themselves; a key carrying the flags alone was not a chord to it (Windy, 17 Oct 2026).
    private static func emitChord(_ t: Target, source: VoiceOverDispatch?, fallback: Bool) {
        let src = CGEventSource(stateID: .hidSystemState)
        let fKeys: Set<Int64> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        let mods: [(CGEventFlags, Int64)] = [(.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55)]
        let held = mods.filter { t.flags.contains($0.0) }
        var flags: CGEventFlags = [.maskNonCoalesced]
        @discardableResult func send(_ code: Int64, _ down: Bool, _ f: CGEventFlags) -> Bool {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: down) else { return false }
            e.flags = f
            e.setIntegerValueField(.eventSourceUserData, value: KeyboardHandler.marker)
            e.post(tap: .cghidEventTap)
            return true
        }
        func logDispatch() {
            guard let source else { return }
            let modifiers: [(CGEventFlags, String)] = [(vo, "vo"), (.maskCommand, "command"), (.maskShift, "shift")]
            var names = modifiers.compactMap { t.flags.contains($0.0) ? $0.1 : nil }
            if !t.flags.contains(vo) {
                if t.flags.contains(.maskControl) { names.append("control") }
                if t.flags.contains(.maskAlternate) { names.append("option") }
            }
            names.append(KeyNames.name(for: t.code))
            let chord = names.joined(separator: "+") + (t.times > 1 ? " x\(t.times)" : "")
            Log.nvdaVoiceOverDispatch(physicalCode: source.codeForLog, route: fallback ? "fallback" : "chord",
                                      destination: chord, isRepeat: source.isRepeat)
        }
        if t.code == Int64(kVK_Control), t.flags.isEmpty {
            // 11 Dec 2026: a Windows Shift tap mirrors VoiceOver's native Control pause/resume gesture.
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(t.code), keyDown: down) else { return }
                event.type = .flagsChanged
                event.flags = down ? [.maskControl, .maskNonCoalesced] : .maskNonCoalesced
                event.setIntegerValueField(.eventSourceUserData, value: KeyboardHandler.marker)
                event.post(tap: .cghidEventTap)
                if down { logDispatch() }
                usleep(8_000)
            }
            return
        }
        for (flag, code) in held { flags.insert(flag); send(code, true, flags); usleep(8_000) }
        var keyFlags = flags
        if fKeys.contains(t.code) { keyFlags.insert(.maskSecondaryFn) }
        if [123, 124, 125, 126, 115, 119, 116, 121].contains(t.code) { keyFlags.insert([.maskSecondaryFn, .maskNumericPad]) }
        var postedKey = false
        for _ in 0..<max(1, t.times) {
            if send(t.code, true, keyFlags) { postedKey = true }
            usleep(8_000); send(t.code, false, keyFlags); usleep(30_000)
        }
        for (flag, code) in held.reversed() { flags.remove(flag); send(code, false, flags); usleep(8_000) }
        if postedKey { logDispatch() }
    }
}
