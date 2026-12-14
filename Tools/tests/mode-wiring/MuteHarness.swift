// SPDX-License-Identifier: GPL-3.0-or-later
// Compile the application's real mute transitions with controlled keyboard,
// reader, helper I/O and timer boundaries. Replies use the production lease.
import Foundation
import TurnOverCore

@MainActor private enum TestClock {
    static var scheduled: [(deadline: TimeInterval, action: @MainActor () -> Void)] = []
    static var now: TimeInterval = 0

    static func reset() {
        scheduled = []
        now = 0
    }

    static func runNext() -> Bool {
        guard let next = scheduled.indices.min(by: { scheduled[$0].deadline < scheduled[$1].deadline }) else {
            return false
        }
        let event = scheduled.remove(at: next)
        now = event.deadline
        event.action()
        return true
    }
}

@MainActor func onMain(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
    TestClock.scheduled.append((TestClock.now + delay, action))
}

@MainActor enum KeyboardHandler {
    static var bypass = true
}

@MainActor enum Core {
    static var active = false
}

@MainActor enum VoiceOverSpeak {
    static var messages: [String] = []
    static func say(_ text: String) { messages.append(text) }
}

@MainActor enum Uninstaller {
    static var running = false
}

@MainActor enum Coexist {
    static var on = true
}

@MainActor enum HandOver {
    static var voiceOverReading = true
}

@MainActor final class TurnOverApp {
    struct Keyboard {
        var ready = true
        func isReady(_ generation: UInt64) -> Bool { ready }
    }

    struct Lead {
        var suspended = false
        var initialTakeOverPending = false
    }

    var activation: UInt64? = 1
    var active = false
    var lead = Lead()
    var keyboard = Keyboard()
    var voiceOverSpeechSelected = false
    var directInput = false
    var usesNativeSpeech: Bool { voiceOverSpeechSelected && !directInput }
    var hasVoiceOutputSession = false
    var pendingMuteRetry: UUID?
    var muteFailureCount = 0
    var yieldedAfterMuteFailure = false
    private(set) var denials = 0
    private(set) var deactivations: [Bool] = []
    private(set) var commits: [UInt64] = []

    func canTakeOver() -> Bool { !lead.suspended }

    func commitActivation(_ generation: UInt64) {
        commits.append(generation)
        active = true
        Core.active = true
        KeyboardHandler.bypass = usesNativeSpeech
        pendingMuteRetry = nil
    }

    func inputUnavailable(_ generation: UInt64) {
        lead.suspended = true
        deactivate()
    }

    func deactivate(forMuteRetry: Bool = false) {
        deactivations.append(forMuteRetry)
        active = false
        Core.active = false
        KeyboardHandler.bypass = true
        VoiceOverTap.release()
        if !forMuteRetry {
            activation = nil
            pendingMuteRetry = nil
            muteFailureCount = 0
        }
    }

    func reportAudioPermissionDenial(detail: String?) { denials += 1 }
}

@main struct MuteWiringHarness {
    @MainActor static func main() {
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures += 1; print("FAIL: \(message)") }
        }

        func freshApp() -> TurnOverApp {
            TestClock.reset()
            VoiceOverTap.reset()
            VoiceOverSpeak.messages = []
            Core.active = false
            HandOver.voiceOverReading = true
            KeyboardHandler.bypass = true
            return TurnOverApp()
        }

        func completeMute(_ token: UInt64) {
            VoiceOverTap.reply("prepared \(token)")
            VoiceOverTap.reply("on \(token)")
        }

        let native = freshApp()
        native.voiceOverSpeechSelected = true
        VoiceOverTap.permissionPromptInFront = true
        native.finishActivation(1)
        check(native.commits == [1] && VoiceOverTap.prepares.isEmpty && native.denials == 0,
              "native activation skips both the audio permission wait and mute preparation")
        check(KeyboardHandler.bypass, "native activation leaves keys open until native output is ready")

        let fromLocal = freshApp()
        fromLocal.finishActivation(1)
        let pendingLocal = VoiceOverTap.prepares.last ?? 0
        fromLocal.voiceOverSpeechSelected = true
        fromLocal.finishActivation(1)
        completeMute(pendingLocal)
        check(fromLocal.commits == [1] && !VoiceOverTap.hasLease && VoiceOverTap.commits.isEmpty,
              "switching to native activation releases an earlier pending mute")

        let direct = freshApp()
        direct.voiceOverSpeechSelected = true
        direct.directInput = true
        direct.finishActivation(1)
        check(direct.commits.isEmpty && VoiceOverTap.prepares.count == 1,
              "direct input still prepares the mute before taking its keys")

        let noSound = freshApp()
        noSound.finishActivation(1)
        let original = VoiceOverTap.prepares.last ?? 0
        check(original != 0, "initial activation asks the helper to prepare")
        VoiceOverTap.reply("failed \(original) VoiceOver has no sound yet")
        check(noSound.pendingMuteRetry != nil && !noSound.lead.suspended && noSound.denials == 0,
              "a no-sound failure schedules another attempt without suspending")
        check(!noSound.active && KeyboardHandler.bypass, "VoiceOver keeps the keys while waiting for sound")
        noSound.finishActivation(1)
        check(VoiceOverTap.prepares == [original], "another keyboard callback waits for the scheduled retry")
        check(TestClock.runNext(), "a no-sound failure schedules a timer")
        let retry = VoiceOverTap.prepares.last ?? 0
        check(retry > original, "retry gets a fresh helper token")
        completeMute(original)
        check(!noSound.active && VoiceOverTap.commits.isEmpty, "stale replies cannot commit the new lease")
        VoiceOverTap.reply("prepared \(retry)")
        check(VoiceOverTap.commits == [retry] && !noSound.active && KeyboardHandler.bypass,
              "prepared tap requests mute while leaving VoiceOver in charge")
        VoiceOverTap.reply("on \(retry)")
        check(noSound.commits == [1] && noSound.active && !KeyboardHandler.bypass,
              "fresh mute confirmation lets the original keyboard request take over")

        VoiceOverTap.reply("off \(retry)")
        check(noSound.deactivations == [true] && !noSound.active && KeyboardHandler.bypass,
              "lease expiry promptly returns the keys to VoiceOver")
        check(noSound.activation == 1 && noSound.pendingMuteRetry != nil && !noSound.lead.suspended,
              "lease expiry keeps the keyboard request eligible to retry")
        check(TestClock.runNext(), "lease expiry schedules a fresh attempt")
        let renewed = VoiceOverTap.prepares.last ?? 0
        check(renewed > retry, "the next attempt opens a new lease after expiry")
        completeMute(renewed)
        check(noSound.commits == [1, 1] && noSound.active && !KeyboardHandler.bypass,
              "fresh mute confirmation takes the keys again")

        HandOver.voiceOverReading = false
        VoiceOverTap.reply("off \(renewed)")
        check(!VoiceOverTap.hasLease && noSound.pendingMuteRetry == nil && TestClock.scheduled.isEmpty,
              "when VoiceOver goes away, an active reader drops the lease without retrying")
        check(noSound.deactivations == [true] && noSound.commits == [1, 1] && noSound.active && !KeyboardHandler.bypass,
              "when VoiceOver goes away, an active reader keeps the keys without reactivating")

        let pending = freshApp()
        pending.finishActivation(1)
        let pendingToken = VoiceOverTap.prepares.last ?? 0
        HandOver.voiceOverReading = false
        VoiceOverTap.reply("off \(pendingToken)")
        check(!VoiceOverTap.hasLease && pending.deactivations.isEmpty && pending.pendingMuteRetry == nil,
              "when VoiceOver goes away, a pending reader drops the lease without deactivating")
        check(pending.commits == [1] && pending.active && !KeyboardHandler.bypass,
              "when VoiceOver goes away, the pending reader takes the keys without another mute")

        let duringRetry = freshApp()
        duringRetry.finishActivation(1)
        VoiceOverTap.reply("failed \(VoiceOverTap.prepares.last ?? 0) VoiceOver has no sound yet")
        HandOver.voiceOverReading = false
        duringRetry.reconcileVoiceOverMute()
        check(duringRetry.active && duringRetry.commits == [1] && duringRetry.deactivations.isEmpty,
              "VoiceOver turning off during a retry gives the pending reader the keys immediately")
        check(TestClock.runNext() && duringRetry.commits == [1] && VoiceOverTap.prepares.count == 1,
              "the old retry cannot restart muting once TurnOver has taken the keys")

        let prompt = freshApp()
        VoiceOverTap.permissionPromptInFront = true
        prompt.finishActivation(1)
        check(VoiceOverTap.prepares.isEmpty && KeyboardHandler.bypass && !prompt.lead.suspended,
              "a matching audio prompt stays with VoiceOver before the helper is asked to mute")
        VoiceOverTap.permissionPromptInFront = false
        check(TestClock.runNext() && VoiceOverTap.prepares.count == 1,
              "dismissing the prompt lets the same request prepare a mute")
        check(prompt.muteFailureCount == 0, "waiting for a permission prompt does not count as a failed mute")

        let denied = freshApp()
        denied.finishActivation(1)
        let deniedToken = VoiceOverTap.prepares.last ?? 0
        VoiceOverTap.reply("denied \(deniedToken) start 560492391")
        check(denied.lead.suspended && denied.denials == 1 && denied.deactivations == [false],
              "explicit permission denial suspends takeover and reports the audio access problem")
        check(TestClock.scheduled.isEmpty && !VoiceOverTap.hasLease && KeyboardHandler.bypass && denied.commits.isEmpty,
              "permission denial leaves VoiceOver in charge and schedules no retry")

        let stale = freshApp()
        stale.finishActivation(1)
        let staleToken = VoiceOverTap.prepares.last ?? 0
        VoiceOverTap.reply("failed \(staleToken) VoiceOver has no sound yet")
        stale.deactivate()
        TestClock.now += 0.25
        stale.activation = 2
        stale.finishActivation(2)
        let nextToken = VoiceOverTap.prepares.last ?? 0
        check(nextToken > staleToken, "a later keyboard request can prepare its own lease")
        VoiceOverTap.reply("failed \(nextToken) VoiceOver has no sound yet")
        let pendingRetry = stale.pendingMuteRetry
        check(TestClock.runNext(), "the cancelled request still has a scheduled callback to exercise")
        check(VoiceOverTap.prepares == [staleToken, nextToken] && pendingRetry != nil && stale.pendingMuteRetry == pendingRetry && stale.commits.isEmpty,
              "an old retry callback leaves the new keyboard request's retry pending")
        check(TestClock.runNext(), "the new keyboard request can run its own retry")
        let latestToken = VoiceOverTap.prepares.last ?? 0
        check(latestToken > nextToken, "the new keyboard request's retry opens a fresh lease")
        completeMute(latestToken)
        check(stale.commits == [2], "a newer request can take over after the stale callback")

        let exhausted = freshApp()
        var muteLogs: [String] = []
        Log.observer = { muteLogs.append($0) }
        exhausted.finishActivation(1)
        for attempt in 1...5 {
            VoiceOverTap.reply("failed \(VoiceOverTap.prepares.last ?? 0) tap did not confirm mute")
            if attempt < 5 {
                check(exhausted.muteFailureCount == attempt && exhausted.activation == 1 && VoiceOverSpeak.messages.isEmpty,
                      "failure \(attempt) keeps the same request pending without an announcement")
                check(TestClock.runNext(), "failure \(attempt) schedules the next attempt")
            }
        }
        Log.observer = nil
        check(VoiceOverTap.prepares.count == 5 && !TestClock.runNext(), "five failures leave no sixth attempt scheduled")
        check(exhausted.activation == nil && !exhausted.active && !VoiceOverTap.hasLease && KeyboardHandler.bypass,
              "giving up clears the activation and leaves VoiceOver with sound and keys")
        check(exhausted.yieldedAfterMuteFailure && exhausted.lead.initialTakeOverPending && !exhausted.lead.suspended,
              "a later reader decision can retry after giving up")
        check(muteLogs.count == 2 && muteLogs.first?.contains("tap did not confirm mute") == true &&
              muteLogs.last?.contains("after five attempts") == true, "only the first failure and give-up are logged")
        exhausted.finishActivation(1)
        check(VoiceOverSpeak.messages == ["TurnOver couldn't quiet VoiceOver, so VoiceOver is reading. Press Command Control Period to try again."],
              "VoiceOver is asked to announce the fallback once")

        exhausted.activation = 2
        exhausted.finishActivation(2)
        let freshToken = VoiceOverTap.prepares.last ?? 0
        VoiceOverTap.reply("failed \(freshToken) tap did not confirm mute")
        check(exhausted.muteFailureCount == 1 && exhausted.activation == 2 && TestClock.runNext(),
              "a new takeover starts a fresh failure count")
        let recoveredToken = VoiceOverTap.prepares.last ?? 0
        completeMute(recoveredToken)
        check(exhausted.active && exhausted.muteFailureCount == 0, "a successful mute clears the failure count")
        VoiceOverTap.reply("off \(recoveredToken)")
        check(exhausted.muteFailureCount == 1 && exhausted.activation == 2,
              "a mute lost after success is the first failure of the new series")

        print("mute wiring: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}

@MainActor enum VoiceOverTap {
    static var enabled = true
    static var permissionPromptInFront = false
    static private(set) var prepares: [UInt64] = []
    static private(set) var commits: [UInt64] = []
    static var hasLease: Bool { lease != nil }
    private static var lease: CoexistMuteLease?
    private static var mayMute: (() -> Bool)?
    private static var onMuted: (() -> Void)?
    private static var onLost: ((CoexistMuteLease.Loss, String?) -> Void)?
    private static var generation: UInt64 = 100

    static func reset() {
        release()
        permissionPromptInFront = false
        enabled = true
        prepares = []
        commits = []
    }

    static func prepare(mayMute: @escaping () -> Bool, onMuted: @escaping () -> Void,
                        onLost: @escaping (CoexistMuteLease.Loss, String?) -> Void) {
        generation += 1
        prepares.append(generation)
        lease = CoexistMuteLease(generation)
        self.mayMute = mayMute
        self.onMuted = onMuted
        self.onLost = onLost
    }

    static func release() {
        lease = nil
        mayMute = nil
        onMuted = nil
        onLost = nil
    }

    static func reply(_ text: String) {
        guard let action = lease?.receive(text) else { return }
        switch action {
        case .mute:
            guard mayMute?() == true, let lease else { lose(.unavailable); return }
            commits.append(lease.generation)
        case .takeKeys:
            guard mayMute?() == true else { lose(.unavailable); return }
            onMuted?()
        case .release(let loss):
            lose(loss, detail: text)
        }
    }

    private static func lose(_ loss: CoexistMuteLease.Loss, detail: String? = nil) {
        let notify = onLost
        release()
        notify?(loss, detail)
    }
}
