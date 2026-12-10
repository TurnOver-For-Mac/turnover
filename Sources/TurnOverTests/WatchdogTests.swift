// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func watchdogTests() {
    func time(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    test("watchdog: a heartbeat before the trip or relaunch claim cancels the action") {
        var watch = WatchdogHeartbeat(now: time(0))
        check(!watch.beat(at: time(5)), "no trip to recover from")
        expect(watch.claim(at: time(5), active: true, coexist: true, sleeping: false), nil)
        expect(watch.claim(at: time(10), active: false, coexist: true, sleeping: false),
               .trip(stuckFor: 5, sleeping: false))
        check(watch.beat(at: time(31)), "main recovered before the relaunch decision")
        expect(watch.claim(at: time(31), active: false, coexist: true, sleeping: false), nil)
        check(!watch.isTripped, "keys may resume after the readiness check")
        expect(watch.claim(at: time(36), active: false, coexist: true, sleeping: false),
               .trip(stuckFor: 5, sleeping: false))
        check(watch.isTripped, "a new trip during the readiness check keeps keys released")
    }

    test("watchdog: a continuing hang respects sleep and claims each recovery action once") {
        var watch = WatchdogHeartbeat(now: time(0))
        expect(watch.claim(at: time(5), active: true, coexist: false, sleeping: true),
               .trip(stuckFor: 5, sleeping: true))
        expect(watch.claim(at: time(26), active: true, coexist: false, sleeping: true), .waitForWake)
        expect(watch.claim(at: time(27), active: true, coexist: false, sleeping: false), .restoreVoiceOver)
        expect(watch.claim(at: time(28), active: true, coexist: false, sleeping: false), .relaunch(stuckFor: 28))
        check(!watch.beat(at: time(29)), "a committed relaunch keeps the keys released")
        expect(watch.claim(at: time(30), active: true, coexist: false, sleeping: false), nil)
    }

    test("watchdog: the startup deadline keeps the step captured with its completion flag") {
        let saved = Core.startStep
        defer { Core.startStep = saved }
        Core.startStep = "accessibility"
        let deadline = Core.startupSnapshot
        Core.startStep = "the voice"
        expect(deadline.step, "accessibility")
        expect(deadline.started, Core.started)
        expect(Core.startupSnapshot.step, "the voice")
    }
}
