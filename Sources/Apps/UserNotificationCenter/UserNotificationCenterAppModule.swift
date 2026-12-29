// SPDX-License-Identifier: GPL-3.0-or-later
// UserNotificationCenter (30 Dec 2026): the agent that draws macOS's alerts, such as "<app> quit unexpectedly".
// What was wrong, from a user's report and TurnOver's log (build 25.3, macOS 27.3.1, NVDA keys, VoiceOver off): Up and Down
// read the alert's text and buttons, but moved only TurnOver's own place. The keyboard focus stayed on the window, so
// Return on Ignore went to the alert as it was ("the focus is on AXWindow") and the app was opened again, three times.
// Once, the arrows read the alert while the keys in between reached the application behind it.
// What this changes: a button or checkbox reached with Up or Down is given the keyboard focus. The person's own Space
// then presses it, and SystemPrompts.returnGoesOn already sends Return on a button that isn't the default as Space.
// Nothing here presses a button: macOS can refuse a press TurnOver makes (issue 352).
import Foundation
import AppKit
import ApplicationServices

package final class UserNotificationCenterAppModule: AppModule {
    static let bundleID = "com.apple.UserNotificationCenter"

    /// The line last read, and its window: a new alert starts from its first line.
    private var place: (window: AXUIElement, line: AXUIElement)?
    /// Controls given the focus by the arrows, whose names are said already.
    private var given: [(control: AXUIElement, at: Date)] = []

    /// Whether the alert has the keyboard, and how it gets it (tests replace them).
    package lazy var isInFront: () -> Bool = { [pid] in NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
    package var bringForward: (AXUIElement) -> Void = { SystemPrompts.shared.giveKeyboard(to: $0) }

    package required init(pid: pid_t, bundleIdentifier: String, appName: String) {
        super.init(pid: pid, bundleIdentifier: bundleIdentifier, appName: appName)
        // The scripts are here and not on a Dialog subclass: once a button has the focus, the dialog is only its
        // ancestor, and an ancestor's arrow keys aren't asked.
        for (key, delta) in [("downArrow", 1), ("upArrow", -1)] {
            script("alert_line_\(key)", String(localized: "Reads the dialog line by line: its text and its choices", comment: "A command, as the key list and keyboard help say it"),
                   gestures: ["kb:\(key)"], category: "Dialogs") { [weak self] _ in self?.moveLine(delta) }
                .isAvailable = { Self.alertInHand() != nil }
        }
    }

    /// The alert the focus is in. Nil on a control with a use for the arrows itself, such as a text field.
    private static func alertInHand() -> AXUIElement? {
        guard let focus = API.focusObject else { return nil }
        let window: AXUIElement? = switch focus.axRole {
        case "AXWindow": focus.element
        case "AXButton", "AXCheckBox": focus.element.element(kAXWindowAttribute)
        default: nil
        }
        guard let window, ["AXDialog", "AXSystemDialog"].contains(window.string(kAXSubroleAttribute) ?? "") else { return nil }
        return window
    }

    private func moveLine(_ delta: Int) {
        guard let window = Self.alertInHand() else { return }
        let all = Dialog(element: window).items
        guard !all.isEmpty else { Speech.speakMessage(String(localized: "empty", comment: "Spoken message")); return }
        let current = place.flatMap { place in place.window.isSame(window) ? all.firstIndex { $0.0.isSame(place.line) } : nil }
        let next = current.map { min(max(0, $0 + delta), all.count - 1) } ?? (delta > 0 ? 0 : all.count - 1)
        if next == current { Tones.edge(keySent: true) }
        let (line, name, isChoice) = all[next]
        place = (window, line)
        let role = line.role
        let takesFocus = isChoice && ["AXButton", "AXCheckBox"].contains(role)
        if takesFocus { giveFocus(to: line) } else if !isInFront() { bringForward(window) }
        let kind = !isChoice ? "" : role == "AXStaticText" ? Role.button.displayString : ObjectFactory.make(line).role.displayString
        Speech.speakMessage(kind.isEmpty ? name : "\(name), \(kind)")
    }

    private func giveFocus(to control: AXUIElement) {
        given.removeAll { Date().timeIntervalSince($0.at) > 1.5 }
        given.append((control, Date()))
        if isInFront() {
            let result = control.set(kAXFocusedAttribute, kCFBooleanTrue)
            Log.io("alert: focus to the \(control.role) the arrows reached → \(result.rawValue)")
        } else {
            Log.io("alert: another application has the keyboard; the alert brought forward")
            bringForward(control)
        }
    }

    /// Whether this is the focus the arrows moved: its control has been said.
    private func isGiven(_ event: Event) -> Bool {
        event.kind == .gainFocus && given.contains { Date().timeIntervalSince($0.at) < 1.5 && ObjectNavigator.sameControl($0.control, event.obj.element) }
    }

    package override func ignoresFocus(_ event: Event) -> Bool { isGiven(event) }

    package override func handleEvent(_ event: Event, next: () -> Void) {
        if isGiven(event) {
            given.removeAll { ObjectNavigator.sameControl($0.control, event.obj.element) }
            return
        }
        // Tab moved the focus: the arrows go on from there.
        if event.kind == .gainFocus, let window = event.obj.element.element(kAXWindowAttribute) {
            place = (window, event.obj.element)
        }
        super.handleEvent(event, next: next)
    }
}
