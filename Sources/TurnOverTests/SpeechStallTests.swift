// SPDX-License-Identifier: GPL-3.0-or-later
// The render stall deadline (audit pass 1, finding 4, 4 Dec 2026): a voice that delivers some audio, then nothing and
// no finish, must not hold the speech behind it. Driven through the external-voice seam; tests are silent (AudioOutput).
import AVFoundation
import Foundation
import os
import TurnOverSpeech

func speechStallTests() {
    func silentBuffer() -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!, frameCapacity: 480)!
        b.frameLength = 480   // 20 ms of silence
        return b
    }
    func wait(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    test("speech stall: one buffer, then nothing and no finish, ends the render and the next utterance starts") {
        guard let player = try? SpeechPlayer(voice: "com.apple.voice.compact.en-GB.Daniel") else {
            print("     (skipped: no audio output to start a player on)"); return
        }
        player.setRenderStallLimitForTesting(0.3)
        let started = OSAllocatedUnfairLock<[String]>(initialState: [])
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        player.onOutputChange = { @Sendable l in lines.withLock { $0.append(l) } }
        let buffer = silentBuffer()
        nonisolated(unsafe) let one = buffer
        player.externalRenderer = { @Sendable text, _, _, deliver in
            started.withLock { $0.append(text) }
            if text == "stalls" { deliver(one) }   // one buffer, then never another and never the end (nil)
            return {}
        }
        player.speak("stalls", interrupt: false, voice: "external:test")
        player.speak("next", interrupt: false, voice: "external:test")
        wait(3) { started.withLock { $0.count } == 2 }
        expect(started.withLock { $0 }, ["stalls", "next"], "the waiting utterance is rendered once the stalled one is ended")
        let warned = lines.withLock { $0.filter { $0.contains("render stalled") } }
        expect(warned.count, 1, "one line says so")
        check(warned.first?.contains("1 buffer(s)") == true, "the line counts the buffers that came: \(warned)")
        player.cancel()
    }

    test("speech stall: a long utterance whose buffers keep coming is not cut") {
        guard let player = try? SpeechPlayer(voice: "com.apple.voice.compact.en-GB.Daniel") else {
            print("     (skipped: no audio output to start a player on)"); return
        }
        player.setRenderStallLimitForTesting(0.3)
        let started = OSAllocatedUnfairLock<[String]>(initialState: [])
        let ended = OSAllocatedUnfairLock<Bool>(initialState: false)
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        player.onOutputChange = { @Sendable l in lines.withLock { $0.append(l) } }
        let buffer = silentBuffer()
        nonisolated(unsafe) let one = buffer
        player.externalRenderer = { @Sendable text, _, _, deliver in
            started.withLock { $0.append(text) }
            guard text == "long" else { return {} }
            // A buffer every 0.15 s for 1.2 s, four times the limit in all, then the end.
            DispatchQueue.global().async {
                for _ in 0..<8 { deliver(one); Thread.sleep(forTimeInterval: 0.15) }
                ended.withLock { $0 = true }
                deliver(nil)
            }
            return {}
        }
        player.speak("long", interrupt: false, voice: "external:test")
        player.speak("next", interrupt: false, voice: "external:test")
        wait(3) { started.withLock { $0.count } == 2 }
        check(ended.withLock { $0 }, "the next utterance waited for the long one's end")
        expect(started.withLock { $0 }, ["long", "next"], "then it was rendered")
        expect(lines.withLock { $0.filter { $0.contains("render stalled") }.count }, 0, "no stall was reported")
        player.cancel()
    }

    test("speech stall: a paused player is not taken for a stall") {
        guard let player = try? SpeechPlayer(voice: "com.apple.voice.compact.en-GB.Daniel") else {
            print("     (skipped: no audio output to start a player on)"); return
        }
        player.setRenderStallLimitForTesting(0.2)
        let started = OSAllocatedUnfairLock<[String]>(initialState: [])
        let buffer = silentBuffer()
        nonisolated(unsafe) let one = buffer
        player.externalRenderer = { @Sendable text, _, _, deliver in
            started.withLock { $0.append(text) }
            if text == "paused" { deliver(one) }
            return {}
        }
        player.pause()
        player.speak("paused", interrupt: false, voice: "external:test")
        player.speak("next", interrupt: false, voice: "external:test")
        wait(0.8)
        expect(started.withLock { $0 }, ["paused"], "while paused, the render is left alone")
        player.resume()
        wait(3) { started.withLock { $0.count } == 2 }
        expect(started.withLock { $0 }, ["paused", "next"], "after resuming, the stall deadline applies again")
        player.cancel()
    }

    test("speech stall: a cancel as the deadline comes ends it once, and the cancelled speech is not said") {
        guard let player = try? SpeechPlayer(voice: "com.apple.voice.compact.en-GB.Daniel") else {
            print("     (skipped: no audio output to start a player on)"); return
        }
        player.setRenderStallLimitForTesting(0.3)
        let started = OSAllocatedUnfairLock<[String]>(initialState: [])
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        player.onOutputChange = { @Sendable l in lines.withLock { $0.append(l) } }
        let buffer = silentBuffer()
        nonisolated(unsafe) let one = buffer
        player.externalRenderer = { @Sendable text, _, _, deliver in
            started.withLock { $0.append(text) }
            if text == "stalls" { deliver(one) }
            return {}
        }
        player.speak("stalls", interrupt: false, voice: "external:test")
        player.speak("dropped", interrupt: false, voice: "external:test")
        wait(0.1) { started.withLock { $0.count } == 1 }
        // Both arrive while the speech queue is held, the cancel first: it runs first, then the deadline finds it done.
        let hold = DispatchSemaphore(value: 0)
        player.blockQueueForTesting(until: hold)
        player.cancel()
        wait(0.5)   // past the deadline, which now waits behind the cancel
        hold.signal()
        wait(0.5)
        expect(started.withLock { $0 }, ["stalls"], "the waiting utterance was dropped by the cancel, not started by the deadline")
        expect(lines.withLock { $0.filter { $0.contains("render stalled") }.count }, 0, "the cancel ended it, so no stall is reported")
    }
}
