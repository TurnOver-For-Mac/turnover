// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

// A rewritten prompt key has one owner from its down through its release.
extension KeyboardHandler {
    nonisolated func passPromptKey(_ event: CGEvent, physicalCode: Int64, as other: Int64) -> Unmanaged<CGEvent>? {
        keypadRouter.passedToApplication(code: physicalCode)
        return KeypadApplicationDelivery.deliverPromptDown(event, physicalCode: physicalCode, deliveredCode: other, pid: Self.redirectPid)
    }

    nonisolated func dropsPromptRepeat(_ type: CGEventType, _ event: CGEvent) -> Bool {
        // Check before the ordinary keypad stream can forward a held numpad Enter.
        guard type == .keyDown,
              event.getIntegerValueField(.keyboardEventAutorepeat) != 0 else { return false }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        guard code == 36 || code == 76, acceptsNewPromptKeys else { return false }
        let front = WindowsRemap.front
        guard SystemPrompts.dropsHeldReturn(keyCode: code, isRepeat: true,
                                           plain: event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]).isEmpty,
                                           frontBundle: front),
              !InputManager.isAsleep(WindowsRemap.frontApp.pid) else { return false }
        if InputManager.directPid != nil, !InputManager.isCapturing, !TurnOverMenu.anyOpen.value { return false }
        return !(capsDown && capsAllowed(KeySettings.current)) && !InsertModifier.snapshot().isHeld
    }

}

extension KeypadApplicationDelivery {
    nonisolated static func deliverPromptDown(_ event: CGEvent, physicalCode: Int64,
                                              deliveredCode: Int64, pid: Int32?) -> Unmanaged<CGEvent>? {
        state.lock.lock()
        defer { state.lock.unlock() }
        guard !state.unsafeValue.closing else { return Unmanaged.passUnretained(event) }
        state.unsafeValue.promptKeys.wentDown(physicalCode, as: deliveredCode)
        state.unsafeValue.promptDestinations[physicalCode] = pid
        rewritePromptEvent(event, to: deliveredCode)
        return deliverPromptEventLocked(event, pid: pid)
    }

    /// Both readers finish a rewritten press before ordinary keypad routing. A release
    /// keeps the down's destination even if routing changed while the key was held.
    nonisolated static func continuePromptKey(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>?? {
        guard type == .keyDown || type == .keyUp else { return nil }
        let source = event.getIntegerValueField(.eventSourceUserData)
        guard source != KeyboardHandler.marker, source != KeyboardHandler.orderedMarker else { return nil }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        state.lock.lock()
        defer { state.lock.unlock() }
        guard !state.unsafeValue.promptKeys.isEmpty else { return nil }
        switch state.unsafeValue.promptKeys.step(code: code, down: type == .keyDown,
                                                 isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0) {
        case .asItIs:
            if type == .keyDown { settlePromptKeysLocked() }
            return nil
        case .dropped:
            return .some(nil)
        case .releasedAs(let other):
            let pid = state.unsafeValue.promptDestinations.removeValue(forKey: code)
            rewritePromptEvent(event, to: other)
            return .some(deliverPromptEventLocked(event, pid: pid))
        case .pressedAgain(let owed):
            let pid = state.unsafeValue.promptDestinations.removeValue(forKey: code)
            compensatePromptReleaseLocked(owed, pid: pid)
            return nil
        }
    }

    nonisolated static func settlePromptKeys() {
        state.lock.lock()
        defer { state.lock.unlock() }
        settlePromptKeysLocked()
    }

    /// The caller holds state.lock. Compensating releases join queued downs in order.
    nonisolated static func settlePromptKeysLocked(releasingAll: Bool = false) {
        guard !state.unsafeValue.promptKeys.isEmpty else { return }
        let owed = state.unsafeValue.promptKeys.forgetEntries {
            releasingAll || !CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0))
        }
        for key in owed {
            let pid = state.unsafeValue.promptDestinations.removeValue(forKey: key.physical)
            compensatePromptReleaseLocked(key.delivered, pid: pid)
        }
    }

    private nonisolated static func rewritePromptEvent(_ event: CGEvent, to code: Int64) {
        event.setIntegerValueField(.keyboardEventKeycode, value: code)
        event.flags.remove(.maskNumericPad)
        event.setIntegerValueField(.eventSourceUserData, value: KeyboardHandler.marker)
    }

    private nonisolated static func deliverPromptEventLocked(_ event: CGEvent, pid: Int32?) -> Unmanaged<CGEvent>? {
        if let pid {
            postOrQueue(event, pid: pid)
        } else if state.unsafeValue.output.active {
            enqueueSessionLocked(event)
        } else {
            return Unmanaged.passUnretained(event)
        }
        return nil
    }

    private nonisolated static func compensatePromptReleaseLocked(_ code: Int64, pid: Int32?) {
        guard let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState),
                                  virtualKey: CGKeyCode(code), keyDown: false) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: KeyboardHandler.marker)
        if deliverPromptEventLocked(event, pid: pid) != nil { event.post(tap: .cghidEventTap) }
    }
}
