// SPDX-License-Identifier: GPL-3.0-or-later
// The rising tide: TurnOver leads in the applications on its list, VoiceOver in
// the rest, and the hand-over happens by itself as the front application
// changes (NVDA's sleep mode, the other way round). Always awake, even while
// VoiceOver is on: it needs only the application-switch notifications.
//
// Caps+V pins the current application to VoiceOver; turning VoiceOver off by
// hand while in an application pins it to TurnOver. Pins last until TurnOver quits.
// Every hand-over is timed in the log, because VoiceOver's own start-up is the
// cost of this design and the owner should know what it is.
import Foundation
import AppKit
import IOKit.hid
import Carbon.HIToolbox   // IsSecureEventInputEnabled
import TurnOverCore

final class LeadWatcher {
    var onAppActivation: ((pid_t) -> Void)?
    private var token: NSObjectProtocol?
    private var gameTerminationToken: NSObjectProtocol?
    private var pins: [String: Bool] = [:]
    private var warnedNoInput = false          // bundle → true means TurnOver leads
    private var ourChangeUntil = Date.distantPast
    /// Whether VoiceOver changing to `on` now is TurnOver's own (a hand-over it posted, within its window, the way it
    /// asked for), not the hand's. The person's press heard by the key tap (`byPerson`), or a change the other way from
    /// the hand-over's, is theirs (HandOverOwnership; Codex's second review, 18 Nov 2026).
    func isOurChange(on: Bool, byPerson: Bool) -> Bool {
        HandOverOwnership.isHandOvers(on: on, wanted: wantedOn, windowOpen: Date() < ourChangeUntil,
                                      secondToggle: secondTogglePosted, byPerson: byPerson)
    }
    private var lastHandOverAt = Date.distantPast
    private var postedAt: Date?
    private var wantedOn: Bool?
    /// The current hand-over posted a second toggle: the first may still land, so a change either way is its own.
    private var secondTogglePosted = false
    /// Counts the person's own choices of reader by VoiceOver's key: a hand-over begun before one stops waiting (and
    /// never opens VoiceOver over it; Codex's third review, 18 Nov 2026).
    private var manualChoices = 0

    func start() {
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                MenuAnywhere.shared.frontAppChanged(to: app.processIdentifier)
                self?.settleRetried = false   // a new switch: a failed hand-over may be tried once more again
                self?.appActivated(app, activationNotice: true)
                self?.onAppActivation?(app.processIdentifier)
            }
        }
        gameTerminationToken = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                InputManager.forgetSleep(app.processIdentifier)
                self?.gameActivations.terminated(app)
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication { _ = handleGameActivation(front) }
        // The app in front as TurnOver starts: started over Claude with VoiceOver off (after a crash), it left VoiceOver
        // off, as it only acted on a switch (4 Oct 2026). Look once, when the start-up has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            if let front = NSWorkspace.shared.frontmostApplication { self?.appActivated(front) }
        }
        Log.info("lead watcher: TurnOver leads in \(config.applications.leadBundles.joined(separator: ", "))\(config.applications.leadEverywhereElse ? " (and everywhere else)" : "")")
        if steamConfirmedLocally {
            Log.info("coexist: Steam Activity trial ready: \(canUseSteamActivity)")
        }
        watchSleepAndLock()
    }

    // MARK: Sleep and the lock screen
    // TurnOver cannot read the login window: if the Mac sleeps or locks while TurnOver leads, VoiceOver is off and
    // the password prompt has no speech at all (6 Oct 2026). VoiceOver comes on first; once unlocked, the app
    // in front decides again.

    private(set) var locked = false
    private var sleepTokens: [NSObjectProtocol] = []
    private var sessionLock = SessionLockObservation()
    private var wakeAwaitingSessionState = false
    private var unlockWaitStartedAt: TimeInterval?
    private var warnedSecureInputAfterUnlock = false

    private func watchSleepAndLock() {
        let ws = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()
        let absences: [(Notification.Name, Notification.Name, SessionLockObservation.Absence, String)] = [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, .sleep, "sleep"),
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, .displaySleep, "display sleep"),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification, .inactiveSession, "user switch")
        ]
        for (away, returned, absence, reason) in absences {
            sleepTokens.append(ws.addObserver(forName: away, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated {
                self?.sessionLock.noteAbsence(absence, now: ProcessInfo.processInfo.systemUptime)
                self?.goingAway(reason)
            } })
            sleepTokens.append(ws.addObserver(forName: returned, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated {
                guard let self else { return }
                self.sessionLock.noteReturn(absence, now: ProcessInfo.processInfo.systemUptime)
                if absence == .inactiveSession {
                    self.back("session active")
                } else {
                    // An unlocked snapshot immediately after wake can precede the lock screen coming up.
                    DispatchQueue.main.asyncAfter(deadline: .now() + SessionLockObservation.wakeDelay) { [weak self] in
                        self?.pollScreenLock(woke: true)
                    }
                }
            } })
        }
        sleepTokens.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                SystemPrompts.shared.screenDidLock()
                self.sessionLock.noteLockNotification()
                self.goingAway("lock")
            }
        })
        sleepTokens.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A verified unlock resets the observation so a quick relock can be picked up between polls.
                if Self.currentSession?.locked == false { _ = self.sessionLock.observe(false, watcherLocked: false) }
                self.back("unlocked")
            }
        })
    }

    private static var currentSession: (locked: Bool, onConsole: Bool?)? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        let locked = (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
        let onConsole = (session["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue
        return (locked, onConsole)
    }

    var sessionAvailable: Bool {
        sessionLock.canResume(sessionLocked: Self.currentSession?.locked, now: ProcessInfo.processInfo.systemUptime)
    }

    static var screenIsLocked: Bool { currentSession?.locked ?? false }

    /// The lock window appeared without a TurnOver lock notice on 22 Nov 2026 (#361).
    func pollScreenLock(woke: Bool = false) {
        if woke { wakeAwaitingSessionState = true }
        // The next regular poll can finish a wake check if the session is temporarily unavailable.
        guard let session = Self.currentSession else { return }
        if Coexist.on, !sessionLock.absences.isEmpty {
            var displayAwake: Bool?
            if sessionLock.absences.contains(.displaySleep) || sessionLock.absences.contains(.sleep) {
                let display = CGMainDisplayID()
                displayAwake = CGDisplayIsOnline(display) != 0 && CGDisplayIsAsleep(display) == 0
            }
            if sessionLock.reconcileAbsences(onConsole: session.onConsole, displayAwake: displayAwake,
                                             now: ProcessInfo.processInfo.systemUptime) {
                wakeAwaitingSessionState = true
            }
        }
        let checkingWake = wakeAwaitingSessionState
        wakeAwaitingSessionState = false
        if session.locked {
            unlockWaitStartedAt = nil
            warnedSecureInputAfterUnlock = false
            SystemPrompts.shared.screenDidLock()
        }
        switch sessionLock.observe(session.locked, watcherLocked: locked) {
        case .lock: goingAway("lock detected by session")
        case .unlock: back("unlock detected by session")
        case nil:
            if checkingWake, !session.locked { back("woke, not locked") }
        }
    }

    /// The lock turned VoiceOver on (not the user): the notice of it may arrive only after the wake, minutes later,
    /// before or after the unlock. Pending until that notice is taken (`takeLockVoiceOverOn`) or VoiceOver goes off.
    private var lockTurnedVoiceOverOn = false
    /// Each lock starts a new cycle; a wait from an earlier unlock stands down when it sees a newer one.
    private var lockCycle = 0
    // #204: ownership survives a failed off request. Only observed success or a new reader choice clears it.
    private var wakeRestoration = WakeRestoration()
    private var wakeHandoverGeneration: Int?
    private var wakeWatchGeneration: Int?

    private func retireWakeHandover() {
        if wakeHandoverGeneration == handOverGeneration { handOverGeneration &+= 1 }
        wakeHandoverGeneration = nil
        // A retired request is no longer under way: a later lock notice asks again (Codex's review, 14 Nov 2026: the
        // abandoned poll never answers, and the next notice would have stood down for nothing).
        lockRequest.answered()
    }

    private func cancelWakeRestoration() {
        retireWakeHandover()
        wakeWatchGeneration = nil
        wakeRestoration.cancel()
    }

    private var wakeReadiness: WakeRestoration.Readiness {
        .init(locked: locked || Self.screenIsLocked, secureInput: IsSecureEventInputEnabled(),
              ordinaryForeground: NSWorkspace.shared.frontmostApplication?.activationPolicy == .regular,
              suspended: suspended, inputGranted: InputAccess.granted, coexisting: Coexist.on,
              automaticAppSwitching: config.applications.switchesAsAppsChange, voiceOverReady: HandOver.voiceOverReading)
    }

    /// Returns true while this owned restoration, rather than ordinary app-switch policy, decides the reader.
    private func restoreAfterWakeIfNeeded() -> Bool {
        guard wakeRestoration.pending else { return false }
        if suspended || Coexist.on || config.applications.switchesAsAppsChange {
            cancelWakeRestoration()
            return false
        }
        watchWakeRestoration()   // a later activation can restart readiness polling after the earlier window
        if !NSWorkspace.shared.isVoiceOverEnabled {
            // The lock may have issued an asynchronous VoiceOver start that has not arrived yet. A still-off
            // snapshot cannot complete that ownership; a later on notification resumes the bounded watch.
            guard wakeRestoration.voiceOverWasObservedOn else { return true }
            cancelWakeRestoration()   // an owned lock-on fallback must not turn it back on later
            initialTakeOverPending = false
            return false
        }
        wakeRestoration.observedVoiceOverOn()
        guard let attempt = wakeRestoration.beginAttempt(readiness: wakeReadiness, now: ProcessInfo.processInfo.systemUptime) else { return true }
        Log.info("lead watcher: restoring TurnOver after the lock, attempt \(attempt.number)")
        handOver(voiceOverOn: false, preservingWakeIntent: true, whileAllowed: { [weak self] in
            guard let self else { return false }
            return self.wakeRestoration.isCurrent(attempt) && self.wakeReadiness.canRestore
        }, completion: { [weak self] observedOff in
            guard let self, self.wakeRestoration.isCurrent(attempt) else { return }
            self.wakeRestoration.finishAttempt(attempt, succeeded: observedOff, now: ProcessInfo.processInfo.systemUptime)
            self.wakeHandoverGeneration = nil
            if observedOff { self.initialTakeOverPending = false }
        })
        return true
    }

    /// A finite polling window covers secure input, delayed foreground readiness and transient handover failure.
    /// After it ends, ownership remains available to a later app activation, within the same three-attempt cap.
    private func watchWakeRestoration() {
        guard wakeRestoration.pending, wakeRestoration.attempts < 3, !locked else { return }
        let generation = wakeRestoration.generation
        guard wakeWatchGeneration != generation else { return }
        wakeWatchGeneration = generation
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        func check() {
            guard self.wakeWatchGeneration == generation, self.wakeRestoration.generation == generation else { return }
            guard self.wakeRestoration.pending, !self.locked else { self.wakeWatchGeneration = nil; return }
            _ = self.restoreAfterWakeIfNeeded()
            guard self.wakeWatchGeneration == generation, self.wakeRestoration.generation == generation else { return }
            guard self.wakeRestoration.pending, self.wakeRestoration.attempts < 3,
                  ProcessInfo.processInfo.systemUptime < deadline else {
                self.wakeWatchGeneration = nil
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { check() }
    }

    /// The "VoiceOver is on" notice just came: was it the lock's own? Taken once.
    func takeLockVoiceOverOn() -> Bool {
        guard lockTurnedVoiceOverOn else { return false }
        lockTurnedVoiceOverOn = false
        return true
    }

    /// The lock screen's request for VoiceOver: made once for a burst of sleep and lock notices.
    private var lockRequest = LockVoiceOverRequest()

    private func goingAway(_ why: String) {
        wakeAwaitingSessionState = false
        unlockWaitStartedAt = nil
        warnedSecureInputAfterUnlock = false
        // Find's prompt does not wait behind the lock for letters typed after it (18 Nov 2026).
        FindPrompt.shared.close(because: why)
        // Sleep's second notice, while the first one's request for VoiceOver is under way: toggled again, VoiceOver went
        // on and straight off behind the lock (13 Nov 2026). It leaves the first request, and its checks, to finish.
        if locked, lockRequest.isUnderWay(now: ProcessInfo.processInfo.systemUptime) {
            Log.info("lead watcher: \(why); VoiceOver is already being turned on for the lock screen")
            return
        }
        locked = true
        lockCycle += 1
        // Retire a pending off-toggle even if VoiceOver is already on and the early return below is taken.
        retireWakeHandover()
        wakeWatchGeneration = nil
        let voiceOverWasEnabled = NSWorkspace.shared.isVoiceOverEnabled
        wakeRestoration.lock(readerWasActive: turnOverActive(), voiceOverAlreadyOn: voiceOverWasEnabled, suspended: suspended)
        Watchdog.shared.noteAsleepOrLocked()
        if Coexist.on, turnOverActive(), !suspended { resumeAfterSystem = true }
        if voiceOverWasEnabled, HandOver.voiceOverRunning {
            // 10 Dec 2026: VoiceOver already running can still be muted behind the lock.
            if Coexist.on { yieldForSystem() }
            Log.info("lead watcher: \(why); VoiceOver already on")
            return
        }
        Log.info("lead watcher: \(why); VoiceOver on for the lock screen")
        if !voiceOverWasEnabled { lockTurnedVoiceOverOn = true }
        lockRequest.start(now: ProcessInfo.processInfo.systemUptime)
        handOver(voiceOverOn: true, preservingWakeIntent: true, completion: { [weak self] _ in self?.lockRequest.answered() })
    }

    /// The Mac was unlocked and secure input is off: the app checks that a reader is on (TurnOverApp).
    var onUnlockedAndFree: (() -> Void)?

    func allowManualTakeoverAfterUnlockTimeout() -> Bool {
        guard locked, warnedSecureInputAfterUnlock, sessionAvailable else { return false }
        finishUnlock()
        return true
    }

    private func back(_ why: String) {
        guard !Coexist.on || sessionAvailable else {
            wakeAwaitingSessionState = true
            return
        }
        guard locked else { Watchdog.shared.noteAwake(); return }
        let sessionLocked = Self.currentSession?.locked
        let now = ProcessInfo.processInfo.systemUptime
        if sessionLocked == false, unlockWaitStartedAt == nil {
            unlockWaitStartedAt = now
            let cycle = lockCycle
            for delay in [SessionLockObservation.unlockSettleDelay, SessionLockObservation.secureInputWaitLimit] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.lockCycle == cycle, self.unlockWaitStartedAt == now else { return }
                    self.back(why)
                }
            }
        }
        let readiness = SessionLockObservation.unlockReadiness(sessionLocked: sessionLocked,
                                                                secureInput: IsSecureEventInputEnabled(),
                                                                elapsed: now - (unlockWaitStartedAt ?? now))
        switch readiness {
        case .awaitingSession, .settling, .awaitingKeyboard:
            wakeAwaitingSessionState = true
            return
        case .timedOut:
            wakeAwaitingSessionState = true
            guard !warnedSecureInputAfterUnlock else { return }
            warnedSecureInputAfterUnlock = true
            // 10 Dec 2026, the CoExist audit review: the usual session poll can recover once secure input clears.
            Log.warning("lead watcher: \(why); secure input still on after 15 s")
            // Not when TurnOver is off by its own key (the third audit review, 10 Dec 2026).
            if !suspended { Speech.speakUnlockWarning(String(localized: "TurnOver waits: secure input is on", comment: "Spoken when secure input stays on for 15 seconds after unlocking")) }
            return
        case .ready:
            finishUnlock()
        }
        Log.info("lead watcher: \(why); secure input is off")
        if wakeRestoration.pending, !Coexist.on, !config.applications.switchesAsAppsChange {
            watchWakeRestoration()
            return
        }
        cancelWakeRestoration()   // automatic app switching owns the remaining path
        let cycle = lockCycle
        onUnlockedAndFree?()
        // The app in front decides; while it is still the login window or another agent (no ordinary app has come
        // to the front yet), looked at again every half second for ten seconds, since no app switch may follow.
        // A newer lock, or secure input back on (a second lock screen): this wait stands down; the next unlock
        // starts its own (a code review, 26 Oct 2026).
        let looking = Date()
        func decide() {
            guard cycle == self.lockCycle, !self.locked, !IsSecureEventInputEnabled() else { return }
            let front = NSWorkspace.shared.frontmostApplication
            guard let front, front.activationPolicy == .regular else {
                if Date().timeIntervalSince(looking) < 10 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { decide() }
                }
                return   // a deadline is never evidence that an ordinary app is ready
            }
            self.appActivated(front)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { decide() }
    }

    private func finishUnlock() {
        unlockWaitStartedAt = nil
        warnedSecureInputAfterUnlock = false
        wakeAwaitingSessionState = false
        Watchdog.shared.noteAwake()
        locked = false
        initialTakeOverPending = true   // the lock gave VoiceOver the Mac; the app in front is taken again once (22 Oct 2026)
        // The lock's own VoiceOver was no yielding by hand. Its "VoiceOver is on" notice came only after the wake, a
        // quarter of an hour after the lock's three-second window, and was taken as the user's choice: TurnOver never
        // came back after the unlock until it was quit and started (25 and 26 Oct 2026, three mornings running).
        // The flag itself stays until the notice comes (it can come after this unlock, too).
        if lockTurnedVoiceOverOn { yieldedToVoiceOverByHand = false }
    }

    /// Input Monitoring has just been granted: look at the application in front again.
    func inputMonitoringGranted() {
        warnedNoInput = false
        initialTakeOverPending = true   // the take-over that waited for the permission
        if let front = NSWorkspace.shared.frontmostApplication { appActivated(front) }
    }

    /// Does TurnOver lead in this application?
    /// TurnOver off by Command Control Period while coexisting: still running, VoiceOver has every app.
    var suspended = false {
        didSet { if suspended { resumeAfterSystem = false; cancelWakeRestoration() } }
    }
    /// VoiceOver turned on by hand while TurnOver read (not coexisting): TurnOver stepped back by the swap setting and
    /// does not take the next app by itself. Cleared when VoiceOver goes off or TurnOver is turned on by its key.
    var yieldedToVoiceOverByHand = false {
        didSet { if yieldedToVoiceOverByHand { cancelWakeRestoration() } }
    }
    /// Without readers per app, TurnOver takes the app in front once: at launch, and again once Input Monitoring is
    /// granted. After that an app change changes nothing; a hand-over to VoiceOver by its command stands.
    var initialTakeOverPending = true
    private var resumeAfterSystem = false
    var watchingSystemReturn: Bool { resumeAfterSystem || turnOverActive() }

    func systemOwnsForeground(_ app: NSRunningApplication?) -> Bool {
        guard Coexist.on else { return false }
        if SystemPrompts.shared.ownsPromptsForVoiceOver { return true }
        guard let app else { return false }
        let bundle = Self.readerBundle(app)
        let available = HandOver.voiceOverReading || gameAtToggle != nil
        guard available else { return false }
        if LeadPolicy.prefersVoiceOver(bundle) || SystemPrompts.isProtected(app.processIdentifier) { return true }
        return app.activationPolicy != .regular && bundle != Bundle.main.bundleIdentifier
            && gameAtToggle == nil && !LeadPolicy.turnsVoiceOverOff(bundle: bundle)
    }

    func promptOwnershipChanged(_ owns: Bool) {
        if owns { yieldForSystem() }
        else if let front = NSWorkspace.shared.frontmostApplication { appActivated(front) }
    }

    private func yieldForSystem() {
        InputManager.directPid = nil
        if turnOverActive(), !suspended { resumeAfterSystem = true }
        if !HandOver.voiceOverReading && gameAtToggle != nil {
            handOver(voiceOverOn: true)
        } else if turnOverActive() {
            onCoexistLead?(false)
        }
    }

    // 10 Dec 2026, the CoExist audit review: a delayed VoiceOver start must respect the app being driven now.
    func coexistRestoreForeground(_ app: NSRunningApplication?) -> CoexistSuspension.Foreground {
        guard let app, !suspended, !locked, sessionAvailable, InputAccess.granted,
              !systemOwnsForeground(app) else { return .ordinary }
        let directKey = InputManager.directKey(bundle: app.bundleIdentifier, name: app.localizedName)
        if app.activationPolicy == .regular, config.applications.directApps.contains(directKey) { return .direct }
        if let game = Games.leadKey(for: app), shouldLead(game) { return .game }
        return .ordinary
    }

    func shouldLead(_ bundle: String) -> Bool {
        if suspended { return false }
        if LeadPolicy.prefersVoiceOver(bundle), !Coexist.on || HandOver.voiceOverReading || gameAtToggle != nil { return false }
        // A direct app: TurnOver's key tap sends its keys, so TurnOver leads (and says nothing there).
        if config.applications.directApps.contains(bundle) { return InputAccess.granted }
        if bundle == Bundle.main.bundleIdentifier { return false }
        // TurnOver's own Settings window is always TurnOver's to read (18 Oct 2026).
        if bundle == "com.turnover.settings" { return !suspended }
        // With VoiceOver off by hand or missing, TurnOver covers every app (19 Oct 2026).
        // When a listed app owns the off switch, the next app's usual reader decides the hand-back.
        if Coexist.on, gameAtToggle == nil, !HandOver.voiceOverReading { return true }
        // Without Input Monitoring TurnOver cannot take its keys: leading would leave a reader that cannot be driven.
        // VoiceOver keeps every application until it is granted (E11, 4 Oct 2026).
        guard InputAccess.granted else {
            if !warnedNoInput { warnedNoInput = true; Log.error("lead watcher: no Input Monitoring; VoiceOver keeps every application") }
            return false
        }
        // TurnOver leads only where it is supported; VoiceOver has the rest (Edition).
        // A game (Steam, a Windows game in a CrossOver bottle) is TurnOver's while game speech is on (Games.swift).
        // VoiceOver everywhere: TurnOver steps back from every app (Command Control Comma, A).
        // The rules themselves are LeadPolicy.leads (pure, with a table test); this gathers what they need.
        let saved = bundle == Games.steamHelperBundle ? Games.steamBundle : bundle
        return LeadPolicy.leads(.init(gameLeads: Games.leads(bundle), pin: pins[bundle] ?? pins[saved],
                                      leadMode: config.applications.effectiveLeadMode, supported: Edition.supports(bundle),
                                      inVoiceOverList: config.applications.effectiveVoiceOverBundles.contains(bundle)
                                          || config.applications.effectiveVoiceOverBundles.contains(saved),
                                      inLeadList: config.applications.leadBundles.contains(bundle),
                                      explicitlyWithVoiceOver: config.applications.explicitlyWithVoiceOver(bundle)
                                          || config.applications.explicitlyWithVoiceOver(saved)))
    }

    private var gameActivations = GameActivations<NSRunningApplication>()

    // 11 Dec 2026: direct-app and VoiceOver keys can bypass InputManager, and either mouse
    // button can select another app in the Dock. Read session counters and event ages here on main.
    private func gameInput() -> GameInputSnapshot {
        // 11 Dec 2026: hardware input only. The combined session state also counts keys that TurnOver and VoiceOver
        // post themselves (CoExist quieting VoiceOver as Steam arrived), which read as the person acting.
        func count(_ type: CGEventType) -> UInt32 {
            CGEventSource.counterForEventType(.hidSystemState, eventType: type)
        }
        func secondsSince(_ type: CGEventType) -> TimeInterval {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
        }
        return GameInputSnapshot(readerKey: InputManager.lastKeyDownAt, keys: count(.keyDown),
                                 modifiers: count(.flagsChanged), leftClicks: count(.leftMouseDown),
                                 rightClicks: count(.rightMouseDown),
                                 commandDown: CGEventSource.flagsState(.hidSystemState).contains(.maskCommand),
                                 modifierDown: !CGEventSource.flagsState(.hidSystemState)
                                     .intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty,
                                 // 11 Dec 2026: a held Command Tab ends with Command's release, which can come
                                 // well after Tab itself, so a modifier change counts as the moment of choice too.
                                 secondsSinceKeyOrClick: min(secondsSince(.keyDown), secondsSince(.flagsChanged),
                                                             secondsSince(.leftMouseDown), secondsSince(.rightMouseDown)))
    }

    private func gameLaunchEvidence(_ app: NSRunningApplication, afterSteamSince since: Date?, now: Date) -> GamePutBack.LaunchEvidence {
        let bundle = app.bundleIdentifier
        guard app.activationPolicy == .regular, bundle?.hasPrefix("com.valvesoftware.") != true else { return .none }
        let clients = NSRunningApplication.runningApplications(withBundleIdentifier: Games.steamBundle)
        let steamPIDs = Set(clients.map(\.processIdentifier))
        if GamePutBack.hasSteamAncestor(app.processIdentifier, clients: steamPIDs, parent: SpeechPortSender.parent(of:)) {
            return .steamAncestor
        }
        guard !clients.isEmpty, InputManager.lastKeyIdentifier == "kb:enter" else { return .none }
        let enter = InputManager.lastKeyDownAt
        // A later key can have gone straight to the game or to the system switcher.
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) >= now.timeIntervalSince(enter) else { return .none }
        // 11 Dec 2026: Enter on a Steam news or store link can launch a browser. Only look up
        // the app lists and HTTPS handler for a new process that actually matches the Play timing.
        return GamePutBack.playLaunchEvidence(steamFrontSince: since, enterAt: enter, launchedAt: app.launchDate, now: now,
                                              knownRegularApp: isKnownRegularApp(app), isDefaultBrowser: isDefaultHTTPSBrowser(app))
    }

    private func isKnownRegularApp(_ app: NSRunningApplication) -> Bool {
        if Games.isGame(app) { return false }
        let apps = config.applications
        let bundle = app.bundleIdentifier
        let directKey = InputManager.directKey(bundle: bundle, name: app.localizedName)
        if apps.directApps.contains(directKey) { return true }
        guard let bundle else { return false }
        return apps.voiceOverBundles.contains(bundle) || pins[bundle] != nil || Edition.supports(bundle) ||
            Edition.experimentalApps.contains(bundle) || AppModuleHandler.shared.moduleType(for: bundle) != nil
    }

    private func isDefaultHTTPSBrowser(_ app: NSRunningApplication) -> Bool {
        guard let httpsURL = URL(string: "https://example.com"),
              let browserURL = NSWorkspace.shared.urlForApplication(toOpen: httpsURL) else { return false }
        if let appURL = app.bundleURL, appURL.resolvingSymlinksInPath() == browserURL.resolvingSymlinksInPath() {
            return true
        }
        guard let bundle = app.bundleIdentifier else { return false }
        return Bundle(url: browserURL)?.bundleIdentifier == bundle
    }

    // The helper also hosts ordinary Steam windows. Require both window identities before
    // correcting a client bounce. Missing accessibility data never counts as a blank title.
    private func blankSteamOverBigPicture(_ client: NSRunningApplication, at now: Date) -> Bool {
        guard client.bundleIdentifier == Games.steamBundle, let visit = gameActivations.visit,
              visit.target == .bigPicture, visit.requested == nil,
              (0..<0.5).contains(now.timeIntervalSince(visit.arrived)),
              !gameInput().acted(since: visit.input) else { return false }
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        let steam = AXUIElementCreateApplication(client.processIdentifier)
        let helper = AXUIElementCreateApplication(visit.app.processIdentifier)
        AXUIElementSetMessagingTimeout(steam, 0.05)
        AXUIElementSetMessagingTimeout(helper, 0.05)
        guard let focused = attribute(steam, kAXFocusedWindowAttribute) ?? attribute(steam, kAXMainWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID(),
              attribute(focused as! AXUIElement, kAXTitleAttribute) as? String == "",
              let windows = attribute(helper, kAXWindowsAttribute) as? [AXUIElement] else { return false }
        return windows.contains { window in
            guard let title = attribute(window, kAXTitleAttribute) as? String,
                  title.localizedCaseInsensitiveContains("Big Picture") else { return false }
            return attribute(window, kAXMinimizedAttribute) as? Bool == false
        }
    }

    /// Only a workspace activation opens a visit. Settling the reader or looking at the same
    /// window again must not reset the clock or forget a key that has already gone down.
    private func handleGameActivation(_ app: NSRunningApplication) -> Bool {
        let now = Date()
        let input = gameInput()
        let isFrontmost = NSWorkspace.shared.frontmostApplication == app
        guard Coexist.on else {
            if isFrontmost { gameActivations.endVisit() }
            return false
        }
        let newcomer: GamePutBack.Newcomer
        switch app.bundleIdentifier {
        case Games.steamBundle: newcomer = .steam
        case Games.steamHelperBundle: newcomer = .steamHelper
        case "com.apple.finder": newcomer = .finder
        default: newcomer = .other
        }
        var previousVisit = gameActivations.visit
        var decision: GamePutBack.Decision = .leave
        defer {
            let target = previousVisit.map { String(describing: $0.target) } ?? "none"
            let seconds = previousVisit.map { now.timeIntervalSince($0.arrived) } ?? 0
            let keySince = previousVisit.flatMap { input.actedBecause(since: $0.input) } ?? "none"
            Log.io("games: \(newcomer) after \(target), \(String(format: "%.3f", seconds))s, acted \(keySince), decision \(decision)")
        }
        guard isFrontmost else { return false }
        // 11 Dec 2026: Finder took Big Picture's place with VoiceOver already off.
        guard !suspended, !locked else {
            gameActivations.endVisit()
            return false
        }
        // The activation and termination notifications can arrive in either order.
        if let game = gameActivations.launchedGame?.app, game.isTerminated { gameActivations.terminated(game) }
        if let game = gameActivations.visit?.app, game.isTerminated { gameActivations.terminated(game) }
        previousVisit = gameActivations.visit
        let bundle = Self.readerBundle(app)
        decision = gameActivations.activate(app, newcomer: newcomer, at: now, input: input,
                                            gameLeads: Games.leads(bundle),
                                            blankSteamOverBigPicture: blankSteamOverBigPicture(app, at: now)) { since in
            gameLaunchEvidence(app, afterSteamSince: since, now: now)
        }
        // A newly launched native game can have an ordinary bundle ID. Let it take the front from Steam.
        if gameActivations.visit?.app == app, gameActivations.visit?.target == .steamGame,
           !LeadPolicy.turnsVoiceOverOff(bundle: bundle) {
            inputAtGameToggle = nil
        }
        if putBackAfterVoiceOverQuit(from: app, bundle: bundle) { return true }
        switch decision {
        case .leave: return false
        case .limitReached:
            Log.info("coexist: Steam or game focus recovery reached its retry limit")
            return false
        case .waiting: return true
        case .putBack, .raiseBigPicture:
            guard let visit = gameActivations.visit, NSWorkspace.shared.frontmostApplication == app,
                  !gameInput().acted(since: visit.input) else { return false }
            let requested = Date()
            let raiseBigPicture = decision == .raiseBigPicture
            gameActivations.didRequest(at: requested, raiseBigPicture: raiseBigPicture)
            Log.info("coexist: \(app.localizedName ?? "an app") came forward by itself; putting \(visit.app.localizedName ?? "the game") back")
            AXHandler.shared.holdForGame(pid: visit.app.processIdentifier, for: 1.0)
            bringGameForward(visit, from: app, raiseBigPicture: raiseBigPicture)
            // macOS can refuse a background activation. When the speech hold ends, also
            // restore key routing and reader ownership for the app actually in front.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) { [weak self] in
                guard let self, self.gameActivations.visit?.arrived == visit.arrived,
                      self.gameActivations.lastRequest == requested,
                      let front = NSWorkspace.shared.frontmostApplication,
                      front != visit.app, KeyboardHandler.frontPid != front.processIdentifier else { return }
                self.appActivated(front)
            }
            return true
        }
    }

    private func bringGameForward(_ visit: GameActivations<NSRunningApplication>.Visit,
                                  from newcomer: NSRunningApplication, raiseBigPicture: Bool) {
        let game = visit.app
        func stillWanted() -> Bool {
            let now = Date()
            guard !game.isTerminated, !gameInput().acted(since: visit.input),
                  GamePutBack.isWithinPutBackWindow(secondsSinceGame: now.timeIntervalSince(visit.arrived),
                      secondsSinceRequest: visit.requested.map { now.timeIntervalSince($0) },
                      raiseBigPicture: raiseBigPicture) else { return false }
            let front = NSWorkspace.shared.frontmostApplication
            return front == newcomer || front == game
        }
        guard stillWanted() else { return }
        // Reopen the Steam client by its registered URL. The self-updated copy inside Library was refused
        // as corrupt in trial 5 (10 Dec 2026). Big Picture and games are activated directly.
        if !raiseBigPicture, game.bundleIdentifier == Games.steamBundle,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Games.steamBundle),
           !url.path.contains("/Library/Application Support/") {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            guard stillWanted() else { return }
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                if let error { Log.warning("coexist: could not bring Steam forward: \(error.localizedDescription)") }
            }
            return
        }

        let ax = AXUIElementCreateApplication(game.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        guard stillWanted() else { return }
        if raiseBigPicture {
            if AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success,
               stillWanted() { game.activate() }
        } else if !game.activate(), stillWanted() {
            AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        // The window lookup can take time. A key or an unrelated app arriving during it wins.
        var window: CFTypeRef?
        if stillWanted(), AXUIElementCopyAttributeValue(ax, kAXMainWindowAttribute as CFString, &window) == .success,
           let window, CFGetTypeID(window) == AXUIElementGetTypeID(), stillWanted() {
            AXUIElementPerformAction(window as! AXUIElement, kAXRaiseAction as CFString)
        }
    }

    /// 16 Oct and 11 Dec 2026: quitting VoiceOver can return focus to the app it started over.
    /// Keep ownership of the off switch until VoiceOver returns. Only the focus correction is consumed.
    private var gameAtToggle: NSRunningApplication?
    private var gameToggleAt = Date.distantPast
    private var inputAtGameToggle: GameInputSnapshot?
    private var handBackWhenVoiceOverReads: (() -> Void)?

    func coexistVoiceOverBackOn() {
        guard let game = gameAtToggle, HandOver.voiceOverReading else { return }
        Log.info("coexist: VoiceOver back on after \(game.localizedName ?? "an app")")
        gameAtToggle = nil
        inputAtGameToggle = nil
        let handBack = handBackWhenVoiceOverReads
        handBackWhenVoiceOverReads = nil
        handBack?()
    }

    static func readerBundle(_ app: NSRunningApplication) -> String {
        app.bundleIdentifier ?? Games.leadKey(for: app) ?? ""
    }

    private var lastSteamActivity: Bool?
    private var steamConfirmedLocally: Bool { UserDefaults.standard.bool(forKey: "steamNavigationActivityTrial") }
    private var usesVoiceOverSpeech: Bool { Speech.usesVoiceOverVoice }
    private var canUseSteamActivity: Bool {
        usesVoiceOverSpeech && VoiceOverSettings.appleScriptEnabled() != false
            && VoiceOverSettings.steamNavigationActivity(confirmedLocally: steamConfirmedLocally)
    }

    private func coexistToggle(for bundle: String, turnOverLeads: Bool) -> Bool? {
        guard Coexist.on else { return nil }
        var steamActivity = false
        if turnOverLeads, bundle == Games.steamBundle || bundle == Games.steamHelperBundle {
            steamActivity = canUseSteamActivity
            if lastSteamActivity != steamActivity {
                Log.info("coexist: Steam navigation Activity " + (steamActivity ? "active" : "unavailable"))
                lastSteamActivity = steamActivity
            }
        }
        return LeadPolicy.coexistToggle(bundle: bundle, turnOverLeads: turnOverLeads,
            voiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled, offForApp: gameAtToggle != nil,
            steamActivity: steamActivity, usesVoiceOverSpeech: usesVoiceOverSpeech)
    }

    private func putBackAfterVoiceOverQuit(from app: NSRunningApplication, bundle: String) -> Bool {
        guard let game = gameAtToggle, inputAtGameToggle != nil, !game.isTerminated,
              app != game, !LeadPolicy.turnsVoiceOverOff(bundle: bundle),
              NSWorkspace.shared.frontmostApplication == app, sessionAvailable, !HandOver.shutdown.begun,
              GamePutBack.takeAfterVoiceOverQuit(inputAtToggle: &inputAtGameToggle,
                  secondsSinceToggle: Date().timeIntervalSince(gameToggleAt), input: gameInput()) else { return false }
        Log.info("coexist: \(app.localizedName ?? "an app") came forward by itself after VoiceOver's quit; back to \(game.localizedName ?? "the game")")
        Speech.cancel()
        putGameBack(game)
        return true
    }

    func look(at app: NSRunningApplication) { appActivated(app) }
    private func appActivated(_ app: NSRunningApplication, activationNotice: Bool = false) {
        Log.info("lead watcher: front app changed to \(app.localizedName ?? "an app")")   // 10 Dec 2026, to time the hand-over
        if activationNotice, Coexist.on, NSWorkspace.shared.frontmostApplication != app { return }
        if systemOwnsForeground(app) { yieldForSystem(); return }
        if activationNotice, handleGameActivation(app) { return }
        let bundle = Self.readerBundle(app)
        if Coexist.on, gameAtToggle != nil, LeadPolicy.turnsVoiceOverOff(bundle: bundle), shouldLead(bundle) {
            gameAtToggle = app   // Steam → Big Picture → game shares one off switch and the original six-second window.
        }
        // Keys sent to the game's process alone trapped Command Tab in Big Picture (16 Oct 2026).
        KeyboardHandler.redirectPid = nil
        KeyboardHandler.frontPid = app.processIdentifier
        KeyboardHandler.frontAppEpoch &+= 1   // a waiting first arrow of the Quick Nav chord is dropped (15 Nov 2026)
        // TurnOver's own windows (the update window, alerts) are VoiceOver's: TurnOver does not read itself. A menu-bar
        // app is not a regular one, so it is let through here by name; it went unread (5 Oct 2026, the update window).
        let own = app.bundleIdentifier == Bundle.main.bundleIdentifier
        // A direct app (Command Control Comma, D): its keys straight to it, TurnOver quiet; TurnOver must lead there, as
        // its key tap is what sends them. Any other app clears it.
        let directKey = InputManager.directKey(bundle: app.bundleIdentifier, name: app.localizedName)
        let direct = app.activationPolicy == .regular && config.applications.directApps.contains(directKey)
        InputManager.directPid = direct && !suspended ? app.processIdentifier : nil
        if direct { Log.info("lead watcher: \(app.localizedName ?? directKey) is direct: its keys go straight to it") }
        decideReader(for: app, own: own, direct: direct, directKey: directKey)
    }

    /// 10 Dec 2026, the CoExist audit: the app that came forward skipped its own reader decision for the game's return.
    /// A return macOS refuses, or that has not happened a moment later, left that app with the game's reader (VoiceOver
    /// off). Then the put-back stands down and the app really in front gets its own reader.
    private func putGameBack(_ game: NSRunningApplication) {
        let armedAt = gameToggleAt
        let refused = { [weak self] (why: String) in
            guard let self, !HandOver.shutdown.begun, !self.locked, !self.suspended, self.sessionAvailable,
                  self.gameAtToggle == game, self.gameToggleAt == armedAt else { return }
            guard let front = NSWorkspace.shared.frontmostApplication, front != game else { return }
            Log.warning("coexist: \(game.localizedName ?? "the game") did not come back (\(why)); the app in front gets its own reader")
            if self.handleGameActivation(front) { return }
            self.settler.request("the game's return \(why)")
        }
        guard game.activate() else { refused("was refused"); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { refused("did not happen within 1.5 s") }
    }

    /// Which reader the app in front gets: from an activation, or from the settling check, which looks again without
    /// touching the key routing above (a waiting Quick Nav chord arrow is not dropped by it).
    private func decideReader(for app: NSRunningApplication, own: Bool, direct: Bool, directKey: String) {
        if systemOwnsForeground(app) { yieldForSystem(); return }
        // Update input routing even while a pending wake restoration owns the reader decision.
        if !locked, restoreAfterWakeIfNeeded() { resumeAfterSystem = false; return }
        // A Wine program has no bundle at all (CrossOver runs it through a bare loader stub); game speech gives it a key.
        // A direct program without one (a Godot game run from Terminal) is known by its name.
        // Without readers per app TurnOver reads everywhere, so the first take-over (at launch, or once Input Monitoring
        // is granted) still happens; after it, apps changing hands is only with the switch on (a second reviewer, 22 Oct 2026).
        // Not after VoiceOver was turned on by hand (the swap gave it the Mac): that choice stands until VoiceOver goes
        // off again or TurnOver is turned on by its own key (a second reviewer, 22 Oct 2026).
        // And never by turning VoiceOver off when the swap is off: then TurnOver's own key is the only way it comes on.
        let mayTurnVoiceOverOff = Coexist.on || config.applications.swapWithVoiceOver
        // And never while TurnOver is off by its own key (suspended): an app change then changes nothing.
        let firstTakeOver = !config.applications.perAppReaders && initialTakeOverPending && !suspended && !turnOverActive() && !yieldedToVoiceOverByHand && mayTurnVoiceOverOff
        let returning = resumeAfterSystem && !suspended
        let switchesReader = config.applications.switchesAsAppsChange || firstTakeOver || returning
        let gameKey = Games.leadKey(for: app)
        let bundle = app.bundleIdentifier ?? gameKey ?? (direct ? directKey : "")
        let listed = Coexist.on && LeadPolicy.turnsVoiceOverOff(bundle: bundle)
        let offForApp = Coexist.on && gameAtToggle != nil
        let systemPrompt = app.activationPolicy != .regular && !own && !listed
        // Even with per-app switching disabled, an already active TurnOver needs the native Steam switch.
        guard switchesReader || offForApp || (listed && turnOverActive()),
              (offForApp || !bundle.isEmpty), bundle != "com.apple.VoiceOver",
              offForApp || listed || Games.readerDecisionAdmits(regular: app.activationPolicy == .regular, own: own, gameKey: gameKey) else { return }
        // TurnOver in front with no window of its own showing: a moment's activation macOS reports as a window
        // changes hands (Finder's Command Up and Command Down), not the user moving. Handing over on it put
        // VoiceOver on for a few seconds, which felt like a crash (a tester, 8 Oct 2026).
        if own, !NSApp.windows.contains(where: { $0.isVisible }) { Log.io("lead watcher: TurnOver in front with no window; ignored"); return }
        // TurnOver's own switch to wake an app's accessibility (AppWake): not the user moving, no hand-over.
        guard Date() > AppWake.nudgingUntil else { return }
        // Locked or asleep: VoiceOver keeps the screen until it is unlocked.
        guard !locked else { return }
        // Ordinary muted hand-overs need no delay. Wait for native switches into and out of a listed app.
        let voiceOverEnabled = NSWorkspace.shared.isVoiceOverEnabled
        let toggling = !Coexist.on || !voiceOverEnabled || listed || offForApp
        // Not while anything is moving (Command held for the switcher, a hand-over under way, VoiceOver starting or
        // stopping): one check waits and then decides for whatever app is in front, so the reader settles on the last
        // app alone (18 Nov 2026, seven switches in 40 s). Looked at before "already the right reader", which a
        // VoiceOver still coming on would otherwise answer wrongly. Left alone for good, VoiceOver stayed off in Claude
        // (which TurnOver does not read) until the next switch (4 Oct 2026): the check always decides in the end.
        if toggling, !settleOverride, let moving = HandOverSettle.moving(settleStanding) {
            settler.request("\(app.localizedName ?? bundle) activated while \(moving)")
            return
        }
        let reading = Coexist.on ? turnOverActive() : !voiceOverEnabled
        let lead = !(offForApp && systemPrompt) && (switchesReader ? shouldLead(bundle) : reading && !suspended)
        let nativeChange = coexistToggle(for: bundle, turnOverLeads: lead)
        resumeAfterSystem = false
        guard lead != reading || nativeChange != nil else { return }
        let name = app.localizedName ?? bundle
        Log.info("lead watcher: \(name) is \(lead ? "TurnOver's" : "VoiceOver's")")
        if lead { initialTakeOverPending = false }
        // When the hand-over has its answer, the app in front then is looked at again (it may have changed while VoiceOver
        // was coming or going; Codex's review, 18 Nov 2026). One that ends without its answer ("VoiceOver still changing
        // after 2 s; not toggled") left Safari with the wrong reader until the next switch (18 Nov 2026): it is decided
        // again once per switch, so a hand-over that keeps failing does not loop.
        handOver(voiceOverOn: !lead, whileAllowed: {
            nativeChange == nil || NSWorkspace.shared.frontmostApplication == app
        }, completion: { [weak self] done in
            guard let self else { return }
            if done { self.settler.request("the hand-over for \(name) finished"); return }
            guard !self.settleRetried else { return }
            self.settleRetried = true
            self.settler.request("the hand-over for \(name) did not finish")
        })
    }

    // MARK: Settling before a hand-over (18 Nov 2026; HandOverSettle)

    /// A failed hand-over has been tried again since the last app switch.
    private var settleRetried = false
    /// The hand-over that has posted and not yet had its answer, with a bound in case no answer ever comes (its longest
    /// path: 2 s to settle, 1.2 s for the flag, 12 s for VoiceOver.app).
    private var inFlightGeneration: Int?
    private var inFlightUntil = Date.distantPast
    private var handOverUnderWay: Bool { inFlightGeneration == handOverGeneration && Date() < inFlightUntil }

    private var settleStanding: HandOverSettle.Standing {
        .init(commandHeld: CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand),
              handOverUnderWay: handOverUnderWay,
              voiceOverSettled: NSWorkspace.shared.isVoiceOverEnabled == HandOver.voiceOverRunning,
              sinceLastHandOver: Date().timeIntervalSince(lastHandOverAt))
    }

    /// One check at a time: later activations find it waiting, and it decides for the app in front when it runs.
    private var madeSettler: HandOverSettler?
    private var settler: HandOverSettler {
        if let made = madeSettler { return made }
        let made = makeSettler()
        madeSettler = made
        return made
    }
    private func makeSettler() -> HandOverSettler { HandOverSettler(
        standing: { [unowned self] in self.settleStanding },
        now: { ProcessInfo.processInfo.systemUptime },
        schedule: { delay, body in Task { @MainActor in try? await Task.sleep(for: .seconds(delay)); body() } },
        decide: { [unowned self] unsettled in
            guard let front = NSWorkspace.shared.frontmostApplication else { return }
            // Only if the front app's routing is already set (an activation for it was seen): else it decides itself.
            guard KeyboardHandler.frontPid == front.processIdentifier else { self.appActivated(front); return }
            let own = front.bundleIdentifier == Bundle.main.bundleIdentifier
            let directKey = InputManager.directKey(bundle: front.bundleIdentifier, name: front.localizedName)
            let direct = front.activationPolicy == .regular && config.applications.directApps.contains(directKey)
            self.settleOverride = unsettled
            defer { self.settleOverride = false }
            self.decideReader(for: front, own: own, direct: direct, directKey: directKey)
        },
        log: { Log.io($0) }) }

    /// Past the limit with VoiceOver never settling: decided as before the gate (the hand-over's own checks follow).
    private var settleOverride = false

    /// TurnOver is quitting (the menu, Command Q or stopped from outside): every lead decision still waiting is dropped,
    /// the settling check and a hand-over's own waits alike, so none runs while the quit brings VoiceOver back (Codex's
    /// second review, 18 Nov 2026). Called on main by the app's shutDown, after HandOver.shutdown has begun.
    func stopForShutdown() {
        if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        if let gameTerminationToken { NSWorkspace.shared.notificationCenter.removeObserver(gameTerminationToken) }
        gameActivations.endVisit()
        settler.stop()
        waitingGameHandover = nil
        handOverGeneration += 1   // a hand-over's waits find a newer generation and stop
        inFlightGeneration = nil
        Log.info("lead watcher: quitting; every waiting reader decision dropped")
    }

    /// Post the toggle and time it: the flag flip, and VoiceOver's process appearing or going. Nothing here waits on
    /// the main thread: each wait is a short check repeated by timer (it used to hold the main thread for up to 2 s
    /// of sleeping and 8 s of nested run loop, events and scripts running inside it: E6 audit, 4 Oct 2026). A newer
    /// hand-over cancels the waits of an older one.
    /// Coexisting: TurnOver's own active state, and the switch, from the app (no VoiceOver toggle).
    var turnOverActive: () -> Bool = { false }
    var turnOverReady: () -> Bool = { false }
    var waitingGameHandover: (() -> Void)?
    var onCoexistLead: ((Bool) -> Void)?
    /// A reader choice for an app was saved: coexisting, the Activity's app list follows it (the app).
    var onChoiceSaved: (() -> Void)?
    func handOver(voiceOverOn voiceOverLeads: Bool, preservingWakeIntent: Bool = false,
                  whileAllowed callerAllows: @escaping () -> Bool = { true }, completion: ((Bool) -> Void)? = nil) {
        // An ordinary handover can also be waiting when a new lock arrives. Its old off request stays retired
        // even if a quick lock and unlock both finish before its next callback.
        let cycle = lockCycle
        // TurnOver quitting: the quit brings VoiceOver back, and nothing here may turn it off, or count as a new choice
        // that stops the quit's fallback (ReaderShutdown; Codex's second review, 18 Nov 2026). Looked at before each step.
        // Nor once the person has chosen a reader by VoiceOver's key since it began (HandOverOwnership.mayGoOn).
        let choiceAtStart = manualChoices
        let whileAllowed = { [weak self] in
            guard let self else { return false }
            let mayGoOn = HandOverOwnership.mayGoOn(shutdownBegun: HandOver.shutdown.begun,
                                                    manualChoiceAtStart: choiceAtStart, manualChoiceNow: self.manualChoices)
            guard mayGoOn else { return false }
            return callerAllows() && (voiceOverLeads || (cycle == self.lockCycle && !self.locked && !Self.screenIsLocked
                && !self.systemOwnsForeground(NSWorkspace.shared.frontmostApplication)))
        }
        guard whileAllowed() else { completion?(false); return }
        waitingGameHandover = nil
        if !preservingWakeIntent { cancelWakeRestoration() }
        let front = NSWorkspace.shared.frontmostApplication
        let nativeChange = coexistToggle(for: front.map(Self.readerBundle) ?? "", turnOverLeads: !voiceOverLeads)
        let gameOff = nativeChange == false
        let voiceOverOn = nativeChange ?? voiceOverLeads
        if Coexist.on {
            lastHandOverAt = Date()
            let bringBack = voiceOverLeads && (!NSWorkspace.shared.isVoiceOverEnabled
                || (preservingWakeIntent && !HandOver.voiceOverRunning))
            handBackWhenVoiceOverReads = nil
            // Keep TurnOver available on the way out until VoiceOver can read. Its arrival rechecks the front.
            if !voiceOverLeads || gameAtToggle == nil || HandOver.voiceOverReading || preservingWakeIntent {
                onCoexistLead?(!voiceOverLeads)
            } else {
                // A manual hand-back must also release the keys when automatic app switching is disabled.
                handBackWhenVoiceOverReads = { [weak self] in
                    guard whileAllowed(), NSWorkspace.shared.frontmostApplication == front else { return }
                    self?.onCoexistLead?(false)
                }
            }
            guard nativeChange != nil || bringBack else {
                Log.info("coexist: TurnOver \(voiceOverLeads ? "steps back" : "takes the keys")")
                completion?(true)
                return
            }
            if gameOff, !turnOverReady() {
                // Commit of the keyboard and mute calls this once. A failed or cancelled activation clears it.
                guard turnOverActive() else { completion?(false); return }
                waitingGameHandover = { [weak self] in
                    guard let self, whileAllowed(), NSWorkspace.shared.frontmostApplication == front else {
                        completion?(false)
                        return
                    }
                    self.handOver(voiceOverOn: false, preservingWakeIntent: preservingWakeIntent,
                                  whileAllowed: callerAllows, completion: completion)
                }
                return
            }
            if bringBack, gameAtToggle == nil { Log.info("coexist: VoiceOver was off; back on") }
        }
        Log.info("hand-over: asked for VoiceOver \(voiceOverOn ? "on" : "off") (app in front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"), VoiceOver was \(NSWorkspace.shared.isVoiceOverEnabled ? "on" : "off"), after a hand \(yieldedToVoiceOverByHand), lock \(lockTurnedVoiceOverOn)")
        if Uninstaller.running && !voiceOverOn { completion?(false); return }   // uninstalling: VoiceOver stays on
        HandOver.ownStart.cancel()   // the next change of VoiceOver is this hand-over's, not a start of TurnOver's own
        if !voiceOverOn { ScreenCurtain.noteVoiceOverCurtain() }   // before VoiceOver goes, and its curtain with it
        lastHandOverAt = Date()
        ourChangeUntil = Date().addingTimeInterval(3)
        postedAt = Date()
        wantedOn = voiceOverOn
        secondTogglePosted = false
        handOverGeneration += 1
        HandOver.newChoice()   // a recovery's late fallback stands down
        let generation = handOverGeneration
        if preservingWakeIntent { wakeHandoverGeneration = generation }
        // Under way until its answer, for the settling of app switches (HandOverSettle, 18 Nov 2026).
        inFlightGeneration = generation
        inFlightUntil = Date().addingTimeInterval(20)
        // 10 Dec 2026: the game's native off-toggle must not outlive a failed takeover.
        let canToggle = { [weak self] in
            whileAllowed() && (!gameOff || (Coexist.on && self?.suspended == false && self?.turnOverReady() == true
                                            && NSWorkspace.shared.frontmostApplication == front))
        }
        let finish: (Bool) -> Void = { [weak self] answered in
            if self?.inFlightGeneration == generation {
                self?.inFlightGeneration = nil
                if answered, voiceOverOn, Coexist.on { self?.coexistVoiceOverBackOn() }
                // VoiceOver never went off: the listed app no longer owns the switch, even if the person has moved on
                // (an Opus review, 11 Dec 2026: a stale owner later turned a by-hand off straight back on).
                if gameOff, !answered, HandOver.voiceOverReading {
                    self?.gameAtToggle = nil
                    self?.inputAtGameToggle = nil
                    if canToggle() { self?.onCoexistLead?(false) }
                }
            }
            completion?(answered)
        }
        let t0 = Date()
        let isOn = { NSWorkspace.shared.isVoiceOverEnabled }
        let running = { HandOver.voiceOverRunning }
        // VoiceOver wanted, its flag on and no VoiceOver (crashed, or quit by script): opened, since there is nothing to
        // wait for and the toggle would turn the flag off (a code review, 25 Oct 2026).
        if voiceOverOn, isOn(), !running() {
            Log.info("hand-over: VoiceOver's flag is on but it isn't running; opening it")
            HandOver.openVoiceOver("hand-over")
            inFlightGeneration = nil   // no answer is waited for here; VoiceOver starting is what the settling sees
            return
        }
        // 1. VoiceOver wholly on or wholly off before the toggle (toggling mid-change could leave it off).
        poll(generation, every: 0.05, upTo: 2, whileAllowed: canToggle, until: { isOn() == running() && (!gameOff || self.turnOverReady()) }) { [weak self] settled in
            guard let self else { return }
            guard canToggle() else { finish(false); return }
            if isOn() == voiceOverOn { Log.info("hand-over: VoiceOver already \(voiceOverOn ? "on" : "off")"); finish(true); return }
            // Toggled mid-change, VoiceOver can end up off for good: left for the next activation to try again.
            guard settled else { Log.warning("hand-over: VoiceOver still changing after 2 s; not toggled"); finish(false); return }
            self.ourChangeUntil = Date().addingTimeInterval(3)   // the change about to come is ours, not a pin by hand
            // The shortcut both ways: it flips the flag in about 100 ms. VoiceOver.app is the fallback for on, for when
            // the shortcut doesn't reach macOS (25 Oct 2026); opened first, it took ten seconds to bring VoiceOver
            // (27 Oct 2026, "incredibly slow").
            @MainActor func postToggle(then next: @escaping @MainActor () -> Void) {
                if gameOff, let front {
                    self.gameAtToggle = front
                    self.gameToggleAt = Date()
                    self.inputAtGameToggle = self.gameInput()
                    Log.info("coexist: \(front.localizedName ?? "an app") turns VoiceOver off")
                    // 11 Dec 2026: the maintainer must not hear VoiceOver say it is turning off for a listed app.
                    VoiceOverTap.holdNextReleaseThroughQuit()
                }
                // 11 Dec 2026: without CoExist, VoiceOver's own off announcement is muted too (VoiceOverTap.muteForHandOver):
                // the toggle waits up to 300 ms for the mute, then is posted whether or not it came. CoExist, and VoiceOver
                // coming on, are unchanged.
                guard !voiceOverOn, !Coexist.on else { HandOver.postToggle(); next(); return }
                VoiceOverTap.muteForHandOver(voiceOverReading: HandOver.voiceOverReading) {
                    // Rechecked after the wait; `next` then finds a newer hand-over, a cancellation or VoiceOver already off.
                    guard generation == self.handOverGeneration, canToggle(), isOn() else { next(); return false }
                    self.ourChangeUntil = Date().addingTimeInterval(3)
                    HandOver.postToggle()
                    next()
                    return true
                }
            }
            postToggle {
                // 2. The flag flips.
                self.poll(generation, every: 0.05, upTo: voiceOverOn ? 1.2 : 2, whileAllowed: canToggle, until: { isOn() == voiceOverOn }) { [weak self] flipped in
                    guard let self else { return }
                    guard canToggle() else { finish(false); return }
                    let flagMs = Int(Date().timeIntervalSince(t0) * 1000)
                    if !flipped, voiceOverOn, !isOn(), !running() {
                        Log.info("hand-over: the shortcut did not turn VoiceOver on in \(flagMs) ms; opening VoiceOver.app")
                        self.ourChangeUntil = Date().addingTimeInterval(15)   // a slow start is still ours, not a choice by hand
                        HandOver.openVoiceOver("hand-over")
                        self.poll(generation, every: 0.1, upTo: 12, whileAllowed: canToggle, until: { isOn() && running() }) { came in
                            finish(came)
                            Log.info("hand-over timing: VoiceOver on by VoiceOver.app: \(came ? "reading after \(Int(Date().timeIntervalSince(t0) * 1000)) ms" : "not reading within 12 s")")
                        }
                        return
                    }
                    if !flipped {
                        // Ignored: VoiceOver was still shutting down (or starting) from the last switch, and a toggle then
                        // is swallowed; VoiceOver stayed off in Claude for 6 s (4 Oct 2026). Let it finish, then once more.
                        Log.info("hand-over: VoiceOver did not go \(voiceOverOn ? "on" : "off"); waiting for it to settle, then again")
                        self.poll(generation, every: 0.1, upTo: 6, whileAllowed: canToggle, until: { isOn() == running() }) { settled in
                            guard canToggle() else { finish(false); return }
                            guard isOn() != voiceOverOn else { finish(true); return }
                            guard settled else { Log.warning("hand-over: VoiceOver still changing after 6 s more; not toggled again"); finish(false); return }
                            self.ourChangeUntil = Date().addingTimeInterval(3)   // (a late second toggle was read as the user's choice and pinned the app, 8 Oct 2026)
                            if !voiceOverOn { self.secondTogglePosted = true }   // VoiceOver.app opened only ever brings it on
                            let pollAgain: @MainActor () -> Void = {
                                self.poll(generation, every: 0.05, upTo: 2, whileAllowed: canToggle, until: { isOn() == voiceOverOn }) { again in
                                    finish(again)
                                    Log.info("hand-over: second toggle \(again ? "worked" : "did not work either"): VoiceOver \(isOn() ? "on" : "off")")
                                }
                            }
                            if voiceOverOn { HandOver.openVoiceOver("hand-over, again"); pollAgain() } else { postToggle(then: pollAgain) }
                        }
                        return
                    }
                    finish(true)   // the requested flag state was observed, not merely requested
                    // 3. VoiceOver's process appears or goes (timing only).
                    self.poll(generation, every: 0.05, upTo: 6, until: { running() == voiceOverOn }) { seen in
                        if seen, voiceOverOn, Coexist.on { self.coexistVoiceOverBackOn() }
                        let processMs = Int(Date().timeIntervalSince(t0) * 1000)
                        Log.info("hand-over timing: VoiceOver \(voiceOverOn ? "on" : "off"): flag \(flipped ? "flipped" : "did not flip") in \(flagMs) ms, process \(seen ? "\(processMs) ms" : "not observed within 6 s")")
                    }
                }
            }
        }
    }
    private var handOverGeneration = 0

    /// Check `condition` every `interval` on the main queue, up to `limit` seconds, then call `done` with whether it
    /// came true; nothing if a newer hand-over has started meanwhile.
    private func poll(_ generation: Int, every interval: Double, upTo limit: Double,
                      whileAllowed: @escaping () -> Bool = { true },
                      until condition: @escaping () -> Bool, then done: @escaping (Bool) -> Void) {
        let end = Date().addingTimeInterval(limit)
        func check() {
            guard generation == handOverGeneration else { return }
            guard whileAllowed() else { done(false); return }
            if condition() { done(true); return }
            if Date() >= end { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + interval) { check() }
        }
        check()
    }

    /// Each change of reader by hand (a mode, Switch reader): a hand-over or word queued for later is dropped when a
    /// newer change has come since (code review, 13 Oct: A pressed twice, or Command Tab within the second, turned
    /// VoiceOver on over TurnOver).
    var choiceGeneration = 0 {
        didSet {
            cancelWakeRestoration()
            Self.nextTakeoverWords = nil
        }
    }

    /// Said by whichever reader is talking: TurnOver's speech is muted while VoiceOver is on, so then it goes through
    /// VoiceOver as an accessibility announcement (the new mode was silent when VoiceOver kept reading).
    private func say(_ text: String) { VoiceOverSpeak.say(text) }   // VoiceOver says it itself where it leads (15 Oct 2026)

    /// Says `text` once TurnOver is up (it can't speak until VoiceOver has gone), unless a newer choice came since.
    private func sayWhenTurnOverIsUp(_ text: String, generation: Int) {
        let end = Date().addingTimeInterval(4)
        func check() {
            guard generation == choiceGeneration else { return }
            // Coexisting, VoiceOver never goes off: TurnOver reading is the sign. (Waiting for VoiceOver off, T from
            // VoiceOver to TurnOver said nothing, while the other way said "VoiceOver leads in", 19 Oct 2026.)
            if Coexist.on ? turnOverActive() : !NSWorkspace.shared.isVoiceOverEnabled {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    if generation == self?.choiceGeneration { Speech.speakMessage(text) }
                }
                return
            }
            if Date() < end { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() } }
        }
        check()
    }

    /// After `delay`, gives the app in front then (not the one in front now) to its reader, if no newer choice came.
    private func settleReader(after delay: Double, generation: Int, voiceOverWords: String? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard generation == self.choiceGeneration else { return }
            // The menu still open: wait for it (VoiceOver coming on mid-menu silenced it).
            if TurnOverMenu.shared.isOpen { self.settleReader(after: 0.3, generation: generation, voiceOverWords: voiceOverWords); return }
            guard let app = NSWorkspace.shared.frontmostApplication else { return }
            if self.systemOwnsForeground(app) { self.yieldForSystem(); return }
            let front = Self.readerBundle(app)
            guard !front.isEmpty else { return }
            let turnOver = self.shouldLead(front)
            let turnOverReading = Coexist.on ? self.turnOverActive() : !NSWorkspace.shared.isVoiceOverEnabled
            let nativeChange = self.coexistToggle(for: front, turnOverLeads: turnOver)
            if turnOver != turnOverReading || nativeChange != nil { self.handOver(voiceOverOn: !turnOver) }
            if let voiceOverWords {
                self.sayModeWhenReady(voiceOverWords, generation: generation)
            }
        }
    }

    let modeDelivery = ModeSpeechDelivery()
    var spokenModeGeneration: Int?

    func readyModeReader(generation: Int) -> ModeSpeechPolicy.Reader? {
        let app = NSWorkspace.shared.frontmostApplication
        let front = app.map(Self.readerBundle) ?? ""
        let reader: ModeSpeechPolicy.Reader = !systemOwnsForeground(app) && shouldLead(front) ? .turnOver : .voiceOver
        let voiceOverRunning = HandOver.voiceOverRunning
        let confirmation: Bool?
        if usesVoiceOverSpeech {
            confirmation = VoiceOverTap.unmutedForRemoval ? false : nil
        } else {
            confirmation = voiceOverRunning ? VoiceOverTap.announcementConfirmation : false
        }
        guard ModeSpeechPolicy.canAnnounce(reader: reader, generation: generation,
                                          currentGeneration: choiceGeneration,
                                          coexisting: Coexist.on, turnOverActive: Core.active,
                                          voiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled,
                                          voiceOverSilent: confirmation == true,
                                          voiceOverRunning: voiceOverRunning,
                                          voiceOverMuteKnown: confirmation != nil,
                                          turnOverNativeReady: usesVoiceOverSpeech ? Speech.voiceOverReady : nil)
        else { return nil }
        return reader
    }

    func scheduleModeSpeech(after delay: Double, action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
    }

    func announceTakeoverMode(_ words: String) {
        // 14 Nov 2026: finishActivation used to consume the label immediately, even if speech still rejected
        // it because VoiceOver's flag was on. Keep normal swap and Coexist on the same readiness check.
        sayModeWhenReady(words, generation: choiceGeneration)
    }

    /// Command Control Comma, A: the next of the three modes, said, saved, and the app in front given to its reader.
    /// Words for TurnOver's next take-over instead of "TurnOver on" (a mode change): consumed by the app.
    static var nextTakeoverWords: String?

    func cycleMode() {
        let modes = Config.Applications.leadModes
        let next = modes[((modes.firstIndex(of: config.applications.leadMode) ?? 0) + 1) % modes.count]
        config.applications.leadMode = next
        pins.removeAll()   // the hand choices of the moment belong to the mode that was
        config.save()
        Log.info("lead mode: \(next)")
        choiceGeneration += 1
        let generation = choiceGeneration
        let words = Config.Applications.leadModeName(next)
        // 14 Nov 2026: discard a previous mode's pending takeover words when A is pressed again.
        Self.nextTakeoverWords = nil
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if shouldLead(front) {
            // TurnOver takes over for the new mode: the mode's name in place of "TurnOver on", then the app as usual.
            // Said after it, the name ran into "TurnOver on" and the app ("a bit of a mouthful", 15 Oct 2026).
            let turnOverWasSpeaking = Coexist.on ? Core.active : !NSWorkspace.shared.isVoiceOverEnabled
            if !turnOverWasSpeaking { Self.nextTakeoverWords = words }
            handOver(voiceOverOn: false)
            // Track the choice even if activation never finishes because the user changes apps.
            sayModeWhenReady(words, generation: generation)
        } else {
            settleReader(after: 1.2, generation: generation, voiceOverWords: words)
        }
    }

    /// The mode changed in the menu: the hand choices go, and the app in front gets its reader once the menu closes.
    func refreshAfterModeChange() {
        pins.removeAll()
        choiceGeneration += 1
        settleReader(after: 1.0, generation: choiceGeneration)
    }

    /// Command Control Slash: the app in front goes to the other reader, and stays there (saved, as the Applications
    /// menu does). 10 Oct 2026: "rather than having to dig through menus". Works while either reader leads.
    /// `toTurnOver`: who should read from now on, when the caller knows who reads now (the layer key: VoiceOver was
    /// talking, so TurnOver; TurnOver was, so VoiceOver). Without it, the saved list decides, which is wrong when
    /// automatic switching is off: Safari was TurnOver's in the list but VoiceOver was reading it, and T handed it
    /// "back" to VoiceOver (a tester, 12 Oct 2026).
    /// Command Control Comma, D: the app in front direct, or not. Saved, so it stays direct next time.
    func toggleDirect() {
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular, app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            Log.info("direct: nothing in front to make direct"); Tones.edge(); return
        }
        let key = InputManager.directKey(bundle: app.bundleIdentifier, name: app.localizedName)
        let name = app.localizedName ?? key
        let on = !config.applications.directApps.contains(key)
        config.applications.directApps.removeAll { $0 == key }
        if on { config.applications.directApps.append(key) }
        config.save()
        Log.info("direct: \(name) \(on ? "on" : "off")")
        InputManager.directPid = on ? app.processIdentifier : nil
        appActivated(app)   // TurnOver takes the app if it wasn't reading it (its tap sends the keys)
        // Said by TurnOver, which leads here now (VoiceOver is kept quiet), once the take-over has been said.
        let words = on ? String(localized: "Direct. Keys go straight to \(name), and TurnOver stays quiet here. Command Control Comma, then D, to leave.", comment: "Direct mode on: %@ is the app")
                       : String(localized: "Direct off. TurnOver reads \(name) again.", comment: "Direct mode off: %@ is the app")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            if self?.turnOverActive() == true { Speech.speakMessage(words) } else { self?.say(words) }
        }
    }

    func switchCurrent(toTurnOver wanted: Bool? = nil) {
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              let bundle = app.bundleIdentifier ?? Games.leadKey(for: app), bundle != Bundle.main.bundleIdentifier else {
            Log.info("switch reader: nothing to switch in front"); Tones.edge(); return
        }
        let name = app.localizedName ?? bundle
        guard !locked, !systemOwnsForeground(app) else { return }
        guard !LeadPolicy.prefersVoiceOver(bundle), !MenuAnywhere.shared.recoverPermissions() else { return }
        let toTurnOver = wanted ?? !shouldLead(bundle)
        // Saved in the mode's own list: TurnOver's apps, or (everywhere) the apps VoiceOver keeps.
        if config.applications.leadMode == "voiceover" {
            say(String(localized: "VoiceOver reads everywhere. Command Control Comma, then A, to change that.", comment: "Spoken message"))
            return
        }
        config.applications.perAppReaders = true
        config.applications.give(bundle, toTurnOver: toTurnOver)
        pins[bundle] = nil
        if shouldLead(bundle) != toTurnOver { pins[bundle] = toTurnOver }   // a game, or a rule the list does not decide
        config.save()
        Log.info("switch reader: \(name) is now \(toTurnOver ? "TurnOver's" : "VoiceOver's") (saved)")
        onChoiceSaved?()
        choiceGeneration += 1
        if toTurnOver, Coexist.on {
            // Said first, then the app, as "VoiceOver leads in" is: said once TurnOver was up, it came after the app's
            // window, field and all, and wasn't heard (19 Oct 2026, twice).
            Speech.speakMessage(String(localized: "TurnOver leads in \(name)", comment: "Spoken message"))
            settleReader(after: 1.0, generation: choiceGeneration)
        } else if toTurnOver {
            handOver(voiceOverOn: false)
            sayWhenTurnOverIsUp(String(localized: "TurnOver leads in \(name)", comment: "TurnOver reads the app in front: %@ is the app"), generation: choiceGeneration)
        } else if TurnOverMenu.shared.isOpen {
            // Chosen in the TurnOver menu: VoiceOver takes over once the menu closes, so the menu stays open on the item
            // (10 Dec 2026, the owner: "it's a bit clumsy how you press Enter and it switches but the menu closes").
            // A hook already set (the menu opened where VoiceOver leads hands back on close) runs first.
            Speech.speakMessage(String(localized: "VoiceOver leads in \(name) when the menu closes", comment: "VoiceOver will read the app in front once the TurnOver menu closes: %@ is the app"))
            let generation = choiceGeneration, earlier = TurnOverMenu.shared.onClose
            TurnOverMenu.shared.onClose = { [weak self] in
                earlier?()
                self?.settleReader(after: 0.8, generation: generation)
            }
        } else {
            Speech.speakMessage(String(localized: "VoiceOver leads in \(name)", comment: "VoiceOver reads the app in front: %@ is the app"))
            settleReader(after: 0.8, generation: choiceGeneration)
        }
    }

    /// The app in front to VoiceOver for some seconds, then back to TurnOver if it is still in front and still TurnOver's
    /// (Core.lendToVoiceOver: Excel builds its grid only for VoiceOver).
    func lend(seconds: TimeInterval) {
        // Coexisting, VoiceOver is running all the time, so an app that builds its tree for VoiceOver already has it:
        // no loan (it left the Activity covering Excel: silence; a code review on 17 Oct 2026).
        if Coexist.on { Log.info("lead watcher: no loan while coexisting (VoiceOver is running)"); return }
        guard let app = NSWorkspace.shared.frontmostApplication, let b = app.bundleIdentifier, shouldLead(b) else { return }
        Log.info("lead watcher: lending \(app.localizedName ?? b) to VoiceOver for \(seconds) s")
        handOver(voiceOverOn: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 2) { [weak self] in
            guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier, self.shouldLead(b) else { return }
            Log.info("lead watcher: \(app.localizedName ?? b) back to TurnOver after the loan")
            self.handOver(voiceOverOn: false)
        }
    }

    /// The user pressed Caps+V: VoiceOver leads in this application from now on.
    func pinCurrentToVoiceOver() {
        // Coexisting: the same as the switch, which saves the choice and takes the app out of the Activity (a pin
        // alone left VoiceOver silenced there; a code review on 17 Oct 2026).
        if Coexist.on { switchCurrent(toTurnOver: false); return }
        if let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier { pins[b] = false; Log.info("lead watcher: \(b) pinned to VoiceOver") }
        handOver(voiceOverOn: true)
    }

    /// VoiceOver's state changed (from the app's observation). A change we did not post is the user's choice: pin it.
    /// VoiceOver's state as TurnOver starts is not a choice the user made: after a quit or a watchdog restart
    /// VoiceOver is on (TurnOver turns it on as it goes), and reading that as "pinned to VoiceOver by hand" left Mail
    /// with VoiceOver (3 Oct 2026). Only changes after the first few seconds count.
    private let startedAt = Date()

    /// `byLock`: the lock's own VoiceOver, noticed late; no pin and no choice of the user's.
    /// `byInputRecovery`: one matching notification owned by the permission fallback, not a manual reader pin.
    /// `byOwnStart`: TurnOver's own start of VoiceOver (OwnVoiceOverStart), taken by the app; no pin.
    /// `byPerson`: the key tap heard the person press VoiceOver's toggle just before: theirs, whatever else was under way.
    func voiceOverChanged(on: Bool, byLock: Bool = false, byInputRecovery: Bool = false, byOwnStart: Bool = false, byPerson: Bool = false) {
        let ours = isOurChange(on: on, byPerson: byPerson)
        if !on {
            lockTurnedVoiceOverOn = false
            if wakeRestoration.pending { initialTakeOverPending = false }
            cancelWakeRestoration()
        }
        // This must precede the per-app/swap guards: manual VoiceOver also wins with automatic switching off.
        if on, !byLock, !byInputRecovery, !locked, !ours { cancelWakeRestoration() }
        if on {
            wakeRestoration.observedVoiceOverOn()
            if !locked { watchWakeRestoration() }
        }
        guard !byLock, !byInputRecovery, !locked else { return }
        guard Date().timeIntervalSince(startedAt) > 3 else { return }
        // TurnOver's own watchdog, quit or failure started VoiceOver, in this process or the one before a restart: its
        // arrival is no choice of the person's (10:16 on 17 Nov 2026 pinned Mail; 18 Nov 2026).
        guard !byOwnStart else { return }
        // Known to be the person's (their key heard, or against the hand-over's own change): a hand-over still waiting
        // stops, and the watchdog's grace below does not swallow it (Codex's third review, 18 Nov 2026).
        let knownPersons = HandOverOwnership.isKnownPersons(on: on, wanted: wantedOn, windowOpen: Date() < ourChangeUntil,
                                                            secondToggle: secondTogglePosted, byPerson: byPerson)
        if knownPersons {
            manualChoices += 1
            resumeAfterSystem = false
            Log.info("lead watcher: VoiceOver \(on ? "on" : "off") is your own choice; a hand-over still waiting stops")
        }
        let inWatchdogGrace = Watchdog.shared.lastTrip.map { Date().timeIntervalSince($0) < 30 } ?? false
        if inWatchdogGrace, !knownPersons { return }
        // A change within a hand-over's window is still the person's when it went the other way, or their key was heard:
        // pinned, so the hand-over's own check after it does not turn VoiceOver back (Codex's second review, 18 Nov 2026).
        guard !ours else { return }
        guard config.applications.switchesAsAppsChange else { return }
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular, let b = app.bundleIdentifier, b != Bundle.main.bundleIdentifier else { return }
        if shouldLead(b) == on {   // the user went against the list for this app
            pins[b] = !on
            Log.info("lead watcher: \(app.localizedName ?? b) pinned to \(on ? "VoiceOver" : "TurnOver") by hand")
        }
    }
}
