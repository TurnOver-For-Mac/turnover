// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A VoiceOver layer claim belongs to the app that was in front when it opened (10 Dec 2026).
package struct MenuLayerClaim: Equatable {
    private let id = UUID()
    private let pid: pid_t
    private let keys: Set<String>

    package init(pid: pid_t, keys: Set<String>) {
        self.pid = pid
        self.keys = keys
    }

    package func isForApp(_ frontPID: pid_t?) -> Bool { frontPID == pid }

    package func listedKeys(in order: [String]) -> [String] { order.filter { keys.contains($0) } }
}

/// Both readers offer the same direct style choices. K remains an unlisted shortcut.
package enum MenuLayerKeys {
    package static let keyboardStyles: [String: KeyboardStyle] = [
        "j": .jaws,
        "v": .voiceOver,
        "n": .nvda,
    ]
    package static let listOrder = ["m", "s", "j", "v", "n", "t", "d", "a", "w", "h", "i", "c", "g", "r", "e", "/"]

    // Consult the installed plugins only when presenting a list. A direct N or J can still explain how to install it.
    package static var availableOrder: [String] {
        visibleKeys(installed: Set(KeyboardStylePlugin.allCases.filter(\.isAvailable).map(\.style)))
    }

    package static func visibleKeys(installed: Set<KeyboardStyle>) -> [String] {
        listOrder.filter { key in
            guard let style = keyboardStyles[key] else { return true }
            return style == .voiceOver || installed.contains(style)
        }
    }
}
