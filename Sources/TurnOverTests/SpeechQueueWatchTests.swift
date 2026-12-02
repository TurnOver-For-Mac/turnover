// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os
import TurnOverSpeech

func speechQueueWatchTests() {
    let start = Date(timeIntervalSince1970: 1_000)

    test("speech recovery: a failed output replacement retries while Bluetooth settles") {
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed", at: start), "the route starts recovery")
        guard let first = watch.claim(at: start) else { return Harness.fail("no initial attempt") }
        let attempt = SpeechRecoveryAttempt<Bool>()
        attempt.expire()   // No fresh engine was offered before the watchdog's deadline.
        check(watch.takeReplacement(for: first, from: attempt) == nil, "the failed attempt installed nothing")
        let retry = first.shouldRetryReplacement(at: start.addingTimeInterval(3))
        check(retry, "a failed output replacement defers instead of relaunching")
        watch.complete(first, accepted: !retry)
        guard let next = watch.claim(at: start.addingTimeInterval(5)) else { return Harness.fail("the next poll did not retry") }
        check(next.shouldRetryReplacement(at: start.addingTimeInterval(19)), "the grace belongs to the original notice")
        check(!next.shouldRetryReplacement(at: start.addingTimeInterval(20)), "a prolonged failure can relaunch")
        let ordinary = SpeechQueueWatch(now: start).claim(at: start.addingTimeInterval(5))
        expect(ordinary?.shouldRetryReplacement(at: start.addingTimeInterval(8)), false, "an ordinary stall keeps its existing deadline")
    }

    test("output change: replacement back-off and burst cap carry across players") {
        let budget = OutputReplacementBudget()
        let now = ContinuousClock.now
        expect(budget.request(at: now), .allow(notBefore: nil))
        budget.installed(at: now)
        let soon = now.advanced(by: .milliseconds(250)), next = now.advanced(by: .seconds(1))
        expect(budget.request(at: soon), .allow(notBefore: next))
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("another route", at: start, notBefore: next), "speech is held immediately")
        check(watch.claim(at: start, uptime: soon) == nil, "the new builder must wait a second from installation")
        check(watch.claim(at: start, uptime: next) != nil, "the replacement can start after the back-off")
        expect(budget.request(at: now.advanced(by: .seconds(3))), .allow(notBefore: nil))
        expect(budget.request(at: now.advanced(by: .seconds(4))), .allow(notBefore: nil))
        expect(budget.request(at: now.advanced(by: .seconds(5))), .capReached)
        expect(budget.request(at: now.advanced(by: .seconds(6))), .suppressed)
        expect(budget.request(at: now.advanced(by: .seconds(26))), .allow(notBefore: nil), "a quiet interval restores the budget")
    }

    test("speech recovery: an output change requests one replacement without waiting for a stall") {
        let watch = SpeechQueueWatch(now: start)
        check(!watch.awaitingNewOutput, "a healthy player has no output change pending")
        let changedAt = start.addingTimeInterval(1)
        check(watch.outputChanged("device changed", at: changedAt), "the first notice starts recovery")
        check(watch.awaitingNewOutput, "playback should hold for the new output")
        guard let first = watch.claim(at: changedAt) else { return Harness.fail("the change did not produce an immediate claim") }
        expect(first.seconds, 0)
        expect(first.outputChange, "device changed")
        check(!watch.heartbeat(at: changedAt), "a responsive queue cannot cancel the route recovery")
        check(!watch.outputChanged("configuration changed", at: changedAt), "a related notice cannot start a second recovery")
        check(!watch.outputChanged("device changed again", at: changedAt), "a second route still uses the replacement already requested")
        check(watch.claim(at: changedAt) == nil, "the owner already has the claim")
        check(watch.isCurrent(first), "the original request remains current")
        watch.complete(first, accepted: false)
        guard let retry = watch.claim(at: changedAt) else { return Harness.fail("a deferred route request could not retry") }
        expect(retry.outputChange, first.outputChange)
        watch.complete(retry, accepted: true)
        check(!watch.heartbeat(at: start.addingTimeInterval(8)), "the old player still holds once recovery is accepted")
        check(watch.claim(at: start.addingTimeInterval(20)) == nil, "later polls cannot repeat an accepted route change")
    }

    test("speech recovery: an output change supersedes an ordinary replacement still being built") {
        let watch = SpeechQueueWatch(now: start)
        let changedAt = start.addingTimeInterval(5)
        guard let ordinary = watch.claim(at: changedAt) else { return Harness.fail("no ordinary stall") }
        check(watch.outputChanged("device changed", at: changedAt), "the route starts its own recovery")
        check(!watch.isCurrent(ordinary), "the ordinary watchdog deadline can no longer trigger a relaunch")
        expect(watch.claim(at: changedAt)?.outputChange, "device changed")
    }

    test("speech recovery: a deferred stall retries after grace and stops once accepted") {
        let watch = SpeechQueueWatch(now: start)
        check(watch.claim(at: start.addingTimeInterval(4)) == nil, "four seconds is not yet a stall")
        var attempts = 0
        for second in [6.0, 8.0, 10.0] {
            guard let stall = watch.claim(at: start.addingTimeInterval(second)) else { return Harness.fail("deferred stall was lost") }
            attempts += 1
            check(watch.isCurrent(stall), "the current request can be used for recovery")
            expect(stall.seconds, second)
            // The same decision the app returns during sleep/wake grace: leave the claim available to retry.
            watch.complete(stall, accepted: second == 10)
        }
        expect(attempts, 3)
        check(watch.claim(at: start.addingTimeInterval(12)) == nil, "accepted recovery is not repeated")
    }

    test("speech recovery: a claimed stall cannot start overlapping recovery") {
        let watch = SpeechQueueWatch(now: start)
        guard let stall = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        check(watch.claim(at: start.addingTimeInterval(8)) == nil, "only one recovery can own a heartbeat generation")
        watch.complete(stall, accepted: false)
        check(watch.claim(at: start.addingTimeInterval(10)) != nil, "deferring releases the claim")
    }

    test("speech recovery: resumed speech invalidates the outstanding recovery request") {
        let watch = SpeechQueueWatch(now: start)
        guard let old = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        watch.heartbeat(at: start.addingTimeInterval(7))
        check(!watch.isCurrent(old), "a resumed queue rejects the old replacement")
        watch.complete(old, accepted: true)
        check(watch.claim(at: start.addingTimeInterval(10)) == nil, "a recent heartbeat is healthy")
        guard let next = watch.claim(at: start.addingTimeInterval(13)) else { return Harness.fail("a later stall was suppressed by the old completion") }
        check(watch.isCurrent(next), "a new stall can recover independently")
        expect(next.seconds, 6)
    }

    test("speech recovery: an obsolete completion cannot acknowledge a newer retry") {
        let watch = SpeechQueueWatch(now: start)
        guard let old = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        watch.complete(old, accepted: false)
        guard let next = watch.claim(at: start.addingTimeInterval(8)) else { return Harness.fail("no retry") }
        check(!watch.isCurrent(old), "a deferred claim expires even without a heartbeat")
        watch.complete(old, accepted: true)
        check(watch.isCurrent(next), "the newer request still owns recovery")
        watch.complete(next, accepted: false)
        check(watch.claim(at: start.addingTimeInterval(10)) != nil, "the obsolete acknowledgement did not consume the stall")
    }

    test("speech recovery: a late output probe and a fresh player cannot both release speech") {
        let watch = SpeechQueueWatch(now: start)
        guard let first = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        check(watch.heartbeat(at: start.addingTimeInterval(7)), "the original player resumed")
        let attempt = SpeechRecoveryAttempt<Bool>()
        check(attempt.offer(true), "a replacement is available")
        check(watch.takeReplacement(for: first, from: attempt) == nil, "the late replacement lost the claim")
        guard let second = watch.claim(at: start.addingTimeInterval(13)) else { return Harness.fail("no second stall") }
        check(watch.takeReplacement(for: second, from: SpeechRecoveryAttempt<Bool>()) == nil, "an absent candidate leaves the claim intact")
        expect(watch.takeReplacement(for: second, from: attempt), true, "the fresh player claimed this stall")
        check(!watch.heartbeat(at: start.addingTimeInterval(14)), "the original player cannot release held speech now")
    }

    test("speech recovery: a replaced player cannot retry or accept a late replacement") {
        let watch = SpeechQueueWatch(now: start)
        guard let stall = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        watch.retire()
        check(watch.isRetired, "replacement retires the old watcher")
        check(!watch.isCurrent(stall), "late results from the old player are obsolete")
        watch.complete(stall, accepted: false)
        watch.heartbeat(at: start.addingTimeInterval(7))
        check(watch.claim(at: start.addingTimeInterval(20)) == nil, "neither completion nor an old queued heartbeat rearms a retired player")
    }

    test("speech recovery: a fresh heartbeat rearms recovery after an accepted stall") {
        let watch = SpeechQueueWatch(now: start)
        guard let first = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        watch.complete(first, accepted: true)
        watch.heartbeat(at: start.addingTimeInterval(9))
        guard let next = watch.claim(at: start.addingTimeInterval(15)) else { return Harness.fail("a different stall was lost") }
        watch.complete(first, accepted: false)
        check(watch.isCurrent(next), "the first stall cannot release the second claim")
    }

    test("speech recovery: a stalled request keeps a consistent operation snapshot") {
        let watch = SpeechQueueWatch(now: start)
        watch.noteDoing("engine start")
        guard let stall = watch.claim(at: start.addingTimeInterval(6)) else { return Harness.fail("no initial stall") }
        watch.noteDoing("node play")
        expect(stall.doing, "engine start", "the diagnostic belongs to the operation observed at the claim")
        watch.complete(stall, accepted: false)
        expect(watch.claim(at: start.addingTimeInterval(8))?.doing, "node play")
    }

    test("speech recovery: concurrent polls give only one caller the recovery claim") {
        let watch = SpeechQueueWatch(now: start)
        let claimed = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            if watch.claim(at: start.addingTimeInterval(6)) != nil { claimed.withLock { $0 += 1 } }
        }
        expect(claimed.withLock { $0 }, 1)
    }
}
