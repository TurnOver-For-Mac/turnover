// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

extension TurnOverApp {
    var needsMute: Bool {
        !usesNativeSpeech && !Uninstaller.running && !hasVoiceOutputSession
            && Coexist.on && VoiceOverTap.enabled && HandOver.voiceOverReading
    }

    func reconcileVoiceOverMute() {
        guard let generation = activation, keyboard.isReady(generation) else { return }
        if needsMute {
            if active, !VoiceOverTap.hasLease { muteUnavailable(generation, .unavailable) }
        } else if VoiceOverTap.hasLease || !active {
            muteUnavailable(generation, .unavailable)
        }
    }

    func finishActivation(_ generation: UInt64) {
        guard activation == generation, !active else { return }
        guard canTakeOver() else { deactivate(); return }
        guard keyboard.isReady(generation) else { inputUnavailable(generation); return }
        guard needsMute else {
            if usesNativeSpeech { VoiceOverTap.release() }
            completeActivation(generation)
            return
        }
        guard !VoiceOverTap.hasLease, pendingMuteRetry == nil else { return }
        guard !VoiceOverTap.permissionPromptInFront else { retryMute(generation); return }
        VoiceOverTap.prepare(mayMute: { [weak self] in
            guard let self, self.activation == generation else { return false }
            return self.canTakeOver() && self.keyboard.isReady(generation) && self.needsMute
        }, onMuted: { [weak self] in self?.completeActivation(generation) },
           onLost: { [weak self] loss, detail in self?.muteUnavailable(generation, loss, detail: detail) })
    }

    func muteUnavailable(_ generation: UInt64, _ loss: CoexistMuteLease.Loss, detail: String? = nil) {
        guard activation == generation else { return }
        VoiceOverTap.release()
        guard canTakeOver() else { deactivate(); return }
        guard needsMute else {
            // The current mode does not require a mute. Its own readiness check decides when it can take keys.
            if !active { completeActivation(generation) }
            return
        }
        if loss == .permissionDenied {
            lead.suspended = true
            deactivate()
            reportAudioPermissionDenial(detail: detail)
            return
        }
        muteFailureCount += 1
        if muteFailureCount == 1 {
            Log.warning("coexist: couldn't quiet VoiceOver (\(detail ?? "no current mute confirmation")); retrying")
        }
        if muteFailureCount >= 5 {
            Log.error("coexist: couldn't quiet VoiceOver after five attempts; VoiceOver keeps the Mac")
            yieldedAfterMuteFailure = true
            lead.initialTakeOverPending = true   // The next app can also retry with per-app readers off.
            deactivate()
            VoiceOverSpeak.say(String(localized: "TurnOver couldn't quiet VoiceOver, so VoiceOver is reading. Press Command Control Period to try again.", comment: "VoiceOver reports a failed CoExist takeover"))
            return
        }
        // Keep this keyboard request so a reader change can still cancel it. Until a fresh mute is
        // acknowledged, VoiceOver must be able to speak and use the keyboard.
        if active || Core.active { deactivate(forMuteRetry: true) }
        retryMute(generation)
    }

    private func completeActivation(_ generation: UInt64) {
        commitActivation(generation)
        if activation == generation, active { muteFailureCount = 0 }
    }

    private func retryMute(_ generation: UInt64) {
        guard activation == generation, pendingMuteRetry == nil else { return }
        let retry = UUID()
        pendingMuteRetry = retry
        // VoiceOver can take several seconds to register with Core Audio at login or wake.
        // Waiting for a permission prompt to close uses the same timer without counting a failure.
        // Failures wait 1, 2, 4 and 8 seconds, so the five tries span about fifteen seconds: long enough for VoiceOver
        // to register with Core Audio at login or wake before TurnOver gives up and says so (10 Dec 2026).
        let wait = muteFailureCount <= 1 ? 1.0 : Double(min(8, 1 << (muteFailureCount - 1)))
        onMain(after: wait) { [weak self] in
            guard let self, self.activation == generation, self.pendingMuteRetry == retry else { return }
            self.pendingMuteRetry = nil
            self.finishActivation(generation)
        }
    }
}
