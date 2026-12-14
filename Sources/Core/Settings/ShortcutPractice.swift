// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

package struct ShortcutPractice {
    package enum Step: Equatable {
        case menu, menuList, layer, layerPrompt, layerList, turnOff, turnOn, giveToVoiceOver, giveToTurnOver, finished
    }

    package enum Key: Equatable {
        case menu, layer, period, slash, down, up, escape
    }

    package enum Effect: Equatable {
        case show, hint, close, pass
    }

    package private(set) var step: Step = .menu

    package init(resumeSetup: Bool = false) {
        if resumeSetup { step = .finished }
    }

    package mutating func press(_ key: Key) -> Effect {
        switch (step, key) {
        case (.menu, .menu): step = .menuList
        case (.menuList, .escape): step = .layer
        case (.layer, .layer): step = .layerPrompt
        case (.layerPrompt, .down), (.layerPrompt, .up): step = .layerList
        case (.layerPrompt, .escape), (.layerList, .escape): step = .turnOff
        case (.turnOff, .period): step = .turnOn
        case (.turnOn, .period): step = .giveToVoiceOver
        case (.giveToVoiceOver, .slash): step = .giveToTurnOver
        case (.giveToTurnOver, .slash): step = .finished
        case (_, .escape): return .close
        case (_, .down), (_, .up): return .pass
        default: return .hint
        }
        return .show
    }

    package mutating func back() {
        step = switch step {
        case .menu, .menuList, .layer: .menu
        case .layerPrompt, .layerList, .turnOff: .layer
        case .turnOn, .giveToVoiceOver: .turnOff
        case .giveToTurnOver, .finished: .giveToVoiceOver
        }
    }

    private static let seenKey = "shortcutPractice1Seen"
    private static let setupKey = "shortcutPractice1Setup"

    // macOS may quit and reopen TurnOver as part of granting Input Monitoring.
    // Resume on setup, without rehearsing a reader change or replaying its sound.
    package static func reachedSetup(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: setupKey)
    }

    package static func resumeSetup(settingsExisted: Bool, defaults: UserDefaults = .standard) -> Bool {
        settingsExisted && !defaults.bool(forKey: seenKey) && defaults.bool(forKey: setupKey)
    }

    package static func isDue(settingsExisted: Bool, defaults: UserDefaults = .standard) -> Bool {
        !settingsExisted || !defaults.bool(forKey: seenKey)
    }

    package static func markSeen(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: seenKey)
        defaults.removeObject(forKey: setupKey)
    }
}
