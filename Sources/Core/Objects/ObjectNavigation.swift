// SPDX-License-Identifier: GPL-3.0-or-later
// Object navigation (NVDA: the navigator object and simple review mode; VoiceOver: the VoiceOver
// cursor). Moves through everything in the window whether or not the keyboard can reach it:
// Bambu Studio keeps its keyboard focus in a 3D view no reader can see, so Tab never reaches its
// settings; this does.
//
// The navigator follows the focus (NVDA's default). Next and previous walk the window in reading
// order and skip layout (unnamed groups, scroll areas, splitters, scroll bars, decorative images),
// as NVDA's simple review mode does. Parent and first child move through the structure itself.
import Foundation
import ApplicationServices
import AppKit

public final class ObjectNavigator {
    public static let shared = ObjectNavigator()
    package init() {}
    /// The navigator object's element; nil means "the focus".
    private var current: AXUIElement? { didSet { cancelWindowSearch(); movedAt = Date() } }
    /// When the review cursor last moved: VO-J starts from an app's own reader only when that reader moved since.
    private var movedAt = Date.distantPast
    private let windowSearch = AXWalkRunner<WindowSearchOutcome>()
    /// A window search's answer, or word that its start was the cursor's item and that item has gone (cut loose from its
    /// window, which the preflight's invalidUIElement check does not see): the search starts again from the recovered place.
    nonisolated private enum WindowSearchOutcome: Sendable { case search(WindowKindSearchResult<AXUIElement>), cursorLost }
    /// Where the review cursor is (for the plugin maker: the item it changes).
    public var reviewElement: AXUIElement? { current }
    private var currentPid: pid_t = 0

    /// The focus moved: the navigator goes with it (NVDA: follow focus).
    /// Whether the navigator is on this element or inside it (VO-Right follows the page only while it is in the page).
    public func isWithin(_ root: AXUIElement) -> Bool {
        guard let c = current else { return true }
        if Self.leadsTo(root, from: c) { return true }
        // A cursor whose item went away stands where the focus is, as `element` has it (review of #392, 27 Nov 2026):
        // a dead cursor in a web page was never "in the page", so browse mode was skipped and VO-Right went to object
        // review there. Asked only when the walk did not reach the page; a hung app's cursor is not taken for gone.
        guard Self.isCutLoose(c) else { return false }
        guard let f = API.focusObject?.element else { return true }
        return Self.leadsTo(root, from: f)
    }

    private static func leadsTo(_ root: AXUIElement, from e: AXUIElement) -> Bool {
        var p: AXUIElement? = e; var hops = 0
        while let x = p, hops < 60 { if x.isSame(root) { return true }; p = x.element(kAXParentAttribute); hops += 1 }
        return false
    }

    /// VoiceOver's cursor tracking, off for now (VO-Shift-F3): the review cursor stays where it is as the focus moves.
    public var tracksFocus = true

    public func focusMoved(to e: AXUIElement, pid: pid_t) {
        cancelWindowSearch()
        guard tracksFocus else { return }
        // Choosing in a held list moves the app's focus (Finder shows the folder): the cursor stays in the list.
        if heldList != nil, Date() < keepHoldUntil { return }
        if !Self.keepsCursorAfterFollowing(cursorPid: current == nil ? nil : currentPid, focusPid: pid) {
            // Forget the old app's focus request before the new app reports its first window and then a control.
            followed = nil
        }
        // The focus TurnOver just put on the item the cursor landed on, and the app sent it on somewhere else (Safari's
        // toolbar buttons hand it back to the page): the cursor stays on the item. Following the bounce put the
        // cursor on the page, so VO-Right from the toolbar's first button bumped at an edge, or landed on the window's
        // close button (issue 106, 26 Oct 2026).
        // Only a bounce inside the same app: a focus in another app is the user having switched, and the cursor goes
        // with it (22 Nov 2026, issue 351: PS Remote Play's window came forward and TurnOver Right still read the app
        // left behind, and even moved its keyboard focus). `currentPid` is set wherever `current` is, bar the two places
        // that clear `current` to nil; with no cursor there is nothing to keep, so it is not asked then.
        if let f = followed, Date().timeIntervalSince(f.at) < 1.5, !Self.sameControl(f.element, e) {
            var p: AXUIElement? = e; var hops = 0; var inside = false
            while let x = p, hops < 10 { if x.isSame(f.element) { inside = true; break }; p = x.element(kAXParentAttribute); hops += 1 }
            if !inside { Log.io("review: the focus moved on to \(e.role) after following the cursor; the cursor stays"); return }
        }
        current = e; currentPid = pid; labelSource = nil; heldList = nil
        remember(e)
    }
    private var keepHoldUntil = Date.distantPast

    /// Whether the "focus moved on after following the cursor" rule may keep the cursor: only when the new focus is in
    /// the app the cursor is in (22 Nov 2026, issue 351). No cursor, or a focus in another app, always moves it.
    nonisolated package static func keepsCursorAfterFollowing(cursorPid: pid_t?, focusPid: pid_t) -> Bool {
        guard let cursorPid else { return false }
        return cursorPid == focusPid
    }

    /// The focus TurnOver gave to what its cursor landed on, and when.
    package var followed: (element: AXUIElement, at: Date)?   // package, not private: the tests set it (22 Nov 2026)
    public func isFollowedFocus(_ e: AXUIElement) -> Bool {
        guard let f = followed, Date().timeIntervalSince(f.at) < 1.5 else { return false }
        return Self.sameControl(f.element, e)
    }

    /// Whether the focus an app reports is the control TurnOver put the focus on. Some apps answer with another
    /// reference to the same control, which is not equal to the one asked: a switch reached with the cursor was said,
    /// then said again as a new focus (System Settings' Background App Activity and NS Port Builder, 30 Nov 2026).
    /// The same kind of control in the same place is the same control.
    static func sameControl(_ asked: AXUIElement, _ reported: AXUIElement) -> Bool {
        if CFEqual(asked, reported) { return true }
        guard asked.role == reported.role, let a = TurnOverObject.frame(asked), let b = TurnOverObject.frame(reported),
              a.width > 0, a.height > 0, a == b else { return false }
        Log.io("review: the focus reported is another reference to the \(reported.role) the cursor is on (same place); the same control")
        return true
    }

    /// The keyboard focus follows the cursor, as VoiceOver's and Narrator's do by default: landing on the sidebar (or
    /// a row in it), the arrows then move in the sidebar (7 Oct 2026: Finder's sidebar and toolbar could be
    /// reached by the cursor, but the arrows still went to the file list). Only onto what can take the focus; never
    /// inside a page read in browse mode, where the reading position is the cursor.
    private func follow(_ e: AXUIElement) {
        guard config.general.cursorMovesFocus else { return }   // NVDA's review cursor leaves the keyboard where it is
        let controls: Set<String> = ["AXOutline", "AXTable", "AXList", "AXBrowser", "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
                                     "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXSlider", "AXLink", "AXTabGroup"]
        var target: AXUIElement?
        let role = e.role
        if controls.contains(role) { target = e }
        else if role == "AXRow" || role == "AXCell" {
            var p = e.element(kAXParentAttribute); var hops = 0
            while let x = p, hops < 4 { if ["AXOutline", "AXTable", "AXList", "AXBrowser"].contains(x.role) { target = x; break }; p = x.element(kAXParentAttribute); hops += 1 }
        }
        guard let t = target else { return }
        if let d = API.focusTreeInterceptor, !d.passThrough, isWithin(d.webArea) { return }
        if (t.attr(kAXFocusedAttribute) as? Bool) == true { return }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(t, kAXFocusedAttribute as CFString, &settable) == .success, settable.boolValue else {
            if ["AXOutline", "AXTable", "AXList"].contains(t.role) { hold(t) }
            return
        }
        followed = (t, Date())
        let r = t.set(kAXFocusedAttribute, kCFBooleanTrue)
        Log.io("review: the focus follows the cursor to \(t.role) → \(r.rawValue)")
    }

    var element: AXUIElement? {
        if let c = current, c.role != "?" { return c }
        return API.focusObject?.element
    }

    /// A list that will not take the keyboard (Finder's sidebar: AXFocused cannot be set, and a click on it leaves
    /// the keyboard in the file list; 7 Oct 2026). TurnOver holds it: while the cursor is in it, Up and Down move
    /// through its rows, Return and Space choose one (as selecting it with the mouse), Left and Right close and open.
    public private(set) var heldList: AXUIElement? {
        didSet { announceHeldChoice = false; heldPartTab = nil }
    }
    private var announceHeldChoice = false
    private var heldPartTab: ((Bool) -> Void)?
    private func hold(_ list: AXUIElement) {
        if let h = heldList, CFEqual(h, list) { return }
        heldList = list
        Log.io("review: holding \(list.role) \"\(Log.words(list.string(kAXDescriptionAttribute) ?? ""))\": it will not take the keyboard")
        Hints.schedule(String(localized: "Up and Down move through it; Return chooses.", comment: "Spoken message"))
    }

    /// Whether the arrows are the held list's: the cursor is still in it, and the keyboard has not moved since.
    public var isHolding: Bool {
        guard let h = heldList, let cur = current else { return false }
        if cur.role == "?" || h.role == "?" { heldList = nil; return false }
        return isWithin(h)
    }

    /// The rows: the list's own, or, for a list a plugin has TurnOver hold (Avalonia's grid has no rows attribute),
    /// its children.
    private var heldRows: [AXUIElement] {
        guard let h = heldList else { return [] }
        let rows = h.elements(kAXRowsAttribute)
        return rows.isEmpty ? h.elements(kAXChildrenAttribute) : rows
    }

    /// A plugin's hold rule: TurnOver holds this list and lands on its first row (parts request #4).
    public func holdForPlugin(_ list: AXUIElement) {
        heldList = list
        let rows = heldRows
        Log.io("review: holding \(list.role) for a plugin: \(rows.count) rows")
        guard let first = rows.first else { Speech.speakMessage(String(localized: "empty", comment: "Spoken message")); return }
        Speech.speakMessage(Phrases.items(rows.count))
        landRow(first, index: 0, count: rows.count)
        Hints.schedule(String(localized: "Up and Down move through it; Return chooses.", comment: "Spoken message"))
    }
    private var heldRowIndex: Int? {
        guard let cur = current else { return nil }
        var x: AXUIElement? = cur; var hops = 0
        while let y = x, hops < 4 { if let i = heldRows.firstIndex(where: { CFEqual($0, y) }) { return i }; x = y.element(kAXParentAttribute); hops += 1 }
        return nil
    }

    public func heldMove(_ delta: Int) {
        let rows = heldRows
        guard !rows.isEmpty else { return }
        let i = heldRowIndex.map { $0 + delta } ?? (delta > 0 ? 0 : rows.count - 1)
        guard rows.indices.contains(i) else { Tones.edge(); return }
        landRow(rows[i], index: i, count: rows.count)
    }

    public func heldEdge(last: Bool) {
        let rows = heldRows
        guard let r = last ? rows.last : rows.first else { return }
        landRow(r, index: last ? rows.count - 1 : 0, count: rows.count)
    }

    private func landRow(_ row: AXUIElement, index: Int, count: Int) {
        current = row; currentPid = row.pid; labelSource = nil
        remember(row)
        var parts = Speech.objectPropertiesSpeech(ObjectFactory.make(row), reason: .query)
        // A row with no name of its own (a grid's cell holding a book's whole line): its texts, each its own phrase.
        if ObjectFactory.make(row).name.isEmpty { let t = ElementMatcher.text(of: row); if !t.isEmpty { parts.insert(t, at: 0) } }
        // Not when a position is said already: TurnOver's own ("3 of 9", in any language) or the app's own in its words.
        if !parts.contains(where: { Phrases.isPosition($0) || $0.contains(" of ") }) { parts.append(Phrases.position(index + 1, of: count)) }
        Speech.speakItem(parts.joined(separator: ", "))
    }

    /// Return or Space: choose the row, as clicking it would (Finder goes to that place).
    public func heldChoose() {
        guard let list = heldList, let i = heldRowIndex else {
            if announceHeldChoice { Speech.speakMessage(String(localized: "cannot choose the folder: it is no longer available", comment: "Spoken message")) }
            return
        }
        let rows = heldRows
        guard rows.indices.contains(i) else {
            if announceHeldChoice { Speech.speakMessage(String(localized: "cannot choose the folder: it is no longer available", comment: "Spoken message")) }
            else { Tones.edge() }
            return
        }
        let row = rows[i]
        func chosen() {
            Tones.press()
            keepHoldUntil = Date().addingTimeInterval(2)
            guard announceHeldChoice else { return }
            // Notes accepted AXSelectedRows without speaking in the 14 Nov 2026 trial. Read the selection
            // back before claiming success; a successful write alone does not establish the selected folder.
            if list.elements(kAXSelectedRowsAttribute).contains(where: { CFEqual($0, row) }) {
                let object = ObjectFactory.make(row)
                let name = object.name.isEmpty ? ElementMatcher.text(of: row) : object.name
                Speech.speakOnly(name.isEmpty ? String(localized: "selected", comment: "Spoken state") : String(localized: "\(name), selected", comment: "The folder just selected in Notes"))
            } else {
                Speech.speakMessage(String(localized: "cannot confirm the folder selection", comment: "Spoken message"))
            }
        }
        let r = list.set(kAXSelectedRowsAttribute, [row] as CFArray)
        Log.io("review: held list, chose row \(i + 1) → \(r.rawValue)")
        if r == .success { chosen(); return }
        // No rows to select (a plugin's held grid): the row pressed, or else its first button.
        if AXUIElementPerformAction(row, kAXPressAction as CFString) == .success { chosen(); return }
        var queue = row.elements(kAXChildrenAttribute); var seen = 0
        while !queue.isEmpty, seen < 60 {
            let x = queue.removeFirst(); seen += 1
            var acts: CFArray?; AXUIElementCopyActionNames(x, &acts)
            if ((acts as? [String]) ?? []).contains(kAXPressAction as String), AXUIElementPerformAction(x, kAXPressAction as CFString) == .success {
                Log.io("review: held list, pressed row \(i + 1)'s \(x.role)"); chosen(); return
            }
            queue += x.elements(kAXChildrenAttribute)
        }
        Speech.speakMessage(announceHeldChoice
            ? String(localized: "cannot choose the folder: the app refused selection and activation", comment: "Spoken message")
            : String(localized: "cannot choose it", comment: "Spoken message"))
    }

    /// Left and Right: close or open the row (a sidebar section).
    public func heldDisclose(open: Bool) {
        guard let i = heldRowIndex else { return }
        let rows = heldRows
        guard rows.indices.contains(i) else { Tones.edge(); return }
        let row = rows[i]
        guard let now = row.attr("AXDisclosing") as? Bool else { Tones.edge(); return }
        if now == open { Tones.edge(); return }
        _ = row.set("AXDisclosing", open as CFBoolean)
        Speech.speakMessage(open ? String(localized: "expanded", comment: "Spoken message") : String(localized: "collapsed", comment: "Spoken message"))
    }

    public func releaseHold() { heldList = nil }

    /// Into a list TurnOver holds, on its selected row (Finder: Tab from the files to the sidebar).
    public func enterHold(_ list: AXUIElement, name: String, announceChoice: Bool = false, onTab: ((Bool) -> Void)? = nil) {
        releaseHold()
        let rows = list.elements(kAXRowsAttribute)
        guard !rows.isEmpty else { return }
        let sel = list.elements(kAXSelectedRowsAttribute).first
        let i = sel.flatMap { s in rows.firstIndex { CFEqual($0, s) } } ?? 0
        heldList = list
        announceHeldChoice = announceChoice
        heldPartTab = onTab
        Speech.speakMessage(name)
        landRow(rows[i], index: i, count: rows.count)
    }

    /// Tab and Shift Tab out of a held list: where the app module says (Finder: the files, or the search field),
    /// else back to the keyboard focus. The app's own Tab would act on the focus, not here (it chose the next file).
    public var heldTab: ((_ forward: Bool) -> Bool)?
    public func leaveHold(forward: Bool) {
        let partTab = heldPartTab
        releaseHold()
        if let partTab { partTab(forward); return }
        if let h = heldTab, h(forward) { return }
        current = nil
        if let f = API.focusObject { Speech.speakObject(f, reason: .focus) }
    }

    // MARK: What counts as an item

    nonisolated static let layoutRoles: Set<String> = ["AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXLayoutItem", "AXUnknown", "AXMatte", "AXGrowArea"]
    nonisolated static let skippedRoles: Set<String> = ["AXScrollBar", "AXSplitter", "AXValueIndicator", "AXRuler", "AXHelpTag"]

    /// An element worth stopping on in simple review: a control, text, a named container, a picture with a name.
    nonisolated static func isItem(_ e: AXUIElement) -> Bool {
        let role = e.role
        if skippedRoles.contains(role) || role == "AXWindow" || role == "AXApplication" || role == "?" { return false }
        let named = !(e.string(kAXTitleAttribute) ?? "").isEmpty || !(e.string(kAXDescriptionAttribute) ?? "").isEmpty
            || (ProfileStore.shared.label(for: e, pid: e.pid)?.0 != nil)
        // (Catalyst apps' texts have their words in the description: WhatsApp's sidebar, 7 Oct 2026.)
        if role == "AXStaticText" { return !((e.string(kAXValueAttribute) ?? "") + (e.string(kAXDescriptionAttribute) ?? "")).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // A cell or row with no words at all (a section's spacer) is not a stop: it said only "cell".
        if role == "AXCell" || role == "AXRow", !named, !hasWords(e) { return false }
        // A table's column with no title is its structure, not a stop: it said only "column" between Ulysses' panes
        // (Day 2, 10 Oct 2026). The cells are reached through the rows.
        if role == "AXColumn", !named { return false }
        // Action reads share health accounting and a worker's read scope, including nested searches (28 Oct 2026).
        if role == "AXImage" {
            return named || ((e.actionNamesResult().value as? [String]) ?? []).contains("AXPress")
        }
        if layoutRoles.contains(role) {
            // A container is an item only when it is a control in disguise (pressable) or has a name; otherwise
            // review goes straight into it.
            if ProfileStore.shared.isSilenced(e, pid: e.pid) { return false }
            let acts = (e.actionNamesResult().value as? [String]) ?? []
            return named && e.elements(kAXChildrenAttribute).isEmpty || acts.contains("AXPress") && e.elements(kAXChildrenAttribute).isEmpty
        }
        if ProfileStore.shared.isSilenced(e, pid: e.pid) { return false }
        return true
    }

    /// Whether review goes inside an element: not into skipped parts, nor into controls (a button's text is the button).
    /// The row before or after a row of a table or outline, fetched alone by its index: fetching every row to find
    /// the next took 120 ms a step in Contacts' 610 (10 Oct 2026). nil: not a row, or past the ends (then the
    /// children are walked as before).
    nonisolated static func neighbourRow(of e: AXUIElement, in parent: AXUIElement, offset: Int) -> AXUIElement? {
        // Former raw count/slice calls now share cancellation, budgets and health accounting with attribute reads.
        guard e.role == "AXRow", ["AXOutline", "AXTable"].contains(parent.role),
              let i = (e.attr("AXIndex") as? NSNumber)?.intValue else { return nil }
        guard let count = parent.attributeValueCountResult(kAXRowsAttribute).value else { return nil }
        let j = i + offset
        guard j >= 0, j < count else { return nil }
        guard let row = (parent.attributeValuesResult(kAXRowsAttribute, index: j, maxValues: 1).value as? [AXUIElement])?.first else { return nil }
        return row
    }

    /// Whether an element or anything just inside it has words (a value, title or description): a quick look,
    /// twelve elements at most, batched. (System Settings' sidebar rows hold a button, not a text.)
    nonisolated static func hasWords(_ e: AXUIElement) -> Bool {
        let names = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute]
        var queue = [e], n = 0
        while !queue.isEmpty, n < 12 {
            let x = queue.removeFirst(); n += 1
            let a = x.attrs(names)
            for k in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                if let t = a[k] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            }
            queue.append(contentsOf: (a[kAXChildrenAttribute] as? [AXUIElement]) ?? [])
        }
        return false
    }

    nonisolated static func descends(_ e: AXUIElement) -> Bool {
        let role = e.role
        if skippedRoles.contains(role) { return false }
        if ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXTextArea", "AXComboBox",
            "AXSlider", "AXIncrementor", "AXLink", "AXStaticText", "AXImage", "AXMenuItem", "AXDisclosureTriangle"].contains(role) { return false }
        // A row that says something is one stop, as in VoiceOver and NVDA: its cell and the texts inside it are what
        // it already said. Going in read each again ("Today, cell", "Today", "0"), the duplicates a tester heard in the
        // Windows style and Contacts' 609 rows each read three times (10 Oct 2026). Interact (VO Shift Down, or the
        // first-child key) still goes in, to a row's buttons.
        // (A quick look for any text in it, not its whole name: working the name out here as well as when the row is
        // read doubled the time per step on Contacts' rows.)
        if role == "AXRow", Self.hasWords(e) { return false }
        // A heading of plain text is one stop: "Fixes, heading, 2" and then "Fixes" again (Bambu Studio's release
        // notes, Day 4, 11 Oct 2026). A heading holding a link is still gone into.
        if role == "AXHeading", e.elements(kAXChildrenAttribute).allSatisfy({ $0.role == "AXStaticText" }) { return false }
        return true
    }

    // MARK: Moving

    /// The window that bounds review: the navigator's own. An item that does not name its window is in the one its
    /// parents lead to: in System Settings' panes on macOS 27, 40 of a window's 169 elements give no AXWindow, the focused
    /// button among them, and review said "nothing to review" at every step (29 Oct 2026).
    private func window(of e: AXUIElement) -> AXUIElement? {
        if e.role == "AXWindow" { return e }
        if let w = e.element(kAXWindowAttribute) { return w }
        var p = e.element(kAXParentAttribute); var hops = 0
        while let x = p, hops < 60 {
            if x.role == "AXWindow" { return x }
            p = x.element(kAXParentAttribute); hops += 1
        }
        return nil
    }

    // MARK: An item that went away under the cursor

    /// What the cursor is on, as facts that outlive the element, with the parent and window it was in: apps re-create
    /// elements as they change (see ReviewRecovery.swift), and these are where it is looked for again. Taken at every
    /// landing and focus change, so it is one question to the app (review of #392, 27 Nov 2026: it had been seven).
    /// The facts must be read while the element still answers; they cannot wait until recovery needs them.
    private var mark: (element: AXUIElement, facts: ReviewMark, parent: AXUIElement?, window: AXUIElement?, pid: pid_t)?

    private static let markAttributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute,
                                         kAXSizeAttribute, kAXParentAttribute, kAXWindowAttribute]

    private func remember(_ e: AXUIElement) {
        let batch = e.attributesResult(Self.markAttributes)
        func value(_ name: String) -> CFTypeRef? { batch.attributes[name]?.value }
        guard let role = value(kAXRoleAttribute) as? String else { mark = nil; return }
        let title = value(kAXTitleAttribute) as? String ?? ""
        let name = title.isEmpty ? (value(kAXDescriptionAttribute) as? String ?? "") : title
        mark = (e, ReviewMark(role: role, name: name, frame: Self.frame(position: value(kAXPositionAttribute), size: value(kAXSizeAttribute))),
                Self.asElement(value(kAXParentAttribute)), Self.asElement(value(kAXWindowAttribute)), e.pid)
    }

    nonisolated static func asElement(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    nonisolated static func frame(position: CFTypeRef?, size: CFTypeRef?) -> CGRect? {
        guard let p = position, let z = size, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(z) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(z as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    /// Whether an element is there, has gone, or cannot be asked.
    nonisolated package enum Liveness: Equatable, Sendable { case live, gone, noAnswer }

    /// What one answer says about an element: gone only when the app says the element is no longer valid; any answer
    /// that is not one (a timeout, an app left alone, cannot complete) is no answer. A hung app gave "?" for a role just
    /// as a gone element did, so a live item could be swapped for another (review of #392, 27 Nov 2026). Nil: it
    /// answered, and what it said decides.
    nonisolated package static func liveness(of status: AXQueryStatus) -> Liveness? {
        switch status {
        case .returned(.success), .returned(.noValue), .returned(.attributeUnsupported): return nil
        case .returned(.invalidUIElement): return .gone
        default: return .noAnswer
        }
    }

    /// Whether an element is still there: gone when the app says it is invalid, or when its parents run out before a
    /// window or the application (cut loose); no answer when its app does not answer, which is never taken for gone.
    /// An item outside any window that still leads to its application (the menu bar, the Dock) is live. One question
    /// for the usual case, role and window together; the parents are walked only for an item with no window.
    nonisolated package static func liveness(_ e: AXUIElement) -> Liveness {
        let first = e.attributesResult([kAXRoleAttribute, kAXWindowAttribute])
        guard let role = first.attributes[kAXRoleAttribute] else { return .noAnswer }
        if let said = liveness(of: role.status) { return said }
        guard let r = role.value as? String else { return .noAnswer }
        if r == "AXWindow" || r == "AXApplication" || asElement(first.attributes[kAXWindowAttribute]?.value) != nil { return .live }
        var x: AXUIElement = e; var hops = 0
        while hops < 60 {
            let up = x.attributesResult([kAXParentAttribute])
            guard let p = up.attributes[kAXParentAttribute] else { return .noAnswer }
            if let said = liveness(of: p.status) { return said }
            guard let parent = asElement(p.value) else { return .gone }   // the parents ran out: cut loose
            let pr = parent.attributesResult([kAXRoleAttribute])
            guard let prr = pr.attributes[kAXRoleAttribute] else { return .noAnswer }
            if let said = liveness(of: prr.status) { return said }
            if let s = prr.value as? String, s == "AXWindow" || s == "AXApplication" { return .live }
            x = parent; hops += 1
        }
        return .live   // a long chain that still answers: not taken for gone
    }

    nonisolated static func isCutLoose(_ e: AXUIElement) -> Bool { liveness(e) == .gone }

    /// The cursor's element and what the command needs from it (its window, its group). When that cannot be had because
    /// the element went away, the cursor is put back first (`recoverLostCursor`); `otherwise` runs when there is still
    /// nothing, as before. Nil also when recovery has already said where the cursor is now.
    private func resolve<T>(_ need: (AXUIElement) -> T?, otherwise: () -> Void) -> (AXUIElement, T)? {
        let start = element
        if let e = start, let t = need(e) { return (e, t) }
        let lost = [current, start].compactMap { $0 }.first { Self.isCutLoose($0) }
        guard let lost else { otherwise(); return nil }
        switch recoverLostCursor(lost) {
        case .same(let e):
            if let t = need(e) { return (e, t) }
            otherwise(); return nil
        case .landed: return nil
        case .nothing: otherwise(); return nil
        }
    }

    /// The cursor's element for a command that acts on the item itself (parent, interact, select, help, actions...):
    /// a gone item is recovered first, as the steps do (review of #392). Nil when there is nothing, or when recovery
    /// put the cursor somewhere new and said it.
    private func liveCursor(otherwise: () -> Void = {}) -> AXUIElement? {
        resolve({ Self.isCutLoose($0) ? nil : $0 }, otherwise: otherwise)?.0
    }

    private enum Recovered { case same(AXUIElement), landed, nothing }

    /// Where the cursor goes when its item went, in this order (review of #392, 27 Nov 2026): the same item found
    /// again; the keyboard focus, when it is in the same window (Reddit re-creates its pop-up buttons, and the window's
    /// first item, the close button, lost the place on the page); for an item that was in the page read in browse mode,
    /// the page's reading position, else its web area (Safari's focus on a busy page can be a dead element itself,
    /// so the step before it finds nothing; review of #392, 27 Nov 2026); the window's first item; the focus of the
    /// item's app elsewhere; the focus of the app in front; the system-wide focus (a status menu of an app in the
    /// background closed, and that app had no window).
    nonisolated package enum RecoveryStep: String, CaseIterable, Sendable {
        case foundAgain, focusInWindow, pageReadingPosition, windowFirstItem, appFocus, frontAppFocus, systemFocus
    }
    package static let recoveryOrder: [RecoveryStep] = RecoveryStep.allCases

    /// The focus of the app in front and the system-wide focus, the last places to go. Tests replace it: those are
    /// the real Mac's, not a fixture's.
    package static var outsideFocus: () -> (front: AXUIElement?, system: AXUIElement?) = {
        let front = NSWorkspace.shared.frontmostApplication.flatMap { app -> AXUIElement? in
            let a = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(a, 0.25)
            return a.element(kAXFocusedUIElementAttribute)
        }
        return (front, AXUIElementCreateSystemWide().element(kAXFocusedUIElementAttribute))
    }

    /// The page read in browse mode, for a cursor lost inside it: the element at its reading position, and its web
    /// area. Tests replace it: a browse mode document needs a real page.
    package static var browsePage: () -> (position: AXUIElement?, webArea: AXUIElement)? = {
        guard let d = API.focusTreeInterceptor else { return nil }
        return (d.elementAtPosition(), d.webArea)
    }

    /// Whether the lost item was in `area`: its parent, when that still answers, leads there; else the middle of its
    /// last frame is inside the area's frame. Without either, it is not taken to have been in the page.
    private static func wasIn(_ area: AXUIElement, parent: AXUIElement?, frame: CGRect?) -> Bool {
        if let p = parent, leadsTo(area, from: p) { return true }
        guard let f = frame else { return false }
        let a = area.attributesResult([kAXPositionAttribute, kAXSizeAttribute])
        guard let box = Self.frame(position: a.attributes[kAXPositionAttribute]?.value, size: a.attributes[kAXSizeAttribute]?.value) else { return false }
        return box.contains(CGPoint(x: f.midX, y: f.midY))
    }

    /// The whole recovery is kept short on the main thread, where it runs because the key's command carries on from
    /// what it finds (review of #392): the walks share one deadline, and every question in them may wait 0.1 s at most.
    nonisolated static let recoveryWalkBudget: TimeInterval = 0.15

    /// The cursor's item went away (25 Nov 2026, the App Store's download button, re-created as its progress moved: every
    /// VO-Left and VO-Right after it said "nothing to review"). Found again with the same name, the command carries on
    /// from it. Found again with another name (a row deleted and the next sliding into its place), or anywhere else in
    /// `recoveryOrder`, the cursor lands there and it is said, and the command stops, so the person hears where they
    /// are before moving on. With `announce` false (a window search starting from the cursor), nothing is said and
    /// the place is only handed back.
    private func recoverLostCursor(_ lost: AXUIElement, announce: Bool = true) -> Recovered {
        Self.forgetGroupItems()
        let started = Date()
        let m = mark.flatMap { CFEqual($0.element, lost) ? $0 : nil }
        let was = m?.facts.role ?? lost.role
        func alive(_ x: AXUIElement?) -> AXUIElement? {
            guard let x, !x.isSame(lost), Self.liveness(x) == .live else { return nil }
            return x
        }
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        func go(_ e: AXUIElement, _ how: String) -> Recovered {
            Log.io("review: the cursor's \(was) went; \(how), \(e.role) (\(ms()) ms)")
            if announce { land(on: e, followFocus: false); return .landed }
            place(e); return .same(e)
        }
        if let w = m?.window { AXUIElementSetMessagingTimeout(w, 0.25) }
        let markWindow = alive(m?.window)
        // The app is asked through the window when it still answers (a recorded window answers for its app in tests).
        let app = AXUIElementCreateApplication(markWindow?.pid ?? m?.pid ?? lost.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let window = markWindow ?? alive(app.element(kAXFocusedWindowAttribute) ?? app.element(kAXMainWindowAttribute))
        // The keyboard focus, asked only once a step needs it: the app's own, else TurnOver's.
        var asked: AXUIElement??
        func focus() -> AXUIElement? {
            if let asked { return asked }
            let f = alive(app.element(kAXFocusedUIElementAttribute)) ?? alive(API.focusObject?.element)
            asked = .some(f); return f
        }
        let deadline = started.addingTimeInterval(Self.recoveryWalkBudget)
        for step in Self.recoveryOrder {
            switch step {
            case .foundAgain:
                guard let m else { continue }
                var places: [AXUIElement] = []
                if let p = alive(m.parent) { places.append(p) }
                if let w = window, !(places.first.map { $0.isSame(w) } ?? false) { places.append(w) }
                for place in places {
                    guard let found = Self.find(m.facts, under: place, until: deadline) else { continue }
                    if !m.facts.name.isEmpty, found.facts.name != m.facts.name {
                        return go(found.element, "found again in \(place.role) with another name")
                    }
                    Log.io("review: the cursor's \(was) went; found again in \(place.role) (\(ms()) ms)")
                    current = found.element; currentPid = found.element.pid; remember(found.element)
                    return .same(found.element)
                }
            case .focusInWindow:
                if let w = window, let f = focus(), Self.isIn(f, window: w) { return go(f, "to the focus in its window") }
            case .pageReadingPosition:
                guard let m, let w = window, let page = Self.browsePage(), let area = alive(page.webArea), Self.isIn(area, window: w),
                      Self.wasIn(area, parent: alive(m.parent), frame: m.facts.frame) else { continue }
                if let p = alive(page.position), !p.isSame(area), Self.leadsTo(area, from: p) { return go(p, "to the page's reading position") }
                return go(area, "to the page")
            case .windowFirstItem:
                if let w = window, let first = Self.groupItems(w).first {
                    // Why the app's focus could not take it, for the log only (27 Nov 2026: the log did not say).
                    return go(first, "to the window's first item (the app's focus: \(Self.whyFocusUnusable(app.element(kAXFocusedUIElementAttribute), lost: lost, window: w)))")
                }
            case .appFocus:
                if let f = focus() { return go(f, "to its app's focus") }
            case .frontAppFocus:
                if let f = alive(Self.outsideFocus().front) { return go(f, "to the focus of the app in front") }
            case .systemFocus:
                if let f = alive(Self.outsideFocus().system) { return go(f, "to the system's focus") }
            }
        }
        Log.io("review: the cursor's \(was) went, and nothing was found in its place (\(ms()) ms)")
        return .nothing
    }

    /// Why the app's focus could not take the lost cursor, in words for the log (27 Nov 2026: after a silent Tab in a
    /// page the cursor went to the window's close button, and the log did not say which of these it was).
    private static func whyFocusUnusable(_ x: AXUIElement?, lost: AXUIElement, window: AXUIElement) -> String {
        guard let x else { return "the app reported none" }
        if x.isSame(lost) { return "the lost item itself" }
        switch liveness(x) {
        case .gone: return "\(x.role), cut loose from its parent"
        case .noAnswer: return "no answer"
        case .live: break
        }
        if !isIn(x, window: window) { return "\(x.role), in another window or none" }
        return "\(x.role), usable when asked again"
    }

    /// Whether `e` is in `window`: its own AXWindow, or its parents.
    private static func isIn(_ e: AXUIElement, window: AXUIElement) -> Bool {
        if let w = e.element(kAXWindowAttribute) { return w.isSame(window) }
        var x: AXUIElement? = e; var hops = 0
        while let y = x, hops < 60 { if y.isSame(window) { return true }; x = y.element(kAXParentAttribute); hops += 1 }
        return false
    }

    /// The element under `root` that `mark` describes, by `ReviewRecovery.match`, with what it is now. Bounded by count
    /// and by `deadline`; each element is asked one question (role, names and children together) and may take 0.1 s
    /// at most, and an app that stops answering ends the walk.
    private static func find(_ mark: ReviewMark, under root: AXUIElement, until deadline: Date) -> (element: AXUIElement, facts: ReviewMark)? {
        var elements: [AXUIElement] = [], facts: [ReviewMark] = []
        var stack = [root], visited = 0
        let names = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute]
        while let x = stack.popLast(), visited < 3000, Date() < deadline {
            visited += 1
            AXUIElementSetMessagingTimeout(x, 0.1)
            let b = x.attributesResult(names)
            guard let roleResult = b.attributes[kAXRoleAttribute] else { break }
            if let said = liveness(of: roleResult.status) { if said == .gone { continue }; break }
            if roleResult.value as? String == mark.role {
                let title = b.attributes[kAXTitleAttribute]?.value as? String ?? ""
                let frame = x.attributesResult([kAXPositionAttribute, kAXSizeAttribute])
                elements.append(x)
                facts.append(ReviewMark(role: mark.role, name: title.isEmpty ? (b.attributes[kAXDescriptionAttribute]?.value as? String ?? "") : title,
                                        frame: Self.frame(position: frame.attributes[kAXPositionAttribute]?.value, size: frame.attributes[kAXSizeAttribute]?.value)))
            }
            if let kids = b.attributes[kAXChildrenAttribute]?.value as? [AXUIElement] { stack.append(contentsOf: kids.reversed()) }
        }
        return ReviewRecovery.match(mark, among: facts).map { (elements[$0], facts[$0]) }
    }

    /// The next element in reading order (depth first) inside `root`, after `e`.
    private func nextInOrder(after e: AXUIElement, root: AXUIElement, enter: Bool) -> AXUIElement? {
        if enter, Self.descends(e), let first = e.elements(kAXChildrenAttribute).first { return first }
        var node = e
        var guardCount = 0
        while !node.isSame(root), guardCount < 200 {
            guardCount += 1
            guard let parent = node.element(kAXParentAttribute) else { return nil }
            if let row = Self.neighbourRow(of: node, in: parent, offset: 1) { return row }
            let kids = parent.elements(kAXChildrenAttribute)
            if let i = kids.firstIndex(where: { $0.isSame(node) }), i + 1 < kids.count { return kids[i + 1] }
            node = parent
        }
        return nil
    }

    /// The previous element in reading order: the previous sibling's deepest last descendant, or the parent.
    private func previousInOrder(before e: AXUIElement, root: AXUIElement) -> AXUIElement? {
        guard !e.isSame(root), let parent = e.element(kAXParentAttribute) else { return nil }
        var node: AXUIElement
        if let row = Self.neighbourRow(of: e, in: parent, offset: -1) { node = row } else {
            let kids = parent.elements(kAXChildrenAttribute)
            guard let i = kids.firstIndex(where: { $0.isSame(e) }), i > 0 else { return parent.isSame(root) ? nil : parent }
            node = kids[i - 1]
        }
        var guardCount = 0
        while Self.descends(node), let last = node.elements(kAXChildrenAttribute).last, guardCount < 60 { node = last; guardCount += 1 }
        return node
    }

    public func next() { step(forward: true) }
    public func previous() { step(forward: false) }

    /// The cursor came to rest on this item by a step (VO-Left, Right, Up, Down), not by the focus or by interacting:
    /// on a text area that means the item, not its text, so the next step goes on to the next item, as VoiceOver's
    /// does until you interact (Word: VO-Left from the status bar landed on the document and the next VO-Left went
    /// into its characters, 17 Oct 2026).
    public private(set) var landedByStep = false

    private func step(forward: Bool) {
        guard let resolved = resolve({ window(of: $0) }, otherwise: { Speech.speakMessage(String(localized: "nothing to review", comment: "Spoken message")) }) else { return }
        let (start, root) = resolved
        var node: AXUIElement? = start.isSame(root) ? (forward ? root.elements(kAXChildrenAttribute).first : nil) : start
        var first = !start.isSame(root)
        var visited = 0
        while let n = node, visited < 3000 {
            visited += 1
            if first {
                first = false
                node = forward ? nextInOrder(after: n, root: root, enter: true) : previousInOrder(before: n, root: root)
                continue
            }
            if Self.isItem(n), !(labelSource.map { $0.isSame(n) } ?? false) { land(on: n); landedByStep = true; return }
            node = forward ? nextInOrder(after: n, root: root, enter: true) : previousInOrder(before: n, root: root)
        }
        Tones.edge()
        Speech.speakMessage(forward ? String(localized: "bottom", comment: "Spoken message") : String(localized: "top", comment: "Spoken message"))
    }

    public func parent() {
        guard let e = liveCursor(otherwise: { Tones.edge() }) else { return }
        guard e.role != "AXWindow" else { Tones.edge(); return }
        var p = e.element(kAXParentAttribute)
        // Skip layout no one would name, as next and previous do.
        while let x = p, x.role != "AXWindow", !Self.isItem(x), Self.layoutRoles.contains(x.role), (x.string(kAXDescriptionAttribute) ?? x.string(kAXTitleAttribute) ?? "").isEmpty {
            p = x.element(kAXParentAttribute)
        }
        guard let target = p else { Tones.edge(); return }
        land(on: target)
    }

    public func firstChild() {
        guard let e = liveCursor() else { return }
        var node = e.elements(kAXChildrenAttribute).first
        var visited = 0
        while let n = node, visited < 500 {
            visited += 1
            if Self.isItem(n) { land(on: n); return }
            node = (Self.descends(n) ? n.elements(kAXChildrenAttribute).first : nil) ?? nextInOrder(after: n, root: e, enter: false)
        }
        Tones.edge()
        Speech.speakMessage(String(localized: "no items inside", comment: "Spoken message"))
    }

    // MARK: VoiceOver's way: groups (the Mac style)

    /// Containers VoiceOver treats as groups to go into: they are one item where they sit.
    static let groupRoles: Set<String> = ["AXToolbar", "AXList", "AXTable", "AXOutline", "AXBrowser", "AXTabGroup", "AXRadioGroup", "AXWebArea", "AXGrid"]

    /// A group: one of those, or a named container holding two or more items. An unnamed container is only layout:
    /// its items sit at the level above (so a window is not a nest of empty groups to dig through).
    public static func isGroup(_ e: AXUIElement) -> Bool {
        let role = e.role
        guard groupRoles.contains(role) || layoutRoles.contains(role) else { return false }
        // Segments are flattened by groupItems. Their parent must also be skipped on the way back up, or
        // VO-Right enters the segments without interaction and cannot leave them (Settings, macOS 27, 23 Oct 2026).
        // Ask the count first: checking a table must not fetch thousands of children just to rule out segments.
        var count: CFIndex = 0
        if AXUIElementGetAttributeValueCount(e, kAXChildrenAttribute as CFString, &count) == .success,
           (1...6).contains(count), areSegments(e.elements(kAXChildrenAttribute)) { return false }
        if groupRoles.contains(role) { return true }
        let named = !(e.string(kAXTitleAttribute) ?? "").isEmpty || !(e.string(kAXDescriptionAttribute) ?? "").isEmpty
        return named && e.elements(kAXChildrenAttribute).count >= 2
    }

    private static func areSegments(_ children: [AXUIElement]) -> Bool {
        !children.isEmpty && children.count <= 6 && children.allSatisfy { $0.string(kAXSubroleAttribute) == "AXSegment" }
    }

    /// What VoiceOver's cursor steps through inside a container, in screen order: items, and groups as single items;
    /// layout in between is looked through.
    public static func groupItems(_ container: AXUIElement) -> [AXUIElement] {
        // The last answer, reused while the VO cursor steps along the same container (each walk reads a frame for
        // every element: ~20k questions a key on Music's grid, 8 Oct 2026). Let go after a moment, or when the
        // focus or the window changes (`forgetGroupItems`).
        if let c = groupCache, c.container.isSame(container), Date().timeIntervalSince(c.at) < groupCacheSeconds { return c.items }
        let items = walkGroupItems(container)
        groupCache = (container, items, Date())
        return items
    }

    /// The same, for a walk that must stop when `stop` says so (a VO-J press out of its time: the group walk could ask
    /// 2,500 elements past the press's budget, Codex, 8 Nov 2026). A walk that stopped part way isn't kept for the
    /// steps after it.
    package static func groupItems(_ container: AXUIElement, stoppingWhen stop: @escaping () -> Bool) -> [AXUIElement] {
        if let c = groupCache, c.container.isSame(container), Date().timeIntervalSince(c.at) < groupCacheSeconds { return c.items }
        var stopped = false
        let items = walkGroupItems(container) {
            if stop() { stopped = true }
            return stopped
        }
        if !stopped { groupCache = (container, items, Date()) }
        return items
    }
    private static var groupCache: (container: AXUIElement, items: [AXUIElement], at: Date)?
    static var groupCacheSeconds: TimeInterval = 1.5
    /// The focus or the window moved: the next step walks afresh (called from the event handler).
    public static func forgetGroupItems() { groupCache = nil }

    private static func walkGroupItems(_ container: AXUIElement, stop: @escaping () -> Bool = { false }) -> [AXUIElement] {
        // A table or outline: its rows, as the app orders them, in one call. Walked and sorted by position, Mail's
        // list of 6,500 messages took seconds a key, until the watchdog handed over to VoiceOver (a tester, build 14,
        // 7 Oct 2026).
        if ["AXTable", "AXOutline"].contains(container.role) {
            let rows = container.elements(kAXRowsAttribute)
            if !rows.isEmpty { return rows }
        }
        var out: [AXUIElement] = []
        var columnOf: [CGRect?] = []
        var visited = 0
        let win = TurnOverObject.frame(container.role == "AXWindow" ? container : (container.element(kAXWindowAttribute) ?? container))
        // A column: unnamed layout that runs most of the window's height but not its width (WhatsApp's sidebar, chats
        // and chat, 7 Oct 2026). What is in one column is read before the next, as VoiceOver does, not row by row
        // across them.
        func isColumn(_ e: AXUIElement) -> CGRect? {
            guard let w = win, let f = TurnOverObject.frame(e) else { return nil }
            return f.height > 0.5 * w.height && f.width < 0.75 * w.width ? f : nil
        }
        func collect(_ e: AXUIElement, _ depth: Int, _ column: CGRect?) {
            for c in e.elements(kAXChildrenAttribute) {
                visited += 1
                guard visited < 2500, depth < 25 else { return }
                guard !stop() else { return }
                let role = c.role
                if skippedRoles.contains(role) || role == "?" { continue }
                // A segmented control (Finder's Back/Forward, its four views): its segments are the items, as on
                // screen, rather than a group of two to go into ("unknown, 4 items").
                let kids = c.elements(kAXChildrenAttribute)
                // A nameless heading holding the named one (WhatsApp's "Favourites"): the inner one is the item.
                if role == "AXHeading", kids.count == 1, kids[0].role == role, (c.string(kAXDescriptionAttribute) ?? "").isEmpty, (c.string(kAXTitleAttribute) ?? "").isEmpty {
                    out.append(kids[0]); columnOf.append(column); continue
                }
                if areSegments(kids) {
                    out.append(contentsOf: kids); columnOf.append(contentsOf: kids.map { _ in column }); continue
                }
                if isGroup(c) { out.append(c); columnOf.append(column); continue }
                if !descends(c) || c.elements(kAXChildrenAttribute).isEmpty { if isItem(c) { out.append(c); columnOf.append(column) }; continue }
                if isItem(c), !layoutRoles.contains(role) { out.append(c); columnOf.append(column); continue }
                collect(c, depth + 1, column ?? (layoutRoles.contains(role) ? isColumn(c) : nil))
            }
        }
        collect(container, 0, nil)
        // Told to stop (a VO-J press out of its time): what was collected, in the app's order, without asking each item
        // where it is on screen, which is a question an item and more in the sort (Codex, 8 Nov 2026).
        if stop() { return out }
        // Screen order: rows top to bottom (things level with each other are one row), then left to right. A toolbar
        // comes before the content under it (Safari lists its toolbar after the page).
        // The part of each that shows in the window: a long list reports its whole scrolled height (Mail's
        // messages: 39,306 points), which put it after everything level with it.
        var frames: [CGRect?] = []
        for e in out {
            if stop() { return out }
            guard let f = TurnOverObject.frame(e) else { frames.append(nil); continue }
            guard let w = win else { frames.append(f); continue }
            let c = f.intersection(w)
            frames.append(c.isNull || c.isEmpty ? f : c)
        }
        if stop() { return out }
        // What isn't in a column but sits within one (the window's buttons over WhatsApp's sidebar, its Edit button
        // under it) belongs to it.
        let columns = columnOf.compactMap { $0 }.reduce(into: [CGRect]()) { if !$0.contains($1) { $0.append($1) } }
        if !columns.isEmpty {
            for i in out.indices where columnOf[i] == nil {
                guard let f = frames[i] else { continue }
                columnOf[i] = columns.first { $0.minX <= f.midX && f.midX <= $0.maxX && $0.minY - 4 <= f.midY && f.midY <= $0.maxY }
            }
        }
        func before(_ fa: CGRect?, _ fb: CGRect?, _ a: Int, _ b: Int) -> Bool {
            guard let fa, let fb else { return a < b }
            let overlap = min(fa.maxY, fb.maxY) - max(fa.minY, fb.minY)
            // One row: level with each other and of a like height (a tall page area beside a toolbar is not a row).
            let alike = max(fa.height, fb.height) < 3 * max(1, min(fa.height, fb.height))
            if alike, overlap > 0.5 * min(fa.height, fb.height) { return fa.minX < fb.minX || (fa.minX == fb.minX && a < b) }
            if abs(fa.minY - fb.minY) < 2 { return fa.height < fb.height }   // starting level: the shorter (a toolbar) first
            return fa.minY < fb.minY
        }
        // Each column is one block, placed among the other items by its frame; two columns go in the app's own order
        // (WhatsApp's chats column starts under its sidebar, so where they are can't say). Inside a block, screen order.
        struct Block { var frame: CGRect?; var column: Int?; var members: [Int] }
        var blocks = columns.indices.map { c in Block(frame: columns[c], column: c, members: out.indices.filter { columnOf[$0] == columns[c] }) }
        blocks += out.indices.filter { columnOf[$0] == nil }.map { Block(frame: frames[$0], column: nil, members: [$0]) }
        blocks.removeAll { $0.members.isEmpty }
        // The window's own buttons first, as VoiceOver has them (Finder's sidebar and list start under its toolbar, at
        // the top of the window, which put close, minimise and full screen after them).
        let windowButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"]
        let isWindowButton = { (b: Block) in b.column == nil && windowButtons.contains(out[b.members[0]].string(kAXSubroleAttribute) ?? "") }
        blocks.sort { x, y in
            if isWindowButton(x) != isWindowButton(y) { return isWindowButton(x) }
            if let cx = x.column, let cy = y.column { return cx < cy }
            return before(x.frame, y.frame, x.members[0], y.members[0])
        }
        let order = blocks.flatMap { $0.members.sorted { before(frames[$0], frames[$1], $0, $1) } }
        return order.map { out[$0] }
    }

    /// The group an element is in: its nearest container that is a group, or the window.
    private func groupContainer(of e: AXUIElement) -> AXUIElement? {
        var p = e.element(kAXParentAttribute); var hops = 0
        while let x = p, hops < 60 {
            // A sheet is its own group: VO Right from a sheet's button climbed to the window and bumped at the
            // window's edge, so Terminal's "terminate running processes?" couldn't be read by VO arrows (// 15 Oct 2026); VoiceOver keeps its cursor inside the sheet.
            if x.role == "AXWindow" || x.role == "AXSheet" || Self.isGroup(x) { return x }
            p = x.element(kAXParentAttribute); hops += 1
        }
        return window(of: e)
    }

    /// Which of the container's items holds the element (it, or one of its ancestors).
    private func indexIn(_ items: [AXUIElement], of e: AXUIElement) -> Int? {
        var x: AXUIElement? = e; var hops = 0
        while let y = x, hops < 40 {
            if let i = items.firstIndex(where: { $0.isSame(y) }) { return i }
            x = y.element(kAXParentAttribute); hops += 1
        }
        return nil
    }

    /// VO Right and VO Left: the next or previous item in this group; at its end, a bump, as VoiceOver.
    public func groupStep(forward: Bool) {
        guard let resolved = resolve({ $0.role == "AXWindow" || $0.role == "AXSheet" ? $0 : groupContainer(of: $0) },
                                             otherwise: { Speech.speakMessage(String(localized: "nothing to review", comment: "Spoken message")) }) else { return }
        let (cur, container) = resolved
        let items = Self.groupItems(container)
        guard !items.isEmpty else { Tones.edge(); Log.io("review: edge (an empty group)"); return }
        let j: Int
        if cur.isSame(container) { j = forward ? 0 : items.count - 1 }
        else if let i = indexIn(items, of: cur) { j = i + (forward ? 1 : -1) }
        else { j = forward ? 0 : items.count - 1 }
        guard items.indices.contains(j) else { Tones.edge(); Log.io("review: edge of the group"); return }
        land(on: items[j])
    }

    /// VO Shift Down: into a group, on its first item.
    public func interact() {
        guard let cur = liveCursor() else { return }
        // A text area reached by a step: VO-Shift-Down goes into its text (the caret keys work from here).
        if landedByStep, ObjectFactory.make(cur).hasNavigableText {
            landedByStep = false
            follow(cur)   // the keyboard focus goes in with the interaction, as VoiceOver's does
            Speech.speakMessage(String(localized: "in \(Speech.objectPropertiesSpeech(ObjectFactory.make(cur), reason: .query).first ?? String(localized: "the text", comment: "Going into a text with no name"))", comment: "Going into an item: %@ is the item"))
            return
        }
        guard Self.isGroup(cur) || cur.role == "AXWindow" else { firstChild(); return }
        let items = Self.groupItems(cur)
        guard let first = items.first else { Tones.edge(); Speech.speakMessage(String(localized: "no items inside", comment: "Spoken message")); return }
        if !VoiceOverSounds.play("DrillIn.aiff") { Tones.beep(660, 30, exempt: true) }
        land(on: first)
    }

    /// VO Shift Up: out to the group holding this one.
    public func stopInteracting() {
        guard let resolved = resolve({ $0.role == "AXWindow" ? nil : groupContainer(of: $0) }, otherwise: { Tones.edge() }) else { return }
        let (_, container) = resolved
        // The window itself is the top level: the cursor rests on it, so VO-Left and Right then move among the window's
        // own items (the toolbar, the sidebar, the document) instead of staying in the text (Word, 17 Oct 2026).
        if container.role == "AXWindow" { current = container; currentPid = container.pid; VoiceOverSounds.play("DrillOut.aiff"); Speech.speakMessage(String(localized: "top level", comment: "Spoken message")); return }
        if !VoiceOverSounds.play("DrillOut.aiff") { Tones.beep(440, 30, exempt: true) }
        land(on: container)
    }

    // MARK: More of VoiceOver's moves (7 Oct 2026: "it needs to have all the keyboard controls in there")

    /// What an item says, as the cursor would.
    static func words(_ e: AXUIElement) -> String {
        if e.role == "AXStaticText", let v = e.string(kAXValueAttribute), !v.isEmpty { return v }
        return Speech.objectPropertiesSpeech(ObjectFactory.make(e), reason: .query).joined(separator: ", ")
    }

    /// VO-Home and VO-End (and VO-Shift-Home, VO-Shift-End): the first or last item of this group.
    public func groupEdge(last: Bool) {
        guard let resolved = resolve({ $0.role == "AXWindow" ? $0 : groupContainer(of: $0) }, otherwise: { Tones.edge() }) else { return }
        let (_, container) = resolved
        let items = Self.groupItems(container)
        guard let target = last ? items.last : items.first else { Tones.edge(); return }
        land(on: target)
    }

    /// VO-Command-Home and VO-Command-End: the first or last item of the window.
    public func windowEdge(last: Bool) {
        guard let resolved = resolve({ window(of: $0) }, otherwise: { Tones.edge() }) else { return }
        let (_, w) = resolved
        let items = Self.groupItems(w)
        guard let target = last ? items.last : items.first else { Tones.edge(); return }
        land(on: target)
    }

    /// The next or previous element of a kind in the window, in reading order, from the cursor (VO-Command-H and
    /// friends outside a document).
    public func findInWindow(roles: Set<String>, forward: Bool, kind: String, afterRecovery: Bool = false) {
        // Take references only: even resolving the cursor's window can wait on the target application. The worker
        // retains reading-order and row-neighbour rules, with a cooperative deadline instead of thousands of main
        // thread queries. A call already in flight is not preemptible, but never blocks key resolution (28 Oct 2026).
        let cursor = current
        let focus = API.focusObject?.element
        let foreground = API.foregroundObject?.element
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard cursor != nil || focus != nil else { Speech.speakMessage(String(localized: "nothing to search", comment: "Spoken message")); return }
        let queries = WindowKindQueries<AXUIElement, ElementKey>(
            identity: { ElementKey($0) },
            window: { $0.role == "AXWindow" ? $0 : $0.element(kAXWindowAttribute) },
            children: { $0.elements(kAXChildrenAttribute) },
            parent: { $0.element(kAXParentAttribute) },
            descends: { Self.descends($0) },
            matches: { roles.contains($0.role) && (Self.isItem($0) || $0.role == "AXHeading") },
            neighbourRow: { Self.neighbourRow(of: $0, in: $1, offset: $2) }
        )
        windowSearch.submit { request in
            let budget = AXWalkBudget(request: request)
            let resolvedStart: AXUIElement
            switch WindowSearchPreflight.resolve(cursor: cursor, focus: focus, budget: budget, role: { element in
                let result = element.attributeResult(kAXRoleAttribute)
                return AXQueryResult(value: result.value as? String, status: result.status,
                                     elapsedNanoseconds: result.elapsedNanoseconds, wasAttempted: result.wasAttempted)
            }) {
            case .ready(let element): resolvedStart = element
            case .unavailable: return .search(.unavailable)
            case .incomplete(let reason): return .search(.incomplete(reason))
            }
            return AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
                // The cursor's item cut loose from its window (review of #392, 27 Nov 2026: VO-Command-H and its kin said
                // "nothing to search", taking only the item's AXWindow): checked here, off the main thread, and the
                // search starts again from where recovery puts the cursor. Once only.
                if !afterRecovery, let c = cursor, CFEqual(c, resolvedStart), Self.isCutLoose(c) { return .cursorLost }
                var search = WindowKindSearch(queries: queries, budget: budget)
                let result = search.find(from: resolvedStart, forward: forward)
                // A malformed cross-process child must never become the action target for this window's request.
                if case .found(let target) = result, target.pid != resolvedStart.pid { return .search(.unavailable) }
                return .search(result)
            }
        } publish: { [weak self] outcome in
            guard let self, Core.active,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost,
                  Self.sameSnapshot(self.current, cursor), Self.sameSnapshot(API.focusObject?.element, focus),
                  Self.sameSnapshot(API.foregroundObject?.element, foreground) else { return }
            let result: WindowKindSearchResult<AXUIElement>
            switch outcome {
            case .search(let r): result = r
            case .cursorLost:
                guard let lost = cursor, case .same = self.recoverLostCursor(lost, announce: false) else {
                    Self.speakSearchNotice(.unavailable); return
                }
                self.findInWindow(roles: roles, forward: forward, kind: kind, afterRecovery: true)
                return
            }
            switch result {
            case .found(let target):
                self.land(on: target)
            case .end:
                Tones.edge()
                Speech.speakMessage(forward ? String(localized: "no next \(kind)", comment: "Nothing more of a kind ahead: %@ is the kind (heading)") : String(localized: "no previous \(kind)", comment: "Nothing more of a kind behind: %@ is the kind (heading)"))
            case .unavailable:
                Self.speakSearchNotice(.unavailable)
            case .incomplete(.cancelled): break
            case .incomplete(let reason):
                Log.io("review: window \(kind) search incomplete (\(reason.rawValue))")
                Self.speakSearchNotice(.incomplete(reason))
            }
        }
    }

    private static func speakSearchNotice(_ stop: WindowSearchStopKind) {
        // Open only while Command is held: the list can stay TurnOver's focus after it closes (22 Nov 2026, issue 351).
        let inSwitcher = (API.focusObject is AppSwitcherList || API.focusObject is AppSwitcherItem) && SwitcherCloseWatcher.commandHeld
        switch WindowSearchNotice.notice(for: stop, focusInSwitcher: inSwitcher) {
        case .switcherOpen: Speech.speakMessage(String(localized: "application switcher is open", comment: "Spoken message: a heading or link search was asked for while Command-Tab's list is showing"))
        case .nothingToSearch: Speech.speakMessage(String(localized: "nothing to search", comment: "Spoken message"))
        case .tryAgain: Speech.speakMessage(String(localized: "Search stopped before finishing. Try again.", comment: "Spoken message"))
        }
    }

    /// Keys, cursor/focus movement and reader deactivation retire both queued work and held completion callbacks.
    public func cancelWindowSearch() { windowSearch.cancel() }

    private static func sameSnapshot(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let a?, let b?): return a.isSame(b)
        default: return false
        }
    }

    /// VO-Shift-Escape: out to the top level of the window, on its first item.
    public func topLevel() {
        guard let resolved = resolve({ window(of: $0) }, otherwise: { Tones.edge() }) else { return }
        guard let first = Self.groupItems(resolved.1).first else { Tones.edge(); return }
        if Tones.invented("jump") { Tones.beep(440, 30) }
        land(on: first)
    }

    /// VO-Up and VO-Down outside text: the item above or below in this group (a grid of icons, a toolbar over a
    /// list), the nearest by how far across it is.
    public func verticalStep(down: Bool) {
        guard let resolved = resolve({ $0.role == "AXWindow" ? $0 : groupContainer(of: $0) }, otherwise: { Tones.edge() }) else { return }
        let (cur, container) = resolved
        guard let f = TurnOverObject.frame(cur) else { Tones.edge(); return }
        // A row of a table or outline: the row below or above, by its place (not the frames of thousands of rows).
        if ["AXTable", "AXOutline"].contains(container.role) {
            let rows = Self.groupItems(container)
            if let i = indexIn(rows, of: cur) {
                let j = i + (down ? 1 : -1)
                guard rows.indices.contains(j) else { Tones.edge(); return }
                land(on: rows[j]); return
            }
        }
        let items = Self.groupItems(container).filter { !$0.isSame(cur) }
        let candidates = items.compactMap { e -> (AXUIElement, CGFloat)? in
            guard let g = TurnOverObject.frame(e) else { return nil }
            let below = g.minY >= f.maxY - 2, above = g.maxY <= f.minY + 2
            guard down ? below : above else { return nil }
            let dy = down ? g.minY - f.maxY : f.minY - g.maxY
            let dx = abs(g.midX - f.midX)
            return (e, dy * 4 + dx)
        }
        guard let best = candidates.min(by: { $0.1 < $1.1 })?.0 else { Tones.edge(); return }
        land(on: best)
    }

    /// VO-J: the linked item (Mail's message list to the message), from the item's AXLinkedUIElements.
    public func jumpLinked() {
        Self.withinJumpBudget("VO-J") { jumpLinkedNow() }
    }

    private func jumpLinkedNow() {
        // From where an app's own reader is reading, when it keeps a position of its own (the media reader of Music,
        // Podcasts and TV: its arrows don't move the review cursor, and in TV the cursor's item had gone as the page
        // scrolled, 8 Nov 2026). Else from the reading position on a page in browse mode, else from the review cursor
        // (the cursor sat on the web area while the reading was on a tab, so VO-J found nothing, 8 Nov 2026).
        // That reader's position counts when it moved after the review cursor, so VO navigation after the arrows still
        // starts from the cursor (Codex, 8 Nov 2026), or when the cursor's item has gone.
        var start = VoiceOverKeysPlugin.cursorElement() ?? element
        if let own = API.focusPid.flatMap({ AppModuleHandler.shared.appModule(for: $0).readingPosition() }) {
            let movedLast = own.movedAt > movedAt
            let cursorGone = start.map { $0.role == "?" } ?? true
            if movedLast || cursorGone { start = own.element }
        }
        guard var cur = start else { return }
        // A review cursor left on a row the app has since replaced (Mail makes its rows anew as the arrows move the
        // selection: VO-J said "no linked item" after every arrow, 8 Nov 2026): the keyboard focus is where the user is.
        if cur.role == "?", let f = API.focusObject?.element { cur = f }
        var x: AXUIElement? = cur; var hops = 0
        while let y = x, hops < 8 {
            // What the app links (Mail's message list to its message body and back, a web page's tab to its panel),
            // looked for up to eight levels up: Mail's body text is five below the group that carries the link, and
            // four levels found nothing (8 Nov 2026). On a label, the control it names. Not a control's own label, nor
            // an ancestor's: System Settings' switches and lists are titled by texts and groups, and VO-J landed on those.
            var linked = y.elements("AXLinkedUIElements").first
            if hops == 0, y.role == "AXStaticText" { linked = linked ?? y.elements("AXServesAsTitleForUIElements").first }
            if let linked, !linked.isSame(y), linked.role != "?" {
                // Into the linked thing, not onto it: Mail's body is a nameless group ("grouping"), its message the
                // first item inside; a table's selected row rather than the table.
                let target = Self.landingPlace(in: linked)
                Log.io("VO-J: \(y.role) links to \(linked.role); landing on \(target.role) \"\(Log.words(String((target.string(kAXDescriptionAttribute) ?? target.string(kAXTitleAttribute) ?? target.string(kAXValueAttribute) ?? "").prefix(30))))\"")
                if !target.isSame(cur) { if Tones.invented("jump") { Tones.beep(660, 30) }; jumpTo(target, within: linked); return }
            }
            x = y.element(kAXParentAttribute); hops += 1
        }
        // Nothing linked by the app: between the window's panes, as VoiceOver goes from a sidebar to its content and
        // back (8 Nov 2026, the owner, with VoiceOver on to compare). One rule for every app: see paneJump.
        if let target = paneJump(from: cur), !target.isSame(cur) { if Tones.invented("jump") { Tones.beep(660, 30) }; jumpTo(target, within: Self.lastJump?.to); return }
        Speech.speakMessage(String(localized: "no linked item", comment: "Spoken message"))
    }

    /// One move for VO-J and the window spot keys (a second opinion, 8 Nov 2026: the bracket keys moved the review
    /// cursor and left the page's reading position behind, so the arrows still read the old place): the cursor lands,
    /// the reading goes into or out of a page with it, and the keyboard follows as near as it can within `region`.
    package func jumpTo(_ target: AXUIElement, within region: AXUIElement? = nil) {
        let web = Self.outermostWebArea(target)
        if web == nil, let landing = AppModuleHandler.shared.appModule(for: target.pid).adoptReading(target, within: region) {
            land(on: landing, followFocus: false)
            focusNear(landing, within: region, inPage: false)
            return
        }
        // Asked before landing, which can move the keyboard (follow): a place to type that has the keyboard already
        // gets no focus event to bring TurnOver's focus, so moveReading puts it there (Codex, 8 Nov 2026).
        let keyboardAlreadyThere = Self.takesTyping(target) && Self.hasKeyboard(target)
        land(on: target)
        moveReading(to: target, in: web, keyboardAlreadyThere: keyboardAlreadyThere)
        focusNear(target, within: region, inPage: web != nil)
    }

    /// One press of VO-J or a window-spot key gets this long to ask the app, all its walks together. A press in a busy
    /// Music took 1.9 s and 892 questions, with TurnOver silent throughout (a review, 8 Nov 2026). Past it, each walk
    /// stops with what it has found: a landing nearer the top of a pane is better than a reader that doesn't answer.
    package static var jumpBudgetSeconds: TimeInterval = 0.5
    private static var jumpDeadline: Date?
    private static var jumpCutShort = false

    /// Runs one press within the budget, and says in the log when its walks were cut short.
    package static func withinJumpBudget(_ press: String, _ body: () -> Void) {
        let start = Date()
        jumpDeadline = start.addingTimeInterval(jumpBudgetSeconds)
        jumpCutShort = false
        defer { jumpDeadline = nil }
        body()
        let elapsed = Date().timeIntervalSince(start)
        let ms = Int(elapsed * 1000)
        if jumpCutShort {
            Log.io("\(press): out of time after \(ms) ms; the walks stopped with what they had found")
        } else if elapsed > jumpBudgetSeconds {
            // Over its time in a walk the budget doesn't reach (finding the page, a split group): said, so it shows.
            Log.io("\(press): took \(ms) ms, over its time")
        }
    }

    /// For a walk inside a press: true once the press has used its time. Outside a press, never.
    package static func outOfJumpTime() -> Bool {
        guard let deadline = jumpDeadline else { return false }
        guard Date() >= deadline else { return false }
        jumpCutShort = true
        return true
    }

    /// The jump between a window's panes. The sidebar is the narrow pane with something chosen in it: a list's selected
    /// row, or a selected item (Podcasts' tab bar is texts, one selected). From anywhere else VO-J lands on that chosen
    /// item; from the sidebar it lands on the first words of the content, the biggest other pane. With no sidebar the
    /// panes are taken in turn, going back where the last jump came from. Where the cursor is, is the pane its parents
    /// lead to when that pane holds it on screen, else the smallest pane round it.
    private func paneJump(from cur: AXUIElement) -> AXUIElement? {
        let panes = Self.panes(around: cur)
        guard panes.count > 1 else { Log.io("VO-J: no panes round the \(cur.role)"); return nil }
        // Each pane's frame, asked for once in the press; every comparison below used to ask again (a review, 8 Nov 2026).
        let frames = panes.map { TurnOverObject.frame($0) }
        func area(_ i: Int) -> CGFloat { frames[i].map { $0.width * $0.height } ?? 0 }
        func holds(_ i: Int, _ point: CGPoint) -> Bool { frames[i]?.contains(point) ?? false }
        // Where the cursor is: the pane its parents lead to, when that pane's frame really holds it (Podcasts' content
        // spans the whole window behind the sidebar, so by position alone a heading in it counted as the sidebar's, 8 Nov
        // 2026); otherwise the smallest pane round the cursor's centre (Music's rows lead by parent to the wrong pane).
        var here: Int?
        let centre = TurnOverObject.frame(cur).flatMap { $0.width > 0 ? CGPoint(x: $0.midX, y: $0.midY) : nil }
        var byParent: Int?
        var p: AXUIElement? = cur
        var up = 0
        while let y = p, up < 20, byParent == nil {
            byParent = panes.firstIndex(where: { $0.isSame(y) })
            p = y.element(kAXParentAttribute)
            up += 1
        }
        if let byParent, let centre, holds(byParent, centre) { here = byParent }
        if here == nil, let centre {
            here = panes.indices.filter { holds($0, centre) }.min { area($0) < area($1) }
        }
        if here == nil { here = byParent }
        // The sidebar: a pane with something chosen in it, and of those the narrow one (under half the window's
        // width), leftmost first; a selected message in Mail's list or a cell in a sheet is a selection, not a sidebar
        // (a second opinion, 8 Nov 2026).
        // The narrow panes are searched first, and a wide pane only when no narrow one has anything chosen: the answer
        // is the same, and searching the content for a selection it didn't have was most of Music's 900 questions a
        // press (a review, 8 Nov 2026).
        let windowWidth = (cur.role == "AXWindow" ? cur : cur.element(kAXWindowAttribute)).flatMap { TurnOverObject.frame($0) }?.width ?? .greatestFiniteMagnitude
        func isNarrow(_ i: Int) -> Bool { (frames[i]?.width ?? 0) < windowWidth / 2 }
        func minX(_ i: Int) -> CGFloat { frames[i]?.minX ?? 0 }
        func chosen(in i: Int) -> (index: Int, item: AXUIElement)? { Self.chosenItem(in: panes[i]).map { (index: i, item: $0) } }
        let narrowChosen = panes.indices.filter { isNarrow($0) }.compactMap { chosen(in: $0) }
        var sidebar = narrowChosen.min { minX($0.index) < minX($1.index) }
        if sidebar == nil {
            sidebar = panes.indices.lazy.filter { !isNarrow($0) }.compactMap { chosen(in: $0) }.first
        }
        var target: AXUIElement?; var from: AXUIElement?; var to: AXUIElement?
        if let sidebar {
            if here == sidebar.index || cur.isSame(sidebar.item) {
                // The biggest other pane, always: coming back from a search pane must not send the next press to the
                // search pane (the fixture test caught it, 8 Nov 2026).
                let others = panes.indices.filter { $0 != sidebar.index }.sorted { area($0) > area($1) }.map { panes[$0] }
                from = panes[sidebar.index]; to = others.first
                target = to.map { Self.landingPlace(in: $0) }
            } else {
                from = here.map { panes[$0] }; to = panes[sidebar.index]
                target = sidebar.item
            }
        } else {
            let i = here ?? -1
            var other = panes[(i + 1) % panes.count]
            if let here, let back = Self.lastJump, back.to.isSame(panes[here]), panes.contains(where: { $0.isSame(back.from) }) { other = back.from }
            from = here.map { panes[$0] }; to = other
            target = Self.landingPlace(in: other)
        }
        if let from, let to { Self.lastJump = (from: from, to: to) }
        Log.io("VO-J: from \(cur.role) in pane \(here.map(String.init) ?? "?") of \(panes.count), sidebar \(sidebar.map { String($0.index) } ?? "none"); landing on \(target?.role ?? "nothing") \"\(Log.words(String((target.flatMap { $0.string(kAXDescriptionAttribute) ?? $0.string(kAXTitleAttribute) ?? $0.string(kAXValueAttribute) } ?? "").prefix(30))))\"")
        return target
    }

    /// The window's panes: a split view's children where there is one (the nearest by parent, else the window's
    /// first, when it covers over three tenths of the window); otherwise the first container down from the window whose
    /// children hold two or more areas each a twentieth of the window (Catalyst apps such as Podcasts lay their sidebar
    /// and content out as plain groups, 8 Nov 2026).
    private static func panes(around cur: AXUIElement) -> [AXUIElement] {
        /// The nearest split view above `start`, twenty levels at most; each parent asked for once a level (it was asked
        /// three times, a review, 8 Nov 2026).
        func splitAbove(_ start: AXUIElement) -> AXUIElement? {
            var p: AXUIElement? = start
            var up = 0
            while let y = p, up < 20 {
                let parent = y.element(kAXParentAttribute)
                if let parent, parent.role == "AXSplitGroup" { return parent }
                p = parent
                up += 1
            }
            return nil
        }
        let window = cur.role == "AXWindow" ? cur : cur.element(kAXWindowAttribute)
        guard let w = window, let wf = TurnOverObject.frame(w) else { return [] }
        let tenth = wf.width * wf.height / 10
        let twentieth = tenth / 2
        // A split view counts when it is the window's: over three tenths of the window (Podcasts has a small one inside its
        // content, which left "no panes" from the window, 8 Nov 2026). Its panes leave out the splitters and the strips
        // along an edge: Safari's "Open in App Banner" (the whole width, 54 points of 768) lies over the top of the page,
        // so VO-J from the address bar landed on the banner's words and put the keyboard on the page's "Hide sidebar"
        // under it (9 Nov 2026). With fewer than two, the split view round that one is asked: Finder's file list
        // and its path bar are a split view inside the one that holds the sidebar (Codex, 9 Nov 2026).
        var split = splitAbove(cur) ?? w.firstDescendant(role: "AXSplitGroup", maxVisited: 200)
        var nested = 0
        // Four split views at most. The first is always looked at, as before, so a press out of time still lands; the ones
        // round it only within the press's time (Codex, 9 Nov 2026: each look up is twenty levels).
        while let s = split, nested < 4 {
            if (TurnOverObject.frame(s).map { $0.width * $0.height } ?? 0) > tenth * 3 {
                let panes = s.elements(kAXChildrenAttribute).filter { $0.role != "AXSplitter" && !Self.isStrip($0, in: wf) }
                if panes.count > 1 { return panes }
            }
            nested += 1
            split = nested < 4 && !outOfJumpTime() ? splitAbove(s) : nil
        }
        // Else the first container down from the window whose children hold two or more areas each a twentieth of the
        // window, strips left out. Safari's split view holds only the page, so its panes are found this way, in the page
        // (8 Nov 2026: AppleVis's five parts). Children lying one over another are layers, not panes (Safari's pages
        // have them, three the size of the page on the Claude site, and VO-J went between them): the one round the cursor
        // is gone into, else the first with something in it. Twelve levels: the Claude site's sidebar and conversation
        // are eight down (9 Nov 2026). Each child's frame is asked for once.
        var cursorChain: [AXUIElement]?
        func holdsCursor(_ e: AXUIElement) -> Bool {
            if cursorChain == nil {
                var chain: [AXUIElement] = []
                var x: AXUIElement? = cur
                while let y = x, chain.count < 40 { chain.append(y); x = y.element(kAXParentAttribute) }
                cursorChain = chain
            }
            return cursorChain?.contains { $0.isSame(e) } ?? false
        }
        // A layer that leads nowhere gives way to the next (Codex, 9 Nov 2026: a first layer holding only an empty wrapper
        // left "no linked item"), four layers a level at most, and two hundred containers in all.
        var examined = 0
        func search(from start: AXUIElement, depth startDepth: Int) -> [AXUIElement] {
            var e = start; var depth = startDepth
            while depth < 12, examined < 200, !outOfJumpTime() {
                examined += 1
                let kids = e.elements(kAXChildrenAttribute).filter { !["AXToolbar", "AXButton", "AXStaticText", "AXImage", "AXMenuBar"].contains($0.role) }
                let big = kids.compactMap { k in TurnOverObject.frame(k).map { (element: k, frame: $0) } }
                    .filter { $0.frame.width * $0.frame.height >= twentieth && !Self.isStrip($0.frame, in: wf) }
                if big.count >= 2 {
                    guard Self.areLayers(big.map(\.frame)) else { return big.map(\.element) }
                    let layers = big.map(\.element)
                    var order = layers.filter(holdsCursor)
                    order += layers.filter { l in
                        !order.contains { $0.isSame(l) } && l.string(kAXSubroleAttribute) != "AXEmptyGroup" && !l.elements(kAXChildrenAttribute).isEmpty
                    }
                    for layer in order.prefix(4) {
                        let found = search(from: layer, depth: depth + 1)
                        if !found.isEmpty { return found }
                    }
                    return []
                }
                guard let next = big.first?.element ?? kids.first else { return [] }
                e = next; depth += 1
            }
            return []
        }
        return search(from: w, depth: 0)
    }

    /// A strip along the window rather than a pane: under a tenth of its height, or under a twentieth of its width (a
    /// banner, a search bar, a sidebar folded away). Without a frame it isn't judged one.
    package static func isStrip(_ e: AXUIElement, in window: CGRect) -> Bool {
        guard let f = TurnOverObject.frame(e) else { return false }
        return isStrip(f, in: window)
    }

    package static func isStrip(_ f: CGRect, in window: CGRect) -> Bool {
        f.height < window.height / 10 || f.width < window.width / 20
    }

    /// Whether areas lie one over another rather than side by side: each covers nine tenths of the first, and the first
    /// nine tenths of it (a sidebar inside a content area that spans the window, Podcasts', is beside it, not over it).
    package static func areLayers(_ frames: [CGRect]) -> Bool {
        guard let first = frames.first, frames.count > 1 else { return false }
        return frames.dropFirst().allSatisfy { f in
            let common = first.intersection(f)
            guard !common.isNull else { return false }
            return common.width * common.height >= 0.9 * max(first.width * first.height, f.width * f.height)
        }
    }

    /// Whether `e`, an ancestor of `start` or `start` itself, is inside `region` or is it: looked for on the way up from
    /// `start`, twelve levels at most (not met by then: taken as inside, as before there was a region).
    package static func isWithin(_ e: AXUIElement, _ region: AXUIElement, from start: AXUIElement) -> Bool {
        var x: AXUIElement? = start
        var levels = 0
        while let y = x, levels < 12 {
            if y.isSame(e) { return true }        // met on the way up, at the region or before it
            if y.isSame(region) { return false }  // the region came first: `e` is above it
            x = y.element(kAXParentAttribute)
            levels += 1
        }
        return true
    }

    /// What is chosen in a pane, which makes it the sidebar: a list's selected row, else a selected item (a text,
    /// button or cell with AXSelected). Bounded: three hundred elements.
    private static func chosenItem(in pane: AXUIElement) -> AXUIElement? {
        let spots = VoiceOverKeysPlugin.windowSpots(of: pane)
        if let row = spots.lazy.compactMap({ $0.elements(kAXSelectedRowsAttribute).first }).first { return row }
        var queue = [pane]; var seen = 0
        while !queue.isEmpty, seen < 300, !outOfJumpTime() {
            let e = queue.removeFirst(); seen += 1
            let a = e.attrs([kAXRoleAttribute, kAXSelectedAttribute, kAXChildrenAttribute])
            let role = (a[kAXRoleAttribute] as? String) ?? "?"
            if ["AXStaticText", "AXButton", "AXCell", "AXRadioButton", "AXTab"].contains(role), (a[kAXSelectedAttribute] as? Bool) == true { return e }
            if ["AXTable", "AXOutline", "AXList", "AXWebArea", "AXScrollBar"].contains(role) { continue }   // a list's rows are the selected-rows question above
            queue.append(contentsOf: (a[kAXChildrenAttribute] as? [AXUIElement]) ?? [])
        }
        return nil
    }

    /// The page a landing is in, as browse mode takes it: the outermost web area above it, so a frame inside a page is
    /// part of that page (BrowseModeHandler.document(for:ancestors:)), looked for all the way up to the window. It
    /// looked twelve levels up and took the nearest, so a landing deep in a page counted as outside it, and one in a
    /// frame got a document of its own (a review, 8 Nov 2026). Two questions a level, 256 levels at most.
    package static func outermostWebArea(_ target: AXUIElement) -> AXUIElement? {
        var outermost: AXUIElement?
        var element: AXUIElement? = target
        var levels = 0
        while let current = element, levels < 256 {
            let role = current.role
            if role == "AXWindow" { break }
            if role == "AXApplication" { break }
            if role == "AXWebArea" { outermost = current }
            element = current.element(kAXParentAttribute)
            levels += 1
        }
        return outermost
    }

    /// Where the keys type: TurnOver's focus goes to such a place only with the keyboard, by the app's own focus
    /// event, so what is read and where typing goes stay together (a review, 8 Nov 2026).
    private static func takesTyping(_ e: AXUIElement) -> Bool {
        ["AXTextField", "AXTextArea", "AXComboBox"].contains(e.role)
    }

    /// Whether the app's keyboard focus is on the element.
    private static func hasKeyboard(_ e: AXUIElement) -> Bool {
        (e.attr(kAXFocusedAttribute) as? Bool) == true
    }

    /// After landing, TurnOver's own focus goes where the cursor went (8 Nov 2026: "it's reading where I
    /// should be going but not actually moving the TurnOver focus there"; the arrows and the app modules' commands
    /// follow TurnOver's focus object, not the review cursor, so Podcasts' Down Arrow went on through the sidebar).
    /// Inside a page that isn't being written in, the focus is the page's document, read from the landed line (Mail
    /// accepts a keyboard focus request on its body and leaves its keys in the list, so this is the only way in);
    /// anywhere else, the landed item itself, quietly, since the cursor has just said it.
    private func moveReading(to target: AXUIElement, in web: AXUIElement?, keyboardAlreadyThere: Bool = false) {
        if let web, EditableWebArea.isEditable(web) {
            // A page being written in (Mail's compose window, a web editor): TurnOver's focus isn't moved here, so it stays
            // with the keyboard; the reading moved and the typing didn't (a review, 8 Nov 2026). Where the keyboard
            // follows the cursor onto a control in the page (follow, in land), the app's own focus event brings
            // TurnOver's focus with it. A field the keyboard is on already gets no event, so it goes on below (Codex).
            if !keyboardAlreadyThere {
                Log.io("review: the landing is in a page being written in; TurnOver's focus goes there only with the keyboard")
                return
            }
        } else if let web {
            // Browse mode's own document for the page, by its own rules: the outermost web area, and a page it can
            // read. Made here directly, a landing in a frame got a document of its own (a review, 8 Nov 2026).
            let page = ObjectFactory.make(web)
            let pageAncestors = page.ancestors
            if let d = BrowseModeHandler.shared.document(for: page, ancestors: pageAncestors) {
                let entered = API.focusTreeInterceptor.map { $0.webArea.isSame(d.webArea) } ?? false
                if !entered {
                    API.setFocusObject(page, ancestors: pageAncestors, interceptor: d)
                    Log.io("review: the reading goes into the page round the landing")
                }
                if d.passThrough { d.setPassThrough(false, announce: true) }
                if d.buffer.lines.isEmpty { d.buffer.build() }
                if let o = d.buffer.offset(of: target) { d.position = o }
                return
            }
            // A page browse mode reads, whose document didn't answer just now (its liveness check is a fresh question):
            // the reading stays where it is and the review cursor shows the landing. Taken as a plain element, browse
            // mode was left (Codex, 8 Nov 2026).
            if BrowseModeHandler.shared.supports(page) {
                Log.io("review: the page's document didn't answer; the reading stays where it is")
                return
            }
            // A page browse mode can't read: the landing is taken like any other element, below.
        }
        // Somewhere the keys type: TurnOver's focus goes there with the keyboard (see takesTyping). When the keyboard
        // is there already, no focus event will come, so it is put there now.
        if Self.takesTyping(target), !keyboardAlreadyThere {
            Log.io("review: the landing is a place to type; TurnOver's focus goes there only with the keyboard")
            return
        }
        if let f = API.focusObject?.element, f.isSame(target) { return }
        let obj = ObjectFactory.make(target)
        API.setFocusObject(obj, ancestors: obj.ancestors)
        Log.io("review: the reading goes to the \(target.role) landed on\(API.focusTreeInterceptor == nil ? "" : ", out of the page")")
    }

    /// The last split-view jump: the pane left and the pane landed in.
    private static var lastJump: (from: AXUIElement, to: AXUIElement)?
    /// Where VO-J lands inside a pane or a linked container: a list's selected row, else the first part's first item;
    /// a control or a text is itself.
    private static func landingPlace(in e: AXUIElement) -> AXUIElement {
        func named(_ x: AXUIElement) -> Bool {
            [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute].contains { !(x.string($0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        if let row = e.elements(kAXSelectedRowsAttribute).first { return row }
        let readable: Set<String> = ["AXStaticText", "AXHeading", "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
                                     "AXTextField", "AXTextArea", "AXComboBox", "AXSlider", "AXRow", "AXCell", "AXImage", "AXMenuItem", "AXTab", "AXDisclosureTriangle"]
        if readable.contains(e.role) { return e }
        let spots = VoiceOverKeysPlugin.windowSpots(of: e)
        if let row = spots.lazy.compactMap({ $0.elements(kAXSelectedRowsAttribute).first }).first { return row }
        // Down from the pane itself to the first thing that reads: through lists (their selected row, else the first)
        // and nameless wrappers (Mail's message was "Email from Anthropic, grouping, 18 items"; TV's content a list of
        // lists of groups, so VO-J said "list" and then "grouping", 8 Nov 2026), eight levels at most. Among a wrapper's
        // first few items: the first that reads and isn't tiny (a paging chevron, 28 by 52 points), else the biggest
        // container (a banner's text sits in a group beside the groups of its buttons and chevrons). A named wrapper
        // (a landmark, "Post header") is gone into like any other and is the landing only when nothing in it reads.
        func area(_ x: AXUIElement) -> CGFloat { TurnOverObject.frame(x).map { $0.width * $0.height } ?? 0 }
        var item = e; var holder = e; var depth = 0
        while depth < 8, !readable.contains(item.role), !outOfJumpTime() {
            if ["AXTable", "AXOutline", "AXList"].contains(item.role), let row = item.elements(kAXSelectedRowsAttribute).first ?? item.elements(kAXRowsAttribute).first {
                holder = item; item = row; depth += 1; continue
            }
            let grouped = groupItems(item, stoppingWhen: { Self.outOfJumpTime() })
            let kids = grouped.isEmpty ? item.elements(kAXChildrenAttribute) : grouped
            // A candidate: not a scroll bar or a splitter, and either named or holding something.
            func qualifies(_ x: AXUIElement) -> Bool {
                if ["AXScrollBar", "AXSplitter"].contains(x.role) { return false }
                if named(x) { return true }
                return !x.elements(kAXChildrenAttribute).isEmpty
            }
            // Lazily, so only children up to the sixth that qualifies are asked about, and none once the press is out
            // of time (a review and Codex, 8 Nov 2026).
            let inTime = kids.lazy.prefix(while: { _ in !Self.outOfJumpTime() })
            let candidates = Array(inTime.filter(qualifies).prefix(6))
            let next = candidates.first(where: { readable.contains($0.role) && area($0) >= 1500 })
                ?? candidates.filter({ !readable.contains($0.role) }).max(by: { area($0) < area($1) })
                ?? candidates.first ?? kids.first
            guard let next else { break }
            holder = item; item = next; depth += 1
        }
        // A message that opens with its sender's logo (a link or a picture) is landed on at its first words instead
        // (Mail: "Claude, link", then the text, 8 Nov 2026); the logo stays a Left arrow away.
        if ["AXImage", "AXLink"].contains(item.role) {
            let items = groupItems(holder, stoppingWhen: { Self.outOfJumpTime() }).prefix(8)
            if let text = items.first(where: { ["AXStaticText", "AXHeading"].contains($0.role) && named($0) }) { return text }
        }
        return item
    }

    /// After landing: the keyboard goes as near the landed item as it can, so the arrows and Tab carry on from there
    /// rather than from the sidebar left behind (TV, 8 Nov 2026: Tab had to be pressed to get across). The item itself
    /// if it takes focus; else the first thing round it that does, in its own cell or the cells beside it; else an
    /// ancestor, six levels at most. Inside a page the reading goes in by moveReading instead, and the keyboard stays.
    private func focusNear(_ target: AXUIElement, within region: AXUIElement? = nil, inPage: Bool) {
        guard config.general.cursorMovesFocus else { return }
        // Inside a page, the reading went in by moveReading and the keyboard stays. The page used to be looked for only
        // twelve levels up, so deep in a page the keyboard was moved too (a review, 8 Nov 2026).
        if inPage { return }
        let bounds = region.flatMap { TurnOverObject.frame($0) }
        func inside(_ e: AXUIElement) -> Bool {
            guard let b = bounds, let f = TurnOverObject.frame(e) else { return true }
            return b.insetBy(dx: -2, dy: -2).contains(CGPoint(x: f.midX, y: f.midY))
        }
        func takesFocus(_ e: AXUIElement) -> Bool {
            var settable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(e, kAXFocusedAttribute as CFString, &settable) == .success && settable.boolValue
                && !["AXWindow", "AXScrollArea", "AXSplitGroup", "AXStaticText", "AXImage", "AXHeading", "AXScrollBar", "AXSplitter", "AXValueIndicator", "AXGenericElement"].contains(e.role)   // a scroll bar takes focus and is no use with it (Music, 8 Nov 2026)
        }
        var found: AXUIElement?
        if takesFocus(target) { found = target }
        else {
            // Round the item: its parent's subtree, a little way down, but never above the pane or spot landed in. Taken
            // by position alone, something lying over another part (Safari's app banner over the top of the page) had
            // that part's buttons inside its frame, and the keyboard went into the page under it (9 Nov 2026).
            var root = target.element(kAXParentAttribute)?.element(kAXParentAttribute) ?? target.element(kAXParentAttribute) ?? target
            if let region, !Self.isWithin(root, region, from: target) { root = region }
            var queue = [root]; var seen = 0
            while !queue.isEmpty, seen < 80, found == nil, !Self.outOfJumpTime() {
                let e = queue.removeFirst(); seen += 1
                if !e.isSame(root), takesFocus(e), inside(e) { found = e; break }
                queue.append(contentsOf: e.elements(kAXChildrenAttribute))
            }
            // Else an ancestor that takes focus, six levels at most, and none above the pane or spot landed in.
            var up: AXUIElement? = region.map { target.isSame($0) } == true ? nil : target.element(kAXParentAttribute)
            var h = 0
            while found == nil, let y = up, h < 6, !Self.outOfJumpTime() {
                if takesFocus(y), inside(y) { found = y }
                if let region, y.isSame(region) { break }
                up = y.element(kAXParentAttribute)
                h += 1
            }
        }
        guard let f = found, (f.attr(kAXFocusedAttribute) as? Bool) != true else { return }
        let r = f.set(kAXFocusedAttribute, kCFBooleanTrue)
        if r == .success { followed = (f, Date()) }
        Log.io("review: the keyboard put on the \(f.role) near the landing → \(r.rawValue)")
    }

    /// VO-Return: select the item: a row in its list, or a menu item.
    public func selectItem() {
        guard let cur = liveCursor() else { return }
        if cur.role == "AXRow", let list = cur.element(kAXParentAttribute) {
            let r = list.set(kAXSelectedRowsAttribute, [cur] as CFArray)
            Log.io("review: select row → \(r.rawValue)")
            if r == .success { Speech.speakMessage(String(localized: "selected", comment: "Spoken message")) } else { activate() }
            return
        }
        activate()
    }

    /// VO-Backslash: open or close the disclosure triangle (a row's, or the one in the item).
    public func toggleDisclosure() {
        guard let cur = liveCursor() else { return }
        if let open = cur.attr("AXDisclosing") as? Bool {
            let r = cur.set("AXDisclosing", (!open) as CFBoolean)
            Speech.speakMessage(r == .success ? (open ? State.collapsed.displayString : State.expanded.displayString) : String(localized: "cannot open or close it", comment: "Spoken message"))
            return
        }
        if let tri = cur.role == "AXDisclosureTriangle" ? cur : Self.firstDescendant(of: cur, role: "AXDisclosureTriangle") {
            _ = AXUIElementPerformAction(tri, kAXPressAction as CFString)
            return
        }
        Speech.speakMessage(String(localized: "no disclosure triangle", comment: "Spoken message"))
    }

    static func firstDescendant(of e: AXUIElement, role: String, depth: Int = 3) -> AXUIElement? {
        for c in e.elements(kAXChildrenAttribute) {
            if c.role == role { return c }
            if depth > 1, let f = firstDescendant(of: c, role: role, depth: depth - 1) { return f }
        }
        return nil
    }

    /// VO-Shift-Space: a mouse click on the item (twice: a double click), where the item really is, the pointer put
    /// back after.
    public func click(double: Bool) {
        let nothing = { Speech.speakMessage(String(localized: "nothing to click", comment: "Spoken message")) }
        guard let cur = liveCursor(otherwise: nothing) else { return }
        guard let f = TurnOverObject.frame(cur), f.width > 1, f.height > 1 else { nothing(); return }
        let p = CGPoint(x: f.midX, y: f.midY)
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, let h = hit {
            var x: AXUIElement? = h; var hops = 0; var inside = false
            while let y = x, hops < 8 { if CFEqual(y, cur) { inside = true; break }; x = y.element(kAXParentAttribute); hops += 1 }
            if !inside { Speech.speakMessage(String(localized: "something else is over it; not clicked", comment: "Spoken message")); return }
        }
        let back = CGEvent(source: nil)?.location
        Mouse.click(at: p, button: .left, count: double ? 2 : 1)
        if let b = back { Mouse.move(to: b) }
        Tones.mouseClick()
    }

    /// VO-Shift-H: the item's help tag.
    public func readHelp() {
        guard let cur = liveCursor() else { return }
        let h = (cur.string(kAXHelpAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        Speech.speakMessage(h.isEmpty ? String(localized: "no help tag", comment: "An item with no help tag") : h)
    }

    /// VO-Shift-U: a link's address.
    public func readURL() {
        guard let cur = liveCursor() else { return }
        var x: AXUIElement? = cur; var hops = 0
        while let y = x, hops < 4 {
            if let u = y.attr(kAXURLAttribute) { Speech.speakPrivate((u as? URL)?.absoluteString ?? "\(u)"); return }
            x = y.element(kAXParentAttribute); hops += 1
        }
        Speech.speakMessage(String(localized: "not a link", comment: "Spoken message"))
    }

    /// VO-Shift-W: everything in the window, read through without moving.
    public func readWindow() {
        guard let w = resolve({ window(of: $0) }, otherwise: {})?.1 else { return }
        let parts = Self.groupItems(w).prefix(80).map { Self.words($0) }.filter { !$0.isEmpty }
        Speech.speakText(([w.string(kAXTitleAttribute) ?? ""] + parts).filter { !$0.isEmpty }.joined(separator: ". "))
    }

    /// VO-Command-Space: the item's actions, to choose from.
    public func actionsMenu() {
        guard let cur = liveCursor() else { return }
        var names: CFArray?
        AXUIElementCopyActionNames(cur, &names)
        let acts = ((names as? [String]) ?? []).filter { !$0.hasPrefix("AXScroll") && $0 != "AXShowDefaultUI" && $0 != "AXShowAlternateUI" }
        guard !acts.isEmpty else { Speech.speakMessage(String(localized: "no actions", comment: "Spoken message")); return }
        let items = acts.map { a -> MenuItem in
            var desc: CFString?
            AXUIElementCopyActionDescription(cur, a as CFString, &desc)
            let custom = a.components(separatedBy: "\n").first { $0.hasPrefix("Name:") }.map { String($0.dropFirst(5)) }
            let title = custom ?? ((desc as String?).flatMap { $0.isEmpty ? nil : $0 } ?? a.replacingOccurrences(of: "AX", with: ""))
            return MenuItem(verbatim: title, .action { _ = AXUIElementPerformAction(cur, a as CFString) })
        }
        TurnOverMenu.shared.openList("Actions", items: items)
    }

    /// The window the cursor is in, for the window chooser (VO-F2-F2).
    public var cursorWindow: AXUIElement? { element.flatMap { window(of: $0) } }

    /// The text a plugin label took the item's name from: stepping onto it would say the name twice.
    private var labelSource: AXUIElement?

    /// Puts the review cursor on an element and reads it (VoiceOver's moves to a place: the desktop, a scroll bar).
    public func moveTo(_ e: AXUIElement) { land(on: e) }

    /// What the mouse pointer is over, said. The keyboard focus never follows (a sweep of the pointer across a window
    /// must not move where typing goes); the review cursor goes there when the item is in the app in front. What is said is private: text on
    /// the screen (a message) is not kept in the speech history, and goes only to a voice that may hear it.
    package func hover(_ reading: PointerReading, movingCursor: Bool = true) {
        // `movingCursor` false: an item of an app behind the one in front, said and no more (PointerCursor).
        if movingCursor {
            landedByStep = false
            current = reading.element
            currentPid = reading.element.pid
            // (No label source: finding it asks the profile store about the element, which is for the keyboard path.)
            labelSource = nil
        }
        Speech.asRedactedAnnouncement { Speech.speakItem(reading.text, processed: true) }
    }

    /// Puts the review cursor on an element without a word: what already said it (a dialog's Tab) keeps the two
    /// cursors together, so VO-Space presses what Tab reached.
    public func place(_ e: AXUIElement) {
        current = e
        currentPid = e.pid
        remember(e)
    }

    private func land(on e: AXUIElement, followFocus: Bool = true) {
        landedByStep = false
        current = e
        currentPid = e.pid
        labelSource = ProfileStore.shared.labelDetail(for: e, pid: e.pid)?.source
        remember(e)
        report(e)
        if followFocus { follow(e) }
    }

    /// For tests: what each property of the navigator object says.
    public func debugCurrent() -> String {
        guard let e = element else { return "none" }
        let o = ObjectFactory.make(e)
        return "role \(e.role) name=\(o.name.prefix(40)) value=\(o.value?.prefix(40) ?? "nil") description=\(o.description?.prefix(40) ?? "nil") roleText=\(o.roleText ?? "nil") shortcut=\(o.keyboardShortcut ?? "nil") class=\(type(of: o))"
    }

    public func reportCurrent() {
        guard let e = liveCursor(otherwise: { Speech.speakMessage(String(localized: "nothing to review", comment: "Spoken message")) }) else { return }
        report(e)
    }

    private func report(_ e: AXUIElement) {
        let obj = ObjectFactory.make(e)
        // (A text with its words only in its description, as Catalyst apps have, is said as other items are.)
        if e.role == "AXStaticText", let v = e.string(kAXValueAttribute), !v.isEmpty {
            Speech.speakItem(v, processed: true)
            return
        }
        var parts = Speech.objectPropertiesSpeech(obj, reason: .query)
        // A group, the VoiceOver way: what it holds ("tool bar, 6 items"), and how to go in.
        if config.general.movesByGroups, Self.isGroup(e), !["AXTable", "AXOutline", "AXList", "AXWebArea"].contains(e.role) {
            parts.append(Phrases.items(Self.groupItems(e).count))
            Speech.speakItem(parts.joined(separator: ", "))
            Hints.schedule(String(localized: "VO Shift Down goes in.", comment: "Spoken message"))
            return
        }
        // (Not a value that only repeats the name: the App Store's headings carry their title as both, "Discover, heading, Discover".)
        if obj.hasNavigableText, let v = e.string(kAXValueAttribute), !v.isEmpty, e.string(kAXSubroleAttribute) != "AXSecureTextField",
           !parts.contains(where: { $0.trimmingCharacters(in: .whitespaces) == v.trimmingCharacters(in: .whitespaces) }) { parts.append(v) }
        if parts.isEmpty { parts = [obj.role.displayString] }
        if parts.joined().trimmingCharacters(in: .whitespaces).isEmpty { Log.io("review: nothing to say for \(e.role) \(e.string(kAXSubroleAttribute) ?? "")") }
        Speech.speakItem(parts.joined(separator: ", "))
    }

    /// Activate the navigator object: press it, or put the keyboard focus in it when it is for typing.
    public func activate() {
        guard let e = liveCursor() else { return }
        let role = e.role
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { moveFocusHere(); return }
        var acts: CFArray?
        AXUIElementCopyActionNames(e, &acts)
        let actions = (acts as? [String]) ?? []
        if actions.contains("AXPress") {
            // A button that opens a modal panel answers only when the panel closes: the press waited the whole two
            // seconds for an answer that could not come, silent, and the panel was already open (NS Port Builder's
            // "Choose…", 37 presses on 30 Nov 2026). The press is delivered whether or not its answer is waited for.
            let asked = Date()
            AXUIElementSetMessagingTimeout(e, 0.4)
            let r = AXUIElementPerformAction(e, kAXPressAction as CFString)
            AXUIElementSetMessagingTimeout(e, 0)
            let unanswered = r == .cannotComplete && Date().timeIntervalSince(asked) > 0.35
            if r == .success || unanswered { Tones.press() }
            Log.io("review: press \(role) → \(r.rawValue)\(unanswered ? " (no answer within 0.4 s; the press was sent)" : "")")
            SystemPrompts.checkPress(of: e, name: ObjectFactory.make(e).name)
            // Something that opens and closes by its own actions (WhatsApp's "More" heading has Expand or Collapse,
            // 7 Oct 2026): say which it is now.
            let folds = { (a: [String]) -> String? in
                if a.contains(where: { $0.hasSuffix("Collapse") }) { return State.expanded.displayString }
                if a.contains(where: { $0.hasSuffix("Expand") }) { return State.collapsed.displayString }
                return nil
            }
            if let before = folds(actions) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    var now: CFArray?
                    AXUIElementCopyActionNames(e, &now)
                    if let after = folds((now as? [String]) ?? []), after != before { Speech.speakMessage(after) }
                }
            }
            // A toggle or a value: say what it is now.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, let cur = self.element, cur.isSame(e), ["AXCheckBox", "AXRadioButton"].contains(role) else { return }
                self.report(cur)
            }
        } else if actions.contains("AXConfirm") {
            _ = AXUIElementPerformAction(e, kAXConfirmAction as CFString)
        } else {
            moveFocusHere()
        }
    }

    /// NVDA: move focus to the navigator object.
    public func moveFocusHere() {
        guard let e = liveCursor() else { return }
        let r = e.set(kAXFocusedAttribute, kCFBooleanTrue)
        Log.io("review: focus to \(e.role) → \(r.rawValue)")
        if r != .success { Speech.speakMessage(String(localized: "cannot take the focus", comment: "Spoken message")) }
        AXHandler.shared.refocus(pid: e.pid)
    }

    /// NVDA: move the navigator object to the focus.
    public func toFocus() {
        current = nil
        reportCurrent()
    }
}
