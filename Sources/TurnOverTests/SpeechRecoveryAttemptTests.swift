// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os
import TurnOverSpeech

func speechRecoveryAttemptTests() {
    test("speech recovery: rejecting an unpublished player removes its observer and releases the player") {
        let center = NotificationCenter.default
        let notice = Notification.Name("TurnOverTests.discardedSpeechCandidate")
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let observer = center.addObserver(forName: notice, object: nil, queue: nil) { _ in
            notices.withLock { $0 += 1 }
        }
        defer { center.removeObserver(observer) }
        center.post(name: notice, object: nil)
        expect(notices.withLock { $0 }, 1, "the synthetic observer is registered")

        let unblock = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        weak var discarded: SpeechPlayer?
        do {
            let candidate = SpeechPlayer(pendingSpeechForTesting: false, configurationObserverForTesting: observer)
            discarded = candidate
            candidate.blockQueueForTesting(until: unblock)
            candidate.discardUnpublishedReplacement()
            candidate.discardUnpublishedReplacement()
            check(candidate.isRetiredPlayer, "discard invalidates the candidate before its queue drains")
            candidate.afterQueueForTesting { finished.signal() }
        }
        unblock.signal()
        check(finished.wait(timeout: .now() + 3) == .success, "discard completed on the speech queue")
        center.post(name: notice, object: nil)
        expect(notices.withLock { $0 }, 1, "the discarded candidate no longer observes notices")
        check(discarded == nil, "discard does not keep the unused player alive")
    }
}
