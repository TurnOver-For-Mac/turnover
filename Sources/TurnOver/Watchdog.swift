// SPDX-License-Identifier: GPL-3.0-or-later
// The way out if TurnOver hangs (a beta tester must never be left without a reader).
//
// The main thread beats twice a second. A separate thread watches: if TurnOver is active (VoiceOver off)
// and the main thread has not beaten for 4 seconds, it lets every key through untouched (the keyboard
// tap stops taking TurnOver's chords, which would otherwise queue for a main thread that never runs them),
// and turns VoiceOver back on with the system's own shortcut. If the main thread is still stuck 20
// seconds after that, TurnOver relaunches itself. (1 Oct 2026: a deadlock silenced TurnOver in Safari while
// the keyboard thread kept taking keys.)
import Foundation
import AppKit
import TurnOverCore
import TurnOverSpeech

// The watchdog thread must check main's heartbeat even when main is stuck. All state it shares
// with the main-run-loop timer, from setup through recovery, is protected by `lock`.
final class Watchdog: @unchecked Sendable {
    nonisolated static let shared = Watchdog()
    nonisolated private init() {}
    private let lock = NSLock()
    // 10 Dec 2026, the CoExist audit: lock protects every heartbeat read and mutation, including recovery and relaunch.
    nonisolated(unsafe) private var heartbeat = WatchdogHeartbeat()
    nonisolated(unsafe) private var _active = false

    /// When the watchdog last turned VoiceOver on: that change is not the user's (the lead watcher took it as Mail
    /// "pinned to VoiceOver by hand", 3 Oct 2026). VoiceOver then keeps the app until the user next switches apps.
    /// How long since the main thread last beat (any thread).
    nonisolated var secondsSinceBeat: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(heartbeat.lastBeat) }

    nonisolated var lastTrip: Date? { lock.lock(); defer { lock.unlock() }; return heartbeat.lastTrip }

    /// TurnOver is reading (VoiceOver off): set by the app, read by the watch.
    /// No fresh player and no relaunch while the Mac is asleep or locked, nor for 30 s after it wakes: the audio
    /// system is away then, speech sticks for a while by rights, and a relaunch at the lock screen made copy after copy
    /// of TurnOver (a tester, 20 Oct 2026: "many instances", speech as an echo, VoiceOver unstartable). Since 14 Nov
    /// 2026 a queue that got stuck later than 3 s after the wake, with the lock screen gone, gets its fresh player
    /// within the 30 s (graceCovers); the relaunch still waits out the whole grace.
    nonisolated(unsafe) private var graceUntil = Date.distantPast
    /// When the Mac last woke or was unlocked (nil while it is asleep or locked). Under `lock`.
    nonisolated(unsafe) private var awakeAt: Date?
    nonisolated func noteAsleepOrLocked() { lock.lock(); graceUntil = .distantFuture; awakeAt = nil; lock.unlock() }
    nonisolated func noteAwake() { lock.lock(); graceUntil = Date().addingTimeInterval(30); awakeAt = Date(); lock.unlock() }
    nonisolated var inGrace: Bool { lock.lock(); defer { lock.unlock() }; return Date() < graceUntil }
    /// Whether the grace covers a speech queue stuck since `began`. It is for what the sleep or the wake left stuck. A
    /// queue that got stuck later, with the Mac awake and unlocked, is not the wake's: the sound moved to AirPods Max 17 s
    /// after the unlock, the queue stuck in starting playback, and with the fresh player held back for the grace there
    /// was no speech until the owner restarted TurnOver 13 s later (14 Nov 2026). Such a queue gets its fresh player at once;
    /// the relaunch keeps the whole grace (`inGrace`), for the lock screen's sake.
    nonisolated func graceCovers(stallBegan began: Date) -> Bool {
        // The lock screen itself, asked of the session, whatever the notices said: "session active" can come while it is
        // still up (Codex's review, 14 Nov 2026), and the lock screen keeps the whole grace.
        if Self.sessionLocked { return true }
        lock.lock(); defer { lock.unlock() }
        guard Date() < graceUntil else { return false }
        guard let awakeAt else { return true }   // asleep or locked
        return began.timeIntervalSince(awakeAt) < 3
    }
    /// The session says its screen is locked (any thread; the same question as LeadWatcher.screenIsLocked).
    nonisolated static var sessionLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? (d["CGSSessionScreenIsLocked"] as? Int).map { $0 != 0 } ?? false
    }

    nonisolated var active: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _active }
        set { lock.lock(); _active = newValue; lock.unlock() }
    }

    // TurnOverApp installs this on main. Only the heartbeat on RunLoop.main invokes it.
    // The watchdog thread never reads, replaces or clears this callback.
    @MainActor var mayResumeKeys: @MainActor () -> Bool = { false }

    func start() {
        // In the common modes: a menu being tracked (TurnOver's own status menu) runs the main thread in another
        // mode, and a default-mode heartbeat stopped while main was perfectly well (E6 audit, 4 Oct 2026).
        let beat = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let wasTripped = lock.withLock { heartbeat.beat(at: Date()) }
            if wasTripped {
                Log.error("watchdog: the main thread is back")
                let bypass = MainActor.assumeIsolated { Coexist.on && !self.mayResumeKeys() }
                // 10 Dec 2026, the CoExist audit: a new trip while checking readiness keeps the keys released.
                lock.withLock { if !heartbeat.isTripped { KeyboardHandler.bypass = bypass } }
            }
        }
        RunLoop.main.add(beat, forMode: .common)
        let t = Thread { [weak self] in
            while true {
                Thread.sleep(forTimeInterval: 1)
                self?.check()
            }
        }
        t.name = "turnover.watchdog"
        t.qualityOfService = .userInteractive
        t.start()
    }

    nonisolated private func check() {
        let coexist = Coexist.on
        var endedHelper = false
        let action = lock.withLock {
            let now = Date()
            let action = heartbeat.claim(at: now, active: _active, coexist: coexist, sleeping: now < graceUntil)
            if case .trip = action {
                KeyboardHandler.bypass = true
                if coexist { endedHelper = VoiceOverTap.emergencyOff() }
            }
            return action
        }
        guard let action else { return }
        switch action {
        case .restoreVoiceOver:
            HandOver.bringVoiceOverBack("watchdog: still stuck after the wake")
            return
        case .waitForWake:
            Log.error("watchdog: still stuck, but the Mac is asleep, locked or just awake; no relaunch yet")
            return
        case .relaunch(let stuck):
            relaunch(stuckFor: stuck)
        case .trip(let stuck, let sleeping):
            if endedHelper { Log.error("VoiceOver quiet: helper ended by the watchdog (TurnOver stuck); VoiceOver heard") }
            reportTrip(stuck: stuck, sleeping: sleeping, coexist: coexist)
        }
    }

    nonisolated private func reportTrip(stuck: TimeInterval, sleeping: Bool, coexist: Bool) {
        // The Mac asleep, locked or just awake: the beat stopped because the Mac did, not TurnOver. Keys through, but
        // VoiceOver left as it is and nothing announced. Each wake said "TurnOver is not responding" in the
        // system's voice, several copies over each other (22 Oct 2026), while TurnOver was simply waking.
        Log.error("watchdog: the main thread has not run for \(Int(stuck)) s\(sleeping ? " (the Mac asleep, locked or just awake)" : ""); letting keys through\(sleeping ? "" : " and turning VoiceOver back on")")
        // What it was in (17 Nov 2026: two 6 s stalls on 16 Nov left no trace of their cause).
        Log.error("watchdog: the main thread last began \(Core.mainWorkDescription())")
        // Coexisting: VoiceOver's sound back first, since the tap silencing it would otherwise outlive a hang (18 Oct
        // 2026), and the warning in the system's own voice, the only one left.
        if coexist {
            // VoiceOver off meanwhile (the game exception): brought back, or nobody reads (a review, 28 Oct 2026).
            if !sleeping, !HandOver.voiceOverReading { HandOver.bringVoiceOverBack("watchdog") }
            if !sleeping { Self.sayOutside(String(localized: "TurnOver is not responding. If it doesn't recover, it restarts in twenty seconds.", comment: "Spoken message")) }
            return
        }
        // Not while the Mac sleeps or has just woken: the beat stopped because the Mac did. With VoiceOver off where
        // TurnOver reads (CoExist gone), every wake posted VoiceOver's toggle, nine times in one night, which could
        // leave both readers on (the maintainer's log, 24 to 25 Oct 2026). A hang that outlasts the grace relaunches TurnOver.
        if !sleeping { HandOver.bringVoiceOverBack("watchdog") }
    }

    /// The system voice is independent of the stuck player, but can stall too. Keep one warning at a time and
    /// never make recovery depend on it finishing (#155, 28 Oct 2026).
    nonisolated private static let warning = RecoveryWarning()
    nonisolated static func sayOutside(_ text: String) {
        warning.say(text)
    }
    nonisolated static func waitForSaying() {
        if !warning.wait() { Log.error("speech: the recovery warning exceeded two seconds; continuing recovery") }
    }

    /// The speech queue stuck (SpeechPlayer.onQueueStuck): told with the system's voice, which needs nothing of
    /// TurnOver's, and TurnOver started afresh, as quitting and starting it did for a tester ().
    nonisolated func speechStuck(_ stall: SpeechPlayer.QueueStall) -> Bool {
        // First a fresh speech player, in place of the stuck one: TurnOver keeps running and speaks again within a
        // second (19 Oct 2026). Only if that can't be done (the main thread stuck too, or no audio engine) is TurnOver
        // restarted, as before.
        // Built on a thread of its own: starting an audio engine is the kind of call that was stuck, and built on main
        // it stuck main too (98 s on 20 Oct 2026), so keys and the VoiceOver hand-back stopped with it. If the build
        // hangs, its thread is abandoned and TurnOver restarts; main stays free for the watchdog's other duties.
        guard stall.isStillStalled, SpeechPlayer.current === stall.player else { return true }
        // Returning false preserves the request for the next watch poll: a sleeping Mac must not consume the
        // one recovery attempt for a queue that stays stuck after waking (#155, 28 Oct 2026).
        let seconds = stall.seconds, old = stall.player
        let began = Date().addingTimeInterval(-seconds)
        guard !graceCovers(stallBegan: began) else { return false }
        if inGrace { Log.info("speech: the speech queue stuck \(Int(seconds)) s ago, after the Mac woke; a fresh speech player now") }
        let attempt = SpeechRecoveryAttempt<SpeechPlayer>()
        // Audio teardown can block as well: rejected candidates leave both main and this recovery watcher free.
        defer { attempt.expire(); attempt.discardOffThread() }
        let builder = Thread {
            do {
                let fresh = try old.freshCopy()
                guard attempt.offer(fresh) else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    guard stall.isStillStalled, SpeechPlayer.current === old, !self.graceCovers(stallBegan: began) else {
                        attempt.expire()
                        return
                    }
                    guard let fresh = attempt.takeForInstallation() else { return }
                    Speech.player = fresh
                    fresh.carryUnheard(from: old)   // what was asked while the old queue was stuck is said, not lost (27 Nov 2026)
                    old.retire()   // 22 Nov 2026, issue 350: kept alive for good, and its audio shut down on its own queue once that is free; this returns at once. Not in Speech.player's didSet: tests swap players back.
                    Log.error("speech: the speech queue was stuck for \(Int(seconds)) s; a fresh speech player in its place")
                } }
            } catch { Log.error("speech: no fresh speech player (\(error)); restarting TurnOver") }
        }
        builder.name = "turnover.speech.rebuild"
        builder.start()
        Thread.sleep(forTimeInterval: 3)
        if attempt.installed { return true }
        attempt.expire()   // a builder or queued main callback finishing after this cannot install
        guard stall.isStillStalled, SpeechPlayer.current === old else { return true }
        guard !inGrace else { return false }
        Log.error("speech: the speech queue has not run for \(Int(seconds)) s; restarting TurnOver")
        Self.sayOutside(String(localized: "TurnOver's voice stopped. Restarting TurnOver.", comment: "Spoken message"))
        Self.waitForSaying()
        // The queue or reader choice can change while the warning is being said. Do not restart a recovered
        // reader or restart during a new sleep/lock grace (#155, 28 Oct 2026).
        guard stall.isStillStalled, SpeechPlayer.current === old else { return true }
        guard !inGrace else { return false }
        try? FileManager.default.createDirectory(at: AppPaths.file("restarting").deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: AppPaths.file("restarting").path, contents: nil)
        relaunch(stuckFor: seconds)
    }

    nonisolated private func relaunch(stuckFor: TimeInterval) -> Never {
        Log.error("watchdog: still stuck after \(Int(stuckFor)) s; relaunching TurnOver")
        // The new TurnOver is told which process it replaces, and ends it if it's still here; this one leaves with
        // _exit, which runs no exit handlers (an audio call in one hung, and the old TurnOver lived on beside the new:
        // a tester's echo of copies, 20 Oct 2026).
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", Bundle.main.bundlePath, "--args", "--after-hang", "\(getpid())"]
        try? p.run()
        Thread.sleep(forTimeInterval: 0.5)
        _exit(3)
    }

    /// For testing the watchdog only: freezes the main thread, and only while the test file exists.
    func installTestHook() {
        let flag = AppPaths.file("allow-watchdog-test")
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.turnover.test.freeze"), object: nil, queue: .main) { _ in
            guard FileManager.default.fileExists(atPath: flag.path) else { return }
            Log.error("watchdog test: freezing the main thread for 8 s")
            Thread.sleep(forTimeInterval: 8)
        }
    }
}
