// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import TurnOverAX

/// A visit starts with the visible reply as its baseline. Only later changes or a turn seen
/// in progress can produce speech. A copied transcript or a rebuilt AX heading is not a new turn.
package struct CodexReplyState {
    private(set) var current: CodexTranscript.Reading?
    private var delivered = ""
    private var changedAt = Date.distantPast
    private var sawStart = false

    package init() {}

    mutating func responseStarted() { sawStart = true }

    package mutating func observe(_ reading: CodexTranscript.Reading, at now: Date, maySpeak: Bool, quiet: Bool, completed: Bool = false) -> String? {
        let previous = current
        current = reading
        guard let previous, reading.page.sameChat(as: previous.page), reading.page.identified else {
            delivered = reading.responding ? "" : reading.reply
            changedAt = now
            sawStart = false
            return nil
        }
        if !maySpeak {
            delivered = reading.reply
            sawStart = false
            return nil
        }
        guard reading.speaker != nil else { return nil }
        if reading.reply.isEmpty {
            delivered = ""
            changedAt = now
            return nil
        }
        if previous.speaker == nil && !previous.responding && !sawStart {
            // History can appear after the window is already visible.
            delivered = reading.responding ? "" : reading.reply
        }
        if completed, sawStart || previous.responding, reading.speaker != previous.speaker, reading.reply == previous.reply {
            delivered = ""
        }
        if reading.reply != previous.reply || (previous.responding && !completed) {
            changedAt = now
        }
        // A native completion announcement can come from a background chat. Its arrival must
        // never override the Stop button in the chat that is still generating in front.
        guard !reading.responding, quiet, now.timeIntervalSince(changedAt) >= 1.5, reading.reply != delivered else { return nil }
        let words = delivered.isEmpty ? reading.reply : ClaudeAppModule.unreadPart(of: reading.reply, alreadyRead: delivered)
        delivered = reading.reply
        sawStart = false
        return words.isEmpty ? nil : words
    }

    package mutating func markRead(_ words: String) { delivered = words; sawStart = false }
}

package final class CodexAppModule: AppModule {
    static let bundleID = "com.openai.codex"
    private lazy var readingReturn = ReadingReturn(
        pid: pid, composer: "Work with Codex", category: "Codex", pasteCommand: "codex_pasteIntoComposer",
        pasteDescription: String(localized: "Pastes into the Codex composer after a return that kept the reading place", comment: "Keyboard command"),
        mayFocusDocumentFirst: true,
        conversation: { page, _ in CodexTranscript.readingReturnIdentity(in: page.webArea) }
    )
    private struct Scan: Sendable {
        var reading: CodexTranscript.Reading?
        var regionText: [ElementKey: String]
    }
    private let reader = AXWalkRunner<Scan>()
    private let titleReader = AXWalkRunner<CodexTranscript.FocusedTitle?>()
    private var timer: Task<Void, Never>?
    private var titleTimer: Task<Void, Never>?
    private var state = CodexReplyState()
    private var announcedWindow: ElementKey?
    private var announcedTitle = ""
    // An ordinary manual read uses the focused window. A read released by a numbered switch
    // stays with that document even if a later notification reschedules the scan.
    private struct ManualRead { let web: ElementKey? }
    private var manualRead: ManualRead?
    private var visit = 0
    private var completion: (page: CodexTranscript.Page, received: Date)?
    private var lastLive: (text: String, at: Date)?
    private var missedSnapshot = false
    private final class ChatSwitch {
        let departing: BrowseModeDocument
        let origin: CodexTranscript.Reading
        let review: ElementKey?
        let started = Date()
        let superseded: CodexTranscript.Reading?
        let supersededTitle: String?
        var holding: BrowseModeDocument
        var deferredWebFocus: Event?
        var candidate: CodexTranscript.Reading?
        var candidateAt = Date.distantPast
        var titleCandidate: (title: CodexTranscript.FocusedTitle, since: Date)?
        var caretWebAreas: Set<ElementKey> = []
        var reportedFocus: ElementKey?
        var waitingFor = "a current transcript"
        var titleWaitingFor = "a focused chat title"
        var destination: BrowseModeDocument?
        var deadline: Task<Void, Never>?

        init(departing: BrowseModeDocument, origin: CodexTranscript.Reading, superseded: ChatSwitch?) {
            self.departing = departing
            self.origin = origin
            self.superseded = superseded?.candidate
            supersededTitle = superseded?.titleCandidate?.title.name
            holding = departing
            let navigator = ObjectNavigator.shared
            review = departing.buffer.withSnapshot {
                navigator.isWithin(departing.webArea) ? navigator.reviewElement.map(ElementKey.init) : nil
            }
        }
    }
    private var chatSwitch: ChatSwitch?
    package var readerRunning: () -> Bool = { AXHandler.shared.running }

    private var eligible: Bool {
        readerRunning() && AXHandler.shared.activePid == pid &&
        !InputManager.isAsleep(pid) && InputManager.directPid != pid
    }

    private var readReplies: Bool { config.appSetting(Self.bundleID, "readReplies", default: "on") == "on" }
    private var speechSource: String { "codex.chat.\(pid)" }
    private var titleSpeechSource: String { "codex.title.\(pid)" }

    private func speakInChat(_ words: () -> Void) {
        Speech.asRedactedAnnouncement(source: speechSource, words)
    }

    package required init(pid: pid_t, bundleIdentifier: String, appName: String) {
        super.init(pid: pid, bundleIdentifier: bundleIdentifier, appName: appName)
        script("codex_readLatest", String(localized: "Reads the latest Codex reply", comment: "A Codex reading command"),
               gestures: ["kb:turnover+shift+r"], category: "Codex") { [weak self] _ in
            guard let self, eligible else { return }
            if let ticket = chatSwitch, ticket.holding.deferNavigationReading({ [weak self] page in
                self?.readLatest(on: page)
            }) { return }
            readLatest()
        }
        script("codex_switchChat", "Switches to a numbered Codex chat",
               gestures: (1...9).map { "kb:control+\($0)" }, category: "Codex") { [weak self] gesture in
            gesture.send()
            self?.prepareChatSwitch()
        }
        InputManager.passThroughWatchers.append { [weak self] gesture in self?.watchPowerArrow(gesture) }
    }

    private func readLatest(on page: BrowseModeDocument? = nil) {
        guard eligible else { return }
        manualRead = ManualRead(web: page.map { ElementKey($0.webArea) })
        scan()
    }

    package override func menuItems() -> [MenuItem] {
        [MenuItem("Read replies when they finish", .toggle(get: { [weak self] in self?.readReplies ?? true },
            set: { config.setAppSetting(Self.bundleID, "readReplies", $0 ? "on" : "off") }))]
    }

    package override func event_appModuleGainFocus() {
        reset()
        readingReturn.arrived()
        schedule(after: .milliseconds(180))
    }

    package override func event_appModuleLoseFocus() {
        readingReturn.departed()
        reset()
    }
    package override func terminate() { reset() }

    package override func script(for gesture: KeyboardGesture) -> Script? {
        readingReturn.script(for: gesture, owner: self) ?? super.script(for: gesture)
    }

    private func reset() {
        endChatSwitch()
        Speech.cancel(source: speechSource)
        Speech.cancel(source: titleSpeechSource)
        visit += 1
        timer?.cancel()
        timer = nil
        reader.cancel()
        powerStatusReader.cancel()
        powerArrowReader.cancel()
        powerFocus = nil
        powerSpokenAt = nil
        powerPickerOpenedAt = nil
        manualRead = nil
        state = CodexReplyState()
        announcedWindow = nil
        announcedTitle = ""
        notices.removeAll()
        completion = nil
        lastLive = nil
        missedSnapshot = false
    }

    package override func receivedForegroundAnnouncement(_ text: String) {
        guard eligible else { return }
        // Codex 26.1201.41126 can either focus its final response or issue this native notice.
        // Use the notice as a wake-up. It is not the answer and never authorizes reading another chat's history.
        if text == "Response complete" || text == "Response started" {
            if let known = state.current,
               let window = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute),
               CodexTranscript.present(known, window: window) {
                if text == "Response complete" {
                    completion = (known.page, Date())
                } else {
                    completion = nil
                    state.responseStarted()
                }
            } else { completion = nil }
            schedule(after: .milliseconds(160))
        }
    }

    package override func alreadyAnnouncedWindowTitle(_ title: String, in window: AXUIElement) -> Bool {
        let key = ElementKey(window), name = CodexTranscript.chatTitle(title)
        guard !name.isEmpty else { return false }
        if chatSwitch?.origin.page.window == key {
            schedule(after: .milliseconds(60))
            return true
        }
        let repeated = announcedWindow == key && announcedTitle == name
        announcedWindow = key
        announcedTitle = name
        schedule(after: .milliseconds(180))
        return repeated
    }

    package override func windowAnnouncement(for window: AXUIElement, title: String) -> String? {
        let name = CodexTranscript.chatTitle(title)
        let key = ElementKey(window)
        if let chatSwitch {
            if chatSwitch.origin.page.window == key { return "" }
            endChatSwitch()
        }
        if announcedWindow != key {
            Speech.cancel(source: speechSource)
            Speech.cancel(source: titleSpeechSource)
            reader.cancel()
            visit += 1
            state = CodexReplyState()
            notices.removeAll()
            completion = nil
            lastLive = nil
            manualRead = nil
        }
        let repeated = !name.isEmpty && announcedWindow == key && announcedTitle == name
        announcedWindow = key
        announcedTitle = name
        schedule(after: .milliseconds(180))
        // The ordinary foreground announcement already contains a named window.
        return repeated ? "" : nil
    }

    private func prepareChatSwitch() {
        guard eligible, let page = API.focusTreeInterceptor, EventHandler.sameDocumentProcess(page.webArea.pid, pid),
              let window = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute) else { return }
        let windowKey = ElementKey(window)
        // The shortcut has already been posted. Its native title may have changed while the buffer
        // is still the departing copy, so use the window title recorded before the key when available.
        let nativeTitle = announcedWindow == windowKey ? announcedTitle : CodexTranscript.chatTitle(CodexTranscript.name(window))
        let focus = API.focusObject?.element
        let earlier = chatSwitch?.candidate ?? chatSwitch?.origin
        let current = earlier ?? state.current
        let origin = page.buffer.withSnapshot {
            let root = page.webArea
            let title = CodexTranscript.chatTitle(CodexTranscript.name(root))
            let route = CodexTranscript.chatAddress(root)
            let currentReading = current.flatMap { $0.page.window == windowKey && $0.web?.isSame(root) == true ? $0 : nil }
            let identity = CodexTranscript.Page(window: windowKey, address: route.isEmpty ? currentReading?.page.address ?? "" : route,
                                                title: nativeTitle.isEmpty ? (title.isEmpty ? currentReading?.page.title ?? "" : title) : nativeTitle)
            var baseline = CodexTranscript.Reading(page: identity, speaker: currentReading?.speaker, reply: "", responding: false,
                                                   web: root, documentTitle: title)
            let budget = AXWalkBudget(request: AXWalkRequest(), duration: 40_000_000, maxVisits: 400)
            let first = CodexTranscript.boundarySpeaker(in: root, budget: budget)
            let last = CodexTranscript.boundarySpeaker(in: root, budget: budget, fromEnd: true)
            baseline.firstTurn = first ?? currentReading?.firstTurn
            baseline.speaker = last ?? currentReading?.speaker
            baseline.firstTurnContent = CodexTranscript.turnContent(first, budget: budget)
            baseline.focus = focus.map(ElementKey.init)
            return baseline
        }
        let ticket = ChatSwitch(departing: page, origin: origin, superseded: chatSwitch)
        endChatSwitch()
        chatSwitch = ticket
        page.navigationTitleOwned = true
        page.beginNavigationWait(keepingFocusMode: true, readingOnly: true)
        Speech.cancel(source: speechSource)
        Speech.cancel(source: titleSpeechSource)
        reader.cancel()
        visit += 1
        manualRead = nil
        completion = nil
        notices.removeAll()
        lastLive = nil
        // A blocked provider must release reading independently of the transcript scan.
        expireChatSwitch(ticket, after: .seconds(2.5))
        schedule(after: .milliseconds(65))
        scheduleChatTitle(for: ticket)
    }

    private func scheduleChatTitle(for ticket: ChatSwitch) {
        titleTimer = Task { [weak self, weak ticket] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, let ticket, chatSwitch === ticket, eligible else { return }
            let process = pid, evidence = switchFocusEvidence(for: ticket)
            titleReader.submit(collect: { request in
                CodexTranscript.focusedTitle(pid: process, evidence: evidence, request: request)
            }, publish: { [weak self, weak ticket] title in
                guard let self, let ticket, chatSwitch === ticket, eligible,
                      AXUIElementCreateApplication(process).element(kAXFocusedWindowAttribute).map(ElementKey.init) == evidence.window else { return }
                if let title, let focus = title.reportedFocus, !stillReported(focus, in: title.web, for: ticket) {
                    ticket.titleCandidate = nil
                    ticket.titleWaitingFor = "the notified focus to remain current"
                    scheduleChatTitle(for: ticket)
                    return
                }
                observeChatTitle(title, for: ticket)
            })
        }
    }

    private func switchFocusEvidence(for ticket: ChatSwitch) -> CodexTranscript.SwitchFocusEvidence {
        let reported = ticket.reportedFocus.flatMap { API.focusObject?.isSameElement(as: $0.element) == true ? $0 : nil }
        let web = API.focusTreeInterceptor.map { ElementKey($0.webArea) }
        let reportedWeb = reported.flatMap { focus in
            web.flatMap { root in
                focus == root || API.focusAncestors.contains { $0.isSameElement(as: root.element) } ? root : nil
            }
        }
        return .init(window: ticket.origin.page.window, previousFocus: ticket.origin.focus, caretWebAreas: ticket.caretWebAreas,
                     reportedFocus: reported, reportedWeb: reportedWeb)
    }

    private func stillReported(_ focus: ElementKey, in web: ElementKey, for ticket: ChatSwitch) -> Bool {
        let current = switchFocusEvidence(for: ticket)
        return current.reportedFocus == focus && current.caretWebAreas.contains(web) &&
            (current.reportedWeb == nil || current.reportedWeb == web)
    }

    private func observeChatTitle(_ title: CodexTranscript.FocusedTitle?, for ticket: ChatSwitch) {
        ticket.titleWaitingFor = title == nil ? "a focused chat title" : "a changed chat title"
        let departure = ticket.origin.documentTitle.isEmpty ? ticket.origin.page.title : ticket.origin.documentTitle
        if let title, title.name != departure, title.fromDocument || title.name != ticket.origin.page.title,
           title.name != ticket.supersededTitle {
            let now = Date()
            ticket.titleWaitingFor = "the chat title to settle"
            if let candidate = ticket.titleCandidate, candidate.title == title {
                // Let the native composer take focus first and let a rapid second shortcut replace this ticket.
                if now.timeIntervalSince(candidate.since) >= 0.18, now.timeIntervalSince(ticket.started) >= 0.30 {
                    announceChatTitle(title.name, in: ticket.origin.page.window, numberedSwitch: true)
                    ticket.titleWaitingFor = "nothing"
                    return
                }
            } else { ticket.titleCandidate = (title, now) }
        } else { ticket.titleCandidate = nil }
        scheduleChatTitle(for: ticket)
    }

    private func expireChatSwitch(_ ticket: ChatSwitch, after duration: Duration) {
        ticket.deadline?.cancel()
        ticket.deadline = Task { [weak self, weak ticket] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, let ticket, chatSwitch === ticket else { return }
            Log.io("codex: numbered chat wait expired, waiting for \(ticket.waitingFor), title waiting for \(ticket.titleWaitingFor)")
            visit += 1
            reader.cancel()
            schedule(after: .milliseconds(65))
            endChatSwitch(.currentDocument)
        }
    }

    // Focus notifications can bind a new root before the transcript confirms the switch.
    // Move the one FIFO to that root so keys pressed on either side of the notification stay in order.
    private func holdReading(_ ticket: ChatSwitch, on page: BrowseModeDocument) {
        guard ticket.holding !== page else { return }
        page.navigationTitleOwned = true
        page.beginNavigationWait(keepingFocusMode: true, readingOnly: true)
        ticket.holding.transferNavigationReading(to: page)
        ticket.holding.navigationTitleOwned = false
        ticket.holding.cancelNavigationWait()
        ticket.holding = page
    }

    private enum SwitchEnd { case cancelled, currentDocument, confirmed }

    private func endChatSwitch(_ outcome: SwitchEnd = .cancelled) {
        guard let ticket = chatSwitch else { return }
        chatSwitch = nil
        ticket.deadline?.cancel()
        titleTimer?.cancel()
        titleTimer = nil
        titleReader.cancel()
        if outcome == .currentDocument, eligible, let focus = ticket.deferredWebFocus,
           API.focusObject?.isSameElement(as: focus.obj) == true {
            // A detached Chromium root can arrive before FocusChanges has enough ancestry to bind its document.
            let ancestors = API.focusAncestors
            let root = ancestors.last { $0.axRole == "AXWebArea" } ?? focus.obj
            if API.focusTreeInterceptor?.webArea.isSame(root.element) != true {
                let page = BrowseModeHandler.shared.document(root: root.element)
                API.setFocusObject(focus.obj, ancestors: ancestors, interceptor: page)
            }
        }
        guard outcome != .cancelled, eligible,
              let current = API.focusTreeInterceptor, EventHandler.sameDocumentProcess(current.webArea.pid, pid) else {
            ticket.holding.navigationTitleOwned = false
            ticket.holding.cancelNavigationWait()
            return
        }
        holdReading(ticket, on: current)
        current.navigationTitleOwned = false
        current.finishNavigationWait(title: nil, announce: false) {
            guard outcome == .currentDocument, let event = ticket.deferredWebFocus,
                  API.focusObject?.isSameElement(as: event.obj) == true else { return }
            // Continue where this module stopped the event. FocusChanges already set the focus and ancestors.
            current.handleEvent(event) { event.obj.handleEvent(event) }
        }
    }

    /// Codex 26.1201.41126 can reuse both its web area and shell URL. A title can change before the transcript
    /// does, so require fresh conversation content as well. A rename preserves its route or first turn.
    private func observeChatSwitch(_ ticket: ChatSwitch, reading: CodexTranscript.Reading, window: AXUIElement) {
        guard ticket.destination == nil else { return }
        ticket.waitingFor = "focus in the transcript"
        guard reading.page.window == ticket.origin.page.window,
              let web = reading.web, let focus = verifiedChatFocus(reading, window: window, ticket: ticket) else { return }
        ticket.waitingFor = "a turn or a chat editor"
        guard reading.speaker != nil || (reading.composer != nil && !reading.page.address.isEmpty) else { return }
        ticket.waitingFor = "the selected conversation"
        if let superseded = ticket.superseded, superseded.page.sameChat(as: reading.page),
           superseded.firstTurnContent == reading.firstTurnContent {
            ticket.candidate = nil
            return
        }
        let origin = ticket.origin
        let sameRoot = origin.web?.isSame(web) == true
        let newRoute = !reading.page.address.isEmpty && reading.page.address != origin.page.address
        let sameRoute = !reading.page.address.isEmpty && reading.page.address == origin.page.address
        let newTitle = (!reading.documentTitle.isEmpty && reading.documentTitle != origin.documentTitle) ||
            (!reading.page.title.isEmpty && reading.page.title != origin.page.title)
        let newTurns: Bool
        if let departed = origin.firstTurn, let arrived = reading.firstTurn {
            newTurns = departed != arrived || (origin.firstTurnContent != nil && reading.firstTurnContent != nil &&
                                                origin.firstTurnContent != reading.firstTurnContent)
        }
        else if let departed = origin.speaker, let arrived = reading.speaker { newTurns = departed != arrived }
        else { newTurns = newRoute && ((origin.firstTurn == nil) != (reading.firstTurn == nil)) }
        let differentRootWithIdentity = !sameRoot && (newRoute || newTitle) && origin.firstTurn == nil
        guard !sameRoute, (newTurns && (!sameRoot || newRoute || newTitle)) || differentRootWithIdentity else {
            ticket.waitingFor = sameRoute ? "a changed conversation route" : "a changed transcript"
            ticket.candidate = nil
            return
        }
        ticket.waitingFor = "a stable destination"
        let now = Date()
        guard let candidate = ticket.candidate, candidate.web?.isSame(web) == true,
              candidate.page.sameChat(as: reading.page), candidate.documentTitle == reading.documentTitle,
              candidate.firstTurn == reading.firstTurn, candidate.firstTurnContent == reading.firstTurnContent else {
            ticket.candidate = reading
            ticket.candidateAt = now
            return
        }
        guard now.timeIntervalSince(ticket.candidateAt) >= 0.18,
              now.timeIntervalSince(ticket.started) >= 0.30,
              API.focusTreeInterceptor.map({ $0 === ticket.departing || $0.webArea.isSame(web) }) ?? reading.focusedByEvent else { return }
        let current = API.focusTreeInterceptor
        let destination = current.flatMap { $0.webArea.isSame(web) ? $0 : nil } ?? BrowseModeHandler.shared.document(root: web)
        holdReading(ticket, on: destination)
        if destination !== ticket.departing { ticket.departing.buffer.newPage() }
        ticket.destination = destination
        ticket.waitingFor = "the updated reading buffer"
        // A slow transcript gets its own deadline. Cancelling a web buffer drops its completion callbacks.
        expireChatSwitch(ticket, after: .seconds(12))
        if current !== destination || API.focusObject?.isSameElement(as: focus) != true {
            // Rebind TurnOver to the native focus we just verified. Do not set native keyboard focus.
            let object = ObjectFactory.make(focus)
            let ancestors: [TurnOverObject] = focus.isSame(web) ? [] : [destination.rootObject]
            API.setFocusObject(object, ancestors: ancestors, interceptor: destination)
        }
        let composerFocused = reading.composer == ElementKey(focus)
        let anchors = [reading.composer, reading.speaker].compactMap { $0?.element }
        destination.rebuildAfterConfirmedNavigation(preserveFocusMode: composerFocused) { [weak self, weak ticket, weak destination] in
            guard let self, let ticket, let destination, chatSwitch === ticket else { return }
            guard eligible, API.focusTreeInterceptor === destination, verifiedChatFocus(reading, window: window, ticket: ticket) != nil,
                  !destination.buffer.lines.isEmpty else {
                endChatSwitch(.currentDocument)
                return
            }
            destination.position = anchors.lazy.compactMap { destination.buffer.offset(of: $0) }.first
                ?? max(0, destination.buffer.text.length - 1)
            Log.io("codex: reading position moved into the selected numbered chat")
            let navigator = ObjectNavigator.shared
            if let review = ticket.review, navigator.reviewElement.map(ElementKey.init) == review,
               !navigator.isWithin(web) {
                navigator.focusMoved(to: focus, pid: pid)
            }
            state = CodexReplyState()
            let document = reading.documentTitle
            let name = document.isEmpty || document == ticket.origin.documentTitle ? reading.page.title : document
            announceChatTitle(name, in: reading.page.window, numberedSwitch: true)
            receive(reading, manual: false)
            endChatSwitch(.confirmed)
        }
    }

    private func verifiedChatFocus(_ reading: CodexTranscript.Reading, window: AXUIElement, ticket: ChatSwitch) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        guard let trackedFocus = API.focusObject, EventHandler.sameDocumentProcess(trackedFocus.pid, pid),
              let web = reading.web, let currentWindow = app.element(kAXFocusedWindowAttribute), currentWindow.isSame(window),
              let focusKey = reading.focus, CodexTranscript.present(reading, window: window),
              CodexTranscript.chatTitle(CodexTranscript.name(web)) == reading.documentTitle else { return nil }
        if let rootWindow = web.element(kAXWindowAttribute), !rootWindow.isSame(window) { return nil }
        if reading.focusedByEvent {
            return stillReported(focusKey, in: ElementKey(web), for: ticket) ? focusKey.element : nil
        }
        guard let focus = app.element(kAXFocusedUIElementAttribute), ElementKey(focus) == focusKey else { return nil }
        let budget = AXWalkBudget(request: AXWalkRequest(), duration: 30_000_000, maxVisits: 32, maxAXQueries: 64)
        let inside = AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
            CodexTranscript.inside(focus, web: web, budget: budget)
        }
        return inside && budget.check() ? focus : nil
    }

    private func schedule(after delay: Duration) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.scan()
        }
    }

    private func scan() {
        timer?.cancel()
        guard readerRunning(), AXHandler.shared.activePid == pid else { endChatSwitch(); return }
        guard eligible else {
            endChatSwitch()
            state = CodexReplyState()
            notices.removeAll()
            manualRead = nil
            schedule(after: .seconds(2))
            return
        }
        let process = pid, generation = visit, switching = chatSwitch != nil
        let manual = manualRead != nil, manualWeb = manualRead?.web
        let focusEvidence = chatSwitch.map { switchFocusEvidence(for: $0) }
        notices.removeAll { $0.needsRead && Date().timeIntervalSince($0.changedAt) > 30 }
        let pending = switching ? [] : notices.filter { $0.needsRead }
        reader.submit(collect: { request in
            let reading = CodexTranscript.collect(pid: process, request: request, latest: manual, switchEvidence: focusEvidence, manualWeb: manualWeb)
            var text: [ElementKey: String] = [:]
            if let reading {
                let budget = AXWalkBudget(request: request, duration: 500_000_000, startedAt: DispatchTime.now().uptimeNanoseconds)
                AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
                    for notice in pending where notice.page.sameChat(as: reading.page) && budget.check() {
                        if let web = reading.web, !Self.belongsToWeb(notice.source.element, web: web, budget: budget) { continue }
                        let words = ClaudeTranscript.text(of: notice.source.element, skipHidden: false)
                        if budget.check() { text[notice.source] = words }
                    }
                }
            }
            return Scan(reading: reading, regionText: text)
        }, publish: { [weak self] result in
            guard let self, generation == visit else { return }
            manualRead = nil
            let reading = result.reading
            if let manualWeb, API.focusTreeInterceptor.map({ ElementKey($0.webArea) }) != manualWeb {
                schedule(after: .milliseconds(65))
                return
            }
            let currentWindow = AXUIElementCreateApplication(process).element(kAXFocusedWindowAttribute)
            // A fresh focused-window check protects the short interval between collection and publication.
            if eligible, let reading, let currentWindow, CodexTranscript.present(reading, window: currentWindow) {
                missedSnapshot = false
                for notice in pending {
                    if let text = result.regionText[notice.source], let index = notices.firstIndex(where: {
                        $0.source == notice.source && $0.changedAt == notice.changedAt
                    }) {
                        notices[index].text = text
                        notices[index].needsRead = false
                    }
                }
                if let chatSwitch {
                    if let destination = chatSwitch.destination {
                        if API.focusTreeInterceptor !== destination || reading.web?.isSame(destination.webArea) != true {
                            schedule(after: .milliseconds(65))
                            endChatSwitch(.currentDocument)
                            return
                        }
                    } else { observeChatSwitch(chatSwitch, reading: reading, window: currentWindow) }
                } else { receive(reading, manual: manual) }
            } else if eligible {
                if !missedSnapshot { Log.io("codex: could not confirm a current chat snapshot"); missedSnapshot = true }
                if manual { Speech.speakMessage(String(localized: "no conversation", comment: "Spoken message")) }
            }
            if manualRead != nil { return }  // Releasing the switch may already have started a manual scan.
            schedule(after: chatSwitch != nil ? .milliseconds(100) :
                .seconds(reading?.responding == true || notices.contains(where: { $0.needsRead }) ? 0.8 : 1.4))
        })
    }

    private func announceChatTitle(_ name: String, in window: ElementKey, numberedSwitch: Bool = false) {
        guard !name.isEmpty, announcedWindow != window || announcedTitle != name else { return }
        // The eventual transcript change cancels the departed reply's source while this title may still be queued.
        Speech.cancel(source: titleSpeechSource)
        Speech.asRedactedAnnouncement(source: titleSpeechSource) { Speech.speakOnly(name) }
        announcedWindow = window
        announcedTitle = name
        if numberedSwitch { Log.io("codex: submitted the numbered chat title to speech") }
    }

    package func receive(_ reading: CodexTranscript.Reading, manual: Bool, now: Date = Date()) {
        let page = reading.page
        if state.current == nil || state.current?.speaker != reading.speaker || state.current?.responding != reading.responding {
            Log.io("codex: front chat snapshot, named \(page.title.isEmpty ? "no" : "yes"), speaker heading \(reading.speaker == nil ? "absent" : "present"), reply \(reading.reply.count) characters, responding \(reading.responding)")
        }
        let changed = state.current.map { !page.sameChat(as: $0.page) } ?? false
        if changed {
            Speech.cancel(source: speechSource)
            notices.removeAll { !$0.page.sameChat(as: page) }
            completion = nil
            lastLive = nil
        }
        if reading.reply.isEmpty {
            lastLive = nil
            if reading.speaker != nil { completion = nil }
        }
        // The focused document's name can arrive before its native window's. Keep the title already spoken for it.
        if announcedWindow != page.window || announcedTitle != reading.documentTitle || reading.documentTitle.isEmpty {
            announceChatTitle(page.title, in: page.window)
        }
        let quiet = ClaudeProgressReadiness.decision(keyQuietFor: now.timeIntervalSince(InputManager.lastKeyDownAt),
                                                     speechBusy: Speech.player?.isBusy ?? false) == .release
        let automatic = readReplies && config.presentation.reportDynamicContentChanges
        if manual {
            Speech.cancel(source: speechSource)
            speakInChat {
                Speech.speakText(reading.reply.isEmpty ? String(localized: "no reply yet", comment: "Spoken message") : reading.reply)
            }
            if state.current?.page.sameChat(as: page) == true { state.markRead(reading.reply) }
            return
        }
        let confirmed = completion.map { $0.page.sameChat(as: page) && now.timeIntervalSince($0.received) < 5 } ?? false
        if let news = state.observe(reading, at: now, maySpeak: automatic, quiet: quiet, completed: confirmed) {
            let words = lastLive.flatMap { now.timeIntervalSince($0.at) < 30 ? Self.suffix(of: news, after: $0.text) : nil } ?? news
            lastLive = nil
            completion = nil
            guard !words.isEmpty else { return }
            Log.io("codex: reading the finished reply, \(words.count) characters")
            speakInChat { Speech.speakNews(words) }
        } else if quiet { deliverNotice(for: reading, now: now) }
    }

    // A polite live region can flatten paragraphs which appear as separate nodes in the transcript.
    // Match the spoken prefix across whitespace and retain the original punctuation and remaining text.
    package static func suffix(of reply: String, after live: String) -> String? {
        guard !live.isEmpty else { return nil }
        var index = reply.startIndex
        for char in live where !char.isWhitespace {
            while index < reply.endIndex && reply[index].isWhitespace { reply.formIndex(after: &index) }
            guard index < reply.endIndex, reply[index] == char else { return nil }
            reply.formIndex(after: &index)
        }
        if index < reply.endIndex, let last = live.last(where: { !$0.isWhitespace }),
           last.isLetter || last.isNumber, reply[index].isLetter || reply[index].isNumber { return nil }
        return String(reply[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Notice: Sendable {
        var source: ElementKey
        var page: CodexTranscript.Page
        var text = ""
        var changedAt: Date
        var isStatus: Bool
        var needsRead = true
        var progress = LiveRegions.ReplyProgress()
    }
    private var notices: [Notice] = []
    private enum PowerRead: Sendable {
        case focus(announce: Bool)
        case status(ElementKey, owner: ElementKey?)
        case arrow(previousLevel: String?)
    }
    private struct PowerReading: Sendable {
        var level = ""
        var announcement = ""
    }
    private let powerStatusReader = AXWalkRunner<PowerReading>()
    private let powerArrowReader = AXWalkRunner<PowerReading>()
    private var powerFocus: (item: ElementKey, window: ElementKey, level: String?)?
    private var powerSpokenAt: Date?
    private var powerPickerOpenedAt: Date?

    nonisolated private static func hasClass(_ element: AXUIElement, _ prefix: String) -> Bool {
        (element.attr("AXDOMClassList") as? [String])?.contains { $0.hasPrefix(prefix) } == true
    }

    // Chromium now nests the slider several groups below the picker that owns its announcement.
    nonisolated private static func powerTrack(for item: AXUIElement) -> AXUIElement? {
        var node = item
        for _ in 0..<6 {
            guard let parent = node.element(kAXParentAttribute), parent.role == "AXGroup" else { break }
            if hasClass(parent, "ViewTrack-") { return parent }
            node = parent
        }
        return nil
    }

    // On entry the live region can still contain the previous selection. Read the visible effort
    // beside the model instead, without splitting localized model or effort names into words.
    nonisolated private static func currentPower(on track: AXUIElement?) -> String {
        guard var node = track else { return "" }
        for prefix in ["ViewControls-", "ViewToggle-", "ViewToggleContent-"] {
            guard let child = node.elements(kAXChildrenAttribute).prefix(10).first(where: { hasClass($0, prefix) })
            else { return "" }
            node = child
        }
        let labels = node.elements(kAXChildrenAttribute).filter { $0.role == "AXStaticText" }
        guard labels.count == 2 else { return "" }
        return (labels[1].string(kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handlePowerStatus(_ status: AXUIElement, window: AXUIElement) -> Bool {
        let exactStatus = Self.hasClass(status, "KeyboardAnnouncement-")
        guard let focus = API.focusObject, focus.axRole == "AXMenuItem",
              focus.name == "Power" || Self.hasClass(focus.element, "SliderKeyboardControl-"),
              let parent = focus.element.element(kAXParentAttribute), exactStatus || parent.role != "AXMenu",
              let owner = status.element(kAXParentAttribute) else { return exactStatus }
        let sibling = owner.isSame(parent)
        guard sibling || exactStatus else { return false }
        let keyAt = InputManager.lastKeyDownAt
        guard ["kb:leftArrow", "kb:rightArrow"].contains(InputManager.lastKeyIdentifier),
              Date().timeIntervalSince(keyAt) < 0.4 else { return true }
        guard powerSpokenAt != keyAt else { return true }
        readPower(item: ElementKey(focus.element), window: ElementKey(window), keyAt: keyAt,
                  reason: .status(ElementKey(status), owner: sibling ? nil : ElementKey(owner)))
        return true
    }

    // The level can change without an AX notification. The focused row does not expose it, but
    // the part of the picker that shows the current model and effort updates.
    private func watchPowerArrow(_ gesture: KeyboardGesture) {
        guard ["kb:leftArrow", "kb:rightArrow"].contains(gesture.identifier),
              InputManager.lastKeyIdentifier == gesture.identifier, eligible,
              config.presentation.reportDynamicContentChanges, let focus = API.focusObject,
              focus.axRole == "AXMenuItem",
              focus.name == "Power" || Self.hasClass(focus.element, "SliderKeyboardControl-") else { return }
        let item = ElementKey(focus.element)
        let known = powerFocus?.item == item ? powerFocus : nil
        guard let window = known?.window ?? AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute).map(ElementKey.init)
        else { return }
        let keyAt = InputManager.lastKeyDownAt
        let generation = visit
        let previousLevel = known?.level
        for delay in [0.12, 0.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, generation == visit, powerSpokenAt != keyAt,
                      InputManager.lastKeyDownAt == keyAt,
                      API.focusObject?.isSameElement(as: item.element) == true else { return }
                readPower(item: item, window: window, keyAt: keyAt, reason: .arrow(previousLevel: previousLevel))
            }
        }
    }

    private func canReadPower(item: ElementKey, window: ElementKey, keyAt: Date) -> Bool {
        eligible && config.presentation.reportDynamicContentChanges && InputManager.lastKeyDownAt == keyAt &&
            API.focusObject?.isSameElement(as: item.element) == true &&
            AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute)?.isSame(window.element) == true
    }

    private func readPower(item: ElementKey, window: ElementKey, keyAt: Date, reason: PowerRead) {
        let generation = visit
        let runner: AXWalkRunner<PowerReading>
        if case .arrow = reason { runner = powerArrowReader } else { runner = powerStatusReader }
        runner.submit(collect: { request in
            let budget = AXWalkBudget(request: request, duration: 100_000_000, maxAXQueries: 48)
            let reading = AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
                let track = Self.powerTrack(for: item.element)
                if case .status(let source, let owner) = reason {
                    if let owner, track?.isSame(owner.element) != true { return PowerReading() }
                    let text = ClaudeTranscript.text(of: source.element, skipHidden: false)
                    return PowerReading(level: Self.currentPower(on: track), announcement: text)
                }
                return PowerReading(level: Self.currentPower(on: track))
            }
            return budget.check() ? reading : PowerReading()
        }, publish: { [weak self] reading in
            guard let self, generation == visit, canReadPower(item: item, window: window, keyAt: keyAt) else { return }
            let previousLevel = powerFocus?.item == item && powerFocus?.window == window ? powerFocus?.level : nil
            let text: String
            let log: String
            switch reason {
            case .focus(let announce):
                if announce, reading.level == previousLevel { return }
                text = announce ? reading.level : ""
                log = "codex: power level read on focus"
            case .status:
                guard powerSpokenAt != keyAt, !reading.announcement.isEmpty else { return }
                powerSpokenAt = keyAt
                text = reading.announcement
                log = "codex: power status read"
            case .arrow(let baseline):
                guard powerSpokenAt != keyAt, !reading.level.isEmpty, reading.level != baseline else { return }
                powerSpokenAt = keyAt
                text = reading.level
                log = "codex: power level changed without a status"
            }
            if !reading.level.isEmpty { powerFocus = (item, window, reading.level) }
            guard !text.isEmpty else { return }
            SilentArrowWatch.noteEvent()
            speakInChat { Speech.speakNews(text) }
            Log.io(log)
        })
    }

    nonisolated private static func belongsToWeb(_ element: AXUIElement, web: AXUIElement, budget: AXWalkBudget) -> Bool {
        var node: AXUIElement? = element
        for _ in 0..<32 {
            guard let current = node, budget.visit() else { return false }
            if current.isSame(web) { return true }
            let role = current.role
            if role == "AXWebArea" || role == "AXWindow" { return false }
            node = current.element(kAXParentAttribute)
        }
        return false
    }

    // Some desktop versions publish replies through a polite live region. This fallback keeps the
    // whole text and the window/chat that owned it. Urgent alerts still go through the ordinary reader.
    package override func handleEvent(_ event: Event, next: () -> Void) {
        readingReturn.observe(event)
        if chatSwitch == nil, eligible, readingReturn.keepsPlace(on: event) { return }
        // Codex can report the document's caret while native focus is still on its container.
        if event.kind == .caret, let ticket = chatSwitch, eligible, ticket.caretWebAreas.count < 4,
           EventHandler.sameDocumentProcess(event.obj.pid, pid), event.obj.axRole == "AXWebArea" {
            ticket.caretWebAreas.insert(ElementKey(event.obj.element))
        }
        if event.kind == .gainFocus, let ticket = chatSwitch, eligible,
           EventHandler.sameDocumentProcess(event.obj.pid, pid), API.focusObject?.isSameElement(as: event.obj) == true {
            ticket.reportedFocus = ["AXTextArea", "AXWebArea"].contains(event.obj.axRole) ? ElementKey(event.obj.element) : nil
            ticket.deferredWebFocus = nil
            if let page = API.focusTreeInterceptor, EventHandler.sameDocumentProcess(page.webArea.pid, pid) {
                holdReading(ticket, on: page)
            }
            if event.obj.axRole == "AXWebArea" {
                ticket.deferredWebFocus = event
                return
            }
        }
        // The popup's expansion already announces model and effort. Add the current effort only
        // when returning to Power, and keep suppressing the matching group name on opening.
        let keyAt = InputManager.lastKeyDownAt
        let openingKey = ["kb:enter", "kb:numpadEnter", "kb:space"].contains(InputManager.lastKeyIdentifier)
            && Date().timeIntervalSince(keyAt) < 0.4
        if event.kind == .loseFocus, event.obj.axRole == "AXPopUpButton", openingKey { powerPickerOpenedAt = keyAt }
        if event.kind == .loseFocus, powerFocus?.item.element.isSame(event.obj.element) == true {
            powerFocus = nil
            powerStatusReader.cancel()
            powerArrowReader.cancel()
        }
        if event.kind == .gainFocus, event.obj.axRole == "AXMenuItem", eligible,
           config.presentation.reportDynamicContentChanges, API.focusObject?.isSameElement(as: event.obj) == true,
           event.obj.name == "Power" || Self.hasClass(event.obj.element, "SliderKeyboardControl-"),
           let window = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute) {
            next()
            let item = ElementKey(event.obj.element), windowKey = ElementKey(window)
            if powerFocus?.item != item || powerFocus?.window != windowKey { powerFocus = (item, windowKey, nil) }
            readPower(item: item, window: windowKey, keyAt: keyAt,
                      reason: .focus(announce: powerPickerOpenedAt != keyAt))
            return
        }
        if event.kind == .focusEntered, event.obj.axRole == "AXGroup", openingKey, eligible,
           let opener = API.focusObject, opener.axRole == "AXPopUpButton",
           !event.obj.name.isEmpty, event.obj.name == opener.name { return }
        if event.kind == .gainFocus, event.obj.axRole == "AXHeading", eligible,
           ["ChatGPT said:", "Codex said:", "You said:"].contains(event.obj.name) {
            schedule(after: .milliseconds(180))
        }
        guard event.kind == .liveRegionChange, event.obj.element.string("AXARIALive") != "assertive" else { next(); return }
        guard eligible, config.presentation.reportDynamicContentChanges else { return }
        let element = event.obj.element
        // Web elements sometimes omit AXWindow. Check their actual ancestry before attributing a notice.
        var node: AXUIElement? = element
        var window = element.element(kAXWindowAttribute)
        var web: AXUIElement?
        for _ in 0..<24 {
            guard let ancestor = node else { break }
            let role = ancestor.role
            if role == "AXWebArea" { web = ancestor; if window != nil { break } }
            if role == "AXWindow" { window = ancestor; break }
            node = ancestor.element(kAXParentAttribute)
        }
        guard let window, let front = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute),
              window.isSame(front) else { return }
        if web == nil { next(); return }
        let isStatus = element.string(kAXSubroleAttribute) == "AXApplicationStatus" || element.string("AXARIARole") == "status"
        if isStatus, handlePowerStatus(element, window: window) { return }
        let page: CodexTranscript.Page
        if let known = state.current, CodexTranscript.present(known, window: window) {
            if let web, let current = known.web, !web.isSame(current) { next(); return }
            page = known.page
        } else {
            let native = CodexTranscript.chatTitle(CodexTranscript.name(window))
            let document = web.map { CodexTranscript.chatTitle(CodexTranscript.name($0)) } ?? ""
            page = CodexTranscript.Page(window: ElementKey(window), address: web.map(CodexTranscript.chatAddress) ?? "",
                                        title: native.isEmpty ? document : native, anchor: web.map(ElementKey.init))
        }
        guard page.identified else {
            if readReplies || isStatus { next() }
            return
        }
        let source = ElementKey(element)
        if let index = notices.firstIndex(where: { $0.source == source && $0.page.sameChat(as: page) }) {
            notices[index].changedAt = Date()
            notices[index].needsRead = true
        } else {
            if notices.count >= 12 { notices.removeFirst() }
            notices.append(Notice(source: source, page: page, changedAt: Date(), isStatus: isStatus))
        }
    }

    private func deliverNotice(for reading: CodexTranscript.Reading, now: Date) {
        guard config.presentation.reportDynamicContentChanges else { notices.removeAll(); return }
        notices.removeAll { now.timeIntervalSince($0.changedAt) > 30 && !$0.needsRead && $0.progress.hasDelivered($0.text) }
        let body = reading.reply.filter { !$0.isWhitespace }
        for index in notices.indices where !notices[index].needsRead && notices[index].page.sameChat(as: reading.page) {
            let notice = notices[index]
            guard now.timeIntervalSince(notice.changedAt) >= 1.5 else { continue }
            // A live echo of the assistant is already owned by the transcript, including while it streams.
            let text = notice.text.filter { !$0.isWhitespace }
            let news = notices[index].progress.pendingText(notice.text)
            guard !news.isEmpty, body.isEmpty || (!body.contains(text) && !text.hasPrefix(body)) else { continue }
            guard readReplies || notice.isStatus else { continue }
            if let lastLive, now.timeIntervalSince(lastLive.at) < 30, lastLive.text == notice.text { continue }
            lastLive = (notice.text, now)
            speakInChat { Speech.speakNews(news) }
            break
        }
    }
}
