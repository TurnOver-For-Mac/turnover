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

// Applications coming to the front, their first window, their observers (NVDA: appModuleHandler + the focus settling after a switch).
extension AXHandler {
    // MARK: Applications

    /// Whether an app coming to the front closes Find's prompt: another app than the one in front, except, during
    /// AppWake's nudge, the nudge's own two activations (TurnOver itself and the app being woken). Another app clicked
    /// or switched to during the nudge closes it (19 Nov 2026, Codex's review: every app was let through then, and
    /// letters meant for the new app went into Find).
    nonisolated package static func activationClosesFind(pid: pid_t, activePid: pid_t, ownPid: pid_t, now: Date,
                                                         nudgingUntil: Date, nudgedPid: pid_t) -> Bool {
        guard pid != activePid else { return false }
        if now <= nudgingUntil, pid == ownPid || pid == nudgedPid { return false }
        return true
    }

    /// Whether an activation notice names a running application: a pid of 0 or less (-1, seen when an app was launched
    /// from Finder: "app activated: ? pid -1", then an observer for pid -1 that failed, and "application" said) does not.
    nonisolated package static func activationNamesApplication(pid: pid_t?) -> Bool {
        guard let pid else { return false }
        return pid > 0
    }

    /// A game being put back in front (LeadWatcher, under CoExist): for a moment every other app coming forward is
    /// passed over in silence, so the game stays the app TurnOver is in and nothing is said or sounded when it is back.
    /// Trial 7 (10 Dec 2026) said "Finder, Downloads, window, list view, zombie-crew-dance.mp4…", then Steam, then
    /// "Steam Helper, Steam Big Picture Mode, window" with two window sounds, in the 0.15 s the put-back took; the
    /// owner: "the hitch is kinda annoying". If the game is not back in front when the moment ends, the app that is
    /// gets its usual arrival then.
    package func holdForGame(pid: pid_t, for seconds: TimeInterval) {
        heldForGame = (pid, Date().addingTimeInterval(seconds))
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) { [weak self] in
            guard let self, let held = self.heldForGame, held.pid == pid, Date() >= held.until else { return }
            self.heldForGame = nil
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != self.activePid {
                Log.io("game hold over: \(front.localizedName ?? "?") is in front, not the game")
                self.appActivated(front)
            }
        }
    }

    func appActivated(_ app: NSRunningApplication, preservingFocus observedFocus: TurnOverObject? = nil) {
        let pid = app.processIdentifier
        guard Self.activationNamesApplication(pid: pid) else {
            Log.io("app activation ignored: it names no running application (pid \(pid))")
            return
        }
        if let held = heldForGame, Date() < held.until, pid != held.pid, pid != getpid() {
            Log.io("app activation passed over while the game is put back: \(app.localizedName ?? "?") pid \(pid)")
            return
        }
        // Find's prompt belongs to the app it was opened over: any other app coming to the front, TurnOver's own
        // included, however it came (Command Tab, the mouse, the Dock), closes it (18 Nov 2026). Not TurnOver's own
        // switch to wake an app's accessibility (AppWake), which is not the user leaving, as the lead watcher has it.
        if Self.activationClosesFind(pid: pid, activePid: activePid, ownPid: getpid(), now: Date(),
                                     nudgingUntil: AppWake.nudgingUntil, nudgedPid: AppWake.nudgedPid) {
            FindPrompt.shared.close(because: "another app came to the front")
        }
        guard pid != getpid() else { return }
        if pid == activePid { return }
        let old = activePid
        if ApplicationChooser.driveAlertVisit?.pid == old { ApplicationChooser.driveAlertVisit = nil }
        activePid = pid
        Log.io("app activated: \(app.localizedName ?? "?") pid \(pid)")
        // An application's menus close when it leaves the front; one still counted open would take the letters
        // typed in the application now in front as menu type-ahead (Safari's page menu ate "in safari" in Claude).
        if old != 0, openMenus.contains(where: { $0.pid == old }) {
            Log.io("menus of the application that left the front dropped: \(openMenus.filter { $0.pid == old }.count)")
            openMenus.removeAll { $0.pid == old }
        }
        // The time each stage of the activation takes, for the log (17 Nov 2026): Command Tab through WhatsApp held keys for
        // 0.96 s and 0.76 s, and the log could not say which call was slow. Logged once, however the activation ends.
        let began = DispatchTime.now().uptimeNanoseconds
        var lap = began
        var stages: [String] = []
        func took(_ stage: String) {
            let now = DispatchTime.now().uptimeNanoseconds
            stages.append("\(stage) \((now &- lap) / 1_000_000) ms")
            lap = now
        }
        defer { Log.info("app activation stages (pid \(pid)): \(stages.joined(separator: ", ")); \((DispatchTime.now().uptimeNanoseconds &- began) / 1_000_000) ms in all") }
        ProfileStore.shared.reload()   // a plugin just written or edited applies on the next visit to its app
        took("profiles")
        observe(pid)
        took("observe")
        let module = AppModuleHandler.shared.appModule(for: pid)
        if old != 0, let oldModule = observers[old].map({ _ in AppModuleHandler.shared.appModule(for: old) }) { oldModule.event_appModuleLoseFocus() }
        module.event_appModuleGainFocus()
        took("module")
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        lastForegroundTitle = ""
        // Touch ID or an administrator's password (coreautha, SecurityAgent) coming forward: its message first ("App
        // Store is trying to authenticate your Apple Account… Touch ID or enter your password"), then its button,
        // not "coreautha, Untitled, window" (7 Oct 2026).
        if let b = app.bundleIdentifier, SystemPrompts.agents.contains(b) {
            Tones.dialogAppeared()
            SystemPrompts.shared.announceFront(pid: pid)
            return
        }
        // A system prompt (UserNotificationCenter's "wants access to control…") has a window but no focused window.
        // An AX request can outlive the app switch and its VoiceOver session
        // (Steam Helper to Steam). Do not read the previous window locally.
        let nativeAtStart = Speech.voiceOverSession?.app == pid
        func stillCurrent() -> Bool {
            Self.activationStillCurrent(pid: pid, active: activePid, running: running,
                nativeAtStart: nativeAtStart, front: nativeAtStart ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil)
        }
        let firstWindow = appEl.element(kAXFocusedWindowAttribute) ?? appEl.elements(kAXWindowsAttribute).first
        took("first window")
        guard stillCurrent() else { return }
        if let win = firstWindow {
            foregroundChanged(win, appName: app.localizedName)
            took("foreground")
        } else {
            // Just launched and no window yet: say so, so the wait is not mistaken for silence.
            let launching = app.launchDate.map { Date().timeIntervalSince($0) < 10 } ?? false
            Speech.speakOnly((app.localizedName ?? Role.application.displayString) + (launching ? ", " + String(localized: "starting", comment: "An app being launched") : ""))   // the display shows the focus
        }
        // A switcher close can recover activation after the destination already reported real focus. Keep that
        // focus and its browse cursor. A provisional application object still needs the usual focus/window read.
        if !Self.keepsObservedActivationFocus(pid: pid, observed: observedFocus, current: API.focusObject, app: appEl) {
            let focused = appEl.element(kAXFocusedUIElementAttribute)
            guard stillCurrent() else { return }
            if let focused { focusChanged(focused, pid: pid) }
            else if let win = firstWindow { focusChanged(win, pid: pid) }
            else { waitForFirstWindow(pid: pid, name: app.localizedName, tries: 12) }
        }
        took("focus")
        if API.focusObject?.pid == pid, API.focusObject?.role == .window { settleFocus(pid: pid, tries: 6) }
        // A system prompt still open behind this app: said after the app, with the way back to it.
        SystemPrompts.shared.remindIfWaiting(activated: pid)
    }

    package static func activationStillCurrent(pid: pid_t, active: pid_t, running: Bool,
                                               nativeAtStart: Bool, front: pid_t?) -> Bool {
        running && active == pid && (!nativeAtStart || front == nil || front == pid)
    }

    package static func keepsObservedActivationFocus(pid: pid_t, observed: TurnOverObject?,
                                                     current: TurnOverObject?, app: AXUIElement) -> Bool {
        guard let observed, observed.pid == pid, observed === current else { return false }
        return !CFEqual(observed.element, app)
    }

    /// An application just launched (Safari restoring its windows) has no window yet and may say nothing when one
    /// appears: ask again until it has one, so Tab and the arrows have somewhere to go.
    func waitForFirstWindow(pid: pid_t, name: String?, tries: Int) {
        guard tries > 0 else { Log.io("no window appeared in \(name ?? "pid \(pid)")"); EmptyWindowNotice.checkNoWindow(pid: pid); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.activePid == pid else { return }
            let appEl = AXUIElementCreateApplication(pid)
            // Switcher recovery may hold the application itself while it launches. Its first window is still to come.
            if let focus = API.focusObject, focus.pid == pid, !CFEqual(focus.element, appEl) { return }
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            guard let win = appEl.element(kAXFocusedWindowAttribute) ?? appEl.elements(kAXWindowsAttribute).first else { self.waitForFirstWindow(pid: pid, name: name, tries: tries - 1); return }
            Log.io("first window of \(name ?? "pid \(pid)") appeared")
            // Asked again now there is a window: Excel, opened cold, built no grid for an assistive app when asked only
            // as it started (no cells, no news on the arrows; Day 3, 10 Oct 2026). Off and on, so the app sees a change.
            _ = appEl.set("AXEnhancedUserInterface", kCFBooleanFalse)
            _ = appEl.set("AXEnhancedUserInterface", kCFBooleanTrue)
            _ = appEl.set("AXManualAccessibility", kCFBooleanTrue)
            self.lastForegroundTitle = ""
            self.foregroundChanged(win, appName: nil)
            self.focusChanged(appEl.element(kAXFocusedUIElementAttribute) ?? win, pid: pid)
            self.settleFocus(pid: pid, tries: 10)
        }
    }

    /// A just-launched application puts focus on its content a moment after its window appears, and Safari says
    /// nothing when it does. While TurnOver's focus is still the bare window, keep asking where focus is.
    func settleFocus(pid: pid_t, tries: Int) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.activePid == pid, let cur = API.focusObject, cur.pid == pid, cur.role == .window else { return }
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            if let f = appEl.element(kAXFocusedUIElementAttribute), f.role != "AXWindow", !cur.isSameElement(as: ObjectFactory.make(f)) {
                Log.io("focus settled after launch on \(f.role)")
                self.focusChanged(f, pid: pid)
            } else {
                self.settleFocus(pid: pid, tries: tries - 1)
            }
        }
    }

    /// TurnOver is opening a menu in this application: a focus to its window just now is the menu's side effect.
    public func menuAboutToOpen(pid: pid_t) { lastMenuClosed = (pid, Date()) }

    func appTerminated(_ pid: pid_t) {
        if let obs = observers.removeValue(forKey: pid) { removeSource(obs) }
        notificationRegistration.removeValue(forKey: pid)
        exhaustedNotificationRetries.remove(pid)
        ForeignChildren.forget(pid)
        AppModuleHandler.shared.remove(pid: pid)
        BrowseModeHandler.shared.forget(pid: pid)
        if API.focusObject?.pid == pid { API.setFocusObject(nil, ancestors: []) }
        if activePid == pid { activePid = 0 }
    }

    /// A helper process that belongs to the application in front: its bundle identifier extends the app's
    /// (com.apple.Safari.SandboxBroker serves Safari's Settings window). Its focus is the app's focus.
    func isHelperOfActiveApp(_ helper: NSRunningApplication) -> Bool {
        guard let frontApp = NSRunningApplication(processIdentifier: activePid) else { return false }
        if Self.servesPanel(helperBundle: helper.bundleIdentifier, helperName: helper.localizedName, frontName: frontApp.localizedName) { return true }
        guard let front = frontApp.bundleIdentifier, let b = helper.bundleIdentifier else { return false }
        return b.hasPrefix(front + ".")
    }

    /// The Open and Save dialogs are drawn by a system service, one per app, that names the app it serves: "Open and
    /// Save Panel Service (TextEdit)". Its focus was ignored as a process that is not an application, so a file dialog
    /// was never read, in TextEdit or in Safari's "browse for file" (issue 14, 29 Oct 2026). Only the service serving
    /// the app in front counts; another app's dialog left open behind stays ignored.
    nonisolated public static func servesPanel(helperBundle: String?, helperName: String?, frontName: String?) -> Bool {
        guard helperBundle == "com.apple.appkit.xpc.openAndSavePanelService", let name = helperName, let front = frontName, !front.isEmpty else { return false }
        return name.hasSuffix("(\(front))")
    }

    /// Watch a process for notifications (also for status items whose menus TurnOver opens).
    public func observe(_ pid: pid_t) {
        if let obs = observers[pid] {
            // A suspended provider can take longer than the initial retry window.
            if exhaustedNotificationRetries.remove(pid) != nil, let outcomes = notificationRegistration[pid] {
                registerNotifications(pid: pid, obs: obs, names: Self.pendingNotifications(in: outcomes), delays: [1, 2, 4, 8])
            }
            return
        }
        var obs: AXObserver?
        let created = AXObserverCreateWithInfoCallback(pid, { _, element, name, info, refcon in
            guard let refcon else { return }
            let handler = Unmanaged<AXHandler>.fromOpaque(refcon).takeUnretainedValue()
            handler.notification(name as String, element, info as? [String: Any])
        }, &obs)
        guard created == .success, let obs else { Log.error("observer for pid \(pid) failed: \(describeError(created))"); return }
        let source = AXObserverGetRunLoopSource(obs)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, EventHandler.runLoopMode)
        observers[pid] = obs
        registerNotifications(pid: pid, obs: obs, names: Self.notifications, delays: [1, 2, 4, 8], prepare: true)
        ForeignChildren.check(pid: pid)
    }

    package nonisolated static func pendingNotifications(in outcomes: [String: AXError]) -> [String] {
        outcomes.compactMap { name, error in
            switch error {
            case .success, .notificationAlreadyRegistered, .notificationUnsupported: return nil
            default: return name
            }
        }.sorted()
    }

    private func registerNotifications(pid: pid_t, obs: AXObserver, names: [String], delays: ArraySlice<Double>, prepare: Bool = false) {
        guard !names.isEmpty else { return }
        // The settings and every registration can block independently. An immediate first reply gives no
        // information about how long the rest will take. The observer is installed before its worker starts.
        // The worker retains the AX observer for each attempt. Its context points to the
        // process-lifetime shared handler. Callbacks and observer identity checks run on main.
        nonisolated(unsafe) let refcon = Unmanaged.passUnretained(self).toOpaque()
        nonisolated(unsafe) let observer = obs
        let register: @Sendable () -> [String: AXError] = {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 1.0)
            if prepare {
                _ = app.set("AXEnhancedUserInterface", kCFBooleanTrue)
                _ = app.set("AXManualAccessibility", kCFBooleanTrue)
            }
            return Self.registrationOutcomes(for: names) { AXObserverAddNotification(observer, app, $0 as CFString, refcon) }
        }
        let settle: @MainActor @Sendable ([String: AXError]) -> Void = { [weak self] outcomes in
            guard let self, let current = observers[pid], current === obs else { return }
            notificationRegistration[pid, default: [:]].merge(outcomes) { _, latest in latest }
            let pending = Self.pendingNotifications(in: outcomes)
            Log.info("pid \(pid): \(names.count - pending.count) of \(names.count) notification registrations completed off the main thread")
            guard !pending.isEmpty else { return }
            guard let delay = delays.first else {
                exhaustedNotificationRetries.insert(pid)
                Log.info("pid \(pid): \(pending.count) notifications still refused; will retry on the next activation")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let current = observers[pid], current === obs else { return }
                registerNotifications(pid: pid, obs: obs, names: pending, delays: delays.dropFirst())
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let outcomes = register()
            DispatchQueue.main.async { settle(outcomes) }
        }
    }

    package nonisolated static func registrationOutcomes(for names: [String], register: (String) -> AXError) -> [String: AXError] {
        var outcomes: [String: AXError] = [:]
        for name in names { outcomes[name] = register(name) }
        return outcomes
    }

    func removeSource(_ obs: AXObserver) {
        let source = AXObserverGetRunLoopSource(obs)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, EventHandler.runLoopMode)
    }

}
