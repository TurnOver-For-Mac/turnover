// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics
import Carbon.HIToolbox
import TurnOverCore

/// The HID press supplies the edges. Quartz sees other keys before the keyboard routers consume them.
nonisolated struct CapsTapPair {
    private static let interval: UInt64 = 350_000_000
    private static let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
    private var downAt: UInt64?
    private var previousUp: UInt64?

    static var allowsStandalonePress: Bool {
        !IsSecureEventInputEnabled() && CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty
    }

    mutating func observe(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .flagsChanged:
            // Reasserting the lock generates status events between the two
            // physical presses. A modifier going down breaks the pair, a
            // release or a change to the lock flag alone does not.
            if !event.flags.intersection(Self.modifiers).isEmpty { interrupt("modifier") }
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventKeycode) != 57 { interrupt("other key") }
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            interrupt()
        default: break
        }
    }

    mutating func interrupt(_ reason: String = "ownership or tap changed") {
        if downAt != nil || previousUp != nil {
            Log.io("keyboard: Caps sequence interrupted (\(reason))")
        }
        downAt = nil
        previousUp = nil
    }

    mutating func update(pressed: Bool, timestamp: UInt64, standalone: Bool) -> Bool {
        guard standalone else { interrupt("not standalone"); return false }
        if pressed {
            downAt = timestamp
            return false
        }
        guard let downAt, timestamp >= downAt, timestamp - downAt <= Self.interval else {
            interrupt("long press or invalid time")
            return false
        }
        self.downAt = nil
        // The second tap starts in the gap. Its release can be later, especially
        // with a keyboard that delays Caps Lock. Both taps must still be short.
        if let previousUp, downAt >= previousUp, downAt - previousUp <= Self.interval {
            self.previousUp = nil
            return true
        }
        if previousUp != nil { Log.io("keyboard: Caps tap gap expired") }
        previousUp = timestamp
        return false
    }
}

/// At keyboard startup the lock service may still report on after a release, even
/// after repeated successful writes. Do not restore that stale bit on the next
/// modifier press when both the hardware and the typing session agree it is off.
nonisolated enum CapsInitialState {
    static func resolve(systemOn: Bool,
                        hardware: CGEventFlags = CGEventSource.flagsState(.hidSystemState),
                        session: CGEventFlags = CGEventSource.flagsState(.combinedSessionState)) -> Bool {
        systemOn && (hardware.contains(.maskAlphaShift) || session.contains(.maskAlphaShift))
    }
}

/// A native release while the reader is running can leave its cached lock on.
/// Trust a later ordinary key only when both live typing states agree. Never
/// sample the transient state of a Caps chord or a just-completed double tap.
nonisolated enum CapsTypingState {
    /// A keyboard reconnect or app switch can bring the system lock back long
    /// after the release checks. While Caps is the reader modifier, only a
    /// recognised toggle can enable it. Preserve Shift and all other modifiers.
    static func removeUnexpectedLock(_ type: CGEventType, event: CGEvent,
                                     ownsCaps: Bool, wantsOn: Bool) -> Bool {
        guard ownsCaps, !wantsOn, type == .keyDown || type == .keyUp,
              event.flags.contains(.maskAlphaShift), event.getIntegerValueField(.keyboardEventKeycode) != 57,
              !IsSecureEventInputEnabled() else { return false }
        event.flags.remove(.maskAlphaShift)
        return type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
    }


    static func released(at now: UInt64, after last: UInt64, flags: CGEventFlags,
                         hardware: CGEventFlags = CGEventSource.flagsState(.hidSystemState),
                         session: CGEventFlags = CGEventSource.flagsState(.combinedSessionState)) -> Bool {
        now > last && now - last >= 500_000_000 && !flags.contains(.maskAlphaShift)
            && !CapsInitialState.resolve(systemOn: true, hardware: hardware, session: session)
    }
}

/// The virtual keyboard can deliver a native toggle just after the HID release,
/// overwriting a successful lock write in either direction. Check the typing
/// flags as well as the lock service, which can disagree with both of them.
nonisolated enum CapsRelease {
    static func needsRetry(request: UInt64, latest: UInt64, held: Bool, wantsOn: Bool,
                           systemOn: Bool?, hardware: CGEventFlags, session: CGEventFlags) -> Bool {
        guard request == latest, !held, let systemOn else { return false }
        return systemOn != wantsOn || hardware.contains(.maskAlphaShift) != wantsOn
            || session.contains(.maskAlphaShift) != wantsOn
    }

    static func delays(wantsOn: Bool) -> [TimeInterval] {
        // Keep an intentional on correction inside the grace period for an
        // external release. Off also covers a late keyboard reconnect.
        wantsOn ? [0.045, 0.15, 0.35] : [0.045, 0.15, 0.45, 1.25]
    }

    static func check(wantsOn: Bool, _ action: @escaping @Sendable () -> Void) {
        for delay in delays(wantsOn: wantsOn) {
            Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in action() }
        }
    }
}

extension KeyboardHandler {
    nonisolated func capsAllowed(_ settings: KeySettings) -> Bool {
        settings.capsIsTurnOver || capsPress.retainedFallback(settings: settings)
    }
    nonisolated func capsFlags(_ event: CGEvent, _ settings: KeySettings) -> Bool {
        let timestamp = KeyboardEventTime.quartzNanoseconds(event.timestamp)
        let owned = capsPress.capturesFlags(at: timestamp, settings: settings)
        if !owned, timestamp >= capsStateTimestamp {
            realCapsOn = event.flags.contains(.maskAlphaShift)
            capsStateTimestamp = timestamp
        }
        return owned
    }
    nonisolated func capsChanged(pressed: Bool, timestamp: UInt64, standalone: Bool = true) {
        let settings = KeySettings.current
        let edge = pressed != capsPress.down
        if pressed, !capsPress.down, settings.insertIsTurnOver, settings.capsIsTurnOver,
           let snapshot = CapsLockRecovery.current.value,
           snapshot.timestamp > capsStateTimestamp, snapshot.timestamp <= timestamp {
            realCapsOn = snapshot.on
            capsStateTimestamp = snapshot.timestamp
        }
        let owned = capsPress.update(down: pressed, timestamp: timestamp, settings: settings)
        capsDown = pressed && owned
        Self.capsHeld.value = capsPress
        guard owned else { capsTaps.interrupt(); return }
        capsStateTimestamp = max(capsStateTimestamp, timestamp)
        let toggled = edge && capsTaps.update(pressed: pressed, timestamp: timestamp, standalone: standalone)
        if toggled { realCapsOn.toggle() }
        if edge && !pressed && standalone && !toggled {
            Log.io("keyboard: Caps released without toggle, keeping lock \(realCapsOn ? "on" : "off")")
        }
        setLock(realCapsOn)
        if edge && !pressed { checkCapsRelease() }
        if toggled {
            Log.io("keyboard: double tap requested Caps Lock \(realCapsOn ? "on" : "off")")
            let on = realCapsOn
            let callback = onCapsLockToggled
            onMain { callback?(on) }
        }
    }
}
