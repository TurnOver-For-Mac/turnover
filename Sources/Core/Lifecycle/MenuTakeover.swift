// SPDX-License-Identifier: GPL-3.0-or-later
// 10 Dec 2026, the CoExist audit: a temporary command belongs to its foreground process and keyboard activation.
import Foundation

package final class MenuTakeover {
    package static let timeout: TimeInterval = 5
    package let origin: pid_t
    private let deadline: TimeInterval
    private var generation: UInt64?
    private let ownsActivation: Bool
    package var commandStarted = false

    package init(origin: pid_t, now: TimeInterval, existingActivation: UInt64?, inheriting: Bool) {
        self.origin = origin
        deadline = now + Self.timeout
        generation = existingActivation
        ownsActivation = existingActivation == nil || inheriting
    }

    package func bind(_ activation: UInt64) {
        if generation == nil { generation = activation }
    }

    package var ownedGeneration: UInt64? { ownsActivation ? generation : nil }

    package func owns(_ activation: UInt64?) -> Bool {
        activation != nil && activation == ownedGeneration
    }

    package func allows(front: pid_t?, activation: UInt64?, now: TimeInterval) -> Bool {
        front == origin && (commandStarted || now < deadline) && (generation == nil || generation == activation)
    }
}
