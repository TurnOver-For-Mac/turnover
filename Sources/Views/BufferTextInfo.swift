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

    public override func storyLength() -> Int { buffer.text.length }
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
    static var lastQuoteLevel = 0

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
        guard let i = buffer.lineIndex(at: start) else { return ([], nil) }
        let line = buffer.lines[i]
        var prefix: [String] = []
        // Containers entered by any line inside the range (a heading's line carries "heading level 2").
        var entering: [AXUIElement] = []
        var j = i
        while j < buffer.lines.count, buffer.lines[j].start < end { entering.append(contentsOf: buffer.lines[j].entering); j += 1 }
        // A data table the line is in: its size on arrival and its row as it changes (WebTableNews); the table and the row
        // join the chain so the next reading knows them, and every reset of the chain resets them too.
        chain = entering + [line.table, line.row].compactMap { $0 }
        let tableBegins = line.table.map { t in entering.contains { $0.isSame(t) } } ?? false
        func sayTable() {
            let n = WebTableNews.news(table: line.table, row: line.row, previousChain: previousChain, beginsHere: tableBegins)
            if n.tone { pendingTones.append { Tones.table() } }
            prefix.append(contentsOf: n.words)
        }
        // A table begun on an earlier line holds everything entered on this one, so its news comes first.
        if line.table != nil, !tableBegins { sayTable() }
        // A whole line read inside a single-line field entered on an earlier line says the field again, as NVDA does
        // (start_inControlFieldStack): each line of a wrapped heading says "heading level 2". By word it is not repeated.
        let wholeLine = start <= line.start && end >= line.end
        if wholeLine {
            for el in line.inside where PresentationCategory.of(el) == .singleLine && !entering.contains(where: { $0.isSame(el) }) {
                let (mode, tone) = WebTextInfo.reporting(for: el)
                switch mode {
                case .off: continue
                case .tone: if let tone { pendingTones.append(tone) }
                case .speech: if let s = WebTextInfo.describe(el, forEntering: true), prefix.last != s { prefix.append(s) }
                }
            }
        }
        for el in entering {
            if let t = line.table, el.isSame(t) { sayTable(); continue }
            if let prev = previousChain, prev.contains(where: { $0.isSame(el) }) { continue }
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
        if let lvl = (element(at: start)?.attr("AXBlockQuoteLevel") as? NSNumber)?.intValue, lvl != Self.lastQuoteLevel {
            if lvl > 0 {
                switch config.documentFormatting.blockQuotes {
                case .speech: prefix.append(String(localized: "quote level \(String(lvl))", comment: "How deep a quote is in a Mail message"))
                case .tone: pendingTones.append { Tones.blockQuote() }
                case .off: break
                }
            }
            Self.lastQuoteLevel = lvl
        }
        if line.isControl {
            // "button Create", then its states and value (NVDA's control field, role first).
            let role = line.fields.first.map { [$0] } ?? []
            let rest = Array(line.fields.dropFirst())
            let name = textRange(start, end).trimmingCharacters(in: .whitespacesAndNewlines)
            // VoiceOver's order: "Create, button", then its states.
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
                case .speech: if !after { pieces.append(" " + Speech.ui(Role.link.displayString) + " ") }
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
            if after, s.isLink, linkMode == .speech, s.end <= end || wholeLine, !(s.start < start && start > line.start && s.end > end) {
                pieces.append(", " + Speech.ui(Role.link.displayString) + " ")
            }
            cursor = b
        }
        if cursor < end { pieces.append(textRange(cursor, end)) }
        return (prefix, pieces.joined().replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces))
    }
}
