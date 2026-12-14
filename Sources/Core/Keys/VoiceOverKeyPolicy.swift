// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Carbon.HIToolbox
import Foundation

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

    nonisolated package enum SpeechArrow: Int64, Sendable {
        case previous = 123, next = 124, lower = 125, raise = 126

        package static let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]

        package var command: String {
            switch self {
            case .previous: "open previous speech attribute guide"
            case .next: "open next speech attribute guide"
            case .lower: "select next option down in speech attribute guide"
            case .raise: "select next option up in speech attribute guide"
            }
        }
    }

    nonisolated package struct SpeechControls {
        private enum Press {
            case command, verbosityNavigation
        }

        private static let voiceOverModifiers: CGEventFlags = [.maskControl, .maskAlternate]
        private static let modifierMask: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift, .maskSecondaryFn]

        private var held: [Int64: Press] = [:]
        private var lastVerbosityActivity: TimeInterval?

        package init() {}

        package mutating func passes(_ type: CGEventType, code: Int64, flags: CGEventFlags,
                                     isRepeat: Bool, enabled: Bool,
                                     nativeArrowsDuringSetup: @autoclosure () -> Bool = false,
                                     now: TimeInterval) -> Bool {
            // VoiceOver owns the rotor. Limit how long we assume it is still open.
            if !enabled || lastVerbosityActivity.map({ now - $0 >= 20 }) == true {
                lastVerbosityActivity = nil
            }

            if type == .keyUp { return held.removeValue(forKey: code) != nil }
            guard type == .keyDown else { return false }
            if isRepeat {
                guard let press = held[code] else { return false }
                if press == .verbosityNavigation, lastVerbosityActivity != nil {
                    lastVerbosityActivity = now
                }
                return true
            }
            // A fresh down starts a new press even if the tap missed the previous release.
            held.removeValue(forKey: code)
            let modifiers = flags.intersection(Self.modifierMask)
            let isArrow = SpeechArrow(rawValue: code) != nil
            if isArrow, modifiers.subtracting(.maskSecondaryFn) == SpeechArrow.modifiers,
               enabled || nativeArrowsDuringSetup() {
                lastVerbosityActivity = nil
                held[code] = .command
                return true
            }
            guard enabled else { return false }

            if code == Int64(kVK_ANSI_V), modifiers == Self.voiceOverModifiers {
                lastVerbosityActivity = lastVerbosityActivity == nil ? now : nil
                held[code] = .command
                return true
            }
            guard lastVerbosityActivity != nil else { return false }

            if isArrow, modifiers.subtracting(.maskSecondaryFn).isEmpty {
                lastVerbosityActivity = now
                held[code] = .verbosityNavigation
                return true
            }

            lastVerbosityActivity = nil
            switch (code, modifiers) {
            case (Int64(kVK_Space), []), (Int64(kVK_Return), []), (Int64(kVK_Escape), []),
                 (Int64(kVK_Tab), .maskSecondaryFn):
                held[code] = .command
                return true
            default:
                return false
            }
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
        case quit, openLog, shortcuts
        case clickAtPointer(right: Bool)
        case partialLine(toCursor: Bool)
        case clipboard, appVersion, appModule, time, timeWithSeconds, statusBar, focusedShortcut
        case settingsSection(String), profiles, saveSettings, revertSettings, reloadPlugins, markLog
        case voiceOver(String, times: Int = 1)
    }
    public static let rotorKey = "vo+u"

    /// Resolve style-specific commands before the legacy NVDA special-key switch.
    public static func command(style: KeyboardStyle, code: Int64, modifiers: Modifiers, desktop: Bool = false) -> Command? {
        guard style.family == .windows else { return nil }
        // 10 Dec 2026: an app's status bar is distinct from the system's status menus.
        if code == 119, style == .nvda || style == .jaws,
           modifiers == [.turnover, .shift] || (desktop && modifiers == .turnover) { return .statusBar }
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
            case (4, .turnover): return .voiceOver("vo+s")
            case (34, [.turnover, .control]): return .voiceOver("vo+p")
            case (32, [.turnover, .control]): return .voiceOver("vo+shift+pageUp")
            case (31, [.turnover, .control]): return .voiceOver("vo+shift+pageDown")
            case (41, .turnover): return .voiceOver("vo+shift+f4") // Reader cursor to keyboard focus
            case (39, .turnover): return .voiceOver("vo+command+f4") // Keyboard focus to reader cursor
            case (42, .turnover): return .voiceOver("vo+\\")
            case (28, .turnover): return .clickAtPointer(right: false)
            case (25, .turnover): return .clickAtPointer(right: true)
            case (122, [.turnover, .shift]): return .voiceOver("vo+f3")
            case (122, .turnover): return .voiceOver("vo+shift+h")
            case (38, [.turnover, .control, .shift]): return .menu
            case (118, .turnover): return .quit
            case (122, [.turnover, .control]): return .openLog
            case (4, [.turnover, .control, .shift]): return .shortcuts
            case (7, [.turnover, .option]): return .clipboard
            case (9, [.turnover, .control]): return .appVersion
            case (12, .turnover): return .appModule
            case (111, [.turnover, .control]): return .timeWithSeconds
            case (45, [.turnover, .shift]): return .statusBar
            case (43, [.turnover, .shift]): return .focusedShortcut
            case (38, [.turnover, .shift]): return .partialLine(toCursor: true)
            case (37, [.turnover, .shift]): return .partialLine(toCursor: false)
            case (116, [.turnover, .shift]): return .voiceOver("vo+r", times: 2)
            case (121, [.turnover, .shift]): return .voiceOver("vo+c", times: 2)
            case (9, [.turnover, .option]): return .unavailable // Braille mode
            default: break
            }
        } else if modifiers == .turnover {
            if code == 120 { return .passNext }
            if code == 45 { return .menu }
            if style == .nvda {
                if code == 12 { return .quit }
                if code == 122 { return .openLog }
            }
        }
        // 11 Dec 2026: both Windows styles inherit these built-in NVDA commands after explicit JAWS bindings.
        guard style == .nvda || style == .jaws else { return nil }
        if modifiers == .turnover {
            if code == 8 { return .clipboard }
            if code == 111 { return .time }
        }
        if modifiers == [.turnover, .control, .shift] {
            if code == 122 { return .markLog }
            if code == 47 { return .focusedShortcut }
        }
        guard modifiers == [.turnover, .control] else { return nil }
        switch code {
        case 5, 46: return .settings
        case 9, 1: return .settingsSection("Speech")
        case 0: return .settingsSection("Braille")
        case 32: return .settingsSection("Sounds")
        case 40: return .settingsSection("Keyboard")
        case 31: return .settingsSection("Item details")
        case 11: return .settingsSection("Web pages")
        case 2: return .settingsSection("Documents")
        case 35: return .profiles
        case 122: return .appModule
        case 8: return .saveSettings
        case 15: return .revertSettings
        case 99: return .reloadPlugins
        default: return nil
        }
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
