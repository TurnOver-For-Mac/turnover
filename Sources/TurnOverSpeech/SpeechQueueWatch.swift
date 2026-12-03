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
        // A driver call may never return. Keep one builder per player, even if its claim becomes stale.
        var builder: UInt64?
        var handBackAt: ContinuousClock.Instant?
        var failure: SpeechOutputIncident?
        mutating func clearFailure() {
            failure?.invalidate()
            failure = nil
            handBackAt = nil
        }
        var acknowledged = false
        var retired = false
        var replacementTaken = false
        var outputChange: (at: Date, reason: String, notBefore: ContinuousClock.Instant?)?
        var doing = "nothing yet (stuck before its first heartbeat)"
    }

    private let state: OSAllocatedUnfairLock<State>

    package init(now: Date = Date()) {
        state = OSAllocatedUnfairLock(initialState: State(at: now))
    }

    /// Once the route changes, a responsive queue must still leave its speech for the new engine.
    package func outputChanged(_ reason: String, at now: Date = Date(), notBefore: ContinuousClock.Instant? = nil,
                               holdSpeech: @Sendable () -> Void = {}) -> Bool {
        state.withLock {
            guard !$0.retired, $0.outputChange == nil else { return false }
            holdSpeech()
            $0.clearFailure()
            $0.outputChange = (now, reason, notBefore)
            // A route notice can arrive while an ordinary stall's candidate is being built (2 Dec 2026).
            // The old claim cannot install once the route has changed under it.
            $0.pending = nil
            $0.acknowledged = false
            return true
        }
    }

    package var awaitingNewOutput: Bool { state.withLock { $0.outputChange != nil } }

    @discardableResult
    package func heartbeat(at now: Date = Date()) -> Bool {
        state.withLock {
            guard $0.outputChange == nil else { return false }
            guard !$0.retired else { return !$0.replacementTaken }
            $0.clearFailure()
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

    package func claim(at now: Date = Date(), uptime: ContinuousClock.Instant = .now) -> Stall? {
        state.withLock {
            let change = $0.outputChange
            let seconds = now.timeIntervalSince(change?.at ?? $0.at)
            guard !$0.retired, !$0.acknowledged, $0.pending == nil, change != nil || seconds > 4 else { return nil }
            if let notBefore = change?.notBefore, uptime < notBefore { return nil }
            $0.nextClaim &+= 1
            $0.pending = $0.nextClaim
            return Stall(generation: $0.generation, claim: $0.nextClaim, seconds: seconds, outputChange: change?.reason,
                         doing: $0.doing)
        }
    }

    package func isCurrent(_ stall: Stall) -> Bool {
        state.withLock { !$0.retired && $0.generation == stall.generation && $0.pending == stall.claim }
    }

    /// The deadline releases VoiceOver even when the builder and the speech queue are both stuck.
    /// It does not expire a usable engine that finishes later (AirPods Max review, 3 Dec 2026).
    package func beginBuilding(_ stall: Stall, at now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock {
            guard !$0.retired, $0.pending == stall.claim else { return false }
            if $0.handBackAt == nil { $0.handBackAt = now.advanced(by: .seconds(3)) }
            guard $0.builder == nil else { return false }
            $0.builder = stall.claim
            return true
        }
    }

    package enum BuildRejection { case startFailed, routeChanged }

    package func rejectBuild(_ stall: Stall, because reason: BuildRejection, at now: ContinuousClock.Instant = .now) {
        state.withLock {
            guard $0.builder == stall.claim else { return }
            $0.builder = nil
            guard !$0.retired, $0.pending == stall.claim else { return }
            // A second route arriving mid-build gets the remainder of the original deadline to settle.
            if reason == .startFailed { $0.handBackAt = now }
            $0.pending = nil
        }
    }

    /// Poll on the independent watchdog thread. Main rechecks the incident and the reader choice before handback.
    package func replacementFailure(at now: ContinuousClock.Instant = .now) -> SpeechOutputFailure? {
        state.withLock {
            guard !$0.retired, let due = $0.handBackAt, now >= due else { return nil }
            if $0.failure?.isPending != true { $0.failure = SpeechOutputIncident() }
            guard let incident = $0.failure else { return nil }
            return SpeechOutputFailure(stage: .replacement, incident: incident)
        }
    }

    package func takeReplacement(for stall: Stall) -> Bool {
        state.withLock {
            guard !$0.retired, $0.pending == stall.claim else { return false }
            $0.clearFailure()
            $0.retired = true
            $0.replacementTaken = true
            $0.pending = nil
            return true
        }
    }

    package func complete(_ stall: Stall, accepted: Bool) {
        state.withLock {
            guard !$0.retired, $0.generation == stall.generation, $0.pending == stall.claim else { return }
            guard $0.builder != stall.claim else { return }
            $0.pending = nil
            $0.acknowledged = accepted
        }
    }

    package func retire() {
        state.withLock {
            $0.clearFailure()
            $0.retired = true
            $0.pending = nil
        }
    }

    package var isRetired: Bool { state.withLock { $0.retired } }
}

/// Shared by successive engines. On 2 Dec 2026, review found that a configuration notice from each
/// new engine could retire players indefinitely. Allow a burst of four changes, then wait for a quiet period.
package final class OutputReplacementBudget: Sendable {
    package enum Decision: Equatable, Sendable {
        case allow(notBefore: ContinuousClock.Instant?), capReached, suppressed
    }

    private struct State: Sendable {
        var count = 0
        var lastNotice: ContinuousClock.Instant?
        var lastInstallation: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package let quietPeriod: TimeInterval
    package init(quietPeriod: TimeInterval = 20) { self.quietPeriod = quietPeriod }

    package func request(at now: ContinuousClock.Instant = .now) -> Decision {
        state.withLock {
            if let last = $0.lastNotice, now >= last.advanced(by: .seconds(quietPeriod)) { $0.count = 0 }
            $0.lastNotice = now
            if $0.count > 4 { return .suppressed }
            $0.count += 1
            if $0.count > 4 { return .capReached }
            let next = $0.lastInstallation?.advanced(by: .seconds(1))
            return .allow(notBefore: next.flatMap { $0 > now ? $0 : nil })
        }
    }

    package func installed(at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.lastInstallation = now }
    }
}
