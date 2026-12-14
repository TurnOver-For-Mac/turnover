// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func watchdogTests() {
    nonisolated func time(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    test("watchdog: a heartbeat before the trip or relaunch claim cancels the action") {
        let watch = WatchdogHeartbeat(now: time(0))
        var bypass = false
        func claim(_ seconds: TimeInterval) -> WatchdogHeartbeat.Action? {
            watch.claim(at: time(seconds), coexist: true) { bypass = true }
        }
        func beat(_ seconds: TimeInterval) -> Bool {
            watch.beat(at: time(seconds), recoveryBypass: { false }, setBypass: { bypass = $0 })
        }
        check(!beat(5), "no trip to recover from")
        expect(claim(5), nil)
        expect(claim(10), .trip(stuckFor: 5, sleeping: false))
        check(bypass, "the trip releases the keyboard")
        check(beat(31), "main recovered before the relaunch decision")
        expect(claim(31), nil)
        check(!bypass, "keys resume when readiness permits")
    }

    test("watchdog: a blocked diagnostic writer cannot hold a recovery claim") {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        WatchdogHeartbeat.diagnose {
            started.signal()
            _ = release.wait(timeout: .now() + 2)
        }
        check(started.wait(timeout: .now() + 1) == .success, "the diagnostic writer is blocked")
        let watch = WatchdogHeartbeat(now: time(0))
        var bypass = false
        expect(watch.claim(at: time(5), coexist: true) { bypass = true }, .trip(stuckFor: 5, sleeping: false))
        WatchdogHeartbeat.diagnose {}
        check(bypass, "the keys have been released")
        expect(watch.claim(at: time(27), coexist: true) {}, .relaunch(stuckFor: 27))
        expect(watch.claim(at: time(28), coexist: true) {}, nil)
    }

    test("watchdog: a continuing hang respects sleep and claims each recovery action once") {
        let watch = WatchdogHeartbeat(now: time(0))
        watch.active = true
        watch.noteAsleepOrLocked()
        func claim(_ seconds: TimeInterval) -> WatchdogHeartbeat.Action? {
            watch.claim(at: time(seconds), coexist: false) {}
        }
        expect(claim(5), .trip(stuckFor: 5, sleeping: true))
        expect(claim(26), .waitForWake)
        watch.noteAwake(at: time(27))
        expect(claim(56), .waitForWake)
        expect(claim(57), .restoreVoiceOver)
        expect(claim(58), .relaunch(stuckFor: 58))
        check(!watch.beat(at: time(59), recoveryBypass: { false }, setBypass: { _ in
            Harness.fail("a committed relaunch keeps the keys released")
        }), "a committed relaunch prevents recovery")
        expect(claim(60), nil)
    }

    test("watchdog: main and speech recovery can only claim one relaunch") {
        let mainFirst = WatchdogHeartbeat(now: time(0))
        expect(mainFirst.claim(at: time(5), coexist: true) {}, .trip(stuckFor: 5, sleeping: false))
        expect(mainFirst.claim(at: time(26), coexist: true) {}, .relaunch(stuckFor: 26))
        check(!mainFirst.claimSpeechRelaunch(), "speech recovery cannot launch a second copy")

        let speechFirst = WatchdogHeartbeat(now: time(0))
        expect(speechFirst.claim(at: time(5), coexist: true) {}, .trip(stuckFor: 5, sleeping: false))
        check(speechFirst.claimSpeechRelaunch(), "speech recovery can launch while the main watchdog waits")
        expect(speechFirst.claim(at: time(26), coexist: true) {}, nil)
        check(!speechFirst.claimSpeechRelaunch(), "a second speech recovery cannot launch a copy either")
    }

    test("watchdog: speech recovery during readiness check keeps the keys released") {
        let watch = WatchdogHeartbeat(now: time(0))
        expect(watch.claim(at: time(5), coexist: true) {}, .trip(stuckFor: 5, sleeping: false))
        var wroteBypass = false
        watch.beat(at: time(6), recoveryBypass: {
            check(watch.claimSpeechRelaunch(), "speech recovery claims the restart while readiness is checked")
            return false
        }, setBypass: { _ in wroteBypass = true })
        check(!wroteBypass, "an earlier heartbeat cannot take the keys back after the restart is committed")
    }

    test("watchdog: trip and recovery write bypass while holding the heartbeat lock") {
        let lock = NSLock()
        let watch = WatchdogHeartbeat(now: time(0), lock: lock)
        var bypassChanges: [Bool] = []
        @MainActor func writeBypass(_ value: Bool) {
            let acquired = lock.try()
            if acquired { lock.unlock() }
            check(!acquired, "the bypass write must be inside the heartbeat lock")
            bypassChanges.append(value)
        }
        @MainActor func claim(_ seconds: TimeInterval) -> WatchdogHeartbeat.Action? {
            watch.claim(at: time(seconds), coexist: true) { writeBypass(true) }
        }
        expect(claim(5), .trip(stuckFor: 5, sleeping: false))
        watch.beat(at: time(6), recoveryBypass: {
            expect(claim(11), .trip(stuckFor: 5, sleeping: false))
            return false
        }, setBypass: { writeBypass($0) })
        expect(bypassChanges, [true, true], "the later trip defeats a stale recovery")
        watch.beat(at: time(12), recoveryBypass: { true }, setBypass: { writeBypass($0) })
        expect(bypassChanges, [true, true, true], "recovery with an unready reader keeps the keys released")
        expect(claim(17), .trip(stuckFor: 5, sleeping: false))
        watch.beat(at: time(18), recoveryBypass: { false }, setBypass: { writeBypass($0) })
        expect(bypassChanges.last, false, "recovery with a ready reader takes the keys back")
    }

    test("watchdog: the startup deadline ignores completed starts and diagnoses the current unfinished step") {
        let startup = StartupProgress()
        expect(startup.stalledStep, "not started")
        startup.step = "accessibility"
        let deadlineStep = startup.stalledStep
        startup.step = "the voice"
        expect(startup.stalledStep, "the voice")
        startup.started = true
        expect(startup.stalledStep, nil, "completed startup needs no restart even if the step still has a label")
        expect(deadlineStep, "accessibility", "the deadline retains the label it used to make the decision")
    }

    test("watchdog: only stalls in the past five minutes count toward the startup restart limit") {
        expect(StartupProgress.recordStall(in: "100\ninvalid\n101\n250", at: 400), [101, 250, 400])
        expect(StartupProgress.recordStall(in: "", at: 400), [400])
    }
}
