// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AppKit
import ApplicationServices
import TurnOverAX

/// Claude 5.1231.2, macOS 27.2, 15 Nov 2026: browser return reports the conversation's
/// web area, leaving letters trapped until punctuation gives its Prompt native focus.
/// The return, a sent message, and typing from browse mode share the same verified Prompt lookup.
package final class ClaudeBrowserReturn {
    private enum Reason { case browserReturn, afterSend, browseTyping }

    private let pid: pid_t
    private var generation = 0
    private var reason: Reason?
    private weak var page: BrowseModeDocument?
    private var pageEpoch: Int?
    private var prompt: AXUIElement?
    private var held: [KeyboardGesture] = []
    private var pendingKeys = 0
    private var latestKeys = 0
    private var searchUntil = Date.distantPast
    private static let holdLifetime: TimeInterval = 0.5
    /// The arming lapses this long after the shortcut if the Prompt has not been found, so a letter
    /// pressed much later in browse mode is never held and typed into the Prompt.
    package static let armedLifetime: TimeInterval = 2.0
    private var armedUntil = Date.distantPast
    private var lapsed: Bool { prompt == nil && now() >= armedUntil }
    private weak var cachedPromptPage: BrowseModeDocument?
    private var cachedPromptRevision = -1
    private var cachedPrompt: AXUIElement?
    private weak var sendingPage: BrowseModeDocument?
    private struct Send {
        let prompt: AXUIElement
        let epoch: Int
        let expires: Date
        let enter: Int
        var keys: Int
        var forwarded = false
    }
    private var send: Send?
    private var currentSend: Send? {
        guard let send, now() < send.expires else { return nil }
        return send
    }
    private var activeSend: Send? { currentSend.flatMap { $0.forwarded ? $0 : nil } }
    package var tracksSend: Bool { activeSend != nil }
    private static let sendLifetime: TimeInterval = 120
    private let reader = AXWalkRunner<Bool>()
    package var now: () -> Date = Date.init
    package var confirm: (AXUIElement, @escaping (Bool) -> Void) -> Void = { element, done in
        BrowseModeDocument.confirmFocus(element, done: done)
    }

    package var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    package var hasNativeFocus: (AXUIElement) -> Bool = { element in
        let app = AXUIElementCreateApplication(element.pid)
        AXUIElementSetMessagingTimeout(app, 0.03)
        return app.element(kAXFocusedUIElementAttribute)?.isSame(element) == true
    }

    package init(pid: pid_t) { self.pid = pid }

    package func isConversation(_ page: BrowseModeDocument) -> Bool {
        URL(string: page.lastURL)?.host?.lowercased() == "claude.ai"
    }

    package func cancel() {
        generation += 1
        reason = nil
        page = nil
        pageEpoch = nil
        prompt = nil
        held = []
        pendingKeys = 0
        reader.cancel()
    }

    // 11 Dec 2026: sending from the Prompt in a new conversation changed the page address.
    // TurnOver ended focus mode even though the owner had not moved away to read the reply.
    package func prepareSend(from field: AXUIElement, in current: BrowseModeDocument, keys: Int, pressedAt: Date) {
        sendingPage = current
        send = Send(prompt: field, epoch: current.pageGeneration,
                    expires: pressedAt.addingTimeInterval(Self.sendLifetime), enter: keys, keys: keys)
    }

    package func forwardSend(enter: Int, valid: Bool) {
        guard send?.enter == enter else { return }
        if valid { send?.forwarded = true } else { forgetSend() }
    }

    package func pressedAt(_ key: KeyboardGesture) -> Date {
        let current = now()
        guard key.timestamp != 0 else { return current }
        let stamp = KeyboardEventTime.nanoseconds(key.timestamp)
        let uptime = DispatchTime.now().uptimeNanoseconds
        let age = uptime > stamp ? Double(uptime - stamp) / 1e9 : 0
        return current.addingTimeInterval(-age)
    }

    package func observeKeyAfterSend(_ key: KeyboardGesture) {
        // A speculative lookup has no tap sequence and cannot change the send record.
        guard let arrived = ScriptHandler.keyArrival, let send = currentSend else { return }
        if arrived <= send.keys { return }
        if arrived == send.keys + 1, key.isTypingKeyForCaretFocus || key.wouldTypeTextInBrowseMode,
           API.focusTreeInterceptor === sendingPage, API.focusTreeInterceptor?.passThrough == true,
           API.focusObject?.isSameElement(as: send.prompt) == true {
            self.send?.keys = arrived
        } else {
            forgetSend()
        }
    }

    private func forgetSend() {
        sendingPage = nil
        send = nil
    }

    package func replyFinished() {
        forgetSend()
        if reason == .afterSend { fail() }
    }

    package func keepsFocusModeOnPageChange(in current: BrowseModeDocument) -> Bool {
        guard current === sendingPage, isConversation(current), let send = activeSend,
              ScriptHandler.keysArrivedCount == send.keys else { return false }
        return API.focusObject?.isSameElement(as: send.prompt) == true
    }

    package func script(for key: KeyboardGesture, owner: ScriptableObject) -> Script? {
        if key.identifier == normalizeGestureIdentifier("kb:command+shift+b") {
            return Script(name: "claude_browserReturn", description: String(localized: "Shows or hides Claude's browser", comment: "Keyboard command"), category: "Claude", owner: owner) { [weak self] key in
                guard let self else { key.send(); return }
                cancel()
                // Opening the browser must preserve its own controls and typing.
                if let source = API.focusTreeInterceptor, source.webArea.pid == pid, !isConversation(source) {
                    reason = .browserReturn
                    armedUntil = now().addingTimeInterval(Self.armedLifetime)
                    latestKeys = ScriptHandler.keysArrivedCount
                    searchUntil = now().addingTimeInterval(Self.holdLifetime)
                    let request = generation
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.findPrompt(request) }
                }
                key.send()
            }
        }
        guard let reason else { return nil }
        if !held.isEmpty {
            guard let current = API.focusTreeInterceptor, owns(current),
                  now() < searchUntil else { fail(); return nil }
            guard key.isTypingKeyForCaretFocus || key.wouldTypeTextInBrowseMode else { fail(); return nil }
            // Once a typing run has started, even letters bound to quick navigation
            // belong to it. Native focus can arrive before confirmation.
            guard let target = uniquePrompt(in: current), canRedirectTyping(to: target, in: current) else {
                fail()
                return nil
            }
            return typingScript(for: key, in: current, owner: owner)
        }
        guard reason == .browserReturn else { return nil }
        guard !lapsed else { fail(); return nil }
        let typing = key.modifiers.subtracting(.shift).isEmpty && key.typedCharacter.map { !$0.isNewline && $0 != "\t" && $0 != "\u{8}" } == true
        guard typing else { fail(); return nil }
        guard let current = API.focusTreeInterceptor, current.webArea.pid == pid, isConversation(current) else {
            fail()
            return nil
        }
        if current.passThrough && held.isEmpty { cancel(); return nil }
        return typingScript(for: key, in: current, owner: owner)
    }

    // 11 Dec 2026: after reading a reply, typing keys with no browse command were
    // kept from the Prompt. The keys that did have commands still ran those commands.
    package func scriptForBrowseModeTrap(_ key: KeyboardGesture, in current: BrowseModeDocument, owner: ScriptableObject) -> Script? {
        guard current.webArea.pid == pid, isConversation(current), !current.passThrough,
              key.wouldTypeTextInBrowseMode, let target = uniquePrompt(in: current),
              canRedirectTyping(to: target, in: current) else { return nil }
        return typingScript(for: key, in: current, owner: owner)
    }

    private func canRedirectTyping(to target: AXUIElement, in current: BrowseModeDocument) -> Bool {
        guard let focus = API.focusObject else { return false }
        if focus.isSameElement(as: target) { return true }
        for object in [focus] + API.focusAncestors {
            if object.isSameElement(as: current.webArea) { return true }
            if object is EditableText || object.states.contains(.editable) { return false }
            if object.axRole == "AXWebArea" { break }
        }
        return true
    }

    private func uniquePrompt(in current: BrowseModeDocument) -> AXUIElement? {
        if cachedPromptPage === current, cachedPromptRevision == current.buffer.revision { return cachedPrompt }
        cachedPromptPage = current
        cachedPromptRevision = current.buffer.revision
        cachedPrompt = current.buffer.withSnapshot {
            var target: AXUIElement?
            for line in current.buffer.lines {
                guard let element = line.element, element.role == "AXTextArea",
                      element.string(kAXTitleAttribute) == "Prompt" else { continue }
                if let target, !target.isSame(element) { return nil }
                target = element
            }
            return target
        }
        return cachedPrompt
    }

    private func typingScript(for key: KeyboardGesture, in current: BrowseModeDocument, owner: ScriptableObject) -> Script? {
        let arrival = ScriptHandler.keyArrival ?? ScriptHandler.keysArrivedCount
        let deadline = pressedAt(key).addingTimeInterval(Self.holdLifetime)
        guard now() < deadline else { fail(); return nil }
        // Another key may already be at the tap, but only consecutive admitted keys can join this hold.
        if reason != nil, arrival != latestKeys, arrival != latestKeys + 1 {
            fail()
            return nil
        }
        let returning = reason == .browserReturn
        let request = generation
        let epoch = current.pageGeneration
        let script = Script(name: returning ? "claude_holdBrowserReturnTyping" : "claude_typeInPrompt",
                            description: String(localized: "Waits for Claude's Prompt to receive the keyboard", comment: "Keyboard command"),
                            category: "Claude", owner: owner) { [weak self] _ in
            guard let self, generation == request, pendingKeys > 0 else { return }
            pendingKeys -= 1
            findPrompt(request)
        }
        script.onKeyQueued = { [weak self, weak current] key in
            guard let self, let current, generation == request else { return }
            if reason == nil { beginPromptSearch(in: current, reason: .browseTyping, keys: arrival) }
            latestKeys = arrival
            held.append(key)
            pendingKeys += 1
            guard held.count == 1 else { return }
            searchUntil = min(searchUntil, deadline)
            if returning { searchUntil = deadline }
            page = current
            pageEpoch = epoch
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSince(now()))) { [weak self] in
                guard let self, generation == request else { return }
                fail()
            }
        }
        script.onKeyDropped = { [weak self] in
            guard let self, generation == request else { return }
            fail()
        }
        script.masksKeyInLog = true
        return script
    }

    private func beginPromptSearch(in current: BrowseModeDocument, reason: Reason, keys: Int) {
        self.reason = reason
        page = current
        pageEpoch = current.pageGeneration
        latestKeys = keys
        searchUntil = now().addingTimeInterval(Self.holdLifetime)
        armedUntil = searchUntil
    }

    private func owns(_ current: BrowseModeDocument) -> Bool {
        current.webArea.pid == pid && isConversation(current) && page === current && pageEpoch == current.pageGeneration
    }

    package func handleEvent(_ event: Event) {
        if event.kind == .appModuleLoseFocus || event.kind == .foreground {
            forgetSend()
            if event.kind == .appModuleLoseFocus || reason != .browserReturn { fail() }
            return
        }
        guard event.kind == .gainFocus else { return }
        if let send = currentSend {
            if send.forwarded, ScriptHandler.keysArrivedCount == send.keys,
               let current = sendingPage, API.focusTreeInterceptor === current, isConversation(current),
               event.obj.isSameElement(as: current.webArea) {
                restoreAfterSend(in: current, send: send)
            } else if API.focusTreeInterceptor !== sendingPage || !event.obj.isSameElement(as: send.prompt) {
                forgetSend()
            }
        }
        guard let reason else { return }
        if lapsed { fail(); return }
        if let prompt, event.obj.isSameElement(as: prompt) { return }
        if let current = API.focusTreeInterceptor, current.webArea.pid == pid,
           isConversation(current), page == nil || owns(current) {
            let destinationRoot = event.obj.isSameElement(as: current.webArea)
            let destinationPrompt = event.obj.axRole == "AXTextArea" && event.obj.name == "Prompt"
            if destinationRoot || destinationPrompt {
                if reason == .browserReturn, held.isEmpty { searchUntil = now().addingTimeInterval(Self.holdLifetime) }
                let request = generation
                DispatchQueue.main.async { [weak self] in self?.findPrompt(request) }
                return
            }
        }
        fail()
    }

    private func restoreAfterSend(in current: BrowseModeDocument, send: Send) {
        // The document refreshes its address in the same focus event. Root focus
        // without a page change may be navigation, so it cannot move the keyboard.
        DispatchQueue.main.async { [weak self, weak current] in
            guard let self, let current, let live = activeSend, live.expires == send.expires,
                  sendingPage === current, API.focusTreeInterceptor === current else { return }
            forgetSend()
            guard reason == nil, current.pageGeneration != send.epoch, isConversation(current),
                  ScriptHandler.keysArrivedCount == live.keys,
                  API.focusObject?.isSameElement(as: current.webArea) == true else { return }
            beginPromptSearch(in: current, reason: .afterSend, keys: live.keys)
            searchUntil = min(searchUntil, live.expires)
            findPrompt(generation)
        }
    }

    private func findPrompt(_ request: Int) {
        guard let reason, generation == request else { return }
        guard API.focusPid == pid else { fail(); return }
        // A return remains armed until a command/departure, but never spins indefinitely
        // while an ignored shortcut or an incomplete copy offers no destination.
        guard now() < searchUntil else {
            if reason != .browserReturn || !held.isEmpty { fail() }
            return
        }
        guard let current = API.focusTreeInterceptor, isConversation(current) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.findPrompt(request) }
            return
        }
        if page != nil, !owns(current) { fail(); return }
        page = current
        pageEpoch = current.pageGeneration
        guard prompt == nil else { return }
        guard let target = uniquePrompt(in: current) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.findPrompt(request) }
            return
        }
        prompt = target
        let root = current.webArea
        reader.submit(collect: { work in
            AXReadScope.with(while: { !work.isCancelled }) {
                AXUIElementSetMessagingTimeout(target, 0.03)
                guard target.role == "AXTextArea", target.string(kAXTitleAttribute) == "Prompt" else { return false }
                var ancestor = target.element(kAXParentAttribute)
                let deadline = Date().addingTimeInterval(0.15)
                for _ in 0..<20 {
                    guard !work.isCancelled, Date() < deadline, let element = ancestor else { return false }
                    if element.isSame(root) { return true }
                    AXUIElementSetMessagingTimeout(element, 0.03)
                    ancestor = element.element(kAXParentAttribute)
                }
                return false
            }
        }, publish: { [weak self, weak current] valid in
            guard let self, let current, generation == request else { return }
            guard valid else { fail(); return }
            whenKeysSettled(in: current, request: request) { [weak self, weak current] in
                guard let self, let current else { return }
                if reason == .afterSend {
                    guard API.focusObject?.isSameElement(as: current.webArea) == true,
                          hasNativeFocus(current.webArea) else { fail(); return }
                }
                guard uniquePrompt(in: current)?.isSame(target) == true,
                      canRedirectTyping(to: target, in: current), frontmostPID() == pid else { fail(); return }
                confirm(target) { [weak self, weak current] focused in
                    guard let self, let current, generation == request else { return }
                    guard focused else { fail(); return }
                    whenKeysSettled(in: current, request: request) { [weak self, weak current] in
                        guard let self, let current else { return }
                        finishFocus(in: current, target: target)
                    }
                }
            }
        })
    }

    private func whenKeysSettled(in current: BrowseModeDocument, request: Int, _ action: @escaping () -> Void) {
        guard reason != nil, generation == request else { return }
        guard API.focusPid == pid, API.focusTreeInterceptor === current, owns(current),
              (reason == .browserReturn && held.isEmpty) || now() < searchUntil else { fail(); return }
        if pendingKeys == 0, ScriptHandler.keysArrivedCount == latestKeys {
            action()
            return
        }
        // 11 Dec 2026: reserve keys during lookup so a burst keeps its order, but wait for
        // each script to run. The app switcher can still refuse a queued key.
        guard !held.isEmpty else { fail(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self, weak current] in
            guard let self, let current else { return }
            whenKeysSettled(in: current, request: request, action)
        }
    }

    private func finishFocus(in current: BrowseModeDocument, target: AXUIElement) {
        guard hasNativeFocus(target), frontmostPID() == pid else { fail(); return }
        current.setPassThrough(true, announce: true)
        let keys = held
        let epoch = current.pageGeneration
        let deadline = searchUntil
        cancel()
        var reportedFailure = false
        for key in keys {
            ScriptHandler.queueInOrder(key, lookUp: false, notes: true, masked: true) { [weak self, weak current] _ in
                if !reportedFailure, let self, let current,
                   API.focusPid == pid, API.focusTreeInterceptor === current, current.pageGeneration == epoch,
                   current.passThrough, uniquePrompt(in: current)?.isSame(target) == true,
                   hasNativeFocus(target), frontmostPID() == pid, now() < deadline {
                    return nil
                }
                if !reportedFailure {
                    reportedFailure = true
                    Self.reportTypingFailure()
                }
                return "Claude's Prompt no longer has the keyboard or held typing expired"
            }
        }
    }

    private func fail() {
        let explain = !held.isEmpty
        cancel()
        if explain { DispatchQueue.main.async { Self.reportTypingFailure() } }
    }

    private static func reportTypingFailure() {
        Log.io("Claude: held typing could not be delivered to the Prompt")
        Speech.speakMessage(String(localized: "Prompt did not receive the keyboard; the held text was not typed", comment: "Claude browser return could not safely deliver typing"))
    }
}
