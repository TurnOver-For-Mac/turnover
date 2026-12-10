// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

extension BrowseModeDocument {
    nonisolated public enum KeyboardFocus {
        case document(AXUIElement)
        case editable
        case other
    }

    // 10 Dec 2026, the CoExist audit review: nil means AX could not establish the focus, including during navigation.
    nonisolated public static func focusedBrowseDocument(in application: AXUIElement, deadline: DispatchTime) -> KeyboardFocus? {
        let names = [kAXFrontmostAttribute, kAXFocusedUIElementAttribute]
        guard let app = beforeDeadline(application, deadline, { application.attributesResult(names) }),
              app.isAligned, app.attributes[kAXFrontmostAttribute]?.value as? Bool == true,
              let focus = app.attributes[kAXFocusedUIElementAttribute]?.value,
              CFGetTypeID(focus) == AXUIElementGetTypeID() else { return nil }
        var element = focus as! AXUIElement
        var document: AXUIElement?
        let nodeNames = [kAXRoleAttribute, kAXParentAttribute, "AXEditable", "AXEditableAncestor"]
        for depth in 0..<64 {
            guard let node = beforeDeadline(element, deadline, { element.attributesResult(nodeNames) }),
                  node.isAligned, let role = node.attributes[kAXRoleAttribute]?.value as? String else { return nil }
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
                guard let settable = beforeDeadline(element, deadline, { element.attributeSettableResult(kAXValueAttribute) }) else { return nil }
                if settable.value == true { return .editable }
                guard settable.value == false || missing(settable) else { return nil }
            }
            if document == nil, ["AXWebArea", "AXDocument", "AXPDFDocument"].contains(role) { document = element }
            guard let parent = node.attributes[kAXParentAttribute] else { return nil }
            if missing(parent) { return document.map(KeyboardFocus.document) }
            guard let value = parent.value, CFGetTypeID(value) == AXUIElementGetTypeID(), !CFEqual(value, element) else { return nil }
            element = value as! AXUIElement
        }
        return nil
    }

    nonisolated private static func beforeDeadline<T>(_ element: AXUIElement, _ deadline: DispatchTime, _ read: () -> T) -> T? {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        let seconds = Float(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        guard AXUIElementSetMessagingTimeout(element, seconds) == .success else { return nil }
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        let result = read()
        return DispatchTime.now() < deadline ? result : nil
    }

    nonisolated private static func missing<T>(_ result: AXQueryResult<T>) -> Bool {
        result.status == .batchNull || result.error == .noValue || result.error == .attributeUnsupported
    }
}
