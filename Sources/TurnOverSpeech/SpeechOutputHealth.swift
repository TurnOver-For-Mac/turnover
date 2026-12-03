// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os

/// Evidence that owed speech failed to progress through the output pipeline.
public struct SpeechOutputFailure: Sendable {
    public enum Stage: Sendable { case rendering, playback, replacement }
    public let stage: Stage
    private weak var health: SpeechOutputHealth?
    private let generation: UInt64

    package struct Replacement: Equatable, Sendable {
        package let began: Date
        package let outputChanged: Bool
        package init(began: Date, outputChanged: Bool) {
            self.began = began
            self.outputChanged = outputChanged
        }
    }
    package let replacement: Replacement?

    fileprivate init(stage: Stage, health: SpeechOutputHealth, generation: UInt64, replacement: Replacement?) {
        self.stage = stage
        self.health = health
        self.generation = generation
        self.replacement = replacement
    }

    package var isPending: Bool { health?.isPending(generation) == true }

    /// The owner claims after checking the current reader choice and wake grace on main.
    public func claim() -> Bool { health?.claimFailure(generation) == true }
}

/// One clock for owed words. The caller records intent before the speech queue, and the independent
/// watchdog can read it even when a render, node or replacement build is blocked. The clock stops in sleep.
package final class SpeechOutputHealth: Sendable {
    package enum RouteCheck: Hashable, Sendable { case current, candidate }

    private struct Request: Sendable {
        let source: String?
        var hasFrames = false
    }

    private struct State: Sendable {
        var enabled = true
        var paused = false
        var routeChecks: Set<RouteCheck> = []
        var routeCheckBegan: SuspendingClock.Instant?
        var requests: [UInt64: Request] = [:]
        var silenceSince: SuspendingClock.Instant?
        var interruptedAt: SuspendingClock.Instant?
        var lastSample: Int64?
        var generation: UInt64 = 0
        var claimed = false

        var canClaimFailure: Bool { !claimed && !paused && routeCheckBegan == nil && !requests.isEmpty }

        mutating func invalidateFailure() {
            generation &+= 1
            claimed = false
        }

        mutating func withdraw() {
            requests.removeAll()
            silenceSince = nil
            interruptedAt = nil
            lastSample = nil
            invalidateFailure()
        }

        mutating func progressed(at now: SuspendingClock.Instant) {
            silenceSince = now
            invalidateFailure()
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let timeout: Duration = .seconds(4)

    package init() {}

    package var isWaiting: Bool { state.withLock { !$0.paused && !$0.requests.isEmpty } }

    package var silenceSince: SuspendingClock.Instant? {
        state.withLock { $0.requests.isEmpty ? nil : $0.silenceSince }
    }

    package func setEnabled(_ enabled: Bool) {
        state.withLock {
            $0.enabled = enabled
            if !enabled { $0.withdraw() }
        }
    }

    package func setPaused(_ paused: Bool, at now: SuspendingClock.Instant = .now) {
        state.withLock {
            guard $0.paused != paused else { return }
            $0.paused = paused
            $0.interruptedAt = nil
            $0.lastSample = nil
            $0.invalidateFailure()
            $0.silenceSince = paused || $0.requests.isEmpty ? nil : now
        }
    }

    /// While Core Audio is identifying the route it may hold both scheduling and callbacks. That
    /// interval supplies no evidence of a stuck player. Repeated notices are one continuous check.
    package func setRouteChecking(_ checking: Bool, for check: RouteCheck = .current, at now: SuspendingClock.Instant = .now) {
        state.withLock {
            if checking {
                $0.routeChecks.insert(check)
                guard $0.routeCheckBegan == nil else { return }
                $0.routeCheckBegan = now
                $0.lastSample = nil
                $0.invalidateFailure()
            } else if $0.routeChecks.remove(check) != nil, $0.routeChecks.isEmpty, let checkBegan = $0.routeCheckBegan {
                $0.routeCheckBegan = nil
                if let since = $0.silenceSince {
                    let held = max(checkBegan, since).duration(to: now)
                    $0.silenceSince = since.advanced(by: max(.zero, held))
                }
            }
        }
    }

    package func submit(_ id: UInt64, hasWords: Bool, interrupting: Bool, source: String?,
                        carryingSince: SuspendingClock.Instant? = nil, at now: SuspendingClock.Instant = .now) {
        state.withLock {
            guard $0.enabled else { return }
            if let interruptedAt = $0.interruptedAt, interruptedAt.duration(to: now) >= Self.timeout {
                $0.withdraw()
            }
            if interrupting {
                $0.requests.removeAll()
                $0.paused = false
                $0.lastSample = nil
            }
            guard hasWords else {
                if interrupting { $0.withdraw() }
                return
            }
            $0.requests[id] = Request(source: source)
            $0.interruptedAt = nil
            if !$0.paused, $0.silenceSince == nil { $0.silenceSince = carryingSince ?? now }
        }
    }

    /// A renderer can give up before the watchdog expires. The words still need to be heard.
    package func finished(_ id: UInt64, heard: Bool) {
        guard heard else { return }
        state.withLock {
            guard $0.requests.removeValue(forKey: id) != nil else { return }
            if $0.requests.isEmpty { $0.withdraw() }
        }
    }

    package func scheduledFrames(for id: UInt64) {
        state.withLock { $0.requests[id]?.hasFrames = true }
    }

    package func playbackProgress(for id: UInt64, at now: SuspendingClock.Instant = .now) {
        state.withLock {
            guard !$0.paused, $0.requests[id]?.hasFrames == true else { return }
            $0.progressed(at: now)
        }
    }

    /// Advancing samples count only while real speech buffers are on the node. A long buffer can
    /// keep making progress before its completion, whereas the idle player's clock proves nothing.
    package func observePlayback(sampleTime: Int64?, hasQueuedAudio: Bool, at now: SuspendingClock.Instant = .now) {
        state.withLock {
            guard !$0.paused, !$0.requests.isEmpty else { return }
            let previous = $0.lastSample
            let playingOwedAudio = hasQueuedAudio && $0.requests.values.contains(where: \.hasFrames)
            $0.lastSample = playingOwedAudio ? sampleTime : nil
            if playingOwedAudio, let sampleTime, let previous, sampleTime > previous { $0.progressed(at: now) }
        }
    }

    package func cancel(preservingProgress: Bool = false, at now: SuspendingClock.Instant = .now) {
        state.withLock {
            // A key cuts the old audio before its script or AX event can ask for new words. Leave
            // that gap unarmed. If the key never says anything, unrelated later speech starts fresh.
            $0.paused = false
            guard preservingProgress, $0.silenceSince != nil else {
                $0.withdraw()
                return
            }
            $0.requests.removeAll()
            $0.interruptedAt = $0.interruptedAt ?? now
            $0.lastSample = nil
        }
    }

    package func cancel(source: String) {
        state.withLock {
            guard $0.requests.values.contains(where: { $0.source == source }) else { return }
            $0.requests = $0.requests.filter { $0.value.source != source }
            if $0.requests.isEmpty { $0.withdraw() }
        }
    }

    package func failure(at now: SuspendingClock.Instant = .now,
                         replacement: SpeechOutputFailure.Replacement? = nil) -> SpeechOutputFailure? {
        state.withLock {
            guard $0.canClaimFailure,
                  let since = $0.silenceSince, since.duration(to: now) >= Self.timeout else { return nil }
            let stage: SpeechOutputFailure.Stage
            if replacement != nil {
                stage = .replacement
            } else {
                stage = $0.requests.values.contains(where: \.hasFrames) ? .playback : .rendering
            }
            return SpeechOutputFailure(stage: stage, health: self, generation: $0.generation, replacement: replacement)
        }
    }

    fileprivate func isPending(_ generation: UInt64) -> Bool {
        state.withLock { $0.generation == generation && $0.canClaimFailure }
    }

    fileprivate func claimFailure(_ generation: UInt64) -> Bool {
        state.withLock {
            guard $0.generation == generation, $0.canClaimFailure else { return false }
            $0.claimed = true
            return true
        }
    }
}
