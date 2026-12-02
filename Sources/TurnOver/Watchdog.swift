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

final class Watchdog: @unchecked Sendable {   // its state is under `lock`
    nonisolated static let shared = Watchdog()
    nonisolated private init() {}
    private let lock = NSLock()
    // All under `lock`: written by the main thread's beat, read on the watch thread.
    nonisolated(unsafe) private var lastBeat = Date()
    nonisolated(unsafe) private var _active = false
    nonisolated(unsafe) private var trippedAt: Date?
    /// The trip came while the Mac slept or had just woken, so VoiceOver was left as it was: brought back if the hang
    /// outlasts the grace (a code review, 25 Oct 2026).
    nonisolated(unsafe) private var voiceOverHeldBack = false
    nonisolated(unsafe) private var _lastTrip: Date?

    /// When the watchdog last turned VoiceOver on: that change is not the user's (the lead watcher took it as Mail
    /// "pinned to VoiceOver by hand", 3 Oct 2026). VoiceOver then keeps the app until the user next switches apps.
    /// How long since the main thread last beat (any thread).
    nonisolated var secondsSinceBeat: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastBeat) }

    nonisolated var lastTrip: Date? { lock.lock(); defer { lock.unlock() }; return _lastTrip }

    /// TurnOver is reading (VoiceOver off): set by the app, read by the watch.
    /// A relaunch waits while the Mac is asleep or locked and for 30 s after it wakes. A relaunch at the lock
    /// screen made copy after copy of TurnOver (a tester, 20 Oct 2026: "many instances", speech as an echo,
    /// VoiceOver unstartable). graceCovers applies the shorter wait for a fresh player.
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
    nonisolated func graceCovers(stallBegan began: Date, outputChanged: Bool = false) -> Bool {
        // The lock screen itself, asked of the session, whatever the notices said: "session active" can come while it is
        // still up (Codex's review, 14 Nov 2026), and the lock screen keeps the whole grace.
        if Self.sessionLocked { return true }
        lock.lock(); defer { lock.unlock() }
        guard Date() < graceUntil else { return false }
        guard let awakeAt else { return true }   // asleep or locked
        // An output notice has already stopped speech on the old player. Rebuild as soon as the Mac is awake.
        return !outputChanged && began.timeIntervalSince(awakeAt) < 3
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

    func start() {
        // In the common modes: a menu being tracked (TurnOver's own status menu) runs the main thread in another
        // mode, and a default-mode heartbeat stopped while main was perfectly well (E6 audit, 4 Oct 2026).
        let beat = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            lock.lock(); lastBeat = Date(); let wasTripped = trippedAt != nil; trippedAt = nil; voiceOverHeldBack = false; lock.unlock()
            if wasTripped {
                Log.error("watchdog: the main thread is back")
                KeyboardHandler.bypass = false
                // VoiceOver silenced again where TurnOver reads: it stayed heard after a 4-second stall on Word opening
                // a long book, speaking over TurnOver until another app came forward (18 Oct 2026).
                MainActor.assumeIsolated { VoiceOverTap.resume() }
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
        lock.lock()
        let stuck = Date().timeIntervalSince(lastBeat)
        let tripped = trippedAt
        let isActive = _active
        let heldBack = voiceOverHeldBack
        lock.unlock()
        if let tripped {
            // Still stuck once the Mac is properly awake: VoiceOver first, then the relaunch, so a replacement that
            // never comes up still leaves speech behind.
            if heldBack, !inGrace {
                // Claimed under the lock, and only for this trip: the main thread may have come back since the snapshot,
                // and must not find VoiceOver started after it recovered (a code review, 25 Oct 2026).
                lock.lock()
                let stillThisTrip = trippedAt == tripped && voiceOverHeldBack && _active
                if stillThisTrip { voiceOverHeldBack = false; _lastTrip = Date() }   // the lead watcher: not the user's change
                lock.unlock()
                if stillThisTrip { HandOver.bringVoiceOverBack("watchdog: still stuck after the wake") }
            }
            if Date().timeIntervalSince(tripped) > 20 {
                if inGrace { Log.error("watchdog: still stuck, but the Mac is asleep, locked or just awake; no relaunch yet") } else { relaunch(stuckFor: stuck) }
            }
            return
        }
        // Coexisting, a hang matters whether or not TurnOver is active: VoiceOver is kept quiet in TurnOver's apps, so
        // a TurnOver that hangs in Finder is found out only in Mail, where nobody speaks (a code review, 17 Oct 2026).
        guard isActive || Coexist.on, stuck > 4 else { return }
        let sleeping = inGrace
        lock.lock(); trippedAt = Date(); _lastTrip = trippedAt; voiceOverHeldBack = sleeping; lock.unlock()
        // The Mac asleep, locked or just awake: the beat stopped because the Mac did, not TurnOver. Keys through, but
        // VoiceOver left as it is and nothing announced. Each wake said "TurnOver is not responding" in the
        // system's voice, several copies over each other (22 Oct 2026), while TurnOver was simply waking.
        Log.error("watchdog: the main thread has not run for \(Int(stuck)) s\(sleeping ? " (the Mac asleep, locked or just awake)" : ""); letting keys through\(sleeping ? "" : " and turning VoiceOver back on")")
        // What it was in (17 Nov 2026: two 6 s stalls on 16 Nov left no trace of their cause).
        Log.error("watchdog: the main thread last began \(Core.mainWorkDescription())")
        KeyboardHandler.bypass = true
        // Coexisting: VoiceOver's sound back first, since the tap silencing it would otherwise outlive a hang (18 Oct
        // 2026), and the warning in the system's own voice, the only one left.
        if Coexist.on {
            VoiceOverTap.emergencyOff()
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
        // hangs, its thread is abandoned; main stays free for the watchdog's other duties.
        guard stall.isStillStalled else { return true }
        // A replaced player's claim is invalidated by Speech.player's setter.
        guard SpeechPlayer.current === stall.player else { return false }
        // Returning false preserves the request for the next watch poll: a sleeping Mac must not consume the
        // one recovery attempt for a queue that stays stuck after waking (#155, 28 Oct 2026).
        let seconds = stall.seconds, old = stall.player
        let began = Date().addingTimeInterval(-seconds)
        let outputChanged = stall.outputChange != nil
        guard !graceCovers(stallBegan: began, outputChanged: outputChanged) else { return false }
        if !outputChanged, inGrace { Log.info("speech: the speech queue stuck \(Int(seconds)) s ago, after the Mac woke; a fresh speech player now") }
        let attempt = SpeechRecoveryAttempt<SpeechPlayer>()
        // Audio teardown can block as well: rejected candidates leave both main and this recovery watcher free.
        defer { attempt.expire(); attempt.discardOffThread() }
        let builder = Thread {
            do {
                let fresh = try old.makeReplacement()
                guard attempt.offer(fresh) else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    guard stall.isStillStalled, SpeechPlayer.current === old,
                          !self.graceCovers(stallBegan: began, outputChanged: outputChanged) else {
                        attempt.expire()
                        return
                    }
                    guard let fresh = stall.takeReplacement(from: attempt) else { return }
                    fresh.inheritSettings(from: old)
                    Speech.player = fresh
                    fresh.carryUnheard(from: old)   // what was asked while the old queue was stuck is said, not lost (27 Nov 2026)
                    old.retire()   // 22 Nov 2026, issue 350: kept alive for good, and its audio shut down on its own queue once that is free; this returns at once. Not in Speech.player's didSet: tests swap players back.
                    if let change = stall.outputChange {
                        Log.io("speech: a fresh player is ready after \(change)")
                    } else {
                        Log.error("speech: the speech queue was stuck for \(Int(seconds)) s; a fresh speech player in its place")
                    }
                } }
            } catch { Log.error("speech: could not start a fresh player (\(error))") }
        }
        builder.name = "turnover.speech.rebuild"
        builder.start()
        Thread.sleep(forTimeInterval: 3)
        if attempt.installed { return true }
        attempt.expire()   // a builder or queued main callback finishing after this cannot install
        guard stall.isStillStalled, SpeechPlayer.current === old else { return true }
        guard !inGrace else { return false }
        if stall.shouldRetryReplacement() {
            Log.io("speech: fresh player unavailable after the output changed; retrying on the next poll")
            return false
        }
        Log.error("speech: no fresh player after \(stall.outputChange ?? "a stalled speech queue"); restarting TurnOver")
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
