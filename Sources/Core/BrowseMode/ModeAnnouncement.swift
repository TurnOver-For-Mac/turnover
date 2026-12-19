// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

/// The sound of a mode switch plays as the switch is made (19 Dec 2026: waiting for the destination's words to end
/// put it about a second after the switch, by ear and in the log, behind a field's name). A switch by hand with
/// navigation sounds off says "focus mode" or "browse mode" (TurnOver Space and the Quick Nav chord play their own
/// sound as well; Escape says the words alone), and those words wait their turn:
/// 14 Nov 2026: an operation can request native focus and return before its label arrives. Keep the
/// mode words as an obligation until that item is reported (350 ms ceiling), then say them after
/// the item’s words complete.
/// An ordinary speech cancellation transfers the obligation; Control explicitly retires it.
///
/// Coming into a document says its mode when that differs from the mode last said, whichever document that was in
/// (19 Dec 2026, the owner's log: from Chrome's page in focus mode to Claude's in browse mode and on to a second
/// Claude window in focus mode, 6894 to 6896 s, with no sound at any of the three). This is NVDA's rule, read in
/// its source the same day (browseMode.py: reportPassThrough.last, event_treeInterceptor_gainFocus): an app with
/// no document in between changes nothing, and two documents in the same mode pass in silence.
package enum ModeAnnouncement {
    private struct Change {
        let document: BrowseModeDocument
        let before: Bool
        var announce: Bool
        var playSound: Bool
        var manual: Bool
    }
    private final class PendingWords {
        weak var document: BrowseModeDocument?
        let page: Int
        let mode: Bool
        let expires: Date
        var field: AXUIElement?
        var virtual = false
        var position: Int?
        var ready = false
        var queued = false
        var retryAfter = Date.distantPast
        var revision = 0

        init(_ document: BrowseModeDocument) {
            self.document = document
            page = document.pageGeneration
            mode = document.passThrough
            expires = now().addingTimeInterval(8)
            field = API.focusObject?.element
        }
    }
    private static var depth = 0
    private static var changes: [Change] = []
    private static var reported: (BrowseModeDocument, AXUIElement, Bool)?
    private static var pendingWords: PendingWords?
    /// The mode last said to the person, and the document the focus has come into and not yet been presented in.
    private static var heard = false
    private static weak var entered: BrowseModeDocument?
    // A deferred quick-navigation result holds the mode words back until it reports the actual item.
    private static var navigation: (document: BrowseModeDocument, page: Int, intent: Int, ticket: Int)?
    private static var nextNavigationTicket = 0
    package static var now: () -> Date = { Date() }
    package static var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    }

    static func begin() { depth += 1 }

    static func changed(_ document: BrowseModeDocument, from before: Bool, announce: Bool, playSound: Bool, manual: Bool) {
        if let index = changes.firstIndex(where: { $0.document === document }) {
            changes[index].announce = changes[index].announce || announce
            changes[index].playSound = playSound
            changes[index].manual = manual
        } else {
            changes.append(Change(document: document, before: before, announce: announce, playSound: playSound, manual: manual))
        }
    }

    /// The focus went to another document, or out of any (API.setFocusObject).
    static func focusDocumentChanged(to document: BrowseModeDocument?) { entered = document }

    static func end() {
        depth -= 1
        guard depth == 0 else { return }
        let completed = changes
        changes = []
        // The arrival is judged once its focus has been presented: a new page that takes focus mode for the field
        // holding the keyboard arrives in focus mode, and is not said as browse mode and then focus mode.
        let arrived = EventHandler.isPending(.gainFocus) ? nil : entered
        if arrived != nil { entered = nil }
        for change in completed {
            guard API.focusTreeInterceptor === change.document else { continue }
            // A switch the arriving page made by itself is part of the arrival, judged below against the mode last said.
            guard change.manual || change.document !== arrived else { continue }
            guard change.announce else { continue }
            guard change.before != change.document.passThrough else { continue }
            heard = change.document.passThrough
            pendingWords = nil   // words still owed for an earlier switch are not said for this one
            // By hand with navigation sounds off: the words. Otherwise the sound, unless the key played its own.
            // The owner, 14 Nov 2026: automatic changes always use the sound, independent of navigationSounds.
            if change.manual, !config.general.navigationSounds {
                pendingWords = PendingWords(change.document)
                waitForItem()
            } else if !change.manual || change.playSound {
                BrowseModeDocument.modeSound(change.document.passThrough)
            }
        }
        // Not in an app TurnOver sleeps in, nor in a direct one: its focus events run nothing (EventHandler.execute), so
        // the page was told nothing of the arrival, and nothing of that app is said. The mode last said stays as it was.
        let unsaid = arrived.map { InputManager.isAsleep($0.webArea.pid) || InputManager.directPid == $0.webArea.pid } ?? false
        if let arrived, !unsaid, API.focusTreeInterceptor === arrived, arrived.passThrough != heard {
            heard = arrived.passThrough
            Log.io("browse mode: came into a document in \(heard ? "focus" : "browse") mode, the other mode was the last said")
            BrowseModeDocument.modeSound(heard)
        }
        if let (document, field, virtual) = reported {
            reported = nil
            attach(document, field: field, virtual: virtual)
        }
    }

    /// Called after the real focus chain has enqueued the item's words, including unchanged focus mode.
    static func focusReported(_ document: BrowseModeDocument, field: AXUIElement) {
        reported = (document, field, false)
        if depth == 0 {
            reported = nil
            attach(document, field: field, virtual: false)
        }
    }

    @discardableResult
    static func navigationStarted(_ document: BrowseModeDocument) -> Int {
        nextNavigationTicket += 1
        navigation = (document, document.pageGeneration, document.bufferIntent, nextNavigationTicket)
        return nextNavigationTicket
    }

    static func navigationFinished(_ document: BrowseModeDocument, ticket: Int) {
        guard navigation?.document === document else { return }
        guard navigation?.ticket == ticket else { return }
        navigation = nil
        waitForItem()
    }

    /// Arrows apply caret mode policy after reading their line, then carry the mode obligation with it.
    static func readingReported(_ document: BrowseModeDocument, caretMoved: Bool = false) {
        guard !document.passThrough || config.virtualBuffers.autoPassThroughOnCaretMove else { return }
        guard API.focusTreeInterceptor === document else { return }
        guard let field = document.elementAtPosition() else { return }
        if caretMoved, config.virtualBuffers.autoPassThroughOnCaretMove {
            begin()
            document.caretArrived(ObjectFactory.make(field))
            end()
        }
        if navigation?.document === document { navigation = nil }
        reported = (document, field, true)
        if depth == 0 {
            reported = nil
            attach(document, field: field, virtual: true)
        }
    }

    /// The quick-navigation path uses this same owner, never an independent suffix.
    static func navigationReported(_ document: BrowseModeDocument, object: TurnOverObject) {
        guard !document.passThrough || config.virtualBuffers.autoPassThroughOnCaretMove else { return }
        if config.virtualBuffers.autoPassThroughOnCaretMove {
            begin()
            document.caretArrived(object)
            end()
        }
        document.lastQuickNavTarget = object.element
        reported = (document, object.element, true)
        if depth == 0 {
            reported = nil
            attach(document, field: object.element, virtual: true)
        }
        navigation = nil
    }

    private static func attach(_ document: BrowseModeDocument, field: AXUIElement, virtual: Bool) {
        guard let item = pendingWords else { return }
        guard item.document === document else { return }
        guard valid(item) else { retire(item); return }
        // A heading/link can own the quick-navigation result while its text child owns the
        // buffer offset. Bind the retry to what actually occupies that reading position.
        item.field = virtual ? document.elementAtPosition() : field
        item.virtual = virtual
        item.position = virtual ? document.position : nil
        item.ready = true
        deliver(item)
    }

    /// A cancellation callback can arrive after a newer focus. Retire its revision immediately, before
    /// that focus is reported, so it cannot requeue the old field's words over the new one.
    static func cancelled(explicit: Bool) {
        // Each ordinary key supersedes any deferred navigation, even when its discarded
        // callback never runs. A newer deferred command acquires its own ticket.
        navigation = nil
        if explicit {
            pendingWords = nil
            changes = []
            reported = nil
            return
        }
        guard let item = pendingWords else { return }
        item.revision += 1
        item.queued = false
        item.ready = false
        waitForItem()
    }

    private static func waitForItem() {
        guard let item = pendingWords else { return }
        let revision = item.revision
        schedule(0.35) { [weak item] in
            guard let item else { return }
            guard pendingWords === item else { return }
            guard item.revision == revision else { return }
            if let navigation,
               navigation.document === item.document,
               navigation.page == item.page,
               navigation.intent == item.document?.bufferIntent { return }
            item.ready = true
            deliver(item)
        }
        schedule(8) { [weak item] in
            guard let item else { return }
            if pendingWords === item, now() >= item.expires {
                retire(item)
            }
        }
    }

    private static func retire(_ item: PendingWords) {
        guard pendingWords === item else { return }
        pendingWords = nil
        if navigation?.document === item.document { navigation = nil }
    }

    private static func valid(_ item: PendingWords) -> Bool {
        guard let document = item.document else { return false }
        guard API.focusTreeInterceptor === document else { return false }
        guard document.pageGeneration == item.page else { return false }
        guard document.passThrough == item.mode else { return false }
        guard now() < item.expires else { return false }
        return true
    }

    static func outputFinished() {
        if let item = pendingWords { deliver(item) }
    }

    private static func deliver(_ item: PendingWords) {
        guard pendingWords === item else { return }
        guard valid(item) else { retire(item); return }
        guard item.ready else { return }
        guard !item.queued else { return }
        guard now() >= item.retryAfter else { return }
        // Keep the mode words on main until preceding item speech finishes. They cannot sit in the player's
        // audio queue behind a long field and begin on a later page (14 Nov 2026).
        guard !Speech.hasPendingOutput else { return }
        guard let field = item.field else { return }
        if item.virtual, item.document?.position != item.position { return }
        let current = item.virtual ? item.document?.elementAtPosition() : API.focusObject?.element
        guard current?.isSame(field) == true else { return }
        item.queued = true
        item.revision += 1
        let revision = item.revision
        let words = item.mode ? String(localized: "focus mode", comment: "Spoken message") : String(localized: "browse mode", comment: "Spoken message")
        Speech.speakMessage(words, completion: { [weak item] completed in
            onMain {
                guard let item else { return }
                guard pendingWords === item else { return }
                guard item.revision == revision else { return }
                guard valid(item) else { retire(item); return }
                if completed {
                    pendingWords = nil
                } else {
                    item.queued = false
                    item.retryAfter = now().addingTimeInterval(0.05)
                    // Output can be temporarily gated. Retry only this field and page, within the original expiry.
                    schedule(0.05) { [weak item] in
                        if let item { deliver(item) }
                    }
                }
            }
        })
    }

    package static func reset() {
        pendingWords = nil
        navigation = nil
        changes = []
        reported = nil
        depth = 0
        heard = false
        entered = nil
    }
}
