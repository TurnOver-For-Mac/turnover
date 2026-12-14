// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A saved choice can span many visits. Pending words belong to one foreground app and reader activation.
package final class VoiceOverSpeechSession {
    package enum Step { case wait, start, running, stop }
    package let app: pid_t
    package let voice: pid_t
    private let activation: UInt64
    private var started: ContinuousClock.Instant
    package private(set) var ready = false
    private var pending: [(text: String, source: String?, reply: (@Sendable (Bool) -> Void)?)] = []
    private var sending = false
    private var replies: [(source: String?, callback: @Sendable (Bool) -> Void)] = []

    package init(app: pid_t, voice: pid_t, activation: UInt64, now: ContinuousClock.Instant = .now) {
        self.app = app
        self.voice = voice
        self.activation = activation
        self.started = now
    }

    // A quick switch away and back can have the same PID and keyboard generation.
    // Never reuse a visit whose send or release confirmation was interrupted.
    package private(set) var leftApp = false
    package func leaveApp() {
        leftApp = true
        cancel()
    }

    package func current(app: pid_t?, voice: pid_t?, activation: UInt64?) -> Bool {
        !leftApp && self.app == app && self.voice == voice && self.activation == activation
    }

    // When focus moves while an output request is in flight the previous session may
    // already be gone. An idle helper is safe to probe. A pending mute still owns the handover.
    package static func mayControlKeyboard(usesVoiceOver: Bool, sessionReady: Bool, usingPlayer: Bool = false) -> Bool {
        !usesVoiceOver || sessionReady || usingPlayer
    }

    package static func canPrepare(hasLease: Bool, muteIsCurrent: Bool) -> Bool {
        !hasLease || muteIsCurrent
    }

    /// Hold ordinary speech while the helper releases the mute.
    package func step(muted: @autoclosure () -> Bool?, now: ContinuousClock.Instant = .now) -> Step {
        if ready || usingPlayer { return .running }
        guard now < started + .seconds(2) else { return .stop }
        guard muted() == false else { return .wait }
        ready = true
        return .start
    }

    package func offer(_ text: String, source: String? = nil, reply: (@Sendable (Bool) -> Void)? = nil) {
        pending.append((text, source, reply))
    }

    /// Group parts of the same announcement. A later navigation key cancels anything still waiting.
    package func take(opening: Bool = false) -> String? {
        // A silent activation checks the output event with an empty string. Never
        // fetch a field, history entry or clipboard contents to test the route.
        guard !leftApp, ready, !usingPlayer, !sending, !pending.isEmpty || (opening && !accepted) else { return nil }
        sending = true
        replies = pending.compactMap { item in item.reply.map { (item.source, $0) } }
        defer { pending.removeAll() }
        return pending.map { $0.text }.joined(separator: ", ")
    }

    private var accepted = false
    package var keyboardReady: Bool { !leftApp && ready && accepted }
    package var playerReady: Bool { !leftApp && usingPlayer && confirmed }
    @discardableResult package func replied() -> Bool {
        sending = false
        defer { accepted = true }
        resolveReplies(accepted: true)
        return !accepted
    }

    package func cancel(source: String? = nil) {
        let dropped = pending.filter { source == nil || $0.source == source }
        pending.removeAll { source == nil || $0.source == source }
        resolveReplies(accepted: false, source: source)
        for item in dropped { item.reply?(false) }
    }

    private func resolveReplies(accepted: Bool, source: String? = nil) {
        let work = replies.filter { source == nil || $0.source == source }
        replies.removeAll { source == nil || $0.source == source }
        for reply in work { reply.callback(accepted) }
    }

    // Secrets and speech with playback callbacks stay on the local player. Hold the actual
    // submission until VoiceOver is muted, and the mute until the final completion.
    package var beginPlayer: (() -> Void)?
    package var endPlayer: (() -> Void)?
    private var waiting: [(source: String?, submit: (Bool) -> Void)] = []
    private var playing = Set<UUID>()
    private var confirmed = false
    package var usingPlayer: Bool { !playing.isEmpty }

    package func play(id: UUID, source: String?, submit: @escaping (Bool) -> Void) {
        let first = !usingPlayer
        playing.insert(id)
        if confirmed { submit(true); return }
        waiting.append((source, submit))
        if first {
            ready = false
            beginPlayer?()
        }
    }

    package func playerMutedVoiceOver() {
        guard usingPlayer else { return }
        confirmed = true
        let work = waiting
        waiting.removeAll()
        for item in work { item.submit(true) }
    }

    package func playerFinished(_ id: UUID) {
        guard playing.remove(id) != nil, !usingPlayer else { return }
        confirmed = false
        started = .now
        endPlayer?()
    }

    package func cancelWaiting(source: String? = nil) {
        let dropped = waiting.filter { source == nil || $0.source == source }
        waiting.removeAll { source == nil || $0.source == source }
        for item in dropped { item.submit(false) }
    }

    package func retire() {
        beginPlayer = nil
        endPlayer = nil
        cancel()
        cancelWaiting()
        playing.removeAll()
        confirmed = false
        ready = false
        accepted = false
    }
}
