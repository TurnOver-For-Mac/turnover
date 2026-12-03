// SPDX-License-Identifier: GPL-3.0-or-later
// Fake lifecycle and audio clock: no AVAudioEngine, sound, VoiceOver or keyboard changes.
import TurnOverSpeech
import TurnOverCore

func speechOutputTests() {
    let start = SuspendingClock.now
    func at(_ seconds: Double) -> SuspendingClock.Instant { start.advanced(by: .seconds(seconds)) }

    test("speech output: an empty render and an idle clock leave words owed") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        health.finished(1, heard: false)
        health.observePlayback(sampleTime: 100, hasQueuedAudio: false, at: at(2))
        health.observePlayback(sampleTime: 200, hasQueuedAudio: false, at: at(3))
        check(health.failure(at: at(3.99)) == nil, "wait for the independent deadline")
        expect(health.failure(at: at(4))?.stage, .rendering, "the renderer never produced owed speech")
    }

    test("speech output: the playback deadline follows audible progress across queued utterances") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        health.scheduledFrames(for: 1)
        health.submit(2, hasWords: true, interrupting: false, source: nil, at: at(1))
        health.observePlayback(sampleTime: 100, hasQueuedAudio: true, at: at(1))
        expect(health.failure(at: at(4))?.stage, .playback, "scheduling alone is not playback")
        for second in [4.0, 7.0, 10.0] {
            health.observePlayback(sampleTime: Int64(second * 100), hasQueuedAudio: true, at: at(second))
        }
        check(health.failure(at: at(10)) == nil, "a long buffer is healthy before completion")

        guard let delayed = health.failure(at: at(14)) else { return Harness.fail("the buffer stopped advancing") }
        health.playbackProgress(for: 1, at: at(15))
        health.finished(1, heard: true)
        check(!delayed.claim(), "recovered playback invalidates a failure already waiting on main")
        check(health.failure(at: at(18.99)) == nil, "allow four seconds after the previous output")
        expect(health.failure(at: at(19))?.stage, .rendering, "the second utterance remains unheard")
    }

    test("speech output: superseded audio cannot hide a new rendering stall") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        health.scheduledFrames(for: 1)
        health.submit(2, hasWords: true, interrupting: true, source: nil, at: at(2))
        health.playbackProgress(for: 1, at: at(3))
        health.observePlayback(sampleTime: 100, hasQueuedAudio: true, at: at(3))
        health.observePlayback(sampleTime: 200, hasQueuedAudio: true, at: at(4))
        expect(health.failure(at: at(4))?.stage, .rendering, "only audio scheduled for owed words counts")
        health.cancel(at: at(4))
        health.scheduledFrames(for: 2)
        health.playbackProgress(for: 2, at: at(5))
        check(health.failure(at: at(10)) == nil, "late callbacks cannot rearm after Stop")
    }

    test("speech output: moving unheard words to a new player keeps the original deadline") {
        let old = SpeechOutputHealth()
        old.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        let replacement = SpeechOutputHealth()
        replacement.submit(1, hasWords: true, interrupting: false, source: nil, carryingSince: old.silenceSince, at: at(3))
        check(replacement.failure(at: at(3.99)) == nil, "the replacement has the rest of the original interval")
        check(replacement.failure(at: at(4)) != nil, "installing a candidate is not progress by itself")
    }

    test("speech output: a quiet key does not arm handback or leave unrelated words with an expired deadline") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        health.cancel(preservingProgress: true, at: at(2))
        check(health.failure(at: at(8)) == nil, "the key withdrew the old words, with no replacement yet")
        health.submit(2, hasWords: true, interrupting: false, source: nil, at: at(8))
        check(health.failure(at: at(8)) == nil, "unrelated words get the full interval")
        check(health.failure(at: at(12)) != nil, "they can fail if still owed at the new deadline")
    }

    test("speech output: time spent checking a route does not advance the deadline") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        guard let delayed = health.failure(at: at(4)) else { return Harness.fail("no posted failure") }
        health.setRouteChecking(true, at: at(4))
        check(!delayed.claim(), "the check invalidates a posted failure")
        health.cancel(at: at(5))
        health.submit(2, hasWords: true, interrupting: false, source: nil, at: at(6))
        health.setRouteChecking(true, at: at(20))
        check(health.failure(at: at(30)) == nil, "the check can take longer than a stall")
        health.setRouteChecking(false, at: at(30))
        check(health.failure(at: at(33.99)) == nil, "held time does not count even after multiple notices")
        check(health.failure(at: at(34)) != nil, "four seconds of silence after the check still counts")
    }

    test("speech output: deliberate pause off and beeps never trigger handback") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        let beforePause = health.failure(at: at(4))
        health.setPaused(true, at: at(4))
        check(beforePause?.claim() == false, "pause invalidated an already posted failure")
        health.submit(2, hasWords: true, interrupting: false, source: nil, at: at(5))
        check(health.failure(at: at(9)) == nil, "paused output is not required")
        health.setPaused(false, at: at(10))
        check(health.failure(at: at(13)) == nil, "resume has fresh timing")
        let beforeOff = health.failure(at: at(14))
        health.setEnabled(false)
        check(beforeOff?.claim() == false, "off/beeps invalidated posted failure")
        health.submit(3, hasWords: true, interrupting: false, source: nil, at: at(20))
        check(health.failure(at: at(100)) == nil, "silence by choice is not a fault")
        health.setEnabled(true)
        health.submit(4, hasWords: false, interrupting: false, source: nil, at: at(100))
        check(health.failure(at: at(120)) == nil, "a blank or non-word utterance does not arm")
    }

    test("speech output: deferred wake recovery and duplicate deliveries hand back once") {
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: at(0))
        // During wake grace the owner declines to claim. The incident remains available to the next poll.
        let duringWake = health.failure(at: at(4))
        let afterWake = health.failure(at: at(30))
        var voiceOverMuted = true
        var interceptingKeys = true
        var handbacks = 0
        guard let duringWake, let afterWake else { return Harness.fail("both deliveries available") }
        let deferredStates: [SpeechOutputRecovery.ReaderState] = [.inactive, .intentionallyQuiet, .waking]
        for state in deferredStates {
            check(!SpeechOutputRecovery.receive(duringWake, isCurrent: true, state: state) { handbacks += 1 }, "reader intent/wake state defers recovery")
        }
        check(!SpeechOutputRecovery.receive(duringWake, isCurrent: false, state: .required) { handbacks += 1 }, "a new reader choice or player rejects stale delivery")
        for delivery in [afterWake, duringWake, afterWake] {
            SpeechOutputRecovery.receive(delivery, isCurrent: true, state: .required) {
                voiceOverMuted = false
                interceptingKeys = false
                handbacks += 1
            }
        }
        expect(handbacks, 1, "one handback across delayed and duplicate callbacks")
        check(!voiceOverMuted && !interceptingKeys, "accepted failure releases output and input together")
        check(health.failure(at: at(40)) == nil, "claimed incident is not delivered again")
    }

    // 20 Nov 2026 (review): a password field's text is spoken as private speech; no plugin script's observer may hear it.
    test("speech: private speech does not reach the observer, and ordinary speech does") {
        let savedObserver = Speech.observer, savedDriver = Speech.enqueueTestDriver
        defer { Speech.observer = savedObserver; Speech.enqueueTestDriver = savedDriver }
        Speech.enqueueTestDriver = { _, _, _ in }   // nothing is spoken aloud
        var heard: [String] = []
        Speech.observer = { heard.append($0) }
        Speech.asPrivate { Speech.speakOnly("secret words") }
        expect(heard, [], "private speech is not observed")
        Speech.speakOnly("plain words")
        expect(heard, ["plain words"], "ordinary speech still is")
    }
}
