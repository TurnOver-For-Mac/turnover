// SPDX-License-Identifier: GPL-3.0-or-later
// Who leads in an application: TurnOver or VoiceOver. The decision as a pure function of what is known, so it can
// be tested as a table (a code review on 16 Oct 2026: the lead watcher, the hand-over and the tap had no test at
// all). LeadWatcher.shouldLead gathers the inputs and asks here.
import Foundation

nonisolated public enum LeadPolicy {
    nonisolated public struct Inputs {
        public var gameLeads: Bool        // a game TurnOver reads (Steam, a bottle)
        public var pin: Bool?             // switched by hand for this app (the layer's T): on, off, or not touched
        public var leadMode: String       // "apps", "everywhere" or "voiceover" (the three modes)
        public var supported: Bool        // Edition.supports: the supported list, this Mac's extras, an app given to TurnOver
        public var inVoiceOverList: Bool  // given to VoiceOver under "everywhere"
        public var inLeadList: Bool       // in the Apps list
        public init(gameLeads: Bool, pin: Bool?, leadMode: String, supported: Bool, inVoiceOverList: Bool, inLeadList: Bool) {
            self.gameLeads = gameLeads; self.pin = pin; self.leadMode = leadMode
            self.supported = supported; self.inVoiceOverList = inVoiceOverList; self.inLeadList = inLeadList
        }
    }

    /// True: TurnOver leads. The rules, in order:
    /// "VoiceOver everywhere" steps back from every app. A game is TurnOver's while game speech is on.
    /// "TurnOver everywhere" takes every app but the ones given to VoiceOver. Otherwise an unsupported app is
    /// VoiceOver's unless switched on by hand; a supported one follows the hand switch, then the Apps list.
    public static func leads(_ i: Inputs) -> Bool {
        if i.leadMode == "voiceover" { return false }
        if i.gameLeads { return i.pin ?? true }
        if i.leadMode == "everywhere" { return i.pin ?? !i.inVoiceOverList }
        guard i.supported else { return i.pin ?? false }
        if let pin = i.pin { return pin }
        return i.inLeadList
    }
}

/// Finder taking the front from a game by itself while VoiceOver stays on (CoExist). Measured 10 Dec 2026, macOS 27.2.1,
/// VoiceOver on and quiet, TurnOver leading: Steam's Big Picture comes forward, and 0.6 to 0.7 s later Finder makes
/// itself the front app with no key pressed (five times out of five). The decision is a pure function so it can be
/// tested as a table; LeadWatcher.appActivated gathers the inputs.
nonisolated public enum GamePutBack {
    nonisolated public struct Inputs {
        public var newcomerIsFinder: Bool
        public var secondsSinceGame: TimeInterval   // since the game last came forward
        public var keySinceGame: Bool               // a key went down after the game came forward
        public var coexistOn: Bool
        public var voiceOverOn: Bool
        public var putBacksInWindow: Int            // put-backs already made in the last `window` seconds
        public init(newcomerIsFinder: Bool, secondsSinceGame: TimeInterval, keySinceGame: Bool,
                    coexistOn: Bool, voiceOverOn: Bool, putBacksInWindow: Int) {
            self.newcomerIsFinder = newcomerIsFinder; self.secondsSinceGame = secondsSinceGame
            self.keySinceGame = keySinceGame; self.coexistOn = coexistOn
            self.voiceOverOn = voiceOverOn; self.putBacksInWindow = putBacksInWindow
        }
    }
    public enum Decision { case putBack, leave, limitReached }

    public static let maxSeconds: TimeInterval = 1.5
    public static let maxPutBacks = 2
    public static let window: TimeInterval = 10

    public static func decide(_ i: Inputs) -> Decision {
        guard i.coexistOn, i.voiceOverOn, i.newcomerIsFinder, !i.keySinceGame,
              i.secondsSinceGame >= 0, i.secondsSinceGame <= maxSeconds else { return .leave }
        return i.putBacksInWindow >= maxPutBacks ? .limitReached : .putBack
    }
}
