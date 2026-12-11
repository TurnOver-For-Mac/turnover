// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import TurnOverAX

nonisolated package enum WindowsSystemKeys {
    package static let applications = "kb:applications"
    package static let contextMenu = "kb:shift+f10"
    package static let dock = ["kb:control+escape", "kb:option+t"]
    package static let forceQuit = ["kb:control+shift+escape", "kb:control+command+backspace", "kb:control+command+delete"]

    package struct Shortcut {
        package let keys: [String]
        package let target: KeyboardGesture

        init(_ keys: [String], _ target: String) {
            self.keys = keys
            self.target = KeyboardGesture(identifier: target)!
        }
    }

    package static let spotlight = Shortcut(["kb:option+r", "kb:option+s"], "kb:command+space")
    package static let emoji = Shortcut(["kb:option+."], "kb:control+command+space")
    package static let screenshot = Shortcut(["kb:option+shift+s"], "kb:command+shift+4")
    package static let minimise = Shortcut(["kb:option+downArrow"], "kb:command+m")
    package static let minimiseAll = Shortcut(["kb:option+m"], "kb:command+option+m")

    private static let native = [spotlight, emoji, screenshot, minimise, minimiseAll]

    package static func isOptionTypingChord(code: Int64, flags: CGEventFlags) -> Bool {
        let modifiers = flags.intersection([.maskAlternate, .maskShift, .maskControl, .maskCommand])
        let key = KeyNames.name(for: code)
        // 11 Dec 2026: Option-period can type a character in an editor as well as open the emoji picker elsewhere.
        if key == "." { return modifiers == .maskAlternate }
        return (modifiers == .maskAlternate || modifiers == [.maskAlternate, .maskShift]) &&
            key.count == 1 && key.first?.isLetter == true
    }

    @MainActor static func allowsOptionTypingChords() -> Bool {
        optionTypingFocusIsCurrent(frontPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                  secureInput: IsSecureEventInputEnabled(),
                                  application: { AXUIElementCreateApplication($0) })
    }

    // 11 Dec 2026: TurnOver's focus can lag the keyboard, including within the same app.
    // Verify the known focus and its editability with a short deadline and no live ancestor walk.
    @MainActor package static func optionTypingFocusIsCurrent(frontPid: pid_t?, secureInput: Bool,
                                                             application: (pid_t) -> AXUIElement) -> Bool {
        guard !secureInput, let frontPid, frontPid > 0, let focus = API.focusObject, focus.pid == frontPid else { return false }
        let focusRole = Role.from(axRole: focus.axRole, subrole: focus.axSubrole)
        guard ![.unknown, .application, .window, .dialog, .sheet].contains(focusRole) else { return false }
        let related = [focus] + API.focusAncestors
        guard !related.contains(where: { object in
            let role = Role.from(axRole: object.axRole, subrole: object.axSubrole)
            return object is EditableText || [.editableText, .searchField, .passwordEdit, .comboBox, .terminal].contains(role)
        }) else { return false }

        let deadline = DispatchTime.now() + .milliseconds(30)
        let app = application(frontPid)
        guard let actual = BrowseModeDocument.beforeDeadline(app, deadline, { app.element(kAXFocusedUIElementAttribute) }),
              let actual, focus.isSameElement(as: actual) else { return false }
        let protection = ["AXContainsProtectedContent", "AXProtectedContent"]
        guard let attrs = BrowseModeDocument.beforeDeadline(actual, deadline, {
            actual.attributesResult([kAXRoleAttribute, kAXSubroleAttribute, "AXEditable", "AXEditableAncestor"] + protection)
        }), attrs.isAligned,
              attrs.attributes[kAXRoleAttribute]?.value as? String == focus.axRole,
              let subrole = attrs.attributes[kAXSubroleAttribute],
              subrole.value as? String != kAXSecureTextFieldSubrole, missing(subrole) || subrole.value is String,
              let editable = attrs.attributes["AXEditable"],
              let ancestor = attrs.attributes["AXEditableAncestor"],
              editable.value as? Bool == false || missing(editable), missing(ancestor),
              protection.allSatisfy({ name in
                  guard let attr = attrs.attributes[name] else { return false }
                  return attr.value as? Bool == false || missing(attr)
              }) else { return false }
        if [.groupBox, .pane, .document, .webArea, .staticText, .textFrame].contains(focusRole) {
            guard let value = BrowseModeDocument.beforeDeadline(actual, deadline, {
                actual.attributeSettableResult(kAXValueAttribute)
            }) else { return false }
            return value.value == false || missing(value)
        }
        return true
    }

    private static func missing<T>(_ result: AXQueryResult<T>) -> Bool {
        result.status == .batchNull || result.error == .noValue || result.error == .attributeUnsupported
    }

    package static func identifier(code: Int64, flags: CGEventFlags) -> String {
        var modifiers = Modifiers()
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        return "kb:" + (modifiers.names + [KeyNames.name(for: code)]).joined(separator: "+")
    }

    package static func nativeTarget(for identifier: String) -> KeyboardGesture? {
        native.first { $0.keys.contains(identifier) }?.target
    }
}
