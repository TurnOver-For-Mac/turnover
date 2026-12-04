// SPDX-License-Identifier: GPL-3.0-or-later
// A stalled queue is acknowledged only once recovery accepts it. Sleep/wake grace may defer the request;
// the next watch poll must then try again, unless a heartbeat or replacement made it obsolete (#155, 28 Oct 2026).
import Foundation
import os

package final class SpeechQueueWatch: Sendable {
    package struct Stall: Sendable, Equatable {
        fileprivate let generation: UInt64
        fileprivate let claim: UInt64
        package let seconds: TimeInterval
        package let outputChange: String?
        package let doing: String
    }

    private struct State: Sendable {
        var at: Date
        var generation: UInt64 = 0
        var nextClaim: UInt64 = 0
        var pending: UInt64?
        var acknowledged = false
        var retired = false
        var replacementTaken = false
        var outputChange: (at: Date, reason: String)?
        var doing = "nothing yet (stuck before its first heartbeat)"
    }

    private let state: OSAllocatedUnfairLock<State>

    package init(now: Date = Date()) {
        state = OSAllocatedUnfairLock(initialState: State(at: now))
    }

    /// Once the route changes, a responsive queue must still leave its speech for the new engine.
    package func outputChanged(_ reason: String, at now: Date = Date()) -> Bool {
        state.withLock {
            guard !$0.retired, $0.outputChange == nil else { return false }
            $0.outputChange = (now, reason)
            return true
        }
    }

    package var awaitingNewOutput: Bool { state.withLock { $0.outputChange != nil } }

    @discardableResult
    package func heartbeat(at now: Date = Date()) -> Bool {
        state.withLock {
            guard $0.outputChange == nil else { return false }
            guard !$0.retired else { return !$0.replacementTaken }
            $0.at = now
            $0.generation &+= 1
            $0.pending = nil
            $0.acknowledged = false
            $0.doing = "idle"
            return true
        }
    }

    package func noteDoing(_ operation: String) {
        state.withLock { $0.doing = operation }
    }

    package func claim(at now: Date = Date()) -> Stall? {
        state.withLock {
            let change = $0.outputChange
            let seconds = now.timeIntervalSince(change?.at ?? $0.at)
            guard !$0.retired, !$0.acknowledged, $0.pending == nil, change != nil || seconds > 4 else { return nil }
            $0.nextClaim &+= 1
            $0.pending = $0.nextClaim
            return Stall(generation: $0.generation, claim: $0.nextClaim, seconds: seconds, outputChange: change?.reason, doing: $0.doing)
        }
    }

    package func isCurrent(_ stall: Stall) -> Bool {
        state.withLock { !$0.retired && $0.generation == stall.generation && $0.pending == stall.claim }
    }

    /// A late output-probe heartbeat and installation must have exactly one winner (2 Dec 2026).
    /// Only the candidate's bounded, lock-only take runs here. The caller installs it outside both locks.
    package func takeReplacement<T: Sendable>(for stall: Stall, from attempt: SpeechRecoveryAttempt<T>) -> T? {
        state.withLock {
            guard !$0.retired, $0.generation == stall.generation, $0.pending == stall.claim,
                  let candidate = attempt.takeForInstallation() else { return nil }
            $0.retired = true
            $0.replacementTaken = true
            $0.pending = nil
            return candidate
        }
    }

    package func complete(_ stall: Stall, accepted: Bool) {
        state.withLock {
            guard !$0.retired, $0.generation == stall.generation, $0.pending == stall.claim else { return }
            $0.pending = nil
            $0.acknowledged = accepted
        }
    }

    package func retire() {
        state.withLock {
            $0.retired = true
            $0.pending = nil
        }
    }

    package var isRetired: Bool { state.withLock { $0.retired } }
}
