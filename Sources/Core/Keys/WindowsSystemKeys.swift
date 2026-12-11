// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

nonisolated package enum WindowsSystemKeys {
    package static let applications = "kb:applications"
    package static let contextMenu = "kb:shift+f10"
    package static let dock = ["kb:control+escape", "kb:option+t"]
    package static let forceQuit = ["kb:control+shift+escape", "kb:control+command+backspace", "kb:control+command+delete"]

    package struct Shortcut {
        package let keys: [String]
        package let target: KeyboardGesture

        init(_ keys: [String], _ target: String) {
            self.keys = keys
            self.target = KeyboardGesture(identifier: target)!
        }
    }

    package static let lock = Shortcut(["kb:option+l"], "kb:control+command+q")
    package static let spotlight = Shortcut(["kb:option+r", "kb:option+s"], "kb:command+space")
    package static let emoji = Shortcut(["kb:option+."], "kb:control+command+space")
    package static let screenshot = Shortcut(["kb:option+shift+s"], "kb:command+shift+4")
    package static let minimise = Shortcut(["kb:option+downArrow"], "kb:command+m")
    package static let minimiseAll = Shortcut(["kb:option+m"], "kb:command+option+m")

    private static let native = [lock, spotlight, emoji, screenshot, minimise, minimiseAll]

    package static func identifier(code: Int64, flags: CGEventFlags) -> String {
        var modifiers = Modifiers()
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        return "kb:" + (modifiers.names + [KeyNames.name(for: code)]).joined(separator: "+")
    }

    package static func nativeTarget(for identifier: String) -> KeyboardGesture? {
        native.first { $0.keys.contains(identifier) }?.target
    }
}
