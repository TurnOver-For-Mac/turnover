// SPDX-License-Identifier: GPL-3.0-or-later
// Fake lifecycle and audio clock: no AVAudioEngine, sound, VoiceOver or keyboard changes.
import Foundation
import os
import TurnOverSpeech
import TurnOverCore

func speechOutputTests() {
    test("native speech: local controls leave audio cold until a local utterance needs it") {
        enum StartFailure: Error { case fake }
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        guard let player = try? SpeechPlayer(outputStartupForTesting: {
            attempts.withLock { $0 += 1 }
            throw StartFailure.fake
        }) else {
            check(false, "constructing a deferred player did not require the audio device")
            return
        }
        defer { player.retire() }
        player.outputDeviceUID = "saved output"
        player.voiceIdentifier = "saved voice"
        player.rate = 0.6
        player.cancel()
        player.cancel(source: "pointer")
        player.pause()
        player.resume()
        let drained = DispatchSemaphore(value: 0)
        player.afterQueueForTesting { drained.signal() }
        check(drained.wait(timeout: .now() + 2) == .success, "cold control calls finish")
        expect(player.outputDeviceUID, "saved output", "the device choice was recorded")
        expect(player.sampleRate, 0, "reading output metadata leaves the device cold")
        expect(attempts.withLock { $0 }, 0, "no CoreAudio setup for the native controls")

        let release = DispatchSemaphore(value: 0)
        player.blockQueueForTesting(until: release)
        let cancelled = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        player.speak("cancelled before local startup", source: "pointer", completion: { result in
            cancelled.withLock { $0 = result }
        })
        player.cancel(source: "pointer")
        release.signal()
        player.afterQueueForTesting { drained.signal() }
        check(drained.wait(timeout: .now() + 2) == .success, "the cancelled request completes on the playback queue")
        expect(cancelled.withLock { $0 }, false, "the queued request reports that it did not speak")
        expect(attempts.withLock { $0 }, 0, "a source cancelled while startup was pending does not start audio")

        let completion = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let finished = DispatchSemaphore(value: 0)
        player.speak("local speech", source: "pointer", completion: { result in
            completion.withLock { $0 = result }
            finished.signal()
        })
        check(finished.wait(timeout: .now() + 2) == .success, "the failed attempt completes on the playback queue")
        expect(completion.withLock { $0 }, false, "the failed attempt reports that it did not speak")
        expect(attempts.withLock { $0 }, 1, "the request tries startup once")
        expect(player.sampleRate, 0, "failure leaves output cold for a retry")
    }

    test("speech output: zero-frame completion and renderer timeout keep the independent deadline") {
        let health = SpeechOutputHealth()
        let first = health.request(hasWords: true, now: 0)
        check(first != nil, "armed before rendering")
        // Neither the renderer's 1.5/3-second timeout nor an empty didFinish is evidence of output. Further
        // render attempts after either path share the original incident and cannot postpone its deadline.
        let second = health.request(hasWords: true, now: 3)
        check(first === second, "the next renderer cannot consume the zero-frame incident")
        check(health.poll(now: 3.99, sampleTime: nil, hasQueuedAudio: false) == nil, "wait for the independent deadline")
        let failure = health.poll(now: 4, sampleTime: nil, hasQueuedAudio: false)
        check(failure?.stage == .rendering, "zero-frame render reported after its renderer has completed")
        check(failure?.claim() == true, "the owner can hand back")
    }

    test("speech output: converted frames need playback progress, and a long buffer need not finish first") {
        let health = SpeechOutputHealth()
        let request = health.request(hasWords: true, now: 0)
        health.scheduledFrames(for: request, sampleTime: 100)
        check(health.poll(now: 0.25, sampleTime: 100, hasQueuedAudio: true) == nil, "scheduling alone is not playback")
        check(health.poll(now: 0.5, sampleTime: 200, hasQueuedAudio: true) == nil, "advancing node clock proves pipeline progress")
        check(health.poll(now: 10, sampleTime: 300, hasQueuedAudio: true) == nil, "one long playing buffer is healthy without a completion yet")

        let stalled = SpeechOutputHealth()
        let next = stalled.request(hasWords: true, now: 0)
        stalled.scheduledFrames(for: next, sampleTime: 100)
        _ = stalled.poll(now: 1, sampleTime: 100, hasQueuedAudio: true)
        check(stalled.poll(now: 4, sampleTime: 100, hasQueuedAudio: true)?.stage == .playback, "scheduled frames with no clock movement are a playback failure")
    }

    test("speech output: actual playback completion invalidates a failure already waiting on main") {
        let health = SpeechOutputHealth()
        let request = health.request(hasWords: true, now: 0)
        health.scheduledFrames(for: request, sampleTime: nil)
        let delayed = health.poll(now: 4, sampleTime: nil, hasQueuedAudio: true)
        health.playbackProgress(for: request)
        check(delayed?.claim() == false, "recovered output prevents stale handback")
        check(health.poll(now: 8, sampleTime: nil, hasQueuedAudio: false) == nil, "completed output retired the incident")
    }

    test("speech output: earlier queued speech defers a failed next render until output stops") {
        let health = SpeechOutputHealth()
        _ = health.request(hasWords: true, now: 0)
        _ = health.poll(now: 1, sampleTime: 100, hasQueuedAudio: true)
        _ = health.poll(now: 3, sampleTime: 200, hasQueuedAudio: true)
        check(health.poll(now: 5, sampleTime: 300, hasQueuedAudio: true) == nil, "previous paragraph is still playing")
        check(health.poll(now: 8.99, sampleTime: 300, hasQueuedAudio: false) == nil, "allow four seconds after prior output")
        check(health.poll(now: 9, sampleTime: 300, hasQueuedAudio: false)?.stage == .rendering, "unresolved render eventually hands back once output has stopped")
    }

    test("speech output: cancellation and replaced utterances reject late audio and stale handback") {
        let health = SpeechOutputHealth()
        let old = health.request(hasWords: true, now: 0)
        let delayed = health.poll(now: 4, sampleTime: nil, hasQueuedAudio: false)
        health.cancel()
        let next = health.request(hasWords: true, now: 5)
        health.scheduledFrames(for: old, sampleTime: 0)
        health.playbackProgress(for: old)
        check(delayed?.claim() == false, "cancel invalidated delivery before main handled it")
        check(health.poll(now: 8, sampleTime: nil, hasQueuedAudio: false) == nil, "new utterance gets its own deadline")
        check(next !== old, "replacement has a separate incident")
        check(health.poll(now: 9, sampleTime: nil, hasQueuedAudio: false)?.claim() == true, "old audio cannot hide replacement failure")
    }

    test("speech output: deliberate pause off and beeps never trigger handback") {
        let health = SpeechOutputHealth()
        _ = health.request(hasWords: true, now: 0)
        let beforePause = health.poll(now: 4, sampleTime: nil, hasQueuedAudio: false)
        health.setPaused(true)
        check(beforePause?.claim() == false, "pause invalidated an already posted failure")
        check(health.request(hasWords: true, now: 5) == nil, "paused output is not required")
        health.setPaused(false)
        _ = health.request(hasWords: true, now: 10)
        check(health.poll(now: 13, sampleTime: nil, hasQueuedAudio: false) == nil, "resume has fresh timing")
        let beforeOff = health.poll(now: 14, sampleTime: nil, hasQueuedAudio: false)
        health.setEnabled(false)
        check(beforeOff?.claim() == false, "off/beeps invalidated posted failure")
        check(health.request(hasWords: true, now: 20) == nil, "off/beeps does not arm")
        check(health.poll(now: 100, sampleTime: nil, hasQueuedAudio: false) == nil, "silence by choice is not a fault")
        health.setEnabled(true)
        check(health.request(hasWords: false, now: 100) == nil, "a blank or non-word utterance does not arm")
    }

    test("speech output: deferred wake recovery and duplicate deliveries hand back once") {
        let health = SpeechOutputHealth()
        _ = health.request(hasWords: true, now: 0)
        // During wake grace the owner declines to claim. The incident must be offered again after grace,
        // rather than consumed by its first notification. The effects here stand for releasing the mute lease,
        // stopping interception and starting VoiceOver; no real reader is touched by this test.
        let duringWake = health.poll(now: 4, sampleTime: nil, hasQueuedAudio: false)
        check(duringWake != nil, "failure available for a live owner to defer")
        let afterWake = health.poll(now: 30, sampleTime: nil, hasQueuedAudio: false)
        var voiceOverMuted = true
        var interceptingKeys = true
        var handbacks = 0
        guard let duringWake, let afterWake else { check(false, "both deliveries available"); return }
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
        check(health.poll(now: 40, sampleTime: nil, hasQueuedAudio: false) == nil, "claimed incident is not delivered again")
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
