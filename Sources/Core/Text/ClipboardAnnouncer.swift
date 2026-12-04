// SPDX-License-Identifier: GPL-3.0-or-later
// Saying what the clipboard keys did: Command+C "copied", Command+X "cut", Command+V "pasted",
// Command+Option+C (Finder's Copy as Pathname) "copied path". Copy and cut are only announced when
// the clipboard really changed, so Command+C with nothing selected stays quiet, as it does nothing.
import Foundation
import AppKit

public enum ClipboardAnnouncer {
    // The concealed marker is the one that means a secret (nspasteboard.org). The transient one only keeps an item out
    // of clipboard histories: text expanders and TurnOver's own spelling fixes set it, and their text is still read.
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// Called on main while deciding a key down, before the key reaches the application.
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
        let board = NSPasteboard.general
        if kind == "pasted" {
            // Return can move focus and a password manager can clear its marker before the feedback (4 Dec 2026).
            let secureAtKeyDown = API.focusObject?.role == .passwordEdit
            let markerAtKeyDown = privacyMarker(in: board.types)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                let message = pastedSpeech(secureAtKeyDown: secureAtKeyDown, markerAtKeyDown: markerAtKeyDown)
                Speech.asPrivate { Speech.speakMessage(message, remember: false) }
            }
        } else {
            let before = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard NSPasteboard.general.changeCount != before else { return }   // nothing was copied
                Speech.speakMessage(spoken(kind), remember: false)
            }
        }
    }

    package static func privacyMarker(in types: [NSPasteboard.PasteboardType]?) -> NSPasteboard.PasteboardType? {
        types?.first { $0 == concealedType }
    }

    /// The version was captured before checking the types. A replacement item needs its own marker check.
    static func textForSpeech(from board: NSPasteboard, version: Int, onChange: () -> Void = {}) -> String? {
        let text = board.changeCount == version ? board.string(forType: .string) : nil
        guard board.changeCount == version else { onChange(); return nil }
        return text
    }

    /// The kind ("copied", "cut", "copied path") as said: the kind itself stays English, as it is compared.
    static func spoken(_ kind: String) -> String {
        switch kind {
        case "copied": return String(localized: "copied", comment: "Command C pressed")
        case "cut": return String(localized: "cut", comment: "Command X pressed")
        case "copied path": return String(localized: "copied path", comment: "Command Option C pressed in Finder")
        default: return String(localized: "pasted", comment: "Command V pressed")
        }
    }

    private static func pastedSpeech(secureAtKeyDown: Bool, markerAtKeyDown: NSPasteboard.PasteboardType?) -> String {
        let focus = API.focusObject
        let secureNow = focus?.role == .passwordEdit
        if let f = focus, secureNow {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { Speech.speakMessage(Speech.secureCount(f), remember: false) }
        }
        let board = NSPasteboard.general
        let version = board.changeCount
        let marker = markerAtKeyDown ?? privacyMarker(in: board.types)
        return pastedSpeech(secureAtKeyDown: secureAtKeyDown, secureNow: secureNow, marker: marker,
                            logPrivate: { Log.io("clipboard: paste kept private (\($0))") }) {
            // Terminal echoes a paste as output, which its module reads.
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.Terminal" else { return nil }
            return textForSpeech(from: board, version: version) {
                Log.io("clipboard: paste kept private (clipboard changed during the read)")
            }
        }
    }

    /// "pasted, " and the text (VoiceOver reads it; it was silent in Safari's fields, 3 Oct 2026).
    package static func pastedSpeech(secureAtKeyDown: Bool, secureNow: Bool, marker: NSPasteboard.PasteboardType?,
                                     logPrivate: (String) -> Void, readText: () -> String?) -> String {
        if secureNow { return spoken("pasted") }
        if let reason = secureAtKeyDown ? "password field at key down" : marker?.rawValue {
            logPrivate(reason)
            return spoken("pasted")
        }
        guard let text = readText()?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return spoken("pasted") }
        if text.count <= 400 { return String(localized: "pasted, \(text)", comment: "Pasted text: the text") }
        return String(localized: "pasted, \(String(text.prefix(200))), and \(String(text.count - 200)) more characters", comment: "Pasted text: its start, then how many characters more")
    }
}
