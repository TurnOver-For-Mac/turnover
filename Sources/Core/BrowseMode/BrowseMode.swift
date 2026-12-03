// SPDX-License-Identifier: GPL-3.0-or-later
// Browse mode (NVDA: browseMode.BrowseModeDocumentTreeInterceptor + cursorManager).
//
// In a web document the reader owns a virtual caret: arrows read by line, word
// and character without the page seeing the keys; single letters jump to the
// next heading, link, button, list…; Enter activates what the caret is on. A
// focusable control that gains focus (an edit field) switches to focus mode,
// where keys pass through again; Caps+Space switches by hand; Escape returns.
//
// A browse mode document is a tree interceptor: it answers scripts and sees
// events for every object inside its web area, before the object itself.
import Foundation
import ApplicationServices
import AppKit
import TurnOverAX

/// A key the page should answer (Tab), and no news from the application after it: the page is stuck (the freeze
/// tests, 4 Oct 2026: runs of silent Tabs). Says "page not responding", at most every 5 s.
public enum PageWatch {
    static var lastSpoken = Date.distantPast
    package struct WaitingKeys {
        private var pid: pid_t?
        private var waitingSince: Date?
        private var unanswered = 0
        private var generation = 0

        package init() {}

        package mutating func keySent(to pid: pid_t, at now: Date, lastNews: Date) -> Int {
            let continuingSilence = self.pid == pid
                && waitingSince.map { lastNews < $0 } == true
            if continuingSilence {
                unanswered += 1
            } else {
                generation += 1
                self.pid = pid
                waitingSince = now
                unanswered = 1
            }
            return generation
        }

        package mutating func focusAnswered(by pid: pid_t) {
            guard self.pid == pid else { return }
            generation += 1
            waitingSince = nil
            unanswered = 0
        }

        package mutating func focusQueryReturned(_ status: AXQueryStatus, by pid: pid_t) {
            switch status {
            case .returned(.success),
                 .returned(.noValue),
                 .returned(.attributeUnsupported),
                 .returned(.notImplemented):
                focusAnswered(by: pid)
            default:
                break
            }
        }

        package func unansweredKeys(for pid: pid_t, generation: Int, lastNews: Date) -> Int? {
            guard self.pid == pid,
                  self.generation == generation,
                  let waitingSince,
                  lastNews < waitingSince,
                  unanswered >= 2 else { return nil }
            return unanswered
        }
    }
    // Package visibility lets replay tests inspect the production focus-reply integration without activating an app.
    package static var waiting = WaitingKeys()

    static func focusQueryReturned(_ status: AXQueryStatus, by pid: pid_t) {
        waiting.focusQueryReturned(status, by: pid)
    }

    public static func keySent(to pid: pid_t) {
        let now = Date()
        let news = AXHandler.shared.lastNewsAt[pid] ?? .distantPast
        let generation = waiting.keySent(to: pid, at: now, lastNews: news)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            let latestNews = AXHandler.shared.lastNewsAt[pid] ?? .distantPast
            guard let unanswered = waiting.unansweredKeys(for: pid, generation: generation, lastNews: latestNews),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  Date().timeIntervalSince(lastSpoken) > 5 else { return }
            lastSpoken = Date()
            Log.io("no news from pid \(pid) after \(unanswered) keys; the page seems stuck")
            Speech.speakMessage(String(localized: "please wait", comment: "Spoken message"))   // the page is busy; "not responding" overstated it
        }
    }
}

public final class BrowseModeDocument: ScriptableObject {
    /// When Tab last moved the focus from the reading position: a container the focus then enters is not announced,
    /// as VoiceOver does not on a page. Safari names a plain group after a heading nearby, and AppleVis's comment
    /// form read "Description of App, grouping" on every Tab into it (9 Oct 2026).
    public static var lastTabFromCaretAt = Date.distantPast
    public let webArea: AXUIElement
    public let bridge: WebDocumentBridge
    /// WebKit answers structural searches; other roots (Music's content pane) are searched in the buffer.
    public lazy var hasWebKitSearch: Bool = {
        if BrowseModeHandler.isChromium(pid: webArea.pid) { return false }   // Chromium answers searches, but TurnOver's buffer is the reliable path
        var names: CFArray?
        return AXUIElementCopyParameterizedAttributeNames(webArea, &names) == .success && ((names as? [String]) ?? []).contains("AXUIElementsForSearchPredicate")
    }()
    /// TurnOver's own copy of the page (NVDA's virtual buffer), rebuilt when the page changes.
    public let buffer: WebBuffer
    /// The virtual caret, an offset in the document. Remembered per page address, so returning to a page
    /// (Back after a link) lands where the reading was, as a file tree keeps its selection.
    public var position: Int = 0 {
        // Not while the page is empty (still arriving after Back): "the top of nothing" overwrote the place it was
        // left, so Back on MacRumors started at the top (3 Oct 2026).
        didSet {
            positionMovedAt = Date()
            itemHeardAlone = nil   // set again by landOnItem; any other move of the position makes it stale
            // A read of the page again goes on at least this far (a long chat read on past its first part, issue 227).
            buffer.readingAt = position
            if buffer.text.length > 0 { BrowseModeHandler.shared.remember(url: lastURL, position: position, text: lineText(at: position)) }
        }
    }
    /// When the reading position last moved: a keyboard focus that moved since (Tab onto a control the buffer does
    /// not hold yet) is what Enter and Space mean.
    var positionMovedAt = Date.distantPast
    /// 25 Nov 2026: the item VO-Right or VO-Left last read alone, while the position has not moved since. VO-Space does not
    /// press a control elsewhere on the line for text that was heard alone ("You can permanently" beside "Delete account").
    public internal(set) var itemHeardAlone: (start: Int, end: Int, isLink: Bool)?
    /// The text of the buffer line at an offset (what Back looks for when the page comes back rearranged).
    func lineText(at offset: Int) -> String {
        guard let i = buffer.lineIndex(at: offset) else { return "" }
        let l = buffer.lines[i]
        guard l.end > l.start, l.end <= buffer.text.length else { return "" }
        return String(buffer.text.substring(with: NSRange(location: l.start, length: min(l.end - l.start, 120))))
    }
    /// WebKit's selection when the document last looked (to notice a find, or a selection the page made).
    var lastWebSelection: (Int, Int)?

    /// Put the virtual caret where WebKit's selection now is, if it moved since last time (NVDA: after Find, the caret
    /// is on the match). Safari's Find leaves the match selected; coming back to the page now reads it.
    @discardableResult
    public func followWebKitSelection(force: Bool = false) -> Bool {
        guard let sel = bridge.selection() else { return false }
        let first = lastWebSelection == nil
        if let last = lastWebSelection, last == sel, !force { return false }
        lastWebSelection = sel
        if first && !force { return false }
        // Find the match by its words in the buffer (WebKit's element at an index and the buffer disagree): the
        // match with what follows it on its line, nearest where it sits in proportion to the page.
        let line = bridge.unitRange("AXLineTextMarkerRangeForTextMarker", at: sel.0) ?? sel
        let lineEnd = max(line.1, sel.1)
        func webText(_ a: Int, _ b: Int) -> String { b > a ? (bridge.range(a, b).map { bridge.string($0) } ?? "") : "" }
        let documentLength = bridge.documentLength()
        let preStart = WebSelectionBounds.moved(sel.0, by: -15, length: documentLength)
        let postEnd = WebSelectionBounds.moved(sel.1, by: 25, length: documentLength)
        let pre = webText(max(line.0, preStart), sel.0)
        let post = webText(sel.0, min(lineEnd, postEnd))
        let guess = WebSelectionBounds.proportionalGuess(position: sel.0, total: documentLength, bufferLength: buffer.text.length)
        func occurrences(_ needle: String) -> [Int] {
            guard !needle.isEmpty, !needle.contains("\n") else { return [] }
            var out: [Int] = []; var from = 0
            while from < buffer.text.length {
                let r = buffer.text.range(of: needle, options: .literal, range: NSRange(location: from, length: buffer.text.length - from))
                if r.location == NSNotFound { break }
                out.append(r.location); from = r.location + 1
            }
            return out
        }
        var hits = occurrences(pre + post).map { $0 + (pre as NSString).length }
        if hits.isEmpty { hits = occurrences(post) }
        if hits.isEmpty { hits = occurrences(webText(sel.0, sel.1)) }
        guard let at = hits.min(by: { abs($0 - guess) < abs($1 - guess) }) else { Log.io("browse mode: WebKit's selection not found in the buffer"); return false }
        position = at
        Log.io("browse mode: to WebKit's selection at \(at)")
        return true
    }

    /// The page address now: Safari reuses one web area across navigations, so this is read each time.
    public var url: String {
        let value = webArea.attr("AXURL")
        return (value as? URL)?.absoluteString ?? (value as? String) ?? ""
    }
    /// What a read of the page's address says: the address, or that no answer came.
    public enum AddressRead: Equatable { case address(String), noAnswer }
    /// The address read for a decision about a new page. No answer is not an empty address: Safari stopped
    /// answering four seconds after a page loaded, the empty answer was taken for a new address, and the page
    /// already read was thrown away, with the reader's place in it (11 Nov 2026).
    package var addressNow: AddressRead {
        let read = webArea.attributeResult("AXURL")
        if read.isNoAnswer { return .noAnswer }
        return .address((read.value as? URL)?.absoluteString ?? (read.value as? String) ?? "")
    }
    /// The page, or its app, is not answering: nothing live is asked of it by a key, and the copy is read.
    package var pageSilent: Bool { AXHealth.isSilent(webArea) || AXHealth.backoff(for: webArea.pid)?.reason == .timeout }
    /// A key is being answered wholly from the copy (readFromCopyIfSilent).
    private var readingFromCopy = false
    /// On a page that is not answering, `body` runs inside the copy, where every question is answered from what was
    /// read and nothing can be asked of the page: true when it did. The web area's own silence does not cover the
    /// elements inside it, and a heading found in the copy was asked for its role live, a full timeout a key (a
    /// review, 11 Nov 2026). False: the page answers (or this is already inside the copy), and the caller goes on.
    func readFromCopyIfSilent(_ body: () -> Void) -> Bool {
        guard !readingFromCopy, pageSilent, !buffer.lines.isEmpty else { return false }
        readingFromCopy = true
        defer { readingFromCopy = false }
        buffer.withSnapshot(body)
        return true
    }
    /// Said for a key that needs the page itself (a press, Tab from the reading position) while it is not answering.
    func sayPageNotResponding() {
        Speech.speakMessage(String(localized: "the page is not responding", comment: "Spoken message: a web page has stopped answering"))
    }
    private var noAnswerLoggedAt = Date.distantPast
    package var lastURL = ""
    /// The name of the script that keeps a typing key with no command from the page; ScriptHandler asks every later
    /// handler before it runs (16 Nov 2026).
    nonisolated public static let trapScriptName = "browseModeTrap"
    /// The focused field's commands that delete text (EditableText): kept from the field in browse mode, as a typing key
    /// is (17 Nov 2026). ScriptHandler gives the trap the key before the field's own command for these alone.
    nonisolated public static let deletingScriptNames: Set<String> = ["caret_backspaceCharacter", "caret_backspaceWord",
        "caret_backspaceLine", "caret_deleteCharacter", "caret_deleteWord"]
    /// Whether the focus's own command for this key deletes text (17 Nov 2026).
    static func focusWouldDelete(_ gesture: KeyboardGesture) -> Bool {
        guard let name = API.focusObject?.script(for: gesture)?.name else { return false }
        return deletingScriptNames.contains(name)
    }
    /// When a letter with no command was last kept from the page in browse mode (any page).
    /// (Any kept typing key sets it now, not only a letter; the name is left as it was.)
    package static var lastLetterKeptAt = Date.distantPast
    /// "browse mode" for a kept key, said at once on the first key of a run (17 Nov 2026). Until then it waited for the
    /// keys to stop for a third of a second, so the word came about 470 ms after a lone key; it waited because every key
    /// cut speech, which InputManager no longer does to this word for a kept key (keptKeySparesSpeech).
    static func sayBrowseModeForKeptKey() {
        let started = Date()
        keptKeyWordSince = started
        Speech.speakMessage(String(localized: "browse mode", comment: "Spoken message"), completion: { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                if keptKeyWordSince == started { keptKeyWordSince = nil }
            } }
        })
    }
    /// When the word for a kept key began, until it ends (17 Nov 2026).
    package static var keptKeyWordSince: Date?
    /// Whether the word for a kept key is still being said. Two seconds at most, should a voice never report its end.
    package static var keptKeyWordIsSpeaking: Bool {
        guard let since = keptKeyWordSince else { return false }
        return Date().timeIntervalSince(since) < 2
    }
    /// Whether this key, about to run `script`, leaves speech alone (17 Nov 2026): a second kept key while the word for
    /// the first is still being said, so the word is neither cut off nor said again. Any other key cuts speech as ever.
    package static func keptKeySparesSpeech(_ script: Script?) -> Bool {
        let kept = script?.name == trapScriptName
        return kept && keptKeyWordIsSpeaking
    }
    package var pageGeneration = 0
    /// The page load whose sound has played (19 Nov 2026): the sound is once per page load (pageGeneration), not once
    /// per empty-to-full publication, which a re-made copy of the same page also was.
    var pageLoadSounded = -1
    var bufferIntent = 0
    /// The newest key waiting for a fresh copy of the page (startCopyWait), 17 Nov 2026.
    var copyWaitTicket = 0
    /// The read on to the bottom of a page read in part that a key started, while it is under way (17 Nov 2026).
    package var bottomReadOn: ReadOnKey?
    /// What a key that reads a long page on saw when it began: the read stops if they change (readOnUntil). A repeat of
    /// the key moves them on (toBottom), 17 Nov 2026.
    @MainActor package final class ReadOnKey {
        var intent: Int
        var keys: Int
        var epoch = 0
        var movedAt = Date.distantPast
        /// False once the read this key began has stopped without finishing (readOnUntil saw another key, page or
        /// position): a repeat of the key then starts the read again (toBottom; review, 20 Nov 2026).
        package var running = true
        init(intent: Int, keys: Int) { self.intent = intent; self.keys = keys }
        /// Whether, since the read began, the only key to arrive is the one asking now, on the same page and reading.
        func repeatedOnce(on page: BrowseModeDocument) -> Bool {
            let stillThePage = API.focusTreeInterceptor === page
            let samePage = page.pageGeneration == epoch
            let readingStayed = page.positionMovedAt == movedAt
            let onlyThisKey = ScriptHandler.keysArrivedCount == keys + 1
            return stillThePage && samePage && readingStayed && onlyThisKey
        }
    }
    /// The page (by its generation) whose end was seen to load more when it was reached, such as a feed or a cinema's
    /// showtimes: quick navigation waits there for the end to be read again before it wraps (quickWrapWaits).
    package var loadsMoreAtItsEnd: Int?
    /// Where the page's end was last scrolled into view and read again in the background after a quick wrap: the page
    /// (by its generation) and the copy's length then. Looked at again only once the page or its copy has changed.
    package var endReachedInBackground: (generation: Int, text: Int)?
    /// 14 Nov 2026: a complete end reread that found no growth lets later forward keys answer from the copy.
    /// Preview replacements may dirty that copy without making it an infinite feed. Any later publication
    /// longer than this certified copy must have its end checked again, even if another owner refreshed it.
    package var endReadWithoutGrowth: (generation: Int, length: Int)?
    var publicationWasEmpty = false
    var publicationAnchor: BrowseModeHandler.Saved?
    var announceWhenReady = false
    // Opted into only by Claude's session shortcuts (14 Nov 2026): the old page must not answer the next key.
    var navigationWaiting = false
    /// 16 Nov 2026: set when Return in Safari's address field gave the keys back to this page and a new one is most likely
    /// on its way: this document is the page being left. Content keys are refused while it stands (BrowseModeEvents).
    /// Separate from the navigation wait, which holds keys and replays them on the same document.
    /// `refused`: how many keys were refused, so the page staying after one is said (16 Nov 2026, review).
    struct PageOnItsWay { let token: Int; let since: Date; var saidAt: Date?; var refused = 0 }
    var pageOnItsWay: PageOnItsWay?
    var pageOnItsWayTicket = 0
    // Claude owns automatic switch speech even after queued content commands have been released.
    package var navigationTitleOwned = false
    /// Read-only, for tests: whether the page is still holding keys for a session switch.
    package var isWaitingForNavigation: Bool { navigationWaiting }
    /// How long live recovery may take after a key; only tests set it (to outlast a slow machine).
    package static var activationRecoveryDeadline: TimeInterval = 0.15
    var navigationRetries: [() -> Void] = []
    var navigationReplaying = false
    var navigationHadCommand = false
    var earlyTitleURL: String?
    let rootRunner = AXWalkRunner<BrowseRootCollection>()
    var discoveringRoot = false
    var followingRootFailure = false

    /// After Back, Forward or a link: a new page in the same web area. Rebuild, and resume where this page was left.
    @discardableResult
    public func refreshIfNavigated(announce: Bool = false) -> Bool {
        // Inside the copy the address is the copy's own, or missing from it: neither says the page has changed.
        if readingFromCopy { return false }
        guard case .address(let now) = addressNow else {
            // Nothing is known: the page read stays, and so does the place in it. Logged once a few seconds.
            if Date().timeIntervalSince(noAnswerLoggedAt) > 5 {
                noAnswerLoggedAt = Date()
                Log.io("browse mode: no answer for the page's address; the page read is kept (\(buffer.lines.count) lines)")
            }
            return false
        }
        guard now != lastURL else { return false }
        let first = lastURL.isEmpty
        if !navigationWaiting {
            earlyTitleURL = nil
            navigationHadCommand = false
        }
        lastURL = now
        endPageOnItsWay(because: "the address changed in this web area")
        rootRunner.cancel(); hiddenRunner.cancel(); hiddenFocus = nil; hiddenKnown = nil; hiddenLearned = nil; hiddenCheckUntil = .distantPast; discoveringRoot = false; followingRootFailure = false; watchingFor = nil
        buffer.newPage()
        pageGeneration += 1
        buffer.build()
        watchWhileFilling()
        if !first {
            // A new page starts in browse mode, as NVDA's new document does. Focus mode carried over from the page
            // before (Google's search box) kept the new page from being announced, and its keys went to the page
            // (a tester, 12 Oct 2026). A page that puts the focus in a field switches again by itself.
            if passThrough { Log.io("browse mode: a new page; focus mode from the last one ended") }
            setPassThrough(false, announce: true)
            disableAutoPassThrough = false
        }
        let saved = BrowseModeHandler.cameBackByHistory ? BrowseModeHandler.shared.savedPosition(for: now) : nil
        let at = resumeOffset(saved)
        position = at
        Log.io("browse mode: page \(Log.words(BrowseModeHandler.shortURL(now))) — resuming at \(position)\(saved == nil ? "" : " (saved \(saved!.offset))")")
        announceWhenReady = announceWhenReady || announce
        if announce, !buffer.lines.isEmpty { announcePage() }
        GoogleDocs.checkSoon(self)
        if !first, buffer.lines.isEmpty, webArea.role != "AXWebArea" { followReplacedRoot(tries: 10) }
        return true
    }

    /// A module's page emptied as it moved on (Kindle's sign-in steps: Continue empties the old frame and a new one
    /// comes a moment later): the window's new page is followed as soon as it is there, rather than at the next key
    /// (Tab after Tab was silent, and Tab bonked, until an arrow found it, 18 Oct 2026).
    func followReplacedRoot(tries: Int) {
        let epoch = pageGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, pageGeneration == epoch, API.focusTreeInterceptor === self, buffer.lines.isEmpty else { return }
            followCurrentRoot { [weak self] followed in
                guard let self, !followed else { return }
                buffer.build()
                if tries > 1 { followReplacedRoot(tries: tries - 1) }
            }
        }
    }
    /// The page last announced (its title and its reading), so a page is announced once as it arrives.
    package var announcedURL = ""

    /// NVDA: a page arriving says its title, then is read (automatic say all, on by default), or, with that off,
    /// its first line (or the line it resumes at).
    func announcePage() {
        guard !navigationWaiting, !navigationTitleOwned else { return }
        announcedURL = lastURL
        // The first of these that says something. Claude's page has its conversation's name as its title and an empty
        // description, and an empty description was taken as the answer: switching conversations never said which
        // one, and the owner read two headings to find he was in the wrong one (14 Nov 2026).
        let title = buffer.withSnapshot { () -> String in
            let description = webArea.string(kAXDescriptionAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines)
            // No description at all: the window's title, as before.
            guard let description else {
                return (webArea.element(kAXWindowAttribute)?.string(kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !description.isEmpty { return description }
            // An empty description: the page's own title (Claude's conversation), where it used to say nothing.
            return (webArea.string(kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !title.isEmpty,
           earlyTitleURL != lastURL { Speech.speakMessage(title) }
        // A command held for Claude's new page owns its reading; automatic first-line speech would pile onto it.
        if navigationHadCommand {
            navigationHadCommand = false
            return
        }
        // 30 Nov 2026 (issue 412): Mail's message with reading on open off waits at its top, unread. The page-loaded
        // sound and the title above stay.
        if MailAppModule.silencesOpening(pid: webArea.pid, isEditable: EditableWebArea.isEditable(webArea)) {
            Log.io("browse mode: Mail's message opened with reading on open off; reading waits at its top")
            position = 0
            return
        }
        if config.virtualBuffers.autoSayAllOnPageLoad {
            // Not a page the focus only passes through: Mail's message pane, on the way to the search field, had the
            // whole message read out (8 Oct 2026).
            let epoch = pageGeneration, intent = bufferIntent, movedAt = positionMovedAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, pageGeneration == epoch, bufferIntent == intent, positionMovedAt == movedAt, !passThrough, API.focusTreeInterceptor === self else { return }
                SayAll.readText(from: self.rootObject)
            }
        } else if let info = makeTextInfo(.bookmark(Bookmark(start: position, end: position))) {
            info.expand(.line); speak(info, unit: .line)
            Hints.schedule(Hints.page)   // not over a say all: only when the page is not being read out
        }
    }

    /// Where to resume on a page: the place it was left, found by its line's text if the page came back rearranged
    /// (YouTube's recommendations), the occurrence nearest where it was.
    func resumeOffset(_ saved: BrowseModeHandler.Saved?) -> Int {
        var at = min(saved?.offset ?? 0, max(0, buffer.text.length - 1))
        if let saved, !saved.text.isEmpty, lineText(at: at) != saved.text {
            let matches = buffer.lines.filter { $0.end > $0.start && $0.end <= buffer.text.length &&
                String(buffer.text.substring(with: NSRange(location: $0.start, length: min($0.end - $0.start, 120)))) == saved.text }
            if let best = matches.min(by: { abs($0.start - saved.offset) < abs($1.start - saved.offset) }) { at = best.start }
        }
        return at
    }

    /// A load notification requests another collection. Publication resumes and announces the page once
    /// content arrives; the notification itself cannot know whether the asynchronous request will find any.
    public func loadedAfterBlank(announce: Bool) {
        guard buffer.lines.isEmpty else { return }
        announceWhenReady = announceWhenReady || announce
        buffer.build()
    }

    let activationRecovery = BrowseActivationRecovery()
    var caretFocusRequest: CaretFocusRequest?
    /// The latest request, kept while its native event may still come (caretFocusRequest is cleared when the
    /// confirmation gives up, which is not the end of the request). Typing keys are held for it (16 Nov 2026).
    package var newestCaretRequest: CaretFocusRequest?
    // Retain requested native events after their caret intent is superseded, until delivered or the page changes.
    var outstandingCaretFocus: [ElementKey: CaretFocusRequest] = [:]
    /// NVDA's passThrough: true is focus mode (keys go to the application).
    public var passThrough = false
    /// NVDA+Shift+Space: single-letter navigation on or off for this page (off: the letters go to the page).
    public var singleLetterNavigation = true
    public var disableAutoPassThrough = false
    var lastQuickNavTarget: AXUIElement?
    static let controlRoles: Set<String> = ["AXTextField", "AXTextArea", "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXSlider", "AXIncrementor", "AXMenuButton", "AXLink"]
    /// The containers the last reading was inside (NVDA: the control field stack between reads).
    var lastChain: [AXUIElement] = []

    func speak(_ info: TextInfo, unit: TextUnit) {
        if let w = info as? WebTextInfo { w.previousChain = lastChain }
        if let b = info as? BufferTextInfo { b.previousChain = lastChain }
        Speech.speakTextInfo(info, unit: unit, reason: .caret)
        if let w = info as? WebTextInfo { lastChain = w.chain }
        if let b = info as? BufferTextInfo { lastChain = b.chain; followProgress(in: b) }
    }

    /// A progress bar read on the page is followed as it moves (ProgressWatch), as one the focus reads is. Known by its
    /// line's role, so the lines read ask the page nothing. (Say all reads by its own path, so a bar it passes isn't.)
    private func followProgress(in info: BufferTextInfo) {
        guard var i = buffer.lineIndex(at: info.start) else { return }
        while i < buffer.lines.count, buffer.lines[i].start < max(info.end, info.start + 1) {
            let line = buffer.lines[i]
            if line.isControl, line.fields.first == Role.progressBar.displayString, let e = line.element { ProgressWatch.watch(ObjectFactory.make(e)) }
            i += 1
        }
    }

    package init(webArea: AXUIElement, buffer suppliedBuffer: WebBuffer? = nil) {
        self.webArea = webArea
        bridge = WebDocumentBridge(webArea: webArea)
        buffer = suppliedBuffer ?? WebBuffer(webArea: webArea)
        super.init()
        configureBuffer()
        refreshIfNavigated()
        buffer.build()
        let nav = "Browse mode"
        // NVDA's cursor manager, on Mac modifiers.
        script("moveByLine_back", String(localized: "Moves to the previous line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:upArrow"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; move(.line, -1) }
        script("moveByLine_forward", String(localized: "Moves to the next line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:downArrow"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; move(.line, 1) }
        // 25 Nov 2026: VO-Right and VO-Left stop on each link and each run of text between links (no keys of their own).
        script("moveByItem_back", "Moves to the previous item on the line or page", gestures: [], category: nav, resumesSayAll: true) { [weak self] _ in self?.moveByItem(-1) }
        script("moveByItem_forward", "Moves to the next item on the line or page", gestures: [], category: nav, resumesSayAll: true) { [weak self] _ in self?.moveByItem(1) }
        script("moveByCharacter_back", String(localized: "Moves to the previous character", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:leftArrow"], category: nav) { [weak self] _ in guard let self else { return }; move(.character, -1) }
        script("moveByCharacter_forward", String(localized: "Moves to the next character", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:rightArrow"], category: nav) { [weak self] _ in guard let self else { return }; move(.character, 1) }
        script("moveByWord_back", String(localized: "Moves to the previous word", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+leftArrow"], category: nav) { [weak self] _ in guard let self else { return }; move(.word, -1) }
        script("moveByWord_forward", String(localized: "Moves to the next word", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+rightArrow"], category: nav) { [weak self] _ in guard let self else { return }; move(.word, 1) }
        // The Windows style adds NVDA's Control Up and Down for paragraphs (a tester, 14 Oct 2026); the Mac style
        // keeps VoiceOver's Option arrows only.
        script("moveByParagraph_back", String(localized: "Moves to the previous paragraph", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+upArrow"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; move(.paragraph, -1) }
        script("moveByParagraph_forward", String(localized: "Moves to the next paragraph", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:option+downArrow"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; move(.paragraph, 1) }
        // (Bound always and gated by the style at each press, as the letters are: bound once at the document's
        // creation, a style switch left every open page with the old keys. code review, 16 Oct 2026.)
        script("moveByParagraph_back_nvda", String(localized: "Moves to the previous paragraph (NVDA's Control Up)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:control+upArrow"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; move(.paragraph, -1) }
            .isAvailable = { config.general.windowsKeys }
        script("moveByParagraph_forward_nvda", String(localized: "Moves to the next paragraph (NVDA's Control Down)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:control+downArrow"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; move(.paragraph, 1) }
            .isAvailable = { config.general.windowsKeys }
        script("moveByPage_back", String(localized: "Moves up a page", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:pageUp"], category: nav) { [weak self] _ in guard let self else { return }; move(.line, -20) }
        script("moveByPage_forward", String(localized: "Moves down a page", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:pageDown"], category: nav) { [weak self] _ in guard let self else { return }; move(.line, 20) }
        script("startOfLine", String(localized: "Moves to the start of the line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:home", "kb:command+leftArrow"], category: nav) { [weak self] _ in guard let self else { return }; edgeOfLine(start: true) }
        script("endOfLine", String(localized: "Moves to the end of the line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:end", "kb:command+rightArrow"], category: nav) { [weak self] _ in guard let self else { return }; edgeOfLine(start: false) }
        let sel = "Selecting"
        script("selectCharacter_back", String(localized: "Selects the previous character", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+leftArrow"], category: sel) { [weak self] _ in self?.select(.character, -1) }
        script("selectCharacter_forward", String(localized: "Selects the next character", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+rightArrow"], category: sel) { [weak self] _ in self?.select(.character, 1) }
        script("selectWord_back", String(localized: "Selects the previous word", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+option+leftArrow"], category: sel) { [weak self] _ in self?.select(.word, -1) }
        script("selectWord_forward", String(localized: "Selects the next word", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+option+rightArrow"], category: sel) { [weak self] _ in self?.select(.word, 1) }
        script("selectLine_back", String(localized: "Selects up a line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+upArrow"], category: sel) { [weak self] _ in self?.select(.line, -1) }
        script("selectLine_forward", String(localized: "Selects down a line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+downArrow"], category: sel) { [weak self] _ in self?.select(.line, 1) }
        // Paragraphs too (a tester, : Shift Option Down selected nothing that was said). Windows's Control Shift
        // Down is the same in the Windows style.
        script("selectParagraph_back", String(localized: "Selects up a paragraph", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+option+upArrow", "kb:shift+control+upArrow"], category: sel) { [weak self] _ in self?.select(.paragraph, -1) }
        script("selectParagraph_forward", String(localized: "Selects down a paragraph", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+option+downArrow", "kb:shift+control+downArrow"], category: sel) { [weak self] _ in self?.select(.paragraph, 1) }
        script("selectToLineStart", String(localized: "Selects to the start of the line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+home", "kb:shift+command+leftArrow"], category: sel) { [weak self] _ in
            guard let self, let info = caretInfo() else { return }; info.expand(.line); select(nil, 0, to: info.start)
        }
        script("selectToLineEnd", String(localized: "Selects to the end of the line", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+end", "kb:shift+command+rightArrow"], category: sel) { [weak self] _ in
            guard let self, let info = caretInfo() else { return }; info.expand(.line); select(nil, 0, to: info.end)
        }
        script("selectToTop", String(localized: "Selects to the top of the document", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+command+upArrow", "kb:shift+control+home"], category: sel) { [weak self] _ in self?.select(nil, 0, to: 0) }
        script("selectToBottom", String(localized: "Selects to the bottom of the document", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+command+downArrow", "kb:shift+control+end"], category: sel) { [weak self] _ in
            guard let self else { return }; select(nil, 0, to: buffer.text.length)
        }
        script("selectAll", String(localized: "Selects the whole document", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+a"], category: sel) { [weak self] _ in
            guard let self else { return }
            selectionAnchor = 0; position = buffer.text.length
            Speech.speakMessage(String(localized: "all selected", comment: "Spoken message"), remember: false)
        }
        script("copySelection", String(localized: "Copies what is selected in the document; with nothing selected, the application's own copy", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+c"], category: sel) { [weak self] g in
            self?.copySelection(g)
        }
        script("topOfDocument", String(localized: "Moves to the top of the document", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+upArrow", "kb:control+home"], category: nav, resumesSayAll: true) { [weak self] _ in guard let self else { return }; position = 0; speakUnit(.line, caretMoved: true) }
        script("bottomOfDocument", String(localized: "Moves to the bottom of the document", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+downArrow", "kb:control+end"], category: nav) { [weak self] _ in guard let self else { return }; toBottom() }
        script("activatePosition", String(localized: "Activates the element at the caret", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:enter", "kb:numpadEnter", "kb:space"], category: nav) { [weak self] g in guard let self else { return }; activate(g) }
        // NVDA+F7 in the Windows style (the parity audit, 13 Oct 2026: it did nothing on a page); in the Mac style
        // VO-F7 stays VoiceOver's, and VO-U and VO-I reach this list.
        let elements = script("elementsList", String(localized: "Elements list; lists the page's headings, links, form fields, buttons and landmarks; Enter goes there (NVDA+F7, VoiceOver's Item Chooser)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+f7"], category: nav) { [weak self] _ in
            self?.elementsList()
        }
        elements.isAvailable = { [weak self] in config.general.windowsKeys && self?.passThrough == false }
        script("tabFromCaret", String(localized: "Next link or control; moves to the next link or control after the reading position (Shift: before it)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:tab", "kb:shift+tab"], category: nav) { [weak self] g in
            guard let self else { return }
            BrowseModeDocument.lastTabFromCaretAt = Date()
            BrowseModeDocument.lastPageTabAt = Date()
            BrowseModeDocument.lastPageTabPid = webArea.pid
            if focusFromCaret(forward: !g.modifiers.contains(.shift)) { return }
            if AppModuleHandler.shared.appModule(for: webArea.pid).browseTabMovesReadingPosition {
                guard ensureContent() else { return }
                let roles: Set<String> = ["AXLink", "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXSlider"]
                if let (at, _) = buffer.find(from: position, forward: !g.modifiers.contains(.shift), roles: roles) { position = at; speakUnit(.line, caretMoved: true) }
                else { Tones.edge() }
                return
            }
            noteFocusBeforeTab()
            g.send(); PageWatch.keySent(to: webArea.pid)
            askFocusIfNoNews()
        }
        script("disablePassThrough", String(localized: "Switches back to browse mode", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:escape"], category: nav) { [weak self] g in
            guard let self else { return }
            if passThrough {
                // The virtual caret goes to the control that had focus (NVDA): on a page that was still arriving when
                // the field took focus, the field was not in the buffer yet and the caret stayed at the top.
                if let f = API.focusObject, f.pid == webArea.pid, !f.isSameElement(as: webArea) {
                    // A control hidden in a container is not in the copy: its container is (24 Nov 2026).
                    let place = focusPlace(of: f.element)
                    let at = buffer.offset(of: place)
                    if at == nil { followFocusAfterBuild(place) }
                    if let at { position = at }
                }
                disableAutoPassThrough = false   // Escape ends the by-hand choice too: the next field switches by itself again
                setPassThrough(false, announce: true, manual: true)
            } else { g.send() }
        }
        // NVDA's quick navigation keys. Shift goes backwards.
        // Each style its own reader's letters: NVDA's in the Windows style, VoiceOver's in the Mac style. A letter the
        // style's reader doesn't use goes to the page. NVDA+Shift+Space turns them off for a page (singleLetterNavigation).
        for (table, windows) in [(BrowseModeDocument.quickNav, true), (BrowseModeDocument.voiceOverQuickNav, false)] {
            let prefix = windows ? "" : "vo_"
            for q in table {
                let next = script("\(prefix)next\(q.name)", q.commandDescription(forward: true), gestures: ["kb:\(q.key)"], category: "Quick navigation") { [weak self] g in
                    guard let self else { return }
                    if !singleLetterNavigation { g.send(); return }
                    quickNav(q, forward: true)
                }
                let previous = script("\(prefix)previous\(q.name)", q.commandDescription(forward: false), gestures: ["kb:shift+\(q.key)"], category: "Quick navigation") { [weak self] g in
                    guard let self else { return }
                    if !singleLetterNavigation { g.send(); return }
                    quickNav(q, forward: false)
                }
                next.isAvailable = { config.general.windowsKeys == windows }
                previous.isAvailable = { config.general.windowsKeys == windows }
            }
        }
        // NVDA's; VoiceOver has none, so in the Mac style comma is kept from the page like any key with no command.
        script("pastEndOfContainer", String(localized: "Moves past the end of the list, table or other container (NVDA: comma)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:,"], category: "Quick navigation") { [weak self] g in
            guard let self else { return }
            if !singleLetterNavigation { g.send(); return }
            moveToContainerEdge(end: true)
        }.isAvailable = { config.general.windowsKeys }
        script("startOfContainer", String(localized: "Moves to the start of the list, table or other container (NVDA: Shift comma)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+,"], category: "Quick navigation") { [weak self] g in
            guard let self else { return }
            if !singleLetterNavigation { g.send(); return }
            moveToContainerEdge(end: false)
        }.isAvailable = { config.general.windowsKeys }
    }

    public struct QuickNavType {
        public let name: String; public let key: String; public let spoken: String; let searchKey: String; let roles: Set<String>?

        // Translate complete commands, not a sentence assembled from a role's name: articles and adjectives
        // must agree with the role's grammatical gender in languages such as German.
        fileprivate func commandDescription(forward: Bool) -> String {
            if name.hasPrefix("Heading"), let level = Int(name.dropFirst("Heading".count)), (1...9).contains(level) {
                let number = String(level)
                return forward ? String(localized: "Moves to the next heading level \(number)", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous heading level \(number)", comment: "A command, as the key list and keyboard help say it")
            }
            switch name {
            case "Heading":
                return forward ? String(localized: "Moves to the next heading", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous heading", comment: "A command, as the key list and keyboard help say it")
            case "Link":
                return forward ? String(localized: "Moves to the next link", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous link", comment: "A command, as the key list and keyboard help say it")
            case "VisitedLink":
                return forward ? String(localized: "Moves to the next visited link", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous visited link", comment: "A command, as the key list and keyboard help say it")
            case "UnvisitedLink":
                return forward ? String(localized: "Moves to the next unvisited link", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous unvisited link", comment: "A command, as the key list and keyboard help say it")
            case "FormField":
                return forward ? String(localized: "Moves to the next form field", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous form field", comment: "A command, as the key list and keyboard help say it")
            case "List":
                return forward ? String(localized: "Moves to the next list", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous list", comment: "A command, as the key list and keyboard help say it")
            case "Button":
                return forward ? String(localized: "Moves to the next button", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous button", comment: "A command, as the key list and keyboard help say it")
            case "Edit":
                return forward ? String(localized: "Moves to the next edit field", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous edit field", comment: "A command, as the key list and keyboard help say it")
            case "Frame":
                return forward ? String(localized: "Moves to the next frame", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous frame", comment: "A command, as the key list and keyboard help say it")
            case "RadioButton":
                return forward ? String(localized: "Moves to the next radio button", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous radio button", comment: "A command, as the key list and keyboard help say it")
            case "ComboBox":
                return forward ? String(localized: "Moves to the next combo box", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous combo box", comment: "A command, as the key list and keyboard help say it")
            case "CheckBox":
                return forward ? String(localized: "Moves to the next check box", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous check box", comment: "A command, as the key list and keyboard help say it")
            case "Graphic":
                return forward ? String(localized: "Moves to the next graphic", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous graphic", comment: "A command, as the key list and keyboard help say it")
            case "BlockQuote":
                return forward ? String(localized: "Moves to the next block quote", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous block quote", comment: "A command, as the key list and keyboard help say it")
            case "Landmark":
                return forward ? String(localized: "Moves to the next landmark", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous landmark", comment: "A command, as the key list and keyboard help say it")
            case "Table":
                return forward ? String(localized: "Moves to the next table", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous table", comment: "A command, as the key list and keyboard help say it")
            case "Annotation":
                return forward ? String(localized: "Moves to the next annotation", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous annotation", comment: "A command, as the key list and keyboard help say it")
            case "SpellingError":
                return forward ? String(localized: "Moves to the next spelling error", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous spelling error", comment: "A command, as the key list and keyboard help say it")
            case "Paragraph":
                return forward ? String(localized: "Moves to the next paragraph", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous paragraph", comment: "A command, as the key list and keyboard help say it")
            case "NotLinkBlock":
                return forward ? String(localized: "Moves to the next text after links", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous text after links", comment: "A command, as the key list and keyboard help say it")
            case "ListItem":
                return forward ? String(localized: "Moves to the next list item", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous list item", comment: "A command, as the key list and keyboard help say it")
            case "Separator":
                return forward ? String(localized: "Moves to the next separator", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous separator", comment: "A command, as the key list and keyboard help say it")
            case "EmbeddedObject":
                return forward ? String(localized: "Moves to the next embedded object", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous embedded object", comment: "A command, as the key list and keyboard help say it")
            case "SameLevelHeading":
                return forward ? String(localized: "Moves to the next heading at the same level", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous heading at the same level", comment: "A command, as the key list and keyboard help say it")
            case "TextField":
                return forward ? String(localized: "Moves to the next text field", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous text field", comment: "A command, as the key list and keyboard help say it")
            case "Control":
                return forward ? String(localized: "Moves to the next control", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous control", comment: "A command, as the key list and keyboard help say it")
            case "RadioGroup":
                return forward ? String(localized: "Moves to the next radio group", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous radio group", comment: "A command, as the key list and keyboard help say it")
            case "DifferentItem":
                return forward ? String(localized: "Moves to the next different item", comment: "A command, as the key list and keyboard help say it")
                    : String(localized: "Moves to the previous different item", comment: "A command, as the key list and keyboard help say it")
            default:
                return forward ? String(localized: "Moves to the next \(spoken)", comment: "A command: %@ is a kind of thing to find (heading)")
                    : String(localized: "Moves to the previous \(spoken)", comment: "A command: %@ is a kind of thing to find (heading)")
            }
        }
    }
    public static let quickNav: [QuickNavType] = [
        .init(name: "Heading", key: "h", spoken: String(localized: "heading", comment: "A kind of thing to find, after next or previous"), searchKey: "AXHeadingSearchKey", roles: nil),
        .init(name: "Heading1", key: "1", spoken: Phrases.headingLevel(1), searchKey: "AXHeadingLevel1SearchKey", roles: nil),
        .init(name: "Heading2", key: "2", spoken: Phrases.headingLevel(2), searchKey: "AXHeadingLevel2SearchKey", roles: nil),
        .init(name: "Heading3", key: "3", spoken: Phrases.headingLevel(3), searchKey: "AXHeadingLevel3SearchKey", roles: nil),
        .init(name: "Heading4", key: "4", spoken: Phrases.headingLevel(4), searchKey: "AXHeadingLevel4SearchKey", roles: nil),
        .init(name: "Heading5", key: "5", spoken: Phrases.headingLevel(5), searchKey: "AXHeadingLevel5SearchKey", roles: nil),
        .init(name: "Heading6", key: "6", spoken: Phrases.headingLevel(6), searchKey: "AXHeadingLevel6SearchKey", roles: nil),
        .init(name: "Heading7", key: "7", spoken: Phrases.headingLevel(7), searchKey: "", roles: nil),
        .init(name: "Heading8", key: "8", spoken: Phrases.headingLevel(8), searchKey: "", roles: nil),
        .init(name: "Heading9", key: "9", spoken: Phrases.headingLevel(9), searchKey: "", roles: nil),
        .init(name: "Link", key: "k", spoken: String(localized: "link", comment: "A kind of thing to find, after next or previous"), searchKey: "AXLinkSearchKey", roles: nil),
        .init(name: "VisitedLink", key: "v", spoken: String(localized: "visited link", comment: "A kind of thing to find, after next or previous"), searchKey: "AXVisitedLinkSearchKey", roles: nil),
        .init(name: "UnvisitedLink", key: "u", spoken: String(localized: "unvisited link", comment: "A kind of thing to find, after next or previous"), searchKey: "AXUnvisitedLinkSearchKey", roles: nil),
        .init(name: "FormField", key: "f", spoken: String(localized: "form field", comment: "A kind of thing to find, after next or previous"), searchKey: "AXControlSearchKey", roles: nil),
        .init(name: "List", key: "l", spoken: String(localized: "list", comment: "A kind of thing to find, after next or previous"), searchKey: "AXListSearchKey", roles: nil),
        .init(name: "Button", key: "b", spoken: String(localized: "button", comment: "A kind of thing to find, after next or previous"), searchKey: "AXButtonSearchKey", roles: nil),
        .init(name: "Edit", key: "e", spoken: String(localized: "edit field", comment: "A kind of thing to find, after next or previous"), searchKey: "AXTextFieldSearchKey", roles: nil),
        .init(name: "Frame", key: "m", spoken: String(localized: "frame", comment: "A kind of thing to find, after next or previous"), searchKey: "AXFrameSearchKey", roles: nil),
        .init(name: "RadioButton", key: "r", spoken: String(localized: "radio button", comment: "A kind of thing to find, after next or previous"), searchKey: "AXRadioGroupSearchKey", roles: nil),
        .init(name: "ComboBox", key: "c", spoken: String(localized: "combo box", comment: "A kind of thing to find, after next or previous"), searchKey: "AXControlSearchKey", roles: ["AXPopUpButton", "AXComboBox"]),
        .init(name: "CheckBox", key: "x", spoken: String(localized: "check box", comment: "A kind of thing to find, after next or previous"), searchKey: "AXCheckBoxSearchKey", roles: nil),
        .init(name: "Graphic", key: "g", spoken: String(localized: "graphic", comment: "A kind of thing to find, after next or previous"), searchKey: "AXGraphicSearchKey", roles: nil),
        .init(name: "BlockQuote", key: "q", spoken: String(localized: "block quote", comment: "A kind of thing to find, after next or previous"), searchKey: "AXBlockquoteSearchKey", roles: nil),
        .init(name: "Landmark", key: "d", spoken: String(localized: "landmark", comment: "A kind of thing to find, after next or previous"), searchKey: "AXLandmarkSearchKey", roles: nil),
        .init(name: "Table", key: "t", spoken: String(localized: "table", comment: "A kind of thing to find, after next or previous"), searchKey: "AXTableSearchKey", roles: nil),
        .init(name: "Annotation", key: "a", spoken: String(localized: "annotation", comment: "A kind of thing to find, after next or previous"), searchKey: "", roles: nil),
        .init(name: "SpellingError", key: "w", spoken: String(localized: "spelling error", comment: "A kind of thing to find, after next or previous"), searchKey: "AXMisspelledWordSearchKey", roles: nil),
        // Text kinds: no WebKit search key; found in the buffer (BrowseModeDocument.quickNav).
        .init(name: "Paragraph", key: "p", spoken: String(localized: "paragraph", comment: "A kind of thing to find, after next or previous"), searchKey: "", roles: nil),
        .init(name: "NotLinkBlock", key: "n", spoken: String(localized: "text after links", comment: "A kind of thing to find, after next or previous"), searchKey: "", roles: nil),
        .init(name: "ListItem", key: "i", spoken: String(localized: "list item", comment: "A kind of thing to find, after next or previous"), searchKey: "", roles: nil),
        .init(name: "Separator", key: "s", spoken: String(localized: "separator", comment: "A kind of thing to find, after next or previous"), searchKey: "", roles: nil),
        .init(name: "EmbeddedObject", key: "o", spoken: String(localized: "embedded object", comment: "A kind of thing to find, after next or previous"), searchKey: "", roles: nil),
    ]

    /// The Mac style's letters: VoiceOver's own single-key Quick Nav, as its defaults on the Mac set them
    /// (ScreenReaderConfiguration, SCRQuickNavSingleLetterCommander; the parity audit, 13 Oct 2026). "mac keys
    /// should do what voiceover keys are expected to do, and windows mode should do what NVDA keys are expected to do."
    public static let voiceOverQuickNav: [QuickNavType] = [
        .init(name: "Heading", key: "h", spoken: String(localized: "heading", comment: "A kind of thing to find, after next or previous"), searchKey: "AXHeadingSearchKey", roles: nil),
        .init(name: "Heading1", key: "1", spoken: Phrases.headingLevel(1), searchKey: "AXHeadingLevel1SearchKey", roles: nil),
        .init(name: "Heading2", key: "2", spoken: Phrases.headingLevel(2), searchKey: "AXHeadingLevel2SearchKey", roles: nil),
        .init(name: "Heading3", key: "3", spoken: Phrases.headingLevel(3), searchKey: "AXHeadingLevel3SearchKey", roles: nil),
        .init(name: "Heading4", key: "4", spoken: Phrases.headingLevel(4), searchKey: "AXHeadingLevel4SearchKey", roles: nil),
        .init(name: "Heading5", key: "5", spoken: Phrases.headingLevel(5), searchKey: "AXHeadingLevel5SearchKey", roles: nil),
        .init(name: "Heading6", key: "6", spoken: Phrases.headingLevel(6), searchKey: "AXHeadingLevel6SearchKey", roles: nil),
        .init(name: "SameLevelHeading", key: "m", spoken: String(localized: "heading at the same level", comment: "A kind of thing to find, after next or previous"), searchKey: "AXHeadingSameLevelSearchKey", roles: nil),
        .init(name: "Link", key: "l", spoken: String(localized: "link", comment: "A kind of thing to find, after next or previous"), searchKey: "AXLinkSearchKey", roles: nil),
        .init(name: "VisitedLink", key: "v", spoken: String(localized: "visited link", comment: "A kind of thing to find, after next or previous"), searchKey: "AXVisitedLinkSearchKey", roles: nil),
        .init(name: "TextField", key: "f", spoken: String(localized: "text field", comment: "A kind of thing to find, after next or previous"), searchKey: "AXTextFieldSearchKey", roles: nil),
        .init(name: "Control", key: "j", spoken: String(localized: "control", comment: "A kind of thing to find, after next or previous"), searchKey: "AXControlSearchKey", roles: nil),
        .init(name: "List", key: "x", spoken: String(localized: "list", comment: "A kind of thing to find, after next or previous"), searchKey: "AXListSearchKey", roles: nil),
        .init(name: "Button", key: "b", spoken: String(localized: "button", comment: "A kind of thing to find, after next or previous"), searchKey: "AXButtonSearchKey", roles: nil),
        .init(name: "Table", key: "t", spoken: String(localized: "table", comment: "A kind of thing to find, after next or previous"), searchKey: "AXTableSearchKey", roles: nil),
        .init(name: "Graphic", key: "g", spoken: String(localized: "graphic", comment: "A kind of thing to find, after next or previous"), searchKey: "AXGraphicSearchKey", roles: nil),
        .init(name: "Landmark", key: "n", spoken: String(localized: "landmark", comment: "A kind of thing to find, after next or previous"), searchKey: "AXLandmarkSearchKey", roles: nil),
        .init(name: "CheckBox", key: "c", spoken: String(localized: "check box", comment: "A kind of thing to find, after next or previous"), searchKey: "AXCheckBoxSearchKey", roles: nil),
        .init(name: "RadioGroup", key: "r", spoken: String(localized: "radio group", comment: "A kind of thing to find, after next or previous"), searchKey: "AXRadioGroupSearchKey", roles: nil),
        .init(name: "DifferentItem", key: "d", spoken: String(localized: "different item", comment: "A kind of thing to find, after next or previous"), searchKey: "AXDifferentTypeSearchKey", roles: nil),
    ]

    // MARK: The document object and its text

    /// A fresh object for the root, so TextInfos read the live page (any root: a web area, or a content pane).
    public var rootObject: WebArea { WebArea(element: webArea) }
    public func makeTextInfo(_ p: TextPosition) -> TextInfo? { try? rootObject.makeTextInfo(p) }
    public var isAlive: Bool { webArea.role != "?" }
    /// Whether the handler keeps this page: alive, or not answering. A page that does not answer is not gone: while it
    /// is silent its role is not asked at all, and taking that for a page gone dropped browse mode on a focus change
    /// inside it, which nothing brought back when the page answered again (a third review, 12 Nov 2026).
    var isKept: Bool { pageSilent || isAlive }

    func caretInfo() -> TextInfo? { makeTextInfo(.caret) }

    func speakUnit(_ unit: TextUnit, caretMoved: Bool = false) {
        guard let info = caretInfo() else { return }
        info.expand(unit)
        speak(info, unit: unit)
        ModeAnnouncement.readingReported(self, caretMoved: caretMoved)
    }

    /// Find (NVDA's browse-mode find, VoiceOver's VO-F): the next or previous match from the reading position,
    /// ignoring case; the reading position goes there and the line is read. False when there is none.
    public func find(_ s: String, forward: Bool) -> Bool {
        refreshIfNavigated()
        clearSelection()
        let text = buffer.text, n = text.length
        guard n > 0, !s.isEmpty else { return false }
        let from = min(position + 1, n)
        let here = min(position, n)
        var r = forward
            ? text.range(of: s, options: .caseInsensitive, range: NSRange(location: from, length: n - from))
            : text.range(of: s, options: [.caseInsensitive, .backwards], range: NSRange(location: 0, length: here))
        // Round the page, as Safari's own Find goes, and said as quick navigation says it: from the last line "sub" was
        // not found, and the same search from the top found Submit (14 Nov 2026).
        var wrapped = false
        if r.location == NSNotFound {
            // The whole text, from the other end: a match the reading position was in, or at, is found too ("Submit" from
            // its own first letter; Codex's review, 14 Nov 2026).
            r = forward
                ? text.range(of: s, options: .caseInsensitive, range: NSRange(location: 0, length: n))
                : text.range(of: s, options: [.caseInsensitive, .backwards], range: NSRange(location: 0, length: n))
            wrapped = r.location != NSNotFound
        }
        guard r.location != NSNotFound else { return false }
        if wrapped {
            Tones.searchWrapped(forward: forward)
            Speech.speakMessage(forward ? String(localized: "wrapped to the top", comment: "Spoken message") : String(localized: "wrapped to the bottom", comment: "Spoken message"))
        }
        position = r.location
        guard let info = makeTextInfo(.bookmark(Bookmark(start: r.location, end: r.location))) else { return true }
        info.expand(.line)
        speak(info, unit: .line)
        return true
    }

    /// The copy of the page is empty (read while it was still loading, or while Safari was not answering): look
    /// again now, and keep looking for half a minute, reading the page when it comes. A tester's report (6 Oct
    /// 2026): after a reload the copy stayed empty and every arrow said "bottom" or "top", then "blank".
    @discardableResult
    /// `retry`: the key, done again once the page has come, if it is still the latest key. Until 10 Nov 2026 a key on
    /// a page whose first read was still under way was dropped without a word (review of #219, point 1).
    func ensureContent(_ retry: (() -> Void)? = nil) -> Bool {
        if navigationReplaying, buffer.lines.isEmpty {
            reportBufferEnd(forward: true)
            return false
        }
        if navigationWaiting {
            if let retry { _ = deferInitialContent(retry) }
            return false
        }
        // An empty address too: Safari not answering reports none (6 Oct 2026, playtestcloud: "page  —", 0 lines,
        // and every key said "no next heading").
        guard buffer.lines.isEmpty, url != "about:blank" else { return true }
        let epoch = pageGeneration, movedAt = positionMovedAt, intent = bufferIntent, keys = ScriptHandler.keysArrivedCount
        let ticket = ModeAnnouncement.navigationStarted(self)
        buffer.build { [weak self] in
            guard let self else { return }
            defer { ModeAnnouncement.navigationFinished(self, ticket: ticket) }
            guard pageGeneration == epoch, positionMovedAt == movedAt, bufferIntent == intent,
                  ScriptHandler.keysArrivedCount == keys, API.focusTreeInterceptor === self, !passThrough else { return }
            if buffer.lines.isEmpty {
                sayNothingOnPageYet()
                watchForContent()
            } else { retry?() }
        }
        return false
    }

    var watchingFor: String?
    /// Look again every second for 30 s while the copy is empty. Publication announces arriving content;
    /// this timer only requests work and follows replaced roots, never waits for accessibility on main.
    func watchForContent() {
        let waiting = lastURL, epoch = pageGeneration
        guard watchingFor != waiting else { return }
        watchingFor = waiting
        func look(_ n: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, pageGeneration == epoch, API.focusTreeInterceptor === self, watchingFor == waiting else { return }
                guard buffer.lines.isEmpty else { watchingFor = nil; return }
                if !buffer.isLoading {
                    followCurrentRoot { [weak self] followed in
                        guard let self, pageGeneration == epoch, !followed, API.focusTreeInterceptor === self else { return }
                        buffer.build()
                    }
                }
                if n < 29 { look(n + 1) }
                else { watchingFor = nil; Log.io("browse mode: still nothing on the page after 30 s") }
            }
        }
        look(0)
    }

    /// A dirty or stale publication requests a refresh without interrupting reading. Collection cost no
    /// longer decides whether a dirty page may refresh: provider waits run on the worker and requests coalesce.
    func refreshBufferIfNeeded(stale: TimeInterval? = nil) {
        let age = Date().timeIntervalSince(buffer.builtAt)
        // Not for its age a page read on past its first part (a long chat, issue 227): read again from the top, it
        // could take two seconds a key and still not get back to the reader. Its end is read on instead.
        // A page that is not answering is not read again for a key: the look in the background says when it is back.
        if pageSilent { return }
        if let stale, age > stale, buffer.passes == 1 { buffer.build(); return }
        if buffer.isDirty, age > 1 { buffer.build() }
    }

    /// At the loaded edge: a page read only in part (a long chat, issue 227) is read on from where it stopped, in the
    /// background. Otherwise scroll once and wait for a new snapshot.
    /// The continuation belongs to this document generation and reading position; another key or focus change makes
    /// it obsolete. False when there is nothing to reach for, and `completion` is not called.
    @discardableResult
    func reachForMore(fromCopyIfConfirmed: Bool = false, _ completion: @escaping (Bool) -> Void) -> Bool {
        // A page that is not answering has no more to give for now; and the answer would come later, outside the copy.
        guard !pageSilent else { return false }
        if fromCopyIfConfirmed,
           let end = endReadWithoutGrowth,
           end.generation == pageGeneration,
           buffer.text.length <= end.length,
           !buffer.isPartial,
           loadsMoreAtItsEnd != pageGeneration {
            // 14 Nov 2026: new AX news can dirty an otherwise identical published copy after its end was checked.
            // The forward edge still answers at once, but that new news must get a fresh background check.
            if buffer.isDirty { endReachedInBackground = nil }
            reachEndInBackground()
            return false
        }
        let outgrewConfirmedEnd = endReadWithoutGrowth.map {
            $0.generation == pageGeneration &&
            buffer.text.length > $0.length
        } ?? false
        guard buffer.isDirty ||
              buffer.isPartial ||
              loadsMoreAtItsEnd == pageGeneration ||
              outgrewConfirmedEnd ||
              buffer.lastBuildMs >= 250 ||
              Date().timeIntervalSince(buffer.builtAt) > 1 else { return false }
        let before = buffer.text.length
        if buffer.canReadOn {
            readOnUntil({ [weak self] in (self?.buffer.text.length ?? 0) > before }) { [weak self] more in
                guard let self else { return }
                Log.io("browse mode: at the end of the part read, read on: \(more ? "\(buffer.text.length - before) characters more" : "nothing more\(buffer.isPartial ? " in the time" : ", to the end")")")
                completion(more)
            }
            return true
        }
        let last = buffer.lines.last?.element
        let epoch = pageGeneration
        let movedAt = positionMovedAt
        let intent = bufferIntent
        let keys = ScriptHandler.keysArrivedCount
        buffer.build(scrollTo: last) { [weak self] in
            guard let self,
                  pageGeneration == epoch,
                  bufferIntent == intent,
                  positionMovedAt == movedAt,
                  ScriptHandler.keysArrivedCount == keys,
                  API.focusTreeInterceptor === self else { return }
            let more = buffer.text.length > before
            if more { loadsMoreAtItsEnd = epoch }
            else if buffer.status == .complete,
                    !buffer.lines.isEmpty { endReadWithoutGrowth = (epoch, buffer.text.length) }
            completion(more)
        }
        return true
    }

    /// A page still filling in when it was first read is read again, quietly, keeping the place: at 1, 2, 4 and 8 s
    /// after it came, while its copy is small. App Store Connect's pages were read with their header and footer only
    /// (10 to 49 elements); the rest came with no news of it, so Tab went straight to the footer and H said "no next
    /// heading", until the owner had tabbed round Safari's tool bar and back, four times in a morning (14 Nov 2026).
    func watchWhileFilling() {
        let epoch = pageGeneration
        for delay in [1.0, 2.0, 4.0, 8.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, pageGeneration == epoch, API.focusTreeInterceptor === self else { return }
                guard !buffer.isLoading, buffer.text.length < Self.smallPage else { return }
                guard !pageSilent else { return }
                Log.io("browse mode: the page is small (\(buffer.text.length) characters) \(Int(delay)) s after it came; read again in case it is still filling in")
                buffer.build()
            }
        }
    }
    /// A copy shorter than this, in characters, may be a page still filling in.
    static let smallPage = 1500

    /// Tab sent to the page, and no news of the focus: the page is asked where its focus is, and that is read if it
    /// moved. On App Store Connect's menu every other Tab said nothing (14 Nov 2026): the focus went on each time, but
    /// Safari sent news of only every other move. If the focus is where it was, nothing is said.
    /// 18 Nov 2026: the question was asked once, after a fixed third of a second, so every Tab on a Safari that posted
    /// no focus news took 361 to 368 ms (seven in a row, 07:33 in turnover-2026-11-17T204230Z.log), longer than the
    /// gap between quick Tabs. It is now asked every 25 ms, and answered as soon as the focus has moved, up to the
    /// same third of a second.
    func askFocusIfNoNews() {
        pollFocusAfterTab(sentAt: Date(), pid: webArea.pid, keys: ScriptHandler.keysArrivedCount, epoch: pageGeneration)
    }

    /// How long after Tab the focus is asked for, and how long the asking goes on.
    static let focusPollInterval = 0.025
    /// A `package static var` only so that a test can lengthen the ceiling to outlast a slow machine; nothing else sets it.
    package static var focusPollCeiling = 0.35

    func pollFocusAfterTab(sentAt: Date, pid: pid_t, keys: Int, epoch: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusPollInterval) { [weak self] in
            guard let self,
                  API.focusTreeInterceptor === self,
                  pageGeneration == epoch,
                  ScriptHandler.keysArrivedCount == keys else { return }
            guard !pageSilent else { return }
            // The browser's own news of a focus move; TurnOver's announcing a hidden child is not news from the browser.
            if AXHandler.shared.lastBrowserFocusNewsAt >= sentAt { return }
            // A quarter of a second at most: a page that has stopped answering must not hold the keys.
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            let answer = app.attributeResult(kAXFocusedUIElementAttribute)
            // 14 Nov 2026: Safari on meshy.ai answered with unchanged focus but sent no notification.
            // The reply is news even if another key arrived during the question; only following its focus expires.
            // An explicit no-focus or unsupported answer is news too; a timeout or client backoff is not.
            PageWatch.focusQueryReturned(answer.status, by: pid)
            guard let f = axElement(answer.value) else { return }
            // Still this key's: no newer key, and still this page (the question itself can take its quarter second).
            guard ScriptHandler.keysArrivedCount == keys,
                  API.focusTreeInterceptor === self,
                  pageGeneration == epoch else { return }
            // Where it was: the container, while the focus object is the control hidden inside it.
            let wasOn = API.focusObject.map { focusPlace(of: $0.element) }
            if let wasOn, f.isSame(wasOn) {
                // The app's answer is where it was, but the keyboard may be on a control it hides inside that element.
                handleSameFocusAfterTab(reported: f, sentAt: sentAt, keys: keys)
                // Not moved yet: ask again until the ceiling, as the page may be slow to move it.
                if Date().timeIntervalSince(sentAt) + Self.focusPollInterval < Self.focusPollCeiling {
                    pollFocusAfterTab(sentAt: sentAt, pid: pid, keys: keys, epoch: epoch)
                    return
                }
                Log.io("browse mode: Tab brought no news of the focus, and it is where it was")
                return
            }
            hiddenToken &+= 1   // a hidden-control check that started before this move is out of date
            AXHandler.shared.lastNewsAt[pid] = Date()
            Log.io("browse mode: Tab brought no news of the focus; the page's focus is on \(f.role), read from there (\(Int(Date().timeIntervalSince(sentAt) * 1000)) ms)")
            AXHandler.shared.focusChanged(f, pid: f.pid)
        }
    }

    /// Whether quick navigation, finding nothing more ahead, waits for the page's end to be read again before it wraps.
    /// NVDA wraps at once. TurnOver waited every time: a whole read of the page before "wrapped to the top", about 260 ms
    /// and up to 625 on a big page, against 20 ms for any other heading (63 of 71 wraps in the owner's log of 13 and 14 Nov
    /// 2026: "wrapping on a webpage feels a bit sticky"). In the logs of 20 Oct to 9 Nov 2026, 84 of 1,142 such reads
    /// found something new to go to: a chat's new reply, or a page that loads more as its end comes into view.
    /// So it waits only where that can be so: the page has changed since it was read, the copy is in part, or this page
    /// has shown that its end loads more. Otherwise the wrap is at once, from the copy, and the end is reached in the
    /// background (reachEndInBackground), once a page, to find out whether it loads more.
    package func quickWrapWaits() -> Bool {
        if buffer.isDirty { return true }
        if buffer.isPartial { return true }
        if loadsMoreAtItsEnd == pageGeneration { return true }
        return false
    }

    /// The page's end scrolled into view and the page read again, without anything waiting on it: once a page. If more
    /// came, the page is one that loads more at its end, and quick navigation waits for it there from now on.
    /// A page that loads late (its new items come a second after the scroll, with no news) is looked at once more,
    /// a second and a half later (Codex's review, 14 Nov 2026).
    func reachEndInBackground() {
        let before = buffer.text.length
        // The copy's text by its hash: a feed that replaces its items keeps its length and is still a change (Codex's
        // second review, 14 Nov 2026).
        let seen = buffer.text.hash
        let epoch = pageGeneration
        if let last = endReachedInBackground, last.generation == epoch, last.text == seen { return }
        guard !buffer.isLoading else { return }
        guard !pageSilent else { return }   // a page not answering is asked nothing (the look in the background says when it is back)
        endReachedInBackground = (epoch, seen)
        func grew() -> Bool {
            guard pageGeneration == epoch else { return false }
            guard buffer.text.length > before else {
                if buffer.status == .complete,
                   !buffer.lines.isEmpty { endReadWithoutGrowth = (epoch, buffer.text.length) }
                return false
            }
            loadsMoreAtItsEnd = epoch
            Log.io("browse mode: the page's end loaded more (\(buffer.text.length - before) characters); quick navigation waits for it on this page")
            return true
        }
        // The second look, 1.5 s on, waits for a read already running (up to three times), rather than being dropped.
        func secondLook(_ tries: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, pageGeneration == epoch, !pageSilent else { return }
                guard !buffer.isLoading else { if tries < 3 { secondLook(tries + 1) }; return }
                buffer.build { [weak self] in
                    guard let self else { return }
                    _ = grew()
                    endReachedInBackground = (epoch, buffer.text.hash)
                }
            }
        }
        buffer.build(scrollTo: buffer.lines.last?.element) { [weak self] in
            guard let self, pageGeneration == epoch, !grew() else { return }
            secondLook(0)
        }
    }

    /// A page read only in part (a long chat, issue 227): read on in the background, pass after pass, until `found`
    /// says yes, the page's end, or two seconds of passes; then `done`, on main, if this is still the key's reading.
    /// `key`: what the key saw when it started the read (toBottom keeps it, so that a repeat of the key carries the read on).
    func readOnUntil(startedBy key: ReadOnKey? = nil, _ found: @escaping () -> Bool, _ done: @escaping (Bool) -> Void) {
        let epoch = pageGeneration, movedAt = positionMovedAt
        let key = key ?? ReadOnKey(intent: bufferIntent, keys: ScriptHandler.keysArrivedCount)
        let until = Date().addingTimeInterval(2)
        func current() -> Bool {
            let still = pageGeneration == epoch &&
                bufferIntent == key.intent &&
                positionMovedAt == movedAt &&
                ScriptHandler.keysArrivedCount == key.keys &&
                API.focusTreeInterceptor === self
            // The read ends here without `done`. A repeat of the key can arrive just before toBottom has counted it
            // in: the read stopped, the repeat was taken for a read still going, and nothing was ever said.
            if !still { key.running = false }
            return still
        }
        func pass() {
            guard current() else { return }
            // A refresh under way: its publication comes first, then the reading on.
            if buffer.isLoading {
                guard Date() < until else { done(found()); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { pass() }
                return
            }
            buffer.buildMore { [weak self] more in
                guard let self, current() else { return }
                if more, found() { done(true); return }
                if buffer.canReadOn, Date() < until { pass() } else { done(found()) }
            }
        }
        pass()
    }

    /// Command Down: the bottom of the page. A page read only in part (a long chat, issue 227) is read on first, for
    /// up to two seconds; if there is more even then, that is said, and the key again reads on.
    func toBottom() {
        func land() {
            position = max(0, buffer.text.length - 1)
            speakUnit(.line, caretMoved: true)
        }
        guard buffer.canReadOn else { land(); return }
        func readOn(_ key: ReadOnKey) {
            readOnUntil(startedBy: key, { false }) { [weak self] _ in
                guard let self else { return }
                if bottomReadOn === key { bottomReadOn = nil }
                if buffer.stoppedAtLimit { Speech.speakMessage(String(localized: "page read in part, it is very long", comment: "Spoken message")) }
                land()
            }
        }
        // Pressed again while the read on is under way, with no other key between (17 Nov 2026): the same request. Each
        // VO Shift End cancelled the one before, and three presses on a long Claude chat said nothing at all.
        if let under = bottomReadOn, under.repeatedOnce(on: self) {
            under.intent = bufferIntent
            under.keys = ScriptHandler.keysArrivedCount
            if under.running {
                Log.io("browse mode: the bottom of the page asked for again while it is read on; the read goes on")
            } else {
                // The read saw this very press arrive before it was counted in here, and stopped (review, 20 Nov 2026).
                under.running = true
                Log.io("browse mode: the bottom of the page asked for again after its read on had stopped; reading on again")
                readOn(under)
            }
            return
        }
        let key = ReadOnKey(intent: bufferIntent, keys: ScriptHandler.keysArrivedCount)
        key.epoch = pageGeneration
        key.movedAt = positionMovedAt
        bottomReadOn = key
        // The read on has to wait (the owner's decision, 17 Nov 2026): say so at once, then the bottom line when it comes. Not said
        // for a repeat press (returned above), nor when the bottom is in the copy already (landed above).
        Speech.speakMessage(String(localized: "reading on", comment: "Spoken message: the bottom of a long page is being read on before it is said"))
        readOn(key)
    }

    /// A paged document (Preview's PDF): the page is said as the reading position crosses onto another one, as
    /// VoiceOver says it. Web pages have no pages, so this costs them one string compare.
    var lastPageIndex: Int?
    lazy var isPaged: Bool = webArea.string(kAXSubroleAttribute) == PreviewAppModule.containerSubrole
    func announcePageIfChanged() {
        guard isPaged, let el = buffer.segment(at: position)?.element, let page = PreviewAppModule.page(of: el) else { return }
        defer { lastPageIndex = page.index }
        if let last = lastPageIndex, last != page.index { Speech.speakMessage(page.words) }
    }

    /// Preview's comments and highlights on the line just read, after it (PreviewAppModule.marks).
    func sayMarksOnLine() {
        guard isPaged, let i = buffer.lineIndex(at: position), let el = buffer.segment(at: position)?.element,
              let page = PreviewAppModule.page(of: el) else { return }
        let l = buffer.lines[i]
        let text = buffer.text.substring(with: NSRange(location: l.start, length: l.end - l.start))
        let marks = PreviewAppModule.marks(for: webArea, page: page.index, line: text)
        guard !marks.isEmpty else { return }
        switch PreviewAppModule.markReport {
        case .off: return
        case .speech: for words in marks { Speech.speakMessage(words) }
        case .tone:
            Tones.comment()
            for words in marks { if let w = PreviewAppModule.wordsWithTone(words) { Speech.speakMessage(w) } }
        }
    }

    /// `afterRefresh`: the page was read again (or on) for this key already; at the end now, it is the end. A page
    /// that keeps growing is not read again and again for one key (review of #219, point 5).
    /// 25 Nov 2026: a line of links and text ("Privacy Policy · Terms of Use · Unsubscribe") was one stop for VO-Right, so
    /// Unsubscribe could not be pressed from it. Inside a line the next item is the next link or run of text; at the
    /// line's end the next line is entered at its first item (the last, going back). A line with one item, or none, is
    /// moved by as before. A link that runs past its line's end is an item even alone, so its whole text is read once.
    func moveByItem(_ direction: Int) { move(.line, direction, byItem: true) }
    typealias LineItem = (start: Int, end: Int, isLink: Bool)
    /// The items of line j when it is moved by item (several, or a link running past the line's end); nil when it is moved by as a line.
    func itemsToStep(line j: Int) -> [LineItem]? {
        let items = buffer.items(inLine: j).items
        return items.count > 1 || buffer.hasItemOwn(line: j) ? items : nil
    }
    /// The reading position goes to the start of the item and the item alone is read, a link as a link is read in browse mode.
    /// `newLine`: the item is the first of a line just entered: the page and the marks are said before it, as for a line.
    /// `keepPosition`: the edge was reached; the position stays where it was and the item holding it is read again.
    func landOnItem(_ item: LineItem, newLine: Bool = false, keepPosition: Bool = false) {
        if !keepPosition { position = item.start }
        if SayAll.resuming { return }
        if newLine { announcePageIfChanged(); sayMarksOnLine() }
        itemHeardAlone = item
        if let info = makeTextInfo(.bookmark(Bookmark(start: item.start, end: item.end))) { speak(info, unit: .line); ModeAnnouncement.readingReported(self, caretMoved: !keepPosition) }
    }

    func move(_ unit: TextUnit, _ direction: Int, afterRefresh: Bool = false, byItem: Bool = false) {
        if readFromCopyIfSilent({ move(unit, direction, afterRefresh: afterRefresh, byItem: byItem) }) { return }
        if passThrough, config.virtualBuffers.autoPassThroughOnCaretMove, !disableAutoPassThrough,
           let segment = buffer.segment(at: position) {
            position = direction > 0 ? max(segment.start, segment.end - 1) : segment.start
            setPassThrough(false, announce: true)
        }
        positionMovedAt = Date()
        refreshIfNavigated()
        clearSelection()
        guard ensureContent({ [weak self] in self?.move(unit, direction, afterRefresh: afterRefresh, byItem: byItem) }) else { return }
        refreshBufferIfNeeded()
        guard let info = caretInfo() else { return }
        // NVDA's _caretMovementScriptHelper: expand to the unit and collapse to its start before moving, so Up from
        // the middle of a line (where Find left the caret) goes to the line above, not the start of this one.
        if unit != .character { info.expand(unit); info.collapse() }
        // 25 Nov 2026: inside a line of links and text, VO-Right and VO-Left go to the next or previous item first.
        if byItem, unit == .line, let j = buffer.lineIndex(at: position), let items = itemsToStep(line: j) {
            // The item holding the position: backward, the one before it; from a separator after an item, that item (25 Nov 2026).
            let holding = items.lastIndex(where: { $0.start <= position })
            let target: Int?
            if direction > 0 { target = items.firstIndex(where: { $0.start > position }) }
            else if let h = holding { target = position < items[h].end ? (h > 0 ? h - 1 : nil) : h }
            else { target = nil }
            if let n = target {
                clearSelection()
                landOnItem(items[n])
                return
            }
        }
        var moved = info.move(unit, direction)
        if moved != 0, unit == .line || unit == .paragraph {
            // HTML mail is full of empty lines: a run of them is one "blank", not four presses of it.
            var hops = 0
            while hops < 30 {
                let probe = info.copy(); probe.expand(unit)
                guard probe.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }
                let next = info.copy()
                guard next.move(unit, direction) != 0 else { break }
                let look = next.copy(); look.expand(unit)
                guard look.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }   // the next line has text: stop on this blank
                info.start = next.start; info.end = next.end; hops += 1
            }
            if hops > 0 { moved += hops * (direction > 0 ? 1 : -1) }
        }
        if moved == 0,
           direction > 0,
           !afterRefresh,
           reachForMore(fromCopyIfConfirmed: true, { [weak self] more in
            guard let self else { return }
            if more { move(unit, direction, afterRefresh: true, byItem: byItem) }
            else { reportBufferEnd(forward: true) }
        }) { return }
        // Not "bottom" with more of a long page still to read (its reading on ran out of time): reportBufferEnd says so.
        if moved == 0 {
            let fromCopy = direction > 0 &&
                endReadWithoutGrowth?.generation == pageGeneration &&
                buffer.text.length <= (endReadWithoutGrowth?.length ?? -1) &&
                !buffer.isPartial &&
                loadsMoreAtItsEnd != pageGeneration
            reportBufferEnd(forward: direction > 0, fromCopy: fromCopy)
        }
        if byItem, unit == .line {
            // The edge (nothing further, or a link that carries on to the page's end): the boundary is said once, the
            // position stays where it was, and the item that holds it is read again (25 Nov 2026).
            func stayOnItem() -> Bool {
                guard let j = buffer.lineIndex(at: position), let items = itemsToStep(line: j) else { return false }
                landOnItem(items.last(where: { $0.start <= position }) ?? items[0], keepPosition: true)
                return true
            }
            if moved == 0 { if stayOnItem() { return } }
            else {
                // A line that only carries on a link begun above has no item of its own: go on past it.
                var hops = 0
                func lineNow() -> Int { buffer.lineIndex(at: info.start) ?? -1 }
                while hops < 500, buffer.items(inLine: lineNow()).continued, buffer.items(inLine: lineNow()).items.isEmpty, info.move(unit, direction) != 0 { hops += 1 }
                if buffer.items(inLine: lineNow()).continued, buffer.items(inLine: lineNow()).items.isEmpty {
                    reportBufferEnd(forward: direction > 0)
                    if stayOnItem() { return }
                } else if let its = itemsToStep(line: lineNow()) {
                    landOnItem(direction > 0 ? its[0] : its[its.count - 1], newLine: true)
                    return
                }
            }
        }
        position = info.start
        // Say all carries on from here and reads this line itself (NVDA's willSayAllResume).
        if SayAll.resuming { return }
        announcePageIfChanged()
        speakUnit(unit == .character ? .character : unit, caretMoved: moved != 0)
        if unit == .line || unit == .paragraph { sayMarksOnLine() }
    }

    // (An override cannot live in an extension: the pass-through decision itself is in FocusModePolicy.swift.)
    public override func script(named name: String) -> Script? {
        guard let script = super.script(named: name) else { return nil }
        // VoiceOver's arrows resolve browse commands by name, rather than by gesture.
        guard navigationWaiting ||
              earlyTitleURL != nil ||
              pageIsOnItsWay else { return script }
        bufferIntent += 1
        return contentScript(script)
    }

    /// Scripts answer only in browse mode (NVDA: passThrough filters the tree interceptor's scripts).
    public override func script(for gesture: KeyboardGesture) -> Script? {
        bufferIntent += 1
        // NVDA's way, in both styles (23 Oct 2026, issue 82): in browse mode a letter is always a command. A
        // field is typed into after Return or Tab has entered it (focus mode), or after the switch by hand. Until then
        // a letter typed while the reading position was on a field went into it (Mac style, 9 Oct 2026), and a letter
        // typed while a page field still had the keyboard resumed focus mode quietly (8 Oct 2026); the Safari stress
        // test of 23 Oct 2026 showed both typing h into a field the user had just left with Escape, on four pages.
        if let s = super.script(for: gesture) {
            if passThrough && s.name != "disablePassThrough" { return nil }
            return contentScript(s)
        }
        // A key that would type a character and has no command of its own (z, 0, comma, dash, an Option symbol) is
        // kept from the page in browse mode, as NVDA's trap non-command gestures does: otherwise it would reach a field
        // that still has the keyboard after Escape. Not with single-letter navigation off, when the page's own keys are
        // wanted (a second reviewer, 23 Oct 2026).
        // Punctuation was left to the page until 16 Nov 2026: in the Claude app's Prompt, in browse mode, the letters of
        // a word were kept but the comma after them went into the field (15 Nov 2026, 20:43 UTC), and a dash typed while
        // reading (20:46 UTC) sat in the field for hours and was sent with a message.
        let inBrowseMode = !passThrough
        let lettersAreCommands = singleLetterNavigation
        let wouldTypeText = gesture.wouldTypeTextInBrowseMode
        // A delete key the focused field would act on (Backspace, Delete, with Shift, Option, Command or Function) is
        // kept as well (17 Nov 2026): in the Claude app the Prompt kept the keyboard while browse mode read on, and
        // Backspace deleted an "f" in it, Delete a new line, Command Backspace a line. Only when the focus's own command
        // for the key is one that deletes, so a page or app with its own use for the key (Mail's message, a web app)
        // keeps it.
        let fieldWouldDelete = inBrowseMode && BrowseModeDocument.focusWouldDelete(gesture)
        if inBrowseMode, lettersAreCommands, wouldTypeText || fieldWouldDelete {
            // Every kept typing key says "browse mode" when the run stops, as a letter does (the owner's decision, 16 Nov
            // 2026, evening): at 19:18 UTC a slash was typed twice in browse mode with the keyboard still in a prompt
            // field; both were kept without a sound, and Return then said "nothing to activate". Until then only plain
            // letters and digits said it and other kept keys were silent.
            return Script(name: BrowseModeDocument.trapScriptName, description: String(localized: "A key that would type, with no command in browse mode: nothing", comment: "A command, as the key list and keyboard help say it"), category: "navigation", owner: self) { _ in
                Log.io("browse mode: a typing key with no command; kept from the page")
                // Said once a run: typing into a field TurnOver was still in browse mode on, "Okay" went nowhere without
                // a sound, and the message went with only the comma and what followed it (13 Nov 2026). The word, not
                // a sound: it says why the letters were not typed. Said once the letters stop, so the next key does not
                // cut it off (Codex's review, 14 Nov 2026); again after three seconds without one.
                // Said at once since 17 Nov 2026 (sayBrowseModeForKeptKey); not if focus mode came on while the key was on
                // its way (Space after a kept letter can switch first: Codex's second review, 14 Nov 2026).
                guard !self.passThrough else { return }
                let startsRun = Date().timeIntervalSince(BrowseModeDocument.lastLetterKeptAt) > 3
                BrowseModeDocument.lastLetterKeptAt = Date()
                if startsRun { BrowseModeDocument.sayBrowseModeForKeptKey() }
            }
        }
        return nil
    }

    /// The text field, text area or combo box at the reading position, if that is what is there.
    /// The element at the reading position (a picture to describe, a field to type into).
    public func elementAtPosition() -> AXUIElement? {
        buffer.segment(at: position)?.element ?? buffer.lineIndex(at: position).flatMap { buffer.lines[$0].element }
    }

    func editableAtPosition() -> AXUIElement? {
        let e: AXUIElement? = buffer.segment(at: position)?.element ?? buffer.lineIndex(at: position).flatMap { buffer.lines[$0].element }
        guard let e, ["AXTextField", "AXTextArea", "AXComboBox"].contains(e.role) else { return nil }
        return e
    }

    // Stored properties of the parts in the other files (an extension cannot hold them).
    /// Where the selection started; nil when nothing is selected.
    public internal(set) var selectionAnchor: Int?
    /// Where the virtual caret was when the focus last moved (followed or set). Tab from there is the browser's own.
    var positionAtFocus = -1
    /// The control the virtual caret last followed the focus to, and whether the focus now arriving comes from outside
    /// the document (set as the focus is presented). Returns keep the browse position unless automatic editing resumes.
    var lastFocusElement: AXUIElement?
    public var focusFromOutside = false
    /// Where the keyboard is when it is on a control that WebKit hides inside a button-like container (24 Nov 2026).
    var hiddenFocus: HiddenFocusRecord?
    /// The controls found in each such container on this page, and the containers that held none.
    var hiddenKnown: HiddenKnownControls?
    /// Orders the background checks for a hidden control: a newer check (after a Tab or after an arrival) supersedes an older.
    var hiddenToken = 0
    /// A check is taken to be running until its answer comes or this time passes (a superseded job may never answer).
    var hiddenCheckUntil = Date.distantPast
    /// How many checks this Tab has had (at most six).
    var hiddenTabChecks: (keys: Int, count: Int) = (-1, 0)
    /// What the last check learned of one container's AXFocused, as evidence before the next Tab (nothing is asked then).
    var hiddenLearned: (element: AXUIElement, focused: Bool, generation: Int)?
    /// Whether the focus's place said it had the keyboard just before the last Tab was sent (evidence for the search).
    var focusedBeforeTab: (element: AXUIElement, focused: Bool?, keys: Int)?
    /// The search for a hidden control, off the main thread: one at a time, the newest replacing the one waiting.
    let hiddenRunner = AXWalkRunner<HiddenSearchAnswer>()
    /// When Tab was last sent to a page, in browse mode or in focus mode (the repeat rule for spoken focus reads it).
    public static var lastPageTabAt = Date.distantPast
    /// The process of the page that Tab was sent to.
    public static var lastPageTabPid: pid_t = 0
}
