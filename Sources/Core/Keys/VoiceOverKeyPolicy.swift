// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Carbon.HIToolbox

nonisolated public enum VoiceOverKeyPolicy {
    // 10 Dec 2026, the CoExist audit review: modifier changes during a press must keep the original routing.
    public struct NativeToggle {
        private var held = false

        public init() {}

        public mutating func passes(_ type: CGEventType, isToggle: Bool, isRepeat: Bool) -> Bool {
            if type == .keyUp {
                defer { held = false }
                return held
            }
            guard type == .keyDown else { return false }
            if !isRepeat { held = isToggle }
            return held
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

    public enum Command: Equatable, Sendable {
        case settings, passNext, menu, unavailable
        case voiceOver(String, times: Int = 1)
    }
    public static let rotorKey = "vo+u"

    /// Resolve style-specific commands before the legacy NVDA special-key switch.
    public static func command(style: KeyboardStyle, code: Int64, modifiers: Modifiers) -> Command? {
        guard style.family == .windows else { return nil }
        // 10 Dec 2026: an app's status bar is distinct from the system's status menus.
        if code == 119, modifiers == [.turnover, .shift], style == .nvda || style == .jaws { return .unavailable }
        // 10 Dec 2026: VO-U opens VoiceOver's rotor. Its list order is configurable and depends on context.
        if modifiers == .turnover, (style == .nvda && code == 98) || (style == .jaws && (96...98).contains(code)) {
            return .voiceOver(rotorKey)
        }
        if style == .jaws {
            // 10 Dec 2026: VoiceOver equivalents of the JAWS keymap's commands.
            switch (code, modifiers) {
            case (120, .turnover), (22, .turnover), (9, .turnover): return .settings
            case (20, .turnover): return .passNext
            case (43, .turnover), (0, [.turnover, .shift]):
                let action = code == 43 ? "run:reportCurrentCharacter" : "run:jaws_saySelection"
                return JAWSKeypad.voiceOverKey(for: action).map { .voiceOver($0) }
            case (45, .turnover): return .voiceOver("vo+command+pageDown")
            case (16, .turnover): return .voiceOver("vo+command+pageUp")
            case (109, .turnover): return .voiceOver("vo+f1", times: 2) // Application Chooser
            case (103, .turnover): return .voiceOver("vo+m", times: 2) // Status menus
            case (8, [.turnover, .option, .shift]): return .voiceOver("vo+c")
            case (15, [.turnover, .option, .shift]): return .voiceOver("vo+r")
            case (9, [.turnover, .option]), (7, [.turnover, .option]), (45, [.turnover, .shift]):
                return .unavailable // Braille mode, clipboard, and app status bar
            default: break
            }
        } else if modifiers == .turnover {
            if code == 120 { return .passNext }
            if code == 45 { return .menu }
        }
        return nil
    }

    public enum BrowseCommand: Equatable, Sendable {
        case landmark, search(commandName: String?, fallbackKey: Int64)
    }

    // 10 Dec 2026, the CoExist audit review: the named Quick Nav commands are more specific than
    // the VoiceOver heading and form-control chords available with AppleScript disabled.
    public static func browseCommand(code: Int64, backwards: Bool) -> BrowseCommand? {
        let key = KeyNames.name(for: code)
        let target: (item: String, fallbackKey: Int64)
        let formControl = Int64(kVK_ANSI_J)
        switch key {
        case "1", "2", "3", "4", "5", "6":
            target = ("heading level \(key)", Int64(kVK_ANSI_H))
        case "d": return .landmark
        case "e": target = ("text field", formControl)
        case "b": target = ("button", formControl)
        case "x": target = ("checkbox", formControl)
        case "r": target = ("radio group", formControl)
        case "c": return .search(commandName: nil, fallbackKey: formControl) // VoiceOver has no distinct combo-box command.
        default: return nil
        }
        return .search(commandName: "find \(backwards ? "previous" : "next") \(target.item)", fallbackKey: target.fallbackKey)
    }
}
