// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices

/// Safari 27.2 in front answers no focused element at all (kAXErrorNoValue, from the application, its window and the
/// system) while a Google Docs editor has the caret. The editor still says AXFocused, and Safari reports its caret
/// about as the app comes to the front, before or after the activation. TurnOver's focus stayed on the window, and
/// typing was silent until Command L and Tab back (macOS 27.2, 11 Dec 2026; issue 505).
///
/// This remembers the control Safari last reported a caret in. The module makes it the focus when a caret is reported
/// while TurnOver's focus is only the window around it, or when Safari reports that window as the focus as it comes
/// to the front.
package struct SafariCaretFocus {
    package init() {}

    /// How long after Safari came to the front, or after a key, a caret may give the focus. A page's script or a
    /// collaborator moving a selection at any other time gives none.
    static let secondsAfterPersonActed: TimeInterval = 1

    private var caretControl: AXUIElement?
    private var cameToFrontAt = Date.distantPast

    package mutating func noteCameToFront() { cameToFrontAt = Date() }

    /// Whether Safari came to the front within the last second.
    package var justCameToFront: Bool { Date().timeIntervalSince(cameToFrontAt) < Self.secondsAfterPersonActed }

    /// Remembers the control a caret was reported in. A page is not one: Safari reports a caret in the frame around
    /// the Docs editor too, and the focus rules set a blank frame aside.
    package mutating func rememberCaretControl(_ control: AXUIElement, role: String) {
        if role != "AXWebArea" { caretControl = control }
    }

    /// The remembered control, when it has the keyboard in `window` and Safari does not say so. Nil unless all hold:
    /// Safari just came to the front or a key was just pressed, the control says it is focused, Safari names no
    /// focused control, and the control is in the page the window shows. A page in a tab that was left keeps saying
    /// it is focused (Safari's Control Tab).
    package func findControlHoldingKeys(in window: AXUIElement, pid: pid_t) -> AXUIElement? {
        let keyPressedRecently = Date().timeIntervalSince(InputManager.lastKeyDownAt) < Self.secondsAfterPersonActed
        guard justCameToFront || keyPressedRecently, let control = caretControl,
              (control.attr(kAXFocusedAttribute) as? Bool) == true else { return nil }
        let safariFocus = AXUIElementCreateApplication(pid).element(kAXFocusedUIElementAttribute)
        guard safariFocus == nil || safariFocus?.role == "AXWindow",
              let page = ObjectNavigator.outermostWebArea(control), let shown = window.firstWebArea(),
              page.isSame(shown) else { return nil }
        return control
    }
}
