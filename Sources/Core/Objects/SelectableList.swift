// SPDX-License-Identifier: GPL-3.0-or-later
// Lists, tables and outlines: the arrows, Home and End, the selection events, and the lists that will not move their own selection.
// Behaviours (NVDA: NVDAObjects.behaviors): the object classes every application shares; app modules subclass them.
import Foundation
import ApplicationServices
import AppKit
import TurnOverAX

/// A list, table or outline that takes focus and moves its own selection (NVDA: list items gain focus;
/// here the arrows go to the control, and a move that changes nothing is an edge — with a bump).
open class SelectableList: TurnOverObject {
    open override func initOverlay() {
        super.initOverlay()
        let cat = "Lists"
        for key in ["upArrow", "downArrow", "home", "end", "pageUp", "pageDown", "option+upArrow", "option+downArrow"] {
            script("list_\(key.replacingOccurrences(of: "+", with: "_"))", "Moves the selection and reads it", gestures: ["kb:\(key)"], category: cat) { [weak self] g in self?.moveSelection(g) }
        }
        script("list_activate", String(localized: "Opens the selected item: the application's own Return, or a press when Return does nothing", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:enter"], category: cat) { [weak self] g in self?.activate(g) }
        script("list_toggleCheckBox", String(localized: "Ticks or unticks the check box in the selected row", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:space"], category: cat) { [weak self] g in self?.toggleRowCheckBox(g) }
        // Only when the row has a check box to tick. Otherwise Space is the application's: play and pause in
        // Podcasts and Music, Quick Look in Finder (10 Oct 2026: Space did nothing in Podcasts).
        script(named: "list_toggleCheckBox")?.isAvailable = { [weak self] in self?.selectedRowCheckBox() != nil }
        if axRole == "AXOutline" {
            script("tree_expandCollapse", String(localized: "Expands or collapses the item, and says which", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:rightArrow", "kb:leftArrow"], category: cat) { [weak self] g in self?.expandOrCollapse(g) }
        }
    }

    /// Return in a list (Windows: Enter opens the item). Mac lists often ignore it (Safari's Reading List opens an
    /// item only by a click), so when nothing answers the key, the selected item is pressed.
    private func activate(_ g: KeyboardGesture) {
        g.send()
        if Poll.pumping(every: 0.01, limit: 0.5, { EventHandler.isPending(.gainFocus) || EventHandler.isPending(.selection) || EventHandler.isPending(.foreground) || EventHandler.isPending(.valueChange) }) { return }
        // The row TurnOver walked to, when the list won't select (Freeform's boards).
        let walked = virtualRow.flatMap { i -> AXUIElement? in let rows = rowsAndKey.0; return rows.indices.contains(i) ? rows[i] : nil }
        guard let row = element.elements(rowsAndKey.1).first ?? walked else { return }
        func pressable(_ e: AXUIElement) -> Bool {
            var names: CFArray?
            return AXUIElementCopyActionNames(e, &names) == .success && ((names as? [String]) ?? []).contains(kAXPressAction as String)
        }
        guard let target = pressable(row) ? row : row.elements(kAXChildrenAttribute).first(where: pressable) else { return }
        Log.io("list: Return did nothing; pressing the selected item")
        if AXUIElementPerformAction(target, kAXPressAction as CFString) == .success { Tones.press() }
    }

    /// Right and Left in an outline (Safari's bookmarks, Finder's sidebar): NVDA says "expanded" / "collapsed".
    /// A move instead (Left on a child goes to its parent) is read by the selection event.
    private func expandOrCollapse(_ g: KeyboardGesture) {
        guard let row = element.elements(kAXSelectedRowsAttribute).first else { g.send(); return }
        let before = row.attr("AXDisclosing") as? Bool
        g.send()
        // Answered as soon as the row opens or closes, or the selection moves; it used to wait the whole 0.3 s each
        // time and then, on a row with nothing to open, say nothing (Reminders' sidebar, 10 Oct 2026).
        var after = before
        let moved = Poll.pumping(every: 0.03, limit: 0.3) {
            after = row.attr("AXDisclosing") as? Bool
            return after != before || EventHandler.isPending(.selection) || EventHandler.isPending(.gainFocus)
        }
        if let after, after != before { Speech.speakMessage(after ? String(localized: "expanded", comment: "Spoken message") : String(localized: "collapsed", comment: "Spoken message")); return }
        if !moved { Tones.edge(keySent: true) }   // nothing to open or close here
    }

    /// The rows, and whatever holds the selection: a table's rows, or a plain list's children.
    private var rowsAndKey: ([AXUIElement], String) {
        let rows = element.elements(kAXRowsAttribute)
        if !rows.isEmpty { return (rows, kAXSelectedRowsAttribute) }
        // A table or outline with no rows is empty: its children are its columns and header, not rows. Finder's list
        // view of an empty folder was "5 items", and Down arrow walked "column, 1 of 5" (21 Oct 2026).
        if ["AXOutline", "AXTable"].contains(element.role) {
            return (element.elements(kAXChildrenAttribute).filter { $0.role == "AXRow" }, kAXSelectedRowsAttribute)
        }
        let children = element.elements(kAXChildrenAttribute)
        // A collection (AppKit's NSCollectionView) holds its items in section lists: the items are the rows, not the
        // sections. Freeform's boards were "list, 1 of 1", the section, and the arrows went no further (parts sweep,
        // 14 Oct 2026). A section's header is an empty group; a header with text stays, read as it's passed.
        if axSubrole == "AXCollectionList", children.contains(where: { $0.string(kAXSubroleAttribute) == "AXSectionList" }) {
            var items: [AXUIElement] = []
            for c in children {
                guard c.string(kAXSubroleAttribute) == "AXSectionList" else { items.append(c); continue }
                for i in c.elements(kAXChildrenAttribute) where items.count < 3000 {
                    if i.role == "AXGroup", i.elements(kAXChildrenAttribute).isEmpty, (i.string(kAXDescriptionAttribute) ?? "").isEmpty { continue }
                    items.append(i)
                }
            }
            return (items, kAXSelectedChildrenAttribute)
        }
        return (children, kAXSelectedChildrenAttribute)
    }

    /// Select the first or last row through accessibility (NVDA: Home and End in a list). Mac lists only scroll on
    /// Home and End, and Up with nothing selected jumps to the last row, so TurnOver moves the selection itself.
    private func selectEnd(first: Bool) -> Bool {
        let (rows, key) = rowsAndKey
        guard !rows.isEmpty else { return false }
        let selected = element.elements(key)
        // The first row may refuse the selection (Safari's Reading List starts with an empty spacer row): try the next.
        let candidates = first ? Array(rows.prefix(3)) : Array(rows.suffix(3).reversed())
        for target in candidates {
            if selected.count == 1, selected[0].isSame(target) { return false }   // already there: the edge
            guard element.set(key, [target] as CFArray) == .success else { continue }
            guard element.elements(key).contains(where: { $0.isSame(target) }) else {
                if !selected.isEmpty { _ = element.set(key, selected as CFArray) }   // the refusal cleared the selection
                continue
            }
            _ = AXUIElementPerformAction(target, "AXScrollToVisible" as CFString)
            Log.io("list: selected the \(first ? "first" : "last") of \(rows.count) rows")
            return true
        }
        return false
    }

    public enum ReloadOutcome: Equatable { case event, rows, empty, superseded }
    /// After a key was sent to a list with no rows: waits up to `limit` for the application's own news or for rows to
    /// come back; nothing means the list is empty.
    public static func settleReload(limit: TimeInterval, superseded: () -> Bool = { false },
                                    eventPending: () -> Bool, rowsBack: () -> Bool) -> ReloadOutcome {
        var outcome = ReloadOutcome.empty
        Poll.pumping(every: 0.01, limit: limit) {
            if superseded() { outcome = .superseded; return true }
            if eventPending() { outcome = .event; return true }
            if rowsBack() { outcome = .rows; return true }
            return false
        }
        return outcome
    }

    private func moveSelection(_ g: KeyboardGesture) {
        let keys = ScriptHandler.keysArrivedCount
        func superseded() -> Bool {
            ScriptHandler.isScriptWaiting || ScriptHandler.keysArrivedCount != keys
        }
        // Native selection and focus events still read the row. Give the next key its turn before trying a fallback.
        func waitForSelectionOrNewKey(limit: TimeInterval = 0.3) -> Bool {
            Poll.pumping(limit: limit) {
                superseded() || EventHandler.isPending(.selection) || EventHandler.isPending(.gainFocus)
            } || superseded()
        }

        let key = g.keyName
        let toTop = key == "home" || (key == "upArrow" && g.modifiers.contains(.option))
        let toBottom = key == "end" || (key == "downArrow" && g.modifiers.contains(.option))
        if toTop || toBottom {
            if selectEnd(first: toTop) {
                if !waitForSelectionOrNewKey() { readSelection() }   // some lists post nothing when the selection is set for them
            } else {
                Log.io("list: already at the \(toTop ? "top" : "bottom")")
                readSelection()
            }
            return
        }
        // The rows are asked for once before the key goes, not afresh at each check below (30 Nov 2026: 139 accessibility
        // calls for one arrow in a Finder list); the checks after the key look again, as the list may have changed.
        let before = rowsAndKey
        // Nothing selected yet: either arrow starts at the top, not at the far end where Mail puts Up.
        if (key == "upArrow" || key == "downArrow"), g.modifiers.isEmpty, element.elements(before.1).isEmpty, selectEnd(first: true) {
            if !waitForSelectionOrNewKey() { readSelection() }
            return
        }
        // An empty list: nothing to move to, so nothing to wait for, and said at once. In Mail's empty Junk list each Up
        // and Down waited 300 ms for a selection that could not come, and "empty" was said after the next key
        // (13 Nov 2026).
        let plainUpOrDown = g.modifiers.isEmpty && (key == "upArrow" || key == "downArrow")
        if plainUpOrDown, before.0.isEmpty {
            g.send()
            // Finder only (17 Nov 2026): a list that is reloading has no rows for a moment, and "empty" was said just
            // before the row it came to (175 ms key, rows back about 90 ms later). Its own selection or focus event, or
            // its rows coming back, within 150 ms means it was not empty; Mail's empty Junk list keeps its quick answer.
            if appModule.bundleIdentifier == "com.apple.finder" {
                switch Self.settleReload(limit: 0.15, superseded: superseded,
                                         eventPending: { EventHandler.isPending(.selection) || EventHandler.isPending(.gainFocus) },
                                         rowsBack: { !self.rowsAndKey.0.isEmpty }) {
                case .superseded: return
                case .event: Log.io("list: Finder's list was reloading, not empty (an event came)"); return
                case .rows: Log.io("list: Finder's list was reloading, not empty (rows came back)"); readSelection(); return
                case .empty: break
                }
            }
            Log.io("list: empty (\(emptyListDetail))")
            Speech.speakMessage(String(localized: "empty", comment: "Spoken message"))
            return
        }
        // Already on the first or last row: the key goes on to the application (the system plays its own bump) without
        // waiting for a change that will not come; each wait held up the keys behind it (up to the top fast, then down
        // fast, was silent, 3 Oct 2026).
        if g.modifiers.isEmpty, key == "upArrow" || key == "downArrow", atEnd(top: key == "upArrow", rows: before.0, key: before.1) {
            g.send()
            Log.io("list: at the \(key == "upArrow" ? "top" : "bottom")")
            // Mail only (18 Nov 2026): its message list gave the bump and no word, 14 times in one log (17 Nov 2026), where
            // Finder's lists and browse mode say "top" and "bottom". Other apps' lists keep the system's bump alone.
            if let words = Self.edgeWords(bundle: appModule.bundleIdentifier, key: key) { Speech.speakMessage(words) }
            return
        }
        if virtualRow != nil, g.modifiers.isEmpty, ["upArrow", "downArrow", "home", "end"].contains(key) { moveVirtually(key); return }
        g.send()
        if waitForSelectionOrNewKey() { return }
        if plainUpOrDown {
            let after = rowsAndKey
            guard !superseded() else { return }
            // An empty list: the arrow has nothing to move to (Finder's empty folder).
            if after.0.isEmpty {
                Log.io("list: empty (\(emptyListDetail))")
                Speech.speakMessage(String(localized: "empty", comment: "Spoken message"))
                return
            }
            // A list that ignores the arrows and has nothing selected (Safari's Feature Flags): walk its rows ourselves.
            if element.elements(after.1).isEmpty, !superseded() {
                Log.io("list: the list does not move its selection; TurnOver walks the rows itself")
                virtualRow = -1
                moveVirtually(key)
                return
            }
        }
        // Not at an end, but nothing yet: the application is slow (Mail fetching a message); its event reads the row
        // when it comes. In a grid, Up and Down at the top or bottom row do nothing: the edge (Freeform's boards).
        Log.io("list: no selection change yet after \(g.keyName) (VoiceOver process \(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver").isEmpty ? "absent" : "running"), VoiceOver flag \(NSWorkspace.shared.isVoiceOverEnabled ? "on" : "off"))")
        // A selection that is merely late is not an edge (30 Nov 2026): wait once more, and the sound only after that.
        if waitForSelectionOrNewKey(limit: 0.5) { return }
        if axSubrole == "AXCollectionList" { Tones.edge(keySent: true) }
    }

    /// What a list called empty holds, for the log (17 Nov 2026): Notes' gallery list was called empty by the arrows while
    /// it held notes a few seconds later, and the log could not say why. Roles and counts only, never the text.
    private var emptyListDetail: String {
        let rows = element.elements(kAXRowsAttribute).count
        let children = element.elements(kAXChildrenAttribute)
        let firstChildRole = children.first?.role ?? "none"
        return "role \(element.role), subrole \(axSubrole ?? "none"), rows \(rows), children \(children.count), first child \(firstChildRole)"
    }

    /// The row TurnOver is on, in a list that will not move its own selection (-1: before the first).
    private var virtualRow: Int?

    private func moveVirtually(_ key: String) {
        let rows = rowsAndKey.0
        guard !rows.isEmpty, let at = virtualRow else { return }
        var i = at
        switch key {
        case "downArrow": i = at + 1
        case "upArrow": i = at < 0 ? 0 : at - 1
        case "home": i = 0
        case "end": i = rows.count - 1
        default: break
        }
        guard rows.indices.contains(i) else { Tones.edge(keySent: true); return }
        virtualRow = i
        let row = rows[i]
        _ = row.set(kAXSelectedAttribute, kCFBooleanTrue)   // the list's own selection follows, where it will
        let obj = ObjectFactory.make(row)
        var parts = Speech.objectPropertiesSpeech(obj, reason: .focus).filter { !Phrases.isPosition($0) }
        parts.append(Phrases.position(i + 1, of: rows.count))
        Speech.cancel()
        Speech.speakMessage(parts.joined(separator: ", "))
    }

    /// Whether the selection is on the first (or last) row.
    /// What is said when a plain Up or Down Arrow meets the end of a list: "top" or "bottom" in Mail's lists, nil elsewhere.
    public static func edgeWords(bundle: String?, key: String) -> String? {
        guard bundle == "com.apple.mail", key == "upArrow" || key == "downArrow" else { return nil }
        return key == "upArrow" ? String(localized: "top", comment: "Spoken message") : String(localized: "bottom", comment: "Spoken message")
    }

    private func atEnd(top: Bool, rows: [AXUIElement], key: String) -> Bool {
        guard let end = top ? rows.first : rows.last, let selected = element.elements(key).first else { return false }
        return selected.isSame(end)
    }

    /// Space on a row that holds a check box (Safari's Feature Flags): press the check box and say how it is now.
    /// A row without one keeps Space for the application.
    /// The check box in the selected row, if it has one (a bounded walk: twenty elements at most).
    private func selectedRowCheckBox() -> AXUIElement? {
        let rows = rowsAndKey.0
        guard let row = virtualRow.flatMap({ rows.indices.contains($0) ? rows[$0] : nil }) ?? element.elements(rowsAndKey.1).first else { return nil }
        var queue = row.elements(kAXChildrenAttribute); var n = 0
        while !queue.isEmpty, n < 20 { let e = queue.removeFirst(); n += 1; if e.role == "AXCheckBox" { return e }; queue.append(contentsOf: e.elements(kAXChildrenAttribute)) }
        return nil
    }

    private func toggleRowCheckBox(_ g: KeyboardGesture) {
        guard let box = selectedRowCheckBox() else { g.send(); return }
        AXUIElementPerformAction(box, kAXPressAction as CFString)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { Speech.speakCheckState(of: box) }
    }

    /// Speak the selected row, as a selection event would.
    private func readSelection() {
        guard let row = element.elements(rowsAndKey.1).first else { Speech.speakMessage(String(localized: "nothing selected", comment: "Spoken message")); return }
        EventHandler.queue(Event(.selection, ObjectFactory.make(row)))
    }
}
