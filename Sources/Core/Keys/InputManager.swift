// SPDX-License-Identifier: GPL-3.0-or-later
// Input (NVDA: inputCore.InputManager). Every key down comes here from the
// keyboard handler, on the keyboard thread, and gets an answer at once: swallow
// it (a script will run, and may send the key on itself) or let it through
// (typing). Every gesture cancels speech first, NVDA's way. Input help turns
// every key into its description.
import Foundation
import AppKit

/// How a key that TurnOver has no use for goes to the application (InputManager.keyGoesOnAs).
package enum KeyOnward {
    /// As the key it is.
    case asItIs
    /// As another key (a system prompt's Return as Space, 26 Nov 2026).
    case asAnother(KeyboardGesture)
    /// Not at all: the key is dropped whole, its release too.
    case nowhere
}

public enum InputManager {
    nonisolated private static let lock = NSLock()
    nonisolated(unsafe) private static var _inputHelp = false   // under `lock`
    /// VoiceOver's VO-Semicolon: the TurnOver key is held for every key until it is pressed again. Any thread.
    nonisolated(unsafe) private static var _turnOverLocked = false   // under `lock`
    nonisolated public static var turnOverKeyLocked: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _turnOverLocked }
        set { lock.lock(); _turnOverLocked = newValue; lock.unlock() }
    }
    /// Read on the keyboard thread too (keyboard help names modifier keys there).
    nonisolated public static var isInputHelpActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _inputHelp }
        set { lock.lock(); _inputHelp = newValue; lock.unlock() }
    }
    /// Installed by the app: how to say "input help on" through the keyboard layer, etc.
    public static var onInputHelpChanged: ((Bool) -> Void)?
    /// A key that went to the application untouched (main thread): menus watch for Return and Escape this way.
    /// Set by the keyboard commands editor: the next key is handed here, not run (nil: Escape, cancelled).
    public static var captureNext: ((KeyboardGesture?) -> Void)? {
        get { _captureNext }
        set { _captureNext = newValue; _capturing.value = newValue != nil }
    }
    private static var _captureNext: ((KeyboardGesture?) -> Void)?
    nonisolated private static let _capturing = Locked(false)
    /// Something of TurnOver's waits for the next key (the layer after Command Control Comma): read on the keyboard
    /// thread, so a direct app's keys don't go past it.
    nonisolated public static var isCapturing: Bool { _capturing.value }
    public static var onPassThrough: ((KeyboardGesture) -> Void)?
    /// More watchers of keys that went to the application (main thread).
    public static var passThroughWatchers: [(KeyboardGesture) -> Void] = []

    /// Called on the keyboard thread for a key down. Returns true when the key is swallowed.
    /// VO-Tab: the next key goes to the application untouched.
    nonisolated public static var passNextKey: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _passNext }
        set { lock.lock(); _passNext = newValue; lock.unlock() }
    }
    nonisolated(unsafe) private static var _passNext = false   // under `lock`

    /// NVDA's sleep mode (NVDA+Shift+Z, Windows style): for these processes TurnOver says nothing and passes every key
    /// on, but the one that wakes it (12 Oct 2026). Not saved: as NVDA, until pressed again or TurnOver quits.
    nonisolated(unsafe) private static var _asleep: Set<pid_t> = []        // under `lock`
    nonisolated public static func isAsleep(_ pid: pid_t) -> Bool {
        guard KeySettings.current.windowsKeys, pid > 0 else { return false }
        lock.lock(); defer { lock.unlock() }; return _asleep.contains(pid)
    }

    /// A sleeping instance has a single lifetime, including for the keyboard tap.
    package static func forgetSleep(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        _asleep.remove(pid)
    }

    public static func toggleSleep(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        if _asleep.remove(pid) != nil { return false }
        _asleep.insert(pid)
        return true
    }
    static let sleepBindings = ["kb:turnover+shift+z", "kb(desktop):turnover+shift+s"]

    /// The app in front when it is a direct app (Config.Applications.directApps): its keys go to it alone, straight
    /// from the key tap, and nothing of it is said. Set by the lead watcher as apps come forward; read on the keyboard
    /// thread.
    nonisolated(unsafe) private static var _directPid: pid_t?   // under `lock`
    nonisolated public static var directPid: pid_t? {
        get { lock.lock(); defer { lock.unlock() }; return _directPid }
        set { lock.lock(); _directPid = newValue; lock.unlock() }
    }
    /// The key a direct app is listed by: its bundle identifier, or "process:<name>" for a program without one.
    nonisolated public static func directKey(bundle: String?, name: String?) -> String { bundle ?? "process:\(name ?? "")" }

    /// When the last key went down (a terminal tells its own echo of a key from new output this way).
    public static var lastKeyDownAt: Date {
        get { lock.lock(); defer { lock.unlock() }; return _lastKeyDownAt }
        set { lock.lock(); _lastKeyDownAt = newValue; lock.unlock() }
    }
    private static var _lastKeyDownAt = Date.distantPast
    /// The last key pressed (its gesture identifier), for focus rules that depend on how focus came.
    public static var lastKeyIdentifier: String {
        get { lock.lock(); defer { lock.unlock() }; return _lastKeyIdentifier }
        set { lock.lock(); _lastKeyIdentifier = newValue; lock.unlock() }
    }
    private static var _lastKeyIdentifier = ""
    /// The last key pressed, whole: the quick navigation key behind a request for a field's focus (16 Nov 2026).
    public static var lastKeyGesture: KeyboardGesture? {
        get { lock.lock(); defer { lock.unlock() }; return _lastKeyGesture }
        set { lock.lock(); _lastKeyGesture = newValue; lock.unlock() }
    }
    private static var _lastKeyGesture: KeyboardGesture?

    /// The key the last key down goes to the application as, when that is not the key pressed (a system prompt's
    /// Return as Space, 26 Nov 2026). Set while the key is decided and read by whoever asked, in the same turn of the
    /// main thread (ScriptHandler.askMain): the key tap then rewrites the real key. nil: the key goes on as itself.
    package static var sentOnAs: KeyboardGesture?
    /// How a key that TurnOver has no use for goes to the application (tests replace it). Asked when the key goes on:
    /// now, or when its turn comes in the ordered lane (ScriptHandler.run), never earlier, since the answer depends
    /// on where the focus is at that moment (a review, 26 Nov 2026).
    package static var keyGoesOnAs: (KeyboardGesture) -> KeyOnward = { SystemPrompts.returnGoesOn($0) }
    /// Set at the end of `decideKeyDown` for a key that goes to the application in the ordinary way. Only such a key
    /// is asked about: never the pass-next key, a key for a sleeping application or one TurnOver's own screens let go.
    private static var goesOnOrdinarily = false

    public static func handleKeyDown(_ gesture: KeyboardGesture) -> Bool {
        sentOnAs = nil
        goesOnOrdinarily = false
        let taken = decideKeyDown(gesture)
        let ordinary = goesOnOrdinarily
        goesOnOrdinarily = false
        // A key that would go straight to the application while keys TurnOver sends on later are still ahead of it
        // (the keys held for a field's focus, 16 Nov 2026, review): let through, it would reach the app before them, as
        // it is already in the keyboard's stream ahead of what they are posted into. It takes its turn behind them, and
        // which key it goes on as is asked then.
        if !taken, ScriptHandler.keysMustWaitTheirTurn {
            Log.io("input \(gesture.logDescription()) sent on behind the keys TurnOver is still sending")
            ScriptHandler.queueInOrder(gesture, lookUp: false, notes: false, masked: false, mayGoOnAsAnother: ordinary,
                                       allowsFocusMovement: isMovementKey(gesture))
            return true
        }
        if !taken, ordinary {
            switch keyGoesOnAs(gesture) {
            case .asItIs: break
            case .asAnother(let other): sentOnAs = other
            case .nowhere: return true   // swallowed whole, its release too
            }
        }
        return taken
    }

    /// Movement can continue across focus changes caused by earlier keys in the lane. Other physical keys
    /// keep the focus where they were typed.
    private static func isMovementKey(_ gesture: KeyboardGesture) -> Bool {
        guard gesture.modifiers.subtracting(.shift).isEmpty else { return false }
        switch gesture.keyName {
        case "tab", "leftArrow", "rightArrow", "upArrow", "downArrow", "home", "end", "pageUp", "pageDown": return true
        default: return false
        }
    }

    private static func decideKeyDown(_ gesture: KeyboardGesture) -> Bool {
        Hints.cancel()
        ObjectNavigator.shared.cancelWindowSearch()
        FormattingFeedback.shared.cancel()
        lastKeyDownAt = Date()
        // A log line only, with the switcher open or a TurnOver key seemingly lost (16 Nov 2026).
        KeyboardModifierDiagnostics.record(gesture)
        AppSwitcherDiagnostics.keyDown(gesture)
        // The keyboard commands editor is waiting for a key: this one is it (Escape cancels). Nothing else runs.
        if let capture = captureNext, !gesture.isRepeat {
            captureNext = nil
            DispatchQueue.main.async { capture(gesture.keyName == "escape" && gesture.modifiers.isEmpty ? nil : gesture) }
            return true
        }
        lastKeyIdentifier = gesture.identifier
        lastKeyGesture = gesture
        SilentArrowWatch.keyDown(gesture.identifier)
        // A browser's Back or Forward: the page coming back resumes where it was read (BrowseModeDocument).
        if ["kb:command+[", "kb:command+]"].contains(gesture.identifier) { BrowseModeHandler.historyKeyAt = Date() }
        if passNextKey, !gesture.isRepeat {
            passNextKey = false
            Log.io("input \(gesture.logDescription()) passed through")
            return false
        }
        // Every key stops speech (NVDA) — except a typed key while only the echo of earlier typing is speaking:
        // typing fast must not cut off the word or the "period" just typed.
        let typing = gesture.typedCharacter != nil
        // Any other key (Escape, Command+L, an arrow) ends the word being typed (NVDA clears its typed-word
        // buffer): "Higgs", Escape, then "en." was echoed as "Higgsen".
        let endsWord = !typing && gesture.keyName != "backspace"
        let saysWord = ["enter", "numpadEnter", "tab"].contains(gesture.keyName) && gesture.modifiers.isEmpty
        SayAll.keyArrivedDuringSayAll.value = SayAll.localReaderIsRunning
        // Set by the lookup below, which runs before this block does (17 Nov 2026).
        let sparesSpeech = Locked(false)
        DispatchQueue.main.async {
            // Where say all had got to, before the cancel forgets it (the caret goes to that word: 18 Oct 2026).
            SayAll.noteStopPoint()
            // NVDA's "interrupt speech for typed characters": every key cuts what is being said, so the echo keeps
            // up with fast typing (letting each echo finish first left it seconds behind an e-mail address, 3 Oct).
            // Except a kept key while "browse mode" for the one before is still said (17 Nov 2026), so the word can
            // come at once. Say all still stops, below.
            if !sparesSpeech.value { Speech.cancel() }
            if saysWord { Speech.finishTypedWord() } else if endsWord { Speech.clearTypedWordBuffer() }
            SayAll.stop(byGesture: true)
        }
        // Find's prompt (TurnOver+F) is open: a key it takes goes to it before any command is looked up for the key, so
        // the log no longer names browse mode's command for a letter typed into it ("kb:b → vo_nextButton" was logged
        // while "b" was typed into Find, 17 Nov 2026, and read as the command having run). Any other key leaves the
        // prompt and goes on below as it would have (FindPrompt.keeps).
        if FindPrompt.shared.isOpen {
            if FindPrompt.keeps(gesture) {
                Log.io("input \(gesture.logDescription(secure: true)) to the Find prompt")
                let opening = FindPrompt.shared.generation
                DispatchQueue.main.async { FindPrompt.shared.handle(gesture, generation: opening) }
                return true
            }
            FindPrompt.shared.close(because: "a key it does not take", arrowAt: gesture.timestamp, byKey: gesture.keyCode)
        }
        // A typing key while the focus of an editable field, just asked for by quick navigation, has not arrived: held
        // here, before any lookup, so no lookup can end the request, and sent to the field once it has the focus
        // (16 Nov 2026). Any other key sends the held ones on first, as the commands they would have been.
        if !isInputHelpActive, !TurnOverMenu.shared.isOpen, !FindPrompt.shared.isOpen, !ScreenRecognition.shared.isOpen,
           BrowseModeDocument.offerKeyToCaretFocus(gesture) {
            Log.io("input \(gesture.logDescription()) held until the field takes the focus")
            return true
        }
        // On the main thread since Swift 6 (10 Oct 2026): the keyboard thread waits for this answer, bounded
        // (ScriptHandler.askMain), so the availability checks may talk to the application freely.
        let script = ScriptHandler.findScript(for: gesture)
        sparesSpeech.value = BrowseModeDocument.keptKeySparesSpeech(script)
        // What the user types is never written down: a password typed where TurnOver thought a password field was
        // went into the log character by character (5 Oct 2026), and every e-mail typed was there too. A typed key
        // is logged as just that; a key that runs a script (browse mode's single letters) by its name.
        let masksKey = script?.masksKeyInLog == true || API.focusObject?.role == .passwordEdit
        Log.io("input \(gesture.logDescription(commandName: script?.name, secure: masksKey))")

        // Never type into one place while saying another. TurnOver had put its focus on a system dialog's password
        // field ("Password, password edit") while macOS left the keyboard in Mail: the password went into an e-mail
        // (5 Oct 2026). A typed key, Backspace or Return while TurnOver's focus is a password field in an application
        // that does not have the keyboard is held back, and TurnOver tries again to give that field the keyboard.
        if typing || ["backspace", "enter", "numpadEnter"].contains(gesture.keyName), gesture.modifiers.subtracting(.shift).isEmpty,
           let f = API.focusObject, f.role == .passwordEdit, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           front != f.element.pid {
            Log.io("input held back: TurnOver's focus is a password field in pid \(f.element.pid), the keyboard is with pid \(front)")
            let isCurrent = SystemPrompts.shared.monitoringCheck()
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                Tones.edge()
                Speech.speakMessage(String(localized: "Not typed. The keyboard is not in this password field yet. Trying again; then type.", comment: "Spoken message"))
                SystemPrompts.shared.giveKeyboard(to: f.element)
            }
            return true
        }

        if gesture.modifiers == [.command], gesture.keyName == "w", let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { AXHandler.shared.afterWindowClose(pid: pid) }
        }
        if ScreenRecognition.shared.isOpen {
            // A Command key (Command Tab, Command Space): the result closes and the key does what it always does.
            if gesture.modifiers.contains(.command), !["upArrow", "downArrow", "home", "end"].contains(gesture.keyName) {
                DispatchQueue.main.async { ScreenRecognition.shared.close(silently: true) }
                return false
            }
            DispatchQueue.main.async { ScreenRecognition.shared.handle(gesture) }
            return true
        }
        if TurnOverMenu.shared.isOpen {
            // A Command key (Command Tab, Command Space): the menu closes and the key does what it always does
            // (Command Tab stayed in the menu, 6 Oct 2026).
            if gesture.modifiers.contains(.command) {
                DispatchQueue.main.async { TurnOverMenu.shared.close() }
                return false
            }
            DispatchQueue.main.async { TurnOverMenu.shared.handle(gesture) }
            return true
        }
        if isInputHelpActive {
            if let script, script.bypassInputHelp {
                ScriptHandler.queueScript(script, gesture: gesture)
            } else {
                DispatchQueue.main.async { handleInputHelp(gesture, script: script) }
            }
            return true
        }

        // Sleep mode: the app has the key, but only after TurnOver's own screens above (its menu opened over a sleeping
        // app could not be closed, the code review, 12 Oct 2026).
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, isAsleep(front),
           script?.name != "sleepMode" {
            return false
        }

        if KeySettings.current.speakCommandKeys, script?.masksKeyInLog != true, gesture.shouldReportAsCommand {
            DispatchQueue.main.async { Speech.speakMessage(gesture.displayName) }
        }

        if let script {
            ScriptHandler.queueScript(script, gesture: gesture)
            return true
        }
        // A clipboard key going to the application: say what it did (TurnOver's own copy speaks for itself).
        ClipboardAnnouncer.keyDown(gesture)
        FormattingFeedback.shared.keyWillPassThrough(gesture)
        DispatchQueue.main.async { notePassedThrough(gesture) }
        // An unbound TurnOver chord does nothing; the letter must not reach the document.
        // 10 Dec 2026: the maintainer heard silence for TurnOver+O (NVDA keys, an app TurnOver reads; log "kb:turnover+o",
        // nothing after). Here a chord with the TurnOver key that no script, keymap entry or module handles ends, in any
        // keyboard style, so it makes the low tone VoiceOver-led reading makes, once per press (not on key repeat).
        // Input help never comes this far: it describes every key above.
        if gesture.isTurnOverModifier {
            if !gesture.isRepeat { DispatchQueue.main.async { Tones.unmappedReaderChord() } }
            return true
        }
        // The key goes to the application. A system prompt's Return on a button that is not the default goes as Space
        // (SystemPrompts.returnGoesOn, asked by `handleKeyDown` or at the key's turn in the ordered lane); what follows
        // a passed key, above, is still told of the key that was pressed.
        // Only here: the pass-next key, a sleeping application and TurnOver's own screens never come this far.
        goesOnOrdinarily = true
        return false
    }

    /// What follows a key that goes to the application: the watchers, and the typed character for the echo. Also for a key
    /// held for a field's focus and sent on later, which is typed as any other (16 Nov 2026). Main thread.
    static func notePassedThrough(_ gesture: KeyboardGesture) {
        ScriptHandler.clearLastScript()
        onPassThrough?(gesture)
        for w in passThroughWatchers { w(gesture) }
        if let c = gesture.typedCharacter, let focus = API.focusObject {
            EventHandler.queue(Event(.typedCharacter, focus, character: c))
        }
    }

    /// NVDA: _handleInputHelp — the key's name, then what it does.
    private static var lastHelpEscape = Date.distantPast
    public static func handleInputHelp(_ gesture: KeyboardGesture, script: Script?) {
        // Escape twice leaves input help (6 Oct 2026), as do the keyboard help shortcuts.
        if gesture.keyName == "escape", gesture.modifiers.isEmpty {
            guard !gesture.isRepeat else { return }
            if Date().timeIntervalSince(lastHelpEscape) < 0.8 { toggleInputHelp(); return }
            lastHelpEscape = Date()
            Speech.speakMessage(String(localized: "escape; press again to leave input help", comment: "Spoken message"))
            return
        }
        // The key, then what it does in a few words (as VoiceOver's keyboard help and NVDA's input help).
        Speech.speakText(gesture.displayName, symbolLevel: .all)
        if let s = script { Speech.speakMessage(s.brief) }
    }

    public static func toggleInputHelp() {
        lastHelpEscape = .distantPast
        isInputHelpActive.toggle()
        onInputHelpChanged?(isInputHelpActive)
        Speech.speakMessage(isInputHelpActive ? String(localized: "input help on", comment: "Spoken message") : String(localized: "input help off", comment: "Spoken message"))
    }
}
