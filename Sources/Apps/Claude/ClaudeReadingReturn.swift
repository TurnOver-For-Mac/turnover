// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

/// Claude 5.x, macOS 27.2, CoExist on, 11 Dec 2026: reading down a reply in browse mode, away to Safari and back, the
/// place was lost. On return Claude puts the keyboard in its Prompt by itself ("gainFocus: AXTextArea \"Prompt\"" straight
/// after "foreground: AXWindow \"Claude\""), and browse mode follows any edit field it is given into focus mode. The shared
/// rule that keeps the reading place on a return (BrowseModeEvents, NVDA #3145) deliberately leaves an edit field out
/// since 14 Nov 2026, and only covers the control that last had the focus, so this module answers for its own Prompt.
///
/// Kept only when all of these hold: the person left this Claude window in browse mode, comes back to the same page at
/// the same address, the Prompt's focus is the app's own (no key since the app came back, within two seconds), and the
/// focus comes from outside the page. Anything else (focus mode when they left, another conversation, another window, a
/// key first) goes the ordinary way, into the Prompt. The Prompt keeps its native focus, so Tab, E or a click still
/// reaches it in focus mode as before.
///
/// The 14 Nov 2026 fault (turnover-2026-11-14T145341Z.log, 16388.7 s) came from this same state: the browse position on
/// Hide sidebar, the keyboard in the Prompt, a paste went into the Prompt, and the Space after it pressed Hide sidebar.
/// So while the place is kept over the Prompt, Command V first switches to focus mode on the Prompt, and the paste and
/// whatever follows it belong to the Prompt.
package final class ClaudeReadingReturn {
    private let pid: pid_t
    /// The Claude page that last had the keyboard.
    private weak var page: BrowseModeDocument?
    private struct Departure {
        weak var page: BrowseModeDocument?
        let url: String
    }
    /// What the person left: set as Claude leaves the front, and only when the page was in browse mode.
    private var left: Departure?
    /// Keys that had arrived when Claude came back to the front, and when.
    private var arrival: (keys: Int, at: Date)?
    /// The Prompt the reading place was kept over, while it still has the keyboard and browse mode is on.
    private var keptOver: AXUIElement?
    private weak var keptPage: BrowseModeDocument?
    /// How long after Claude comes back its own Prompt focus still counts as the app's, not the person's.
    package static let arrivalWindow: TimeInterval = 2
    package var now: () -> Date = Date.init

    package init(pid: pid_t) { self.pid = pid }

    package var isKeepingPlace: Bool { keptOver != nil }

    /// Every event in Claude passes here first: the page with the keyboard is noted, and a kept place ends as soon as
    /// the focus moves on or the mode changes.
    package func observe(_ event: Event) {
        if let current = API.focusTreeInterceptor, current.webArea.pid == pid { page = current }
        guard let kept = keptOver else { return }
        if event.kind == .gainFocus, !event.obj.element.isSame(kept) { endKeeping() }
        else if keptPage?.passThrough != false { endKeeping() }
    }

    /// Claude left the front.
    package func departed() {
        endKeeping()
        arrival = nil
        guard let page, !page.passThrough, !page.lastURL.isEmpty, !page.buffer.lines.isEmpty else {
            left = nil
            return
        }
        left = Departure(page: page, url: page.lastURL)
    }

    /// Claude came back to the front.
    package func arrived() {
        arrival = (ScriptHandler.keysArrivedCount, now())
    }

    /// The first focus after a return. True when it was the Prompt taking the keyboard by itself on the page the person
    /// left in browse mode: the reading place stays, its line is read, and the event goes no further.
    package func keepsPlace(on event: Event) -> Bool {
        guard event.kind == .gainFocus, event.obj.axRole != "AXWindow", let departure = left else { return false }
        // One return, one decision: whatever the first focus is, the departure is used up.
        left = nil
        guard let arrival, ScriptHandler.keysArrivedCount == arrival.keys,
              now().timeIntervalSince(arrival.at) < Self.arrivalWindow else { return false }
        self.arrival = nil
        guard event.obj.axRole == "AXTextArea", event.obj.name == "Prompt",
              let page = API.focusTreeInterceptor, page === departure.page,
              page.focusFromOutside, !page.passThrough, !page.navigationWaiting,
              !page.buffer.lines.isEmpty, page.lastURL == departure.url else { return false }
        // The conversation now, read as the page's own gain focus would read it. No answer is not the same
        // conversation: the ordinary way decides.
        guard case .address(let address) = page.addressNow, address == departure.url else { return false }
        page.focusFromOutside = false
        page.positionMovedAt = Date()   // Enter and Space are for the reading position, not the Prompt
        // Shift-arrow selections in the Prompt are still followed once the person moves there (see BrowseModeEvents).
        if let field = event.obj as? EditableText { field.initAutoSelectDetection() }
        keptOver = event.obj.element
        keptPage = page
        Log.io("claude: back on the conversation left in browse mode; the Prompt took the keyboard by itself, the reading position stays at \(page.position)")
        // The buffer read in after the return re-anchors this position by its line's text (didPublish), so a transcript
        // that re-rendered keeps the same line, or the nearest place it can find.
        page.speakUnit(.line)
        return true
    }

    /// Command V while the place is kept over the Prompt: the paste is for the Prompt, so focus mode comes first.
    package func script(for gesture: KeyboardGesture, owner: ScriptableObject) -> Script? {
        guard let kept = keptOver, gesture.identifier == normalizeGestureIdentifier("kb:command+v") else { return nil }
        guard let page = keptPage, API.focusTreeInterceptor === page, !page.passThrough,
              API.focusObject?.element.isSame(kept) == true else {
            endKeeping()
            return nil
        }
        return Script(name: "claude_pasteIntoPrompt", description: String(localized: "Pastes into Claude's Prompt after a return that kept the reading place", comment: "Keyboard command"), category: "Claude", owner: owner) { [weak self] key in
            guard let self else { key.send(); return }
            endKeeping()
            if API.focusTreeInterceptor === page, API.focusObject?.element.isSame(kept) == true {
                Log.io("claude: Command V with the Prompt's keyboard and the reading place kept; focus mode on the Prompt first")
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
