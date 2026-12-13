// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

nonisolated package enum SettingsEscape {
    package static func closesWindow(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, editing: Bool, menuOpen: Bool) -> Bool {
        keyCode == 53 && modifiers.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty &&
            !editing && !menuOpen
    }
}
