// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

package struct GameInputSnapshot {
    private let readerKey: Date
    private let keys, modifiers, leftClicks, rightClicks: UInt32
    private let commandDown: Bool
    private let modifierDown: Bool
    private let secondsSinceKeyOrClick: TimeInterval

    package init(readerKey: Date = .distantPast, keys: UInt32 = 0, modifiers: UInt32 = 0,
                 leftClicks: UInt32 = 0, rightClicks: UInt32 = 0, commandDown: Bool = false,
                 modifierDown: Bool? = nil, secondsSinceKeyOrClick: TimeInterval = .infinity) {
        self.modifierDown = modifierDown ?? commandDown
        self.readerKey = readerKey
        self.keys = keys
        self.modifiers = modifiers
        self.leftClicks = leftClicks
        self.rightClicks = rightClicks
        self.commandDown = commandDown
        self.secondsSinceKeyOrClick = secondsSinceKeyOrClick
    }

    fileprivate var choseSteam: Bool { commandDown || (0...0.5).contains(secondsSinceKeyOrClick) }

    package func acted(since arrival: Self) -> Bool { actedBecause(since: arrival) != nil }

    /// Which input counts as the person acting, for the log (11 Dec 2026: "key since true" was logged with no key pressed).
    package func actedBecause(since arrival: Self, hardwareOnly: Bool = false) -> String? {
        if commandDown { return "command down" }
        if !hardwareOnly, readerKey != arrival.readerKey { return "reader key" }
        if keys != arrival.keys { return "key \(keys &- arrival.keys)" }
        if leftClicks != arrival.leftClicks || rightClicks != arrival.rightClicks { return "click" }
        // 11 Dec 2026: Steam may arrive while Command is still down in the app switcher.
        // Releasing that same Command completes the choice. Any further modifier change wins.
        let finishedSwitch = arrival.commandDown && modifiers == (arrival.modifiers &+ 1)
        // 11 Dec 2026: Steam's arrival can be seen before Command Tab's Command release is counted ("modifier 1" logged
        // with no other input, twice). Modifiers that change and all come back up, with no key, are not a choice.
        return modifiers != arrival.modifiers && !finishedSwitch && modifierDown ? "modifier \(modifiers &- arrival.modifiers)" : nil
    }
}

/// 11 Dec 2026: Steam's client, Big Picture and the game can activate in quick succession.
/// A confirmed launch survives visits to other apps. A match based only on Enter lasts one visit.
package struct GameActivations<App: Equatable> {
    package struct Visit {
        package let app: App
        package let target: GamePutBack.Target
        package let arrived: Date
        package let input: GameInputSnapshot
        fileprivate let userChoseSteam: Bool?
        package fileprivate(set) var requested: Date?
    }

    package private(set) var visit: Visit?
    package private(set) var launchedGame: (app: App, input: GameInputSnapshot)?
    private var steamFrontSince: Date?
    private var putBackTimes: [Date] = []
    package var lastRequest: Date? { putBackTimes.last }

    package init() {}

    package mutating func terminated(_ app: App) {
        if launchedGame?.app == app { launchedGame = nil }
        if visit?.app == app { visit = nil }
    }

    package mutating func endVisit() {
        visit = nil
        steamFrontSince = nil
    }

    package mutating func activate(_ app: App, newcomer: GamePutBack.Newcomer, at now: Date,
                                   input: GameInputSnapshot, gameLeads: Bool, blankSteamOverBigPicture: Bool = false,
                                   launchEvidence: (Date?) -> GamePutBack.LaunchEvidence) -> GamePutBack.Decision {
        let previousSteam = steamFrontSince
        let isSteam = newcomer == .steam || newcomer == .steamHelper
        steamFrontSince = isSteam ? (previousSteam ?? now) : nil
        if visit?.app == app {
            // A confirmation or duplicate must preserve input during a return. Steam's client
            // can still answer a pending Big Picture request after the helper itself appears.
            if visit?.target != .bigPicture { visit?.requested = nil }
            return .leave
        }

        var decision: GamePutBack.Decision = .leave
        if let visit {
            // 11 Dec 2026: while a game runs, Steam is protected only if its arrival was a user choice.
            let canPutBack = launchedGame.map { game in
                visit.userChoseSteam ?? input.acted(since: game.input)
            } ?? true
            if visit.target == .steamGame || canPutBack {
                putBackTimes.removeAll { now.timeIntervalSince($0) >= GamePutBack.window }
                // The empty Steam client can displace its own Big Picture window on arrival,
                // even without a preceding Finder correction. Use the normal bounded return
                // only for a verified blank client, with no intervening user input.
                let age = now.timeIntervalSince(visit.arrived)
                let acted = input.acted(since: visit.input)
                if blankSteamOverBigPicture, visit.target == .bigPicture, newcomer == .steam,
                   visit.requested == nil, (0..<0.5).contains(age), !acted {
                    decision = putBackTimes.count < GamePutBack.maxPutBacks ? .putBack : .limitReached
                } else {
                    decision = GamePutBack.decide(.init(target: visit.target, newcomer: newcomer,
                        secondsSinceGame: age, keySinceGame: acted, coexistOn: true,
                        putBacksInWindow: putBackTimes.count,
                        secondsSinceRequest: visit.requested.map { now.timeIntervalSince($0) }))
                }
                switch decision {
                case .putBack, .raiseBigPicture, .waiting: return decision
                case .leave, .limitReached: break
                }
            }
        }

        let target: GamePutBack.Target
        let evidence: GamePutBack.LaunchEvidence
        if launchedGame?.app == app {
            evidence = .steamAncestor
        } else {
            evidence = newcomer == .other ? launchEvidence(previousSteam) : .none
        }
        switch evidence {
        case .steamAncestor:
            launchedGame = (app, input)
            target = .steamGame
        case .playFallback:
            target = .steamGame
        case .none:
            guard gameLeads else { visit = nil; return decision }
            target = newcomer == .steamHelper ? .bigPicture : .otherGame
        }

        // 11 Dec 2026: the first arrival of a Steam bounce determines whether the user chose
        // Steam. Keep that choice and the original input counts through the client/helper switch.
        var arrivalInput = input
        var userChoseSteam = isSteam ? input.choseSteam : nil
        if isSteam, previousSteam != nil, let visit, visit.target != .steamGame,
           (0..<1).contains(now.timeIntervalSince(visit.arrived)) {
            arrivalInput = visit.input
            userChoseSteam = visit.userChoseSteam
        }
        // A fresh user-initiated entry deserves its own attempts. Automatic bounces
        // through Finder or between Steam processes keep the existing limit.
        if isSteam, previousSteam == nil, input.choseSteam { putBackTimes.removeAll() }
        visit = Visit(app: app, target: target, arrived: now, input: arrivalInput, userChoseSteam: userChoseSteam)
        return decision
    }

    package mutating func didRequest(at now: Date, raiseBigPicture: Bool) {
        visit?.requested = raiseBigPicture ? nil : now
        putBackTimes.append(now)
    }
}
