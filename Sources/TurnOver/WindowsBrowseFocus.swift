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
        var awaitingFocusRead = false
    }
    private let snapshot = Locked(Snapshot())
    @MainActor private var front: WindowsRemap.FrontApp?
    @MainActor private var observer: AXObserver?
    @MainActor private var pendingRead: DispatchWorkItem?
    @MainActor private var focusChange: UInt64 = 0
    @MainActor private var observesBoth = false

    init() {}

    var takesLetters: Bool {
        let current = snapshot.value
        return current.visit == WindowsRemap.frontApp.visit && !current.awaitingFocusRead && current.isOn
    }

    func toggle() {
        snapshot.lock.lock()
        defer { snapshot.lock.unlock() }
        guard snapshot.unsafeValue.visit == WindowsRemap.frontApp.visit, !snapshot.unsafeValue.awaitingFocusRead else { return }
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
        refresh(attempt: 0)
    }

    @MainActor func end() {
        detach()
        front = nil
        snapshot.value = Snapshot()
    }

    @MainActor private func detach() {
        focusChange &+= 1
        pendingRead?.cancel()
        pendingRead = nil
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
                if owner.observer === observer { owner.focusChanged() }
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

    @MainActor private func focusChanged() {
        focusChange &+= 1
        snapshot.lock.withLock { snapshot.unsafeValue.awaitingFocusRead = true }
        pendingRead?.cancel()
        scheduleRead(after: 0, attempt: 0)
    }

    @MainActor private func scheduleRead(after delay: TimeInterval, attempt: Int) {
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRead = nil
            self?.refresh(attempt: attempt)
        }
        pendingRead = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @MainActor private func refresh(attempt: Int) {
        guard let front, front.pid > 0, front.visit == WindowsRemap.frontApp.visit else { return }
        let change = focusChange
        let app = AXUIElementCreateApplication(front.pid)
        if observer == nil { observe(app, pid: front.pid) }
        let focus = TurnOverCore.BrowseModeDocument.focusedBrowseDocument(in: app, deadline: .now() + .milliseconds(35))
        guard change == focusChange, front.visit == self.front?.visit, front.visit == WindowsRemap.frontApp.visit else { return }
        publish(focus, visit: front.visit)
        // 10 Dec 2026, the CoExist audit review: a provider can time out or lack notifications for the whole visit.
        let retryDelays = [0.25, 0.5, 1.0]
        if (focus == nil || !observesBoth), attempt < retryDelays.count {
            scheduleRead(after: retryDelays[attempt], attempt: attempt + 1)
        }
    }

    @MainActor private func publish(_ focus: TurnOverCore.BrowseModeDocument.KeyboardFocus?, visit: UInt64) {
        snapshot.lock.lock()
        defer { snapshot.lock.unlock() }
        var state = snapshot.unsafeValue
        state.awaitingFocusRead = false
        defer { snapshot.unsafeValue = state }
        // 10 Dec 2026, the third audit review: an unreadable focus keeps the last state only within the same visit;
        // carried into another app's visit it turned typing there into VoiceOver commands.
        guard focus != nil || state.visit == visit else { return }
        state.visit = visit
        guard let focus else { return }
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
