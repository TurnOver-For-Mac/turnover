// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import os
import TurnOverCore
import TurnOverSpeech

func speechOutputRouteTests() {
    test("speech route: a slow output lookup keeps healthy speech running without handback") {
        let route = SpeechPlayer.OutputRoute(device: 10, sampleRate: 48_000, channels: 1)
        let reading = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let scheduled = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let callback = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let handbacks = OSAllocatedUnfairLock(initialState: 0)
        let player = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 10, selectedOutputForTesting: {
            reading.signal()
            release.wait()
            return route
        }, playbackForTesting: .init(playBuffer: { played in
            callback.withLock { $0 = played }
            scheduled.signal()
        }), onQueueStuck: { _ in false })
        player.onOutputUnavailable = { source, failure in
            failures.withLock { $0 += 1 }
            DispatchQueue.main.async {
                SpeechOutputRecovery.receive(failure, from: source, isCurrent: SpeechPlayer.current === source,
                                             active: true, mode: .talk, waking: { false }) {
                    handbacks.withLock { $0 += 1 }
                }
            }
        }
        let previous = SpeechPlayer.current
        SpeechPlayer.current = player
        defer {
            SpeechPlayer.current = previous
            player.retire()
            release.signal()
        }
        player.externalRenderer = bufferRenderer()
        guard reading.wait(timeout: .now() + 3) == .success else { return Harness.fail("the selected-output read did not begin") }

        player.speak("keep reading", voice: "external:test", completion: { if $0 { finished.signal() } })
        guard scheduled.wait(timeout: .now() + 3) == .success else { return Harness.fail("the route read held the playable buffer") }
        check(player.outputFailureForTesting(at: SuspendingClock.now.advanced(by: .seconds(5))) == nil,
              "the ordinary handback decision ignores time spent checking a possibly healthy route")
        player.outputDeviceUID = "pins the current output"   // a new notice during the initial lookup
        let deadline = SuspendingClock.now.advanced(by: .milliseconds(4_500))
        while SuspendingClock.now < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        expect(player.unheard.requests.map(\.text), ["keep reading"], "speech stayed owed through the watchdog deadline")
        expect(failures.withLock { $0 }, 0, "the independent watchdog offered no handback for the slow lookup")
        expect(handbacks.withLock { $0 }, 0, "the production handback receiver did not start VoiceOver")
        callback.withLock { $0 }?()
        check(finished.wait(timeout: .now() + 3) == .success, "the same player finished before the route lookup returned")
        check(!player.isAwaitingNewOutputForTesting, "the slow lookup alone never starts a replacement")
    }

    test("speech route: unreadable format keeps the engine, a channel change reaches recovery") {
        let recovery = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let reason = OSAllocatedUnfairLock<String?>(initialState: nil)
        let player = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 10, outputChannelsForTesting: 2,
                                  onQueueStuck: { stall in
            reason.withLock { $0 = stall.outputChange }
            recovery.signal()
            return true
        })
        player.blockQueueForTesting(until: release)
        defer { player.retire(); release.signal() }

        player.configurationChangedForTesting(device: 10, sampleRate: nil, channels: nil)
        let checked = DispatchSemaphore(value: 0)
        player.afterRouteForTesting { checked.signal() }
        guard checked.wait(timeout: .now() + 3) == .success else { return Harness.fail("the route check did not complete") }
        check(!player.isAwaitingNewOutputForTesting, "missing format properties alone keep the running engine")

        player.configurationChangedForTesting(device: 10, sampleRate: 48_000, channels: 1)
        check(recovery.wait(timeout: .now() + 3) == .success, "the channel change reached recovery while speech was blocked")
        expect(reason.withLock { $0 }, "the audio configuration changed")
    }

    test("speech route: a second notice during publication prevents the middle player from submitting replay") {
        let middleRoute = SpeechPlayer.OutputRoute(device: 12, sampleRate: 48_000, channels: 1)
        let finalRoute = SpeechPlayer.OutputRoute(device: 34, sampleRate: 48_000, channels: 1)
        let selected = OSAllocatedUnfairLock(initialState: middleRoute)
        let submittedOnMiddle = OSAllocatedUnfairLock(initialState: 0)
        let submittedOnLast = OSAllocatedUnfairLock(initialState: 0)
        let completions = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let oldBuffer = DispatchSemaphore(value: 0)
        let last = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 34,
                                selectedOutputForTesting: { selected.withLock { $0 } },
                                playbackForTesting: .init(playBuffer: { played in
            submittedOnLast.withLock { $0 += 1 }
            played()
        }))
        let middle = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 12,
                                  selectedOutputForTesting: { selected.withLock { $0 } },
                                  playbackForTesting: .init(playBuffer: { _ in submittedOnMiddle.withLock { $0 += 1 } }),
                                  onQueueStuck: { stall in
            stall.rebuild(make: { _ in last }, mayInstall: { true }, install: { fresh in
                fresh.carryUnheard(from: stall.player)
                stall.player.retire()
            })
        })
        let releaseRoute = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 10,
                               playbackForTesting: .init(playBuffer: { _ in oldBuffer.signal() }),
                               onQueueStuck: { stall in
            stall.rebuild(make: { _ in middle }, mayInstall: { true }, install: { fresh in
                fresh.blockRouteForTesting(until: releaseRoute)
                selected.withLock { $0 = finalRoute }
                fresh.outputChangedForTesting(to: finalRoute.device)
                fresh.carryUnheard(from: stall.player)
                stall.player.retire()
            })
        })
        defer {
            releaseRoute.signal()
            old.retire()
            middle.retire()
            last.retire()
        }
        old.externalRenderer = bufferRenderer()
        last.externalRenderer = bufferRenderer()
        let renderMiddle = bufferRenderer()
        middle.externalRenderer = { [weak middle] text, voice, rate, deliver in
            let cancel = renderMiddle(text, voice, rate, deliver)
            middle?.afterQueueForTesting { releaseRoute.signal() }
            return cancel
        }
        old.speak("surviving words", voice: "external:test", completion: { finished in
            completions.withLock { $0.append(finished) }
        })
        guard oldBuffer.wait(timeout: .now() + 3) == .success else { return Harness.fail("no old speech buffer") }
        old.outputChangedForTesting(to: middleRoute.device)
        let deadline = Date().addingTimeInterval(6)
        while completions.withLock({ $0.isEmpty }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        expect(submittedOnMiddle.withLock { $0 }, 0, "a notice already superseded the intermediate output before its first submission")
        expect(submittedOnLast.withLock { $0 }, 1, "only the final output received replay")
        expect(completions.withLock { $0 }, [true], "the final output finished the original speech request once")
    }

    test("speech route: a notice received during first submission returns without waiting for the node") {
        let firstBuffer = DispatchSemaphore(value: 0)
        let finishSubmission = DispatchSemaphore(value: 0)
        let installed = OSAllocatedUnfairLock(initialState: false)
        let selected = OSAllocatedUnfairLock(initialState: SpeechPlayer.OutputRoute(device: 12, sampleRate: 48_000, channels: 1))
        let nextNotice = DispatchSemaphore(value: 0)
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 12,
                                 selectedOutputForTesting: { selected.withLock { $0 } },
                                 playbackForTesting: .init(playBuffer: { _ in
            firstBuffer.signal()
            finishSubmission.wait()
        }), onQueueStuck: { stall in
            if stall.outputChange != nil { nextNotice.signal() }
            return true
        })
        let oldRoute = SpeechPlayer.OutputRoute(device: 10, sampleRate: 48_000, channels: 1)
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 10,
                               selectedOutputForTesting: { oldRoute }, onQueueStuck: { stall in
            stall.rebuild(make: { _ in fresh }, mayInstall: { true }, install: { fresh in
                SpeechPlayer.current = fresh
                stall.player.retire()
                installed.withLock { $0 = true }
            })
        })
        let previous = SpeechPlayer.current
        SpeechPlayer.current = old
        defer {
            finishSubmission.signal()
            SpeechPlayer.current = previous
            old.retire()
            fresh.retire()
        }
        fresh.externalRenderer = bufferRenderer()
        old.outputChangedForTesting(to: 12)
        let deadline = Date().addingTimeInterval(5)
        while !installed.withLock({ $0 }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard installed.withLock({ $0 }) else { return Harness.fail("the replacement was never published") }
        fresh.speak("start on this output", voice: "external:test")
        guard firstBuffer.wait(timeout: .now() + 3) == .success else { return Harness.fail("no first submission on the new output") }
        selected.withLock { $0 = SpeechPlayer.OutputRoute(device: 34, sampleRate: 48_000, channels: 1) }
        // Bound the test even if a regression makes the main-thread write wait for the node.
        let unblock = DispatchWorkItem { finishSubmission.signal() }
        let start = ContinuousClock.now
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: unblock)
        fresh.outputDeviceUID = "new output"
        check(start.duration(to: .now) < .seconds(1), "the main-thread output choice returned while the node was still blocked")
        check(!fresh.isAwaitingNewOutputForTesting, "the notice did not overtake the in-flight node submission")
        finishSubmission.signal()
        unblock.cancel()
        check(nextNotice.wait(timeout: .now() + 3) == .success, "the queued notice reached recovery once the submission returned")
    }

    test("speech route: a replacement validates its actual binding against the latest choice") {
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123)
        let selected = OSAllocatedUnfairLock(initialState: SpeechPlayer.OutputRoute(device: 123, sampleRate: 48_000, channels: 2))
        let fresh = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 123, boundOutputForTesting: 456,
                                 outputChannelsForTesting: 2, selectedOutputForTesting: { selected.withLock { $0 } })
        defer { old.retire(); fresh.retire() }
        check(!fresh.validateOutputForReplacement(of: old), "the selected device matches the pre-start choice but differs from the actual binding")
        selected.withLock { $0 = SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 1) }
        check(!fresh.validateOutputForReplacement(of: old), "a changed channel count on the right device still needs rebuilding")

        selected.withLock { $0 = SpeechPlayer.OutputRoute(device: 456, sampleRate: 48_000, channels: 2) }
        check(fresh.validateOutputForReplacement(of: old), "the actual binding and latest selection now agree")
        fresh.configurationChangedForTesting(device: 456, sampleRate: 48_000, channels: 2)
        let checked = DispatchSemaphore(value: 0)
        fresh.afterRouteForTesting { checked.signal() }
        guard checked.wait(timeout: .now() + 3) == .success else { return Harness.fail("the intervening notice was never checked") }
        check(!fresh.outputValidationIsCurrent(for: old), "the notice invalidates the validation stamp before installation")
        check(fresh.validateOutputForReplacement(of: old), "the same route can be validated again")
        old.outputDeviceUID = "new choice"
        check(!fresh.outputValidationIsCurrent(for: old), "a changed device preference also invalidates the stamp")
    }

    test("speech route: a failed mixer mute holds replacement speech until the old node stops") {
        let oldBuffer = DispatchSemaphore(value: 0)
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
        }, playBuffer: { _ in oldBuffer.signal() }), onQueueStuck: { stall in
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
        old.externalRenderer = bufferRenderer()
        let words = "Old speech still on the node"
        old.speak(words, voice: "external:test", completion: { result in finished.withLock { $0.append(result) } })
        guard oldBuffer.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the old node did not get the initial speech")
        }
        old.outputChangedForTesting(to: 123)
        guard stopEntered.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the failed mixer mute did not start the node stop")
        }
        guard rebuildRegistered.wait(timeout: .now() + 3) == .success else {
            return Harness.fail("the watchdog did not register the rebuild while the node stop was blocked")
        }
        check(builderStarted.wait(timeout: .now() + 0.25) == .timedOut, "the replacement could not start while old speech might still be playing")
        if let failure = old.outputFailureForTesting(at: SuspendingClock.now.advanced(by: .seconds(5))) {
            var handedBack = false
            let accepted = SpeechOutputRecovery.receive(failure, from: old, isCurrent: true, active: true, mode: .talk, waking: { false }) {
                handedBack = true
            }
            check(!accepted && !handedBack, "VoiceOver did not start while the old buffer could still be audible")
        } else {
            Harness.fail("the replacement deadline did not offer a handback for outstanding speech")
        }
        releaseStop.signal()
        let limit = Date().addingTimeInterval(5)
        while finished.withLock({ $0.isEmpty }), Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        expect(heard.withLock { $0 }, [words], "the outstanding speech rendered on the admitted replacement")
        expect(finished.withLock { $0 }, [true], "the original request completed exactly once")
    }

    test("speech recovery: a heartbeat cannot revive an old player after replacement begins silencing it") {
        let start = Date()
        let watch = SpeechQueueWatch(now: start)
        let recovery = start.addingTimeInterval(5)
        guard let claim = watch.claim(at: recovery) else { return Harness.fail("no ordinary stall was claimed") }
        check(watch.beginBuilding(claim), "the ordinary recovery builder started")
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
        let checked = DispatchSemaphore(value: 0)
        fresh.afterRouteForTesting { checked.signal() }
        check(checked.wait(timeout: .now() + 3) == .success, "the later notice reached the route queue before the old lookup returned")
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
