// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import TurnOverAX

// 11 Dec 2026: Safari can take 30–38 ms for a single AX reply. Main watches for changes while a serial
// worker walks the focus. The key tap only consults the last publication or changes its mode.
nonisolated final class WindowsBrowseFocus: Sendable {
    private typealias Focus = TurnOverCore.BrowseModeDocument.KeyboardFocus
    private static let retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 5, 5, 5]
    private static let voiceOverMenuTimeout: Duration = .seconds(4)

    private struct Snapshot: Sendable {
        var visit: UInt64?
        var focus: Focus?
        var isOn = false
        var singleLetters = true
        var document: AXUIElement?
        var awaitingFocusRead = false
        var finderFilesHaveFocus = false
        var focusChange: UInt64 = 0
        var voiceOverMenu: (visit: UInt64, expiresAt: ContinuousClock.Instant)?

        var isBrowsing: Bool {
            let frontVisit = WindowsRemap.frontApp.visit
            return visit == frontVisit && !isVoiceOverMenuOpen(in: frontVisit) && !awaitingFocusRead && isOn
        }

        func isVoiceOverMenuOpen(in visit: UInt64, at now: ContinuousClock.Instant = ContinuousClock.now) -> Bool {
            guard let menu = voiceOverMenu else { return false }
            return menu.visit == visit && now < menu.expiresAt
        }
    }
    private let snapshot = Locked(Snapshot())
    private let reads = DispatchQueue(label: "turnover.windowskeys.browse-focus", qos: .utility)
    @MainActor private var front: WindowsRemap.FrontApp?
    @MainActor private var observer: AXObserver?
    @MainActor private var pendingRead: DispatchWorkItem?
    @MainActor private var focusChange: UInt64 = 0
    @MainActor private var observesBoth = false

    init() {}

    var isBrowsing: Bool { snapshot.value.isBrowsing }
    var focusRevision: UInt64 { snapshot.value.focusChange }

    func allowsApplicationShortcuts(in visit: UInt64) -> Bool {
        let current = snapshot.value
        guard current.visit == visit, WindowsRemap.frontApp.visit == visit, !current.awaitingFocusRead,
              !current.isVoiceOverMenuOpen(in: visit) else { return false }
        switch current.focus {
        case .other: return true
        case .document: return current.isOn
        case .editable, nil: return false
        }
    }

    // 11 Dec 2026: VoiceOver can show a chooser while AX still reports the web page behind it.
    func openedVoiceOverMenu(in visit: UInt64 = WindowsRemap.frontApp.visit) {
        snapshot.lock.withLock {
            guard visit == WindowsRemap.frontApp.visit else { return }
            snapshot.unsafeValue.voiceOverMenu = (visit, ContinuousClock.now + Self.voiceOverMenuTimeout)
        }
    }

    func passesVoiceOverMenuKey(dismisses: Bool, renews: Bool) -> Bool {
        snapshot.lock.withLock {
            let visit = WindowsRemap.frontApp.visit
            let now = ContinuousClock.now
            guard snapshot.unsafeValue.isVoiceOverMenuOpen(in: visit, at: now) else { return false }
            if dismisses { snapshot.unsafeValue.voiceOverMenu = nil }
            else if renews { snapshot.unsafeValue.voiceOverMenu = (visit, now + Self.voiceOverMenuTimeout) }
            return true
        }
    }

    func closedVoiceOverMenu(in visit: UInt64? = nil) {
        snapshot.lock.withLock {
            if let visit, snapshot.unsafeValue.voiceOverMenu?.visit != visit { return }
            snapshot.unsafeValue.voiceOverMenu = nil
        }
    }

    var finderFilesHaveFocus: Bool {
        let current = snapshot.value
        return current.visit == WindowsRemap.frontApp.visit && !current.awaitingFocusRead && current.finderFilesHaveFocus
    }

    var takesLetters: Bool {
        let current = snapshot.value
        return current.isBrowsing && current.singleLetters
    }

    func toggleLetters() {
        let enabled: Bool? = snapshot.lock.withLock {
            guard snapshot.unsafeValue.isBrowsing else { return nil }
            snapshot.unsafeValue.singleLetters.toggle()
            return snapshot.unsafeValue.singleLetters
        }
        guard let enabled else {
            WindowsKeyLayer.say(String(localized: "not in a document", comment: "Spoken message"))
            return
        }
        WindowsKeyLayer.say(enabled ? String(localized: "single letter navigation on", comment: "Spoken message")
                                    : String(localized: "single letter navigation off", comment: "Spoken message"))
    }

    @discardableResult
    func returnToDocument(onlyFromFocusMode: Bool = false) -> Bool {
        let changed: Bool? = snapshot.lock.withLock {
            guard snapshot.unsafeValue.visit == WindowsRemap.frontApp.visit, !snapshot.unsafeValue.awaitingFocusRead,
                  case .document = snapshot.unsafeValue.focus,
                  !onlyFromFocusMode || !snapshot.unsafeValue.isOn else { return nil }
            let changed = !snapshot.unsafeValue.isOn
            snapshot.unsafeValue.isOn = true
            return changed
        }
        guard let changed else {
            if !onlyFromFocusMode { WindowsKeyLayer.say(String(localized: "not in a document", comment: "Spoken message")) }
            return false
        }
        if changed { logMode(true, reason: "restore") }
        announce(true)
        return true
    }

    func toggle() {
        let browse: Bool? = snapshot.lock.withLock {
            guard snapshot.unsafeValue.visit == WindowsRemap.frontApp.visit, !snapshot.unsafeValue.awaitingFocusRead else { return nil }
            snapshot.unsafeValue.isOn.toggle()
            return snapshot.unsafeValue.isOn
        }
        if let browse {
            logMode(browse, reason: "toggle")
            announce(browse)
        }
    }

    private func logMode(_ browse: Bool, reason: String) {
        Log.nvdaBrowseMode(bundle: WindowsRemap.front, mode: browse ? "browse" : "focus", reason: reason)
    }

    private func announce(_ browse: Bool) {
        WindowsKeyLayer.say(browse ? String(localized: "browse mode", comment: "NVDA's browse mode")
                                  : String(localized: "focus mode", comment: "NVDA's focus mode"))
    }

    @MainActor func watch(_ app: WindowsRemap.FrontApp) {
        guard front?.visit != app.visit else { return }
        detach()
        front = app
        markPending()
        refresh(attempt: 0)
    }

    @MainActor func end() {
        let previous = snapshot.value
        if let front, previous.visit == front.visit, previous.isOn {
            Log.nvdaBrowseMode(bundle: front.bundle, mode: "off", reason: "end")
        }
        detach()
        front = nil
        snapshot.value = Snapshot(focusChange: focusChange)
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
        markPending()
        closedVoiceOverMenu()
        pendingRead?.cancel()
        scheduleRead(after: 0, attempt: 0)
    }

    @MainActor private func markPending() {
        snapshot.lock.withLock {
            snapshot.unsafeValue.awaitingFocusRead = true
            snapshot.unsafeValue.focusChange = focusChange
        }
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
        if observer == nil { observe(AXUIElementCreateApplication(front.pid), pid: front.pid) }
        reads.async { [self] in
            let current = { [self] in focusRevision == change && WindowsRemap.frontApp.visit == front.visit }
            guard current() else { return }
            let start = DispatchTime.now()
            let deadline = start + .milliseconds(1500)
            // 11 Dec 2026: each worker creates its own handles so setting the IPC timeout never borrows the observer's.
            let app = AXUIElementCreateApplication(front.pid)
            let (focus, files, why): (Focus?, Bool, String) = AXReadScope.with(while: current) {
                var why = ""
                let focus = TurnOverCore.BrowseModeDocument.focusedBrowseDocument(in: app, deadline: deadline, why: &why)
                // 11 Dec 2026: a Finder search or rename field is editable even though it is outside the file list.
                guard front.bundle == "com.apple.finder", case .other = focus else { return (focus, false, why) }
                return (focus, WindowsApplicationKeys.finderFileView(in: app, deadline: deadline) == true, why)
            }
            let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            DispatchQueue.main.async { [self] in
                finish(focus, finderFiles: files, app: front, change: change, elapsed: elapsed, attempt: attempt, why: why)
            }
        }
    }

    @MainActor private func finish(_ focus: Focus?, finderFiles: Bool, app: WindowsRemap.FrontApp, change: UInt64,
                                   elapsed: Int, attempt: Int, why: String = "") {
        let current = change == focusChange && app.visit == front?.visit && app.visit == WindowsRemap.frontApp.visit
        let result = switch focus {
        case .document: "document"
        case .editable: "editable"
        case .other: "other"
        case nil: "unreadable"
        }
        Log.nvdaBrowseClassification(bundle: app.bundle, result: result, elapsedMilliseconds: elapsed,
                                     attempt: attempt + 1, stale: !current)
        guard current else { return }
        // 11 Dec 2026: which check gave up (roles and AX statuses only), after Safari stayed unreadable through two fixes.
        if focus == nil { Log.io("NVDA browse: \(app.bundle) unreadable because \(why)") }
        let changed: Bool? = snapshot.lock.withLock {
            update(&snapshot.unsafeValue, focus: focus, visit: app.visit, finderFiles: finderFiles)
        }
        if let changed {
            logMode(changed, reason: "classification")
            announce(changed)
        }
        // 11 Dec 2026: Safari may miss a notification. Give AX eight chances to recover after each watch or notification.
        if (focus == nil || !observesBoth), attempt < Self.retryDelays.count {
            scheduleRead(after: Self.retryDelays[attempt], attempt: attempt + 1)
        }
    }

    @MainActor private func update(_ state: inout Snapshot, focus: Focus?,
                                   visit: UInt64, finderFiles: Bool) -> Bool? {
        // 11 Dec 2026: a failed focus read can be a newly focused edit field. Pass typing through until focus is confirmed.
        state.awaitingFocusRead = focus == nil
        state.finderFilesHaveFocus = finderFiles
        // 10 Dec 2026, the third audit review: an unreadable focus keeps the last state only within the same visit;
        // carried into another app's visit it turned typing there into VoiceOver commands.
        guard focus != nil || state.visit == visit else { return nil }
        if state.visit != visit {
            state.document = nil
            state.singleLetters = true
        }
        state.visit = visit
        guard let focus else { return nil }
        let previous = state.focus
        state.focus = focus
        // 11 Dec 2026: a page's typing preference survives visiting its edit fields and expires on another document.
        if case .document(let document) = focus {
            if state.document.map({ !CFEqual($0, document) }) ?? true { state.singleLetters = true }
            state.document = document
        }
        switch (previous, focus) {
        case (.document?, .document), (.editable?, .editable), (.other?, .other): return nil
        default: break
        }
        let browse: Bool
        if case .document = focus { browse = true } else { browse = false }
        guard state.isOn != browse else { return nil }
        state.isOn = browse
        return browse
    }
}
