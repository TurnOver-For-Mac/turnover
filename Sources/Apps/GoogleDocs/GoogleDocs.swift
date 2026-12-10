// SPDX-License-Identifier: GPL-3.0-or-later
// Google Docs, Sheets and Slides draw their documents as pictures; only with their own "screen reader support" on
// (Command Option Z, remembered by the Google account) is the text there for any screen reader, NVDA's, JAWS's and
// VoiceOver's alike. With it off, TurnOver's browse mode saw only the menus and the arrows said nothing (12 Oct 2026).
// With it on, Google keeps a live region, id "docs-aria-speakable", in the page: that is how TurnOver tells. When
// it is missing, TurnOver says how to turn support on, once per document.
import Foundation
import ApplicationServices

package enum GoogleDocs: WebIntegration {
    private static var told: Set<String> = []

    // MARK: The editor
    //
    // In Docs, Sheets and Slides the text box Safari reports is only Google's hidden typing target: the caret never
    // moves in it (a test Doc: 39 "caret did not move" in a minute, each after a wait, 12 Oct 2026), and the
    // document itself is drawn. With screen reader support on, Google says each move by adding it to its live region
    // "docs-aria-speakable", which is how NVDA and VoiceOver read Docs. Safari 27 (macOS 27.2, 6 Dec 2026) passes
    // each addition on as an AXAnnouncementRequested from that region, marked as a live region announcement, with the
    // added text: 217 of 217 changes in a test Doc came that way, and none as AXLiveRegionChanged. So in the editor
    // TurnOver leaves the keys to Google and speaks those announcements (handed here as a WebIntegration). Chrome
    // (8 Dec 2026) posts no announcement: it sends AXLiveRegionChanged from the region, twice per addition, with no
    // text. Google adds each message as a new child at the end, keeps up to 20 and then cuts back to the last 4, and a
    // fast typist's keys can come as two or three new children in one event.

    /// The last editor element found, so that each key's question costs one comparison.
    private static var knownEditor: AXUIElement?

    /// Whether this element is Google's typing target in a Docs, Sheets or Slides page (the outer page's address).
    static func isEditor(_ e: AXUIElement) -> Bool {
        if let known = knownEditor, CFEqual(known, e) { return true }
        guard ["AXTextArea", "AXTextField"].contains(e.role) else { return false }
        var x: AXUIElement? = e.element(kAXParentAttribute); var hops = 0
        while let y = x, hops < 25 {
            if y.role == "AXWebArea", let u = (y.attr("AXURL") as? URL)?.absoluteString, isGoogleEditor(u) {
                knownEditor = e
                return true
            }
            x = y.element(kAXParentAttribute); hops += 1
        }
        return false
    }

    static func isGoogleEditor(_ url: String) -> Bool {
        guard let u = URL(string: url), u.host == "docs.google.com" else { return false }
        return ["/document/", "/spreadsheets/", "/presentation/"].contains { u.path.contains($0) }
    }

    /// The document's address without its query and fragment: "…/edit?tab=t.0#" and "…/edit" are one document.
    package static func documentAddress(_ url: String) -> String {
        String(url.prefix { $0 != "?" && $0 != "#" })
    }

    /// Google's typing target as Chrome reports it (8 Dec 2026): an AXGroup, where Safari reports an AXTextArea.
    package static let typingTargetID = "docs-texteventtarget-descendant"

    /// Whether this element is Chrome's or Firefox's Google typing target: TurnOver's typing echo takes it as an edit
    /// control, since Google's own echo is left out of what it says.
    package static func isTypingTarget(_ element: AXUIElement) -> Bool { element.string("AXDOMIdentifier") == typingTargetID }

    // MARK: Google's announcements

    package static let speakableRegionID = "docs-aria-speakable"

    /// Whether this live region is Google's: its additions are spoken here, whatever the dynamic content setting.
    package static func ownsLiveRegion(_ region: AXUIElement) -> Bool { region.string("AXDOMIdentifier") == speakableRegionID }

    /// The region's children at its last change, so that Chrome's change event gives only what was added.
    private static var lastPieces: (region: AXUIElement, pieces: [AXUIElement])?

    /// The texts of the children added to Google's region since its last change, oldest first; only the newest
    /// child the first time a region is seen.
    package static func addedPieces(in region: AXUIElement) -> [String] {
        let pieces = region.elements(kAXChildrenAttribute)
        let known = lastPieces.flatMap { CFEqual($0.region, region) ? $0.pieces : nil }
        lastPieces = (region, pieces)
        let added: [AXUIElement]
        if let known {
            added = pieces.filter { piece in !known.contains { CFEqual($0, piece) } }
        } else {
            added = Array(pieces.suffix(1))
        }
        return added.map { ClaudeTranscript.text(of: $0, skipHidden: false) }.filter { !$0.isEmpty }
    }

    /// Reads the region's children again, so the next change speaks only what is added after now. Changes go unread
    /// while the browser is not the active app; without this, the first change after said everything Google added
    /// meanwhile, up to 20 messages (review of #445, 9 Dec 2026).
    package static func appCameToFront(pid: pid_t) {
        guard let last = lastPieces, last.region.pid == pid else { return }
        lastPieces = (last.region, last.region.elements(kAXChildrenAttribute))
    }

    /// The last announcement spoken, and the key down before it: Safari can post one addition twice.
    private static var lastSpoken: (text: String, keyDownAt: Date, at: Date) = ("", .distantPast, .distantPast)

    /// Speaks one addition to Google's region: its pieces, without Google's echo of a typed key.
    package static func speakAddition(_ pieces: [String]) {
        let text = pieces.joined(separator: " ")
        guard !text.isEmpty else { return }
        let keyDownAt = InputManager.lastKeyDownAt
        let now = Date()
        let sameKey = keyDownAt == lastSpoken.keyDownAt
        if sameKey, text == lastSpoken.text, now.timeIntervalSince(lastSpoken.at) < 0.3 {
            Log.io("Google Docs: the same announcement again with no key between; skipped")
            return
        }
        lastSpoken = (text, keyDownAt, now)
        let secondsSinceKey = now.timeIntervalSince(keyDownAt)
        let typed = InputManager.lastKeyGesture?.typedCharacter
        let rest = textAfterTypingEcho(pieces, typed: typed, secondsSinceKey: secondsSinceKey)
        guard !rest.isEmpty else { return }
        // A move's news replaces what was being said; more news for the same key, and news while typing (a
        // correction), wait their turn behind it and behind TurnOver's own typing echo.
        let interrupts = !sameKey && !isTyping(typed, secondsSinceKey: secondsSinceKey)
        Speech.asPrivate {   // the user's document: never into the log
            if interrupts { Speech.cancel() }
            Speech.speakText(rest)
        }
    }

    /// How long after a typed key Google's announcement counts as its echo.
    nonisolated static let typingEchoWindow: TimeInterval = 0.6

    /// Whether the last key typed a character, other than Backspace, within the echo window.
    private nonisolated static func isTyping(_ typed: Character?, secondsSinceKey: TimeInterval) -> Bool {
        guard let typed else { return false }
        return typed != "\u{8}" && secondsSinceKey < typingEchoWindow
    }

    /// Removes Google's echo from an addition of several pieces: the leading pieces that are all echo go (Chrome,
    /// typing fast: "e", "l"), and the first piece with news in it keeps what follows ("dot", "Substituted with",
    /// "happening": the correction stays whole).
    package nonisolated static func textAfterTypingEcho(_ pieces: [String], typed: Character?, secondsSinceKey: TimeInterval) -> String {
        for (index, piece) in pieces.enumerated() {
            let rest = textAfterTypingEcho(piece, typed: typed, secondsSinceKey: secondsSinceKey)
            if !rest.isEmpty { return ([rest] + pieces.dropFirst(index + 1)).joined(separator: " ") }
        }
        return ""
    }

    /// Removes Google's echo of a typed key from an announcement. Google adds each typed character to its region
    /// ("t", "space", "dot", "question mark"), with any correction after it in the same addition ("space
    /// Substituted with tried"), and TurnOver's own typing echo already says the key as the typing settings ask
    /// (6 Dec 2026). Return and Tab keep Google's announcement ("new line"): TurnOver's echo says no name for them.
    /// Backspace and keys that type nothing leave the announcement whole: Google says what was deleted, and moves.
    package nonisolated static func textAfterTypingEcho(_ text: String, typed: Character?, secondsSinceKey: TimeInterval) -> String {
        guard isTyping(typed, secondsSinceKey: secondsSinceKey), let typed, !["\r", "\n", "\t"].contains(typed) else {
            return text
        }
        let words = text.split(separator: " ")
        guard let first = words.first else { return text }
        let echoWords: Int
        if first == "space" || first.count == 1 {
            // (A key typed fast can be one ahead of Google: the character need not be the last key's.)
            echoWords = 1
        } else if !typed.isLetter, !typed.isNumber {
            // A symbol's name is lower case ("dot", "question mark"); Google's news after it starts with a capital.
            echoWords = min(2, words.prefix { $0.first?.isLowercase == true }.count)
        } else {
            return text
        }
        return words.dropFirst(echoWords).joined(separator: " ")
    }

    // MARK: Screen reader support

    /// A moment after the page arrives (Docs builds its page late): is screen reader support on?
    static func checkSoon(_ d: BrowseModeDocument) {
        guard isGoogleEditor(d.url) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak d] in
            // The address is read again here: Google rewrites it as the page settles, and Firefox posts no news of
            // that, so the address from the page's arrival no longer matched (a reloaded Doc in Firefox 8 Dec 2026).
            guard let d else { return }
            let document = documentAddress(d.url)
            guard isGoogleEditor(d.url), !told.contains(document) else { return }
            let found = hasSpeakableRegion(d.webArea)
            Log.io("Google Docs: screen reader support \(found ? "on" : "off (no announcement region)")")
            guard !found else { return }
            told.insert(document)
            Hints.schedule(String(localized: "Google's screen reader support is off for this document, so its text can't be read. Press Command Option Z to turn it on; Google remembers it.", comment: "Spoken message"))
        }
    }

    /// Whether the page holds Google's announcement region: 800 items looked at, at most, a quarter of a second. The
    /// "Accessibility" menu this looked for went with Google's menu bar: on 6 Dec 2026 a Doc had a "Search the
    /// menus" box instead, and the region was the 20th item from the page.
    static func hasSpeakableRegion(_ web: AXUIElement) -> Bool {
        let began = Date()
        var queue = [web], seen = 0
        while !queue.isEmpty, seen < 800, Date().timeIntervalSince(began) < 0.25 {
            let e = queue.removeFirst(); seen += 1
            if e.string("AXDOMIdentifier") == speakableRegionID { return true }
            queue += e.elements(kAXChildrenAttribute)
        }
        return false
    }
}
