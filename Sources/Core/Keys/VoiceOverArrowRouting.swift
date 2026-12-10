// SPDX-License-Identifier: GPL-3.0-or-later
import ApplicationServices

nonisolated package enum VoiceOverArrowRouting {
    // 10 Dec 2026, the CoExist audit review: VoiceOver can toggle its Quick Nav in any TurnOver keyboard style.
    nonisolated package struct Chord {
        private var held: Set<Int64> = []

        package init() {}

        package mutating func observesToggle(_ type: CGEventType, code: Int64, flags: CGEventFlags = [],
                                             isRepeat: Bool = false, isPosted: Bool = false,
                                             turnOverActive: @autoclosure () -> Bool) -> Bool {
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { held.removeAll(); return false }
            guard code == 123 || code == 124 else { return false }
            if type == .keyUp { held.remove(code); return false }
            guard type == .keyDown, !isRepeat, !isPosted,
                  flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]).isEmpty else { return false }
            return held.insert(code).inserted && held.count == 2 && !turnOverActive()
        }
    }

    package static func target(code: Int64, flags: CGEventFlags, coexisting: Bool,
                               mayBeOn: @autoclosure () -> Bool, front: pid_t, menuOpen: @autoclosure () -> Bool,
                               focused: @autoclosure () -> pid_t,
                               appMenuOpen: @autoclosure () -> Bool) -> pid_t? {
        guard coexisting, (123...126).contains(code), !flags.contains(.maskCommand), front > 0,
              mayBeOn(), !menuOpen() else { return nil }
        // Dock, status menus, and Spotlight must receive their own keys.
        let focus = focused()
        guard focus == 0 || focus == front, !appMenuOpen() else { return nil }
        return front
    }
}
