// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

extension BrowseModeDocument {
    // 10 Dec 2026, the CoExist audit: AX focus, rather than VoiceOver's review cursor, owns ordinary typing.
    nonisolated public static func focusedBrowseDocument(in application: AXUIElement, deadline: DispatchTime) -> AXUIElement? {
        let focusNames = [kAXFrontmostAttribute, kAXFocusedUIElementAttribute]
        guard let app = browseAttributes(application, names: focusNames, deadline: deadline),
              app.attributes[kAXFrontmostAttribute]?.value as? Bool == true,
              let focus = app.attributes[kAXFocusedUIElementAttribute]?.value,
              CFGetTypeID(focus) == AXUIElementGetTypeID() else { return nil }
        return browseDocument(containing: focus as! AXUIElement, deadline: deadline)
    }

    nonisolated public static func browseDocument(containing focus: AXUIElement, deadline: DispatchTime) -> AXUIElement? {
        var element = focus
        var document: AXUIElement?
        let nodeNames = [kAXRoleAttribute, kAXParentAttribute, "AXEditable", "AXEditableAncestor"]
        for _ in 0..<16 {
            guard let node = browseAttributes(element, names: nodeNames, deadline: deadline),
                  let role = node.attributes[kAXRoleAttribute]?.value as? String else { return nil }
            if role == "AXWindow" || role == "AXApplication" { return document }
            if ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"].contains(role) {
                return nil
            }
            guard let editable = node.attributes["AXEditable"], let editableAncestor = node.attributes["AXEditableAncestor"],
                  editable.value as? Bool == false || browseAttributeMissing(editable),
                  browseAttributeMissing(editableAncestor) else { return nil }
            // 10 Dec 2026, the CoExist audit: an editor can contain a nested document root.
            if document == nil, ["AXWebArea", "AXDocument", "AXPDFDocument"].contains(role) { document = element }
            guard let parent = node.attributes[kAXParentAttribute] else { return nil }
            if browseAttributeMissing(parent) { return document }
            guard let value = parent.value, CFGetTypeID(value) == AXUIElementGetTypeID(),
                  !CFEqual(value, element) else { return nil }
            element = value as! AXUIElement
        }
        return nil
    }

    nonisolated private static func browseAttributes(_ element: AXUIElement, names: [String], deadline: DispatchTime) -> AXAttributeBatchResult? {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        let seconds = Float(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        guard AXUIElementSetMessagingTimeout(element, seconds) == .success else { return nil }
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        let result = element.attributesResult(names)
        return result.isAligned && DispatchTime.now() < deadline ? result : nil
    }

    nonisolated private static func browseAttributeMissing(_ result: AXQueryResult<CFTypeRef>) -> Bool {
        result.error == .noValue || result.error == .attributeUnsupported
    }
}
