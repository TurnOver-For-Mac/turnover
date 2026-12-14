// SPDX-License-Identifier: GPL-3.0-or-later
// The accessibility API handler (NVDA: IAccessibleHandler / UIAHandler for
// Windows; here the one macOS API). It watches applications through
// AXObservers, keeps the focus and the foreground up to date, and turns each
// notification into an event for an object. Nothing here speaks; the objects
// and modules decide that.
//
// Measured on Word (30 Sep 2026): AXSelectedTextChanged on every caret move,
// AXFocusedUIElementChanged when the caret crosses a page, AXValueChanged noise
// from AutoSave labels and scroll bars with every move. The focus object is
// the only one whose value changes are spoken, so the noise costs an object
// construction and nothing else.
import Foundation
import AppKit
import ApplicationServices
import TurnOverAX

// Banners from Notification Centre, read as they appear (Presentation, Report notifications).
extension AXHandler {
    // MARK: Notifications from other apps


    func announceNotificationsSoon() {
        guard config.presentation.reportNotifications else { return }
        scheduleNotificationCheck(after: 0.3, retries: 2)
    }

    private func scheduleNotificationCheck(after delay: Double, retries: Int) {
        notificationCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, config.presentation.reportNotifications else { return }
            self.notificationCheck = nil
            if self.announceNotifications(), retries > 0 {
                self.scheduleNotificationCheck(after: 0.45, retries: retries - 1)
            }
        }
        notificationCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Banners already up when TurnOver starts are not news: remember them without reading them.
    func seedNotifications() { announceNotifications(speak: false) }

    @discardableResult
    func announceNotifications(speak wanted: Bool = true) -> Bool {
        guard !wanted || activePid != notificationCentrePid else { return false }   // the user is in Notification Centre itself
        // The open panel lists the history as the same alert groups: remembered, not read as news (23 Oct 2026).
        let speak = wanted && !NotificationCentrePanel.isOpen
        let app = AXUIElementCreateApplication(notificationCentrePid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let elements = Self.notificationElements(in: app.elements(kAXWindowsAttribute))
        let scan = Self.scanNotifications(elements, speak: speak, seen: &seenNotifications)
        for text in scan.messages {
            Log.io("notification banner: \(text.count) characters")   // never its words: two-factor codes come this way
            NotificationHistory.add(text)
            VoiceOverSounds.play("Announcement.aiff")
            Speech.asPrivate { Speech.speakNews(String(localized: "notification, \(text)", comment: "A notification banner: its words")) }
        }
        return scan.waiting
    }

    package static func scanNotifications(_ elements: [AXUIElement], speak: Bool, seen: inout [String])
        -> (messages: [String], waiting: Bool) {
        var messages: [String] = []
        var waiting = false
        for alert in elements {
            let description = alert.string(kAXDescriptionAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let id = alert.string(kAXIdentifierAttribute) ?? description
            guard !id.isEmpty else { waiting = waiting || speak; continue }
            guard !seen.contains(id) else { continue }
            if speak {
                let parts = alert.elements(kAXChildrenAttribute).compactMap { child -> String? in
                    guard child.role == "AXStaticText",
                          let value = child.string(kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !value.isEmpty else { return nil }
                    return value
                }
                let text = parts.isEmpty ? description : parts.joined(separator: ", ")
                // AX can publish the banner before filling its text. Only a usable banner is seen.
                guard !text.isEmpty else { waiting = true; continue }
                messages.append(text)
            }
            seen.append(id)
            if seen.count > 100 { seen.removeFirst(50) }
        }
        return (messages, waiting)
    }

    package static func notificationElements(in windows: [AXUIElement]) -> [AXUIElement] {
        var alerts: [AXUIElement] = []
        for window in windows {
            var stack = [window], visited = 0
            while let element = stack.popLast(), visited < 300 {
                visited += 1
                // A live banner on macOS 26.6.2 has its own subrole (7 Nov 2026).
                let subrole = element.string(kAXSubroleAttribute)
                if subrole == NotificationCentrePanel.alertSubrole || subrole == "AXNotificationCenterBanner" {
                    alerts.append(element)
                    continue
                }
                stack.append(contentsOf: element.elements(kAXChildrenAttribute))
            }
        }
        return alerts
    }
}
