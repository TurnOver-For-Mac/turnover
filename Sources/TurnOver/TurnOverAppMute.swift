// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

extension TurnOverApp {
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
        guard needsMute else { commitActivation(generation); return }
        guard !VoiceOverTap.hasLease, pendingMuteRetry == nil else { return }
        guard !VoiceOverTap.permissionPromptInFront else { retryMute(generation); return }
        VoiceOverTap.prepare(mayMute: { [weak self] in
            guard let self, self.activation == generation else { return false }
            return self.canTakeOver() && self.keyboard.isReady(generation) && self.needsMute
        }, onMuted: { [weak self] in self?.commitActivation(generation) },
           onLost: { [weak self] loss in self?.muteUnavailable(generation, loss) })
    }

    func muteUnavailable(_ generation: UInt64, _ loss: CoexistMuteLease.Loss) {
        guard activation == generation else { return }
        VoiceOverTap.release()
        guard canTakeOver() else { deactivate(); return }
        guard needsMute else {
            // VoiceOver has quit for a game, or muting was switched off. The reader and its keys can stay up.
            if !active { commitActivation(generation) }
            return
        }
        if loss == .permissionDenied {
            lead.suspended = true
            deactivate()
            reportAudioPermissionDenial()
            return
        }
        // Keep this keyboard request so a reader change can still cancel it. Until a fresh mute is
        // acknowledged, VoiceOver must be able to speak and use the keyboard.
        if active || Core.active { deactivate(forMuteRetry: true) }
        retryMute(generation)
    }

    private func retryMute(_ generation: UInt64) {
        guard activation == generation, pendingMuteRetry == nil else { return }
        let retry = UUID()
        pendingMuteRetry = retry
        muteRetryCount += 1
        // VoiceOver can take several seconds to register with Core Audio at login or wake.
        // Retry the first five times a second apart, then less often while this app still wants the mute.
        onMain(after: muteRetryCount <= 5 ? 1 : 5) { [weak self] in
            guard let self, self.activation == generation, self.pendingMuteRetry == retry else { return }
            self.pendingMuteRetry = nil
            self.finishActivation(generation)
        }
    }
}
