// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore

// 10 Dec 2026, the CoExist audit: this session and its AX observer use the Windows key tap's worker and run loop.
nonisolated final class WindowsBrowseFocus {
    private var browse = VoiceOverKeyPolicy.BrowseScope<BrowseDocument>()
    private var browseObserver: (watcher: AXObserver, visit: UInt64)?

    var isOn: Bool { browse.isOn }

    func foregroundChanged() {
        if let watching = browseObserver, WindowsRemap.frontApp.visit != watching.visit { end() }
    }

    func acceptsCurrentFocus() -> Bool {
        keepBrowse(in: focusedBrowseDocument())
    }

    func toggle() -> Bool {
        let document = focusedBrowseDocument()
        if browse.isOn { keepBrowse(in: document) }
        if browse.toggle(in: document), let document,
           observeBrowseFocus(visit: document.visit), acceptsCurrentFocus() {
            return true
        }
        end()
        return false
    }

    private struct BrowseDocument: Equatable {
        let visit: UInt64
        let element: AXUIElement

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.visit == rhs.visit && CFEqual(lhs.element, rhs.element)
        }
    }

    // 10 Dec 2026, the CoExist audit: the foreground and actual keyboard focus can both change while VoiceOver reads.
    // Check the toggle, focus notifications and possible single-letter commands with a short shared AX deadline.
    private func focusedBrowseDocument() -> BrowseDocument? {
        let front = WindowsRemap.frontApp
        guard front.pid > 0 else { return nil }
        let deadline = DispatchTime.now() + .milliseconds(35)
        let app = AXUIElementCreateApplication(front.pid)
        guard let document = TurnOverCore.BrowseModeDocument.focusedBrowseDocument(in: app, deadline: deadline),
              WindowsRemap.frontApp.visit == front.visit else { return nil }
        return BrowseDocument(visit: front.visit, element: document)
    }

    // 10 Dec 2026, the CoExist audit: observe actual focus during the browse session so a quick round trip through
    // an editor clears the choice even when no key was pressed in the editor. This source lives on the tap's loop.
    private func observeBrowseFocus(visit: UInt64) -> Bool {
        let front = WindowsRemap.frontApp
        guard front.visit == visit else { return false }
        let app = AXUIElementCreateApplication(front.pid)
        var observer: AXObserver?
        let result = AXObserverCreate(front.pid, { observer, element, notification, context in
            guard let context else { return }
            Unmanaged<WindowsBrowseFocus>.fromOpaque(context).takeUnretainedValue()
                .browseFocusChanged(observer: observer, element: element, notification: notification as String)
        }, &observer)
        guard result == .success, let observer,
              AXUIElementSetMessagingTimeout(app, 0.025) == .success else { return false }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(observer, app, kAXFocusedUIElementChangedNotification as CFString, context) == .success else { return false }
        _ = AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString, context)
        browseObserver = (observer, visit)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        return true
    }

    private func browseFocusChanged(observer: AXObserver, element: AXUIElement, notification: String) {
        guard let watching = browseObserver, CFEqual(watching.watcher, observer) else { return }
        guard notification == kAXFocusedUIElementChangedNotification,
              WindowsRemap.frontApp.visit == watching.visit else { end(); return }
        let document = TurnOverCore.BrowseModeDocument.browseDocument(containing: element, deadline: .now() + .milliseconds(35))
        keepBrowse(in: document.map { BrowseDocument(visit: watching.visit, element: $0) })
    }

    @discardableResult
    private func keepBrowse(in document: BrowseDocument?) -> Bool {
        guard browse.accepts(document) else { end(); return false }
        return true
    }

    func end() {
        if let watching = browseObserver {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(watching.watcher), .defaultMode)
            browseObserver = nil
        }
        browse = .init()
    }
}
