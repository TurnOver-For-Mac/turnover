// SPDX-License-Identifier: GPL-3.0-or-later
// A speech player the watchdog has replaced is retired: kept alive through teardown and inert afterwards.
// Tests run with AudioOutput.muted, so nothing is played; a real player is made only to hold the queue and flags.
import AVFoundation
import Foundation
import os
import TurnOverCore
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

private func waitForSignals(_ count: Int, from signal: DispatchSemaphore, timeout: TimeInterval = 5) -> Bool {
    let deadline = DispatchTime.now() + timeout
    return (0..<count).allSatisfy { _ in signal.wait(timeout: deadline) == .success }
}

private func waitForInstallation(_ player: SpeechPlayer) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while Speech.player !== player, Date() < deadline {
        RunLoop.current.run(mode: .default, before: deadline)
    }
    return Speech.player === player
}

private func twoBufferRenderer(recording texts: OSAllocatedUnfairLock<[String]>? = nil) -> SpeechPlayer.ExternalRenderer {
    { text, _, _, deliver in
        texts?.withLock { $0.append(text) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        for _ in 0..<2 {
            let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240)!
            audio.frameLength = 240
            audio.floatChannelData?[0].update(repeating: 0, count: 240)
            deliver(audio)
        }
        deliver(nil)
        return {}
    }
}

func retiredPlayerTests() {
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
        let silence = SpeechPlayer.makeSpeechSilencer(mixer: mixer, bus: speechBus)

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

    test("output change: Stop drops held words and an interrupted cue stays off both players") {
        let notified = DispatchSemaphore(value: 0)
        let prepared = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let finished = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let old = SpeechPlayer(pendingSpeechForTesting: true, playbackForTesting: .init(silenceSpeech: {
            events.withLock { $0.append("old mute") }
            return true
        }, prepareTone: {
            prepared.signal()
            release.wait()
        }, scheduleTone: {
            events.withLock { $0.append("old tone") }
        }), onQueueStuck: { _ in notified.signal(); return true })
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, playbackForTesting: .init(silenceSpeech: {
            events.withLock { $0.append("fresh mute") }
            return true
        }, scheduleTone: { events.withLock { $0.append("fresh tone") } }))
        defer {
            old.retire()
            release.signal()
            fresh.retire()
        }

        old.playTone(frequency: 440, durationMs: 10)
        guard prepared.wait(timeout: .now() + 3) == .success else { return Harness.fail("the cue did not reach generation") }
        old.speak("held words", interrupt: false, completion: { result in finished.withLock { $0.append(result) } })
        expect(events.withLock { $0 }, [], "both outputs started open")
        old.outputChangedForTesting(to: 123)
        guard notified.wait(timeout: .now() + 3) == .success else { return Harness.fail("no output handoff") }

        old.cancel()
        fresh.carryUnheard(from: old)
        check(drain(fresh), "the replacement processed the handoff while the old queue was held")
        expect(events.withLock { $0 }, ["old mute"], "the old output was muted while the replacement stayed open")
        check(fresh.unheard.requests.isEmpty, "Stop removed the words held for replay")
        expect(finished.withLock { $0 }, [], "the old queue had still not processed the words")
        old.retire()
        release.signal()
        check(drain(old), "the old queue finished preparing the cue and shutting down")
        expect(events.withLock { $0 }, ["old mute"], "neither player scheduled the interrupted cue")
        expect(finished.withLock { $0 }, [false], "the held words completed as cancelled once")
    }

    test("output change: the owner gets one immediate handoff with all surviving speech in order") {
        let claims = OSAllocatedUnfairLock<[SpeechPlayer.QueueStall]>(initialState: [])
        let notified = DispatchSemaphore(value: 0)
        let build = DispatchSemaphore(value: 0)
        let rendered = OSAllocatedUnfairLock<[String]>(initialState: [])
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 456, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 1)
        }, onQueueStuck: { _ in false })
        let release = DispatchSemaphore(value: 0)
        fresh.blockQueueForTesting(until: release)
        let old = SpeechPlayer(pendingSpeechForTesting: true, outputDeviceForTesting: 123, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        }, pendingSourceForTesting: "pointer", onQueueStuck: { request in
            claims.withLock { $0.append(request) }
            return request.rebuild(make: { _ in
                notified.signal()
                build.wait()
                return fresh
            }, mayInstall: { Speech.player === request.player }, install: { replacement in
                SpeechOutputRecovery.install(replacement, replacing: request.player, active: true)
            })
        })
        let previous = Speech.player
        let previousMode = Speech.mode
        old.externalRenderer = bufferRenderer(recording: rendered)
        Speech.player = old
        Speech.mode = .talk
        let releaseOld = DispatchSemaphore(value: 0)
        old.blockQueueForTesting(until: releaseOld)
        defer {
            Speech.mode = previousMode
            Speech.player = previous
            build.signal(); releaseOld.signal(); release.signal()
            old.retire(); fresh.retire()
        }
        old.cancel(source: "pointer")
        old.pause()
        releaseOld.signal()
        check(drain(old), "the old queue applied the source cancel and newer pause")
        check(!old.isBusy && old.isPaused, "the source cancel stopped pending audio without undoing the pause")
        old.blockQueueForTesting(until: releaseOld)

        let checked = DispatchSemaphore(value: 0)
        old.configurationChangedForTesting(device: 123, sampleRate: 48_000)
        old.afterRouteForTesting { checked.signal() }
        check(checked.wait(timeout: .now() + 3) == .success, "the route queue processed the matching format")
        check(!old.isAwaitingNewOutputForTesting, "the matching configuration left playback enabled")
        let calls = old.audioCalls.withLock { $0 }
        let results = OSAllocatedUnfairLock<[String: [Bool]]>(initialState: [:])
        let finishedReplay = DispatchSemaphore(value: 0)
        let voice = "external:route-test"
        func speak(_ text: String, interrupt: Bool = false, source: String? = nil) {
            old.speak(text, interrupt: interrupt, voice: voice, rate: 0.625, pitch: 1.25, source: source, completion: { finished in
                results.withLock { $0[text, default: []].append(finished) }
                if finished { finishedReplay.signal() }
            })
        }
        speak("superseded")
        speak("cancelled", interrupt: true, source: "pointer")
        let beforeChange = "asked before the route changed"
        speak(beforeChange, source: "reader")
        old.configurationChangedForTesting(device: 123, sampleRate: 44_100)
        guard notified.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the route notice did not reach the owner with the speech queue blocked")
        }
        guard let claim = claims.withLock({ $0.first }) else {
            return Harness.fail("the owner did not receive a replacement request")
        }
        expect(claim.outputChange, "the audio configuration changed")
        check(claim.seconds < 4, "the route notified the owner immediately")

        old.outputChangedForTesting(to: 123)
        old.outputChangedForTesting(to: 456)
        old.configurationChangedForTesting(device: 456, sampleRate: 48_000)
        let afterChange = (1...12).map { "held request \($0)" }
        for text in afterChange { speak(text, source: "reader") }
        let expected = [beforeChange] + afterChange
        old.cancel(source: "pointer")
        check(old.isBusy, "held speech can be paused even though the old queue did not render it")
        old.pause()
        old.resume()
        old.pause()
        check(old.isPaused, "the pause is visible while the old queue is blocked")
        releaseOld.signal()
        check(drain(old), "the old queue processed controls while waiting for the replacement")
        expect(results.withLock { $0 }, ["superseded": [false], "cancelled": [false]], "only interrupted or cancelled speech completed, once each")
        expect(old.audioCalls.withLock { $0 }, calls, "nothing restarted audio on the old output")
        old.blockQueueForTesting(until: releaseOld)
        build.signal()
        guard waitForInstallation(fresh) else { return Harness.fail("the final route was not installed") }
        check(fresh.isPaused, "the fresh player inherited the final pause while the old queue was blocked")
        let carried = fresh.unheard.requests
        expect(carried.map(\.text), expected, "every surviving request crossed exactly once in arrival order")
        check(carried.allSatisfy { $0.voice == voice && $0.rate == 0.625 && $0.pitch == 1.25 && $0.source == "reader" },
              "the voice, rate, pitch and source survived handoff")
        expect(old.unheard.requests.map(\.text), [], "the previous player no longer owns the carried requests")
        old.outputChangedForTesting(to: 789)
        old.configurationChangedForTesting(device: 789, sampleRate: 44_100)
        speak("late")
        releaseOld.signal()
        check(drain(old), "the retired player drained")
        expect(claims.withLock { $0.count }, 1, "the owner saw only one replacement across the route and configuration notices")
        expect(results.withLock { $0 }, ["superseded": [false], "cancelled": [false], "late": [false]],
               "only interrupted, cancelled or post-retirement speech completed before replay, once each")
        expect(old.audioCalls.withLock { $0 }, calls, "we never returned to the old audio path")
        Speech.togglePause()
        check(!fresh.isPaused, "resume clears the inherited pause")
        release.signal()
        guard waitForSignals(expected.count, from: finishedReplay) else {
            return Harness.fail("a surviving request did not finish after the replacement resumed")
        }
        check(drain(fresh), "the replacement finished processing the replay callbacks")
        expect(rendered.withLock { $0 }, expected, "the published replacement rendered each surviving request in order")
        check(expected.allSatisfy { text in results.withLock { $0[text] == [true] } }, "each original completion succeeded exactly once")
        check(fresh.unheard.requests.isEmpty, "the replacement owed no speech after replay")
    }

    test("output change: a stopped buffer cannot complete the original reading before full replay") {
        let oldEngineRunning = OSAllocatedUnfairLock(initialState: true)
        let scheduled = DispatchSemaphore(value: 0)
        let oldPlayback = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let freshPlayback = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let rendered = OSAllocatedUnfairLock<[String]>(initialState: [])
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let completions = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 456, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 1)
        }, playbackForTesting: .init(playBuffer: { callback in
            events.withLock { $0.append("replacement audio") }
            freshPlayback.withLock { $0.append(callback) }
            scheduled.signal()
        }))
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        }, playbackForTesting: .init(
            silenceSpeech: {
                events.withLock { $0.append("old speech muted") }
                return true
            }, playBuffer: { callback in
                events.withLock { $0.append("old audio") }
                oldPlayback.withLock { $0.append(callback) }
                scheduled.signal()
            }, engineIsRunning: { oldEngineRunning.withLock { $0 } }
        ), onQueueStuck: { request in
            request.rebuild(make: { _ in fresh }, mayInstall: { Speech.player === request.player }, install: { replacement in
                SpeechOutputRecovery.install(replacement, replacing: request.player, active: true)
            })
        })
        old.voiceIdentifier = "external:interrupted-reading"
        old.externalRenderer = twoBufferRenderer(recording: rendered)

        let previousPlayer = Speech.player
        let previousMode = Speech.mode
        let previousVoiceOver = Speech.voiceOverEnabledForOutput
        Speech.player = old
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { false }
        defer {
            Speech.player = previousPlayer
            Speech.mode = previousMode
            Speech.voiceOverEnabledForOutput = previousVoiceOver
            old.retire()
            fresh.retire()
        }

        let original = "First words. Remaining words."
        Speech.speakText(original, symbolLevel: SymbolLevel.none, onStart: {
            starts.withLock { $0 += 1 }
        }, completion: { finished in
            completions.withLock { $0.append(finished) }
        })
        guard waitForSignals(2, from: scheduled) else {
            return Harness.fail("the original renderer did not schedule its two buffers")
        }
        let originalCallbacks = oldPlayback.withLock { $0 }
        guard originalCallbacks.count == 2 else { return Harness.fail("the original request scheduled extra buffers") }
        expect(rendered.withLock { $0 }, [original], "the original renderer received all the words together")
        originalCallbacks[0]()
        check(drain(old), "the first buffer played on the original engine")
        expect(starts.withLock { $0 }, 1, "the original start callback fired")
        expect(completions.withLock { $0 }, [], "the second old buffer is still in flight")

        let following = (1...9).map { "Queued reading \($0)" }
        following.forEach { Speech.speakOnly($0) }
        guard waitForSignals(2 * following.count, from: scheduled) else {
            return Harness.fail("the old engine did not queue the following readings")
        }
        let expected = [original] + following

        // AVAudioEngine stops before posting its configuration notice. Stopping a node can return its queued callback.
        oldEngineRunning.withLock { $0 = false }
        originalCallbacks[1]()
        check(drain(old), "the stopped buffer's callback ran before the route notice")
        expect(completions.withLock { $0 }, [], "the discarded buffer did not finish the reading")
        expect(old.unheard.requests.map(\.text), expected, "the in-flight original and every queued request still belong to recovery")

        old.outputChangedForTesting(to: 456)
        guard waitForInstallation(fresh) else { return Harness.fail("the app did not install the replacement") }
        let bufferCount = 2 * expected.count
        guard waitForSignals(bufferCount, from: scheduled) else {
            return Harness.fail("the replacement did not schedule the whole queue")
        }
        let replacementCallbacks = freshPlayback.withLock { $0 }
        guard replacementCallbacks.count == bufferCount else { return Harness.fail("the replacement scheduled extra buffers") }
        expect(events.withLock { $0 }, Array(repeating: "old audio", count: bufferCount) + ["old speech muted"]
               + Array(repeating: "replacement audio", count: bufferCount),
               "no replacement audio was scheduled before the old speech was silenced")
        expect(rendered.withLock { $0 }, expected + expected, "the replacement replayed every full request once, in order")

        originalCallbacks[1]()
        check(drain(old), "a stale callback on the retired player was processed")
        replacementCallbacks[0]()
        check(drain(fresh), "the first replay buffer played")
        expect(starts.withLock { $0 }, 1, "replay did not start a second reading")
        expect(completions.withLock { $0 }, [], "the original request still waits for the second replay buffer")
        replacementCallbacks[1]()
        replacementCallbacks[1]()
        check(drain(fresh), "the final replay buffer and duplicate callback were processed")
        expect(completions.withLock { $0 }, [true], "the original completion fired once after the whole replay")
        replacementCallbacks.dropFirst(2).forEach { $0() }
        check(drain(fresh) && fresh.unheard.requests.isEmpty, "the replacement finished the rest of the queue")
    }

    test("speech recovery: a zero-frame spoken cue keeps itself and the following reading owed") {
        let cue = "Heading level two"
        let reading = "The first paragraph"
        let delivered = DispatchSemaphore(value: 0)
        let rendered = OSAllocatedUnfairLock<[String]>(initialState: [])
        let completions = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let scheduled = OSAllocatedUnfairLock(initialState: 0)
        let player = SpeechPlayer(pendingSpeechForTesting: false, playbackForTesting: .init(playBuffer: { played in
            scheduled.withLock { $0 += 1 }
            played()
        }))
        defer { player.retire() }
        let renderReading = bufferRenderer()
        player.externalRenderer = { text, voice, rate, deliver in
            rendered.withLock { $0.append(text) }
            guard text == cue else { return renderReading(text, voice, rate, deliver) }
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
            empty.frameLength = 0
            deliver(empty)
            deliver(nil)
            delivered.signal()
            return {}
        }
        let complete: @Sendable (Bool) -> Void = { result in completions.withLock { $0.append(result) } }
        for request in [cue, reading] {
            player.speak(request, interrupt: false, voice: "external:zero-frame-test", completion: complete)
        }
        guard waitForSignals(1, from: delivered), drain(player) else {
            return Harness.fail("the zero-frame render did not reach the playback queue")
        }
        expect(rendered.withLock { $0 }, [cue], "the following reading did not overtake the silent cue")
        expect(scheduled.withLock { $0 }, 0, "neither request scheduled audio past the silent cue")
        expect(completions.withLock { $0 }, [], "neither request completed")
        expect(player.unheard.requests.map(\.text), [cue, reading], "both requests remain owed in order")
    }

    test("retired player: releases after the engine stops and the renderer queue drains") {
        weak var weakPlayer: SpeechPlayer?
        let releaseSynth = DispatchSemaphore(value: 0)
        do {
            let p = SpeechPlayer(pendingSpeechForTesting: false)
            weakPlayer = p
            p.blockSynthForTesting(until: releaseSynth)
            p.retire()
            check(drain(p), "the shut-down block ran")
            let routeDrained = DispatchSemaphore(value: 0)
            p.afterRouteForTesting { routeDrained.signal() }
            check(routeDrained.wait(timeout: .now() + 5) == .success, "the route queue handed back the engine")
            check(drain(p), "the engine's teardown ran")
        }
        check(weakPlayer?.isRetiredPlayer == true, "the blocked renderer teardown still owns the retired player")
        releaseSynth.signal()
        let deadline = Date().addingTimeInterval(5)
        while weakPlayer != nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        check(weakPlayer == nil, "the completed teardown releases its last reference")
    }

    test("Say All: Stop reads the last measured original position while playback is blocked") {
        let scheduled = DispatchSemaphore(value: 0)
        let played = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let sampled = DispatchSemaphore(value: 0)
        let sampledPastEnd = DispatchSemaphore(value: 0)
        let sample = OSAllocatedUnfairLock<AVAudioFramePosition>(initialState: 240)
        let player = SpeechPlayer(pendingSpeechForTesting: false, selectedOutputForTesting: { nil }, playbackForTesting: .init(
            playBuffer: { callback in played.withLock { $0.append(callback) }; scheduled.signal() },
            sampleTime: {
                let now = sample.withLock { $0 }
                if now == 360 { sampled.signal() }
                if now == 600 { sampledPastEnd.signal() }
                return now
            }))
        let release = DispatchSemaphore(value: 0)
        defer { player.retire(); release.signal() }
        player.externalRenderer = twoBufferRenderer()
        player.speak("First. Second.", interrupt: false, voice: "external:progress-test", onStart: {})
        guard waitForSignals(2, from: scheduled) else {
            return Harness.fail("the original request did not schedule two buffers")
        }
        let callbacks = played.withLock { $0 }
        callbacks[0]()
        check(drain(player), "the first buffer played")
        sample.withLock { $0 = 360 }
        check(sampled.wait(timeout: .now() + 3) == .success && drain(player), "the health tick measured playback")
        expect(player.progressOfCurrent(), 0.75, "three quarters through the original request")
        sample.withLock { $0 = 600 }
        check(sampledPastEnd.wait(timeout: .now() + 3) == .success && drain(player), "the health tick saw the clock run past the data")
        expect(player.progressOfCurrent(), 0.75, "the sample clock alone cannot confirm the reading ended")

        let blocked = DispatchSemaphore(value: 0)
        player.afterQueueForTesting { blocked.signal(); release.wait() }
        guard blocked.wait(timeout: .now() + 3) == .success else { return Harness.fail("the speech queue never blocked") }
        let began = DispatchTime.now()
        expect(player.progressOfCurrent(), 0.75, "Stop gets the last measured reading position")
        check(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds < 150_000_000,
              "Stop reads without waiting for the blocked speech queue")
        player.cancel()
        expect(player.progressOfCurrent(), nil, "cancel immediately clears the request the estimate belongs to")
    }

    test("output description: Settings reads immediately with playback blocked") {
        let player = SpeechPlayer(pendingSpeechForTesting: false)
        let release = DispatchSemaphore(value: 0)
        player.blockQueueForTesting(until: release)
        defer { release.signal(); player.retire() }
        let began = DispatchTime.now()
        expect(player.outputDescription, "the current output", "no named hardware in the fixture")
        check(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds < 250_000_000,
              "the description finished before the previous 300 ms wait could expire")
    }

    test("speech startup: a blocked engine builder leaves main free and returns only after setup") {
        let began = OSAllocatedUnfairLock(initialState: false)
        let builderOnMain = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        var result: Result<SpeechPlayer, any Error>?
        let start = Task { @MainActor in
            do {
                let player = try await SpeechPlayer.startOffMain {
                    builderOnMain.withLock { $0 = Thread.isMainThread }
                    began.withLock { $0 = true }
                    _ = release.wait(timeout: .now() + 5)
                    return SpeechPlayer(pendingSpeechForTesting: false)
                }
                result = .success(player)
            } catch { result = .failure(error) }
        }
        defer { start.cancel(); release.signal() }
        let firstDeadline = Date().addingTimeInterval(3)
        while !began.withLock({ $0 }), Date() < firstDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        check(began.withLock { $0 }, "the builder ran")
        check(!builderOnMain.withLock { $0 }, "the audio builder ran off main")
        check(result == nil, "main kept running while the output was unfinished")
        release.signal()
        let secondDeadline = Date().addingTimeInterval(3)
        while result == nil, Date() < secondDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        guard case .success(let player)? = result else { return Harness.fail("the finished player did not return to main") }
        player.discardUnpublishedReplacement()
    }

    test("retired player: retirement is immediate and idempotent, and subsequent work stays silent") {
        guard let p = makePlayer() else { return }
        let release = DispatchSemaphore(value: 0)
        let results = OSAllocatedUnfairLock<[String: [Bool]]>(initialState: [:])
        let fired = OSAllocatedUnfairLock<[String]>(initialState: [])
        p.onOutputChange = { line in
            if line.contains("retired") { fired.withLock { $0.append("retired") } }
        }
        p.onFirstAudio = { _ in fired.withLock { $0.append("first audio") } }
        p.onVoiceSilent = { _ in fired.withLock { $0.append("silent voice") } }
        p.onOutputUnavailable = { _, _ in fired.withLock { $0.append("unavailable") } }
        p.onQueueStuck = { _ in
            fired.withLock { $0.append("stuck") }
            return true
        }
        p.monitorRequiredOutput(true)
        func speak(_ name: String, interrupt: Bool = true) {
            p.speak(name, interrupt: interrupt, completion: { finished in
                results.withLock { $0[name, default: []].append(finished) }
            })
        }

        p.blockQueueForTesting(until: release)
        defer { release.signal() }
        speak("before retirement")
        let began = Date()
        p.retire()
        p.retire()
        check(Date().timeIntervalSince(began) < 1 && p.isRetiredPlayer, "retirement did not wait for the blocked queue")
        let calls = p.audioCalls.withLock { $0 }
        release.signal()
        check(drain(p), "the old queue ran retirement")
        speak("after retirement")
        speak("queued after retirement", interrupt: false)
        p.cancel()
        p.cancel(source: "pointer")
        p.playTone(frequency: 440, durationMs: 10)
        p.playBell(frequencies: [440], spacingMs: 10, ringMs: 10)
        p.pause()
        p.resume()
        p.outputDeviceUID = nil
        p.retire()
        check(drain(p), "the retired queue processed the later calls")
        expect(results.withLock { $0 },
               ["before retirement": [false], "after retirement": [false], "queued after retirement": [false]],
               "each original completion reported cancellation once")
        expect(p.audioCalls.withLock { $0 }, calls, "retirement prevented new audio work")
        expect(fired.withLock { $0 }, ["retired"], "one retirement report and no speech or fault callbacks")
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

    test("ordinary speech stall: recovery keeps the newest requests and immediately applies cuts") {
        let p = SpeechPlayer(pendingSpeechForTesting: false)
        let fresh = SpeechPlayer(pendingSpeechForTesting: false)
        let release = DispatchSemaphore(value: 0)
        p.blockQueueForTesting(until: release)
        fresh.blockQueueForTesting(until: release)
        defer {
            p.retire()
            fresh.retire()
            release.signal()
            release.signal()
            check(drain(p) && drain(fresh), "both speech queues drained")
        }
        for n in 1...12 { p.speak("request \(n)", interrupt: false) }
        expect(p.unheard.requests.map(\.text), (1...12).map { "request \($0)" }, "the live queue still holds the oldest requests")
        fresh.carryUnheard(from: p)
        expect(fresh.unheard.requests.map(\.text), (5...12).map { "request \($0)" }, "ordinary transfer keeps only the newest eight")
        p.speak("old reading")
        p.speak("new reading")
        p.speak("pointer", interrupt: false, source: "pointer")
        expect(p.unheard.requests.map(\.text), ["new reading", "pointer"], "an interrupt immediately replaces older requests")
        p.cancel(source: "pointer")
        expect(p.unheard.requests.map(\.text), ["new reading"], "cancelling one source preserves other requests")
        p.cancel()
        check(p.unheard.requests.isEmpty, "Stop clears ordinary pending requests while the queue is blocked")
    }
}
