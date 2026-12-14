// SPDX-License-Identifier: GPL-3.0-or-later
// Typing on the display's braille keyboard (NVDA: brailleInput; VoiceOver: contracted braille input). A chord is the
// dots held together, acted on when all are let go.
// - Contracted (the default, as most braille readers read): the cells of a word are held until it ends (space, Return), then
//   translated and typed together, as contractions only make sense whole.
// - Uncontracted: each letter is typed as it comes; the word's cells are still translated together, so capital and
//   number signs work, and what was typed is corrected as the word grows.
// Space alone types a space; dot 7 alone is Backspace and dot 8 alone Return, as with VoiceOver. What is spoken
// follows Preferences, Braille, Speak braille typing (words by default).
import AppKit
import Foundation
import ApplicationServices

public enum BrailleInput {
    private static var word: [UInt8] = []     // the cells of the word being typed
    /// Cells typed in contracted braille and not yet translated: the display shows them at the cursor.
    public static var pending: [UInt8] { config.braille.contractedInput ? word : [] }
    private static var typed = ""              // uncontracted: what has been typed for them so far
    private static var expectedSelection: NSRange?

    nonisolated package enum Edit: Sendable {
        case text(String)
        case key(KeyboardGesture)
    }

    package static var postEdit: @MainActor (Edit, pid_t, @MainActor () -> Bool) -> Bool = { _, _, _ in false }
    package static var readSelection: (AXUIElement) -> NSRange? = { element in
        guard let range = cfRange(element.attr(kAXSelectedTextRangeAttribute)),
              range.location >= 0, range.length >= 0, range.location < Int.max - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
    package static var readText: (AXUIElement, NSRange) -> String? = { element, range in
        element.param(kAXStringForRangeParameterizedAttribute, axRangeValue(range.location, range.length)) as? String
    }

    // The input tests supply a translator here so privacy does not depend on which private macOS tables are
    // installed (28 Oct 2026). Production keeps the system translator; all access stays on the main actor.
    package static var backTranslate: ([UInt8], Bool) -> String = { BrailleOutput.backTranslate($0, contracted: $1) }

    private static var echoWords: Bool { ["words", "both"].contains(config.braille.inputEcho) }
    private static var echoCharacters: Bool { ["characters", "both"].contains(config.braille.inputEcho) }
    private static var isSecureInput: Bool { target?.isSecure == true || Speech.typingIntoSecretField }

    private struct Destination {
        let id = UUID()
        let pid: pid_t
        let element: AXUIElement
        let isSecure: Bool
    }

    private static var target: Destination?

    // Read the actual keyboard focus. The reader's AX notification can still be queued while a cell is released.
    // Only the new application handle gets a short timeout, leaving the reader's other AX requests alone.
    package static var liveFocus: () -> (pid: pid_t, element: AXUIElement)? = {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.05) == .success else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return (pid, unsafeDowncast(value as AnyObject, to: AXUIElement.self))
    }

    /// A chord let go: its dots (1 to 8) and whether space was in it.
    // MARK: Modifiers (VoiceOver: space with dot 7 holds a modifier for the next key, with dot 8 locks it)

    /// Held for the next key only, and locked until unlocked.
    static var oneShot: Modifiers = []
    static var locked: Modifiers = []
    static var held: Modifiers { oneShot.union(locked) }

    static func modifier(_ m: Modifiers, name: String, lock: Bool) {
        if lock {
            if locked.contains(m) { locked.remove(m); Speech.speakMessage(String(localized: "\(name) off", comment: "A modifier key unlocked from the braille keyboard: %@ is the key")) }
            else { locked.insert(m); Speech.speakMessage(String(localized: "\(name) locked", comment: "A modifier key locked from the braille keyboard: %@ is the key")) }
        } else {
            oneShot.insert(m); Speech.speakMessage(name)
        }
    }

    /// The modifiers held, as written in a key's name ("command+shift+").
    static func takeModifiers() -> String {
        let m = held
        oneShot = []
        return [(Modifiers.control, "control"), (.option, "option"), (.command, "command"), (.shift, "shift")].filter { m.contains($0.0) }.map { $0.1 + "+" }.joined()
    }

    /// Space this long after a chord's last dot (or after a dot was let go) is typing that ran into the space, not a
    /// command: "quite a few" typed fast gave space with dot 1, "previous item", and the cursor jumped (7 Oct 2026).
    static let lateSpaceSeconds = 0.12
    /// The last letter typed, for "still typing".
    private static var lastTypedAt = Date.distantPast

    /// The keyboard is in text (a field, a document, Terminal).
    private static var inText: Bool {
        guard let f = API.focusObject else { return false }
        return f.states.contains(.editable) || f.role == .terminal || (f.role == .document && f.hasNavigableText)
    }

    public static func chord(dots: Set<Int>, space: Bool, spaceLate: Bool = false) {
        Speech.cancel()   // as a typed key does
        // Input help: the chord says what it does, except keyboard help itself (space with 1 3), which turns it off.
        if InputManager.isInputHelpActive, !(space && (dots == [1, 3] || dots == [1, 3, 7])) {
            BrailleHelp.explain(BrailleHelp.describe(dots: dots, space: space))
            return
        }
        // The TurnOver menu open: letters jump to items, as typed keys do; dot 8 chooses, dot 7 does nothing.
        if TurnOverMenu.shared.isOpen, !space {
            if dots == [8] { KeyboardGesture(identifier: "kb:enter").map { TurnOverMenu.shared.handle($0) }; return }
            let cell = dots.reduce(UInt8(0)) { $0 | UInt8(1 << ($1 - 1)) }
            if let ch = backTranslate([cell & 0x3F], false).lowercased().first,
               let g = KeyboardGesture(identifier: "kb:\(ch)") { TurnOverMenu.shared.handle(g) }
            return
        }
        // A modifier held: the cell is a key to press with it (Command S), not text to type.
        if !held.isEmpty, !space, !dots.isEmpty, dots != [7], dots != [8] {
            flush()
            let cell = dots.reduce(UInt8(0)) { $0 | UInt8(1 << ($1 - 1)) }
            let ch = backTranslate([cell & 0x3F], false).lowercased().first
            let mods = takeModifiers()
            if let ch, let g = KeyboardGesture(identifier: "kb:\(mods)\(ch)") {
                Log.io("braille input: modified key")
                if let s = ScriptHandler.findScript(for: g) { ScriptHandler.executeScript(s, gesture: g) } else { g.send() }
            } else { Tones.edge() }
            return
        }
        // A password field: the cells are typed, never logged or echoed (the keyboard's typing has the same rule).
        // Dots encode what was typed, including passwords. Keep them out even with developer speech logging
        // enabled, and out of the late-space and unrecognised-command diagnostics below (#61, 28 Oct 2026).
        Log.io("braille input: \(space ? "space" : "a cell")")
        if space && dots.isEmpty { finishWord(then: " "); return }
        // Typing in text, the space landing a moment after the letter: the letter, then the space, not the command
        // the two make together (only while typing: a command after a pause still runs).
        if space, spaceLate, inText, dots.isSubset(of: 1...6), Date().timeIntervalSince(lastTypedAt) < 2 {
            Log.io("braille input: space pressed after a cell while typing; typed as the cell, then a space")
            if insertCell(dots) { finishWord(then: " ") }
            return
        }
        if space { command(dots); return }
        if dots == [7] { if held.isEmpty { backspace() } else { BrailleCommands.press(takeModifiers() + "backspace") }; return }
        if dots == [8] {
            let modifiers = takeModifiers()
            if word.isEmpty {
                BrailleCommands.press(modifiers + "enter")
            } else if finishWord(then: nil) {
                sendEditingKey(modifiers + "enter")
            }
            return
        }
        _ = insertCell(dots)
    }

    @discardableResult
    private static func insertCell(_ dots: Set<Int>) -> Bool {
        let cell = dots.reduce(UInt8(0)) { $0 | UInt8(1 << ($1 - 1)) }
        // Dots 7 and 8 together, with nothing else: no character (it was typed as a blank cell).
        if cell & 0x3F == 0 { Tones.edge(); return false }
        guard beginEdit() else { return false }
        if !word.isEmpty, !atExpectedSelection() {
            discardInput()
            guard beginEdit() else { return false }
        }
        word.append(cell)
        lastTypedAt = Date()
        if config.braille.contractedInput {
            if echoCharacters, !isSecureInput { Speech.speakPrivate(backTranslate([cell], false)) }
            Braille.refreshSoon()
        } else {
            return retype(newCell: cell)
        }
        return true
    }

    /// Anything else happening (the caret moved, a display key): a word half typed in contracted braille is typed now,
    /// rather than lost.
    public static func flush() {
        guard !word.isEmpty else { return }
        finishWord(then: nil)
    }

    /// Retire cells, corrections and destination together whenever focus or display ownership changes.
    public static func focusChanged() {
        if let target, let focus = API.focusObject?.element, target.element.isSame(focus) { return }
        discardInput()
    }

    static func discardInput() {
        if !word.isEmpty {
            Tones.edge()
            Log.io("braille input: a half-typed word dropped; the destination changed")
        }
        word.removeAll()
        typed = ""
        expectedSelection = nil
        target = nil
        lastTypedAt = .distantPast
    }

    private static func beginEdit() -> Bool {
        if target == nil {
            followTypingIntoField()
            guard let focus = API.focusObject, let current = liveFocus(), current.element.isSame(focus.element) else {
                discardInput()
                return false
            }
            target = Destination(pid: current.pid, element: current.element, isSecure: focus.role == .passwordEdit)
            expectedSelection = readSelection(current.element)
            return true
        }
        guard destinationIsCurrent() else { return false }
        if word.isEmpty, let target { expectedSelection = readSelection(target.element) }
        return true
    }

    @discardableResult
    private static func destinationIsCurrent() -> Bool {
        guard let target, let focus = API.focusObject, target.element.isSame(focus.element),
              (focus.role == .passwordEdit) == target.isSecure,
              let live = liveFocus(), target.pid == live.pid, target.element.isSame(live.element) else {
            discardInput()
            return false
        }
        return true
    }
    /// A keyboard key that runs a command while a word is half typed: the word goes in first, as the display's own
    /// keys do (an arrow after "hel" moved first, and "hel" landed later, elsewhere).
    public static func flushForKey() { if !word.isEmpty { flush() } }

    /// Space with dots: VoiceOver's braille commands (BrailleCommands). A word half typed is typed first.
    private static func command(_ dots: Set<Int>) {
        if BrailleCommands.table.contains(where: { $0.0 == dots }) {
            flush()
            _ = BrailleCommands.run(dots)
            return
        }
        // An unassigned space chord is a cell followed by space, including in the middle of a word.
        guard !dots.contains(7), !dots.contains(8) else {
            flush()
            Log.io("braille input: unrecognised space chord")
            Tones.edge()
            return
        }
        Log.io("braille input: unrecognised space chord; typed as the cell, then a space")
        if insertCell(dots) { finishWord(then: " ") }
    }

    /// The word ends: in contracted braille it is translated and typed now. Then `after` (a space), and the word
    /// spoken if words are echoed.
    @discardableResult
    private static func finishWord(then after: String?) -> Bool {
        guard !word.isEmpty || after != nil, beginEdit() else { return false }
        guard atExpectedSelection() else { discardInput(); return false }
        var spoken = typed
        var justInserted = false
        if config.braille.contractedInput, !word.isEmpty {
            let text = backTranslate(word, true)
            guard type(text) else { return false }
            spoken = text
            justInserted = !text.isEmpty
        }
        // The app may still be processing its ordered text insertion when we send the separator.
        if let after, !type(after, checkSelection: !justInserted) { return false }
        if echoWords, !spoken.isEmpty, !isSecureInput { Speech.speakPrivate(spoken) }
        else if after == " ", echoCharacters, !isSecureInput { Speech.speakPrivate(" ") }
        word.removeAll()
        typed = ""
        return true
    }

    /// Uncontracted: correct a previously posted suffix only when AX proves it is still immediately before the caret.
    @discardableResult
    private static func retype(newCell: UInt8? = nil) -> Bool {
        let translation = backTranslate(word, false)
        let common = typed.commonPrefix(with: translation)
        let removed = String(typed.dropFirst(common.count))
        var add = String(translation.dropFirst(common.count))
        var next = translation
        var corrected = false
        if !removed.isEmpty {
            if removed.count == 1, verifySuffix(removed), let backspace = KeyboardGesture(identifier: "kb:backspace") {
                guard post(.key(backspace), checkSelection: true) else { return false }
                if let caret = expectedSelection?.location {
                    expectedSelection = NSRange(location: caret - removed.utf16.count, length: 0)
                }
                corrected = true
            } else {
                if newCell == nil {
                    discardInput()
                    guard beginEdit() else { return false }
                    sendEditingKey("backspace")
                    return true
                }
                // Keep existing text when the provider cannot verify the cursor and posted suffix.
                // A newly entered cell can still be typed on its own.
                word = newCell.map { [$0] } ?? []
                add = word.isEmpty ? "" : backTranslate(word, false)
                next = add
            }
        }
        guard type(add, checkSelection: !corrected) else { return false }
        typed = next
        if echoCharacters, !isSecureInput, let last = add.last { Speech.speakPrivate(String(last)) }
        return true
    }

    private static func backspace() {
        guard beginEdit() else { return }
        if word.isEmpty {
            sendEditingKey("backspace")
            return
        }
        guard atExpectedSelection() else { discardInput(); return }
        let cell = word.removeLast()
        if config.braille.contractedInput {
            if !isSecureInput {
                let letter = backTranslate([cell], false)
                Speech.speakPrivate(letter.isEmpty ? String(localized: "deleted", comment: "Spoken message") : String(localized: "deleted \(letter)", comment: "Text deleted: %@ is the text"))
            }
            Braille.refreshSoon()
        } else { retype() }
    }

    // Keep the editing script and its speech, but bind its eventual key send to this field.
    private static func sendEditingKey(_ name: String) {
        guard let target, let key = KeyboardGesture(identifier: "kb:" + name) else { return }
        let gesture = key.bindingSend { [id = target.id] in
            guard Self.target?.id == id else { return }
            _ = post(.key(key), checkSelection: name == "backspace")
        }
        if let script = ScriptHandler.findScript(for: gesture) { ScriptHandler.executeScript(script, gesture: gesture) }
        else { gesture.send() }
    }

    private static func atExpectedSelection() -> Bool {
        guard let target else { return false }
        return readSelection(target.element) == expectedSelection
    }

    private static func verifySuffix(_ suffix: String) -> Bool {
        let length = suffix.utf16.count
        guard let target, !target.isSecure, let selection = expectedSelection,
              selection.length == 0, selection.location >= length,
              atExpectedSelection(),
              let actual = readText(target.element, NSRange(location: selection.location - length, length: length)),
              actual.utf16.elementsEqual(suffix.utf16) else { return false }
        return atExpectedSelection()
    }

    private static func post(_ edit: Edit, checkSelection: Bool = false) -> Bool {
        guard let target, destinationIsCurrent() else { return false }
        var first = true
        guard postEdit(edit, target.pid, {
            guard destinationIsCurrent() else { return false }
            if first, checkSelection {
                guard atExpectedSelection(), destinationIsCurrent() else { return false }
            }
            first = false
            return true
        }), destinationIsCurrent() else {
            discardInput()
            return false
        }
        return true
    }

    private static func type(_ text: String, checkSelection: Bool = true) -> Bool {
        guard !checkSelection || atExpectedSelection() else { discardInput(); return false }
        guard !text.isEmpty else { return destinationIsCurrent() }
        guard post(.text(text), checkSelection: checkSelection) else { return false }
        if let start = expectedSelection?.location {
            expectedSelection = NSRange(location: start + text.utf16.count, length: 0)
        }
        return true
    }

    /// Typing on the display in browse mode, with the keyboard in a text field (VO Command H in Claude's prompt reads
    /// on in browse mode and leaves the keyboard in the prompt): the text goes into the field, so TurnOver goes there
    /// too, in focus mode. Before, the display and joystick stayed on the reading position (7 Oct 2026).
    private static func followTypingIntoField() {
        guard let d = API.focusTreeInterceptor, !d.passThrough else { return }
        let app = AXUIElementCreateApplication(d.webArea.pid)
        guard let f = app.element(kAXFocusedUIElementAttribute), ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(f.role) else { return }
        Log.io("braille input: typing went to a text field in browse mode; focus mode there")
        d.setPassThrough(true, announce: true)
        AXHandler.shared.focusChanged(f, pid: d.webArea.pid)
    }
}
