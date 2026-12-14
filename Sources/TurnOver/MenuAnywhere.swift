// SPDX-License-Identifier: GPL-3.0-or-later
// The TurnOver menu from anywhere (a tester, 6 Oct 2026): in an app VoiceOver leads, TurnOver N is VoiceOver's
// (VO-N, notifications), and TurnOver's own keys are not listening, so the menu could not be reached at all, and the
// menu bar item "TurnOver menu" did nothing. Command Control N (a system-wide shortcut, like Command Control T) and
// that menu bar item now open it anywhere: where VoiceOver leads, TurnOver steps in for the menu and hands back to
// VoiceOver when it closes.
import AppKit
import Carbon.HIToolbox
import TurnOverCore

final class MenuAnywhere {
    static let shared = MenuAnywhere()
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    /// Steps the lead over and back (set by TurnOverApp: its LeadWatcher).
    var handOver: ((Bool, @escaping () -> Bool) -> Void)?
    var activation: () -> UInt64? = { nil }
    var cancelTakeover: ((_ generation: UInt64, _ origin: pid_t) -> Void)?
    var shouldLead: ((String) -> Bool)?
    /// Gives the app in front to the other reader, for good (set by TurnOverApp: its LeadWatcher).
    var switchLead: ((Bool?) -> Void)?
    /// Command Control Comma, D: the app in front direct or not (the lead watcher's toggleDirect).
    var toggleDirect: (() -> Void)?
    /// Command Control Comma, A: the three reading modes in turn (LeadWatcher.cycleMode).
    var cycleLeadMode: (() -> Void)?

    var recoverPermissions: () -> Bool = { false }

    func register() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let time = GetEventTime(event)
            DispatchQueue.main.async {
                if (10...12).contains(hk.id), PracticeWindow.expired(time) { return }
                if hk.id == 10 { MenuAnywhere.shared.layer() }
                else if hk.id == 12 { Log.io("input menu key Command Control M (VoiceOver leads)"); MenuAnywhere.shared.open() }
                else if hk.id == 11 { MenuAnywhere.shared.switchDirect() }
                else if hk.id >= 60 { MenuAnywhere.shared.voiceOverListKey(Int(hk.id) - 60) }
                else if hk.id >= 20 { MenuAnywhere.shared.claimedLetter(Int(hk.id) - 20) }
            }
            return noErr
        }, 1, &type, nil, &handler)
        // TurnOver's own keys are one layer (12 Oct 2026): Command Control Comma, then a letter. Command Control
        // with a letter is taken in Apple's own apps (N in Finder, Safari, Terminal, Preview, Xcode; T, R, C, H, I, J, K,
        // M likewise, read from their menus), and "we shouldn't be stepping on toes of other apps". One key is taken.
        let id = EventHotKeyID(signature: OSType(0x544F4D4E), id: 10)
        let r = RegisterEventHotKey(UInt32(kVK_ANSI_Comma), UInt32(cmdKey | controlKey), id, GetApplicationEventTarget(), 0, &ref)
        Log.info("TurnOver layer key Command Control Comma \(r == noErr ? "registered" : "not registered (\(r))")")
        // Keep the direct reader switch beside the layer key. Slash after the layer still lists shortcuts.
        let switchID = EventHotKeyID(signature: OSType(0x544F4D4E), id: 11)
        let r2 = RegisterEventHotKey(UInt32(kVK_ANSI_Slash), UInt32(cmdKey | controlKey), switchID, GetApplicationEventTarget(), 0, &switchRef)
        Log.info("switch reader key Command Control Slash \(r2 == noErr ? "registered" : "not registered (\(r2))")")
    }
    private var switchRef: EventHotKeyRef?
    private var menuRef: EventHotKeyRef?

    /// Command Control M opens the menu where VoiceOver leads too (10 Dec 2026, the owner: "Command Control M doesn't
    /// seem to work at all"). The keymap's turnOverMenu answers it only while TurnOver's key tap is up, and the tap is
    /// down where VoiceOver leads ("keyboard: layer down"). So it is a hot key only while VoiceOver leads, and is let go
    /// while TurnOver leads: the keymap handles it there, and Apple's apps (Command Control M is taken in several, see
    /// the 12 Oct 2026 note above) keep it wherever TurnOver does not need it. Called by TurnOverApp as the lead changes.
    func setMenuKey(voiceOverLeads: Bool) {
        if voiceOverLeads {
            guard menuRef == nil else { return }
            let id = EventHotKeyID(signature: OSType(0x544F4D4E), id: 12)
            let r = RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(cmdKey | controlKey), id, GetApplicationEventTarget(), 0, &menuRef)
            if r != noErr { menuRef = nil }
            Log.info("menu key Command Control M (VoiceOver leads) \(r == noErr ? "registered" : "not registered (\(r))")")
        } else if let ref = menuRef {
            UnregisterEventHotKey(ref); menuRef = nil
            Log.info("menu key Command Control M released (TurnOver leads)")
        }
    }

    /// Command Control Slash: the app in front to the other reader, remembered, as the layer's T does.
    func switchDirect() {
        if PracticeWindow.route(.slash) { return }
        guard !recoverPermissions() else { return }
        let voiceOverReading = !Core.active
        Log.info("switch reader key: \(voiceOverReading ? "VoiceOver was reading: to TurnOver" : "TurnOver was reading: to VoiceOver")")
        switchLead?(voiceOverReading)
    }
    /// The layer's letters: what each does, and whether it opens something that hands back when it closes (a list).
    enum Kind { case run, list }
    /// The layer's letters. Plugin commands (P), write a plugin (W) and the mode (E) left the layer (18 Oct 2026:
    /// "don't matter any more"); the plugin maker is still in the menu.
    static var letters: [String: (spoken: String, kind: Kind, action: @MainActor () -> Void)] {
        let direct = SettingsBridge.simpleReader
        var l: [String: (spoken: String, kind: Kind, action: @MainActor () -> Void)] = [
        "m": (String(localized: "menu", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .list, { TurnOverMenu.shared.open() }),
        "s": (direct ? String(localized: "Apps TurnOver reads", comment: "A letter's command in the TurnOver layer (Command Control Comma)")
                     : String(localized: "settings window", comment: "A letter's command in the TurnOver layer (Command Control Comma)"),
              direct ? .list : .run, { TurnOverMenu.shared.openSettings() }),
        "/": (String(localized: "shortcuts here", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .list, { GlobalCommands.openShortcutsList() }),
        "r": (String(localized: "screen recognition", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .list, { MenuAnywhere.shared.recognize() }),
        "t": (String(localized: "switch reader", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { MenuAnywhere.shared.switchLead?(MenuAnywhere.shared.voiceOverWasReading) }),
        "d": (String(localized: "direct: this app's keys straight to it, TurnOver quiet", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { MenuAnywhere.shared.toggleDirect?() }),
        "a": (String(localized: "all apps: TurnOver in its apps, everywhere, or VoiceOver everywhere", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { MenuAnywhere.shared.cycleLeadMode?() }),
        "w": (String(localized: "request this app", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { HelpImprove.requestFrontApp() }),
        "k": (String(localized: "switch between the available keyboard styles", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { MenuAnywhere.runScript("toggleKeyboardStyle") }),
        "h": (String(localized: "guide", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { TurnOverGuide.open() }),
        "i": (String(localized: "describe image", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { MenuAnywhere.runScript("describeImage") }),
        "c": (String(localized: "copy last spoken", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { MenuAnywhere.runScript("copyLastSpoken") }),
        // G: gesture control (the trackpad) on and off (14 Oct 2026: in the layer as well as by a gesture and the menu).
        "g": (String(localized: "gesture control", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .run, { Trackpad.toggle() }),
        ]
        for (key, style) in MenuLayerKeys.keyboardStyles {
            l[key] = (style.spokenName, .run, { GlobalCommands.setKeyboardStyle(style) })
        }
        // The screen interface (a window's controls from its pixels) is a feature for a whole build, so the layer
        // offers it only in developer builds (29 Oct 2026: "that's not a bug fix, it's a feature").
        if Edition.isDevBuild { l["e"] = (String(localized: "screen interface: the window's controls from its pixels (experimental)", comment: "A letter's command in the TurnOver layer (Command Control Comma)"), .list, { MenuAnywhere.shared.recognizeInterface() }) }
        return l
    }
    /// The letters in the list's order, as said when the layer is pressed twice. Name first, then the key ("menu M"), as the
    /// list says each one (25 Nov 2026); a plugin command's title is said as its plugin wrote it.
    static var letterList: String {
        let names = ["m": String(localized: "menu M", comment: "A letter's command, as the TurnOver layer lists them"), "t": String(localized: "switch reader T", comment: "A letter's command, as the TurnOver layer lists them"), "a": String(localized: "all apps A", comment: "A letter's command, as the TurnOver layer lists them"), "w": String(localized: "request this app W", comment: "A letter's command, as the TurnOver layer lists them"), "j": String(localized: "JAWS keys J", comment: "A letter's command, as the TurnOver layer lists them"),
                     "v": String(localized: "VoiceOver keys V", comment: "A letter's command, as the TurnOver layer lists them"), "n": String(localized: "NVDA keys N", comment: "A letter's command, as the TurnOver layer lists them"),
                     "h": String(localized: "guide H", comment: "A letter's command, as the TurnOver layer lists them"), "i": String(localized: "describe image I", comment: "A letter's command, as the TurnOver layer lists them"), "c": String(localized: "copy last spoken C", comment: "A letter's command, as the TurnOver layer lists them"), "g": String(localized: "gesture control G", comment: "A letter's command, as the TurnOver layer lists them"), "r": String(localized: "recognition R", comment: "A letter's command, as the TurnOver layer lists them"), "e": String(localized: "screen interface E", comment: "A letter's command, as the TurnOver layer lists them"), "d": String(localized: "direct D", comment: "A letter's command, as the TurnOver layer lists them"), "/": String(localized: "shortcuts slash", comment: "A letter's command, as the TurnOver layer lists them")]
        let settings = SettingsBridge.simpleReader
            ? String(localized: "Apps TurnOver reads S", comment: "A letter's command, as the TurnOver layer lists them")
            : String(localized: "settings S", comment: "A letter's command, as the TurnOver layer lists them")
        let own = listOrder.filter { letters[$0] != nil }.compactMap { $0 == "s" ? settings : names[$0] } + PluginCommands.layerCommands(bundle: PluginCommands.frontBundle()).map { "\($0.title) \($0.letter.uppercased())" }
        return String(localized: "\(own.joined(separator: ", ")). Or Down Arrow for a list", comment: "The TurnOver layer's letters, then the list")
    }

    /// Said by whichever reader is talking: where VoiceOver leads, as an accessibility announcement VoiceOver reads
    /// (15 Oct 2026: the layer must work with VoiceOver in front, and VoiceOver should read it).
    static func say(_ text: String, tone: Bool = false) { VoiceOverSpeak.say(text, tone: tone) }

    /// The layer's commands as a list to arrow through, Return running one (15 Oct 2026: never read out in one
    /// go; Up and Down through them, hearing each, and Return on it).
    static var listOrder: [String] { MenuLayerKeys.availableOrder }
    func openLayerList() {
        let items = Self.layerItems()
        if steppedIn, let takeover { handBackOnClose(takeover) }
        TurnOverMenu.shared.openList("TurnOver commands", items: items)
    }

    static func layerItems() -> [MenuItem] {
        listOrder.compactMap { k -> MenuItem? in
            guard let l = Self.letters[k] else { return nil }
            return MenuItem(verbatim: Phrases.commandAndKey(Phrases.sentenceStart(l.spoken), key: k == "/" ? KeyNames.slashName : k.uppercased()), .action { DispatchQueue.main.async { l.action() } })
        } + PluginCommands.layerCommands(bundle: PluginCommands.frontBundle()).map { c in
            MenuItem(verbatim: Phrases.commandAndKey(c.title, key: c.letter.uppercased()), .action { DispatchQueue.main.async { c.run() } })
        }
    }

    static func runScript(_ name: String) {
        guard let s = GlobalCommands.shared.script(named: name) else { Log.warning("layer: no script \(name)"); Speech.speakMessage(String(localized: "not available", comment: "Spoken message")); return }
        ScriptHandler.queueScript(s, gesture: KeyboardGesture(keyCode: 0, modifiers: [], characters: "", timestamp: 0, isRepeat: false, flags: []))
    }

    private var layerTimeout: DispatchWorkItem?
    private var takeover: MenuTakeover?
    private var steppedIn: Bool {
        guard let takeover else { return false }
        return takeover.owns(activation())
    }
    /// Who reads at this moment, as the layer key found it: VoiceOver, unless TurnOver was already leading (switch
    /// reader goes the other way; every path asks this, the code review, 13 Oct 2026).
    var turnOverActive: () -> Bool = { false }
    var voiceOverWasReading: Bool { steppedIn || (Coexist.on ? !turnOverActive() : NSWorkspace.shared.isVoiceOverEnabled) }

    /// Command Control Comma: "TurnOver", then a letter. Where VoiceOver leads, TurnOver steps in for it, and hands back
    /// when the job is done (12 Oct 2026).
    func layer() {
        if PracticeWindow.route(.layer) { return }
        guard !recoverPermissions() else { return }
        Log.io("input layer key Command Control Comma")
        // Coexisting (VoiceOver silenced by the tap where TurnOver reads): the layer as everywhere else, "TurnOver" then a
        // letter (18 Oct 2026: "it's going straight to the menu"); where VoiceOver leads, the letters are claimed
        // for 3 s.
        if Coexist.on {
            if turnOverActive() { listen(); return }
            Log.info("layer key where VoiceOver leads: the letters claimed for 3 s")
            startClaimedLayer()
            return
        }
        if Core.active { listen(); return }
        // Where VoiceOver leads, TurnOver's keys aren't listening yet, and stepping in takes a moment: a letter pressed
        // at once went to the app (Calculator, 12 Oct 2026). So the layer's letters are claimed for three seconds
        // straight away, as hot keys of their own; the chosen one steps in, runs and hands back.
        Log.info("layer key where VoiceOver leads: the letters claimed for 3 s")
        startClaimedLayer()
    }

    /// Announces and claims, but only when there is a front app to claim for; otherwise says "cancelled" and nothing
    /// else (10 Dec 2026: "TurnOver" was announced and then no letter could ever be taken).
    private func startClaimedLayer() {
        guard NSWorkspace.shared.frontmostApplication != nil else {
            Log.io("layer: no front app, nothing to claim")
            Self.say(String(localized: "cancelled", comment: "Spoken message"))
            return
        }
        announceClaimedLayer()
        claimLetters()
    }

    private func announceClaimedLayer() {
        // 14 Nov 2026: the ordinary tone obeys TurnOver's sound-set preference and can be silent while
        // VoiceOver leads. The system cue confirms the three-second letter claim without taking speech.
        NSSound.beep()
        Self.say("TurnOver")
    }

    /// The keys claimed while VoiceOver leads: the layer's letters, and Escape.
    private static let claimable: [(code: Int, key: String)] = [
        (kVK_ANSI_N, "n"), (kVK_ANSI_S, "s"), (kVK_ANSI_Slash, "/"), (kVK_ANSI_M, "m"), (kVK_ANSI_A, "a"), (kVK_ANSI_R, "r"), (kVK_ANSI_T, "t"), (kVK_ANSI_D, "d"),
        (kVK_ANSI_W, "w"), (kVK_ANSI_K, "k"), (kVK_ANSI_J, "j"), (kVK_ANSI_H, "h"), (kVK_ANSI_I, "i"), (kVK_ANSI_C, "c"), (kVK_ANSI_V, "v"),
        (kVK_ANSI_G, "g"), (kVK_DownArrow, "list"), (kVK_UpArrow, "list"), (kVK_Escape, "escape"),
    ] + (Edition.isDevBuild ? [(kVK_ANSI_E, "e")] : [])  // E (screen interface) exists only in a developer build (10 Dec 2026)
    private var letterClaim: MenuLayerClaim?
    private var claimed: [EventHotKeyRef?] = []
    private var claimTimeout: DispatchWorkItem?

    private func claimLetters() {
        releaseLetters()
        releaseVOList()
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        letterClaim = MenuLayerClaim(pid: pid, keys: Set(Self.claimable.map(\.key)))
        // At the head of the HID level, ahead of VoiceOver: with VoiceOver's Quick Nav on, the hot keys below lost the
        // letters to it, and T went to VoiceOver as "next table" (18 Oct 2026: "the keys were passing through
        // to voiceover"). The hot keys stay as the fallback where the tap can't be made.
        startClaimTap()
        for (i, k) in Self.claimable.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x544F4D4E), id: UInt32(20 + i))
            if RegisterEventHotKey(UInt32(k.code), 0, id, GetApplicationEventTarget(), 0, &ref) == noErr { claimed.append(ref) }
        }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.letterClaim != nil else { return }
            self.releaseLetters()
            Log.io("layer: no letter in time (VoiceOver leads)")
            Self.say(String(localized: "cancelled", comment: "Spoken message"))
        }
        claimTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func releaseLetters() {
        claimTimeout?.cancel()
        letterClaim = nil
        for r in claimed { if let r { UnregisterEventHotKey(r) } }
        claimed.removeAll()
        stopClaimTap()
    }

    func frontAppChanged(to pid: pid_t) {
        if letterClaim?.isForApp(pid) == false { releaseLetters() }
        if listClaim?.isForApp(pid) == false { releaseVOList() }
    }

    // MARK: The claim's own tap

    private var claimTap: CFMachPort?
    private var claimSource: CFRunLoopSource?
    /// The claimed key whose key up is swallowed too (VoiceOver would otherwise see a lone key up).
    fileprivate var swallowUp: Int64?

    private func startClaimTap() {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                          callback: { _, type, event, _ in
            // On the main run loop: the layer decides there; the event itself never leaves this thread.
            let code = event.getIntegerValueField(.keyboardEventKeycode), flags = event.flags
            let swallow = MainActor.assumeIsolated { MenuAnywhere.shared.claimTapTakes(type: type, code: code, flags: flags) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }, userInfo: nil) else { Log.io("layer: the claim's tap couldn't be made; hot keys only"); return }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        claimTap = tap; claimSource = source
    }

    private func stopClaimTap() {
        if let tap = claimTap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source = claimSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        claimTap = nil; claimSource = nil
    }

    /// The claim's tap: true takes the key (a claimable key with no modifier but Shift, and its key up) for the layer,
    /// away from VoiceOver and the app; anything else passes.
    fileprivate func claimTapTakes(type: CGEventType, code: Int64, flags: CGEventFlags) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap = claimTap { CGEvent.tapEnable(tap: tap, enable: true) }; return false }
        if type == .keyUp, swallowUp == code { swallowUp = nil; return true }
        guard type == .keyDown, flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty,
              let i = Self.claimable.firstIndex(where: { Int64($0.code) == code }),
              let claim = letterClaim, claim.isForApp(NSWorkspace.shared.frontmostApplication?.processIdentifier) else { return false }
        swallowUp = code
        DispatchQueue.main.async {
            guard self.letterClaim == claim else { return }
            self.claimedLetter(i)
        }
        return true
    }

    func claimedLetter(_ i: Int) {
        guard let claim = letterClaim else { return }
        releaseLetters()
        guard claim.isForApp(NSWorkspace.shared.frontmostApplication?.processIdentifier) else {
            Log.io("layer: cancelled (the front app changed)")
            Self.say(String(localized: "cancelled", comment: "Spoken message"))
            return
        }
        guard Self.claimable.indices.contains(i) else { return }
        let key = Self.claimable[i].key
        // Up or Down: the commands as a list VoiceOver reads, item by item (15 Oct 2026: VoiceOver stays on
        // and reads the layer; TurnOver steps in only for what's chosen).
        if key == "list" { voiceOverList(for: claim); return }
        guard key != "escape", let l = Self.letters[key] else { Log.io("layer: cancelled (VoiceOver leads)"); Self.say(String(localized: "cancelled", comment: "Spoken message")); return }
        runClaimed(key, l)
    }

    /// A letter chosen while VoiceOver leads. Some commands can run without taking the lead.
    private func runClaimed(_ key: String, _ l: (spoken: String, kind: Kind, action: @MainActor () -> Void)) {
        // Switch reader where VoiceOver is reading: TurnOver takes this app, no stepping in and handing back (that
        // read the list, not who was talking, and gave the app to VoiceOver;).
        if key == "t" { Log.io("layer: t → switch reader (VoiceOver was reading: to TurnOver)"); switchLead?(true); return }
        if key == "a" { Log.io("layer: a → the next reading mode"); cycleLeadMode?(); return }
        // 11 Dec 2026: a request only needs the app's name and the browser. Keep VoiceOver reading during the search.
        if key == "w" { l.action(); return }
        // The keyboard style changes without stepping in: stepping in read the window first and buried the style's
        // name under it ("wasn't properly reading the switching", the owner, 28 Oct 2026). VoiceOver says the new style.
        if let style = MenuLayerKeys.keyboardStyles[key] {
            Self.say(GlobalCommands.setKeyboardStyle(style, quietly: true))
            return
        }
        if key == "k" {
            Log.io("layer: k → keyboard style (VoiceOver leads: no stepping in)")
            Self.say(GlobalCommands.toggleKeyboardStyle(quietly: true))
            return
        }
        Log.io("layer: \(key) → \(l.spoken) (VoiceOver leads: stepping in)")
        stepIn(for: l.kind, action: l.action)
    }

    // MARK: The list VoiceOver reads (VoiceOver leads)

    private var listClaim: MenuLayerClaim?
    private var voList: [String] = []
    private var voIndex = 0
    private var voKeys: [EventHotKeyRef?] = []
    private var voTimeout: DispatchWorkItem?
    // 10 Dec 2026, the CoExist audit: Finder's Windows Return translation runs before Carbon hot keys.
    nonisolated private static let listReturnRegistered = Locked(false)
    nonisolated static var hasListReturn: Bool { listReturnRegistered.value }

    /// The commands as a list read by VoiceOver: Up and Down move, Return runs, Escape cancels; the keys are claimed
    /// as hot keys for the list's life (20 s from the last key).
    private func voiceOverList(for claim: MenuLayerClaim) {
        releaseVOList()
        // 10 Dec 2026: the spoken shortcut must be a letter the VoiceOver layer can take.
        let letters = Self.letters
        voList = claim.listedKeys(in: Self.listOrder).filter { letters[$0] != nil }
        guard !voList.isEmpty else { return }
        listClaim = claim
        voIndex = 0
        for (i, code) in [kVK_UpArrow, kVK_DownArrow, kVK_Return, kVK_Escape].enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x544F4D4E), id: UInt32(60 + i))
            if RegisterEventHotKey(UInt32(code), 0, id, GetApplicationEventTarget(), 0, &ref) == noErr {
                voKeys.append(ref)
                if code == kVK_Return { Self.listReturnRegistered.value = true }
            }
        }
        Log.io("layer: the commands as a list VoiceOver reads")
        Self.say(String(localized: "TurnOver commands, \(String(voList.count)).", comment: "The TurnOver layer as a list: how many") + " " + voItemText())
        voTouch()
    }

    private func voItemText() -> String {
        guard voList.indices.contains(voIndex), let l = Self.letters[voList[voIndex]] else { return "" }
        let k = voList[voIndex]
        return "\(Phrases.commandAndKey(Phrases.sentenceStart(l.spoken), key: k == "/" ? KeyNames.slashName : k.uppercased())), \(Phrases.position(voIndex + 1, of: voList.count))"
    }

    private func voTouch() {
        voTimeout?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.voKeys.isEmpty else { return }
            self.releaseVOList(); Log.io("layer: the list timed out (VoiceOver leads)"); Self.say(String(localized: "cancelled", comment: "Spoken message"))
        }
        voTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
    }

    private func releaseVOList() {
        voTimeout?.cancel()
        listClaim = nil
        for r in voKeys { if let r { UnregisterEventHotKey(r) } }
        voKeys.removeAll()
        Self.listReturnRegistered.value = false
    }

    func voiceOverListKey(_ i: Int) {
        guard let claim = listClaim, !voKeys.isEmpty else { return }
        guard claim.isForApp(NSWorkspace.shared.frontmostApplication?.processIdentifier) else {
            releaseVOList()
            Log.io("layer: the list cancelled (the front app changed)")
            Self.say(String(localized: "cancelled", comment: "Spoken message"))
            return
        }
        switch i {
        case 0: voIndex = max(0, voIndex - 1); Self.say(voItemText()); voTouch()
        case 1: voIndex = min(voList.count - 1, voIndex + 1); Self.say(voItemText()); voTouch()
        case 2:
            releaseVOList()
            guard voList.indices.contains(voIndex), let l = Self.letters[voList[voIndex]] else { return }
            runClaimed(voList[voIndex], l)
        default: releaseVOList(); Self.say(String(localized: "cancelled", comment: "Spoken message"))
        }
    }

    private func listen(again: Bool = false) {
        Speech.cancel()
        Speech.speakMessage(again ? "TurnOver: " + Self.letterList : "TurnOver")
        InputManager.captureNext = { [weak self] g in self?.letter(g) }
        layerTimeout?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, InputManager.captureNext != nil else { return }
            InputManager.captureNext = nil
            Log.io("layer: no letter in time")
            Speech.speakMessage(String(localized: "cancelled", comment: "Spoken message"))
            if self.steppedIn { self.handBack() }
        }
        layerTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (again ? 8 : 3), execute: w)
    }

    private func letter(_ g: KeyboardGesture?) {
        layerTimeout?.cancel()
        guard let g else { Speech.speakMessage(String(localized: "cancelled", comment: "Spoken message")); if steppedIn { handBack() }; return }   // Escape
        let key = g.keyName.lowercased()
        // The arrows open the commands as a list to arrow through, Return running one (Down Arrow pressed
        // after the layer key twice, 12 Oct 2026, gave only the letters).
        if ["upArrow", "downArrow"].contains(g.keyName) {
            Log.io("layer: the commands as a list")
            openLayerList()
            return
        }
        // A letter the layer has none of its own for may be a plugin's command in the app in front (the plugin layer, back 15 Nov 2026).
        if Self.letters[key] == nil, g.modifiers.subtracting(.shift).isEmpty, let c = PluginCommands.command(letter: key, bundle: PluginCommands.frontBundle()) {
            Log.io("layer: \(key) → plugin command \(Log.words(c.title))")
            c.run()
            if steppedIn { handBack() }
            return
        }
        guard let l = Self.letters[key], g.modifiers.subtracting(.shift).isEmpty else {
            Log.io("layer: \(g.identifier) is not a layer letter; the list instead")
            openLayerList()
            return
        }
        Log.io("layer: \(key) → \(l.spoken)")
        if key == "t", !steppedIn, Core.active { switchLead?(false); return }   // TurnOver was reading: to VoiceOver
        if key == "a", !steppedIn { cycleLeadMode?(); return }
        if steppedIn, l.kind == .list, let takeover { handBackOnClose(takeover) }
        l.action()
        if steppedIn, l.kind == .run { handBack() }
    }

    /// Screen recognition from anywhere: where VoiceOver leads, TurnOver steps in for the result (its keys are
    /// TurnOver's) and hands back when it closes.
    func recognize() { recognize(interface: false) }
    func recognizeInterface() { recognize(interface: true) }
    private func recognize(interface: Bool) {
        let run: @MainActor () -> Void = { interface ? ScreenRecognition.shared.recognizeInterface() : ScreenRecognition.shared.recognize() }
        if ScreenRecognition.shared.isOpen { run(); return }
        if turnOverActive(), takeover?.commandStarted != false { run(); return }
        Log.info("screen recognition asked for where VoiceOver leads: stepping in for it")
        stepIn(for: .list, action: run)
    }

    func open() {
        if PracticeWindow.route(.menu) { return }
        guard !recoverPermissions() else { return }
        guard !TurnOverMenu.shared.isOpen else { return }
        if turnOverActive(), takeover?.commandStarted != false { TurnOverMenu.shared.open(); return }
        // VoiceOver leads here: TurnOver steps in for the menu.
        Log.info("TurnOver menu asked for where VoiceOver leads: stepping in for it")
        stepIn(for: .list) { TurnOverMenu.shared.open() }
    }

    // 11 Dec 2026: the Windows settings and profiles use TurnOver's list keys while VoiceOver is leading.
    func openSettings(_ section: String? = nil) {
        guard !recoverPermissions() else { return }
        if TurnOverMenu.shared.isOpen || (turnOverActive() && takeover?.commandStarted != false) {
            TurnOverMenu.shared.openSettings(section)
            return
        }
        let destination = TurnOverMenu.settingsDestination(section, simpleReader: SettingsBridge.simpleReader)
        stepIn(for: destination.isList ? .list : .run) { TurnOverMenu.shared.openSettings(section) }
    }

    func openProfiles() {
        if TurnOverMenu.shared.isOpen { SettingsProfiles.openChooser(); return }
        stepIn(for: .list) { SettingsProfiles.openChooser() }
    }

    func openShortcuts() {
        guard !TurnOverMenu.shared.isOpen else { return }
        stepIn(for: .list) { GlobalCommands.openShortcutsList() }
    }

    // 10 Dec 2026, the CoExist audit: a mute retry can finish after the menu has timed out.
    // Scope the handover, command and eventual hand-back to the same keyboard activation.
    private func stepIn(for kind: Kind, action: @escaping @MainActor () -> Void) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let generation = activation()
        let request = MenuTakeover(origin: pid, now: ProcessInfo.processInfo.systemUptime,
                                   existingActivation: generation,
                                   inheriting: takeover?.owns(generation) == true)
        takeover = request
        let allowed = {
            self.takeover === request && request.allows(front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                                        activation: self.activation(), now: ProcessInfo.processInfo.systemUptime)
        }
        if generation == nil {
            handOver?(false, allowed)
            if Coexist.on, activation() == nil {
                takeover = nil
                return
            }
        }
        onMain(after: MenuTakeover.timeout) {
            if self.takeover === request, !request.commandStarted { self.end(request, cancelled: true) }
        }
        func wait(settled: Bool = false) {
            guard self.takeover === request else { return }
            guard allowed() else {
                self.end(request, cancelled: true)
                return
            }
            guard self.turnOverActive() else {
                onMain(after: 0.1) { wait() }
                return
            }
            guard settled else {
                onMain(after: 0.3) { wait(settled: true) }
                return
            }
            request.commandStarted = true
            if kind == .list { self.handBackOnClose(request) }
            action()
            if kind == .run { self.handBack(after: 3, request: request) }
        }
        wait()
    }

    func activationBegan(_ generation: UInt64) {
        takeover?.bind(generation)
    }

    func allowsActivation(_ generation: UInt64?) -> Bool {
        guard let takeover, takeover.owns(generation), !takeover.commandStarted else { return true }
        return takeover.allows(front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                               activation: generation, now: ProcessInfo.processInfo.systemUptime)
    }

    private func handBackOnClose(_ request: MenuTakeover) {
        let close = { self.handBack(request: request) }
        TurnOverMenu.shared.onClose = close
        ScreenRecognition.shared.onClose = close
    }

    /// The menu can change the reader choice or open another list before it hands back.
    private func handBack(after delay: Double = 1.5, request: MenuTakeover? = nil) {
        guard let request = request ?? takeover else { return }
        onMain(after: delay) {
            guard self.takeover === request else { return }
            if TurnOverMenu.shared.isOpen || ScreenRecognition.shared.isOpen {
                self.handBackOnClose(request)
            } else {
                self.end(request, cancelled: false)
            }
        }
    }

    private func end(_ request: MenuTakeover, cancelled: Bool) {
        takeover = nil
        if cancelled {
            Log.io("menu: temporary takeover expired or its app or activation changed")
            if let generation = request.ownedGeneration { cancelTakeover?(generation, request.origin) }
            return
        }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if request.owns(activation()), shouldLead?(front) != true { handOver?(true, { true }) }
    }
}
