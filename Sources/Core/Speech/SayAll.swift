// SPDX-License-Identifier: GPL-3.0-or-later
// Say All (NVDA: speech.sayAll). Reads from the caret to the end, a reading
// chunk (paragraph) at a time, keeping a few chunks queued in the player. As
// each chunk starts to play, the caret is moved to it, so stopping leaves the
// caret where the reading was.
import Foundation
import ApplicationServices
import AppKit

public enum SayAll {
    /// The containers the last chunk from the reading view was in, so that a chunk in a table says only what changed,
    /// as arrowing does: with none, each chunk would say the table's size again (WebTableNews; review, 26 Nov 2026).
    private static var lastWebChain: [AXUIElement]?
    private static var reader: TextInfo? {
        didSet { runningLock.lock(); running = reader != nil; runningLock.unlock() }
    }
    // Read on the keyboard thread; the reader itself is only touched on main (E6 audit, 4 Oct 2026).
    private static let runningLock = NSLock()
    private static var running = false
    private static var buffered = 0
    private static var blanks = 0
    private static let maxBuffered = 3
    /// The stretch of the story being heard now, for stopping on the word reached (18 Oct 2026).
    private static var hearing: (obj: TurnOverObject, start: Int, end: Int, webRange: BufferTextInfo?)?
    private static var stopPoint: (obj: TurnOverObject, offset: Int, webRange: BufferTextInfo?)?
    private static var firstChunk = true
    private static var generation = 0
    package static var localReaderIsRunning: Bool { runningLock.lock(); defer { runningLock.unlock() }; return running }
    public static var isRunning: Bool { localReaderIsRunning || nativeRequest != nil }
    /// Set on the keyboard thread as each key arrives: whether say all was reading when it was pressed. The key stops
    /// say all (on main) before its command is looked up, so a style's say-all keys (JAWS: Left and Right go back and
    /// on, Page Up and Down change the speed) ask this instead of isRunning.
    nonisolated public static let keyArrivedDuringSayAll = Locked(false)
    /// JAWS: Page Up and Page Down during say all change the speed for this say all only. Nil when unchanged.
    private static var sayAllRate: Float?
    private static var continuing = false

    /// Native continuous reading outside Safari starts at VoiceOver’s own cursor.
    package static var readWithVoiceOver: ((@escaping @Sendable () -> Bool, @escaping (Bool) -> Void) -> Void)?
    // The commander acknowledges the request but exposes neither word position nor
    // an end notification. Bound our claim, even if the reply never arrives.
    nonisolated private static let nativeID = Locked<UUID?>(nil)
    private static var nativeRequest: UUID? {
        get { nativeID.value }
        set { nativeID.value = newValue }
    }
    package private(set) static var nativeAccepted = false
    package static func finishNativeReading() {
        let source = nativeRequest?.uuidString
        nativeRequest = nil
        nativeAccepted = false
        // Discard only our queued text. Playback already accepted belongs to VoiceOver.
        if let source { Speech.voiceOverSession?.cancel(source: source) }
    }
    private static func expire(_ request: UUID, after seconds: Double, accepted: Bool) {
        onMain(after: seconds) {
            guard nativeRequest == request, nativeAccepted == accepted else { return }
            finishNativeReading()
        }
    }

    private static func safariBrowsePage(for object: TurnOverObject) -> BrowseModeDocument? {
        guard let document = API.focusTreeInterceptor, !document.passThrough,
              object.isSameElement(as: document.webArea),
              VoiceOverSpeak.frontPid() == document.webArea.pid,
              NSRunningApplication(processIdentifier: document.webArea.pid)?.bundleIdentifier == "com.apple.Safari"
        else { return nil }
        return document
    }

    private static func mouseDowns() -> [UInt32] {
        [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown].map {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: $0)
        }
    }

    package static func readFromCursor() {
        if Speech.usesVoiceOverVoice, let document = API.focusTreeInterceptor,
           let page = safariBrowsePage(for: document.rootObject) {
            startPageReading(page, from: page.makeTextInfo(.caret) as? BufferTextInfo)
            return
        }
        if startVoiceOverReading() { return }
        guard let obj = API.caretObject else { return }
        readText(from: obj)
    }

    // A request can wait for the next part of the page, but must not outlive
    // the page, an intervening gesture or a switch to another reader.
    package static func startPageReading(_ page: BrowseModeDocument, from range: BufferTextInfo?) {
        stop()
        guard Speech.usesVoiceOverVoice, !Speech.isPrivateNow,
              Speech.mode == .talk || Speech.mode == .onDemand else { return }
        guard Speech.voiceOverReady, let range else { Tones.edge(); return }
        let request = UUID(), keys = ScriptHandler.keysArrivedCount, clicks = mouseDowns()
        let pageID = page.pageGeneration
        nativeRequest = request
        expire(request, after: 12, accepted: false)

        // VoiceOver reports acceptance only. Separate lines would interrupt one
        // another. Send the suffix once and never infer a word or a finish time.
        func sendWhenReady() {
            guard nativeRequest == request else { return }
            guard API.focusTreeInterceptor === page, pageID == page.pageGeneration, !page.passThrough,
                  page.webArea.pid == VoiceOverSpeak.frontPid(), range.obj.isSameElement(as: page.webArea),
                  Speech.usesVoiceOverVoice, Speech.voiceOverReady, !Speech.isPrivateNow,
                  Speech.mode == .talk || Speech.mode == .onDemand,
                  ScriptHandler.keysArrivedCount == keys, mouseDowns() == clicks,
                  range.followReadingOn() else { finishNativeReading(); return }
            let buffer = page.buffer
            if buffer.isLoading {
                onMain(after: 0.05) { sendWhenReady() }
                return
            }
            if buffer.canReadOn {
                let revision = buffer.revision
                buffer.buildMore { _ in
                    guard nativeRequest == request else { return }
                    guard revision != buffer.revision else { finishNativeReading(); Tones.edge(); return }
                    onMain { sendWhenReady() }
                }
                return
            }
            let text = Speech.cleaned(range.textRange(range.start, range.storyLength()))
            guard !text.isEmpty else {
                finishNativeReading()
                Speech.speakOnly(String(localized: "end of document", comment: "Spoken message"))
                return
            }
            let sent = Speech.voiceOverOutput?(text, request.uuidString, { ok in
                onMain { acknowledge(request, accepted: ok) }
            })
            if sent != true { acknowledge(request, accepted: false) }
        }
        sendWhenReady()
    }

    private static func acknowledge(_ request: UUID, accepted: Bool) {
        guard nativeRequest == request else { return }
        guard accepted, Speech.voiceOverReady else {
            finishNativeReading()
            if Speech.voiceOverReady { Tones.edge() }
            return
        }
        nativeAccepted = true
        expire(request, after: 4, accepted: true)
    }

    private static func startVoiceOverReading() -> Bool {
        guard Speech.usesVoiceOverVoice else { return false }
        stop()
        guard !Speech.isPrivateNow, Speech.mode == .talk || Speech.mode == .onDemand else { return true }
        guard Speech.voiceOverReady, let readWithVoiceOver else { Tones.edge(); return true }
        let request = UUID()
        nativeRequest = request
        expire(request, after: 1.5, accepted: false)
        readWithVoiceOver({ nativeID.value == request }) { ok in
            acknowledge(request, accepted: ok)
        }
        return true
    }

    // An explicit review range cannot be converted into the VoiceOver cursor.
    // Never start from an unrelated position or manufacture progress callbacks.
    private static func declinePositionedRead() -> Bool {
        guard Speech.usesVoiceOverVoice else { return false }
        stop()
        guard !Speech.isPrivateNow, Speech.mode == .talk || Speech.mode == .onDemand else { return true }
        if Speech.voiceOverReady {
            Speech.speakMessage(String(localized: "Read All with VoiceOver starts at the VoiceOver cursor. It cannot start at this position.", comment: "Positioned reading unavailable"))
        } else { Tones.edge() }
        return true
    }

    public static func readText(from obj: TurnOverObject) {
        // Automatic reading of the current page starts at the reader's cursor.
        // An explicit review position still needs the positioned path below.
        if Speech.usesVoiceOverVoice {
            if let page = safariBrowsePage(for: obj) {
                startPageReading(page, from: page.makeTextInfo(.caret) as? BufferTextInfo)
                return
            }
            guard obj.pid == VoiceOverSpeak.frontPid(),
                  obj.isSameElement(as: API.caretObject) || obj.isSameElement(as: API.focusTreeInterceptor?.rootObject) else {
                _ = declinePositionedRead()
                return
            }
            _ = startVoiceOverReading()
            return
        }
        guard let info = try? obj.makeTextInfo(.caret) else { stop(); Speech.speakMessage(String(localized: "no text", comment: "Spoken message")); return }
        readText(info: info)
    }

    /// Where each chunk read is reported: nil moves the caret (NVDA's CURSOR.CARET); the review cursor passes its own
    /// (NVDA's CURSOR.REVIEW, NVDA+Shift+A), so the caret stays put.
    private static var lineReached: ((TextInfo) -> Void)?

    public static func readText(info: TextInfo, lineReached reached: ((TextInfo) -> Void)? = nil) {
        if Speech.usesVoiceOverVoice, let range = info as? BufferTextInfo,
           let page = safariBrowsePage(for: range.obj) {
            // Honour the review start. No per-line callback is possible with this voice.
            startPageReading(page, from: range.copy())
            return
        }
        if declinePositionedRead() { return }
        stop()
        // A new say all reads at the usual speed; one carried on by the say-all keys keeps the speed they set.
        if !continuing, sayAllRate != nil { sayAllRate = nil; Speech.player.rate = config.speech.rate }
        if let r = sayAllRate { Speech.player.rate = r }
        lineReached = reached
        reader = info
        buffered = 0
        generation += 1
        lastWebChain = nil
        firstChunk = true
        hearing = nil
        Log.io("say all from \(info.start)")
        nextLine(generation)
    }

    private static func nextLine(_ gen: Int) {
        guard gen == generation, let r = reader else { return }
        let delta = r.move(.readingChunk, 1, endPoint: .end)
        if delta <= 0 { finish(gen); return }
        let bookmark = r.bookmark
        let obj = r.obj
        let chunk = r.copy()
        let webRange = chunk as? BufferTextInfo
        webRange?.previousChain = lastWebChain
        r.collapse(toEnd: true)
        var blank = false
        let text = Speech.textInfoSpeech(chunk, unit: .readingChunk, reason: .sayAll, onlyBlank: &blank)
        if let webRange { lastWebChain = webRange.chain }
        nonisolated(unsafe) let tones = Speech.takeSayAllTones()   // sounded as this chunk starts, below (run on main there)
        // By TurnOver's own mark for an empty range, not by the words: a paragraph that is just "blank" is read.
        if blank || Speech.cleaned(text).isEmpty {
            // Empty paragraphs are skipped, but not endlessly without yielding. (They never counted as queued speech:
            // counting them left "end of document" unsaid and the next arrow resuming say all, 8 Oct 2026.)
            blanks += 1
            if blanks < 50 { nextLine(gen) } else { blanks = 0; DispatchQueue.main.async { nextLine(gen) } }
            return
        }
        blanks = 0
        buffered += 1
        Speech.readingNow = true
        defer { Speech.readingNow = false }
        let language = chunk.language()
        // The natural voice's first words come sooner from a first sentence than from a whole paragraph: the opening
        // paragraph is read as its first sentence, then the rest (18 Oct 2026).
        var parts = [text]
        if firstChunk, KokoroVoice.wanted(reading: true), text.count > 160, let cut = firstSentenceEnd(text) {
            parts = [String(text[..<cut]), String(text[cut...])].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        firstChunk = false
        let total = max(1, parts.reduce(0) { $0 + $1.count })
        var before = 0
        for (i, part) in parts.enumerated() {
            let from = bookmark.start + (bookmark.end - bookmark.start) * before / total
            before += part.count
            let to = bookmark.start + (bookmark.end - bookmark.start) * before / total
            let isFirst = i == 0, isLast = i == parts.count - 1
            Speech.enqueue(part, language: language, onStart: {
                DispatchQueue.main.async {
                    guard gen == generation else { return }
                    hearing = (obj, from, to, webRange)
                    guard isFirst else { return }
                    tones.forEach { $0() }
                    // NVDA: lineReached — move the caret to the chunk now being spoken.
                    if let webRange {
                        if let r = lineReached { r(webRange.copy()) }
                        else { webRange.updateReadingCaret(at: bookmark.start) }
                    } else if let at = try? obj.makeTextInfo(.bookmark(bookmark)) {
                        if let r = lineReached { r(at) } else { at.updateCaret() }
                    }
                    buffered -= 1
                    nextLine(gen)
                }
            }, completion: { finished in
                if !finished, isLast { DispatchQueue.main.async { if gen == generation { stop() } } }
            })
        }
        if buffered < maxBuffered { DispatchQueue.main.async { nextLine(gen) } }
    }

    /// The say all whose read on of a long page waits for its next turn: the one that goes on with it, so other calls
    /// at the end (the last chunks starting) don't each read for two seconds as well.
    private static var readOnWaiting: Int?

    private static func finish(_ gen: Int) {
        guard gen == generation else { return }
        // At a long page's edge, join a publication only if the text already read is still its prefix.
        // A refresh can change the prefix while the pinned reader finishes speaking it.
        if let webRange = reader as? BufferTextInfo, let buffer = (webRange.obj as? WebArea)?.document?.buffer {
            let previousLength = webRange.storyLength()
            if webRange.followReadingOn() {
                if webRange.storyLength() > previousLength { nextLine(gen); return }
                if buffer.canReadOn { readOn(buffer, generation: gen); return }
            }
        }
        // The app may go on (Kindle's next page): reader is kept, so a key still stops say all while it turns.
        if buffered == 0, let obj = reader?.obj,
           AppModuleHandler.shared.appModule(for: obj.pid).sayAllReachedEnd(obj, resume: { info in
               guard gen == generation else { return }
               readText(info: info)
           }) {
            Log.io("say all: the app carries on"); return
        }
        if buffered == 0 { reader = nil; restoreRate(); Speech.speakOnly(String(localized: "end of document", comment: "Spoken message")); Log.io("say all finished") }   // (queued as the last line starts: on the display it hid that line)
        // Otherwise the last chunk's onStart will call nextLine again and land here with buffered 0.
    }

    private static func readOn(_ buffer: WebBuffer, generation gen: Int) {
        guard readOnWaiting != gen else { return }
        readOnWaiting = gen
        if buffer.isLoading {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if readOnWaiting == gen { readOnWaiting = nil }
                finish(gen)
            }
            return
        }
        buffer.buildMore { _ in
            if readOnWaiting == gen { readOnWaiting = nil }
            finish(gen)
        }
    }

    /// The end of the first sentence (after its full stop, question or exclamation mark and the space after).
    private static func firstSentenceEnd(_ text: String) -> String.Index? {
        guard let re = try? NSRegularExpression(pattern: #"[.!?…]["'”’)]?\s+"#),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.range.location > 20, let r = Range(m.range, in: text) else { return nil }
        return r.upperBound
    }

    /// Asked just before a key cancels speech: where in the story the reading had got to, by how far through the
    /// part being heard the voice was (the speech player's progress), back to the start of that word.
    public static func noteStopPoint() {
        guard localReaderIsRunning else { stopPoint = nil; return }
        let progress = Speech.player?.progressOfCurrent()
        Log.io("say all: stop point: hearing \(hearing.map { "\($0.start)-\($0.end)" } ?? "none"), progress \(progress.map { String(format: "%.2f", $0) } ?? "none")")
        guard lineReached == nil, let h = hearing, let p = progress else { stopPoint = nil; return }
        var at = h.start + Int(Double(h.end - h.start) * p)
        let spoken = h.webRange?.textRange(h.start, h.end)
            ?? (try? h.obj.makeTextInfo(.bookmark(Bookmark(start: h.start, end: h.end))))?.text
        if let spoken {
            let text = spoken as NSString
            var i = min(max(0, at - h.start), text.length)
            while i > 0, let u = Unicode.Scalar(text.character(at: i - 1)), !CharacterSet.whitespacesAndNewlines.contains(u) { i -= 1 }
            at = h.start + i
        }
        stopPoint = (h.obj, at, h.webRange)
    }

    public static func stop(byGesture: Bool = false) {
        finishNativeReading()
        guard reader != nil else { return }
        generation += 1
        reader = nil
        restoreRate()
        buffered = 0
        hearing = nil
        // A key stopped it: the caret goes to the word the voice had reached, not the start of its paragraph.
        if byGesture, let s = stopPoint {
            if let range = s.webRange { range.updateReadingCaret(at: s.offset) }
            else if let at = try? s.obj.makeTextInfo(.bookmark(Bookmark(start: s.offset, end: s.offset))) { at.updateCaret() }
            Log.io("say all stopped at \(s.offset)")
        } else { Log.io("say all stopped") }
        stopPoint = nil
    }

    /// NVDA: willSayAllResume — a script that resumes Say All should not speak its unit.
    /// Set by the script handler while a key that resumes say all runs (the arrows in a page during say all): the
    /// line is read once, by say all as it carries on, not by the key too (it was said twice, in two voices with
    /// Kokoro, 12 Oct 2026).
    public static var resuming = false
    public static func willResume(_ gesture: KeyboardGesture) -> Bool { resuming }

    /// The user's own speed back once say all ends; the say-all speed is kept for carrying on.
    private static func restoreRate() {
        if sayAllRate != nil { Speech.player.rate = config.speech.rate }
    }

    /// JAWS's say-all keys: Left and Right go back or on a sentence from where the reading had got to (the key put the
    /// caret there as it stopped say all), and say all carries on from there.
    public static func carryOn(bySentences direction: Int) {
        guard let obj = API.caretObject, let at = try? obj.makeTextInfo(.caret) else { return }
        at.collapse()
        if direction != 0 {
            // Back: to the start of this sentence first, then one more if already there (as rewinding feels).
            if direction < 0 {
                let start = at.copy(); start.expand(.sentence); start.collapse()
                if start.compareEndPoints(at, .startToStart) < 0 { at.setEndPoint(start, .startToStart); at.collapse() } else { _ = at.move(.sentence, -1) }
            } else { _ = at.move(.sentence, 1) }
        }
        continuing = true
        readText(info: at)
        continuing = false
    }

    /// JAWS's Page Up and Page Down during say all: faster or slower for this say all only, carrying on from where it
    /// had got to.
    public static func changeRate(by delta: Float) {
        let r = min(1.0, max(0.1, (sayAllRate ?? config.speech.rate) + delta))
        sayAllRate = r
        Speech.player.rate = r
        Log.io("say all: rate \(Int((r * 100).rounded())) for this say all")
        carryOn(bySentences: 0)
    }
}
