// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

nonisolated public enum VoiceOverKeyPolicy {
    // 10 Dec 2026, the CoExist audit: a browse toggle belongs to one noneditable document in one foreground visit.
    public struct BrowseScope<Document: Equatable> {
        private var document: Document?

        public init() {}
        public var isOn: Bool { document != nil }

        public mutating func toggle(in current: Document?) -> Bool {
            document = document == current ? nil : current
            return isOn
        }

        public mutating func accepts(_ current: Document?) -> Bool {
            if document != current { document = nil }
            return isOn
        }
    }

    // 10 Dec 2026, the CoExist audit: modifiers can lift before the configured toggle's own key does.
    public struct NativeToggle {
        private var held = false

        public init() {}

        public mutating func passes(_ type: CGEventType, isToggle: Bool, isRepeat: Bool) -> Bool {
            if type == .keyUp {
                defer { held = false }
                return held || isToggle
            }
            guard type == .keyDown else { return false }
            if !isRepeat { held = isToggle }
            return held || isToggle
        }
    }

    // 10 Dec 2026, the CoExist audit: pass Return unchanged to the list's Carbon hotkey and protect held repeats.
    public struct ListReturn {
        public enum Decision: Equatable, Sendable { case normal, unchanged, consume }

        private var held = false

        public init() {}

        public mutating func route(_ type: CGEventType, isRepeat: Bool, canSelect: Bool) -> Decision {
            if type == .keyUp {
                defer { held = false }
                return held ? .unchanged : .normal
            }
            guard type == .keyDown else { return .normal }
            if isRepeat { return held ? .consume : canSelect ? .unchanged : .normal }
            held = canSelect
            return held ? .unchanged : .normal
        }
    }

    public enum Command: Equatable, Sendable { case settings, passNext }
    /// Resolve style-specific commands before the legacy NVDA special-key switch.
    public static func command(style: KeyboardStyle, code: Int64, modifiers: Modifiers) -> Command? {
        guard modifiers == .turnover else { return nil }
        if style == .jaws {
            if [120, 22, 9].contains(code) { return .settings } // F2, top-row 6, V
            if code == 20 { return .passNext } // JAWS Insert+top-row 3
        } else if code == 120 { return .passNext }
        return nil
    }
}
