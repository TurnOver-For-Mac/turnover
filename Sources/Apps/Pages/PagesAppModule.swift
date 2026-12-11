// SPDX-License-Identifier: GPL-3.0-or-later
// Pages (17 Oct 2026, the Apple apps sweep). Pages is written for VoiceOver and its body text reads well with
// TurnOver's ordinary text support (lines, words, characters, selection: driver, the calibre demo document). Two
// things it needs on top:
// - Its reported focus slips: after Command-Down or Command-Up (and other jumps) Pages says the page layout
//   ("Document", an AXLayoutArea) has the focus while the caret is still in the text, so the next arrows found no
//   text and went silent. The focus is put back on the body text that holds the caret.
// - Headings: Pages marks a paragraph's style by name in its text attributes (AXStyleName "Heading", "Heading 2",
//   "Title"), so VO-Command-H and VO-Command-Shift-H go from heading to heading in the body, and the rotor's
//   headings with them.
import Foundation
import ApplicationServices

final class PagesAppModule: AppModule {
    static let bundleID = "com.apple.Pages"
    /// The older Pages (14.x, the iWork one) that many Macs still have: the App Store's current Pages is
    /// com.apple.Pages, the old one com.apple.iWork.Pages (a Mac with Pages 14.5, 25 Nov 2026: no module loaded).
    static let legacyBundleID = "com.apple.iWork.Pages"

    required init(pid: pid_t, bundleIdentifier: String, appName: String) {
        super.init(pid: pid, bundleIdentifier: bundleIdentifier, appName: appName)
        let cat = "Pages"
        // Named as VO-Command-H asks for them (VoiceOverKeys' find: the application module's "nextHeading" first).
        script("nextHeading", String(localized: "The next heading in the document (VO-Command-H)", comment: "A command, as the key list and keyboard help say it"), gestures: [], category: cat) { [weak self] g in
            self?.heading(forward: true, g)
        }.isAvailable = { [weak self] in self?.body() != nil }
        script("previousHeading", String(localized: "The previous heading in the document (VO-Command-Shift-H)", comment: "A command, as the key list and keyboard help say it"), gestures: [], category: cat) { [weak self] g in
            self?.heading(forward: false, g)
        }.isAvailable = { [weak self] in self?.body() != nil }
        // Tables: VO-Shift-Down on a table's line reads it cell by cell, as VoiceOver's interact does; the arrows move
        // by cell, VO-Shift-Up or Escape comes back to the text. Nothing in the document is selected or changed.
        script("app_interact", String(localized: "Into the table on this line (VO-Shift-Down)", comment: "A command, as the key list and keyboard help say it"), gestures: [], category: cat) { [weak self] g in
            guard let self, let t = self.tableOnLine() else { g.send(); return }
            self.table = t
            self.sayCell(entering: true)
        }.isAvailable = { [weak self] in self?.table == nil && self?.tableOnLine() != nil }
        for (key, dr, dc) in [("leftArrow", 0, -1), ("rightArrow", 0, 1), ("upArrow", -1, 0), ("downArrow", 1, 0)] {
            script("pages_table_\(key)", String(localized: "In a table: the next cell that way", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:\(key)"], category: cat) { [weak self] _ in
                self?.moveCell(dr, dc)
            }.isAvailable = { [weak self] in self?.table != nil }
        }
        script("app_stopInteracting", String(localized: "Out of the table, back to the text (VO-Shift-Up)", comment: "A command, as the key list and keyboard help say it"), gestures: [], category: cat) { [weak self] _ in
            self?.table = nil
            Speech.cancel(); Speech.speakMessage(String(localized: "out of table", comment: "Spoken message"))
        }.isAvailable = { [weak self] in self?.table != nil }
        script("pages_tableEscape", String(localized: "Out of the table, back to the text (Escape)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:escape"], category: cat) { [weak self] _ in
            self?.table = nil
            Speech.cancel(); Speech.speakMessage(String(localized: "out of table", comment: "Spoken message"))
        }.isAvailable = { [weak self] in self?.table != nil }
    }

    // MARK: The body's text

    /// The pages' body text: its embedded objects named (Pages leaves a bare placeholder character for a table or a
    /// picture, which was read as "blank").
    override func objectClass(for element: AXUIElement, role: Role, subrole: String?) -> TurnOverObject.Type? {
        if element.role == "AXTextArea", element.element(kAXParentAttribute)?.role == "AXPage" { return PagesBody.self }
        return nil
    }

    // MARK: Focus

    /// The focus hopping from one page's body text to another's (or back from the layout) just after a key is the
    /// same text: the key's own reading stands ("Body, edit, blank" replaced the line after Command-Down, Up). The
    /// focus it hopped from is the one whose loseFocus came just before: by now present() has made the new focus
    /// TurnOver's, and taking API.focusObject for the old one made every arrival in Pages such a hop, so the first
    /// focus after Command-Tab was never read (28 Oct 2026).
    override func ignoresFocus(_ event: Event) -> Bool {
        guard event.kind == .gainFocus, event.obj.element.role == "AXTextArea", event.obj.element.element(kAXParentAttribute)?.role == "AXPage",
              let left = leftFocus, Date().timeIntervalSince(left.at) < 1, Date().timeIntervalSince(InputManager.lastKeyDownAt) < 1.5 else { return false }
        if left.textOrLayout { quietFocus = (event.obj.element, Date()) }
        return left.textOrLayout
    }
    private var quietFocus: (element: AXUIElement, at: Date)?
    /// The focus that last left in Pages, from its loseFocus: whether it was a page's body text (a gone copy too) or
    /// the page layout.
    private var leftFocus: (textOrLayout: Bool, at: Date)?
    /// Pages coming to the front: the focus it lost on going away is no hop's. Kept, Command-Tab back within a second
    /// took the body text's focus for a hop and said nothing again (a code review, 29 Oct 2026).
    override func event_appModuleGainFocus() { leftFocus = nil }
    /// Typing or the caret moving ends the reading of a table.
    private func endTableOnEdit(_ event: Event) { if table != nil, [.caret, .valueChange, .typedCharacter].contains(event.kind) { table = nil } }
    /// Not read: the hop ignoresFocus picked out (the focus object still follows it).
    /// The page read: "page 3" is said as the reading crosses onto another. A caret key says it before what it reads
    /// (PagesBody.caretMoved), as in Word; any other move, after (the caret notice, 50 ms on). A plain or Option Right
    /// on the Mac reads what it passed over, so the page is that text's: Right over the paragraph mark ending page 1 said
    /// "new line, page 2", and the next Right, onto page 2's first letter, nothing (4 Dec 2026).
    /// A selection is read at its end that moved: Shift Right over page 1's end said nothing, the page being taken from
    /// the selection's start, which stays where the selecting began (the owner, 4 Dec 2026). Only for a Shift key:
    /// Select All from page 3 said "page 2" and nothing else, its moving end being nowhere near (4 Dec 2026).
    /// Both are kept for the window they were read in: back in another document, the first arrow said that document's
    /// page as a change ("page 67", then "page 2", 4 Dec 2026). Word does the same (WordAppModule.notePage).
    private var lastPage: Int?
    private var lastSelected: (start: Int, end: Int)?
    private var lastWindow: AXUIElement?
    /// Where the last caret key left the caret: the caret notice after it reads back as the key did, a click does not.
    private var lastKeyCaret: Int?
    func notePage(caret given: Int? = nil) {
        guard let text = body() else { return }
        let window = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute)
        if let window, !(lastWindow.map { CFEqual($0, window) } ?? false) {
            lastPage = nil; lastSelected = nil; lastKeyCaret = nil; lastWindow = window
        }
        let selected = Self.selection(text).map { (start: $0.location, end: $0.location + $0.length) }
        let before = lastSelected
        if let selected { lastSelected = selected }
        let read: Int?
        if given == nil, let selected, selected.end > selected.start || (before.map { $0.end > $0.start } ?? false) {
            // Asked again for the same selection (the selection's reading, then the caret notice): which end moved is
            // known only the first time. A selection let go entirely ("P unselected") is read by the end that moved too.
            if let before, before == selected { return }
            guard Self.lastKeySelects() else { return }
            read = PagesPageReading.selectionOffset(before: before.map { ($0.start, $0.end) }, start: selected.start, end: selected.end)
        } else {
            let caret = given ?? selected?.start
            let keyHere = given != nil || caret == lastKeyCaret
            let readsBack = Self.lastKeyReadsBack() && keyHere
            if let given { lastKeyCaret = given }
            // The end of a line at the foot of a page whose paragraph goes on: the caret has the next page's first offset
            // but stands at the line's end, where VoiceOver stays on the page (Word, the owner, 4 Dec 2026).
            let lineEnd = keyHere && Self.lastKeyEndsLine() ? caret.flatMap { c in
                c > 0 ? Self.string(Self.body(holding: c - 1, near: text) ?? text, c - 1, c) : nil } ?? "" : ""
            read = caret.map { PagesPageReading.offset(caret: $0, readsBack: readsBack, lineEndAfter: lineEnd) }
        }
        let copies = Self.layout(of: pid).map { Self.bodies(in: $0) } ?? [text]
        // An offset no copy holds is on a page Pages does not show: after End scrolled to the document's end, Pages
        // coming back to the front said "page 3" for a caret on page 1, the focused copy's page, and the next key "page 1"
        // (4 Dec 2026). Its page is unknown, so nothing is said and the page last read stands.
        let holding = read.flatMap { Self.copy(holding: $0, in: copies) }
        if read != nil, holding == nil, copies.contains(where: { $0.attr("AXSharedCharacterRange") != nil }) { return }
        guard let copy = holding ?? Optional(text),
              let page = copy.element(kAXParentAttribute), page.role == "AXPage",
              let n = Int((page.string(kAXDescriptionAttribute) ?? "").components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty } ?? "") else { return }
        defer { lastPage = n }
        guard let last = lastPage, last != n else { return }
        Speech.speakMessage(Phrases.page(n))
    }
    /// Whether the last key took the caret to the end of its line.
    private static func lastKeyEndsLine() -> Bool {
        guard let k = keyReading, k.at >= InputManager.lastKeyDownAt, Date().timeIntervalSince(k.at) < 1 else { return false }
        return PagesPageReading.endsLine(key: k.key, macKeys: config.general.macKeys)
    }
    private static func string(_ e: AXUIElement, _ s: Int, _ end: Int) -> String? {
        e.param(kAXStringForRangeParameterizedAttribute, axRangeValue(s, end - s)) as? String
    }
    /// Whether the selection just changed for a Shift key, the one that grows or shrinks it a step at a time.
    private static func lastKeySelects() -> Bool {
        InputManager.lastKeyIdentifier.contains("shift+") && Date().timeIntervalSince(InputManager.lastKeyDownAt) < 1
    }
    /// Whether the last key, the one the caret moved for, reads what it passed over (EditableText.readMove).
    private static func lastKeyReadsBack() -> Bool {
        guard let k = keyReading, k.at >= InputManager.lastKeyDownAt, Date().timeIntervalSince(k.at) < 1 else { return false }
        return PagesPageReading.readsBack(key: k.key, macKeys: config.general.macKeys)
    }

    override func handleEvent(_ event: Event, next: () -> Void) {
        endTableOnEdit(event)
        if event.kind == .loseFocus { leftFocus = (event.obj is PagesBody || event.obj.axRole == "AXLayoutArea", Date()) }
        if event.kind == .caret, event.obj.pid == pid, table == nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.notePage() } }
        if event.kind == .gainFocus, let q = quietFocus, Date().timeIntervalSince(q.at) < 1, q.element.isSame(event.obj.element) {
            quietFocus = nil
            // A jump (Command-Up or Down, Page Up or Down) lands in another page's copy of the text, where the key's
            // own reading lost track of the caret: the line it landed on is read here instead (silence, 17 Oct 2026),
            // unless the key read it (said twice, 28 Oct 2026). So is any caret key whose reading was left to this
            // focus (PagesBody), as the key reads a move within a copy (EditableText.readMove): by the arrow it sent,
            // which a VoiceOver or JAWS key's is too, and from where the caret was, so Right on the Mac says the
            // character crossed and Option Right the word (each read amiss or not at all: a code review, 29 Oct 2026).
            let reading = Self.keyReading.flatMap { $0.at >= InputManager.lastKeyDownAt ? $0 : nil }
            // The copy's own focus event, which starts the watch on its selection, isn't run: started here (Shift with
            // the arrows said nothing after a hop, the same review).
            let text = event.obj as? EditableText
            text?.initAutoSelectDetection()
            if let key = reading?.key ?? KeyboardGesture(identifier: InputManager.lastKeyIdentifier),
               let unit = Self.hopReading(key: key.identifier, leftToHop: reading?.leftToHop), let text, let info = try? text.makeTextInfo(.caret) {
                Log.io("pages: the focus hopped to another page's body text after a key; read as the key's move")
                Speech.cancel()
                text.readMove(key, unit, from: reading?.from.map { Bookmark(start: $0, end: $0) }, to: info)
            } else {
                Log.io("pages: the focus hopped to another page's body text after a key; not read")
            }
            return
        }
        next()
    }

    /// The last caret key (PagesBody): the arrow it sent, where the caret was before it (the copies share the story's
    /// offsets), and what it did with its reading: left it to the hop after it (the key went to a copy of the text that
    /// answered nothing, or its wait for the caret saw the focus move), read its own move, or neither yet (nil).
    struct KeyReading { let at: Date; let key: KeyboardGesture; let from: Int?; var leftToHop: Bool? = nil }
    static var keyReading: KeyReading?

    /// How a hop to another page's copy just after a key is read: a jump by its line, unless the key read its own move;
    /// any other caret key by the key, as the core reads a paragraph box's hop (EditableText.readParagraphHop), when its
    /// reading was left to the hop; nil leaves the key's own reading.
    static func hopReading(key: String, leftToHop: Bool?) -> TextUnit? {
        if ["kb:command+upArrow", "kb:command+downArrow", "kb:pageUp", "kb:pageDown", "kb:command+home", "kb:command+end"].contains(key) { return leftToHop == false ? nil : .line }
        let k = key.lowercased()
        guard leftToHop == true, !k.contains("turnover"), !k.contains("control"), !k.contains("shift"),
              ["uparrow", "downarrow", "leftarrow", "rightarrow", "home", "end", "pageup", "pagedown"].contains(where: { k.hasSuffix($0) }) else { return nil }
        return k.contains("uparrow") || k.contains("downarrow") || k.contains("page") || k.contains("command") ? .line
            : k.contains("option") ? .word : (k.hasSuffix("home") || k.hasSuffix("end")) ? .line : .character
    }

    /// The page layout reported as the focus while a body text holds the caret: the body text has it.
    override func redirectFocus(_ element: AXUIElement) -> AXUIElement? {
        guard element.role == "AXLayoutArea" else { return nil }
        let areas = Self.bodies(in: element)
        let focused = areas.first { ($0.attr(kAXFocusedAttribute) as? Bool) == true }
        // A .docx just opened (Pages 15.4, macOS 27.0.1, 28 Oct 2026): the layout keeps the focus and the body text
        // gives no caret (AXSelectedTextRange has no value in any page's copy), so the caret keys were silent and the
        // review keys read the whole story. Given the focus, as the navigator's moveFocusHere gives it, the body text
        // shows its caret again.
        if let body = focused ?? areas.first, Self.caret(body) == nil {
            let r = body.set(kAXFocusedAttribute, kCFBooleanTrue)
            Log.io("pages: the layout has the focus and no body text gives its caret; the body text focused → \(r.rawValue)")
            return body
        }
        if let focused { return focused }
        // None says so: the one whose part of the story holds the caret, else the first.
        guard let caret = Self.caret(areas.first) else { return areas.first }
        return Self.copy(holding: caret, in: areas) ?? areas.first
    }

    /// The page's copy whose part of the story holds the caret. A page's first character, where the page before ends
    /// too, is that page's: at the top of page 2 "page 2" was never said (28 Oct 2026). Only the document's end is the
    /// end of a page.
    static func copy(holding caret: Int, in copies: [AXUIElement]) -> AXUIElement? {
        let parts: [(copy: AXUIElement, share: CFRange)] = copies.compactMap { a in
            guard let v = a.attr("AXSharedCharacterRange"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
            var r = CFRange(); axValue(v, .cfRange, &r)
            return (a, r)
        }
        return (parts.first { caret >= $0.share.location && caret < $0.share.location + $0.share.length }
            ?? parts.first { caret == $0.share.location + $0.share.length })?.copy
    }

    /// The pages' body texts under the layout.
    static func bodies(in layout: AXUIElement) -> [AXUIElement] {
        layout.elements(kAXChildrenAttribute).filter { $0.role == "AXPage" }.flatMap { page in
            page.elements(kAXChildrenAttribute).filter { $0.role == "AXTextArea" }
        }
    }

    /// The page's body text whose part of the story holds an offset (each page's copy answers only for its page).
    static func body(holding offset: Int, near text: AXUIElement) -> AXUIElement? {
        guard let layout = text.element(kAXParentAttribute)?.element(kAXParentAttribute) else { return nil }
        return bodies(in: layout).first { a in
            guard let v = a.attr("AXSharedCharacterRange"), CFGetTypeID(v) == AXValueGetTypeID() else { return false }
            var r = CFRange(); axValue(v, .cfRange, &r)
            return offset >= r.location && offset < r.location + r.length
        }
    }

    static func selection(_ e: AXUIElement?) -> CFRange? {
        guard let e, let v = e.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange(); axValue(v, .cfRange, &r)
        return r
    }

    static func caret(_ e: AXUIElement?) -> Int? {
        guard let e, let v = e.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange(); axValue(v, .cfRange, &r)
        return r.location
    }

    /// The body text the keyboard is in, if it is: the page's copy now holding the caret. (The one TurnOver met
    /// first leaves accessibility once its page scrolls away, and a stale one answers nothing: the table on the
    /// caret's line was never found, 18 Oct 2026.)
    private func body() -> AXUIElement? {
        guard let f = API.focusObject, f.pid == pid else { return nil }
        let isBody = f.element.role == "AXTextArea" && f.element.element(kAXParentAttribute)?.role == "AXPage"
        guard isBody || f.element.role == "AXLayoutArea" else { return nil }
        guard let layout = Self.layout(of: pid) else { return isBody ? f.element : nil }
        let all = Self.bodies(in: layout)
        guard let caret = all.lazy.compactMap({ Self.caret($0) }).first else { return all.first }
        return Self.copy(holding: caret, in: all) ?? all.first
    }

    /// The document's page layout in the front window.
    static func layout(of pid: pid_t) -> AXUIElement? {
        guard let w = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute) else { return nil }
        func find(_ e: AXUIElement, _ d: Int) -> AXUIElement? {
            if e.role == "AXLayoutArea" { return e }
            if d > 4 { return nil }
            for c in e.elements(kAXChildrenAttribute) { if let f = find(c, d + 1) { return f } }
            return nil
        }
        return find(w, 0)
    }

    // MARK: Tables

    struct TableCursor { let name: String; let layout: AXUIElement; let rows: Int; let cols: Int; var row: Int; var col: Int; var lastMove: (Int, Int) }
    private var table: TableCursor?

    /// The table whose placeholder is on the caret's line.
    private func tableOnLine() -> TableCursor? {
        guard let text = body() else { return nil }
        let length = (text.attr(kAXNumberOfCharactersAttribute) as? Int) ?? 0
        guard let caret = Self.caret(text),
              let r = PagesLines.lineRange(caret: caret, length: length, lastCharacter: length > 0 ? Self.text(text, length - 1, 1)?.last : nil,
                                     lineForIndex: { text.param(kAXLineForIndexParameterizedAttribute, $0 as CFNumber) as? Int },
                                     rangeForLine: { l in
                                         guard let rv = text.param(kAXRangeForLineParameterizedAttribute, l as CFNumber), CFGetTypeID(rv) == AXValueGetTypeID() else { return nil }
                                         var r = CFRange(); axValue(rv, .cfRange, &r); return r
                                     }),
              let line = Self.text(text, r.location, r.length) else { return nil }
        var offset = r.location
        for ch in line {
            if ch == Attachments.mark, let o = PagesTextInfo.objectElement(in: text, at: offset), o.role == "AXTable",
               let size = PagesTable.size(of: o), let layout = text.element(kAXParentAttribute)?.element(kAXParentAttribute) {
                return TableCursor(name: PagesTable.name(of: o), layout: layout, rows: size.rows, cols: size.cols, row: 0, col: 0, lastMove: (0, 0))
            }
            offset += String(ch).utf16.count
        }
        return nil
    }

    private func moveCell(_ dr: Int, _ dc: Int) {
        guard var t = table else { return }
        let r = t.row + dr, c = t.col + dc
        guard r >= 0, r < t.rows, c >= 0, c < t.cols else { Tones.edge(); return }
        t.row = r; t.col = c; t.lastMove = (dr, dc)
        table = t
        sayCell(entering: false)
    }

    private func sayCell(entering: Bool) {
        guard let t = table else { return }
        let cell = PagesTable.cell(t.layout, t.name, row: t.row, col: t.col)
        let v = cell.map(PagesTable.value) ?? ""
        let words = v.isEmpty ? "blank" : v
        var parts: [String] = []
        if entering { parts.append(PagesTableWords.size(name: t.name, rows: t.rows, columns: t.cols)) }
        // Along a row, the column's heading (the first row); down a column, the row's (the first column).
        if t.lastMove.1 != 0 || entering, t.row > 0, let h = PagesTable.cell(t.layout, t.name, row: 0, col: t.col).map(PagesTable.value), !h.isEmpty { parts.append(h) }
        if t.lastMove.0 != 0, t.col > 0, let h = PagesTable.cell(t.layout, t.name, row: t.row, col: 0).map(PagesTable.value), !h.isEmpty { parts.append(h) }
        parts.append(words)
        if entering || t.lastMove.0 != 0 { parts.append(Phrases.row(t.row + 1)) }
        if entering || t.lastMove.1 != 0 { parts.append(Phrases.column(t.col + 1)) }
        Speech.cancel()
        Speech.speakMessage(parts.joined(separator: ", "))
    }

    // MARK: Headings

    struct Heading { let start: Int; let level: Int?; let name: String }
    private var headingCache: (length: Int, at: Date, list: [Heading])?

    /// Every paragraph styled as a heading or title, from the text's style names (2,000 characters at a time).
    private func headings(_ text: AXUIElement) -> [Heading] {
        let total = (text.attr(kAXNumberOfCharactersAttribute) as? Int) ?? 0
        if let c = headingCache, c.length == total, Date().timeIntervalSince(c.at) < 5 { return c.list }
        var out: [Heading] = []
        var loc = 0
        while loc < total {
            var r = CFRange(location: loc, length: min(2000, total - loc))
            guard let rv = AXValueCreate(.cfRange, &r) else { break }
            var o: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(text, "AXAttributedStringForRange" as CFString, rv, &o) == .success,
                  let att = o as? NSAttributedString else { break }
            att.enumerateAttribute(NSAttributedString.Key("AXStyleName"), in: NSRange(location: 0, length: att.length)) { v, range, _ in
                guard let name = v as? String else { return }
                let lower = name.lowercased()
                guard lower.hasPrefix("heading") || lower == "title" || lower == "subtitle" else { return }
                let start = loc + range.location
                // A style run continuing from the chunk before is the same paragraph.
                if let last = out.last, last.name == name, start <= last.start + 400, (att.string as NSString).substring(to: range.location).isEmpty { return }
                let level = lower == "title" ? 0 : Int(name.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) ?? (lower.hasPrefix("heading") ? 1 : nil)
                out.append(Heading(start: start, level: level, name: name))
            }
            loc += 2000
        }
        // Runs of one paragraph broken by formatting inside it: keep the first of each paragraph.
        var merged: [Heading] = []
        for h in out where !(merged.last.map { prev in prev.name == h.name && !(Self.text(text, prev.start, h.start - prev.start) ?? "").contains("\n") } ?? false) { merged.append(h) }
        headingCache = (total, Date(), merged)
        return merged
    }

    static func text(_ e: AXUIElement, _ start: Int, _ length: Int) -> String? {
        guard length > 0 else { return "" }
        var r = CFRange(location: start, length: length)
        guard let rv = AXValueCreate(.cfRange, &r) else { return nil }
        var o: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(e, kAXStringForRangeParameterizedAttribute as CFString, rv, &o) == .success else { return nil }
        return o as? String
    }

    private func heading(forward: Bool, _ g: KeyboardGesture) {
        guard let text = body(), let caret = Self.caret(text) else {
            // Outside the body (a dialog, the sidebar): TurnOver's own search of the window.
            if let s = GlobalCommands.shared.script(named: forward ? "nextHeading" : "previousHeading") { s.handler(g) } else { Speech.speakMessage(String(localized: "not in a document", comment: "Spoken message")) }
            return
        }
        let list = headings(text)
        Log.io("pages: \(list.count) headings; caret \(caret)")
        guard let h = forward ? list.first(where: { $0.start > caret }) : list.last(where: { $0.start < caret }) else {
            Tones.edge(); Speech.speakMessage(forward ? String(localized: "no next heading", comment: "Spoken message") : String(localized: "no previous heading", comment: "Spoken message")); return
        }
        var r = CFRange(location: h.start, length: 0)
        if let rv = AXValueCreate(.cfRange, &r) { _ = text.set(kAXSelectedTextRangeAttribute, rv) }
        let total = (text.attr(kAXNumberOfCharactersAttribute) as? Int) ?? h.start
        let words = (Self.text(text, h.start, min(300, total - h.start)) ?? "").components(separatedBy: "\n").first ?? ""
        let kind = h.level == 0 ? String(localized: "title", comment: "A Pages paragraph style: the title") : h.level.map { String(localized: "heading \(String($0))", comment: "A Pages heading style: heading 2") } ?? Role.heading.displayString
        Speech.cancel()
        // A jump: in VoiceOver's order the words, then what the paragraph is, as Word and browse mode say it (the owner,
        // 9 Dec 2026).
        Speech.speakMessage(Phrases.landing(kind: kind, words: words.trimmingCharacters(in: .whitespaces)))
    }
}

/// The caret's line in Pages' body text, for VO-Shift-Down (kept apart so the tests can reach it).
package enum PagesLines {
    /// The caret's line, as TurnOver reads it (AXTextInfo.lineOffsets). With the caret at the very end of the text,
    /// after a table's placeholder (a table last in the document, the caret put after it by Down Arrow), Pages 14.5
    /// gives that end an empty line of its own: line 2 at 12 with no characters, on macOS 26.7.3, 27 Nov 2026. The line
    /// read "Table 1, 5 rows, 4 columns" from the last character, but VO-Shift-Down asked about the empty line and said
    /// "no items inside". So, as the reading does, the end of the text is asked about by its last character, unless
    /// that is a line break (then the caret really is on an empty last line).
    nonisolated package static func lineRange(caret: Int, length: Int, lastCharacter: Character?, lineForIndex: (Int) -> Int?, rangeForLine: (Int) -> CFRange?) -> CFRange? {
        if caret >= length, length > 0, let last = lastCharacter, last == "\r" || last == "\n" || last == "\r\n" || last == "\u{2029}" {
            return CFRange(location: length, length: 0)
        }
        let probe = caret >= length && length > 0 ? length - 1 : caret
        guard let line = lineForIndex(probe), let r = rangeForLine(line) else { return nil }
        return r
    }
}

/// A page's body text in Pages.
final class PagesBody: EditableText {
    override var textInfoClass: TextInfo.Type { PagesTextInfo.self }

    // Pages lays out only the pages near the view and makes a page's copy of the text afresh as it comes back (a
    // five-page .docx, Pages 15.4, macOS 27.0.1, 28 Oct 2026: 58 copies in eight minutes). A copy whose page has
    // scrolled away is gone (kAXErrorInvalidUIElement), and Pages moves its focus to a new copy without saying so,
    // until the caret moves. After End, Home or a page key had scrolled the caret's page away, the next arrow went to
    // the gone copy and said nothing, and the focus that came after it was taken for the key's own reading.

    /// A caret key coming to a copy that answers nothing goes to the copy Pages has its focus on, which moves, reads or
    /// bumps as any; with none, the hop after the key reads the move.
    override func caretMovement(_ gesture: KeyboardGesture, _ unit: TextUnit) {
        let caret = try? makeTextInfo(.caret)
        PagesAppModule.keyReading = .init(at: Date(), key: gesture, from: caret?.start)
        if caret == nil {
            if let text = takeOverFromPagesFocus() { text.caretMovement(gesture, unit); return }
            PagesAppModule.keyReading?.leftToHop = true
        }
        super.caretMovement(gesture, unit)
    }

    /// After the key: a focus waiting means the wait for the caret left the reading to it, and the hop reads the move.
    /// With none waiting, a copy gone after a jump (Command-Up or Command-Down, when no focus came and the line was not
    /// read) gives way to the copy Pages has its focus on, which reads it.
    override func caretMoved(speak unit: TextUnit?, gesture: KeyboardGesture, info: TextInfo?) {
        if EventHandler.isPending(.gainFocus) {
            PagesAppModule.keyReading?.leftToHop = true
        } else if info == nil, !ScriptHandler.isScriptWaiting, (try? makeTextInfo(.caret)) == nil, let text = takeOverFromPagesFocus() {
            text.caretMoved(speak: unit, gesture: gesture, info: nil)
            return
        } else if unit != nil, !ScriptHandler.isScriptWaiting, !SayAll.willResume(gesture), info != nil || (try? makeTextInfo(.caret)) != nil {
            PagesAppModule.keyReading?.leftToHop = false
        }
        // The page before the key's reading, when this reads it (a hop reads it otherwise, and says the page then).
        if !EventHandler.isPending(.gainFocus), !ScriptHandler.isScriptWaiting { (appModule as? PagesAppModule)?.notePage(caret: info?.start) }
        super.caretMoved(speak: unit, gesture: gesture, info: info)
    }

    /// A selection reaching another page: the page before what was selected or unselected, the last of it too.
    override func detectPossibleSelectionChange() {
        (appModule as? PagesAppModule)?.notePage()
        super.detectPossibleSelectionChange()
    }

    /// The copy Pages has its focus on, when it is another copy of the text giving the caret: TurnOver's focus too, its
    /// selection watched as a focus would start it (Shift with the arrows said nothing after it took over, a code review).
    private func takeOverFromPagesFocus() -> EditableText? {
        guard let live = AXUIElementCreateApplication(pid).element(kAXFocusedUIElementAttribute), !live.isSame(element),
              live.role == "AXTextArea", live.element(kAXParentAttribute)?.role == "AXPage", PagesAppModule.caret(live) != nil,
              let text = ObjectFactory.make(live) as? EditableText else { return nil }
        Log.io("pages: the copy of the text is gone; the copy Pages has its focus on takes over")
        API.setFocusObject(text, ancestors: text.ancestors)
        text.initAutoSelectDetection()
        return text
    }
}

/// Pages' text with its embedded objects named: "table, 13 rows, 13 columns", "image, Sunset", "footnote 1".
final class PagesTextInfo: AXTextInfo {
    /// A line on another page: each page's copy finds lines only in its own part of the story, so Up from page 2's
    /// first line, or Down from page 1's last, read the whole paragraph it landed in, the copy the key went to answering
    /// for a page not its own (Pages, macOS 27.2, 4 Dec 2026: 229 characters for a three-line paragraph). The copy whose
    /// part holds the offset answers instead, in the same story offsets; with none laid out, the paragraph stands in.
    override func lineOffsets(_ offset: Int) -> (Int, Int)? {
        if let here = super.lineOffsets(offset) { return here }
        let n = storyLength()
        guard offset < n, let holder = PagesAppModule.body(holding: offset, near: textElement), !CFEqual(holder, textElement),
              let line = (holder.param(kAXLineForIndexParameterizedAttribute, offset as CFNumber) as? NSNumber)?.intValue,
              let r = cfRange(holder.param(kAXRangeForLineParameterizedAttribute, line as CFNumber)),
              r.location >= 0, r.length > 0, r.location <= offset, offset < r.location + r.length, r.location + r.length <= n else { return nil }
        return (r.location, r.location + r.length)
    }

    override func textRange(_ s: Int, _ e: Int) -> String {
        let e = min(e, storyLength())
        guard e > s, let t = textElement.param(kAXStringForRangeParameterizedAttribute, axRangeValue(s, e - s)) as? String else { return super.textRange(s, e) }
        guard t.contains(Attachments.mark) else { return t }
        var out = ""
        var offset = s
        for ch in t {
            if ch == Attachments.mark {
                let name = PagesTextInfo.objectName(in: textElement, at: offset)
                out += out.isEmpty || out.hasSuffix(" ") || out.hasSuffix("\n") ? name : " " + name
                out += ", "
            } else { out.append(ch) }
            offset += String(ch).utf16.count
        }
        return out.replacingOccurrences(of: ", \n", with: "\n").replacingOccurrences(of: ", , ", with: ", ")
    }

    /// What sits at a placeholder: the attachment Pages names (a footnote), else the table or picture on the page
    /// that the placeholder's position falls in.
    static func objectName(in text: AXUIElement, at offset: Int) -> String {
        guard let o = attachment(in: text, at: offset) else { return String(localized: "object", comment: "A page element with no name of its own, spoken where a placeholder stands") }
        if o.role == "AXLink", let n = o.string(kAXTitleAttribute), n.lowercased().hasPrefix("footnote") { return n.lowercased() }
        return describe(o)
    }

    /// What a placeholder stands for: Pages points each one at its table, picture or footnote (the text attribute
    /// AXAttachment), but only through the copy of the story on that object's page, and only while that page is laid
    /// out (17 and 18 Oct 2026: asked of another page's copy, it answered nothing).
    static func attachment(in given: AXUIElement, at offset: Int) -> AXUIElement? {
        var copies: [AXUIElement] = []
        if let holder = PagesAppModule.body(holding: offset, near: given) { copies.append(holder) }
        if let l = PagesAppModule.layout(of: given.pid) { copies += PagesAppModule.bodies(in: l) }
        copies.append(given)
        for text in copies {
            guard let att = text.param(kAXAttributedStringForRangeParameterizedAttribute, axRangeValue(offset, 1)) as? NSAttributedString, att.length > 0,
                  let v = att.attribute(NSAttributedString.Key("AXAttachment"), at: 0, effectiveRange: nil), CFGetTypeID(v as CFTypeRef) == AXUIElementGetTypeID() else { continue }
            return (v as! AXUIElement)
        }
        return nil
    }

    static func objectElement(in given: AXUIElement, at offset: Int) -> AXUIElement? {
        guard let o = attachment(in: given, at: offset), o.role != "AXLink" else { return nil }
        return o
    }

    static func describe(_ o: AXUIElement) -> String {
        switch o.role {
        case "AXTable":
            // "Table 3, paginated, rows 1 to 4 of 8, columns 1 to 4 of 4": the whole table's size.
            let title = o.string(kAXTitleAttribute) ?? ""
            if let size = PagesTable.size(of: o) {
                let rows = size.rows == 1 ? String(localized: "1 row", comment: "A table's size") : String(localized: "\(size.rows) rows", comment: "A table's size")
                let cols = size.cols == 1 ? String(localized: "1 column", comment: "A table's size") : String(localized: "\(size.cols) columns", comment: "A table's size")
                return "\(PagesTable.name(of: o)), \(rows), \(cols)"
            }
            return title.isEmpty ? "table" : title
        case "AXImage":
            let d = o.string(kAXDescriptionAttribute) ?? o.string(kAXTitleAttribute) ?? ""
            return d.isEmpty ? Role.image.displayString : "\(Role.image.displayString), \(d)"
        default:
            let d = o.string(kAXDescriptionAttribute) ?? ""
            return d.isEmpty ? "object" : d
        }
    }

}

/// Pages' tables read without selecting anything: any cell is asked for by column and row (AXCellForColumnAndRow),
/// and a table split across pages is several AXTables of one name ("Table 3, paginated, rows 1 to 4 of 8, …").
enum PagesTable {
    /// "Table 3".
    static func name(of t: AXUIElement) -> String {
        (t.string(kAXTitleAttribute) ?? "table").components(separatedBy: ", ").first ?? "table"
    }

    /// The whole table's size, from Pages' title: "6 rows, 6 columns", "1 row, 2 columns", or, split across pages,
    /// "rows 1 to 4 of 8, columns 1 to 4 of 4".
    static func size(of t: AXUIElement) -> (rows: Int, cols: Int)? {
        let title = t.string(kAXTitleAttribute) ?? ""
        func num(_ pattern: String) -> Int? {
            guard let re = try? NSRegularExpression(pattern: pattern), let m = re.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let r = Range(m.range(at: 1), in: title) else { return nil }
            return Int(title[r])
        }
        if let rows = num(#"rows \d+ to \d+ of (\d+)"#), let cols = num(#"columns \d+ to \d+ of (\d+)"#) { return (rows, cols) }
        if let rows = num(#"(\d+) rows?"#), let cols = num(#"(\d+) columns?"#) { return (rows, cols) }
        return nil
    }

    static func cell(_ layout: AXUIElement, _ name: String, row: Int, col: Int) -> AXUIElement? {
        let parts = layout.elements(kAXChildrenAttribute).filter { $0.role == "AXPage" }.flatMap { $0.elements(kAXChildrenAttribute) }
            .filter { $0.role == "AXTable" && Self.name(of: $0) == name }
        for p in parts {
            var out: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(p, "AXCellForColumnAndRow" as CFString, [col, row] as CFArray, &out) == .success,
               let o = out, CFGetTypeID(o) == AXUIElementGetTypeID() { return (o as! AXUIElement) }
        }
        return nil
    }

    /// A cell's words: its lines joined, without Pages' notes ("spans 4,294,967,309 columns" on a merged cell).
    static func value(_ cell: AXUIElement) -> String {
        var t = cell.string(kAXTitleAttribute) ?? cell.string(kAXValueAttribute) ?? ""
        if let re = try? NSRegularExpression(pattern: #", spans [\d,]{8,} (columns|rows)"#) { t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "") }
        return t.components(separatedBy: CharacterSet(charactersIn: "\n\t")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The words said of a Pages table, apart from the module so the tests can reach them.
package enum PagesTableWords {
    /// "Table 1, 4 rows, 3 columns": a table entered with VO-Shift-Down. One row or one column is said in the singular,
    /// each case one whole sentence so a translator sets the order (it was "1 rows", "1 columns", 24 Nov 2026).
    package nonisolated static func size(name: String, rows: Int, columns: Int) -> String {
        switch (rows == 1, columns == 1) {
        case (true, true): return String(localized: "\(name), 1 row, 1 column", comment: "A Pages table: its name and size, one row and one column")
        case (true, false): return String(localized: "\(name), 1 row, \(String(columns)) columns", comment: "A Pages table: its name and size, one row")
        case (false, true): return String(localized: "\(name), \(String(rows)) rows, 1 column", comment: "A Pages table: its name and size, one column")
        case (false, false): return String(localized: "\(name), \(String(rows)) rows, \(String(columns)) columns", comment: "A Pages table: its name and size")
        }
    }
}

/// Which character's page a caret move is read on, apart from the module so the tests can reach it.
package enum PagesPageReading {
    /// A plain or Option Right with the Mac keys reads the character or word it passed over (EditableText.readMove).
    package nonisolated static func readsBack(key: KeyboardGesture, macKeys: Bool) -> Bool {
        macKeys && key.keyName == "rightArrow" && key.modifiers.subtracting(.option).isEmpty
    }
    /// Whether a key takes the caret to the end of its line and the line's last character is read: Command-Right with the
    /// VoiceOver style. With the NVDA and JAWS styles, End and Command-Right read the next line's first character, as NVDA
    /// does in Word on Windows (the owner, 4 Dec 2026), so that character's page is said.
    package nonisolated static func endsLine(key: KeyboardGesture, macKeys: Bool) -> Bool {
        macKeys && key.keyName == "rightArrow" && key.modifiers == [.command]
    }
    /// The offset whose page is said: the character before the caret when the key read back, or when the caret went to
    /// the end of a line (`lineEndAfter`, the character the line ended with) that is not empty; else the caret's.
    package nonisolated static func offset(caret: Int, readsBack: Bool, lineEndAfter: String = "") -> Int {
        let endOfLine = !lineEndAfter.isEmpty && !lineEndAfter.allSatisfy(\.isNewline)
        return readsBack || endOfLine ? max(0, caret - 1) : caret
    }
    /// The offset whose page a selection is read on: the character just selected or unselected, at the end that moved.
    /// With no selection before, its last character.
    package nonisolated static func selectionOffset(before: (Int, Int)?, start: Int, end: Int) -> Int {
        guard let before else { return max(start, end - 1) }
        if before.0 != start { return start < before.0 ? start : start - 1 }   // grown left: the first selected; shrunk: the one let go
        return end > before.1 ? max(start, end - 1) : end                      // grown right: the last selected; shrunk: the one let go
    }
}
