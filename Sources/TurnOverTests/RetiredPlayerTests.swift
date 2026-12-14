// SPDX-License-Identifier: GPL-3.0-or-later
// A speech player the watchdog has replaced is retired (22 Nov 2026): kept alive, shut down, and inert afterwards.
// Tests run with AudioOutput.muted, so nothing is played; a real player is made only to hold the queue and flags.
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

    test("output warm-up: speech asked while a new device comes up is held, then said, and never touches the player") {
        guard let p = makePlayer() else { return }
        check(drain(p), "the player started")
        let results = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
        func speak(_ name: String, interrupt: Bool = true, source: String? = nil) {
            p.speak(name, interrupt: interrupt, source: source, completion: { @Sendable f in results.withLock { $0[name] = f } })
        }
        p.beginOutputWarmupForTesting()
        let calls = p.audioCalls.withLock { $0 }
        speak("a"); speak("b", interrupt: false)
        p.pause(); p.resume()
        check(drain(p), "the queue drained while holding")
        expect(p.audioCalls.withLock { $0 }, calls, "no node play or engine start while the output comes up")
        expect(results.withLock { $0 }.count, 0, "held, not dropped")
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
        p.endOutputWarmupForTesting()
        check(drain(p), "the queue drained after the release")
        check(p.audioCalls.withLock { $0 } > calls, "the held speech went to the player once the output played")
        // Retired, so kept alive for good: the released speech started a synthesizer write, and a player freed while
        // its synthesizer still writes crashes TextToSpeech on main later (objc_retain; issue 350, and 30 Nov 2026 here).
        p.retire()
    }

    test("output warm-up: full cancel clears earlier pause and speech, and the next phrase begins once") {
        guard let p = makePlayer() else { return }
        defer { p.retire() }
        check(drain(p), "the player started")
        let completions = OSAllocatedUnfairLock<[String: [Bool]]>(initialState: [:])
        let starts = OSAllocatedUnfairLock<[String]>(initialState: [])
        p.externalRenderer = { text, _, _, _ in
            starts.withLock { $0.append(text) }
            return {}
        }
        func speak(_ label: String, interrupt: Bool = true) {
            p.speak(label, interrupt: interrupt, voice: "external:test", completion: { finished in
                completions.withLock { $0[label, default: []].append(finished) }
            })
        }

        p.beginOutputWarmupForTesting()
        p.pause()
        speak("first")
        speak("second")
        speak("third")
        p.cancel()
        speak("next", interrupt: false)
        check(drain(p), "the queue drained while requests were held")
        expect(starts.withLock { $0 }, [])
        expect(completions.withLock { $0 }, ["first": [false], "second": [false], "third": [false]])
        p.endOutputWarmupForTesting()
        check(drain(p), "the warm-up released")
        check(!p.isPaused, "the canceled pause never took effect")
        expect(starts.withLock { $0 }, ["next"], "the first phrase after cancel started once")
    }

    test("output warm-up: resume runs in order and retirement completes a waiting phrase once") {
        guard let p = makePlayer() else { return }
        check(drain(p), "the player started")
        p.beginOutputWarmupForTesting()
        p.pause()
        p.resume()
        p.endOutputWarmupForTesting()
        check(drain(p), "the warm-up released")
        check(!p.isPaused, "the held pause had a matching resume")

        let completions = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        p.beginOutputWarmupForTesting()
        p.speak("retire while waiting", completion: { finished in completions.withLock { $0.append(finished) } })
        check(drain(p), "the phrase is held")
        let calls = p.audioCalls.withLock { $0 }
        p.retire()
        p.endOutputWarmupForTesting()
        check(drain(p), "retirement drained the queue")
        expect(completions.withLock { $0 }, [false])
        expect(p.audioCalls.withLock { $0 }, calls)
    }

    test("output routing: rejected and unverified choices preserve the previous route and can be retried") {
        var active: UInt32 = 10
        var deviceConnected = false
        var acceptsSelection = true
        var attempts: [UInt32] = []
        func attempt(_ device: UInt32) -> Bool {
            attempts.append(device)
            guard device != 20 || deviceConnected else { return false }
            if device != 20 || acceptsSelection { active = device }
            return active == device
        }

        var applied = SpeechPlayer.applyOutputRoute(20, previous: active, attempt: attempt)
        expect(applied, 10, "an unplugged device keeps the previous output")
        deviceConnected = true
        acceptsSelection = false
        applied = SpeechPlayer.applyOutputRoute(20, previous: applied, attempt: attempt)
        expect(applied, 10, "a reconnected device that rejects selection is never recorded as applied")
        acceptsSelection = true
        applied = SpeechPlayer.applyOutputRoute(20, previous: applied, attempt: attempt)
        expect(applied, 20, "the same request succeeds once the device accepts it")
        expect(attempts, [20, 10, 20, 10, 20])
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
}
