// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

extension BrowseModeDocument {
    // 11 Dec 2026: the worker finishes all AX reads and restores each handle's timeout before returning.
    // The receiving snapshot only retains the document for identity comparison using TurnOverAX's Sendable handle.
    nonisolated public enum KeyboardFocus: Sendable {
        case document(AXUIElement)
        case editable
        case other
    }

    nonisolated private static let documentRoles: Set<String> = ["AXWebArea", "AXDocument", "AXPDFDocument"]

    // 10 Dec 2026, the CoExist audit review: nil means AX could not establish the focus, including during navigation.
    nonisolated public static func focusedBrowseDocument(in application: AXUIElement, deadline: DispatchTime) -> KeyboardFocus? {
        // 11 Dec 2026: one missing Safari reply must not spend the entire ancestry walk's budget.
        let perCallLimit: Float = 0.25
        let names = [kAXFrontmostAttribute, kAXFocusedUIElementAttribute]
        guard let app = beforeDeadline(application, deadline, perCallLimit: perCallLimit, { application.attributesResult(names) }),
              app.isAligned, app.attributes[kAXFrontmostAttribute]?.value as? Bool == true,
              let focus = app.attributes[kAXFocusedUIElementAttribute] else { return nil }
        // 11 Dec 2026: Safari reports no keyboard focus while VoiceOver's cursor reads a page.
        // With nowhere for typing to go, a single document in the focused window can enable browse keys.
        if focus.error == .noValue || focus.status == .batchNull {
            return browseDocumentInFocusedWindow(of: application, deadline: deadline, perCallLimit: perCallLimit)
        }
        guard let focusedElement = focus.value, CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else { return nil }
        var element = focusedElement as! AXUIElement
        var document: AXUIElement?
        let nodeNames = [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute, "AXEditable", "AXEditableAncestor",
                         "AXContainsProtectedContent", "AXProtectedContent"]
        for depth in 0..<64 {
            guard let node = beforeDeadline(element, deadline, perCallLimit: perCallLimit, { element.attributesResult(nodeNames) }),
                  node.isAligned, let role = node.attributes[kAXRoleAttribute]?.value as? String else { return nil }
            // 11 Dec 2026: an unresolved role or a protected editor must never enable Windows typing shortcuts.
            guard !role.isEmpty, role != "AXUnknown",
                  let subrole = node.attributes[kAXSubroleAttribute],
                  let protected = node.attributes["AXContainsProtectedContent"],
                  let protectedContent = node.attributes["AXProtectedContent"] else { return nil }
            if subrole.value as? String == kAXSecureTextFieldSubrole || protected.value as? Bool == true ||
                protectedContent.value as? Bool == true { return .editable }
            guard missing(subrole) || subrole.value is String, missing(protected) || protected.value as? Bool == false,
                  missing(protectedContent) || protectedContent.value as? Bool == false else { return nil }
            if role == "AXWindow" || role == "AXApplication" {
                guard depth > 0 else { return nil }
                return document.map(KeyboardFocus.document) ?? .other
            }
            if ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"].contains(role) {
                return .editable
            }
            guard let editable = node.attributes["AXEditable"], let ancestor = node.attributes["AXEditableAncestor"] else { return nil }
            if editable.value as? Bool == true { return .editable }
            if let value = ancestor.value, CFGetTypeID(value) == AXUIElementGetTypeID() { return .editable }
            guard editable.value as? Bool == false || missing(editable), missing(ancestor) else { return nil }
            if depth == 0 {
                guard let settable = beforeDeadline(element, deadline, perCallLimit: perCallLimit, {
                    element.attributeSettableResult(kAXValueAttribute)
                }) else { return nil }
                if settable.value == true { return .editable }
                guard settable.value == false || missing(settable) else { return nil }
            }
            if document == nil, documentRoles.contains(role) { document = element }
            guard let parent = node.attributes[kAXParentAttribute] else { return nil }
            if missing(parent) { return document.map(KeyboardFocus.document) }
            guard let value = parent.value, CFGetTypeID(value) == AXUIElementGetTypeID(), !CFEqual(value, element) else { return nil }
            element = value as! AXUIElement
        }
        return nil
    }

    nonisolated private static func browseDocumentInFocusedWindow(of application: AXUIElement, deadline: DispatchTime,
                                                                 perCallLimit: Float) -> KeyboardFocus? {
        guard let reply = beforeDeadline(application, deadline, perCallLimit: perCallLimit, {
            application.attributeResult(kAXFocusedWindowAttribute)
        }), let window = reply.value, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }

        let containerRoles: Set<String> = ["AXSplitGroup", "AXTabGroup", "AXGroup", "AXScrollArea", "AXLayoutArea"]
        let maxDepth = 8
        let maxElements = 200
        var pending: [(element: AXUIElement, depth: Int)] = [(window as! AXUIElement, 0)]
        var next = 0
        var document: AXUIElement?
        while next < pending.count {
            let (element, depth) = pending[next]
            next += 1
            guard let reply = beforeDeadline(element, deadline, perCallLimit: perCallLimit, {
                element.attributeResult(kAXRoleAttribute)
            }), let role = reply.value as? String, !role.isEmpty else { return nil }
            guard depth > 0 || role == kAXWindowRole else { return nil }
            if documentRoles.contains(role) {
                if let document, !CFEqual(document, element) { return nil }
                document = element
                continue
            }
            guard depth < maxDepth, depth == 0 || containerRoles.contains(role) else { continue }
            guard let count = beforeDeadline(element, deadline, perCallLimit: perCallLimit, {
                element.attributeValueCountResult(kAXChildrenAttribute)
            }) else { return nil }
            if count.error == .noValue { continue }
            guard let childCount = count.value, childCount >= 0, childCount <= maxElements - pending.count else { return nil }
            if childCount == 0 { continue }
            guard let reply = beforeDeadline(element, deadline, perCallLimit: perCallLimit, {
                element.attributeValuesResult(kAXChildrenAttribute, index: 0, maxValues: childCount)
            }), let children = reply.value as? [AXUIElement], children.count == childCount else { return nil }
            pending.append(contentsOf: children.map { ($0, depth + 1) })
        }
        return DispatchTime.now() < deadline ? document.map(KeyboardFocus.document) : nil
    }

    nonisolated package static func beforeDeadline<T>(_ element: AXUIElement, _ deadline: DispatchTime,
                                                     perCallLimit: Float = .infinity, _ read: () -> T) -> T? {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        let seconds = Float(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        guard AXUIElementSetMessagingTimeout(element, min(perCallLimit, seconds)) == .success else { return nil }
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        let result = read()
        return DispatchTime.now() < deadline ? result : nil
    }

    nonisolated private static func missing<T>(_ result: AXQueryResult<T>) -> Bool {
        result.status == .batchNull || result.error == .noValue || result.error == .attributeUnsupported
    }
}
