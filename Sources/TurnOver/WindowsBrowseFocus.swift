// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore

// 10 Dec 2026, the CoExist audit review: main owns the observer and bounded AX reads.
// The keyboard thread reads the snapshot and can toggle the mode for the last observed kind of focus.
nonisolated final class WindowsBrowseFocus: Sendable {
    private struct Snapshot {
        var visit: UInt64?
        var focus: TurnOverCore.BrowseModeDocument.KeyboardFocus?
        var isOn = false
        var confirmed = false
    }
    private let snapshot = Locked(Snapshot())
    @MainActor private var front: WindowsRemap.FrontApp?
    @MainActor private var observer: AXObserver?
    @MainActor private var retry: DispatchWorkItem?
    @MainActor private var observesBoth = false

    init() {}

    var takesLetters: Bool {
        let current = snapshot.value
        return current.visit == WindowsRemap.frontApp.visit && current.confirmed && current.isOn
    }

    func toggle() {
        snapshot.lock.lock()
        defer { snapshot.lock.unlock() }
        guard snapshot.unsafeValue.visit == WindowsRemap.frontApp.visit, snapshot.unsafeValue.focus != nil else { return }
        snapshot.unsafeValue.isOn.toggle()
        announce(snapshot.unsafeValue.isOn)
    }

    private func announce(_ browse: Bool) {
        WindowsKeyLayer.say(browse ? String(localized: "browse mode", comment: "NVDA's browse mode")
                                  : String(localized: "focus mode", comment: "NVDA's focus mode"))
    }

    @MainActor func watch(_ app: WindowsRemap.FrontApp) {
        guard front?.visit != app.visit else { return }
        detach()
        front = app
        refresh()
    }

    @MainActor func end() {
        detach()
        front = nil
        snapshot.value = Snapshot()
    }

    @MainActor private func detach() {
        retry?.cancel()
        retry = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        observesBoth = false
    }

    @MainActor private func observe(_ app: AXUIElement, pid: pid_t) {
        var candidate: AXObserver?
        guard AXObserverCreate(pid, { observer, _, _, context in
            guard let context else { return }
            // 10 Dec 2026, the CoExist audit review: this source is scheduled only on the main run loop.
            MainActor.assumeIsolated {
                let owner = Unmanaged<WindowsBrowseFocus>.fromOpaque(context).takeUnretainedValue()
                if owner.observer === observer { owner.refresh() }
            }
        }, &candidate) == .success, let candidate,
              AXUIElementSetMessagingTimeout(app, 0.020) == .success else { return }
        defer { AXUIElementSetMessagingTimeout(app, 0) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let focus = AXObserverAddNotification(candidate, app, kAXFocusedUIElementChangedNotification as CFString, context)
        let window = AXObserverAddNotification(candidate, app, kAXFocusedWindowChangedNotification as CFString, context)
        guard focus == .success || window == .success else { return }
        observesBoth = focus == .success && window == .success
        observer = candidate
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(candidate), .commonModes)
    }

    @MainActor private func refresh() {
        guard let front, front.pid > 0, front.visit == WindowsRemap.frontApp.visit else { return }
        snapshot.lock.withLock { snapshot.unsafeValue.confirmed = false }
        let app = AXUIElementCreateApplication(front.pid)
        if observer == nil { observe(app, pid: front.pid) }
        let focus = TurnOverCore.BrowseModeDocument.focusedBrowseDocument(in: app, deadline: .now() + .milliseconds(35))
        guard front.visit == self.front?.visit, front.visit == WindowsRemap.frontApp.visit else { return }
        publish(focus, visit: front.visit)
        // 10 Dec 2026, the CoExist audit review: a timeout or unsupported notification may have no follow-up event.
        if (focus == nil || !observesBoth), retry == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.front?.visit == front.visit else { return }
                self.retry = nil
                self.refresh()
            }
            retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    @MainActor private func publish(_ focus: TurnOverCore.BrowseModeDocument.KeyboardFocus?, visit: UInt64) {
        snapshot.lock.lock()
        defer { snapshot.lock.unlock() }
        var state = snapshot.unsafeValue
        state.confirmed = focus != nil
        defer { snapshot.unsafeValue = state }
        guard let focus else { return }
        state.visit = visit
        let previous = state.focus
        state.focus = focus
        switch (previous, focus) {
        case (.document?, .document), (.editable?, .editable), (.other?, .other): return
        default: break
        }
        let browse: Bool
        if case .document = focus { browse = true } else { browse = false }
        if state.isOn != browse {
            state.isOn = browse
            announce(browse)
        }
    }
}
