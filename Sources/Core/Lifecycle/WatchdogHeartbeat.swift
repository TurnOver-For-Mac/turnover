// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// 10 Dec 2026, the CoExist audit: the watchdog claims an action against the latest beat and sleep state under its lock.
nonisolated package struct WatchdogHeartbeat {
    package enum Action: Equatable {
        case trip(stuckFor: TimeInterval, sleeping: Bool)
        case restoreVoiceOver
        case waitForWake
        case relaunch(stuckFor: TimeInterval)
    }

    package private(set) var lastBeat: Date
    package private(set) var lastTrip: Date?
    private var trippedAt: Date?
    private var voiceOverHeldBack = false
    private var relaunchClaimed = false
    package var isTripped: Bool { trippedAt != nil }

    package init(now: Date = Date()) { lastBeat = now }

    package mutating func beat(at now: Date) -> Bool {
        lastBeat = now
        guard trippedAt != nil, !relaunchClaimed else { return false }
        trippedAt = nil
        voiceOverHeldBack = false
        return true
    }

    package mutating func claim(at now: Date, active: Bool, coexist: Bool, sleeping: Bool) -> Action? {
        guard !relaunchClaimed else { return nil }
        let stuck = now.timeIntervalSince(lastBeat)
        if let trippedAt {
            if voiceOverHeldBack, active, !sleeping {
                voiceOverHeldBack = false
                lastTrip = now
                return .restoreVoiceOver
            }
            guard now.timeIntervalSince(trippedAt) > 20 else { return nil }
            guard !sleeping else { return .waitForWake }
            relaunchClaimed = true
            return .relaunch(stuckFor: stuck)
        }
        guard (active || coexist), stuck > 4 else { return nil }
        trippedAt = now
        lastTrip = now
        voiceOverHeldBack = sleeping
        return .trip(stuckFor: stuck, sleeping: sleeping)
    }
}
