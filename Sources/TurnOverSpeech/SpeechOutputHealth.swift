// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os

/// Evidence that required speech failed to progress through the output pipeline, not a measurement of audibility.
public struct SpeechOutputFailure: Sendable {
    public enum Stage: Sendable { case rendering, playback, replacement }
    public let stage: Stage
    private let incident: SpeechOutputIncident
    package struct Replacement: Equatable, Sendable {
        package let began: Date
        package let outputChanged: Bool
        package init(began: Date, outputChanged: Bool) {
            self.began = began
            self.outputChanged = outputChanged
        }
    }
    package let replacement: Replacement?
    private let demand: SpeechRecoveryDemand?

    init(stage: Stage, incident: SpeechOutputIncident, replacement: Replacement? = nil, demand: SpeechRecoveryDemand? = nil) {
        self.stage = stage
        self.incident = incident
        self.replacement = replacement
        self.demand = demand
    }

    /// The main-actor owner claims only after checking its current reader choice. Cancellation or recovered output
    /// invalidates an unclaimed delivery, including one already waiting on main.
    public func claim() -> Bool {
        if let demand { return demand.claim(incident) }
        return incident.claim()
    }
}

/// An outstanding request for words, visible even when the speech queue and Core Audio are blocked.
/// Replacing or withdrawing that request invalidates deliveries that have already reached main.
package final class SpeechRecoveryDemand: Sendable {
    package let since: SuspendingClock.Instant
    private let pending = OSAllocatedUnfairLock(initialState: true)

    package init(since: SuspendingClock.Instant = .now) { self.since = since }
    func invalidate() { pending.withLock { $0 = false } }
    fileprivate func claim(_ incident: SpeechOutputIncident) -> Bool {
        pending.withLock { $0 && incident.claim() }
    }
}

/// The incident is passed from the speech queue to main. Swift cannot express NSLock ownership: every read and write
/// of pending, including cancellation, reporting, claim and teardown, holds lock. No audio or owner callback runs held.
public final class SpeechOutputIncident: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = true

    init() {}
    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return pending }
    func invalidate() { lock.lock(); pending = false; lock.unlock() }
    fileprivate func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending else { return false }
        pending = false
        return true
    }
}

/// Audio-free lifecycle used by SpeechPlayer. Rendering may finish or time out before this independent deadline:
/// that must not discard the failure (28 Oct 2026, issue 71). All mutable state, from setup through cancellation and
/// teardown, is under lock because main must invalidate a queued failure without waiting for audio work. Callbacks
/// and audio operations happen outside the lock; Swift's checked Sendable cannot express this NSLock ownership.
public final class SpeechOutputHealth: @unchecked Sendable {
    private let lock = NSLock()
    private let timeout: TimeInterval
    private var enabled = true
    private var paused = false
    private var requestGeneration: UInt64 = 0
    private var incident: SpeechOutputIncident?
    private var deadline: TimeInterval = 0
    private var hasFrames = false
    private var scheduledAtSample: Int64?
    private var lastSample: Int64?

    public init(timeout: TimeInterval = 4) { self.timeout = timeout }

    deinit { lock.lock(); clear(); lock.unlock() }

    public var isWaiting: Bool {
        lock.lock(); defer { lock.unlock() }
        return enabled && !paused && incident?.isPending == true
    }

    public func setEnabled(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        enabled = value
        if !value { clear() }
    }

    public func setPaused(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        paused = value
        if value { clear() }
    }

    public func cancel() {
        _ = prepareRequest(interrupting: true)
    }

    /// Capture intent before dispatching the render. A queued render can reach the speech queue after Stop
    /// has already invalidated its failure on the caller's thread.
    package func prepareRequest(interrupting: Bool) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        if interrupting {
            requestGeneration &+= 1
            clear()
        }
        return requestGeneration
    }

    /// Stop the old playback on its own queue. New requests may already have captured the current generation.
    func stoppedPlayback() {
        lock.lock(); defer { lock.unlock() }
        clear()
        paused = false
    }

    /// Repeated zero-frame render attempts share the first deadline, rather than keeping silence alive indefinitely.
    public func request(hasWords: Bool, now: TimeInterval) -> SpeechOutputIncident? {
        request(hasWords: hasWords, now: now, generation: nil)
    }

    package func request(hasWords: Bool, now: TimeInterval, generation: UInt64?) -> SpeechOutputIncident? {
        lock.lock(); defer { lock.unlock() }
        guard enabled, !paused, hasWords else { return nil }
        if let generation, generation != requestGeneration { return nil }
        if let incident, incident.isPending { return incident }
        let next = SpeechOutputIncident()
        incident = next
        deadline = now + timeout
        hasFrames = false
        scheduledAtSample = nil
        return next
    }

    public func scheduledFrames(for request: SpeechOutputIncident?, sampleTime: Int64?) {
        lock.lock(); defer { lock.unlock() }
        guard let request, request === incident, request.isPending else { return }
        if !hasFrames { scheduledAtSample = sampleTime }
        hasFrames = true
    }

    public func playbackProgress(for request: SpeechOutputIncident?) {
        lock.lock(); defer { lock.unlock() }
        guard let request, request === incident, hasFrames else { return }
        clear()
    }

    /// A node's advancing sample clock proves pipeline progress even when one long buffer has not completed yet.
    /// Earlier queued speech may still be playing while the new render fails; let it finish before timing silence.
    public func poll(now: TimeInterval, sampleTime: Int64?, hasQueuedAudio: Bool) -> SpeechOutputFailure? {
        lock.lock(); defer { lock.unlock() }
        defer { lastSample = sampleTime }
        guard enabled, !paused, let incident, incident.isPending else { return nil }
        if hasQueuedAudio, let sampleTime, let previous = lastSample, sampleTime > previous {
            if hasFrames, scheduledAtSample.map({ sampleTime > $0 }) ?? true { clear(); return nil }
            deadline = now + timeout
        }
        guard now >= deadline else { return nil }
        return SpeechOutputFailure(stage: hasFrames ? .playback : .rendering, incident: incident)
    }

    private func clear() {
        incident?.invalidate()
        incident = nil
        hasFrames = false
        scheduledAtSample = nil
        lastSample = nil
    }
}
