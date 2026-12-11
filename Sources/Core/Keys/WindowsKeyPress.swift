// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

/// 11 Dec 2026: the keyboard worker retains the first down's delivery so modifier changes cannot alter the release.
nonisolated package struct WindowsKeyPress {
    package enum Delivery: Equatable {
        case unchanged
        case rewritten(code: Int64, flags: CGEventFlags)

        package func apply(to event: CGEvent) {
            guard case .rewritten(let code, let flags) = self else { return }
            event.setIntegerValueField(.keyboardEventKeycode, value: code)
            event.flags = flags
        }
    }

    private var held: [Int64: Delivery] = [:]

    package init() {}

    package mutating func remember(_ delivery: Delivery, for code: Int64) {
        held[code] = delivery
    }

    package mutating func continuation(_ type: CGEventType, code: Int64, isRepeat: Bool) -> Delivery? {
        if type == .keyUp { return held.removeValue(forKey: code) }
        guard type == .keyDown else { return nil }
        if isRepeat { return held[code] }
        // 11 Dec 2026: secure input and handovers can hide the release. A fresh down starts a new press.
        held.removeValue(forKey: code)
        return nil
    }
}
