// SPDX-License-Identifier: GPL-3.0-or-later
// The keyboard handler (NVDA: keyboardHandler + winInputHook), Mac-specific.
//
// Measured 30 Sep 2026 (gate 4): a non-seizing IOHIDManager reports the physical
// Caps Lock down and up even with Karabiner seizing the keyboard; an active
// session tap swallows the key's own flagsChanged events so no app sees caps
// toggle; IOHIDSetModifierLockState keeps the system's caps state where the
// owner left it; a double tap toggles real caps lock.
//
// Every other key down becomes a KeyboardGesture (Caps held = the TurnOver
// modifier) and goes to the input manager on this thread, which answers at
// once: swallow (a script will run, and may re-post the key itself, NVDA's
// gesture.send) or pass through (typing). Re-posted keys carry a marker in the
// event's user data so the tap lets them by.
//
// The tap and the HID manager live on their own thread with their own run loop,
// so a blocked main thread can never delay a keystroke or disable the tap.
import Foundation
import IOKit
import IOKit.hid
import CoreGraphics
import AppKit
import Carbon.HIToolbox
import TurnOverCore

// The tap, HID manager and key state belong to one worker at a time, through teardown. Lifecycle and its run-loop
// reference are read/written only under lifecycle.lock, including setup, stop and replacement. Callbacks are set on
// main before the first worker starts and invoked only on main via onMain; reader state stays there (28 Oct 2026).
nonisolated final class KeyboardHandler: @unchecked Sendable {
    static let marker: Int64 = 0xB05A
    /// Caps Lock held as the TurnOver key, for the trackpad's on and off (read off the keyboard thread).
    static let capsHeld = Locked(CapsPressState())
    /// Keys TurnOver presses for an AI trying a plugin (PluginTry): handled as if typed, not let through like
    /// `marker`; the second also means the TurnOver key is held (Caps Lock is read from the hardware, so a posted
    /// key can't hold it; 14 Oct 2026).
    static let typedMarker: Int64 = 0xB05B
    static let typedTurnOverMarker: Int64 = 0xB05C
    /// Keys sent on in order (ScriptHandler.sendInOrder: the keys held for a field's focus, and keys typed while they are
    /// on their way; 16 Nov 2026, review): counted as they pass the tap, then let through as the key typed would be.
    static let orderedMarker: Int64 = 0xB05D

    var onCapsLockToggled: (@MainActor (Bool) -> Void)?
    var onReadinessChanged: (@MainActor (UInt64, Bool) -> Void)?

    private struct Lifecycle {
        var session = KeyboardSessionState()
        var runLoop: CFRunLoop?
    }
    private let lifecycle = Locked(Lifecycle())
    /// What one keyboard thread set up: torn down by that thread, whatever came after it. (Stopping and starting
    /// again at once, a double toggle, had the old thread's tear-down clear the new thread's tap, 8 Oct 2026.)
    private final class Layer {
        let generation: UInt64
        var manager: IOHIDManager?
        var tap: CFMachPort?
        var connect: io_connect_t = 0
        init(generation: UInt64) { self.generation = generation }
    }
    private var layer: Layer?
    private var manager: IOHIDManager? { layer?.manager }
    private var tap: CFMachPort? { layer?.tap }
    private var connect: io_connect_t { layer?.connect ?? 0 }

    // Tap-thread state.
    var capsDown = false
    var capsPress = CapsPressState()
    nonisolated func cancelLoneModifiers() {
        controlAlone = false
        loneShift.cancel()
        loneOption.cancel()
        loneCommand.cancel()
    }

    var insertForEvent = false
    private var readerModifierDown: Bool {
        (capsDown && capsAllowed(KeySettings.current)) || insertForEvent
    }
    var capsTaps = CapsTapPair()
    var realCapsOn = false
    var capsStateTimestamp: UInt64 = 0
    private var quarantined = Set<Int64>()
    private var windowsPresses = WindowsKeyPress()
    private var nativeToggle = VoiceOverKeyPolicy.NativeToggle()
    // Main publishes only the confirmed VoiceOver speech session. Key pairing belongs to the tap thread.
    let voiceControls = Locked<(app: pid_t, generation: UInt64)?>(nil)
    private var speechControls = VoiceOverKeyPolicy.SpeechControls()
    /// The echo guard, then the stale release (KeyDownGate, 18 Nov 2026).
    private var keyDownGate = KeyDownGate()
    private var controlAlone = false
    private var loneShift = LoneModifier()
    /// Option pressed and released with nothing else, quickly: left Option is the Windows key (the Dock),
    /// right Option the Applications key (Control+Return, the context menu).
    private var loneOption = LoneModifier()
    /// Arrow-key Quick Nav (VoiceOver's): the arrow held, waiting to see whether a second joins it (a chord).
    private var arrowHeld: Int64?
    private var arrowChorded = false
    private var arrowRepeated = false
    /// With Quick Nav off: the bare arrow physically held (passed to the app as usual), so Left and Right pressed
    /// together can turn Quick Nav on, as VoiceOver's do (13 Oct 2026: they turned it off, never on).
    private var arrowDownWhileOff = QuickNavChord()
    /// Bumped on the main thread when the app in front changes; the keyboard thread drops a waiting first arrow
    /// when it sees a new value (15 Nov 2026).
    nonisolated(unsafe) static var frontAppEpoch: Int = 0
    private var chordEpochSeen = 0

    private static let arrowNames: [Int64: String] = [123: "leftArrow", 124: "rightArrow", 125: "downArrow", 126: "upArrow"]
    private var optionCode: Int64 = 0
    /// Keyboard help: the name of a modifier key as it goes down (keyboard thread; spoken on the main thread).
    private var lastModifierNamed: (code: Int64, at: Date) = (0, .distantPast)
    private func announceModifier(code: Int64, flags: CGEventFlags, capsIsTurnOver: Bool) {
        let names: [Int64: (String, CGEventFlags?)] = [
            55: (String(localized: "key.command", defaultValue: "command", comment: "A modifier key's name"), .maskCommand),
            54: (String(localized: "right command", comment: "A modifier key's name"), .maskCommand),
            56: (String(localized: "key.shift", defaultValue: "shift", comment: "A modifier key's name"), .maskShift),
            60: (String(localized: "right shift", comment: "A modifier key's name"), .maskShift),
            58: (String(localized: "key.option", defaultValue: "option", comment: "A modifier key's name"), .maskAlternate),
            61: (String(localized: "right option", comment: "A modifier key's name"), .maskAlternate),
            59: (String(localized: "key.control", defaultValue: "control", comment: "A modifier key's name"), .maskControl),
            62: (String(localized: "right control", comment: "A modifier key's name"), .maskControl),
            63: (String(localized: "function", comment: "The Fn key's name, as keyboard help says it"), .maskSecondaryFn),
            57: (capsIsTurnOver ? String(localized: "caps lock, the TurnOver key", comment: "Keyboard help: Caps Lock as the TurnOver key") : String(localized: "key.capsLock", defaultValue: "caps lock", comment: "A key's name"), nil),
        ]
        guard let (name, mask) = names[code] else { return }
        if let mask, !flags.contains(mask) { return }   // the key going up
        // Caps Lock has no held flag: named once a press, not again as it comes up.
        if Date().timeIntervalSince(lastModifierNamed.at) < 0.35, lastModifierNamed.code == code { return }
        lastModifierNamed = (code, Date())
        onMain { Speech.speakMessage(name) }
    }

    /// Command pressed and released alone: Alt in Windows, the menus.
    private var disabledAt: [Date] = []
    private var lastDisableSpoken = Date.distantPast
    private var loneCommand = LoneModifier()

    @MainActor init() {
        InsertHardware.start()
        KeyboardGesture.poster = { g in KeyboardHandler.post(g) }
        ScriptHandler.deliverLate = { gesture, pid in
            guard !Self.bypass, WindowsRemap.frontApp.pid == pid, !IsSecureEventInputEnabled() else { return }
            KeyboardHandler.post(gesture, destination: pid)
        }
        // Under secure input the tap is not shown the keys TurnOver posts, so the ordered lane would wait its 0.3 s
        // for each one and a key typed meanwhile could go in ahead of it; the key counts as seen at once there
        // (second review, 16 Nov 2026).
        KeyboardGesture.orderedPoster = { g in
            KeyboardHandler.post(g, ordered: true)
            if IsSecureEventInputEnabled() { ScriptHandler.orderedKeySeen() }
        }
        KeyboardGesture.typedPoster = { g in KeyboardHandler.postTyped(g) }
        KeyboardGesture.chordPoster = { codes in KeyboardHandler.postChord(codes) }
        SynthRing.voiceOverControls = { [weak self] command in
            if let command {
                return self?.sendVoiceOverCommand(command, onFailure: SynthRing.announceVoiceOverControls) ?? false
            }
            return Coexist.on && HandOver.voiceOverReading
        }
        KeyboardGesture.turnOverHeld = {
            let settings = KeySettings.current
            if KeyboardHandler.capsHeld.value.modifierHeld(settings: settings) { return true }
            if InsertModifier.snapshot().isHeld { return true }
            let f = CGEventSource.flagsState(.hidSystemState)
            return KeySettings.current.controlOptionIsTurnOver && f.contains(.maskControl) && f.contains(.maskAlternate)
        }
        BrailleInput.postEdit = { KeyboardHandler.postBraille($0, to: $1, valid: $2) }
    }

    @discardableResult
    func start() -> UInt64 {
        lifecycle.lock.lock()
        let request = lifecycle.unsafeValue.session.requestStart()
        let worker = lifecycle.unsafeValue.session.beginWorker()
        lifecycle.lock.unlock()
        if let worker { startWorker(worker) }
        return request
    }

    func isReady(_ generation: UInt64) -> Bool {
        lifecycle.lock.lock(); defer { lifecycle.lock.unlock() }
        return lifecycle.unsafeValue.session.isReady(generation)
    }

    var acceptsNewPromptKeys: Bool {
        guard !Self.bypass, let generation = layer?.generation else { return false }
        return isRequested(generation)
    }

    private func isRequested(_ generation: UInt64) -> Bool {
        lifecycle.lock.lock(); defer { lifecycle.lock.unlock() }
        return lifecycle.unsafeValue.session.isRequested(generation)
    }

    /// Once VoiceOver owns the settings, a shortcut failure should go to the caller
    /// for feedback rather than falling through and changing TurnOver's synthesizer.
    @MainActor func sendVoiceOverCommand(_ command: String, requestCurrent: @escaping @Sendable () -> Bool = { true },
                                             onSuccess: @escaping @MainActor () -> Void = {}, onFailure: @escaping @MainActor () -> Void) -> Bool {
        guard config.speech.useVoiceOver, Coexist.on, NSWorkspace.shared.isVoiceOverEnabled else { return false }
        let voices = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver")
        guard !voices.isEmpty else { return false }
        guard voices.count == 1, let voice = voices.first?.processIdentifier else { onFailure(); return true }
        let generation = lifecycle.lock.withLock { lifecycle.unsafeValue.session.requested }
        guard let generation,
              let app = NSWorkspace.shared.frontmostApplication?.processIdentifier else { onFailure(); return true }
        WindowsKeyLayer.sendVoiceOverCommand(command, voice: voice, whileCurrent: { [weak self] in
            requestCurrent() && self?.isReady(generation) == true && !Self.bypass && KeySettings.current.useVoiceOverSpeech
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == app
                && NSWorkspace.shared.isVoiceOverEnabled
                && NSRunningApplication(processIdentifier: voice)?.bundleIdentifier == "com.apple.VoiceOver"
                && !IsSecureEventInputEnabled() && InputManager.directPid == nil
        }, onSuccess: onSuccess, onFailure: onFailure)
        return true
    }

    private func report(_ generation: UInt64, ready: Bool) {
        lifecycle.lock.lock()
        let accepted = lifecycle.unsafeValue.session.report(generation, ready: ready)
        lifecycle.lock.unlock()
        guard accepted else { return }
        onMain { [self] in onReadinessChanged?(generation, ready) }
    }

    private func startWorker(_ generation: UInt64) {
        let t = Thread { [self] in
            lifecycle.lock.lock()
            lifecycle.unsafeValue.runLoop = CFRunLoopGetCurrent()
            lifecycle.lock.unlock()
            if isRequested(generation) {
                let mine = setUp(generation)
                let ready = mine.tap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
                if ready, isRequested(generation) {
                    // A created tap is insufficient: acknowledge from the run loop once it is serving work.
                    CFRunLoopPerformBlock(CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue) { [self, weak mine] in
                        guard isRequested(generation), let t = mine?.tap else { return }
                        report(generation, ready: CFMachPortIsValid(t) && CGEvent.tapIsEnabled(tap: t))
                    }
                    CFRunLoopRun()
                }
                // An unexpected run-loop exit is also a loss of input, not a successful active reader.
                report(generation, ready: false)
                tearDown(mine)
            }
            lifecycle.lock.lock()
            lifecycle.unsafeValue.runLoop = nil
            lifecycle.unsafeValue.session.finished(generation)
            let next = lifecycle.unsafeValue.session.beginWorker()
            lifecycle.lock.unlock()
            if let next { startWorker(next) }
        }
        t.name = "turnover.keyboard"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        lifecycle.lock.lock()
        lifecycle.unsafeValue.session.requestStop()
        let rl = lifecycle.unsafeValue.runLoop
        lifecycle.lock.unlock()
        Self.capsHeld.value = CapsPressState()
        guard let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        CFRunLoopWakeUp(rl)
        // Keys pass as soon as the request is retired. Replacement waits for actual teardown on the worker,
        // without blocking main or trusting a shared semaphore left over from an earlier stop (28 Oct 2026).
    }

    private func setUp(_ generation: UInt64) -> Layer {
        let mine = Layer(generation: generation)
        layer = mine
        // Nothing carried over from the tap before (a restart after the watchdog): a code still in `quarantined`
        // would swallow the next real key-up, and the app would see a key held down (a code review, 14 Oct 2026).
        quarantined.removeAll(); windowsPresses = WindowsKeyPress(); nativeToggle = .init(); speechControls = .init()
        capsDown = false; capsPress = CapsPressState(); capsTaps = CapsTapPair()
        // A remapped prompt key may owe a release even when the tap restarts.
        KeypadApplicationDelivery.settlePromptKeys()
        arrowDownWhileOff.clear()
        Self.capsHeld.value = CapsPressState(); keypadRouter.reset()
        controlAlone = false; loneShift.cancel(); loneOption.cancel(); loneCommand.cancel()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        if service != 0 {
            let r = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &mine.connect)
            IOObjectRelease(service)
            Log.info("keyboard: IOHIDSystem connection \(r == KERN_SUCCESS ? "open" : "failed \(r)")")
        }
        if let on = lockState() {
            realCapsOn = CapsInitialState.resolve(systemOn: on)
            if on != realCapsOn { Log.io("keyboard: stale system Caps Lock ignored at startup") }
            capsStateTimestamp = DispatchTime.now().uptimeNanoseconds
        }

        openHIDManager(into: mine)

        _ = Self.toggleKeyCode   // the shortcut read from macOS's defaults now, not on the tap's first key
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue | 1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        // Coexisting with VoiceOver: at the head of the HID level, before VoiceOver sees a chord (TapProbe, 16 Oct 2026).
        guard let t = CGEvent.tapCreate(tap: Coexist.on ? .cghidEventTap : .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { proxy, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            return Unmanaged<KeyboardHandler>.fromOpaque(refcon).takeUnretainedValue().tapEvent(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.error("keyboard: could not create the event tap — Accessibility not granted?")
            return mine
        }
        mine.tap = t
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, t, 0), .defaultMode)
        Log.info("keyboard: active session tap up on its own thread")
        HandOver.personToggle.listening(true)   // the person's toggle is heard from now (VoiceOverChangeOrigin, 18 Nov 2026)
        return mine
    }

    /// The physical keyboard watch (Caps Lock as the TurnOver key): needs Input Monitoring.
    private func openHIDManager(into mine: Layer) {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keypad],
        ] as CFArray)
        IOHIDManagerRegisterInputValueCallback(m, { context, _, _, value in
            guard let context else { return }
            Unmanaged<KeyboardHandler>.fromOpaque(context).takeUnretainedValue().hidValue(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let open = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        Log.info("keyboard: IOHIDManagerOpen 0x\(String(UInt32(bitPattern: open), radix: 16)) (0xe00002c5 with delivery is the Karabiner case)")
        mine.manager = m
    }

    /// Input Monitoring granted while the layer was up: open the keyboard watch again, on the keyboard's own thread.
    func reopenKeyboardWatch() {
        lifecycle.lock.lock()
        let rl = lifecycle.unsafeValue.runLoop
        let generation = lifecycle.unsafeValue.session.requested
        lifecycle.lock.unlock()
        guard let rl, let generation else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
            guard isRequested(generation), let mine = layer, mine.generation == generation else { return }
            if let m = mine.manager { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) }
            openHIDManager(into: mine)
        }
        CFRunLoopWakeUp(rl)
    }

    private func tearDown(_ mine: Layer) {
        HandOver.personToggle.listening(false)   // the person's toggle is no longer heard (VoiceOverChangeOrigin)
        finishSleepingInsert(); KeypadApplicationDelivery.finish(owner: ObjectIdentifier(self))
        keypadRouter.reset()
        if let t = mine.tap {
            CGEvent.tapEnable(tap: t, enable: false)
            CFMachPortInvalidate(t)
        }
        mine.tap = nil
        if let m = mine.manager { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) }
        mine.manager = nil
        if mine.connect != 0 { IOServiceClose(mine.connect); mine.connect = 0 }
        if layer === mine { layer = nil }
        Log.info("keyboard: layer down")
    }

    func checkCapsRelease() {
        guard let generation = layer?.generation, connect != 0 else { return }
        let request = capsStateTimestamp
        let target = realCapsOn
        CapsRelease.check(wantsOn: target) { [weak self] in
            guard let self, self.isReady(generation), !Self.bypass, KeySettings.current.capsIsTurnOver,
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
    func setLock(_ on: Bool) {
        guard connect != 0 else { return }
        IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), on)
    }

    private func hidValue(_ value: IOHIDValue) {
        guard let generation = layer?.generation, isReady(generation), !Self.bypass else { return }
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == UInt32(kHIDPage_KeyboardOrKeypad),
              IOHIDElementGetUsage(element) == UInt32(kHIDUsage_KeyboardCapsLock) else { return }
        capsChanged(pressed: IOHIDValueGetIntegerValue(value) != 0,
                    timestamp: KeyboardEventTime.quartzNanoseconds(IOHIDValueGetTimeStamp(value)),
                    standalone: CapsTapPair.allowsStandalonePress)
    }

    /// Set by the watchdog while the main thread is stuck: every key goes through untouched.
    private static let bypassLock = NSLock()
    nonisolated(unsafe) private static var _bypass = false   // under `bypassLock`
    static var bypass: Bool {
        get { bypassLock.lock(); defer { bypassLock.unlock() }; return _bypass }
        set {
            bypassLock.lock()
            _bypass = newValue
            ScriptHandler.bypassChanged(newValue)
            bypassLock.unlock()
        }
    }



    /// VoiceOver's toggle shortcut as macOS has it (Keyboard Shortcuts, Accessibility), read once at launch.
    nonisolated static let voiceOverToggle = HandOver.toggleShortcut()
    nonisolated static func isVoiceOverToggle(code: Int64, flags: CGEventFlags) -> Bool {
        let s = voiceOverToggle
        guard code == Int64(s.keyCode) else { return false }
        let mods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        return flags.intersection(mods) == s.flags.intersection(mods)
    }

    /// Coexisting, a game TurnOver leads in front (Steam's Big Picture): keys that pass go to the game's process alone,
    /// so VoiceOver's own tap never sees them. VoiceOver took the arrows as Quick Nav, found nothing in Big Picture,
    /// landed its cursor in Finder and brought Finder forward: "it slides off the app" (16 Oct 2026).
    nonisolated(unsafe) static var redirectPid: pid_t?
    /// Coexisting: the app TurnOver reads in front. The arrows TurnOver lets through or sends go to it alone while
    /// VoiceOver's Quick Nav may be on, so VoiceOver never takes them: it did, and every list in TurnOver's apps went
    /// dead, VoiceOver's cursor moving silently instead (19 Oct 2026). Arrows only, and never with Command:
    /// Command Tab and the rest stay the system's (keys to the process alone broke Command Tab in a game, 16 Oct 2026).
    nonisolated(unsafe) static var frontPid: pid_t = 0
    nonisolated static func arrowTarget(code: Int64, flags: CGEventFlags) -> pid_t? {
        VoiceOverArrowRouting.target(code: code, flags: flags, coexisting: Coexist.on,
                                     mayBeOn: ArrowQuickNav.voiceOverMayBeOn.value, front: frontPid,
                                     menuOpen: TurnOverMenu.anyOpen.value, focused: API.focusedPid,
                                     appMenuOpen: AXHandler.anyMenuOpen.value)
    }

    func dispatchEvent(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard let generation = layer?.generation, isRequested(generation) else {
            // A stop retires the request before this worker removes its tap. Finish existing sleep
            // streams in that interval without recognizing any new chord (audit, 8 Nov 2026).
            retireSleepingInsert()
            if handleSleepingInsert(type, event, KeySettings.current, allowCapture: false) { return nil }
            return Unmanaged.passUnretained(event)
        }

        if Self.bypass, type != .tapDisabledByTimeout, type != .tapDisabledByUserInput {
            retireSleepingInsert()
            if handleSleepingInsert(type, event, KeySettings.current, allowCapture: false) { return nil }
            keypadRouter.reset()
            if !quarantined.isEmpty { quarantined.removeAll() }   // their key-ups pass now; none must be swallowed later
            return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            retireSleepingInsert()
            keypadRouter.reset()
            windowsPresses = WindowsKeyPress(); nativeToggle = .init(); speechControls = .init()
            Log.warning("keyboard: tap disabled (\(type.rawValue)), re-enabling")
            HandOver.personToggle.listening(true)   // keys while it was off were not heard: listening starts afresh
            arrowDownWhileOff.clear()   // a key-up may have been lost while the tap was off (15 Nov 2026)
            KeypadApplicationDelivery.settlePromptKeys()
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            guard let t = tap, CGEvent.tapIsEnabled(tap: t) else {
                Log.error("keyboard: tap could not be re-enabled; handing input back")
                report(generation, ready: false)
                CFRunLoopStop(CFRunLoopGetCurrent())
                return Unmanaged.passUnretained(event)
            }
            // Three times in ten seconds: say so, once a minute (the team review: a failure that leaves the user
            // without keys is told, not only logged, 8 Oct 2026).
            let now = Date()
            disabledAt = disabledAt.filter { now.timeIntervalSince($0) < 10 } + [now]
            if disabledAt.count >= 3, now.timeIntervalSince(lastDisableSpoken) > 60 {
                lastDisableSpoken = now
                onMain { Speech.speakMessage(String(localized: "The system keeps switching TurnOver's keyboard off; TurnOver turns it back on each time. If keys are being missed, quit and start TurnOver again.", comment: "Spoken message")) }
            }
            return Unmanaged.passUnretained(event)
        }
        // Our own re-posted keys (gesture.send) pass untouched.
        if event.getIntegerValueField(.eventSourceUserData) == Self.marker { return Unmanaged.passUnretained(event) }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if event.flags.contains(.maskAlphaShift), !capsPress.down,
           CapsTypingState.removeUnexpectedLock(type, event: event, ownsCaps: KeySettings.current.capsIsTurnOver, wantsOn: realCapsOn) {
            setLock(false)
            Log.io("keyboard: corrected an unexpected Caps Lock while typing")
        }
        let sourceFlags = event.flags
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if type == .keyUp, Self.arrowNames[code] != nil { arrowDownWhileOff.up(code: code) }
        // Observe native state even when direct-app routing bypasses reader commands.
        if type == .flagsChanged, code == 57 { _ = capsFlags(event, KeySettings.current) }
        // VoiceOver's own on-and-off shortcut goes straight on, never held for TurnOver's decision: held for a main
        // thread that was busy, Option Apostrophe (the maintainer's) reached macOS a second late, or not at all, and
        // VoiceOver seemed not to answer its key (25 Oct 2026). TurnOver has no command on it.
        if code == Self.toggleKeyCode,
           nativeToggle.passes(type, isToggle: Self.isVoiceOverToggle(code: code, flags: sourceFlags), isRepeat: isRepeat) {
            // A modifier pressed with it isn't a modifier pressed alone: no Dock or menu when it is let go.
            controlAlone = false; loneShift.cancel(); loneOption.cancel(); loneCommand.cancel()
            return Unmanaged.passUnretained(event)
        }
        // Let VoiceOver see its own speech chords before Windows remapping, Caps Lock handling or
        // Quick Nav redirects the rotor arrows to the app. Its settings remain VoiceOver's to announce.
        if type == .keyDown || type == .keyUp {
            let canPassNative = {
                KeySettings.current.useVoiceOverSpeech
                    && !self.readerModifierDown && !InputManager.turnOverKeyLocked && !InputManager.isInputHelpActive
                    && !InputManager.isCapturing && !TurnOverMenu.anyOpen.value && !InputManager.passNextKey
                    && InputManager.directPid == nil && Self.redirectPid == nil && !IsSecureEventInputEnabled()
            }
            let enabled = voiceControls.value.map {
                $0.generation == generation && $0.app == Self.frontPid && canPassNative()
            } ?? false
            if speechControls.passes(type, code: code, flags: sourceFlags, isRepeat: isRepeat,
                                    enabled: enabled,
                                    nativeArrowsDuringSetup: Coexist.on && canPassNative() && HandOver.voiceOverReading,
                                    now: ProcessInfo.processInfo.systemUptime) {
                cancelLoneModifiers()
                if type == .keyDown, !isRepeat { quarantined.remove(code) }
                return Unmanaged.passUnretained(event)
            }
        }
        if let delivery = windowsPresses.continuation(type, code: code, isRepeat: isRepeat) {
            cancelLoneModifiers()
            // 11 Dec 2026: a press already delivered to the old app must not repeat into the switcher
            // or its pending destination. Command-Tab still cycles, and the matching release always goes on.
            if type == .keyDown, SwitcherCloseWatcher.isWatching.value,
               !(code == 48 && sourceFlags.contains(.maskCommand)) { return nil }
            if type == .keyUp, Keypad.codes.contains(code) {
                _ = keypadRouter.route(.keyUp, code: code, flags: sourceFlags, isRepeat: false,
                                       settings: KeySettings.current, modifierHeld: false)
            }
            delivery.apply(to: event)
            return passOrRedirect(event, recording: type == .keyDown ? code : nil, flags: sourceFlags)
        }
        // A direct app in front (Command Control Comma, D): every key goes to it alone, before TurnOver's commands and
        // without VoiceOver ever seeing it, as a game wants (18 Oct 2026: "like a direct touch"). Command and
        // its chords stay the system's, so Command Tab, Command Q and Command Control Comma (to leave) still work.
        // Not while TurnOver's layer waits for its letter (D, to leave) or its menu is open.
        if let direct = InputManager.directPid, type == .keyDown || type == .keyUp || type == .flagsChanged,
           !event.flags.contains(.maskCommand), code != 54, code != 55, !InputManager.isCapturing, !TurnOverMenu.anyOpen.value {
            retireSleepingInsert()
            if handleSleepingInsert(type, event, KeySettings.current, allowCapture: false) { return nil }
            keypadRouter.reset()
            return passOrRedirect(event, to: direct, recording: type == .keyDown ? code : nil, flags: sourceFlags)
        }
        let settings = KeySettings.current   // a snapshot: never `config` itself on this thread
        if type == .keyDown, realCapsOn, settings.capsIsTurnOver, !capsPress.down,
           !isRepeat, code != 57, !event.flags.contains(.maskAlphaShift), !IsSecureEventInputEnabled() {
            let time = KeyboardEventTime.quartzNanoseconds(event.timestamp)
            if CapsTypingState.released(at: time, after: capsStateTimestamp, flags: event.flags) {
                realCapsOn = false
                capsStateTimestamp = time
                Log.io("keyboard: typing confirmed Caps Lock released")
            }
        }
        if handleSleepingInsert(type, event, settings) || handleInsert(type, event, settings) {
            controlAlone = false; loneShift.cancel(); loneOption.cancel(); loneCommand.cancel()
            return nil
        }
        if type == .flagsChanged {
            // Keyboard help names a modifier key pressed on its own, as NVDA's input help does: it heard only keys
            // that type or run something (12 Oct 2026: "it isn't reading command, control, option").
            if InputManager.isInputHelpActive { announceModifier(code: code, flags: event.flags, capsIsTurnOver: capsAllowed(settings)) }
            if code == 57 { return capsFlags(event, settings) ? nil : Unmanaged.passUnretained(event) }   // caps lock's own event: nobody sees it while it is the TurnOver key
            // Control pressed and released alone stops speech (NVDA: the control key cancels).
            let ctrl = event.flags.contains(.maskControl)
            if code == 59 || code == 62 {
                if ctrl { controlAlone = true }
                else if controlAlone {
                    // In keyboard help, Control is only named. Mac style: VoiceOver's pause and resume. Windows style:
                    // NVDA's stop (Shift pauses there, below) (12 Oct 2026).
                    controlAlone = false
                    let stop = settings.windowsKeys
                    if !InputManager.isInputHelpActive { onMain { if stop { SayAll.stop(); Speech.cancel(explicit: true) } else { Speech.togglePause() } } }
                }
            } else { controlAlone = false }
            // While secure input is on no key between is heard, so Shift, Command and Option are not pressed alone then
            // (LoneModifier). Control, above, is left as it was: it is all there is to quiet speech then, and left out as
            // well it couldn't, while Chrome held secure input (1 Nov 2026).
            let secure = IsSecureEventInputEnabled()
            // Shift pressed and released alone, Windows style: NVDA's pause and resume.
            if code == 56 || code == 60 {
                if event.flags.contains(.maskShift) {
                    loneShift.down(alone: event.flags.intersection([.maskControl, .maskAlternate, .maskCommand]).isEmpty && !readerModifierDown, secureInput: secure)
                } else {
                    let tapped = loneShift.up(secureInput: secure)
                    if loneShift.setAsideForSecureInput, settings.windowsKeys { Log.io("shift released alone with secure input on: not taken") }
                    if tapped, settings.windowsKeys, !InputManager.isInputHelpActive { onMain { Speech.togglePause() } }
                }
            } else { loneShift.cancel() }
            if code == 55 || code == 54 {
                let others: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]
                if event.flags.contains(.maskCommand) {
                    loneCommand.down(alone: event.flags.intersection(others).isEmpty && !readerModifierDown, secureInput: secure)
                } else {
                    onMain { SwitcherCloseWatcher.commandReleased() }
                    let tapped = loneCommand.up(secureInput: secure)
                    if loneCommand.setAsideForSecureInput, settings.windowsKeys { Log.io("command released alone with secure input on: not taken") }
                    if tapped, settings.windowsKeys {
                        Log.io("command released alone")
                        onMain {
                            guard !TurnOverMenu.shared.isOpen else { return }
                            if InputManager.isInputHelpActive, let s = GlobalCommands.shared.script(named: "openMenus") {
                                InputManager.handleInputHelp(KeyboardGesture(keyCode: 55, modifiers: .command, characters: "", timestamp: 0, isRepeat: false, flags: []), script: s)
                            } else { GlobalCommands.toggleMenus() }
                        }
                    }
                }
            } else { loneCommand.cancel() }
            if code == 58 || code == 61 {
                let others: CGEventFlags = [.maskControl, .maskCommand, .maskShift]
                if event.flags.contains(.maskAlternate) {
                    // Down. (Both Options down at once is not a tap of either.)
                    loneOption.down(alone: event.flags.intersection(others).isEmpty && !readerModifierDown && optionCode == 0, secureInput: secure)
                    optionCode = code
                } else {
                    let tapped = loneOption.up(secureInput: secure)
                    let which = optionCode
                    optionCode = 0
                    Log.io("option \(which == 61 ? "right" : "left") released\(tapped ? " alone" : loneOption.setAsideForSecureInput ? " alone with secure input on: not taken" : "")")
                    if tapped, settings.windowsKeys {
                        let name = which == 61 ? "contextMenu" : "focusDock"
                        let g = KeyboardGesture(keyCode: which, modifiers: .option, characters: "", timestamp: 0, isRepeat: false, flags: [])
                        onMain {
                            guard !TurnOverMenu.shared.isOpen, let s = GlobalCommands.shared.script(named: name) else { return }
                            if InputManager.isInputHelpActive { InputManager.handleInputHelp(g, script: s) } else { ScriptHandler.queueScript(s, gesture: g) }
                        }
                    }
                }
            } else { loneOption.cancel() }
            if !event.flags.contains(.maskAlternate) { optionCode = 0 }
            return Unmanaged.passUnretained(event)
        }
        controlAlone = false; loneShift.cancel(); loneOption.cancel(); loneCommand.cancel()
        if let r = keypad(type, event, code, settings) { return r }
        if let r = quickNavArrow(type, event, code, settings) { return r }
        if type == .keyUp {
            if quarantined.contains(code) { quarantined.remove(code); return nil }
            return passOrRedirect(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        // An echo loop: the same key again within 8 ms, three times running. No hand or key repeat is that fast
        // (macOS's fastest repeat is about 30 ms). On 4 Oct 2026 Left Arrow came back 394 times in a second while
        // VoiceOver was still shutting down after the hand-over (TurnOver's own re-posted key, its marker gone), and
        // the edge sound played for each. Drop the copies: that breaks the loop.
        // Then (18 Nov 2026), only for a press past the guard: a new press of a key whose swallowed release is still
        // awaited means that release was lost (secure input hid it), and the entry would swallow this press's own
        // release. It is dropped, per key, on this thread; if this press is taken too, it is entered again below.
        // Nothing is posted, no other key's entry is touched, and an echo copy never drops one (a review).
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let outcome = keyDownGate.press(code: code, isRepeat: isRepeat, nowNs: nowNs, awaited: &quarantined)
        if outcome == .accepted(droppedStale: true) {
            Log.io("keyboard: a key pressed again whose release was not seen; its old release no longer awaited")
        }
        if case .echo(let first) = outcome {
            if first {
                // Who posted the copy (E18): the process behind the event, and whether TurnOver's marker survived.
                let src = pid_t(event.getIntegerValueField(.eventSourceUnixProcessID))
                let name = NSRunningApplication(processIdentifier: src)?.bundleIdentifier ?? "pid \(src)"
                let state = event.getIntegerValueField(.eventSourceStateID)
                Log.error("keyboard: key \(code) arriving every few milliseconds (an echo loop); dropping the copies. Posted by \(name) (TurnOver is \(getpid())), source state \(state), user data \(event.getIntegerValueField(.eventSourceUserData))")
            }
            return nil
        }
        // 11 Dec 2026: Windows-style Right Option+T uses the same focus check as other Option letters.
        if !settings.windowsKeys, code == 17, optionCode == 61, settings.optionCommander, !readerModifierDown, !InputManager.passNextKey,
           event.flags.intersection([.maskControl, .maskCommand, .maskShift]).isEmpty, event.flags.contains(.maskAlternate) {
            let g = KeyboardGesture(keyCode: code, modifiers: .option, characters: "", timestamp: 0, isRepeat: false, flags: event.flags)
            // Through the user's keys, where right Option T is the time and date unless they gave it something else
            // (UserGestures.defaults). It asked for "vo_dateTime", a name no command has had since, so it did nothing
            // (12 Oct 2026).
            onMain {
                Log.io("input kb:rightoption+t")
                Speech.cancel()   // as every key does: the second press (the date) no longer waits for the time to be said
                switch UserGestures.lookup(g) {
                case .script(let s): ScriptHandler.queueScript(s, gesture: g)
                case .removed: Log.io("right Option T taken away by the user: nothing to do")
                case nil: if let s = ScriptHandler.findScript(named: "dateTime") { ScriptHandler.queueScript(s, gesture: g) }
                }
            }
            quarantined.insert(code)
            return nil
        }
        var mods = Modifiers()
        if event.flags.contains(.maskShift) { mods.insert(.shift) }
        if event.flags.contains(.maskControl) { mods.insert(.control) }
        if event.flags.contains(.maskAlternate) { mods.insert(.option) }
        if event.flags.contains(.maskCommand) { mods.insert(.command) }
        if capsDown && capsAllowed(settings) { mods.insert(.turnover) }
        if insertForEvent { mods.insert(.turnover) }
        if event.getIntegerValueField(.eventSourceUserData) == Self.typedTurnOverMarker { mods.insert(.turnover) }
        // VO-Semicolon locked the TurnOver key: every key is a TurnOver key until it is unlocked (VoiceOver's own).
        if InputManager.turnOverKeyLocked, !mods.contains(.turnover) { mods.insert(.turnover) }
        // VoiceOver's VO keys as the TurnOver key: Control+Option together become it (and are no longer themselves).
        if settings.controlOptionIsTurnOver, mods.contains(.control), mods.contains(.option) {
            mods.remove(.control); mods.remove(.option); mods.insert(.turnover)
        }
        var gestureFlags = event.flags
        if settings.windowsKeys, optionCode == 61, mods == .option {
            gestureFlags.insert(CGEventFlags(rawValue: 0x40))
        }
        let arrival = ScriptHandler.captureArrival()
        var gesture = KeyboardGesture(keyCode: code, modifiers: mods, characters: Self.characters(of: event),
                                      timestamp: KeyboardEventTime.quartzTicks(event.timestamp),
                                      isRepeat: isRepeat, flags: gestureFlags)
        // The Windows style: a Windows key TurnOver has no command of its own for becomes the Mac key that does the
        // same (Control C to Command C, Control Left to Option Left). TurnOver's own bindings (browse mode's Home,
        // Control Home) keep their keys. The key's release is translated to match.
        // The lookup happens once, here, and is handed on; a TurnOver chord is not looked up on this thread at all.
        let passNext = InputManager.passNextKey && !isRepeat
        let windowsOptionTypingChord = settings.windowsKeys && !mods.contains(.turnover) &&
            WindowsSystemKeys.isOptionTypingChord(code: code, flags: sourceFlags)
        if windowsOptionTypingChord, isRepeat, quarantined.contains(code) { return nil }
        let prepareAfterSwitcher = Self.switcherPreparation(settings: settings, modifiers: mods)
        var delivery: WindowsKeyPress.Delivery? =
            passNext || windowsOptionTypingChord ||
            (settings.windowsKeys && mods.contains(.command) && !mods.contains(.turnover)) ? .unchanged : nil
        if !passNext, prepareAfterSwitcher == nil, settings.windowsKeys, !mods.contains(.turnover),
           let mapped = WindowsRemap.delivery(code: code, flags: sourceFlags),
           ScriptHandler.mainHasScript(for: gesture, arrival: arrival) == false {
            delivery = mapped
            mapped.apply(to: event)
            gesture = Self.remappedGesture(gesture, event: event)
        }
        switch ScriptHandler.askMain(gesture, arrival: arrival, prepareAfterSwitcher: prepareAfterSwitcher) {
        case .taken, .deferred:
            quarantined.insert(code)
            return nil
        case .passed:
            if !isRepeat, let delivery { windowsPresses.remember(delivery, for: code) }
            if code == 48, event.flags.contains(.maskCommand) { clearLeftoverModifiers(before: "Command Tab") }
            return passOrRedirect(event, recording: code, flags: sourceFlags)
        case .passedAs(let other):
            return passPromptKey(event, physicalCode: code, as: other)
        }
    }

    /// VoiceOver's arrow-key Quick Nav: while it is on and the arrows are its (ArrowQuickNav.applies), a bare arrow
    /// is held until it is let go, so a second arrow pressed with it makes a chord (Up and Down: the default action,
    /// and so on) instead of two moves. Held keys repeat as moves. nil: not Quick Nav's; otherwise swallowed.
    private func quickNavArrow(_ type: CGEventType, _ event: CGEvent, _ code: Int64, _ settings: KeySettings) -> Unmanaged<CGEvent>?? {
        guard let name = Self.arrowNames[code], type == .keyDown || type == .keyUp else { return nil }
        if type == .keyUp {
            guard code == arrowHeld else { return nil }   // the chord's second arrow is let go through `quarantined`
            arrowHeld = nil
            if !arrowChorded && !arrowRepeated { onMain { ArrowQuickNav.single(name) } }
            return .some(nil)
        }
        let bare = !readerModifierDown && event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]).isEmpty
        // Quick Nav off: arrows go to the app as always; Left and Right together turn Quick Nav on (Mac style).
        if !ArrowQuickNav.applies.value {
            guard bare, !settings.windowsKeys, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return nil }
            if chordEpochSeen != Self.frontAppEpoch { chordEpochSeen = Self.frontAppEpoch; arrowDownWhileOff.clear() }
            switch arrowDownWhileOff.down(code: code) {
            case .chord(let gap):
                quarantined.insert(code)
                onMain { Log.io("input chord leftArrow+rightArrow (Quick Nav off; the first arrow went down \(gap) ms before the second, not yet let go)"); ArrowQuickNav.turnOnFromChord() }
                return .some(nil)
            case .tooSlow(let gap):
                Log.debug("input chord leftArrow+rightArrow rejected (Quick Nav off; \(gap) ms apart, over the \(Int(QuickNavChord.window * 1000)) ms limit)")
                return nil
            case .first:
                return nil
            }
        }
        guard bare else { return nil }
        // Quick Nav's arrows never reach InputManager: an arrow closes Find's prompt here and moves (18 Nov 2026), and
        // stops an opening asked for before it and still queued (19 Nov 2026), by the arrow's time on the gestures' clock.
        FindPrompt.shared.close(because: "a Quick Nav arrow", arrowAt: KeyboardEventTime.quartzTicks(event.timestamp))
        // Nor does it reach InputManager's key time: it ends a pressed link's evidence for Safari's page host (19 Nov 2026).
        onMain { BrowseModeDocument.keyBypassedInputManager() }
        if let first = arrowHeld, first != code, let firstName = Self.arrowNames[first] {
            arrowChorded = true
            quarantined.insert(code)
            onMain { Log.io("input chord \(firstName)+\(name)"); ArrowQuickNav.chord(firstName, name) }
            return .some(nil)
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            guard !arrowChorded else { return .some(nil) }
            arrowRepeated = true
            onMain { ArrowQuickNav.single(name) }
            return .some(nil)
        }
        arrowHeld = code; arrowChorded = false; arrowRepeated = false
        return .some(nil)
    }

    var keypadRouter = KeypadEventRouter()
    private func keypad(_ type: CGEventType, _ event: CGEvent, _ code: Int64, _ s: KeySettings) -> Unmanaged<CGEvent>?? {
        switch keypadRouter.route(type, code: code, flags: event.flags,
                                  isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                  settings: s, modifierHeld: readerModifierDown,
                                  passNext: InputManager.passNextKey, asleep: InputManager.isAsleep(WindowsRemap.frontApp.pid),
                                  capturing: InputManager.isCapturing || TurnOverMenu.anyOpen.value) {
        case .unhandled: return nil
        case .consume: return .some(nil)
        case .toggleNumbers: onMain { Keypad.toggleWindows() }; return .some(nil)
        case .command(let g, let action):
            onMain { BrowseModeDocument.keyBypassedInputManager(); Keypad.run(g, windows: s.windowsKeys, action: action) }
            return .some(nil)
        }

    }
}
