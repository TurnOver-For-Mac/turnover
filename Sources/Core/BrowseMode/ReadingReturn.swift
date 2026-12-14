// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

/// Keeps a conversation's browse cursor when the app automatically focuses its composer on return.
package final class ReadingReturn {
    private let pid: pid_t
    private let composer: String
    private let category: String
    private let pasteCommand: String
    private let pasteDescription: String
    private let conversation: (BrowseModeDocument, Bool) -> AnyHashable?
    private let mayFocusDocumentFirst: Bool

    package init(pid: pid_t, composer: String, category: String, pasteCommand: String, pasteDescription: String,
                 mayFocusDocumentFirst: Bool = false,
                 conversation: @escaping (BrowseModeDocument, Bool) -> AnyHashable? = { page, returning in
                     guard !page.lastURL.isEmpty else { return nil }
                     guard !returning || page.addressNow == .address(page.lastURL) else { return nil }
                     return page.lastURL
                 }) {
        self.pid = pid
        self.composer = composer
        self.category = category
        self.pasteCommand = pasteCommand
        self.pasteDescription = pasteDescription
        self.mayFocusDocumentFirst = mayFocusDocumentFirst
        self.conversation = conversation
    }
    /// The conversation page that last had the keyboard.
    private weak var page: BrowseModeDocument?
    private struct Departure {
        weak var page: BrowseModeDocument?
        let conversation: AnyHashable
        var documentWasFocused = false
    }
    /// What the person left: set as the app leaves the front, and only when the page was in browse mode.
    private var left: Departure?
    /// Keys that had arrived when the app came back to the front, and when.
    private var arrival: (keys: Int, at: Date)?
    /// The composer that has native focus while the browse cursor stays in the reply.
    private var keptOver: AXUIElement?
    private weak var keptPage: BrowseModeDocument?
    /// How long after the app comes back its own composer focus still counts as the app's, not the person's.
    package static let arrivalWindow: TimeInterval = 2
    package var now: () -> Date = Date.init
    package var isKeepingPlace: Bool { keptOver != nil }

    /// Every event in the app passes here first: the page with the keyboard is noted, and a kept place ends as soon as
    /// the focus moves on or the mode changes.
    package func observe(_ event: Event) {
        if let current = API.focusTreeInterceptor, current.webArea.pid == pid {
            page = current
        } else if event.kind == .gainFocus, API.focusObject?.isSameElement(as: event.obj) == true {
            page = nil
        }
        guard let kept = keptOver else { return }
        if event.kind == .gainFocus, !event.obj.element.isSame(kept) { endKeeping() }
        else if keptPage?.passThrough != false { endKeeping() }
    }

    /// The app left the front.
    package func departed() {
        endKeeping()
        arrival = nil
        guard let page, !page.passThrough, !page.navigationWaiting, !page.buffer.lines.isEmpty,
              let identity = conversation(page, false) else {
            left = nil
            return
        }
        left = Departure(page: page, conversation: identity)
    }

    /// The app came back to the front.
    package func arrived() {
        arrival = (ScriptHandler.keysArrivedCount, now())
    }

    /// Consume the app's automatic return focus and speak the retained line once.
    package func keepsPlace(on event: Event) -> Bool {
        guard event.kind == .gainFocus, event.obj.axRole != "AXWindow", let departure = left else { return false }
        left = nil
        guard let arrival, ScriptHandler.keysArrivedCount == arrival.keys,
              now().timeIntervalSince(arrival.at) < Self.arrivalWindow,
              API.focusObject?.isSameElement(as: event.obj) == true,
              let page = API.focusTreeInterceptor, page === departure.page,
              page.focusFromOutside || departure.documentWasFocused,
              !page.passThrough, !page.navigationWaiting, !page.buffer.lines.isEmpty else { return false }
        let isComposer = event.obj.axRole == "AXTextArea" && event.obj.name == composer
        let isDocument = mayFocusDocumentFirst && !departure.documentWasFocused && event.obj.isSameElement(as: page.webArea)
        guard isComposer || isDocument, conversation(page, true) == departure.conversation else { return false }
        page.focusFromOutside = false
        page.positionMovedAt = now()
        if isDocument {
            // Some apps briefly focus the document before giving the composer the keyboard.
            left = Departure(page: page, conversation: departure.conversation, documentWasFocused: true)
        } else {
            self.arrival = nil
            if let field = event.obj as? EditableText { field.initAutoSelectDetection() }
            keptOver = event.obj.element
            keptPage = page
        }
        Log.io("\(category): kept the conversation reading place on return")
        // The buffer read in after the return re-anchors this position by its line's text (didPublish), so a transcript
        // that re-rendered keeps the same line, or the nearest place it can find.
        if !departure.documentWasFocused { page.speakUnit(.line) }
        return true
    }

    /// Paste into the focused composer and enter focus mode so subsequent keys type there as well.
    package func script(for gesture: KeyboardGesture, owner: ScriptableObject) -> Script? {
        guard let kept = keptOver, gesture.identifier == normalizeGestureIdentifier("kb:command+v") else { return nil }
        guard let page = keptPage, API.focusTreeInterceptor === page, !page.passThrough,
              API.focusObject?.element.isSame(kept) == true else {
            endKeeping()
            return nil
        }
        return Script(name: pasteCommand, description: pasteDescription, category: category, owner: owner) { [weak self] key in
            guard let self else { key.send(); return }
            endKeeping()
            if API.focusTreeInterceptor === page, API.focusObject?.element.isSame(kept) == true {
                Log.io("\(category): Command V enters focus mode on the composer after a return")
                page.setPassThrough(true, announce: true)
                if let at = page.buffer.offset(of: kept) { page.position = at }
            }
            key.send()
        }
    }

    private func endKeeping() {
        keptOver = nil
        keptPage = nil
    }
}
