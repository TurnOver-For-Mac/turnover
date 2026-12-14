// SPDX-License-Identifier: GPL-3.0-or-later
// Corrections for a misspelled word in any edit box (18 Oct 2026: "spelling should work in every edit box
// everywhere on the mac"). VO-Shift-M right-clicked at the caret, which gives the corrections only where the app's
// own menu has them (Word, TextEdit); Calendar's event title found the word (TurnOver E) but its menu had none.
// So TurnOver asks the Mac's spell checker itself: VO-Shift-M on a misspelled word (or just after one, as typed)
// opens TurnOver's list: the guesses, then Learn spelling, Ignore, and the app's own menu. Choosing a guess puts it in
// place of the word after verifying the field and selection, using a targeted accessibility edit.
// Word keeps its own menu (its corrections, its dictionary).
import AppKit
import ApplicationServices
import TurnOverAX

public enum SpellingCorrections {
    /// True when the caret is on a misspelled word and the list was offered.
    public static func offer() -> Bool {
        guard let f = API.focusObject, let info = try? f.makeTextInfo(.caret) else { return false }
        if f.appModule.usesNativeSpellingMenu { return false }
        // A word selected (Command Semicolon selects the next misspelling): the word at the selection's start; the caret
        // is at its end, after it.
        guard let initialSelection = try? f.makeTextInfo(.selection) else { return false }
        let caret = initialSelection.isCollapsed ? info.start : initialSelection.start
        let n = info.storyLength()
        guard n > 0 else { return false }
        let lo = max(0, caret - 200), hi = min(n, caret + 200)
        let text = info.textRange(lo, hi) as NSString
        guard let r = wordRange(in: text, at: caret - lo) else { return false }
        let word = text.substring(with: r)
        let checker = NSSpellChecker.shared
        // In the checker's own language: left to identify the language, it can't from one word and calls every word
        // right ("seemless" passed, so VO Shift M fell back to a right click; 19 Oct 2026).
        let language = checker.language()
        guard checker.checkSpelling(of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location != NSNotFound else {
            Log.io("spelling: the word at the caret is spelt right (\(language)); no list"); return false
        }
        let guesses = checker.guesses(forWordRange: NSRange(location: 0, length: r.length), in: word, language: language, inSpellDocumentWithTag: 0) ?? []
        let start = lo + r.location, end = start + r.length
        Log.io("spelling: corrections offered (\(guesses.count))")
        let target = CorrectionTarget(field: f.element, window: f.element.element(kAXWindowAttribute),
                                      selection: NSRange(location: initialSelection.start, length: initialSelection.end - initialSelection.start),
                                      range: NSRange(location: start, length: end - start), word: word, length: n)
        var items = guesses.prefix(12).map { g in MenuItem(verbatim: g, .action { replace(target, with: g) }) }
        items.append(MenuItem("Learn spelling", .action { checker.learnWord(word); Speech.speakMessage(String(localized: "\(word) learnt", comment: "A word added to the dictionary")) }))
        items.append(MenuItem("Ignore", .action { checker.ignoreWord(word, inSpellDocumentWithTag: 0); Speech.speakMessage(String(localized: "ignored", comment: "Spoken message")) }))
        items.append(MenuItem("The app's own menu", .action {
            guard let info = currentInfo(for: target, focused: nativeFocus), selection(of: info) == target.selection else { return }
            _ = GlobalCommands.contextMenuAtCaret()
        }))
        TurnOverMenu.shared.openList(guesses.isEmpty ? "\(word), misspelled, no suggestions" : "\(word), misspelled", items: items)   // (both translatable: the list's title)
        return true
    }

    /// The word holding the caret, or the one just before it (the caret after a word typed).
    public static func wordRange(in text: NSString, at i: Int) -> NSRange? {
        func isWordChar(_ k: Int) -> Bool {
            guard k >= 0, k < text.length, let s = Unicode.Scalar(text.character(at: k)) else { return false }
            return CharacterSet.letters.contains(s) || s == "'" || s == "\u{2019}"
        }
        var k = i
        if !isWordChar(k) { k -= 1 }
        guard isWordChar(k) else { return nil }
        var a = k, b = k
        while isWordChar(a - 1) { a -= 1 }
        while isWordChar(b + 1) { b += 1 }
        // Not the apostrophes at its ends ('tis aside).
        while a <= b, !CharacterSet.letters.contains(Unicode.Scalar(text.character(at: a))!) { a += 1 }
        while b >= a, !CharacterSet.letters.contains(Unicode.Scalar(text.character(at: b))!) { b -= 1 }
        return a <= b ? NSRange(location: a, length: b - a + 1) : nil
    }

    package struct CorrectionTarget {
        let field: AXUIElement
        let window: AXUIElement?
        let selection: NSRange
        let range: NSRange
        let word: String
        let length: Int

        package init(field: AXUIElement, window: AXUIElement?, selection: NSRange, range: NSRange, word: String, length: Int) {
            self.field = field
            self.window = window
            self.selection = selection
            self.range = range
            self.word = word
            self.length = length
        }
    }

    package static func nativeFocus() -> AXUIElement? {
        AXUIElementCreateSystemWide().element(kAXFocusedUIElementAttribute)
    }

    private static func currentInfo(for target: CorrectionTarget, focused: () -> AXUIElement?) -> TextInfo? {
        guard let field = API.focusObject, field.isSameElement(as: target.field),
              focused()?.isSame(target.field) == true else { return nil }
        if let window = target.window, field.element.element(kAXWindowAttribute)?.isSame(window) != true { return nil }
        return try? field.makeTextInfo(.selection)
    }

    private static func selection(of info: TextInfo) -> NSRange {
        NSRange(location: info.start, length: info.end - info.start)
    }

    private static var correction: UUID?

    /// Verify the target before changing its selection, and again before replacing through AXSelectedText.
    package static func replace(_ target: CorrectionTarget, with guess: String,
                                focused: @escaping () -> AXUIElement? = { SpellingCorrections.nativeFocus() }) {
        func unavailable() {
            Speech.speakMessage(String(localized: "couldn't put it in here; use the app's own menu", comment: "A spelling correction could not be verified"))
        }
        let request = UUID()
        correction = request
        let keys = ScriptHandler.keysArrivedCount
        let start = target.range.location, end = NSMaxRange(target.range)
        func originalIsPresent(_ info: TextInfo, selection expected: NSRange) -> Bool {
            selection(of: info) == expected && info.storyLength() == target.length &&
                info.textRange(start, end).utf16.elementsEqual(target.word.utf16)
        }
        guard let before = currentInfo(for: target, focused: focused), originalIsPresent(before, selection: target.selection) else {
            unavailable()
            return
        }
        before.setSelectionOffsets(start, end)
        guard let selected = currentInfo(for: target, focused: focused), originalIsPresent(selected, selection: target.range),
              let atCommit = currentInfo(for: target, focused: focused), selection(of: atCommit) == target.range,
              ScriptHandler.keysArrivedCount == keys,
              target.field.set(kAXSelectedTextAttribute, guess as CFString) == .success else {
            unavailable()
            return
        }

        let replacementLength = (guess as NSString).length
        let replacement = NSRange(location: start, length: replacementLength)
        let caretAfter = NSRange(location: NSMaxRange(replacement), length: 0)
        func confirm(remaining: Bool) {
            guard correction == request, ScriptHandler.keysArrivedCount == keys,
                  let current = currentInfo(for: target, focused: focused) else { return }
            let observed = selection(of: current)
            guard observed == target.range || observed == replacement || observed == caretAfter else { return }
            if current.storyLength() == target.length - target.range.length + replacementLength,
               current.textRange(start, NSMaxRange(replacement)).utf16.elementsEqual(guess.utf16) {
                // The application's native caret can move independently while AX catches up.
                guard let verified = currentInfo(for: target, focused: focused), selection(of: verified) == observed,
                      ScriptHandler.keysArrivedCount == keys else { return }
                correction = nil
                Speech.cancel()
                Speech.speakMessage(guess)
            } else if remaining {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { confirm(remaining: false) }
            } else { correction = nil; unavailable() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { confirm(remaining: true) }
    }
}
