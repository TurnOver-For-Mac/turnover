// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverSpeech

/// Main-actor handback admission. The app supplies its current reader state; tests supply fake reader effects.
/// Deferring during wake must leave the incident claimable, whereas a delivery invalidated by output/cancellation
/// must never release a newer reader's mute lease (28 Oct 2026, issue 71).
public enum SpeechOutputRecovery {
    public enum ReaderState { case inactive, intentionallyQuiet, waking, required }

    /// Publish and transfer on main so a reader command cannot interrupt the change of owner.
    package static func install(_ fresh: SpeechPlayer, replacing old: SpeechPlayer, active: Bool) {
        fresh.inheritSettings(from: old)
        Speech.player = fresh
        if active { fresh.carryUnheard(from: old) }
        old.retire()
    }

    /// A live reader can hand back only for a current failure while it expects speech. Replacement failures
    /// also claim against the outstanding words, because on-demand reading can be active while idle.
    @discardableResult
    package static func receive(_ failure: SpeechOutputFailure, from source: SpeechPlayer, isCurrent: Bool,
                                active: Bool, mode: SpeechMode, waking: () -> Bool, handBack: () -> Void) -> Bool {
        guard isCurrent,
              active,
              mode == .talk || mode == .onDemand,
              !source.isPaused else { return false }
        return receive(failure, isCurrent: true, state: waking() ? .waking : .required, handBack: handBack)
    }

    nonisolated package static func wakeGraceCovers(_ replacement: SpeechOutputFailure.Replacement, at now: Date,
                                                    until: Date, awakeAt: Date?, sessionLocked: Bool,
                                                    handingBack: Bool = false) -> Bool {
        if sessionLocked { return true }
        guard now < until else { return false }
        guard let awakeAt else { return true }
        if replacement.outputChanged {
            // A candidate can restore speech immediately after unlock. Give an old route failure a fresh
            // window before giving up on it, including when the screen was locked and the Mac stayed awake.
            return handingBack && replacement.began < awakeAt && now.timeIntervalSince(awakeAt) < 3
        }
        return replacement.began.timeIntervalSince(awakeAt) < 3
    }

    @discardableResult
    public static func receive(_ failure: SpeechOutputFailure, isCurrent: Bool, state: ReaderState,
                               handBack: () -> Void) -> Bool {
        guard isCurrent, state == .required, failure.claim() else { return false }
        handBack()
        return true
    }
}
