// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

extension BrowseModeDocument {
    /// When "nothing on this page yet" was last said.
    static var nothingYetSaidAt = Date.distantPast
    /// Whether it may be said again: not within two seconds. Pure.
    public nonisolated static func nothingYetDue(last: Date, now: Date) -> Bool { now.timeIntervalSince(last) >= 2 }
    /// "Nothing on this page yet", said once for a run of keys: three keys that had queued behind a page that was
    /// not answering each said it, in the same millisecond, and six times in twelve seconds (11 Nov 2026).
    func sayNothingOnPageYet() {
        guard Self.nothingYetDue(last: Self.nothingYetSaidAt, now: Date()) else {
            Log.io("browse mode: \"nothing on this page yet\" was said a moment ago; not said again")
            return
        }
        Self.nothingYetSaidAt = Date()
        Speech.speakMessage(String(localized: "nothing on this page yet; it may still be loading", comment: "Spoken message"))
    }

    /// A command that arrived during the first collection runs once its content is available. A later key,
    /// navigation or focus departure retires it. Claude's explicit switch queue retains every key while
    /// its page stays focused.
    /// The event-tap decision still returns immediately.
    package func deferInitialContent(_ action: @escaping () -> Void) -> Bool {
        if navigationReplaying { return false }
        if navigationWaiting {
            // 14 Nov 2026 review: neither a newer key nor the switch ceiling may throw a held key away.
            navigationHadCommand = true
            navigationRetries.append(({ _ in action() }, false))
            return true
        }
        guard buffer.lines.isEmpty, buffer.isLoading else { return false }
        if earlyTitleURL == lastURL { navigationHadCommand = true }
        let epoch = pageGeneration, intent = bufferIntent, keys = ScriptHandler.keysArrivedCount
        let ticket = ModeAnnouncement.navigationStarted(self)
        buffer.build { [weak self] in
            guard let self else { return }
            // A discarded callback releases only its own wait, never a newer command's ticket.
            defer { ModeAnnouncement.navigationFinished(self, ticket: ticket) }
            guard pageGeneration == epoch, bufferIntent == intent, ScriptHandler.keysArrivedCount == keys, API.focusTreeInterceptor === self, !passThrough else { return }
            if !buffer.lines.isEmpty { action() }
            else {
                sayNothingOnPageYet()
                watchForContent()
            }
        }
        return true
    }

    func contentScript(_ script: Script, fromBrowseGesture: Bool = false) -> Script {
        // The page being left after Return in the address field: its keys are refused (16 Nov 2026). Escape, which
        // switches the mode back, is not about the page's content.
        if pageIsOnItsWay, script.name != "disablePassThrough" { return refusingScript(for: script) }
        let holdingReading = holdsNavigationReading
        if holdingReading, script.name == "disablePassThrough" { return script }
        if !holdingReading, !passThrough, pageSilent, !buffer.lines.isEmpty { return copyOnlyScript(script) }
        let firstContentIsLoading = !passThrough &&
            buffer.lines.isEmpty &&
            buffer.isLoading
        guard navigationWaiting ||
              firstContentIsLoading else { return script }
        let quickLetterGoesToApp = holdingReading && fromBrowseGesture && script.category == "Quick navigation" && !singleLetterNavigation
        let deferred = Script(name: script.name, description: script.description, category: script.category, owner: self) { [weak self] gesture in
            guard let self else { return }
            if holdingReading || holdsNavigationReading {
                guard let owner = API.focusTreeInterceptor,
                      EventHandler.sameDocumentProcess(owner.webArea.pid, webArea.pid),
                      EventHandler.sameDocumentProcess(AXHandler.shared.activePid, webArea.pid) else { return }
                if quickLetterGoesToApp { gesture.send(); return }
                if script.name == "activatePosition" { logNavigationActivationRefusal(gesture) }
                else if Self.canHoldNavigationScript(script) {
                    // The wait can finish or move to another document between key lookup and execution.
                    if !owner.deferNavigationReading(scriptNamed: script.name, gesture: gesture) {
                        owner.runNavigationReading(named: script.name, gesture: gesture)
                    }
                } else { Log.io("browse mode: \(script.name) refused while the destination is uncertain") }
                return
            }
            if !deferInitialContent({ script.handler(gesture) }) { script.handler(gesture) }
        }
        deferred.canPropagate = script.canPropagate
        deferred.bypassInputHelp = script.bypassInputHelp
        deferred.resumesSayAll = script.resumesSayAll
        deferred.isAvailable = script.isAvailable
        return deferred
    }

    /// A browse mode command on a page that is not answering: it runs inside the copy (readFromCopyIfSilent), so a
    /// command that reads goes on reading what was read, and nothing is asked of the page.
    func copyOnlyScript(_ script: Script) -> Script {
        let fromCopy = Script(name: script.name, description: script.description, category: script.category, owner: self) { [weak self] gesture in
            guard let self else { return }
            if !readFromCopyIfSilent({ script.handler(gesture) }) { script.handler(gesture) }
        }
        fromCopy.canPropagate = script.canPropagate
        fromCopy.bypassInputHelp = script.bypassInputHelp
        fromCopy.resumesSayAll = script.resumesSayAll
        fromCopy.isAvailable = script.isAvailable
        return fromCopy
    }

    /// Keep the copy and reading position until the app confirms that the shortcut navigated.
    package func beginNavigationWait(keepingFocusMode: Bool = false, readingOnly: Bool = false) {
        bufferIntent += 1
        navigationWaiting = true
        navigationHoldsOnlyReading = readingOnly
        if navigationRetries.isEmpty { navigationHadCommand = false }
        earlyTitleURL = nil
        lastQuickNavTarget = nil
        lastChain = []
        if !keepingFocusMode { setPassThrough(false, announce: true) }
    }

    /// Explicit review commands resolve the current document again after an app replaces its web area.
    package func deferNavigationReading(_ action: @escaping (BrowseModeDocument) -> Void) -> Bool {
        guard holdsNavigationReading else { return false }
        navigationHadCommand = true
        navigationRetries.append((action, true))
        return true
    }

    var holdsNavigationReading: Bool { navigationWaiting && navigationHoldsOnlyReading }

    static func canHoldNavigationScript(_ script: Script) -> Bool {
        script.category == "Quick navigation" || script.name.hasPrefix("moveBy") ||
            script.name.hasPrefix("select") ||
            ["startOfLine", "endOfLine", "topOfDocument", "bottomOfDocument", "elementsList"].contains(script.name)
    }

    func deferNavigationReading(scriptNamed name: String, gesture: KeyboardGesture) -> Bool {
        deferNavigationReading { $0.runNavigationReading(named: name, gesture: gesture) }
    }

    private func runNavigationReading(named name: String, gesture: KeyboardGesture) {
        guard let script = registeredBrowseScript(named: name) else { return }
        let wasReading = navigationReplayingReading
        navigationReplayingReading = true
        defer { navigationReplayingReading = wasReading }
        script.handler(gesture)
    }

    @discardableResult
    func refuseNavigationActivation(_ gesture: KeyboardGesture) -> Bool {
        guard holdsNavigationReading else { return false }
        logNavigationActivationRefusal(gesture)
        return true
    }

    private func logNavigationActivationRefusal(_ gesture: KeyboardGesture) {
        Log.io("browse mode: \(gesture.logDescription(secure: true)) activation refused while the destination is uncertain")
    }

    package func transferNavigationReading(to destination: BrowseModeDocument) {
        guard self !== destination, holdsNavigationReading, destination.holdsNavigationReading else { return }
        let reading = navigationRetries.filter { $0.rebindsToFocus }
        guard !reading.isEmpty else { return }
        navigationRetries.removeAll { $0.rebindsToFocus }
        navigationHadCommand = !navigationRetries.isEmpty
        // The previous owner held these keys before the destination began taking its own.
        destination.navigationRetries.insert(contentsOf: reading, at: 0)
        destination.navigationHadCommand = true
    }

    /// Retire queued commands when their destination was superseded, or they belong to another root.
    package func cancelNavigationWait() {
        navigationWaiting = false
        navigationHoldsOnlyReading = false
        navigationRetries.removeAll()
        navigationHadCommand = false
        bufferIntent += 1
    }

    /// An app has confirmed a different document in this root, even if its AXURL is shared.
    package func rebuildAfterConfirmedNavigation(preserveFocusMode: Bool, ready: @escaping () -> Void) {
        if case .address(let address) = addressNow { lastURL = address }
        announcedURL = lastURL
        announceWhenReady = false
        cancelBuffer()
        hiddenRunner.cancel(); hiddenFocus = nil; hiddenKnown = nil; hiddenLearned = nil; hiddenCheckUntil = .distantPast
        lastFocusElement = nil
        lastQuickNavTarget = nil
        lastChain = []
        lastWebSelection = nil
        buffer.newPage()
        position = 0
        setPassThrough(preserveFocusMode, announce: false)
        let epoch = pageGeneration
        buffer.build { [weak self] in
            guard let self, pageGeneration == epoch, API.focusTreeInterceptor === self else { return }
            ready()
        }
        watchWhileFilling()
    }

    package func finishNavigationWait(title: String?, announce: Bool = true, beforeReading: (() -> Void)? = nil) {
        guard navigationWaiting else { return }
        navigationWaiting = false
        let readingOnly = navigationHoldsOnlyReading
        navigationHoldsOnlyReading = false
        earlyTitleURL = lastURL
        let retries = navigationRetries
        navigationRetries = []
        // Retire the queue on departure, including a blocked provider's independent deadline.
        // A fallback such as Tab posts to the system's focused app, so it must never replay there.
        func stillFrontmost() -> Bool {
            let front = AXHandler.shared.activePid
            return API.focusTreeInterceptor === self &&
                (readingOnly ? EventHandler.sameDocumentProcess(front, webArea.pid) : front == webArea.pid)
        }
        guard stillFrontmost() else { return }
        if let beforeReading {
            beforeReading()
            guard stillFrontmost(), !navigationWaiting else { return }
        }
        if let title,
           !title.isEmpty { announceNavigationTitle(title) }
        if announce,
           !buffer.lines.isEmpty { announcePage() }
        // Drain once while still focused, including at the ceiling. Replayed commands cannot
        // fall back into first-content deferral and silently expire behind a later key (14 Nov 2026 review).
        navigationReplaying = true
        defer { navigationReplaying = false }
        for retry in retries {
            guard stillFrontmost(), !readingOnly || !navigationWaiting else { return }
            retry.action(self)
        }
    }

    func announceNavigationTitle(_ title: String) {
        earlyTitleURL = lastURL
        Speech.speakMessage(title)
    }

    func configureBuffer() {
        buffer.acceptsSnapshot = { [weak self] snapshot in
            guard let self else { return false }
            // A navigation can complete after the request but before its first AX read. Comparing only the
            // worker's start/end URL would miss that case and publish a new page under the old caret/address.
            guard let value = snapshot.nodes[ElementKey(webArea)]?.attributes["AXURL"]?.value else { return true }
            let address = (value as? URL)?.absoluteString ?? (value as? String) ?? ""
            return address == lastURL
        }
        buffer.didInvalidate = { [weak self] in
            guard let self, API.focusTreeInterceptor === self else { return }
            refreshIfNavigated()
            buffer.build()
        }
        buffer.didFail = { [weak self] in
            guard let self, API.focusTreeInterceptor === self else { return }
        }
        var oldSelection: (anchor: Int, caret: Int, page: Int, prefix: String)?
        buffer.willPublish = { [weak self] in
            guard let self else { return }
            if let anchor = selectionAnchor, let (_, end) = selectedRange, end <= buffer.text.length {
                oldSelection = (anchor, position, pageGeneration, text(0, end))
            } else {
                oldSelection = nil
            }
            publicationWasEmpty = buffer.lines.isEmpty
            publicationAnchor = buffer.lines.isEmpty ? nil : BrowseModeHandler.Saved(offset: position, text: lineText(at: position))
        }
        buffer.didPublish = { [weak self] in
            guard let self else { return }
            let movedAt = positionMovedAt
            if let anchor = publicationAnchor { position = resumeOffset(anchor) }
            else { position = resumeOffset(BrowseModeHandler.cameBackByHistory ? BrowseModeHandler.shared.savedPosition(for: lastURL) : nil) }
            // A changed prefix gives no proof that the old offsets still describe the same selection.
            if let previous = oldSelection, previous.page == pageGeneration {
                let end = max(previous.anchor, previous.caret)
                if end <= buffer.text.length, text(0, end).utf16.elementsEqual(previous.prefix.utf16) {
                    position = previous.caret
                    setSelectionAnchor(previous.anchor)
                }
            }
            oldSelection = nil
            positionMovedAt = movedAt
            publicationAnchor = nil
            guard API.focusTreeInterceptor === self else { return }
            if Core.active, publicationWasEmpty, !buffer.lines.isEmpty, pageLoadSounded != pageGeneration {
                pageLoadSounded = pageGeneration
                Tones.pageLoaded()
            }
            // Nothing is said of a long page as it arrives: its rest is read on by itself (WebBuffer.fillOnIfWanted),
            // and "read in part" is for the reader who gets to the end of what there is first (reportBufferEnd).
            if buffer.rootFailed { followAfterRootFailure() }
            if !buffer.lines.isEmpty, !passThrough, (announceWhenReady || announcedURL != lastURL) {
                announceWhenReady = false
                announcePage()
            }
        }
    }

    func followFocusAfterBuild(_ element: AXUIElement, requiresFocus: Bool = true) {
        let epoch = pageGeneration
        let movedAt = positionMovedAt
        let intent = bufferIntent
        buffer.build { [weak self] in
            guard let self, pageGeneration == epoch, bufferIntent == intent, API.focusTreeInterceptor === self,
                  positionMovedAt == movedAt,
                  !requiresFocus || API.focusObject.map({ focusPlace(of: $0.element).isSame(element) }) == true else { return }
            if let at = buffer.offset(of: element) { position = at }
        }
    }

    func reportBufferEnd(forward: Bool, fromCopy: Bool = false) {
        if !forward { Speech.speakMessage(String(localized: "top", comment: "Spoken message")) }
        else if buffer.isLoading &&
                !fromCopy { Speech.speakMessage(String(localized: "loading page", comment: "Spoken message")) }
        else if buffer.stoppedAtLimit { Speech.speakMessage(String(localized: "page read in part, it is very long", comment: "Spoken message")) }
        else if buffer.lines.isEmpty { sayNothingOnPageYet() }
        else { Speech.speakMessage(String(localized: "bottom", comment: "Spoken message")) }
    }

    func cancelBuffer() {
        clearSelection()
        pageGeneration += 1
        rootRunner.cancel(); discoveringRoot = false; followingRootFailure = false
        watchingFor = nil
        buffer.cancel()
    }
}
