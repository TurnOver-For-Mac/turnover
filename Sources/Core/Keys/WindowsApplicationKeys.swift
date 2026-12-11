// SPDX-License-Identifier: GPL-3.0-or-later
import Carbon.HIToolbox
import CoreGraphics
import ApplicationServices
import Foundation
import TurnOverAX

nonisolated package enum WindowsApplicationKeys {
    private static let modifierMask: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]

    /// 11 Dec 2026: the VoiceOver-led layer uses these shortcuts outside typing contexts.
    package static func browserPageTarget(code: Int64, flags: CGEventFlags, bundle: String) -> WindowsKeyPress.Delivery? {
        switch (code, flags.intersection(modifierMask)) {
        case (Int64(kVK_F5), []):
            return .rewritten(code: Int64(kVK_ANSI_R), flags: .maskCommand)
        case (Int64(kVK_F6), []):
            return .rewritten(code: Int64(kVK_ANSI_L), flags: .maskCommand)
        case (Int64(kVK_ANSI_D), .maskControl):
            return .rewritten(code: Int64(kVK_ANSI_D), flags: .maskCommand)
        case (Int64(kVK_ANSI_H), .maskControl):
            if bundle == "org.mozilla.firefox" {
                return .rewritten(code: code, flags: [.maskCommand, .maskShift])
            }
            return .rewritten(code: Int64(kVK_ANSI_Y), flags: .maskCommand)
        default:
            return nil
        }
    }

    package static func browserTarget(code: Int64, flags: CGEventFlags, bundle: String) -> WindowsKeyPress.Delivery? {
        switch (code, flags.intersection(modifierMask)) {
        case (Int64(kVK_ANSI_R), .maskControl), (Int64(kVK_ANSI_L), .maskControl):
            return .rewritten(code: code, flags: .maskCommand)
        case (Int64(kVK_ANSI_J), .maskControl):
            if bundle == "org.mozilla.firefox" {
                return .rewritten(code: code, flags: .maskCommand)
            }
            if bundle == "com.google.Chrome" || bundle == "com.brave.Browser" {
                return .rewritten(code: code, flags: [.maskCommand, .maskShift])
            }
            return .rewritten(code: Int64(kVK_ANSI_L), flags: [.maskCommand, .maskAlternate])
        case (Int64(kVK_ANSI_Equal), .maskControl), (Int64(kVK_ANSI_KeypadPlus), .maskControl):
            return .rewritten(code: Int64(kVK_ANSI_Equal), flags: .maskCommand)
        case (Int64(kVK_ANSI_Equal), [.maskControl, .maskShift]):
            return .rewritten(code: Int64(kVK_ANSI_Equal), flags: [.maskCommand, .maskShift])
        case (Int64(kVK_ANSI_Minus), .maskControl), (Int64(kVK_ANSI_KeypadMinus), .maskControl):
            return .rewritten(code: Int64(kVK_ANSI_Minus), flags: .maskCommand)
        case (Int64(kVK_ANSI_0), .maskControl), (Int64(kVK_ANSI_Keypad0), .maskControl):
            return .rewritten(code: Int64(kVK_ANSI_0), flags: .maskCommand)
        default:
            return nil
        }
    }

    /// 11 Dec 2026: Finder's Return and Delete aliases apply in the file view so text fields keep their keys.
    package static func finderTarget(code: Int64, flags: CGEventFlags) -> String? {
        let mods = flags.intersection(modifierMask)
        switch (code, mods) {
        case (Int64(kVK_Return), []), (Int64(kVK_ANSI_KeypadEnter), []), (52, []): return "command+downArrow"
        case (Int64(kVK_F2), []), (Int64(kVK_Return), .maskShift): return "enter"
        case (Int64(kVK_Delete), []): return "command+upArrow"
        case (Int64(kVK_ForwardDelete), []): return "command+backspace"
        default: return nil
        }
    }

    /// 11 Dec 2026: sample Finder's AX focus by deadline. A missing read leaves Finder's keys native.
    package static func finderFileView(in application: AXUIElement, deadline: DispatchTime) -> Bool? {
        let names = [kAXFrontmostAttribute, kAXFocusedUIElementAttribute]
        guard let app = BrowseModeDocument.beforeDeadline(application, deadline, { application.attributesResult(names) }),
              app.attributes[kAXFrontmostAttribute]?.value as? Bool == true,
              let value = app.attributes[kAXFocusedUIElementAttribute]?.value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let focus = value as! AXUIElement
        let focusNames = [kAXRoleAttribute, kAXDescriptionAttribute, kAXWindowAttribute]
        guard let attributes = BrowseModeDocument.beforeDeadline(focus, deadline, { focus.attributesResult(focusNames) }),
              let role = attributes.attributes[kAXRoleAttribute]?.value as? String else { return nil }
        let fileRoles = ["AXOutline", "AXList", "AXBrowser", "AXTable", "AXRow", "AXListItem", "AXScrollArea", "AXImage"]
        guard fileRoles.contains(role),
              (attributes.attributes[kAXDescriptionAttribute]?.value as? String)?.lowercased() != "sidebar" else { return false }
        guard let value = attributes.attributes[kAXWindowAttribute]?.value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let window = value as! AXUIElement
        guard let subrole = BrowseModeDocument.beforeDeadline(window, deadline, { window.string(kAXSubroleAttribute) }) else { return nil }
        return subrole == "AXStandardWindow" || subrole == "AXDesktop"
    }
}
