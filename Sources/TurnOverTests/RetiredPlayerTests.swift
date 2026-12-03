// SPDX-License-Identifier: GPL-3.0-or-later
// A speech player the watchdog has replaced is retired (22 Nov 2026): kept alive, shut down, and inert afterwards.
// Tests run with AudioOutput.muted, so nothing is played; a real player is made only to hold the queue and flags.
import AVFoundation
import Foundation
import os
import TurnOverSpeech

private func makePlayer() -> SpeechPlayer? {
    guard let p = try? SpeechPlayer(voice: "com.apple.voice.compact.en-GB.Daniel") else {
        print("     (skipped: no audio output to start a player on)"); return nil
    }
    return p
}

/// Waits until the player's speech queue has run everything queued so far (a condition, not a fixed sleep).
private func drain(_ p: SpeechPlayer, timeout: TimeInterval = 5) -> Bool {
    let done = DispatchSemaphore(value: 0)
    p.afterQueueForTesting { done.signal() }
    return done.wait(timeout: .now() + timeout) == .success
}

func retiredPlayerTests() {
    test("output change: a configuration notice with the starting device and rate does not ask for a replacement") {
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, onQueueStuck: { _ in true })
        defer { old.retire() }
        let checked = DispatchSemaphore(value: 0)
        old.configurationChangedForTesting(device: 123, sampleRate: 48_000)
        old.afterRouteForTesting { checked.signal() }
        check(checked.wait(timeout: .now() + 3) == .success, "the route queue processed the notice")
        check(!old.isAwaitingNewOutputForTesting, "the new engine's settling notice left playback enabled")
    }

    test("output change: a configuration notice reaches the owner while the speech queue is blocked") {
        let claim = OSAllocatedUnfairLock<SpeechPlayer.QueueStall?>(initialState: nil)
        let notified = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, onQueueStuck: { request in
            claim.withLock { $0 = request }
            notified.signal()
            return true
        })
        let releaseOld = DispatchSemaphore(value: 0)
        old.blockQueueForTesting(until: releaseOld)
        defer {
            old.retire()
            releaseOld.signal()
        }
        let calls = old.audioCalls.withLock { $0 }
        old.configurationChangedForTesting(device: 123, sampleRate: 44_100)
        guard notified.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the configuration notice did not reach the owner with the speech queue blocked")
        }
        expect(claim.withLock { $0?.outputChange }, "the audio configuration changed")
        check(claim.withLock { ($0?.seconds ?? .infinity) < 4 }, "the request arrived before the heartbeat timeout")
        releaseOld.signal()
        check(drain(old), "the speech queue drained after the configuration notice")
        expect(old.audioCalls.withLock { $0 }, calls, "configuration recovery did not restart the old audio path")
    }

    test("output change: a pause while the old queue is blocked reaches the fresh playback queue") {
        let notified = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, onQueueStuck: { _ in notified.signal(); return true })
        let fresh = SpeechPlayer(pendingSpeechForTesting: false)
        let release = DispatchSemaphore(value: 0)
        old.blockQueueForTesting(until: release)
        defer {
            old.retire()
            release.signal()
            fresh.retire()
        }
        old.outputChangedForTesting(to: 123)
        guard notified.wait(timeout: .now() + 3) == .success else { return Harness.fail("no output handoff") }
        old.pause()
        fresh.carryUnheard(from: old)
        check(drain(fresh), "the fresh playback queue processed the pause")
        check(fresh.isPaused, "the inherited pause reached playback without waiting for the old queue")
    }

    test("output change: stop silences the old speech without waiting for its queue") {
        let notified = DispatchSemaphore(value: 0)
        let oldMuteCount = OSAllocatedUnfairLock(initialState: 0)
        let freshMuteCount = OSAllocatedUnfairLock(initialState: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: true,
                               playbackForTesting: .init(silenceSpeech: { oldMuteCount.withLock { $0 += 1 } }),
                               onQueueStuck: { _ in notified.signal(); return true })
        let fresh = SpeechPlayer(pendingSpeechForTesting: false,
                                 playbackForTesting: .init(silenceSpeech: { freshMuteCount.withLock { $0 += 1 } }))
        let release = DispatchSemaphore(value: 0)
        old.blockQueueForTesting(until: release)
        defer {
            old.retire()
            release.signal()
            fresh.retire()
        }
        let finished = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        old.speak("held words", interrupt: false, completion: { result in finished.withLock { $0.append(result) } })
        expect(oldMuteCount.withLock { $0 }, 0, "the old speech output started open")
        old.outputChangedForTesting(to: 123)
        guard notified.wait(timeout: .now() + 3) == .success else { return Harness.fail("no output handoff") }

        old.cancel()
        fresh.carryUnheard(from: old)
        expect(oldMuteCount.withLock { $0 }, 1, "the old speech output received the mute with its queue still blocked")
        expect(freshMuteCount.withLock { $0 }, 0, "stop left the replacement's speech output open")
        check(fresh.unheard.requests.isEmpty, "stop also removed the words held for replay")
        expect(finished.withLock { $0 }, [], "the old speech queue had still not run")
        old.retire()
        release.signal()
        check(drain(old), "the old queue completed its shutdown")
        expect(finished.withLock { $0 }, [false], "the held words completed as cancelled exactly once")
    }

    test("output change: the mixer mutes only the speech input in offline rendering") {
        let engine = AVAudioEngine()
        let speech = AVAudioPlayerNode()
        let tone = AVAudioPlayerNode()
        let blockSize: AVAudioFrameCount = 128
        let inputLength: AVAudioFrameCount = 8_192
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let speechInput = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: inputLength),
              let toneInput = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: inputLength),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockSize),
              let speechChannel = speechInput.floatChannelData?[0],
              let toneChannel = toneInput.floatChannelData?[0],
              let outputChannel = output.floatChannelData?[0] else {
            return Harness.fail("could not allocate mono PCM buffers for offline rendering")
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: blockSize)
        guard engine.isInManualRenderingMode, engine.manualRenderingMode == .offline else {
            return Harness.fail("the audio engine did not enter offline rendering mode")
        }
        defer { engine.stop() }

        let mixer = engine.mainMixerNode
        let speechBus = mixer.nextAvailableInputBus
        engine.attach(speech)
        engine.connect(speech, to: mixer, fromBus: 0, toBus: speechBus, format: format)
        engine.attach(tone)
        engine.connect(tone, to: mixer, format: format)
        let silence = SpeechPlayer.makeSpeechSilencer(mixer: mixer, bus: speechBus, player: speech)

        let speechLevel: Float = 0.25
        let toneLevel: Float = 0.125
        speechInput.frameLength = inputLength
        toneInput.frameLength = inputLength
        speechChannel.update(repeating: speechLevel, count: Int(inputLength))
        toneChannel.update(repeating: toneLevel, count: Int(inputLength))
        speech.scheduleBuffer(speechInput)
        tone.scheduleBuffer(toneInput)

        func renderLevel() throws -> Float? {
            let status = try engine.renderOffline(blockSize, to: output)
            guard status == .success, output.frameLength == blockSize else { return nil }
            return outputChannel[Int(blockSize) - 1]
        }

        try engine.start()
        speech.play()
        tone.play()
        // Establish the steady mix before the cut. Core Audio ramps input gain to avoid a click.
        var before: Float?
        for _ in 0..<8 { before = try renderLevel() }
        guard let before else { return Harness.fail("could not render the two inputs") }
        check(abs(before - (speechLevel + toneLevel)) < 0.001, "both input buses were active before muting, actual level \(before)")
        guard silence() else { return Harness.fail("could not set the speech input gain synchronously") }
        // Both source buffers extend past the whole observation. Only the mute can remove speech.
        for block in 1...32 {
            guard let level = try renderLevel() else { return Harness.fail("could not render after muting speech") }
            if abs(level - toneLevel) < 0.001 {
                if Harness.verbose { print("     Only the tone remained after \(block * Int(blockSize)) rendered frames at 48 kHz.") }
                return
            }
        }
        Harness.fail("the muted speech was still in the mix after 4096 frames")
    }

    test("output change: a tone being generated reaches the replacement exactly once") {
        let notified = DispatchSemaphore(value: 0)
        let prepared = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let scheduled = OSAllocatedUnfairLock<[String]>(initialState: [])
        let old = SpeechPlayer(pendingSpeechForTesting: false, playbackForTesting: .init(prepareTone: {
            prepared.signal()
            release.wait()
        }, scheduleTone: {
            scheduled.withLock { $0.append("old") }
        }), onQueueStuck: { _ in notified.signal(); return true })
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, playbackForTesting: .init(scheduleTone: {
            scheduled.withLock { $0.append("fresh") }
        }))
        defer {
            old.retire()
            release.signal()
            fresh.retire()
        }

        old.playTone(frequency: 440, durationMs: 10)
        guard prepared.wait(timeout: .now() + 3) == .success else { return Harness.fail("the tone did not reach generation") }
        expect(old.heldTonesForTesting, 1, "the tone was still transferable after generating its buffer")
        old.outputChangedForTesting(to: 123)
        guard notified.wait(timeout: .now() + 3) == .success else { return Harness.fail("no output handoff") }

        fresh.carryUnheard(from: old)
        fresh.carryUnheard(from: old)
        check(drain(fresh), "the replacement processed the tone while the old queue was held")
        expect(scheduled.withLock { $0 }, ["fresh"], "the replacement regenerated the tone for scheduling")
        release.signal()
        check(drain(old), "the old queue finished generating its copy")
        expect(scheduled.withLock { $0 }, ["fresh"], "the old copy could no longer be scheduled")
    }

    test("output change: an older source cancel cannot undo a newer pause") {
        let notified = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: true, pendingSourceForTesting: "pointer",
                               onQueueStuck: { _ in notified.signal(); return true })
        let fresh = SpeechPlayer(pendingSpeechForTesting: false)
        let release = DispatchSemaphore(value: 0)
        old.blockQueueForTesting(until: release)
        defer {
            old.retire()
            release.signal()
            fresh.retire()
        }

        old.cancel(source: "pointer")
        old.pause()
        check(old.isPaused, "the newer pause was recorded before the older cancel could run")
        release.signal()
        check(drain(old), "the old queue applied the cancel and pause")
        check(!old.isBusy, "the source cancel took the path that stopped pending playback")
        old.outputChangedForTesting(to: 123)
        guard notified.wait(timeout: .now() + 3) == .success else { return Harness.fail("no output handoff") }

        fresh.carryUnheard(from: old)
        check(drain(fresh), "the replacement applied the transferred pause")
        check(fresh.isPaused, "the older cancel did not erase the pause from the handoff")
    }

    test("output change: the owner gets one immediate handoff with all surviving speech in order") {
        let claims = OSAllocatedUnfairLock<[SpeechPlayer.QueueStall]>(initialState: [])
        let notified = DispatchSemaphore(value: 0)
        let installed = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, onQueueStuck: { request in
            claims.withLock { $0.append(request) }
            notified.signal()
            return installed.wait(timeout: .now() + 10) == .success
        })
        let releaseOld = DispatchSemaphore(value: 0)
        old.blockQueueForTesting(until: releaseOld)
        defer {
            old.retire()
            releaseOld.signal()
            installed.signal()
        }
        let calls = old.audioCalls.withLock { $0 }
        let results = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
        let voice = "external:route-test"
        func speak(_ text: String, interrupt: Bool = false, source: String? = nil) {
            old.speak(text, interrupt: interrupt, voice: voice, rate: 0.625, pitch: 1.25, source: source, completion: { finished in
                results.withLock { $0[text] = finished }
            })
        }
        speak("superseded")
        speak("cancelled", interrupt: true, source: "pointer")
        let beforeChange = "asked before the route changed"
        speak(beforeChange, source: "reader")
        old.outputChangedForTesting(to: 123)
        guard notified.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the route notice did not reach the owner with the speech queue blocked")
        }
        guard let claim = claims.withLock({ $0.first }) else {
            return Harness.fail("the owner did not receive a replacement request")
        }
        expect(claim.outputChange, "the output device changed to 123")
        check(claim.seconds < 4, "the route notified the owner immediately")

        old.configurationChangedForTesting(device: 123, sampleRate: 44_100)
        old.outputChangedForTesting(to: 123)
        old.outputChangedForTesting(to: 456)
        old.configurationChangedForTesting(device: 456, sampleRate: 48_000)
        let afterChange = (1...12).map { "held request \($0)" }
        for text in afterChange { speak(text, source: "reader") }
        let expected = [beforeChange] + afterChange
        old.cancel(source: "pointer")
        old.playTone(frequency: 440, durationMs: 10)
        old.playBell(frequencies: [880], spacingMs: 10, ringMs: 10)
        check(old.isBusy, "held speech can be paused even though the old queue did not render it")
        old.pause()
        old.resume()
        old.pause()
        check(old.isPaused, "the pause is visible while the old queue is blocked")
        releaseOld.signal()
        check(drain(old), "the old queue resumed and processed the held speech")
        expect(results.withLock { $0 }, ["superseded": false, "cancelled": false], "only interrupted or cancelled speech completed")
        expect(old.audioCalls.withLock { $0 }, calls, "notifications, held speech and controls made no audio calls on the old player")

        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 456, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 1)
        }, onQueueStuck: { _ in false })
        let release = DispatchSemaphore(value: 0)
        fresh.blockQueueForTesting(until: release)
        defer {
            fresh.retire()
            release.signal()
            check(drain(fresh), "the replacement queue drained")
        }
        check(!claim.takeReplacement(fresh), "replay cannot be admitted before final route validation")
        check(fresh.validateOutputForReplacement(of: old), "the candidate verified the final route")
        guard claim.takeReplacement(fresh) else {
            return Harness.fail("the route and configuration notices invalidated the original claim")
        }
        check(!claim.takeReplacement(fresh), "the same claim cannot install twice")
        fresh.carryUnheard(from: old)
        fresh.carryUnheard(from: old)
        check(fresh.isPaused, "the fresh player inherited the final pause before replay")
        expect(fresh.heldTonesForTesting, 2, "the tone and bell moved to the fresh queue exactly once")
        let carried = fresh.unheard.requests
        expect(carried.map(\.text), expected, "every surviving request crossed exactly once in arrival order")
        check(carried.allSatisfy { $0.voice == voice && $0.rate == 0.625 && $0.pitch == 1.25 && $0.source == "reader" },
              "the voice, rate, pitch and source survived handoff")
        expect(old.unheard.requests.map(\.text), [], "the previous player no longer owns the carried requests")
        old.retire()
        old.outputChangedForTesting(to: 789)
        old.configurationChangedForTesting(device: 789, sampleRate: 44_100)
        speak("late")
        check(drain(old), "the retired player drained")
        expect(claims.withLock { $0.count }, 1, "the owner saw only one replacement across the route and configuration notices")
        let finished = results.withLock { $0 }
        check(expected.allSatisfy { finished[$0] == nil }, "retiring the old engine cannot stop the carried reading")
        expect(finished["late"], false, "the retired player cut new speech as well")
        expect(old.audioCalls.withLock { $0 }, calls, "we never returned to the old audio path")
        fresh.resume()
        check(!fresh.isPaused, "resume clears the inherited pause")
        fresh.retire()
        release.signal()
        check(drain(fresh), "the replacement completed its cancelled requests")
        check(expected.allSatisfy { text in results.withLock { $0[text] == false } }, "the replacement owns their completions")
    }

    test("retired player: stays alive after its last outside reference goes") {
        weak var weakPlayer: SpeechPlayer?
        do {
            guard let p = makePlayer() else { return }
            weakPlayer = p
            p.retire()
            check(drain(p), "the shut-down block ran")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        check(weakPlayer != nil, "a retired player is never freed")
        check(weakPlayer?.isRetiredPlayer == true, "and says it is retired")
    }

    test("retired player: speech and cancels complete false and start no audio") {
        guard let p = makePlayer() else { return }
        let results = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
        func speak(_ name: String, interrupt: Bool = true) {
            p.speak(name, interrupt: interrupt, completion: { @Sendable f in results.withLock { $0[name] = f } })
        }
        // One queued before the retirement, behind a blocked queue; it runs after the retirement.
        let release = DispatchSemaphore(value: 0)
        p.blockQueueForTesting(until: release)
        speak("before")
        p.retire()
        let calls = p.audioCalls.withLock { $0 }
        release.signal()
        check(drain(p), "the queue drained")
        speak("after"); speak("after2", interrupt: false)
        p.cancel(); p.cancel(source: "x"); p.playTone(frequency: 440, durationMs: 10); p.playBell(frequencies: [440], spacingMs: 10, ringMs: 10)
        p.pause(); p.resume(); p.outputDeviceUID = nil
        check(drain(p), "the queue drained again")
        let got = results.withLock { $0 }
        expect(got["before"], false, "queued before retirement: completed false")
        expect(got["after"], false, "after retirement: completed false")
        expect(got["after2"], false, "waiting after retirement: completed false")
        expect(p.audioCalls.withLock { $0 }, calls, "no play, engine start or synthesizer write after retirement")
    }

    test("retired player: retire is idempotent and returns at once while the queue is blocked") {
        guard let p = makePlayer() else { return }
        let release = DispatchSemaphore(value: 0)
        p.blockQueueForTesting(until: release)
        let logged = OSAllocatedUnfairLock<Int>(initialState: 0)
        p.onOutputChange = { @Sendable line in if line.contains("retired") { logged.withLock { $0 += 1 } } }
        let began = Date()
        p.retire(); p.retire()
        check(Date().timeIntervalSince(began) < 1, "retire did not wait for the blocked queue")
        check(p.isRetiredPlayer, "flag is readable without the queue")
        expect(logged.withLock { $0 }, 1, "one log line, however often it is called")
        release.signal()
        check(drain(p), "shut-down ran once the queue was free")
        p.retire()
        expect(logged.withLock { $0 }, 1, "still one line")
    }

    test("retired player: no stuck, silent, unavailable or first-audio callbacks") {
        guard let p = makePlayer() else { return }
        let fired = OSAllocatedUnfairLock<[String]>(initialState: [])
        p.onFirstAudio = { _ in fired.withLock { $0.append("firstAudio") } }
        p.onVoiceSilent = { _ in fired.withLock { $0.append("voiceSilent") } }
        p.onOutputUnavailable = { @Sendable _, _ in fired.withLock { $0.append("unavailable") } }
        p.onQueueStuck = { @Sendable _ in fired.withLock { $0.append("stuck") }; return true }
        p.monitorRequiredOutput(true)
        p.retire()
        for i in 0..<3 { p.speak("word \(i)", interrupt: true); p.cancel() }
        check(drain(p), "the queue drained")
        expect(fired.withLock { $0 }, [], "nothing reported by a retired player")
    }

    test("output warm-up: an idle interrupt preserves the primed speech node") {
        check(!SpeechPlayer.needsNodeStop(changingOutput: false, hasScheduledSpeech: false), "nothing to flush")
        check(SpeechPlayer.needsNodeStop(changingOutput: false, hasScheduledSpeech: true), "cut scheduled audio")
        check(SpeechPlayer.needsNodeStop(changingOutput: true, hasScheduledSpeech: false), "reset for the next route")
    }

    test("output warm-up: only playback confirmation releases speech on a live output") {
        check(SpeechPlayer.OutputProbeResult.played.ready, "the silent buffer played back")
        check(SpeechPlayer.OutputProbeResult.muted.ready, "tests can complete without physical output")
        check(!SpeechPlayer.OutputProbeResult.timedOut.ready, "a missing callback cannot release speech into a cold play")
        check(!SpeechPlayer.OutputProbeResult.unavailable.ready, "a stopped node cannot confirm playback")
    }

    test("output warm-up: requests can interrupt and cancel while the playback start is blocked") {
        guard let p = makePlayer() else { return }
        check(drain(p), "the player started")
        let results = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
        let rendered = OSAllocatedUnfairLock<[String]>(initialState: [])
        p.externalRenderer = { text, _, _, _ in
            rendered.withLock { $0.append(text) }
            return {}
        }
        func speak(_ name: String, interrupt: Bool = true, source: String? = nil) {
            p.speak(name, interrupt: interrupt, voice: "external:warmup-test", source: source, completion: { @Sendable f in results.withLock { $0[name] = f } })
        }
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let reported = DispatchSemaphore(value: 0)
        p.onOutputChange = { line in
            if line.contains("the speech node played the silent buffer") { reported.signal() }
        }
        p.beginOutputWarmupForTesting {
            started.signal()
            return release.wait(timeout: .now() + 10) == .success ? .played : .timedOut
        }
        check(started.wait(timeout: .now() + 5) == .success, "the playback start began")
        let calls = p.audioCalls.withLock { $0 }
        speak("a"); speak("b", interrupt: false)
        p.pause(); p.resume()
        check(drain(p), "the queue drained while holding")
        expect(p.audioCalls.withLock { $0 }, calls, "no node play or engine start while the output comes up")
        expect(results.withLock { $0 }.count, 0, "held, not dropped")
        for n in 1...9 { speak("queued \(n)", interrupt: false) }
        expect(p.unheard.requests.count, 11, "a standalone probe keeps all speech while the new output is starting")
        speak("c")
        check(drain(p), "the queue drained")
        expect(results.withLock { $0["a"] }, false, "an interruption drops held speech, as it cuts spoken speech")
        expect(results.withLock { $0["b"] }, false, "and the one waiting behind it")
        speak("d", interrupt: false, source: "pointer")
        p.cancel(source: "pointer")
        check(drain(p), "the queue drained")
        expect(results.withLock { $0["d"] }, false, "a source's cancel drops only its held speech")
        expect(results.withLock { $0["c"] }, nil, "the other source's held speech stays")
        expect(p.audioCalls.withLock { $0 }, calls, "still nothing played")
        release.signal()
        check(reported.wait(timeout: .now() + 5) == .success, "the speech queue received the playback result")
        check(drain(p), "the queue drained after the release")
        check(p.audioCalls.withLock { $0 } > calls, "the held speech went to the player once the output played")
        expect(rendered.withLock { $0 }, ["c"], "only the newest surviving request was rendered, exactly once")
        p.retire()
    }

    test("unheard speech: kept for a replacement player until it finishes or is cut") {
        guard let p = makePlayer() else { return }
        let release = DispatchSemaphore(value: 0)
        p.blockQueueForTesting(until: release)
        p.speak("old"); p.speak("Prompt, edit"); p.speak("Chat mode", interrupt: false)
        expect(p.unheard.requests.map(\.text), ["Prompt, edit", "Chat mode"], "what a stuck queue would lose, newest interruption first")
        p.cancel()
        expect(p.unheard.requests.count, 0, "a cancel means none of it should be said")
        release.signal()
        check(drain(p), "the queue drained")
        p.speak("x", source: "pointer"); p.speak("y", interrupt: false)
        p.cancel(source: "pointer")
        expect(p.unheard.requests.map(\.text).contains("x"), false, "a source's cancel forgets that source's requests")
        p.cancel()
        check(drain(p), "the queue drained again")
        p.retire()   // kept alive while its synthesizer may still be writing (see the warm-up test)
    }

    test("ordinary speech stall: recovery keeps the eight newest requests") {
        let p = SpeechPlayer(pendingSpeechForTesting: false)
        let release = DispatchSemaphore(value: 0)
        p.blockQueueForTesting(until: release)
        defer {
            p.retire()
            release.signal()
            check(drain(p), "the speech queue drained")
        }
        for n in 1...12 { p.speak("request \(n)", interrupt: false) }
        expect(p.unheard.requests.map(\.text), (5...12).map { "request \($0)" })
    }
}
