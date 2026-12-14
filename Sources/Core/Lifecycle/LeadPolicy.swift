// SPDX-License-Identifier: GPL-3.0-or-later
// Who leads in an application: TurnOver or VoiceOver. The decision as a pure function of what is known, so it can
// be tested as a table (a code review on 16 Oct 2026: the lead watcher, the hand-over and the tap had no test at
// all). LeadWatcher.shouldLead gathers the inputs and asks here.
import Foundation

nonisolated public enum LeadPolicy {
    /// macOS owns these destinations whenever VoiceOver is available to read them.
    public static func prefersVoiceOver(_ bundle: String) -> Bool {
        bundle == "com.apple.systempreferences" || bundle == "com.apple.VoiceOverUtility"
    }

    nonisolated public struct Inputs {
        public var gameLeads: Bool        // a game TurnOver reads (Steam, a bottle)
        public var pin: Bool?             // switched by hand for this app (the layer's T): on, off, or not touched
        public var leadMode: String       // "apps", "everywhere" or "voiceover" (the three modes)
        public var supported: Bool        // Edition.supports: the supported list, this Mac's extras, an app given to TurnOver
        public var inVoiceOverList: Bool  // given to VoiceOver under "everywhere"
        public var inLeadList: Bool       // in the Apps list
        public var explicitlyWithVoiceOver: Bool  // a recorded off choice in selected-apps mode
        public init(gameLeads: Bool, pin: Bool?, leadMode: String, supported: Bool, inVoiceOverList: Bool, inLeadList: Bool,
                    explicitlyWithVoiceOver: Bool = false) {
            self.gameLeads = gameLeads; self.pin = pin; self.leadMode = leadMode
            self.supported = supported; self.inVoiceOverList = inVoiceOverList; self.inLeadList = inLeadList
            self.explicitlyWithVoiceOver = explicitlyWithVoiceOver
        }
    }

    /// True: TurnOver leads. The rules, in order:
    /// "VoiceOver everywhere" steps back from every app. Games are included unless explicitly given to VoiceOver.
    /// "TurnOver everywhere" takes every app but the ones given to VoiceOver. Otherwise an unsupported app is
    /// VoiceOver's unless switched on by hand; a supported one follows the hand switch, then the Apps list.
    public static func leads(_ i: Inputs) -> Bool {
        if i.leadMode == "voiceover" { return false }
        if i.gameLeads {
            let excluded = i.explicitlyWithVoiceOver || (i.leadMode == "everywhere" && i.inVoiceOverList)
            return i.pin ?? !excluded
        }
        if i.leadMode == "everywhere" { return i.pin ?? !i.inVoiceOverList }
        guard i.supported else { return i.pin ?? false }
        if let pin = i.pin { return pin }
        return i.inLeadList
    }

    // 11 Dec 2026, macOS 27.2: Finder repeatedly took the front from Big Picture with VoiceOver muted.
    // Keep both Steam processes in the game focus and helper admission rules even during the Activity trial.
    @MainActor private static let voiceOverOffApps: Set<String> = [Games.steamBundle, Games.steamHelperBundle]

    @MainActor package static func turnsVoiceOverOff(bundle: String) -> Bool {
        voiceOverOffApps.contains(bundle) || Games.leads(bundle)
    }

    /// The native change CoExist needs, independently of which reader already has the keys.
    /// An off chosen by the person stays theirs when they leave the game.
    @MainActor package static func coexistToggle(bundle: String, turnOverLeads: Bool,
                                                voiceOverEnabled: Bool, offForApp: Bool,
                                                steamActivity: Bool = false, usesVoiceOverSpeech: Bool = false) -> Bool? {
        if usesVoiceOverSpeech || (steamActivity && voiceOverOffApps.contains(bundle)) {
            // VoiceOver is the synthesizer even when TurnOver owns the keyboard.
            return offForApp && !voiceOverEnabled ? true : nil
        }
        if turnOverLeads && turnsVoiceOverOff(bundle: bundle) {
            return voiceOverEnabled ? false : nil
        }
        // The local player can stay on its own after a game.
        return offForApp && !voiceOverEnabled && !turnOverLeads ? true : nil
    }
}

/// 11 Dec 2026, macOS 27.2.1: after Play, Steam Helper and Steam took the front from a native
/// game without a key. Finder then took the front 1.6 s later. Reader ownership is independent.
nonisolated public enum GamePutBack {
    public enum Target { case steamGame, bigPicture, otherGame }
    public enum Newcomer { case finder, steam, steamHelper, other }
    public enum Decision { case putBack, raiseBigPicture, waiting, leave, limitReached }
    package enum LaunchEvidence { case none, steamAncestor, playFallback }

    public struct Inputs {
        public var target: Target
        public var newcomer: Newcomer
        public var secondsSinceGame: TimeInterval
        public var keySinceGame: Bool
        public var coexistOn: Bool
        public var putBacksInWindow: Int
        public var secondsSinceRequest: TimeInterval?

        public init(target: Target, newcomer: Newcomer, secondsSinceGame: TimeInterval, keySinceGame: Bool,
                    coexistOn: Bool, putBacksInWindow: Int, secondsSinceRequest: TimeInterval? = nil) {
            self.target = target
            self.newcomer = newcomer
            self.secondsSinceGame = secondsSinceGame
            self.keySinceGame = keySinceGame
            self.coexistOn = coexistOn
            self.putBacksInWindow = putBacksInWindow
            self.secondsSinceRequest = secondsSinceRequest
        }
    }

    // 11 Dec 2026: In trial 16, Finder arrived 1.99 s after the game and 1.6 s after
    // Steam Helper. A 2.5 s window from the game leaves about half a second of margin.
    public static let maxSeconds: TimeInterval = 2.5
    public static let maxPutBacks = 2
    public static let window: TimeInterval = 10

    /// An unexpected foreground app gets at most one correction per VoiceOver quit, even if activation is refused.
    @MainActor package static func takeAfterVoiceOverQuit(inputAtToggle: inout GameInputSnapshot?,
                                                          secondsSinceToggle: TimeInterval, input: GameInputSnapshot) -> Bool {
        guard let original = inputAtToggle else { return false }
        inputAtToggle = nil
        return (0..<6).contains(secondsSinceToggle) && input.actedBecause(since: original, hardwareOnly: true) == nil
    }

    package static func isWithinPutBackWindow(secondsSinceGame: TimeInterval,
                                             secondsSinceRequest: TimeInterval?,
                                             raiseBigPicture: Bool) -> Bool {
        if raiseBigPicture {
            return secondsSinceRequest.map { (0..<2).contains($0) } == true
        }
        return (0...maxSeconds).contains(secondsSinceGame)
    }

    public static func decide(_ i: Inputs) -> Decision {
        let answeringForBigPicture = i.target == .bigPicture && i.newcomer == .steam
        // 11 Dec 2026: Finder took Big Picture's place while VoiceOver was off.
        guard i.coexistOn, !i.keySinceGame,
              isWithinPutBackWindow(secondsSinceGame: i.secondsSinceGame,
                                    secondsSinceRequest: i.secondsSinceRequest,
                                    raiseBigPicture: answeringForBigPicture) else { return .leave }
        let steamTookGame = i.target == .steamGame && (i.newcomer == .steam || i.newcomer == .steamHelper)
        guard i.newcomer == .finder || steamTookGame || answeringForBigPicture else { return .leave }
        // Steam, Helper and Steam again can arrive within milliseconds while one activation is in flight.
        if i.target == .steamGame, let elapsed = i.secondsSinceRequest, (0..<0.25).contains(elapsed) { return .waiting }
        guard i.putBacksInWindow < maxPutBacks else { return .limitReached }
        return answeringForBigPicture ? .raiseBigPicture : .putBack
    }

    package static func hasSteamAncestor(_ pid: pid_t, clients: Set<pid_t>, parent: (pid_t) -> pid_t?) -> Bool {
        guard pid > 1, !clients.isEmpty, !clients.contains(pid) else { return false }
        var current = pid
        for _ in 0..<8 {
            guard let next = parent(current), next > 1, next != current else { return false }
            if clients.contains(next) { return true }
            current = next
        }
        return false
    }

    /// A launcher can have exited by activation. Only accept an app newly launched after Enter
    /// during the same visit to Steam. Switching to an already running app cannot qualify.
    package static func matchesPlayLaunch(steamFrontSince: Date?, enterAt: Date?, launchedAt: Date?, now: Date) -> Bool {
        guard let steamFrontSince, let enterAt, let launchedAt else { return false }
        return steamFrontSince <= enterAt && enterAt <= launchedAt && launchedAt <= now &&
            now.timeIntervalSince(enterAt) <= 3
    }

    package static func playLaunchEvidence(steamFrontSince: Date?, enterAt: Date, launchedAt: Date?, now: Date,
                                           knownRegularApp: @autoclosure () -> Bool,
                                           isDefaultBrowser: @autoclosure () -> Bool) -> LaunchEvidence {
        guard matchesPlayLaunch(steamFrontSince: steamFrontSince, enterAt: enterAt, launchedAt: launchedAt, now: now),
              !knownRegularApp(), !isDefaultBrowser() else { return .none }
        return .playFallback
    }
}
