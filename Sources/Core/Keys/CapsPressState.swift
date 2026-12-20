// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// HID establishes press ownership; availability changes apply to the next press.
/// Timestamped ownership also covers Quartz flags delivered after a later HID press.
nonisolated public struct CapsPressState: Sendable {
    private struct Press: Sendable {
        var timestamp: UInt64
        var releasedAt: UInt64?
        var owned: Bool
        var fallback: Bool
    }
    private var presses: [Press] = []
    /// Set at each owned press and release, where the caller puts the lock back; cleared by `takesEcho`.
    private var echoDue = false
    public private(set) var down = false
    public init() {}
    public mutating func update(down pressed: Bool, timestamp: UInt64, settings: KeySettings) -> Bool {
        if pressed && !down {
            presses.append(Press(timestamp: timestamp, owned: settings.capsIsTurnOver,
                                 fallback: settings.insertIsTurnOver && settings.capsIsTurnOver))
            if presses.count > 64 { presses.removeFirst() }
        }
        if !pressed, down, !presses.isEmpty { presses[presses.count - 1].releasedAt = timestamp }
        down = pressed
        let owned = owns(presses.last, settings: settings)
        if owned { echoDue = true }
        return owned
    }
    /// Whether a flagsChanged event is the echo of an owned press, which no app may see.
    ///
    /// Measured 20 Dec 2026, macOS 27.2, Claude 19.39161.4, with a listen-only tap: after the lock is put back for
    /// an owned press, macOS sends one more flagsChanged event just ahead of the next key pressed (0 to 4 ms),
    /// carrying that key's own code and no modifier (flags 0x100 for a letter; 0x200100 for an arrow, its keypad
    /// bit). It arrives though the key itself is kept: seen with code 126 in the Claude app's process while the
    /// Up Arrow's key-down stopped at TurnOver's tap. Chromium takes a flagsChanged event whose code is no
    /// modifier key for that key going down, so the first Up Arrow after a Caps Lock chord reached the Claude
    /// app's Prompt from browse mode and filled it with the last message sent; in focus mode the first arrow
    /// could act twice. In December's logs 50 of 50 such fills followed a Caps Lock chord and none of 2,187
    /// followed another key; the wait made no difference (0.3 s to 6.2 s).
    ///
    /// A modifier key going down first is a real change and uses the echo up: none came after Shift (5 of 5). A
    /// modifier let go was not measured, so it leaves the echo due: fills were logged after chords that held
    /// Shift or Control. Three codes pass and leave it due: Caps Lock's own event (57) belongs to the press, 255
    /// is the lock change itself, and 0 is what posted events carry and Chromium ignores (it is also the A key).
    public mutating func takesEcho(code: Int64, flags: CGEventFlags) -> Bool {
        guard echoDue, code != 57, code != 0, code != 255 else { return false }
        if let modifier = Self.modifiers[code] {
            if flags.contains(modifier) { echoDue = false }
            return false
        }
        echoDue = false
        return true
    }
    private static let modifiers: [Int64: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift, 58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl, 63: .maskSecondaryFn,
    ]
    public func modifierHeld(settings: KeySettings) -> Bool {
        down && owns(presses.last, settings: settings)
    }
    public func retainedFallback(settings: KeySettings) -> Bool {
        down && presses.last?.owned == true && presses.last?.fallback == true && settings.insertIsTurnOver
    }
    public func capturesFlags(at timestamp: UInt64, settings: KeySettings) -> Bool {
        let episode = presses.last { press in
            press.timestamp <= timestamp && (press.releasedAt.map { timestamp <= $0 } ?? true)
        }
        guard let press = episode else { return settings.capsIsTurnOver }
        return owns(press, settings: settings)
    }
    private func owns(_ press: Press?, settings: KeySettings) -> Bool {
        guard let press else { return false }
        return press.owned && (settings.capsIsTurnOver || (press.fallback && settings.insertIsTurnOver))
    }
}
