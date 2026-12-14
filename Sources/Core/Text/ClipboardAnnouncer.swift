// SPDX-License-Identifier: GPL-3.0-or-later
// Saying what the clipboard keys did: Command+C "copied", Command+X "cut", Command+V "pasted",
// Command+Option+C (Finder's Copy as Pathname) "copied path". Copy and cut are only announced when
// the clipboard really changed, so Command+C with nothing selected stays quiet, as it does nothing.
import Foundation
import AppKit

public enum ClipboardAnnouncer {
    /// Called on the keyboard thread for every key down, before the key reaches the application.
    static func keyDown(_ g: KeyboardGesture) {
        guard !g.isTurnOverModifier, !g.isRepeat else { return }
        let key = g.keyName
        let mods = g.modifiers
        let kind: String?
        switch (key, mods) {
        case ("c", [.command]): kind = "copied"
        case ("x", [.command]): kind = "cut"
        case ("v", [.command]): kind = "pasted"
        case ("v", [.command, .option, .shift]), ("v", [.command, .shift]): kind = "pasted"   // paste and match style
        case ("c", [.command, .option]): kind = "copied path"
        default: kind = nil
        }
        guard let kind else { return }
        if kind == "pasted" {
            guard let app = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app else { return }
                announcePaste()
            }
            return
        }
        let before = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard NSPasteboard.general.changeCount != before else { return }
            Speech.speakMessage(spoken(kind), remember: false)
        }
    }

    /// The clipboard can hold credentials and focus can change before the confirmation.
    package static func announcePaste() {
        Speech.speakMessage(spoken("pasted"), remember: false)
    }

    /// The kind stays English for comparison. Localize the confirmation for speech.
    static func spoken(_ kind: String) -> String {
        switch kind {
        case "copied": return String(localized: "copied", comment: "Command C pressed")
        case "cut": return String(localized: "cut", comment: "Command X pressed")
        case "copied path": return String(localized: "copied path", comment: "Command Option C pressed in Finder")
        default: return String(localized: "pasted", comment: "Command V pressed")
        }
    }
}
