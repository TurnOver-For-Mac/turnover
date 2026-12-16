// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

/// A TextInfo over the buffer: offsets in its text; lines from its table; the element behind any offset.
public final class BufferTextInfo: TextInfo {
    private(set) var buffer: WebBuffer
    private weak var document: BrowseModeDocument?
    private var documentGeneration: Int

    public required init(obj: TurnOverObject, position: TextPosition) throws {
        let owner = (obj as? WebArea)?.document
        document = owner; documentGeneration = owner?.pageGeneration ?? 0
        buffer = owner?.buffer.frozen() ?? WebBuffer(webArea: obj.element)
        try super.init(obj: obj, position: position)
    }
    public required init(obj: TurnOverObject, start: Int, end: Int) {
        let owner = (obj as? WebArea)?.document
        document = owner; documentGeneration = owner?.pageGeneration ?? 0
        buffer = owner?.buffer.frozen() ?? WebBuffer(webArea: obj.element)
        super.init(obj: obj, start: start, end: end)
    }
    public override func copy() -> Self {
        let result = super.copy()
        result.buffer = buffer; result.document = document; result.documentGeneration = documentGeneration
        return result
    }
    /// The page was read on (a long chat, issue 227): the newer publication only adds at the end, so this range's
    /// offsets hold in it, and say all goes on into what was added. Not for a refresh, which may move everything.
    package func followReadingOn() -> Bool {
        guard let document, document.pageGeneration == documentGeneration,
              document.buffer.status != .cancelled,
              document.buffer.text.length >= buffer.text.length,
              document.buffer.revision == buffer.revision ||
                document.buffer.text.compare(buffer.text as String, options: .literal, range: NSRange(location: 0, length: buffer.text.length)) == .orderedSame else { return false }
        if document.buffer.revision != buffer.revision { buffer = document.buffer.frozen() }
        return true
    }

    /// Speech can start after publication. Follow the spoken line if it still exists, keeping the word offset
    /// within it. If the line vanished, leave the live caret where publication put it.
    func updateReadingCaret(at offset: Int) {
        guard let document, document.pageGeneration == documentGeneration else { return }
        let latest = document.buffer
        if latest.revision == buffer.revision { document.position = offset; return }
        guard let index = buffer.lineIndex(at: offset) else { return }
        let old = buffer.lines[index]
        let length = old.end - old.start
        let text = buffer.text.substring(with: NSRange(location: old.start, length: length))
        var best: WebBuffer.Line?
        var sameElement = false
        for line in latest.lines where line.end - line.start == length {
            guard latest.text.compare(text, options: .literal, range: NSRange(location: line.start, length: length)) == .orderedSame else { continue }
            let same = old.element.map { line.element?.isSame($0) == true } ?? false
            if sameElement && !same { continue }
            if let best, same == sameElement, abs(best.start - old.start) <= abs(line.start - old.start) { continue }
            best = line
            sameElement = same
        }
        if let best { document.position = best.start + min(length, max(0, offset - old.start)) }
    }
    public var previousChain: [AXUIElement]?
    public private(set) var chain: [AXUIElement] = []
    /// What the last controlFieldSpeech left ("out of list"): the first words of its prefix, said before the line.
    public private(set) var leaving: [String] = []
    /// The unit this reading moved by (BrowseModeDocument sets it): by character or word, entering and leaving are said
    /// as NVDA says them with extra detail. Nil (say all) reads as by line.
    public var readingUnit: TextUnit?
    /// Whether what the last reading was inside and this one is not is said ("out of list"): by a move only, not a jump.
    public var saysLeaving = false
    public override var speaksFieldsByCharacter: Bool { true }

    public override func storyLength() -> Int { buffer.text.length }
    /// TurnOver's own break between two blocks is not on the page: by character and word it is not there, as NVDA's
    /// buffer has no character between blocks (vbufBase/storage.cpp, NVDA's source on 10 Dec 2026; the owner).
    public override func passesOver(_ offset: Int) -> Bool { buffer.isOwnBreak(at: offset) }
    public override func characterOffsets(_ offset: Int) -> (Int, Int) {
        CharacterBoundaries.offsets(in: buffer.text, at: offset) ?? (offset, offset)
    }
    public override func textRange(_ s: Int, _ e: Int) -> String {
        let n = buffer.text.length
        let a = max(0, min(s, n)), b = max(a, min(e, n))
        return buffer.text.substring(with: NSRange(location: a, length: b - a))
    }
    public override func caretOffset() -> Int? { document?.position }
    public override func selectionOffsets() -> (Int, Int)? { caretOffset().map { ($0, $0) } }
    public override func setCaretOffset(_ o: Int) {
        guard let document, document.pageGeneration == documentGeneration, document.buffer.revision == buffer.revision else { return }
        document.position = o
    }
    public override func lineOffsets(_ offset: Int) -> (Int, Int)? {
        guard let i = buffer.lineIndex(at: offset) else { return nil }
        let l = buffer.lines[i]
        return (l.start, l.endWithBreak)
    }
    public override func paragraphOffsets(_ offset: Int) -> (Int, Int) {
        let buffer = self.buffer
        guard let index = buffer.lineIndex(at: offset) else { return characterOffsets(offset) }
        let lines = buffer.lines
        var first = index, last = index
        // A soft wrap has no break in the buffer text. A real break ends the paragraph.
        while first > 0, !lines[first - 1].hasBreak, lines[first - 1].end == lines[first].start { first -= 1 }
        while last + 1 < lines.count, !lines[last].hasBreak, lines[last].end == lines[last + 1].start { last += 1 }
        return (lines[first].start, lines[last].endWithBreak)
    }
    /// Say all reads a line at a time, as NVDA does; a long paragraph is wrapped into 100-character lines. Kokoro says
    /// each piece as a whole sentence, so "users of" ended like a full stop (12 Oct 2026: "the say all went a
    /// bit weird"). For Kokoro the pieces of one wrapped line are read together, up to about 600 characters.
    public override func readingChunkOffsets(_ offset: Int) -> (Int, Int) {
        guard KokoroVoice.wanted(reading: true), var i = buffer.lineIndex(at: offset) else { return lineOffsets(offset) ?? characterOffsets(offset) }
        let start = buffer.lines[i].start
        while !buffer.lines[i].hasBreak, i + 1 < buffer.lines.count, buffer.lines[i + 1].start == buffer.lines[i].end,
              buffer.lines[i + 1].end - start <= 600 { i += 1 }
        return (start, buffer.lines[i].endWithBreak)
    }
    public override func sentenceOffsets(_ offset: Int) -> (Int, Int) {
        guard let (ls, le) = lineOffsets(offset) else { return characterOffsets(offset) }
        let line = textRange(ls, le) as NSString
        var found: (Int, Int)?
        let local = offset - ls
        line.enumerateSubstrings(in: NSRange(location: 0, length: line.length), options: [.bySentences, .substringNotRequired]) { _, r, _, stop in
            if NSLocationInRange(local, r) || r.location > local { found = (ls + r.location, ls + r.location + r.length); stop.pointee = true }
        }
        return found ?? (ls, le)
    }
    public override func formatField(at offset: Int) -> FormatField? {
        var f = FormatField()
        if let s = buffer.segment(at: offset), s.isLink { f.link = true }
        return f
    }
    /// WebKit puts the lang attribute on each element (AXLanguage), not in the text's attributes (measured 6 Oct 2026).
    public override func language(at offset: Int) -> String? { buffer.withSnapshot { element(at: offset)?.string("AXLanguage") } }
    public func element(at offset: Int) -> AXUIElement? {
        buffer.segment(at: offset)?.element ?? buffer.lineIndex(at: offset).flatMap { buffer.lines[$0].element }
    }

    /// The quote level last said, so it is said only when it changes.
    public static var lastQuoteLevel = 0
    /// How deep in quotes the text at `offset` is (WebKit's AXBlockQuoteLevel), nil when the text does not say.
    public func quoteLevel(at offset: Int) -> Int? { (element(at: offset)?.attr("AXBlockQuoteLevel") as? NSNumber)?.intValue }

    /// The line whose break `offset` is, and the line after it: the break belongs to no element that ends with its line,
    /// so a link or a quote ends right after its last character, before the new line (the owner, 10 Dec 2026).
    private func breakAfter(_ offset: Int) -> (line: Int, next: Int)? {
        guard let i = buffer.lineIndex(at: offset), buffer.lines[i].hasBreak, offset == buffer.lines[i].end, i + 1 < buffer.lines.count else { return nil }
        return (i, i + 1)
    }

    /// The quote level at `offset`, a line's break taking the shallower of its two sides.
    public func quoteLevelHere(at offset: Int) -> Int? {
        guard let b = breakAfter(offset) else { return quoteLevel(at: offset) }
        let here = quoteLevel(at: offset) ?? 0, next = quoteLevel(at: buffer.lines[b.next].start) ?? 0
        return min(here, next)
    }

    /// VoiceOver's order: whether a list's own start line (end false) or end line (end true) comes right after line `i`,
    /// past blank lines. Reading back up through that line already said the list, so the reading above it does not say
    /// "end of list" again, nor the last item "list with 3 items" (the owner, 9 Dec 2026).
    private func boundaryFollows(_ el: AXUIElement, line i: Int, end: Bool) -> Bool {
        var k = i + 1
        while k < buffer.lines.count, k <= i + 50 {
            let l = buffer.lines[k]
            if let b = l.boundary {
                if b.isSame(el), l.boundaryIsEnd == end { return true }
            } else if !textRange(l.start, l.end).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
            k += 1
        }
        return false
    }

    /// A quick-navigation landing (Phrases.landing): in VoiceOver's order its words come first, then what it is, a
    /// link's role included; read by line, word or character, what it is comes first, a form control's role excepted.
    public var isLanding = false

    public override func controlFieldSpeech() -> (prefix: [String], text: String?) {
        let fields = buffer.withSnapshot { controlFieldSpeechInSnapshot() }
        leadingFields = isLanding ? 0 : fields.prefix.count
        return fields
    }
    /// In VoiceOver's order, what a line is inside (a heading, a list, a table, a landmark) is still said before its
    /// words, so where the reading is is known at once; only a control's role and a link follow the words, as in
    /// VoiceOver (the owner, 8 Dec 2026). Those are not in the prefix in that order: they go with the words.
    private var leadingFields = 0
    public override var leadingFieldCount: Int { leadingFields }
    private func controlFieldSpeechInSnapshot() -> (prefix: [String], text: String?) {
        pendingTones.removeAll()
        leaving = []
        guard let i = buffer.lineIndex(at: start) else { return ([], nil) }
        let line = buffer.lines[i]
        var prefix: [String] = []
        // Containers entered by any line inside the range (a heading's line carries "heading level 2").
        var entering: [AXUIElement] = []
        var j = i
        while j < buffer.lines.count, buffer.lines[j].start < end { entering.append(contentsOf: buffer.lines[j].entering); j += 1 }
        // What the last reading was inside: nil when there was none, or the chain was reset (a jump, a new page), so
        // nothing is known to have been left. A real reading's chain always holds the page itself, so it is never empty.
        let known = previousChain.flatMap { $0.isEmpty ? nil : $0 }
        // By character or word (NVDA's extraDetail): what is entered and left is said, a link included, and nothing is
        // said again for being still inside it.
        let extraDetail = readingUnit == .character || readingUnit == .word
        let link = buffer.segment(at: start).flatMap { $0.isLink ? $0.link : nil }
        let stack = line.inside + (link.map { [$0] } ?? [])
        // A data table the line is in: its size on arrival and its row as it changes (WebTableNews); the table and the row
        // join the chain so the next reading knows them, and every reset of the chain resets them too. With them, every
        // announced element the line is inside (NVDA's control field stack), for what the next reading enters and leaves.
        // A control line's own control is in it too: by character and word in VoiceOver's order its start and end are
        // boundaries (BoundaryStops); nothing else says a control as entered or left.
        let control = line.isControl ? line.element.map { [$0] } ?? [] : []
        chain = [buffer.webArea] + stack + entering + control + [line.table, line.row].compactMap { $0 }
        // By character, a break on the page (a <br>) is outside what ends with its line: only what the next line is in too
        // holds it (TurnOver's own breaks between blocks are passed over, BrowseMode.move).
        let atBreak = extraDetail ? breakAfter(start) : nil
        if let b = atBreak {
            let next = buffer.lines[b.next]
            let nextLink = buffer.segment(at: next.start).flatMap { $0.isLink ? $0.link : nil }
            let nextControl = next.isControl ? next.element.map { [$0] } ?? [] : []
            let nextChain = [buffer.webArea] + next.inside + (nextLink.map { [$0] } ?? []) + next.entering + nextControl + [next.table, next.row].compactMap { $0 }
            chain = chain.filter { el in nextChain.contains { $0.isSame(el) } }
        }
        let tableBegins = line.table.map { t in entering.contains { $0.isSame(t) } } ?? false
        var tableSaid = false
        func sayTable() {
            guard !tableSaid else { return }
            tableSaid = true
            let n = WebTableNews.news(table: line.table, row: line.row, previousChain: previousChain, beginsHere: tableBegins)
            if n.tone { pendingTones.append { Tones.table() } }
            prefix.append(contentsOf: n.words)
        }
        let wholeLine = start <= line.start && end >= line.end
        // Leaving, as NVDA says it: "out of list" for each container the last reading was inside and this one is not,
        // innermost first, before the words in either order of roles (leadingFieldCount); by character or word also
        // "out of link", "out of heading" and landmarks.
        if wholeLine || extraDetail, saysLeaving, let known {
            // A list's own end line ("end of list") says its leaving itself.
            let endsHere = line.boundaryIsEnd ? line.boundary : nil
            for el in known.reversed() where !el.isSame(buffer.webArea) && !chain.contains(where: { $0.isSame(el) }) && !(endsHere?.isSame(el) ?? false) && !boundaryFollows(el, line: i, end: false) {
                if WebTextInfo.reporting(for: el).0 == .speech, let s = WebTextInfo.describeLeaving(el, byCharacter: extraDetail), !leaving.contains(s) { leaving.append(s) }
            }
        }
        // A table begun on an earlier line holds everything entered on this one, so its news comes first.
        if line.table != nil, !tableBegins { sayTable() }
        // Entering: what begins on the lines read, and, after a reading outside it, what the line is inside (reading up
        // into a list's last item says the list, as NVDA does). A whole line read inside a single-line field says the field
        // even when the last reading was inside it too (NVDA's start_inControlFieldStack): each line of a wrapped heading
        // says "heading level 2". By word it is not repeated.
        // A link by character (and by word in VoiceOver's order) is said here; otherwise where it begins among the words (below).
        var fields = entering
        if wholeLine || known != nil {
            for el in line.inside.reversed() where !fields.contains(where: { $0.isSame(el) }) { fields.insert(el, at: 0) }
        }
        // In VoiceOver's order a link is entered by word too as a stop of its own, before its first word (the owner, 8 Dec 2026).
        let linkStops = readingUnit == .character || (readingUnit == .word && config.documentFormatting.rolesAfterText)
        if linkStops, let link, !fields.contains(where: { $0.isSame(link) }) { fields.append(link) }
        // A form control by character: "button", "check box not checked" as its first character is reached, as a link.
        if readingUnit == .character, atBreak == nil, line.isControl, let c = line.element, !fields.contains(where: { $0.isSame(c) }) { fields.append(c) }
        if atBreak != nil { fields.removeAll { el in !chain.contains { $0.isSame(el) } } }
        // A list's own start line ("list with 3 items") says the list itself.
        if let b = line.boundary, !line.boundaryIsEnd { fields.removeAll { $0.isSame(b) } }
        for el in fields {
            let single = PresentationCategory.of(el) == .singleLine
            let begins = entering.contains { $0.isSame(el) }
            let wasIn = previousChain?.contains { $0.isSame(el) } ?? false
            if wholeLine && single && !extraDetail {
                // Said on every line it is on.
            } else if begins {
                if wasIn { continue }
            } else if known == nil || wasIn || boundaryFollows(el, line: i, end: true) {
                continue
            }
            if let t = line.table, el.isSame(t) { sayTable(); continue }
            let (mode, tone) = WebTextInfo.reporting(for: el)
            switch mode {
            case .off: continue
            case .tone: if let tone { pendingTones.append(tone) }
            case .speech: if let s = WebTextInfo.describe(el, forEntering: true), prefix.last != s { prefix.append(s) }
            }
        }
        // Quote levels (Mail's quoted replies): WebKit gives each piece of text its level, AXBlockQuoteLevel, which is
        // what VoiceOver reads; Mail's quotes carry no container TurnOver could see (a tester, 7 Oct 2026: none said).
        // Said as the level changes, as VoiceOver does.
        if let lvl = atBreak != nil ? quoteLevelHere(at: start) : quoteLevel(at: start), lvl != Self.lastQuoteLevel {
            if lvl > 0 {
                switch config.documentFormatting.blockQuotes {
                case .speech: prefix.append(String(localized: "quote level \(String(lvl))", comment: "How deep a quote is in a Mail message"))
                case .tone: pendingTones.append { Tones.blockQuote() }
                case .off: break
                }
            } else if wholeLine || extraDetail, saysLeaving, known != nil, Self.lastQuoteLevel > 0, config.documentFormatting.blockQuotes == .speech {
                // Out of the quote, as editable text says it (WebTextInfo) and NVDA says "out of block quote".
                leaving.append(config.documentFormatting.rolesAfterText
                    ? String(localized: "end of quote", comment: "VoiceOver's words as the caret leaves a quote")
                    : String(localized: "out of quote", comment: "The caret left a quote"))
            }
            Self.lastQuoteLevel = lvl
        }
        prefix = leaving + prefix
        // By character only what was entered and left: the character itself is spelled, and a control's role is not
        // said on each of its letters.
        if readingUnit == .character { return (prefix, nil) }
        if line.isControl {
            // "button Create", then its states and value (NVDA's control field, role first).
            let role = line.fields.first.map { [$0] } ?? []
            let rest = Array(line.fields.dropFirst())
            let name = textRange(start, end).trimmingCharacters(in: .whitespacesAndNewlines)
            // VoiceOver's order: "Create, button", then its states. By word only the word: the control's start and end
            // are stops of their own (BoundaryStops), not said on each of its words (the owner, 9 Dec 2026).
            if config.documentFormatting.rolesAfterText, readingUnit == .word { return (prefix, name) }
            if config.documentFormatting.rolesAfterText {
                return (prefix, ([name] + role.map { Speech.ui($0) } + rest).filter { !$0.isEmpty }.joined(separator: Speech.partMark))
            }
            return (prefix + role, (name + (rest.isEmpty ? "" : Speech.partMark + rest.joined(separator: Speech.partMark))))
        }
        // Links inline.
        let linkMode = config.documentFormatting.links
        var pieces: [String] = []
        var lastLink: AXUIElement?
        var linkToneQueued = false
        var cursor = start
        for s in buffer.segments where s.end > start && s.start < end {
            if s.start > cursor { pieces.append(textRange(cursor, s.start)) }
            let a = max(s.start, start), b = min(s.end, end)
            // A word or character inside a link that began before it (reading "about us" word by word): the link was
            // said on its first word, not again on each (a tester, 7 Oct 2026). A line that starts part way through a
            // link still says it.
            let insideEarlierLink = s.start < start && start > line.start
            // Reading, a link says itself before its words in every order (the owner, 9 Dec 2026); a landing in
            // VoiceOver's order says it after them.
            let after = config.documentFormatting.rolesAfterText && isLanding
            if s.isLink, !insideEarlierLink, lastLink.map({ !$0.isSame(s.element) }) ?? true {
                switch linkMode {
                // By word in VoiceOver's order the link was a stop of its own (BoundaryStops).
                case .speech: if !after, !(config.documentFormatting.rolesAfterText && readingUnit == .word) { pieces.append(" " + Speech.ui(Role.link.displayString) + " ") }
                // Once a line: the sounds all play together, before the words, so a line of ten links restarted the
                // same sound ten times at once (MacRumors' lines, where "the link sound hangs", 14 Nov 2026).
                case .tone: if !linkToneQueued { pendingTones.append { Tones.link() }; linkToneQueued = true }
                case .off: break
                }
            }
            lastLink = s.isLink ? s.element : nil
            pieces.append(textRange(a, b))
            // VoiceOver's order: "About us, link", where the link ends (once, on the piece that ends it). A link is a
            // single-line field: a whole line of one that wraps on says it too, as each of its lines does in NVDA.
            if after, readingUnit != .word, s.isLink, linkMode == .speech, s.end <= end || wholeLine, !(s.start < start && start > line.start && s.end > end) {
                pieces.append(", " + Speech.ui(Role.link.displayString) + " ")
            }
            cursor = b
        }
        if cursor < end { pieces.append(textRange(cursor, end)) }
        return (prefix, pieces.joined().replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces))
    }
}
