// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

nonisolated package final class WatchdogHeartbeat: Sendable {
    // Only the writer runs on this queue. A blocked writer cannot hold up a recovery claim.
    private static let writer = DispatchQueue(label: "turnover.watchdog.diagnostics", qos: .utility)
    package static func diagnose(_ job: @escaping @Sendable () -> Void) { writer.async(execute: job) }

    package enum Action: Equatable {
        case trip(stuckFor: TimeInterval, sleeping: Bool)
        case restoreVoiceOver
        case waitForWake
        case relaunch(stuckFor: TimeInterval)
    }

    private struct State {
        var lastBeat: Date
        var lastTrip: Date?
        var trippedAt: Date?
        var voiceOverHeldBack = false
        var relaunchClaimed = false
        var active = false
        var graceUntil = Date.distantPast
        var awakeAt: Date?
    }

    private let lock: NSLock
    // 10 Dec 2026, the CoExist audit review: all state access and the watchdog's key-bypass writes hold this lock.
    nonisolated(unsafe) private var state: State

    package init(now: Date = Date(), lock: NSLock = NSLock()) {
        self.lock = lock
        state = State(lastBeat: now)
    }

    package var lastTrip: Date? { lock.withLock { state.lastTrip } }
    package var secondsSinceBeat: TimeInterval { lock.withLock { Date().timeIntervalSince(state.lastBeat) } }
    package var inGrace: Bool { lock.withLock { Date() < state.graceUntil } }
    package var active: Bool {
        get { lock.withLock { state.active } }
        set { lock.withLock { state.active = newValue } }
    }

    package func noteAsleepOrLocked() {
        lock.withLock {
            state.graceUntil = .distantFuture
            state.awakeAt = nil
        }
    }

    package func noteAwake(at now: Date = Date()) {
        lock.withLock {
            state.graceUntil = now.addingTimeInterval(30)
            state.awakeAt = now
        }
    }

    package func graceCovers(stallBegan began: Date) -> Bool {
        lock.withLock {
            guard Date() < state.graceUntil else { return false }
            guard let awakeAt = state.awakeAt else { return true }
            return began.timeIntervalSince(awakeAt) < 3
        }
    }

    @discardableResult
    package func beat(at now: Date, recoveryBypass: () -> Bool, setBypass: (Bool) -> Void) -> Bool {
        let recovering = lock.withLock {
            state.lastBeat = now
            guard state.trippedAt != nil, !state.relaunchClaimed else { return false }
            state.trippedAt = nil
            state.voiceOverHeldBack = false
            return true
        }
        guard recovering else { return false }
        let bypass = recoveryBypass()
        // 10 Dec 2026, the CoExist audit review: a new trip during the readiness check keeps the keys released.
        lock.withLock {
            if state.trippedAt == nil, !state.relaunchClaimed { setBypass(bypass) }
        }
        return true
    }

    // Both watchdogs make their final restart decision under this lock.
    package func claimSpeechRelaunch() -> Bool {
        lock.withLock {
            guard !state.relaunchClaimed else { return false }
            state.relaunchClaimed = true
            return true
        }
    }

    package func claim(at now: Date? = nil, coexist: Bool, onTrip: () -> Void) -> Action? {
        lock.withLock {
            let now = now ?? Date()
            guard !state.relaunchClaimed else { return nil }
            let stuck = now.timeIntervalSince(state.lastBeat)
            let sleeping = now < state.graceUntil
            if let trippedAt = state.trippedAt {
                if state.voiceOverHeldBack, state.active, !sleeping {
                    state.voiceOverHeldBack = false
                    state.lastTrip = now
                    return .restoreVoiceOver
                }
                guard now.timeIntervalSince(trippedAt) > 20 else { return nil }
                guard !sleeping else { return .waitForWake }
                state.relaunchClaimed = true
                return .relaunch(stuckFor: stuck)
            }
            guard (state.active || coexist), stuck > 4 else { return nil }
            state.trippedAt = now
            state.lastTrip = now
            state.voiceOverHeldBack = sleeping
            onTrip()
            return .trip(stuckFor: stuck, sleeping: sleeping)
        }
    }
}
