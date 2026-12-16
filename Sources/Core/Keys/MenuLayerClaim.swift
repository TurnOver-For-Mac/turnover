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
