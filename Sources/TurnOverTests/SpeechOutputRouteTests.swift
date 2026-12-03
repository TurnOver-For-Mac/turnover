// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import os
import TurnOverSpeech

func speechOutputRouteTests() {
    test("speech route: a change in channel count reaches recovery while the speech queue is blocked") {
        let notified = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let reason = OSAllocatedUnfairLock<String?>(initialState: nil)
        let player = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, outputChannelsForTesting: 2,
                                  onQueueStuck: { stall in
            reason.withLock { $0 = stall.outputChange }
            notified.signal()
            return true
        })
        player.blockQueueForTesting(until: release)
        defer { player.retire(); release.signal() }
        player.configurationChangedForTesting(device: 123, sampleRate: 48_000, channels: 1)
        check(notified.wait(timeout: .now() + 3) == .success, "the channel change reached the owner")
        expect(reason.withLock { $0 }, "the audio configuration changed")
        check(player.isAwaitingNewOutputForTesting, "speech waits for an engine using the new channel count")
    }

    test("speech route: unreadable HAL format keeps working speech and its pending completion") {
        let scheduled = DispatchSemaphore(value: 0)
        let callback = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let finished = DispatchSemaphore(value: 0)
        let player = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 10,
                                  playbackForTesting: .init(playBuffer: { played in
            callback.withLock { $0 = played }
            scheduled.signal()
        }), onQueueStuck: { _ in false })
        let release = DispatchSemaphore(value: 0)
        defer { player.retire(); release.signal() }
        player.externalRenderer = bufferRenderer()
        player.speak("keep reading", voice: "external:test", completion: { if $0 { finished.signal() } })
        guard scheduled.wait(timeout: .now() + 3) == .success else { return Harness.fail("no scheduled speech") }
        player.blockRouteForTesting(until: release)
        player.configurationChangedForTesting(device: 10, sampleRate: nil, channels: nil)
        callback.withLock { $0 }?()
        let drained = DispatchSemaphore(value: 0)
        player.afterQueueForTesting { drained.signal() }
        check(drained.wait(timeout: .now() + 3) == .success, "the queue received the buffer completion")
        expect(player.unheard.requests.map(\.text), ["keep reading"], "the notice held the acknowledgement")
        release.signal()
        check(finished.wait(timeout: .now() + 3) == .success, "the same player released the real completion")
        check(!player.isAwaitingNewOutputForTesting, "missing format properties alone never mute this player")
    }

    test("speech route: channel-discarded speech and tone survive a second switch during publication") {
        let scheduled = DispatchSemaphore(value: 0)
        let callbacks = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let oldNode: @Sendable (@escaping @Sendable () -> Void) -> Void = { played in
            callbacks.withLock { $0.append(played) }
            scheduled.signal()
        }
        let middleNode = OSAllocatedUnfairLock(initialState: 0)
        let lastNode = OSAllocatedUnfairLock<[String]>(initialState: [])
        let result = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let middleRoute = SpeechPlayer.OutputRoute(device: 12, sampleRate: 48_000, channels: 1)
        let finalRoute = SpeechPlayer.OutputRoute(device: 34, sampleRate: 48_000, channels: 1)
        let selected = OSAllocatedUnfairLock(initialState: middleRoute)
        let last = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 34,
                                selectedOutputForTesting: { selected.withLock { $0 } },
                                playbackForTesting: .init(scheduleTone: { lastNode.withLock { $0.append("tone") } },
                                                          playBuffer: { played in
            lastNode.withLock { $0.append("speech") }
            played()
        }))
        let middle = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 12,
                                  selectedOutputForTesting: { selected.withLock { $0 } },
                                  playbackForTesting: .init(scheduleTone: { middleNode.withLock { $0 += 1 } },
                                                            playBuffer: { _ in middleNode.withLock { $0 += 1 } }),
                                  onQueueStuck: { stall in
            stall.rebuild(make: { _ in last }, mayInstall: { true }, install: { fresh in
                fresh.carryUnheard(from: stall.player)
                stall.player.retire()
            })
        })
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 12, outputChannelsForTesting: 2,
                               playbackForTesting: .init(playBuffer: oldNode, playToneBuffer: oldNode),
                               onQueueStuck: { stall in
            stall.rebuild(make: { _ in middle }, mayInstall: { true }, install: { fresh in
                // Hardware moves after admission. The app has queued its replay and the HAL notice is late.
                selected.withLock { $0 = finalRoute }
                fresh.carryUnheard(from: stall.player)
                stall.player.retire()
            })
        })
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); old.retire(); middle.retire(); last.retire() }
        for player in [old, middle, last] { player.externalRenderer = bufferRenderer() }
        old.speak("surviving words", voice: "external:test", completion: { finished in result.withLock { $0.append(finished) } })
        old.playTone(frequency: 440, durationMs: 10)
        for _ in 0..<2 {
            guard scheduled.wait(timeout: .now() + 3) == .success else { return Harness.fail("the old node never scheduled both buffers") }
        }
        old.blockRouteForTesting(until: release)
        old.configurationChangedForTesting(device: 12, sampleRate: 48_000, channels: 1)
        for discarded in callbacks.withLock({ $0 }) { discarded() }
        let drained = DispatchSemaphore(value: 0)
        old.afterQueueForTesting { drained.signal() }
        check(drained.wait(timeout: .now() + 3) == .success, "the old speech queue handled both discarded buffers")
        expect(result.withLock { $0 }, [], "discarded speech did not complete")
        expect(old.heldTonesForTesting, 1, "the scheduled tone remains transferable")
        release.signal()
        let deadline = Date().addingTimeInterval(6)
        while (result.withLock { $0.isEmpty } || lastNode.withLock { $0.count < 2 }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        expect(middleNode.withLock { $0 }, 0, "publication never released replay on the intermediate output")
        expect(lastNode.withLock { $0.sorted() }, ["speech", "tone"], "the final output received each buffer once")
        expect(result.withLock { $0 }, [true], "only the final output finished the speech")
    }

    test("speech route: a replacement checks the actual binding against the final selection") {
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123)
        let selected = OSAllocatedUnfairLock(initialState: SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 2))
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, boundOutputForTesting: 456,
                                 outputChannelsForTesting: 2, selectedOutputForTesting: { selected.withLock { $0 } })
        check(!fresh.validateOutputForReplacement(of: old), "returning to the pre-start device leaves this candidate on the wrong device")
        check(!fresh.outputValidationIsCurrent(for: old), "a mismatched candidate cannot be installed")
        selected.withLock { $0 = SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 1) }
        check(!fresh.validateOutputForReplacement(of: old), "the right device with a changed format still needs rebuilding")
        selected.withLock { $0 = SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 2) }
        check(fresh.validateOutputForReplacement(of: old), "the actual binding and latest selection now agree")
        check(fresh.outputValidationIsCurrent(for: old), "a matching candidate can be installed")
    }

    test("speech route: held playback goes only to the engine validated after a second switch") {
        let finalRoute = SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        let wrong = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, boundOutputForTesting: 456,
                                 selectedOutputForTesting: { finalRoute })
        let tones = OSAllocatedUnfairLock(initialState: 0)
        let right = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, selectedOutputForTesting: { finalRoute },
                                 playbackForTesting: .init(scheduleTone: { tones.withLock { $0 += 1 } }))
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let published = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let releaseOld = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, onQueueStuck: { stall in
            stall.rebuild(make: { _ in
                attempts.withLock { count in
                    count += 1
                    return count == 1 ? wrong : right
                }
            }, mayInstall: { true }, install: { candidate in
                published.withLock { $0.append(candidate === right) }
                candidate.carryUnheard(from: stall.player)
            })
        })
        old.blockQueueForTesting(until: releaseOld)
        defer { old.retire(); releaseOld.signal(); right.retire() }
        old.playTone(frequency: 440, durationMs: 10)
        old.outputChangedForTesting(to: 456)
        let limit = Date().addingTimeInterval(6)
        while tones.withLock({ $0 == 0 }), Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        expect(published.withLock { $0 }, [true], "only the candidate on the final selection was published")
        expect(tones.withLock { $0 }, 1, "the held cue reached the final player's playback queue once")
        check(wrong.isRetiredPlayer, "the candidate on the intermediate device was discarded")
    }

    test("speech route: a second notice invalidates a replacement check before installation") {
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, onQueueStuck: { _ in false })
        defer { old.retire() }
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        })
        check(fresh.validateOutputForReplacement(of: old), "the candidate was checked off the installation path")
        fresh.configurationChangedForTesting(device: 123, sampleRate: 48_000)
        check(!fresh.outputValidationIsCurrent(for: old), "a notice queued between checking and installation requires revalidation")
        check(fresh.validateOutputForReplacement(of: old), "a settling notice can validate against the same route")
        old.outputDeviceUID = "new choice"
        check(!fresh.outputValidationIsCurrent(for: old), "a new selected device also requires revalidation")
    }

    test("speech route: a failed mixer mute holds replacement speech until the old node stops") {
        let stopEntered = DispatchSemaphore(value: 0)
        let releaseStop = DispatchSemaphore(value: 0)
        let rebuildRegistered = DispatchSemaphore(value: 0)
        let builderStarted = DispatchSemaphore(value: 0)
        let finished = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let heard = OSAllocatedUnfairLock<[String]>(initialState: [])
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        })
        fresh.externalRenderer = bufferRenderer(recording: heard)
        let old = SpeechPlayer(pendingSpeechForTesting: false, playbackForTesting: .init(silenceSpeech: { false }, stopSpeech: {
            stopEntered.signal()
            releaseStop.wait()
            return true
        }), onQueueStuck: { stall in
            let accepted = stall.rebuild(make: { _ in
                builderStarted.signal()
                return fresh
            }, mayInstall: { true }, install: { candidate in
                candidate.carryUnheard(from: stall.player)
                stall.player.retire()
            })
            if accepted { rebuildRegistered.signal() }
            return accepted
        })
        defer {
            releaseStop.signal()
            old.retire()
            fresh.retire()
        }
        old.outputChangedForTesting(to: 123)
        guard stopEntered.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the failed mixer mute did not start the node stop")
        }
        guard rebuildRegistered.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the watchdog did not register the rebuild while the node stop was blocked")
        }
        old.speak("Words to cancel", interrupt: false, voice: "external:test")
        old.cancel()
        old.speak("Words to keep", interrupt: false, voice: "external:test", completion: { result in
            finished.withLock { $0.append(result) }
        })
        check(builderStarted.wait(timeout: .now() + 0.25) == .timedOut, "the replacement could not start while old speech might still be playing")
        expect(old.unheard.requests.map(\.text), ["Words to keep"], "Stop discarded old requests while the driver was blocked")
        releaseStop.signal()
        let limit = Date().addingTimeInterval(5)
        while finished.withLock({ $0.isEmpty }), Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        expect(heard.withLock { $0 }, ["Words to keep"], "only the remaining speech rendered on the admitted replacement")
        expect(finished.withLock { $0 }, [true], "the surviving request completed exactly once")
    }

    test("speech route: replay skips a played sentence and resumes at the first unfinished sentence") {
        let scheduled = DispatchSemaphore(value: 0)
        let playback = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let oldRender = OSAllocatedUnfairLock<[String]>(initialState: [])
        let freshRender = OSAllocatedUnfairLock<[String]>(initialState: [])
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let finishes = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        })
        fresh.externalRenderer = bufferRenderer(recording: freshRender)
        let old = SpeechPlayer(pendingSpeechForTesting: false, playbackForTesting: .init(playBuffer: { played in
            playback.withLock { $0.append(played) }
            scheduled.signal()
        }), onQueueStuck: { stall in
            stall.rebuild(make: { _ in fresh }, mayInstall: { true }, install: { candidate in
                candidate.carryUnheard(from: stall.player)
                stall.player.retire()
            })
        })
        old.externalRenderer = bufferRenderer(recording: oldRender)
        defer { old.retire(); fresh.retire() }
        let paragraph = "First sentence finished. Second sentence remained."
        old.speak(paragraph, voice: "external:test", onStart: { starts.withLock { $0 += 1 } }, completion: { result in
            finishes.withLock { $0.append(result) }
        })
        guard scheduled.wait(timeout: .now() + 3) == .success,
              scheduled.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the two sentence buffers did not reach the old node")
        }
        expect(oldRender.withLock { $0.joined() }, paragraph, "the sentences preserved the original text")
        let played = playback.withLock { $0 }
        played[0]()
        let confirmed = DispatchSemaphore(value: 0)
        old.afterQueueForTesting { confirmed.signal() }
        guard confirmed.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the first sentence could not complete on the old queue")
        }
        expect(old.unheard.requests.map { $0.text.trimmingCharacters(in: .whitespaces) }, ["Second sentence remained."],
               "only the confirmed whole sentence became a replay checkpoint")
        expect(finishes.withLock { $0 }, [], "one played sentence did not complete the paragraph")
        old.outputChangedForTesting(to: 123)
        let changed = DispatchSemaphore(value: 0)
        old.afterRouteForTesting { changed.signal() }
        guard changed.wait(timeout: .now() + 3) == .success else { return Harness.fail("the route did not change") }
        played[1]()
        let limit = Date().addingTimeInterval(5)
        while finishes.withLock({ $0.isEmpty }), Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        expect(freshRender.withLock { $0.map { $0.trimmingCharacters(in: .whitespaces) } }, ["Second sentence remained."],
               "the late old-node callback could not skip the unfinished sentence")
        expect(starts.withLock { $0 }, 1, "the reading started once across both players")
        expect(finishes.withLock { $0 }, [true], "the paragraph completed once after the suffix played")
    }

    test("speech recovery: a heartbeat cannot revive an old player after replacement begins silencing it") {
        let start = Date()
        let watch = SpeechQueueWatch(now: start)
        let recovery = start.addingTimeInterval(5)
        guard let claim = watch.claim(at: recovery) else { return Harness.fail("no ordinary stall was claimed") }
        check(watch.beginBuilding(claim, requiredSpeech: { nil }), "the ordinary recovery builder started")
        check(watch.beginSilencing(for: claim), "a valid claim can silence the old audio after checking a candidate")
        check(!watch.heartbeat(at: recovery), "a late heartbeat cannot reactivate the silenced node")
        check(watch.holdingPlayback, "the old player holds playback for its replacement")
        check(!watch.awaitingNewOutput, "the ordinary stall retains its cause for wake grace")
        check(watch.isCurrent(claim), "the replacement can still install once it confirms silence")
    }

    test("speech route: a slow route read cannot validate after a newer notice") {
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123)
        let reading = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let validated = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, selectedOutputForTesting: {
            reading.signal()
            release.wait()
            return SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 1)
        })
        DispatchQueue.global().async {
            let result = fresh.validateOutputForReplacement(of: old)
            validated.withLock { $0 = result }
            done.signal()
        }
        check(reading.wait(timeout: .now() + 3) == .success, "the builder started reading the route")
        fresh.configurationChangedForTesting(device: 123, sampleRate: 48_000, channels: 2)
        release.signal()
        check(done.wait(timeout: .now() + 3) == .success, "the builder finished after the newer notice")
        expect(validated.withLock { $0 }, false, "the stale route read failed validation even though its result matched the starting route")
        check(!fresh.outputValidationIsCurrent(for: old), "the delayed candidate cannot be installed")
    }
}

func bufferRenderer(recording texts: OSAllocatedUnfairLock<[String]>? = nil) -> SpeechPlayer.ExternalRenderer {
    { text, _, _, deliver in
        texts?.withLock { $0.append(text) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128)!
        audio.frameLength = 128
        audio.floatChannelData?[0].update(repeating: 0, count: 128)
        deliver(audio)
        deliver(nil)
        return {}
    }
}
