// SPDX-License-Identifier: GPL-3.0-or-later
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
