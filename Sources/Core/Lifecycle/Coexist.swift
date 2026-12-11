// SPDX-License-Identifier: GPL-3.0-or-later
// CoExist (16 to 18 Oct 2026): VoiceOver stays running alongside TurnOver. TurnOver takes the keys and speaks in its
// own apps and steps back in every other; VoiceOver, silenced by the audio tap (VoiceOverTap, the voiceover-quiet
// helper) wherever TurnOver reads, is heard everywhere else, and in password fields and macOS's own prompts, which are
// VoiceOver's. On unless turned off: the `coexist` default (TurnOver's Settings, CoExist).
import Foundation
import TurnOverControl

public enum Coexist {
    /// Read once at start (the keyboard thread asks on every key); a change restarts TurnOver. The Key helper applies
    /// the same rule.
    /// The build 26 update page's choice sets `coexist` before anything reads this; read it earlier at launch and the
    /// choice only takes effect at the next start (the review, 10 Dec 2026).
    nonisolated public static let on: Bool = wouldBeOn
    /// The setting as it stands now: off unless turned on (experimental since 28 Oct 2026).
    /// macOS 14.2 at least: VoiceOver is kept quiet by an audio process tap, which earlier macOS hasn't; there, two
    /// voices would speak at once, so TurnOver works the old way (VoiceOver off where TurnOver reads).
    nonisolated public static var wouldBeOn: Bool {
        guard CoexistAvailability.isSupported else { return false }
        return (UserDefaults.standard.object(forKey: "coexist") as? Bool) ?? false
    }
}

// 10 Dec 2026, the CoExist audit review: a delayed handback belongs to one suspension.
package final class CoexistSuspension {
    package enum Foreground { case ordinary, direct, game }
    private var pending: UUID?
    private var restoring: UUID?

    package init() {}

    package func begin() -> UUID {
        let id = UUID()
        pending = id
        restoring = nil
        return id
    }

    package func resume(foreground: Foreground, retireRestore: () -> Void) {
        pending = nil
        if restoring == nil || foreground != .ordinary {
            restoring = nil
            retireRestore()
        }
    }

    package func mayRestore(_ id: UUID, foreground: @autoclosure () -> Foreground, suspended: Bool) -> Bool {
        restoring == id && (suspended || foreground() == .ordinary)
    }

    package func finish(_ id: UUID, release: () -> Void, restore: () -> Void) {
        guard pending == id else { return }
        release()
        guard pending == id else { return }
        pending = nil
        restoring = id
        restore()
    }
}
