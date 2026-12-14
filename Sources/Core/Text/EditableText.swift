// SPDX-License-Identifier: GPL-3.0-or-later
// Editable text (NVDA: editableText): the caret scripts every text field and document shares, and the combo box that edits.
// Behaviours (NVDA: NVDAObjects.behaviors): the object classes every application shares; app modules subclass them.
import Foundation
import ApplicationServices
import AppKit
import TurnOverAX

/// Editable text (NVDA: EditableTextWithAutoSelectDetection). Navigation keys
/// are scripts: the key is sent on, the script waits for the caret to move
/// (events if they come quickly, polling the caret otherwise, 100 ms at most),
/// then speaks the unit at the new caret. Typing is never read from the caret;
/// it is echoed from the typed-character event. Selection changes are detected
/// on the caret event by comparing the old and new selection.
open class EditableText: TurnOverObject {
    /// Whether to announce the text before the caret on a new line (auto numbering).
    open var announceNewLineText: Bool { true }
    open var caretMoveTimeout: TimeInterval { Double(config.editableText.caretMoveTimeoutMs) / 1000 }
    /// A field inside a web page (an HTML input in Safari): WebKit is slow to report the caret.
    public lazy var isInWebContent: Bool = {
        var p = element.element(kAXParentAttribute); var hops = 0
        while let x = p, hops < 40 { if x.role == "AXWebArea" { return true }; p = x.element(kAXParentAttribute); hops += 1 }
        return false
    }()
    open override var hasNavigableText: Bool { true }
    open override var textInfoClass: TextInfo.Type { AXTextInfo.self }

    private var lastSelection: TextInfo?
    private var spellingRequest: UUID?
    private var spellingContentRevision = 0
    private var misspellingPlaced: (at: Int, when: Date)?
    private var autoSelectDetection = false
    /// Whether this field's selection is followed (from its gain focus until it loses the focus). For the tests.
    package var isFollowingSelection: Bool { autoSelectDetection }
    public var hasContentChangedSinceLastSelection = false

    open override func initOverlay() {
        super.initOverlay()
        let cat = "Text navigation"
        script("caret_moveByLine", String(localized: "Moves the caret by a line and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:upArrow", "kb:downArrow", "kb:pageUp", "kb:pageDown", "kb:command+upArrow", "kb:command+downArrow", "kb:command+home", "kb:command+end"], category: cat, resumesSayAll: true) { [weak self] g in guard let self else { return }; caretMovement(g, .line) }
        script("caret_moveByCharacter", String(localized: "Moves the caret by a character and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:leftArrow", "kb:rightArrow", "kb:home", "kb:end", "kb:command+leftArrow", "kb:command+rightArrow"], category: cat) { [weak self] g in guard let self else { return }; caretMovement(g, .character) }
        script("caret_moveByWord", String(localized: "Moves the caret by a word and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+leftArrow", "kb:option+rightArrow"], category: cat) { [weak self] g in guard let self else { return }; caretMovement(g, .word) }
        script("caret_moveByParagraph", String(localized: "Moves the caret by a paragraph and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+upArrow", "kb:option+downArrow"], category: cat, resumesSayAll: true) { [weak self] g in guard let self else { return }; caretMovement(g, .paragraph) }
        script("caret_deleteCharacter", String(localized: "Deletes the character after the caret and reads the next", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:delete", "kb:function+backspace"], category: cat) { [weak self] g in guard let self else { return }; deleteScript(g, .character) }
        script("caret_deleteWord", String(localized: "Deletes the word after the caret and reads the next", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+delete"], category: cat) { [weak self] g in guard let self else { return }; deleteScript(g, .word) }
        script("caret_backspaceCharacter", String(localized: "Deletes the character before the caret and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:backspace", "kb:shift+backspace"], category: cat) { [weak self] g in guard let self else { return }; backspaceScript(g, .character) }
        script("caret_backspaceWord", String(localized: "Deletes the word before the caret and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+backspace"], category: cat) { [weak self] g in guard let self else { return }; backspaceScript(g, .word) }
        script("caret_backspaceLine", String(localized: "Deletes to the start of the line and reads it", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+backspace"], category: cat) { [weak self] g in guard let self else { return }; backspaceScript(g, .line) }
        // Shift with the arrows (NVDA: caret_changeSelection): the key goes on and the selection is read as soon as
        // it changes, not when the app's notice comes (Word's came 300 ms after the key: "draggy", 17 Oct 2026).
        script("caret_changeSelection", String(localized: "Extends or shrinks the selection and reads what changed", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+leftArrow", "kb:shift+rightArrow", "kb:shift+upArrow", "kb:shift+downArrow", "kb:shift+home", "kb:shift+end", "kb:shift+pageUp", "kb:shift+pageDown", "kb:option+shift+leftArrow", "kb:option+shift+rightArrow", "kb:option+shift+upArrow", "kb:option+shift+downArrow", "kb:command+shift+leftArrow", "kb:command+shift+rightArrow", "kb:command+shift+upArrow", "kb:command+shift+downArrow"], category: cat) { [weak self] g in guard let self else { return }; selectionScript(g) }
        // Only while this field still has the keyboard: with Word's "save changes?" sheet up, Command Delete ran
        // the delete-to-line-start script before reaching Don't Save (8 Oct 2026). A sheet or dialog in front of
        // the field's application means its keys are the sheet's.
        for name in ["caret_moveByLine", "caret_moveByCharacter", "caret_moveByWord", "caret_moveByParagraph", "caret_deleteCharacter",
                     "caret_deleteWord", "caret_backspaceCharacter", "caret_backspaceWord", "caret_backspaceLine", "caret_changeSelection"] {
            script(named: name)?.isAvailable = { [weak self] in
                guard let self else { return false }
                if (element.attr(kAXFocusedAttribute) as? Bool) == false { return false }
                return !AXHandler.modalInFront(pid: pid)
            }
        }
        // Spelling errors in any text (TextEdit, Mail, Notes): Word's TurnOver E, everywhere (a tester, build 14,
        // 7 Oct 2026). Word's module has its own, which searches the whole document.
        script("nextSpellingError", String(localized: "Moves to the next spelling error", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+e"], category: cat) { [weak self] _ in self?.goToMisspelling(forward: true) }
        script("previousSpellingError", String(localized: "Moves to the previous spelling error", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+shift+e"], category: cat) { [weak self] _ in self?.goToMisspelling(forward: false) }
        if announceNewLineText { script("caret_newLine", String(localized: "Starts a new line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:enter", "kb:numpadEnter"], category: cat) { [weak self] g in guard let self else { return }; newLineScript(g) } }
    }

    /// The next or previous misspelled word: the app's marks (AXMarkedMisspelled, AXMisspelled), else macOS's checker.
    /// Forward: the first word starting after the caret, or at it unless the last search put the caret there.
    /// Back: the last word starting before the caret (the one just typed, with the caret at its end).
    public nonisolated static func misspellingTarget(_ words: [NSRange], caret: Int, forward: Bool, placedHere: Bool) -> NSRange? {
        forward ? words.first { $0.location > caret || ($0.location == caret && !placedHere) } : words.last { $0.location < caret }
    }
    package func goToMisspelling(forward: Bool, fetch: (@Sendable () -> Handed<NSAttributedString?>)? = nil) {
        let request = UUID()
        spellingRequest = request
        guard let info = try? makeTextInfo(.selection) else {
            Speech.speakMessage(String(localized: "no text", comment: "Spoken message"))
            return
        }
        let length = info.storyLength(), keys = ScriptHandler.keysArrivedCount, revision = spellingContentRevision
        let range = (info.start, info.end)
        let n = min(length, 100_000)
        let current: @MainActor @Sendable (EditableText) -> TextInfo? = { owner in
            guard owner.spellingRequest == request, owner.spellingContentRevision == revision,
                  ScriptHandler.keysArrivedCount == keys, API.focusObject === owner,
                  let fresh = try? owner.makeTextInfo(.selection), (fresh.start, fresh.end) == range,
                  fresh.storyLength() == length else { return nil }
            return fresh
        }

        let bridge = (info as? WebTextInfo)?.bridge, textElement = (info as? AXTextInfo)?.textElement
        let collect: @Sendable () -> Handed<NSAttributedString?> = fetch ?? {
            guard n > 0 else { return Handed(nil) }
            if let bridge, let r = bridge.range(0, n) {
                return Handed(bridge.attributedString(r) ?? NSAttributedString(string: bridge.string(r)))
            }
            if let textElement {
                let range = axRangeValue(0, n)
                let attributed = textElement.param(kAXAttributedStringForRangeParameterizedAttribute, range) as? NSAttributedString
                let plain = attributed == nil ? textElement.param(kAXStringForRangeParameterizedAttribute, range) as? String : nil
                return Handed(attributed ?? plain.map { NSAttributedString(string: $0) })
            }
            return Handed(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, current(self) != nil else { return }
            Speech.speakMessage(String(localized: "please wait", comment: "A spelling search is still running"), remember: false)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handed = collect()
            DispatchQueue.main.async { [weak self] in
                guard let self, let fresh = current(self) else { return }
                defer { if spellingRequest == request { spellingRequest = nil } }
                let plain = handed.value == nil && n > 0 ? fresh.textRange(0, n) : ""
                let text = handed.value ?? (plain.isEmpty ? nil : NSAttributedString(string: plain))
                guard let text, text.length == n, n > 0 else {
                    Speech.speakMessage(forward ? String(localized: "no next spelling error", comment: "Spoken message") : String(localized: "no previous spelling error", comment: "Spoken message"))
                    return
                }
                goToMisspelling(forward: forward, in: text, caret: range.1, length: length) { current(self) }
            }
        }
    }
    /// Spelling marks for navigation, supplemented by macOS according to the app module's preference.
    public static func misspellingRanges(in a: NSAttributedString, appModule: AppModule) -> [NSRange] {
        let ns = a.string as NSString
        var words: [NSRange] = []
        // Either of WebKit's two marks: the one for a word the page has underlined (AXMarkedMisspelled) and the one
        // for a word the checker knows is wrong (AXMisspelled); the format reader takes both, the search took one
        // (14 Oct 2026: Safari's comment box gave one of two misspelled words).
        for key in ["AXMarkedMisspelled", "AXMisspelled"] {
            a.enumerateAttribute(NSAttributedString.Key(key), in: NSRange(location: 0, length: a.length)) { val, range, _ in
                guard (val as? NSNumber)?.boolValue == true else { return }
                var r = range
                while r.length > 0, let c = ns.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1)).first, c.isWhitespace || c.isPunctuation { r.length -= 1 }
                if r.length > 0, !words.contains(where: { NSIntersectionRange($0, r).length > 0 }) { words.append(r) }
            }
        }
        words.sort { $0.location < $1.location }
        // TextEdit doesn't mark its misspellings for accessibility (measured 8 Oct 2026), and nor do Safari's text
        // areas now (probe, 14 Oct 2026: no AXMisspelled or AXMarkedMisspelled in a comment box with two wrong
        // words): ask macOS's spell checker. Its one-word-at-a-time call, with the language guessed, wrapped back to
        // the first word and missed the rest ("toste" after "Thiss"); the whole-text check finds them all.
        // The app's marks can be only some of them: TextEdit marks the one word Command Semicolon found, and the search
        // then knew no other, coming back to that word (19 Oct 2026: "TO E is being a bit funky"). So the Mac's
        // checker is asked as well unless the app module trusts its own marks alone.
        if words.isEmpty || appModule.supplementsSpellingMarks {
            let marked = words.count
            let results = NSSpellChecker.shared.check(a.string, range: NSRange(location: 0, length: ns.length),
                types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: nil, inSpellDocumentWithTag: 0, orthography: nil, wordCount: nil)
            for r in results.prefix(500).map(\.range) where r.length > 0 && !words.contains(where: { NSIntersectionRange($0, r).length > 0 }) { words.append(r) }
            words.sort { $0.location < $1.location }
            Log.io("spelling: \(marked) marked by the app, \(words.count - marked) more from the Mac's spell checker")
        }
        return words
    }
    private func goToMisspelling(forward: Bool, in a: NSAttributedString, caret: Int, length n: Int,
                                 current: () -> TextInfo?) {
        let ns = a.string as NSString
        let words = Self.misspellingRanges(in: a, appModule: appModule)
        Log.io("spelling: length \(n), attributed \(a.length), marked \(words.count), caret \(caret)")
        // Forward: a word starting after the caret, or at it unless this search put the caret there (typing
        // "Thiss" first left the caret at 0 and the word at 0 was never found). Back: a word starting before the
        // caret, so the word just typed counts (the caret at 5 after "Thiss" found nothing; 14 Oct 2026).
        let placedHere = misspellingPlaced.map { $0.at == caret && Date().timeIntervalSince($0.when) < 60 } ?? false
        let target = Self.misspellingTarget(words, caret: caret, forward: forward, placedHere: placedHere)
        guard let info = current() else { return }
        guard let r = target else { Tones.edge(keySent: true); Speech.speakMessage(forward ? String(localized: "no next spelling error", comment: "Spoken message") : String(localized: "no previous spelling error", comment: "Spoken message")); return }
        let word = ns.substring(with: r)
        guard info.textRange(r.location, NSMaxRange(r)).utf16.elementsEqual(word.utf16), let verified = current() else { return }
        verified.setCaretOffset(r.location)
        misspellingPlaced = (r.location, Date())
        Speech.speakMessage(String(localized: "\(word), misspelled", comment: "A misspelled word reached: %@ is the word"))
    }

    // MARK: Did the caret move?

    /// After a key has gone to the application: watch for evidence that the caret moved, until it shows or time is up.
    /// The evidence: the focus went elsewhere (the focus event will read it); the caret is somewhere new; or, after a
    /// moment, the word at the caret is different (a word deleted where the caret stands). The application's own
    /// "caret moved" news only prompts a look: Word sends it before its caret has actually changed.
    /// Gives way at once if another key is already waiting.
    public func hasCaretMoved(from bookmark: Bookmark?, originalWord: String? = nil) -> (Bool, TextInfo?) {
        let began = Date()
        // WebKit's text fields (Safari's pages) post the caret move 100 ms or more after the key: wait longer there
        // before calling it an edge (Left in Wikipedia's search said nothing and bumped, 2 Oct 2026).
        let patience = caretMoveTimeout * (isInWebContent ? 3 : 1)
        var looks = 0
        var caret: TextInfo?
        let keys = ScriptHandler.keysArrivedCount
        while true {
            if ScriptHandler.isScriptWaiting { return (false, nil) }
            // Another key has come (typed after a Backspace): this one gives way, taken as done. Each Backspace in
            // Claude's prompt waited the whole 300 ms for a caret the page reports late, and the letters typed after
            // it came that much later (12 Oct 2026: "typing in the edit field here is not working properly").
            if ScriptHandler.keysArrivedCount != keys {
                Log.io("caret wait ended by the next key after \(Int(Date().timeIntervalSince(began) * 1000)) ms")
                return (true, nil)
            }
            EventHandler.pumpPendingEvents()
            if EventHandler.isPending(.gainFocus) { Log.debug("focus event while waiting for the caret"); return (true, nil) }
            let waited = Date().timeIntervalSince(began)
            let announced = EventHandler.isPending(.caret) || EventHandler.isPending(.textChange)
            caret = try? makeTextInfo(.caret)
            guard let now = caret else {
                if announced { return (true, nil) }   // moved, by its own account, and the caret cannot be read yet
                if waited >= patience { break }
                usleep(2000); looks += 1; continue
            }
            if now.bookmark != bookmark {
                Log.debug("caret moved, seen after \(Int(waited * 1000)) ms, \(looks) looks")
                return (true, now)
            }
            if let word = originalWord, waited >= 0.03 {
                let here = now.copy(); here.expand(.word)
                if here.text != word { return (true, now) }
            }
            if waited >= patience { break }
            usleep(looks < 3 ? 1000 : 2000)
            looks += 1
        }
        Log.debug("caret did not move within \(Int(caretMoveTimeout * 1000)) ms")
        return (false, caret)
    }

    /// After a caret key: read the caret afresh, note the selection for the next comparison, and say the unit moved
    /// by, unless the focus is already going elsewhere, another key is waiting, or say all is about to carry on.
    open func caretMoved(speak unit: TextUnit?, gesture: KeyboardGesture, info: TextInfo?) {
        guard !ScriptHandler.isScriptWaiting, !EventHandler.isPending(.gainFocus),
              let caret = info ?? (try? makeTextInfo(.caret)) else { return }
        Speech.clearTypedWordBuffer()
        lastSelection = (try? makeTextInfo(.selection)) ?? caret
        guard let unit, !SayAll.willResume(gesture) else { return }
        // Entering, moving in or leaving a table in a Cocoa text view (TextEdit), said first, as NVDA does ().
        if config.documentFormatting.tables != .off, let el = (caret as? AXTextInfo)?.textElement {
            TextTables.report(element: el, offset: caret.start, length: caret.storyLength(), tone: config.documentFormatting.tables == .tone)
        }
        caret.expand(unit)
        Speech.speakTextInfo(caret, unit: unit, reason: .caret)
    }

    /// The caret, if it has moved from `bookmark` within another 150 ms (polled, giving way to a new key).
    enum LateCaret { case moved(TextInfo), stayed, gaveWay }
    /// The caret, if it moves from `bookmark` within another 60 ms (the late move measured was 7 ms; the code review
    /// asked for a short window). A new key or a focus change gives way, and is no edge.
    func laterCaret(than bookmark: Bookmark) -> LateCaret {
        let keys = ScriptHandler.keysArrivedCount
        for _ in 0..<6 {
            if ScriptHandler.keysArrivedCount != keys || ScriptHandler.isScriptWaiting { return .gaveWay }
            usleep(10_000)
            EventHandler.pumpPendingEvents()
            if EventHandler.isPending(.gainFocus) { return .gaveWay }
            if let now = try? makeTextInfo(.caret), now.bookmark != bookmark { return .moved(now) }
        }
        return .stayed
    }

    /// Up and Down at the edge read the line in a one-line field (a search box, the To field), as NVDA and VoiceOver
    /// do (a tester), and in a box that holds one line of text: a reply, a message, a prompt (13 Oct
    /// 2026, Spring's reply box). A document only bumps at its top and bottom (the owner's choice, 1 Oct 2026).
    var readsLineAtEdge: Bool {
        if ["AXTextField", "AXSearchField", "AXComboBox"].contains(axRole) || element.string(kAXSubroleAttribute) == "AXSearchField" { return true }
        // The length first, so a whole document is never fetched to find out (Word's body is a text area too).
        guard axRole == "AXTextArea",
              let n = element.int(kAXNumberOfCharactersAttribute), n < 2000,
              let v = element.string(kAXValueAttribute) else { return false }
        return !v.contains(where: \.isNewline)
    }

    /// Shift with a movement key: the key goes on, and the selection is read the moment it differs (polled, as the
    /// caret is for a plain arrow); if it hasn't changed within the caret's patience, the app's own notice reads it.
    func selectionScript(_ gesture: KeyboardGesture) {
        if GoogleDocs.isEditor(element) { gesture.send(); return }
        // Each way out without reading says why in the log: this one was silent, and a selection that said nothing
        // could not be told apart from a key that changed nothing (11 Nov 2026).
        guard autoSelectDetection else {
            // Which object it was says where to look next time: a field that holds the keyboard follows (tookTheFocus).
            Log.io("selection: not read, this field's selection is not being followed (\(API.focusObject === self ? "it is the focus object" : "it is not the focus object"))")
            gesture.send(); return
        }
        guard let old = try? makeTextInfo(.selection) else {
            Log.io("selection: not read, the field gave no selection")
            gesture.send(); return
        }
        // Followed from taking the focus, with nothing yet to compare with: the selection before this key is that.
        if lastSelection == nil { lastSelection = old.copy() }
        gesture.send()
        let began = Date()
        let patience = caretMoveTimeout * (isInWebContent ? 3 : 1)
        let keys = ScriptHandler.keysArrivedCount
        while Date().timeIntervalSince(began) < patience {
            if ScriptHandler.isScriptWaiting || ScriptHandler.keysArrivedCount != keys { return }
            EventHandler.pumpPendingEvents()
            if let new = try? makeTextInfo(.selection), !new.isSame(old) {
                Log.io("selection changed, seen after \(Int(Date().timeIntervalSince(began) * 1000)) ms")
                detectPossibleSelectionChange()
                return
            }
            usleep(2000)
        }
        Log.io("selection: no change seen within \(Int(patience * 1000)) ms; the app's notice will read it")
    }

    /// Whether the text has letters that run right to left (Hebrew, Arabic, Syriac, Thaana and the like), or a mark that says so.
    public static func hasRightToLeft(_ text: String) -> Bool {
        text.unicodeScalars.contains { u in
            switch u.value {
            case 0x0590...0x08FF, 0x200F, 0x202B, 0x202E, 0x2067, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
            default: return false
            }
        }
    }

    /// Whether Command-Right with the VoiceOver style took the caret to the end of a line that goes on to the next,
    /// leaving the caret at the start of the next line (`lineStart`) after a character that is not a line break
    /// (`before`). An empty line, or one ending at a paragraph mark, is not one: its end is not the next line's start.
    /// With the NVDA and JAWS styles, End and Command-Right read the next line's first character, as NVDA does in Word
    /// on Windows (the owner, 4 Dec 2026), and TurnOver already did.
    public nonisolated static func endsWrappedLine(key: KeyboardGesture, macKeys: Bool, caret: Int, lineStart: Int, before: String) -> Bool {
        let endKey = macKeys && key.keyName == "rightArrow" && key.modifiers == [.command]
        return endKey && caret > 0 && lineStart == caret && !before.isEmpty && !before.allSatisfy(\.isNewline)
    }

    /// Whether Left or Right has nowhere to go: the caret and its line both reach the edge, so a caret wrongly reported at 0 is not believed.
    public nonisolated static func sidewaysEdge(key: String, caret: Int, lineStart: Int, lineEnd: Int, length: Int, fieldIsEmpty: Bool) -> Bool {
        switch key {
        case "leftArrow": return lineStart <= 0 && caret <= 0
        case "rightArrow": return lineEnd >= length && caret >= length && (length > 0 || fieldIsEmpty)
        default: return false
        }
    }

    /// A one-line web box that holds a single character, and the key is a plain Up or Down Arrow: no other line to go to.
    public nonisolated static func isOneCharacterBox(length: Int, isTextField: Bool, inWebContent: Bool, key: String) -> Bool {
        isTextField && inWebContent && length == 1 && (key == "upArrow" || key == "downArrow")
    }

    /// A caret key at a known edge: sent on unwaited, the edge sound, and the line read in a one-line box. A field whose
    /// application answers an edge arrow by replacing its text (Claude's Prompt recalling a message, 16 Nov 2026)
    /// overrides this to read the line once the value has changed.
    open func sendUnwaitedCaretKeyAtEdge(_ gesture: KeyboardGesture, unit: TextUnit, info: TextInfo) {
        gesture.send()
        Tones.edge(keySent: true, sound: appModule.playsNativeCaretBoundarySound)
        caretMoved(speak: unit == .line && readsLineAtEdge ? .line : nil, gesture: gesture, info: info)
    }

    func caretMovement(_ gesture: KeyboardGesture, _ unit: TextUnit) {
        // Google Docs, Sheets, Slides: the text box is a hidden typing target; Google says the move itself.
        if GoogleDocs.isEditor(element) { gesture.send(); return }
        guard let info = try? makeTextInfo(.caret) else { gesture.send(); return }
        let boundarySound = appModule.playsNativeCaretBoundarySound
        let bookmark = info.bookmark
        let oldLine = info.copy(); oldLine.expand(.line)
        // An edge known before the key is sent is an edge at once, not after the caret's patience: at the end of
        // Claude's prompt every Down waited 300 ms before bumping ("TurnOver froze", 17 Oct 2026). Only the
        // line keys: Left and Right move the other way in right-to-left text (). Only with nothing selected: an
        // arrow at the end of a selection collapses it, and swallowing it made the next letter replace the text
        // (a code review on 17 Oct). The key still goes, unwaited, so the app and VoiceOver's own boundary sound see it.
        let key = gesture.keyName
        let length = info.storyLength()
        let collapsed = (try? makeTextInfo(.selection))?.isCollapsed ?? true
        let backwards = key == "upArrow" || key == "home" || key == "pageUp"
        let forwards = key == "downArrow" || key == "end" || key == "pageDown"
        // Not in a table cell: the cell's text is short and Up or Down leave the cell for the next row (Word's demo
        // document, 17 Oct 2026: "1 of 1; sent unwaited", then the next cell read).
        var inCell = element.role == "AXCell"
        var up: AXUIElement? = element.element(kAXParentAttribute)
        for _ in 0..<4 { guard let e = up, !inCell else { break }; if ["AXCell", "AXRow", "AXTable"].contains(e.role) { inCell = true }; up = e.element(kAXParentAttribute) }
        if !inCell, appModule.isTableCellText(element) { inCell = true }
        // A web box of one character (PayPal's six code boxes, 18 Nov 2026: Up was at once, Down waited 320 ms and made 170
        // accessibility calls, because the caret stood before the character, not after it): Up and Down have no other line
        // to go to, whichever side of it the caret is on.
        let oneCharacterBox = Self.isOneCharacterBox(length: length, isTextField: element.role == "AXTextField", inWebContent: isInWebContent, key: key)
        let noRoom = collapsed && !inCell && !gesture.modifiers.contains(.shift) && unit == .line
            && (oneCharacterBox || (backwards && oldLine.start <= 0 && info.start <= 0) || (forwards && length > 0 && oldLine.end >= length && info.start >= length))
        // Plain Left and Right at either end of left-to-right text are as sure an edge, so the bump is at once, as
        // VoiceOver's is: a web field made them wait three times the caret's patience, over 300 ms (9 Nov 2026). Not where
        // the line has right-to-left text, in which the arrows go the other way round.
        // A length of 0 is believed only when the field says so itself: some editors answer 0 for text they do not expose.
        // As for Up and Down, the line must also reach the edge: some apps report the caret at 0 when it is not.
        let fieldIsEmpty = length == 0 && (element.int(kAXNumberOfCharactersAttribute) == 0 || element.string(kAXValueAttribute) == "")
        let noRoomSideways = collapsed && !inCell && unit == .character && gesture.modifiers.isEmpty && !Self.hasRightToLeft(oldLine.text)
            && Self.sidewaysEdge(key: key, caret: info.start, lineStart: oldLine.start, lineEnd: oldLine.end, length: length, fieldIsEmpty: fieldIsEmpty)
        if noRoom || noRoomSideways {
            Log.io("edge: nothing \(backwards || key == "leftArrow" ? "before" : "after") the caret (\(info.start) of \(length)); sent unwaited")
            sendUnwaitedCaretKeyAtEdge(gesture, unit: unit, info: info)
            return
        }
        gesture.send()
        var (moved, newInfo) = hasCaretMoved(from: bookmark)
        // A selection collapsed by the key is a move, though the caret's end stays put (Command-A then Right: the
        // caret was already at the end; it bumped instead, 17 Oct 2026).
        if !moved, !collapsed, (try? makeTextInfo(.selection))?.isCollapsed == true {
            Log.io("the selection collapsed: read as a move")
            moved = true; newInfo = try? makeTextInfo(.caret)
        }
        // At the edge of the document a line key moves the caret within the same line or not at all.
        // NVDA reads the line again; TurnOver bumps instead (the owner asked, 1 Oct 2026). "Same line" means
        // the line the new caret is on starts where the old one did — never a position test, which
        // mistook the first character of the next line for the end of this one.
        var sameLine = false
        if unit == .line, moved, let n = newInfo {
            // The same line is the line whose start has not changed: the end of the last line is still that line,
            // the first character of the next line is not (the line queries say which).
            let newLine = n.copy(); newLine.expand(.line)
            sameLine = newLine.start == oldLine.start && newLine.text == oldLine.text
        }
        if sameLine, let n = newInfo {
            // Word moves the caret to the start of the last line on the first Up from its end (measured 2 Oct 2026);
            // the key meant the line above: send it once more and read where it lands.
            let b2 = n.bookmark
            gesture.send()
            let (moved2, info2) = hasCaretMoved(from: b2)
            if moved2, let n2 = info2, n2.start < oldLine.start || n2.start >= oldLine.end {
                caretMoved(speak: unit, gesture: gesture, info: n2)
                return
            }
            Log.io("edge: caret stayed on its line (old line \(oldLine.start)-\(oldLine.end), caret \(info2?.start ?? n.start))")
            Tones.edge(keySent: true, sound: boundarySound)
            caretMoved(speak: readsLineAtEdge ? .line : nil, gesture: gesture, info: info2 ?? n)
            return
        }
        // Another key came while this one was waiting for the caret: this one gives way, and is no edge. (Pressing
        // Down again before the line was read played the edge sound in the middle of text: a tester, .)
        if !moved, ScriptHandler.isScriptWaiting { return }
        // In a table cell the key took the caret to another cell: the old cell reports no caret, and the new cell's
        // focus reads itself (Word's demo document, 17 Oct 2026: a bump before each row).
        // The caret gone after the key (Word reports none): it went to another area, a cell, the endnotes, a text box,
        // whose focus reads itself; no edge (Command-End into the endnote area bumped, 17 Oct 2026).
        if !moved, (newInfo?.start ?? -1) < 0 { Log.io("caret left \(inCell ? "the cell" : "this area"); its focus reads the next"); return }
        if !moved {
            // One more look, a little later: in right-to-left text (Arabic), Right at a paragraph's start went to the
            // paragraph before, but TextEdit moved the caret 7 ms after the wait ended, and the edge sounded on a real
            // move (a tester, 13 Oct 2026). A caret that has moved by now is read as a move.
            // Not in web content: it already waits three times as long, and the extra look made every arrow at the
            // edge of Claude's empty prompt take half a second (13 Oct 2026: "the reading is broken").
            // Only Left and Right by character (the right-to-left case), outside web content.
            // Also a word move (Option-Right at a paragraph's last word in Word: the caret arrived after the wait, twice, 17 Oct 2026).
            if !isInWebContent, unit == .character || unit == .word, ["leftArrow", "rightArrow"].contains(gesture.keyName) {
                switch laterCaret(than: bookmark) {
                case .moved(let late):
                    Log.io("caret moved late (after the wait); read as a move")
                    caretMoved(speak: unit, gesture: gesture, info: late)
                    return
                case .gaveWay: return
                case .stayed: break
                }
            }
            Log.io("edge: caret did not move (old line \(oldLine.start)-\(oldLine.end), caret \(newInfo?.start ?? -1))")
            Tones.edge(keySent: true, sound: boundarySound)
            caretMoved(speak: unit == .line && readsLineAtEdge ? .line : nil, gesture: gesture, info: newInfo)
            return
        }
        readMove(gesture, unit, from: bookmark, to: newInfo)
    }

    /// Reads what a caret key moved over: the unit at the new caret, but the character passed over for a plain Right on
    /// the Mac, and the word passed over for Option Right (in the Windows style, the next word). Also for a key whose
    /// move ended in another text box of the same text (Pages' next page: PagesAppModule).
    func readMove(_ gesture: KeyboardGesture, _ unit: TextUnit, from bookmark: Bookmark?, to newInfo: TextInfo?) {
        // VoiceOver's reading of a plain Right by character: the character just passed over, now before the caret, so
        // what you hear is what Backspace will delete (20 Oct 2026: "you have to be to the right of the
        // object you want to backspace"). NVDA reads the character after the caret; the Windows family keeps that.
        if unit == .character, config.general.macKeys, gesture.keyName == "rightArrow", gesture.modifiers.isEmpty,
           let n = newInfo, n.start > 0, let bookmark, let old = try? makeTextInfo(.bookmark(bookmark)), n.start > old.start {
            let passed = n.copy(); passed.collapse(); _ = passed.move(.character, -1); passed.expand(.character)
            caretMoved(speak: nil, gesture: gesture, info: n)
            Speech.speakTextInfo(passed, unit: .character, reason: .caret)
            return
        }
        // Command-Right with the VoiceOver style at the end of a line that goes on to the next: the app gives the caret
        // the next line's first offset, so the character there was read, the next line's first letter ("n" at the end
        // of "... lima mike "; Word and Pages, macOS 27.2, 4 Dec 2026). VoiceOver stops on the line's last character and
        // reads it, the space here (the owner).
        if unit == .character, let n = newInfo, n.start > 0 {
            let line = n.copy(); line.collapse(); line.expand(.line)
            if Self.endsWrappedLine(key: gesture, macKeys: config.general.macKeys, caret: n.start, lineStart: line.start, before: n.textRange(n.start - 1, n.start)) {
                caretMoved(speak: nil, gesture: gesture, info: n)
                Speech.speakTextInfo(type(of: n).init(obj: n.obj, start: n.start - 1, end: n.start), unit: .character, reason: .caret)
                return
            }
        }
        // Option+Right on the Mac stops at the end of the word, on the space or comma after it: say the word passed
        // over, as VoiceOver does, not "blank" or "comma" (Mail's compose window, 5 Oct 2026).
        if unit == .word, gesture.keyName == "rightArrow", let n = newInfo, n.start > 0 {
            func isWordChar(_ t: String) -> Bool { t.unicodeScalars.first.map { CharacterSet.alphanumerics.contains($0) || $0 == "'" || $0 == "\u{2019}" } ?? false }
            // The Windows style (Control Right): on to the start of the next word and read that word, as NVDA does on
            // a PC. The Mac's Option Right stops at the end of the word, so TurnOver steps over the spaces and
            // punctuation after it (a tester, 11 Oct 2026: "it speaks text the cursor passes"). At the end of the text it
            // stays where the Mac put it.
            if config.general.windowsKeys, isWordChar(n.textRange(n.start - 1, n.start)) {
                var target = n.start
                let limit = n.storyLength()
                while target < limit, target - n.start < 40, !isWordChar(n.textRange(target, target + 1)), n.textRange(target, target + 1) != "\n" { target += 1 }
                if target > n.start, target < limit {
                    let next = type(of: n).init(obj: n.obj, start: target, end: target)
                    next.updateCaret()
                    _ = hasCaretMoved(from: n.bookmark)
                    caretMoved(speak: .word, gesture: gesture, info: next)
                    return
                }
            }
            if isWordChar(n.textRange(n.start - 1, n.start)), !isWordChar(n.textRange(n.start, n.start + 1)) {
                caretMoved(speak: nil, gesture: gesture, info: n)
                let passed = type(of: n).init(obj: n.obj, start: n.start - 1, end: n.start - 1)
                passed.expand(.word)
                if passed.end > n.start { passed.end = n.start }   // the word, not the space or comma after it
                Speech.speakTextInfo(passed, unit: .word, reason: .caret)
                return
            }
        }
        caretMoved(speak: unit, gesture: gesture, info: newInfo)
    }

    /// Enter: read what is on the new line before the caret (auto numbering, a bullet), or just note the move.
    func newLineScript(_ gesture: KeyboardGesture) {
        // A one-line field has no new line: Return in Safari's address field said "new line" as the page was opening
        // (12 Oct 2026), after a 100 ms wait for a caret that never moves there.
        if axRole == "AXTextField" { gesture.send(); return }
        guard let info = try? makeTextInfo(.caret) else { gesture.send(); return }
        let bookmark = info.bookmark
        let lengthBefore = info.storyLength()
        gesture.send()
        Speech.speakTypedCharacter("\r", inEditable: true)
        let (moved, newInfo) = hasCaretMoved(from: bookmark)
        guard moved, let newInfo, let line = try? makeTextInfo(.caret) else { return }
        // Return sent what was typed (Claude's prompt, a chat box): the text got shorter, not a line longer. Nothing
        // to say ("new line" was heard as Claude's prompt sent, 7 Oct 2026).
        if lengthBefore > 0, line.storyLength() < lengthBefore { Log.io("Return sent the text; no new line"); appModule.returnSentText(inField: name); return }
        // Say the new line was made (the owner asked, 4 Oct 2026), then anything already on it (a list number).
        if config.keyboard.speakNewLine { Speech.speakOnly(String(localized: "new line", comment: "Spoken message")) }   // the display shows the new line itself
        line.expand(.line)
        line.setEndPoint(newInfo, .endToStart)
        if line.isCollapsed { return }
        Speech.speakTextInfo(line, unit: .line, reason: .caret)
    }

    /// Whether the field has nothing in it, white space aside. Messages' message box, empty, has no value at all, only
    /// a character count of 0 (macOS 26.6, 25 Nov 2026): read as not empty, a Backspace there gave no edge sound and
    /// waited 100 ms for a caret that could not move (a tester by ear, 25 Nov 2026).
    /// The character count is asked for only when there is no value, so a field with text costs one call per key.
    var isEmptyField: Bool {
        let value = element.attr(kAXValueAttribute)
        return Self.isEmptyField(value: value, characterCount: value == nil ? element.attr(kAXNumberOfCharactersAttribute) as? Int : nil)
    }

    public nonisolated static func isEmptyField(value: Any?, characterCount: Int?) -> Bool {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return value == nil && characterCount == 0
    }

    func backspaceScript(_ gesture: KeyboardGesture, _ unit: TextUnit) {
        if GoogleDocs.isEditor(element) { gesture.send(); return }   // Google says what was deleted
        if role == .passwordEdit { gesture.send(); return }   // SecureEcho hears the field get shorter
        guard let old = try? makeTextInfo(.caret) else { gesture.send(); return }
        let bookmark = old.bookmark
        // A selection goes as a whole: say what went, not the character before the caret.
        if let sel = try? makeTextInfo(.selection), !sel.isCollapsed {
            let gone = sel.text.trimmingCharacters(in: .whitespacesAndNewlines)
            gesture.send()
            _ = hasCaretMoved(from: bookmark)
            lastSelection = try? makeTextInfo(.selection)
            let what = gone.count == 1 ? Symbols.name(of: gone.first!) : gone
            if !gone.isEmpty, gone.count <= 80, Speech.deletionByPitch { Speech.lowerForDeletion(); Speech.speakMessage(what) }
            else { Speech.speakMessage(gone.isEmpty || gone.count > 80 ? String(localized: "selection deleted", comment: "Selected text deleted") : Phrases.deleted(what)) }
            return
        }
        let test = old.copy()
        var chunk = ""
        let movedBack = test.move(.character, -1)
        if movedBack < 0 {
            if unit == .line { let l = old.copy(); l.expand(.line); l.setEndPoint(old, .endToStart); chunk = l.text }
            else if unit == .word {
                // The word before the caret, past any spaces: Option Backspace takes it and the spaces after it. The
                // word unit at a space is the space alone in a web editor, so after the first word in Mail nothing
                // more was said (a tester, 7 Oct 2026); TextEdit happened to include the space.
                let l = old.copy(); l.expand(.line); l.setEndPoint(old, .endToStart)
                let before = l.text
                let trimmed = before.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                if trimmed.isEmpty { chunk = before.isEmpty ? "\n" : before }
                else { chunk = String(trimmed.split(whereSeparator: { $0.isWhitespace }).last ?? Substring(trimmed)) }
            }
            else { test.expand(unit); chunk = test.text }
        }
        gesture.send()
        // An empty field: nothing to delete, and nothing to wait for. The wait was 300 ms of silence a press in
        // an empty prompt (Claude's: 127 times on 13 Nov 2026), and the next key waited behind it. A bump, as at any edge.
        // (An empty field only, by its own value, white space aside: Claude's empty prompt holds a line break. Where
        // the caret's place can't be read, it says 0 with text before it.)
        // The caret first: the field's value is read only when nothing is before the caret, not on every Backspace
        // in a long document (review of #383, 27 Nov 2026).
        if movedBack == 0, isEmptyField {
            Log.io("edge: an empty field, nothing to delete; sent unwaited")
            Tones.edge(keySent: true, sound: appModule.playsNativeCaretBoundarySound)
            return
        }
        Speech.speakTypedCharacter("\u{8}", inEditable: true)
        let c = chunk.replacingOccurrences(of: "\r\n", with: "\n")
        // Said at once, before the caret is waited for: with something before the caret the deletion is certain, and
        // the wait (up to 300 ms in web content, 100 to 160 accessibility calls) held back every repeated Backspace
        // in Mail's compose window (20 Oct 2026: "not reading so well").
        if !c.isEmpty {
            // A line break has nothing to spell: say what it was ("new line"), as for any character named on its own.
            if let only = c.first, c.count == 1, only.isNewline { Speech.speakMessage(Symbols.name(of: only)) }
            // A word or a line deleted says so ("deleted more"); a single character is just the character, as in NVDA.
            else if c.count > 1 { Speech.lowerForDeletion(); Speech.speakText(unit == .character || Speech.deletionByPitch ? c : Phrases.deleted(c.trimmingCharacters(in: .whitespaces))) } else { Speech.lowerForDeletion(); Speech.speakSpelling(c) }
        }
        let (moved, newInfo) = hasCaretMoved(from: bookmark)
        guard moved else { return }
        caretMoved(speak: nil, gesture: gesture, info: newInfo)
        // caretMoved forgets the word being typed; a deletion changes it, and the next space or punctuation says the
        // word as it now is ("think", Backspace, Space: "thin"; a tester).
        Speech.noteBackspace()
    }

    func deleteScript(_ gesture: KeyboardGesture, _ unit: TextUnit) {
        if role == .passwordEdit { gesture.send(); return }   // SecureEcho hears the field get shorter
        guard let info = try? makeTextInfo(.caret) else { gesture.send(); return }
        let bookmark = info.bookmark
        // An empty field: nothing after the caret to delete either (white space with the caret before it still goes). The edge sound, as Backspace has, not 100 ms of
        // waiting for a caret that cannot move.
        // The caret first, as for Backspace: the value is read only when nothing follows the caret.
        if info.copy().move(.character, 1) == 0, isEmptyField {
            gesture.send()
            Log.io("edge: an empty field, nothing to delete; sent unwaited")
            Tones.edge(keySent: true, sound: appModule.playsNativeCaretBoundarySound)
            return
        }
        let w = info.copy(); w.expand(.word)
        gesture.send()
        let (_, newInfo) = hasCaretMoved(from: bookmark, originalWord: w.text)
        caretMoved(speak: unit, gesture: gesture, info: newInfo)
    }

    // MARK: Selection detection (NVDA: initAutoSelectDetection / detectPossibleSelectionChange)

    public func initAutoSelectDetection() {
        lastSelection = try? makeTextInfo(.selection)
        hasContentChangedSinceLastSelection = false
        autoSelectDetection = true
    }
    public func terminateAutoSelectDetection() { lastSelection = nil; autoSelectDetection = false }

    /// Holding the keyboard is what has a field's selection followed, not the arrival of its own gain focus event
    /// (API.setFocusObject calls this). The event can be kept from the field: the Claude app's module takes the Prompt's
    /// focus during a conversation switch, and then F from browse mode found the Prompt already the focus and put focus
    /// mode on without any event, so Option Shift Left said nothing (five times on 26 and 27 Nov 2026,
    /// turnover-2026-11-26T125802Z.log, 04:24:16). The focus following the cursor makes a field the focus with no event
    /// at all. No accessibility call here: the first Shift key or selection notice takes the selection to compare with,
    /// and the gain focus event, when it comes, starts afresh (initAutoSelectDetection).
    func tookTheFocus() {
        guard !autoSelectDetection else { return }
        autoSelectDetection = true
    }

    private var lastTypedAt = Date.distantPast
    private var completionWork: DispatchWorkItem?

    public func detectPossibleSelectionChange() {
        guard autoSelectDetection, let new = try? makeTextInfo(.selection) else { return }
        let old = lastSelection
        lastSelection = new.copy()
        guard let old else { return }
        let changed = hasContentChangedSinceLastSelection
        hasContentChangedSinceLastSelection = false
        if Date().timeIntervalSince(lastTypedAt) < 0.3 {
            // An address bar completing what is typed: say the completion, not what was unselected (NVDA's generalized
            // form) — once typing pauses. Safari completes again on every letter; each one read was a stutter
            // ("selected kipedia.org", "selected ipedia.org"… 2 Oct 2026).
            if !new.isCollapsed, !new.isSame(old) {
                completionWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, API.focusObject?.isSameElement(as: self) == true,
                          Date().timeIntervalSince(InputManager.lastKeyDownAt) >= 0.5,
                          let sel = try? self.makeTextInfo(.selection), !sel.isCollapsed else { return }
                    Speech.speakOnly(String(localized: "selected \(Speech.processed(sel.text))", comment: "Selected text, read: %@ is the text"))   // the display marks it with dots 7 and 8
                }
                completionWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
            }
            return
        }
        Speech.speakSelectionChange(old: old, new: new, generalize: changed)
    }
    open override func event_typedCharacter(_ ch: Character) { lastTypedAt = Date(); super.event_typedCharacter(ch) }

    open override func event_gainFocus() {
        if isParagraphHop() { readParagraphHop() } else { super.event_gainFocus() }
        initAutoSelectDetection()
    }
    open override func event_loseFocus() {
        spellingRequest = nil
        if let p = element.element(kAXParentAttribute) { Self.lastLeft = (element, p, Date()) }
        terminateAutoSelectDetection(); super.event_loseFocus()
    }

    /// The text box the focus last left, and its parent: LibreOffice's documents are one text box per paragraph, and
    /// every arrow over a paragraph's edge moved the focus and was read "edit, " and the whole paragraph (parts sweep,
    /// 14 Oct 2026). NVDA reads such a move as a caret move.
    nonisolated(unsafe) static var lastLeft: (element: AXUIElement, parent: AXUIElement, at: Date)?

    /// The focus came from a sibling text box by a caret key (an arrow, Home, End, Page Up or Down, with Shift or
    /// Option or not): the same document, a new paragraph. Tab between fields of a form is never one.
    private func isParagraphHop() -> Bool {
        guard axRole == "AXTextArea", let left = Self.lastLeft, Date().timeIntervalSince(left.at) < 0.5, !left.element.isSame(element),
              Date().timeIntervalSince(InputManager.lastKeyDownAt) < 1,
              let parent = element.element(kAXParentAttribute), parent.isSame(left.parent) else { return false }
        let key = InputManager.lastKeyIdentifier.lowercased()
        guard !key.contains("turnover"), !key.contains("control") else { return false }
        guard ["uparrow", "downarrow", "leftarrow", "rightarrow", "home", "end", "pageup", "pagedown"].contains(where: { key.hasSuffix($0) }) else { return false }
        // Paragraphs have no names; fields of a form do (Down between a card's fields keeps saying which field).
        return name.isEmpty && ObjectFactory.make(left.element).name.isEmpty
    }

    /// A paragraph hop: the selection if there is one, else the line (or the word or character, by the key).
    private func readParagraphHop() {
        Log.io("text: the focus moved to the next paragraph's text box; read as a caret move")
        Speech.clearTypedWordBuffer()
        if let sel = try? makeTextInfo(.selection), sel.end > sel.start {
            lastSelection = sel
            Speech.speakMessage(String(localized: "selected \(sel.text)", comment: "Selected text, read: %@ is the text"))
            return
        }
        guard let caret = try? makeTextInfo(.caret) else { return }
        lastSelection = caret
        let key = InputManager.lastKeyIdentifier.lowercased()
        let unit: TextUnit = key.contains("uparrow") || key.contains("downarrow") || key.contains("page") || key.contains("command")
            ? .line : key.contains("option") ? .word : (key.hasSuffix("home") || key.hasSuffix("end")) ? .line : .character
        caret.expand(unit)
        Speech.speakTextInfo(caret, unit: unit, reason: .caret)
    }
    open override func event_caret() {
        super.event_caret()
        if API.focusObject?.isSameElement(as: self) == true, !EventHandler.isPending(.gainFocus) { detectPossibleSelectionChange() }
    }

    open override func event_textChange() {
        spellingContentRevision += 1
        hasContentChangedSinceLastSelection = true
    }
    /// A text control's value changes with every keystroke; that is typing, not a value to announce.
    open override func event_valueChange() {
        spellingContentRevision += 1
        hasContentChangedSinceLastSelection = true
    }
}

/// A combo box you type into: a text field whose Up and Down belong to its list of suggestions.
open class EditableComboBox: EditableText {
    open override func initOverlay() {
        super.initOverlay()
        removeGestures(["kb:upArrow", "kb:downArrow"])
    }

    /// Up, Down, Page Up, Page Down, Home or End went to the app, which moved to another item in its list: the new value
    /// is news (Word's Font dialog: arrowing through fonts, styles and sizes was silent, issue 323). Typing letters
    /// is not; the caret path reads those, and the completion is read by detectPossibleSelectionChange.
    public static func keyMovesThroughList(_ key: String, secondsSinceKey: TimeInterval) -> Bool {
        let k = key.lowercased()
        guard secondsSinceKey < 1, !k.contains("turnover") else { return false }
        return ["uparrow", "downarrow", "pageup", "pagedown", "home", "end"].contains { k.hasSuffix($0) }
    }
    open override func event_valueChange() {
        super.event_valueChange()
        guard API.focusObject?.isSameElement(as: self) == true,
              Self.keyMovesThroughList(InputManager.lastKeyIdentifier, secondsSinceKey: Date().timeIntervalSince(InputManager.lastKeyDownAt)) else { return }
        let fresh = ObjectFactory.make(element)
        guard let text = fresh.value, !text.isEmpty else { return }
        let now = Date()
        // Once: not again for a repeated notification, nor when the caret path has just said the same words.
        if Self.repeatsValueJustSaid(last: TurnOverObject.lastValueSaid, element: element, text: text, now: now, within: 0.3) { return }
        // The same words, not words that contain them: from "Arial Black" up to "Arial" is news (review, 26 Nov 2026).
        if Speech.lastSpoken.trimmingCharacters(in: .whitespaces) == text.trimmingCharacters(in: .whitespaces) { return }
        TurnOverObject.lastValueSaid = (element, text, now)
        Speech.speakObjectProperty(fresh, value: true)
    }
}
