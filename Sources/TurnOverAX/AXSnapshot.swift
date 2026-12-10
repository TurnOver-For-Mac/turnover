// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices

/// Immutable values captured on an AX worker. No untyped Foundation containers cross the worker boundary.
public indirect enum AXSnapshotValue: Sendable {
    case string(String), number(Double), bool(Bool), element(AXUIElement), array([AXSnapshotValue])
    case attributedString(String), url(URL), date(Date), point(CGPoint), size(CGSize), rect(CGRect), range(CFRange)

    public init?(_ value: CFTypeRef) {
        if CFGetTypeID(value) == AXUIElementGetTypeID() { self = .element(value as! AXUIElement) }
        else if CFGetTypeID(value) == CFBooleanGetTypeID() { self = .bool((value as! NSNumber).boolValue) }
        else if let s = value as? String { self = .string(s) }
        else if let n = value as? NSNumber { self = .number(n.doubleValue) }
        else if let s = value as? NSAttributedString { self = .attributedString(s.string) }
        else if let u = value as? URL { self = .url(u) }
        else if let d = value as? Date { self = .date(d) }
        else if let a = value as? [AnyObject] { self = .array(a.compactMap { AXSnapshotValue($0) }) }
        else if CFGetTypeID(value) == AXValueGetTypeID() {
            let v = value as! AXValue
            switch AXValueGetType(v) {
            case .cgPoint: var p = CGPoint.zero; guard AXValueGetValue(v, .cgPoint, &p) else { return nil }; self = .point(p)
            case .cgSize: var s = CGSize.zero; guard AXValueGetValue(v, .cgSize, &s) else { return nil }; self = .size(s)
            case .cgRect: var r = CGRect.zero; guard AXValueGetValue(v, .cgRect, &r) else { return nil }; self = .rect(r)
            case .cfRange: var r = CFRange(); guard AXValueGetValue(v, .cfRange, &r) else { return nil }; self = .range(r)
            default: return nil
            }
        } else { return nil }
    }

    public var value: CFTypeRef {
        switch self {
        case .string(let s): return s as CFString
        case .number(let n): return NSNumber(value: n)
        case .bool(let b): return b ? kCFBooleanTrue : kCFBooleanFalse
        case .element(let e): return e
        case .array(let a): return a.map(\.value) as CFArray
        case .attributedString(let s): return NSAttributedString(string: s)
        case .url(let u): return u as CFURL
        case .date(let d): return d as CFDate
        case .point(var p): return AXValueCreate(.cgPoint, &p)!
        case .size(var s): return AXValueCreate(.cgSize, &s)!
        case .rect(var r): return AXValueCreate(.cgRect, &r)!
        case .range(var r): return AXValueCreate(.cfRange, &r)!
        }
    }
}

public struct AXSnapshot: Sendable {
    public struct Node: Sendable {
        public let attributes: [String: AXSnapshotValue]
        public let actions: [String]
        public let settable: [String: Bool]
        /// Collected with the short list only (`AXSnapshot.plainNames`): a page's plain text or plain group. Anything
        /// else asked of it reads as absent, and is counted (`takeMissed`), so a rule that comes to need more shows.
        public let isPlain: Bool
        /// Collected with the short list and `AXSnapshot.lightNames`, and no action names (4 Dec 2026): a page's link,
        /// heading, picture, list, button or landmark group. Anything else asked of it reads as absent and is counted.
        public let isLight: Bool
        public init(attributes: [String: AXSnapshotValue], actions: [String] = [], settable: [String: Bool] = [:], isPlain: Bool = false, isLight: Bool = false) {
            self.attributes = attributes; self.actions = actions; self.settable = settable; self.isPlain = isPlain; self.isLight = isLight
        }
    }
    public let nodes: [ElementKey: Node]
    public init(nodes: [ElementKey: Node]) { self.nodes = nodes }
    /// This snapshot with another's elements added (a page read on: the rest of it, collected later); where both have
    /// an element, the later one's.
    public func merging(_ later: AXSnapshot) -> AXSnapshot { AXSnapshot(nodes: nodes.merging(later.nodes) { _, new in new }) }

    /// Synchronous, thread-local interpretation, never held across await. Absent attributes stay absent: a
    /// presentation rule cannot accidentally make a live provider call while the keyboard is waiting on main.
    public func with<Value>(_ body: () throws -> Value) rethrows -> Value {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[Self.key]
        dictionary[Self.key] = Scope(self)
        defer { if let previous { dictionary[Self.key] = previous } else { dictionary.removeObject(forKey: Self.key) } }
        return try AXReadScope.with(while: { false }, body)
    }

    private final class Scope {
        let snapshot: AXSnapshot
        init(_ snapshot: AXSnapshot) { self.snapshot = snapshot }
    }
    private static let key = "com.turnover.ax.snapshot"
    static var current: AXSnapshot? { (Thread.current.threadDictionary[key] as? Scope)?.snapshot }
    /// Inside a snapshot scope, whether the element was collected.
    public static func holds(_ element: AXUIElement) -> Bool {
        guard let current else { return true }
        return current.nodes[ElementKey(element)] != nil
    }
    /// What is collected of a page's plain texts and plain groups, which are most of a page: what reading a page asks
    /// of them (role, subrole, children, value, title, role description: turnover-coretest --page-needs on Safari and
    /// Claude pages, 10 Nov 2026) and what other rules might (labels, identifiers, state, place). One batched question,
    /// where every attribute an element has, with its names and its actions, was four questions and five times the
    /// time (0.26 ms against 0.05 in Safari), and took a page of 2,900 elements past the two-second limit.
    public static let plainNames: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXRoleDescriptionAttribute, kAXParentAttribute, kAXWindowAttribute, kAXTitleUIElementAttribute, kAXHelpAttribute,
        kAXIdentifierAttribute, "AXDOMIdentifier", "AXDOMClassList", "AXARIALive", "AXLanguage", "AXBlockQuoteLevel",
        kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute, "AXExpanded", "AXElementBusy", kAXURLAttribute,
        kAXPositionAttribute, kAXSizeAttribute, "AXEditableAncestor", kAXIndexAttribute, "AXRowIndexRange",
        "AXColumnIndexRange", "AXRowSpan", "AXColSpan"]
    private static let plainSet = Set(plainNames)
    /// A page's text, its groups with no subrole, its list items, and a table's rows, columns and cells: read with
    /// `plainNames` alone. Browse mode, its text ranges and its tables ask nothing else of these by name (every
    /// attribute they read is in the list; checked in the source, 10 Nov 2026). Lists, tables, headings, links,
    /// landmarks, pictures and every control are read in full.
    public static func isPlain(role: String, subrole: String?) -> Bool {
        switch role {
        case "AXStaticText", "AXCell", "AXRow", "AXColumn": return true
        case "AXGroup": return (subrole ?? "").isEmpty || subrole == "AXListItem"
        default: return false
        }
    }

    /// The second list (4 Dec 2026): what reading a page asks of a link, heading, picture, list, button or landmark group
    /// beyond `plainNames`: the value (a heading's level, a button's state, kept out of the first question so that no
    /// password value is asked for before the role is known), and what the page's controls are presented by:
    /// `TurnOverObject` reads required, modal, invalid, a menu mark, a shortcut, a value description, a range, a
    /// placeholder and the disclosure level of the button it is made for (ObjectFactory.make, objectPropertiesSpeech,
    /// read in the source, 4 Dec 2026); WebBuffer.visit asks a link, heading, picture or landmark nothing beyond
    /// `plainNames` and the value (the same source reading). A test builds a page of all six kinds and finds nothing
    /// asked that was not collected. NOT measured on a live page: Safari had no page to read when this was written,
    /// so `turnover-coretest --page-needs` is still to be run on one; any name missing from here shows in the log
    /// as "name of role". No action names: nothing that runs while a page is built asks them of these roles (the
    /// callers are plugin profiles, which keep the full path, object navigation and the Item Chooser, which read
    /// live, and the click on text, which reads its chain live); a rule that comes to ask shows as "actions of role".
    /// AXARIARole: the Claude app's module asks it of a page's landmark (ClaudeAppModule, review of 4 Dec 2026).
    public static let lightNames: [String] = [kAXValueAttribute, "AXARIARole", "AXRequired", kAXModalAttribute, "AXInvalid", "AXMenuItemMarkChar", "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXValueDescription", kAXMinValueAttribute, kAXMaxValueAttribute, "AXPlaceholderValue", "AXDisclosing", "AXDisclosureLevel"]
    private static let lightSet = Set(plainNames + lightNames)
    /// A page's links, headings, pictures, lists, buttons and landmark groups (a group with a subrole other than a list
    /// item): read with `plainNames` and `lightNames`, and no action names. Never a text entry, never a secure field, never
    /// the web area, and no table or table header (the table code asks for rows and columns, which were not shown to be
    /// satisfied). Everything else is read in full.
    public static func isLight(role: String, subrole: String?) -> Bool {
        if subrole == "AXSecureTextField" { return false }
        switch role {
        case "AXLink", "AXHeading", "AXImage", "AXList", "AXButton": return true
        case "AXGroup": return !(subrole ?? "").isEmpty && subrole != "AXListItem"
        default: return false
        }
    }

    private static let missedLock = NSLock()
    // Swift cannot express static NSLock ownership. Every read and write of `missed` holds `missedLock`.
    nonisolated(unsafe) private static var missed: [String: Int] = [:]
    /// Attributes asked of plain elements that were not collected, by name, since the last call: for the log. A light
    /// element's are "name of role" (roles and names only, never text), and so are its action names ("actions") and settability ("settable name").
    public static func takeMissed() -> [String: Int] {
        missedLock.lock(); defer { missedLock.unlock() }
        let out = missed; missed = [:]
        return out
    }

    private static func role(of node: Node) -> String {
        if case .string(let r)? = node.attributes[kAXRoleAttribute] { return r }
        return "?"
    }
    private static func noteMissed(_ key: String) {
        missedLock.lock(); missed[key, default: 0] += 1; missedLock.unlock()
    }
    /// Action names or settability asked of a light element, which has neither collected: counted like a name.
    static func noteMissedLight(_ what: String, of element: AXUIElement) {
        guard let node = current?.nodes[ElementKey(element)], node.isLight else { return }
        noteMissed("\(what) of \(role(of: node))")
    }

    func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        let node = nodes[ElementKey(element)]
        if let node, node.isPlain, !Self.plainSet.contains(name) {
            Self.missedLock.lock(); Self.missed[name, default: 0] += 1; Self.missedLock.unlock()
        } else if let node, node.isLight, !Self.lightSet.contains(name) {
            Self.noteMissed("\(name) of \(Self.role(of: node))")
        }
        if let tally = Thread.current.threadDictionary[Self.tallyKey] as? Tally, let node {
            var role = "?"
            if case .string(let r)? = node.attributes[kAXRoleAttribute] { role = r }
            tally.asked[role, default: [:]][name, default: 0] += 1
        }
        return node?.attributes[name]?.value
    }

    // MARK: Counting, for the probes
    private static let tallyKey = "com.turnover.ax.snapshot-tally"
    private final class Tally { var asked: [String: [String: Int]] = [:] }
    /// What is asked of a snapshot's elements on this thread inside `body`: by the element's role, each attribute
    /// name and how often. For measuring what reading a page really needs of each kind of element.
    public static func counting<Value>(_ body: () throws -> Value) rethrows -> (value: Value, asked: [String: [String: Int]]) {
        let dictionary = Thread.current.threadDictionary
        let tally = Tally()
        dictionary[tallyKey] = tally
        defer { dictionary.removeObject(forKey: tallyKey) }
        let value = try body()
        return (value, tally.asked)
    }
}
