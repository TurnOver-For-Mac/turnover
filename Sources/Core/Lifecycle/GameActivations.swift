// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

package struct GameInputSnapshot {
    private let readerKey: Date
    private let keys, modifiers, leftClicks, rightClicks: UInt32
    private let commandDown: Bool

    package init(readerKey: Date = .distantPast, keys: UInt32 = 0, modifiers: UInt32 = 0,
                 leftClicks: UInt32 = 0, rightClicks: UInt32 = 0, commandDown: Bool = false) {
        self.readerKey = readerKey
        self.keys = keys
        self.modifiers = modifiers
        self.leftClicks = leftClicks
        self.rightClicks = rightClicks
        self.commandDown = commandDown
    }

    package func acted(since arrival: Self) -> Bool {
        if commandDown || readerKey != arrival.readerKey || keys != arrival.keys ||
            leftClicks != arrival.leftClicks || rightClicks != arrival.rightClicks { return true }
        // 11 Dec 2026: Steam may arrive while Command is still down in the app switcher.
        // Releasing that same Command completes the choice. Any further modifier change wins.
        let finishedSwitch = arrival.commandDown && modifiers == (arrival.modifiers &+ 1)
        return modifiers != arrival.modifiers && !finishedSwitch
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
                                   input: GameInputSnapshot, gameLeads: Bool,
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

        if let visit {
            // 11 Dec 2026: never raise Big Picture over the game on Steam's own round trip.
            // Command-Tab or a click since the game took the front makes Steam a user choice.
            let userLeftGame = launchedGame.map { input.acted(since: $0.input) } ?? true
            if visit.target == .steamGame || userLeftGame {
                putBackTimes.removeAll { now.timeIntervalSince($0) >= GamePutBack.window }
                let decision = GamePutBack.decide(.init(target: visit.target, newcomer: newcomer,
                    secondsSinceGame: now.timeIntervalSince(visit.arrived), keySinceGame: input.acted(since: visit.input),
                    coexistOn: true, voiceOverOn: true, putBacksInWindow: putBackTimes.count,
                    secondsSinceRequest: visit.requested.map { now.timeIntervalSince($0) }))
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
            guard gameLeads else { visit = nil; return .leave }
            target = newcomer == .steamHelper ? .bigPicture : .otherGame
        }

        // 11 Dec 2026: keep the key or Dock click that began a switch out through Steam's
        // client/helper bounce. A later Steam arrival starts with a fresh input record.
        var arrivalInput = input
        if isSteam, previousSteam != nil, let visit, visit.target != .steamGame,
           (0..<1).contains(now.timeIntervalSince(visit.arrived)) {
            arrivalInput = visit.input
        }
        visit = Visit(app: app, target: target, arrived: now, input: arrivalInput)
        return .leave
    }

    package mutating func didRequest(at now: Date, raiseBigPicture: Bool) {
        visit?.requested = raiseBigPicture ? nil : now
        putBackTimes.append(now)
    }
}
