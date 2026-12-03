// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os
import TurnOverSpeech

func speechQueueWatchTests() {
    let start = Date(timeIntervalSince1970: 1_000)

    test("speech recovery: a failed build offers handback immediately and keeps retrying after twenty seconds") {
        let now = ContinuousClock.now
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed", at: start), "the route starts recovery")
        guard let first = watch.claim(at: start) else { return Harness.fail("no route claim") }
        check(watch.beginBuilding(first, at: now), "one builder starts")
        watch.rejectBuild(first, because: .startFailed, at: now)
        guard let failure = watch.replacementFailure(at: now) else { return Harness.fail("no handback after failure") }
        expect(failure.stage, .replacement)
        check(failure.claim(), "VoiceOver can take the failure")
        let later = now.advanced(by: .seconds(60))
        guard let next = watch.claim(at: start.addingTimeInterval(60), uptime: later) else { return Harness.fail("no late retry") }
        check(watch.beginBuilding(next, at: later), "the same player can retry after twenty seconds")
        check(watch.replacementFailure(at: later) != nil, "handback stays available throughout retries")
    }

    test("speech recovery: a hung builder offers handback without expiring a slow usable replacement") {
        let now = ContinuousClock.now
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed", at: start), "the route starts recovery")
        guard let claim = watch.claim(at: start) else { return Harness.fail("no route claim") }
        check(watch.beginBuilding(claim, at: now), "one builder starts")
        watch.complete(claim, accepted: true)
        check(watch.replacementFailure(at: now) == nil, "a prompt start gets time")
        let later = now.advanced(by: .seconds(60))
        check(watch.claim(at: start.addingTimeInterval(60), uptime: later) == nil, "a blocked build cannot spawn more threads")
        guard let failure = watch.replacementFailure(at: later) else { return Harness.fail("no independent handback") }
        check(watch.takeReplacement(for: claim), "a slow valid engine can still install")
        check(!failure.claim(), "install invalidated a handback still waiting on main")
    }

    test("speech recovery: a switch during startup retries the final route within the original handback deadline") {
        let now = ContinuousClock.now
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed", at: start), "the route starts recovery")
        guard let first = watch.claim(at: start) else { return Harness.fail("no route claim") }
        check(watch.beginBuilding(first, at: now), "the first engine starts")
        watch.rejectBuild(first, because: .routeChanged, at: now)
        check(watch.replacementFailure(at: now) == nil, "a quick second switch leaves reading with TurnOver")
        guard let next = watch.claim(at: start) else { return Harness.fail("no retry for the final route") }
        check(watch.beginBuilding(next, at: now.advanced(by: .seconds(2))), "the new route can start")
        check(watch.replacementFailure(at: now.advanced(by: .seconds(3))) != nil, "a succession of stale builds cannot extend silence")
    }

    test("speech recovery: the owner receives handback while both its speech queue and builder are blocked") {
        let offered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let releaseBuilder = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, onQueueStuck: { stall in
            stall.rebuild(make: { _ in
                starts.withLock { $0 += 1 }
                releaseBuilder.wait()
                throw SpeechPlayer.Error.noOutputFormat
            }, mayInstall: { false }, install: { _ in Harness.fail("a blocked builder installed") })
        })
        old.onOutputUnavailable = { _, failure in
            if failure.stage == .replacement, failure.claim() { offered.signal() }
        }
        old.blockQueueForTesting(until: release)
        defer { old.retire(); release.signal(); releaseBuilder.signal() }
        old.outputChangedForTesting(to: 123)
        check(offered.wait(timeout: .now() + 8) == .success, "the independent watch delivered the VoiceOver handback")
        expect(starts.withLock { $0 }, 1, "there was only one blocked builder")
    }

    test("speech recovery: a builder error reaches the handback owner with the old speech queue blocked") {
        let offered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, onQueueStuck: { stall in
            stall.rebuild(make: { _ in throw SpeechPlayer.Error.noOutputFormat },
                          mayInstall: { true }, install: { _ in Harness.fail("a failed builder installed") })
        })
        old.blockQueueForTesting(until: release)
        defer { old.retire(); release.signal() }
        old.onOutputUnavailable = { _, failure in
            if failure.stage == .replacement, failure.claim() { offered.signal() }
        }
        old.outputChangedForTesting(to: 123)
        check(offered.wait(timeout: .now() + 2) == .success, "the build error offered handback before the slow-build deadline")
    }

    test("output change: the last selected device is checked after the burst without another notice") {
        let budget = OutputReplacementBudget(quietPeriod: 0.15)
        let checked = DispatchSemaphore(value: 0)
        let selected = OSAllocatedUnfairLock(initialState: SpeechPlayer.OutputRoute(device: 1, sampleRate: 48_000, channels: 1))
        let reason = OSAllocatedUnfairLock<String?>(initialState: nil)
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 1,
                               selectedOutputForTesting: { selected.withLock { $0 } }, budgetForTesting: budget,
                               onQueueStuck: { stall in
            reason.withLock { $0 = stall.outputChange }
            checked.signal()
            return true
        })
        let previous = SpeechPlayer.current
        SpeechPlayer.current = old
        defer { SpeechPlayer.current = previous; old.retire() }
        let started = DispatchSemaphore(value: 0)
        old.afterRouteForTesting { started.signal() }
        guard started.wait(timeout: .now() + 3) == .success else { return Harness.fail("no initial route check") }
        for _ in 0..<4 { _ = budget.request() }
        old.outputChangedForTesting(to: 2)
        old.outputChangedForTesting(to: 3)
        selected.withLock { $0 = SpeechPlayer.OutputRoute(device: 4, sampleRate: 48_000, channels: 1) }
        check(checked.wait(timeout: .now() + 3) == .success, "the quiet period itself triggered recovery")
        expect(reason.withLock { $0 }, "the output device changed to 4", "the timer read the final route")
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
        check(!watch.isCurrent(ordinary), "the ordinary builder lost its claim")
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
        check(!watch.takeReplacement(for: first), "the late replacement lost the claim")
        guard let second = watch.claim(at: start.addingTimeInterval(13)) else { return Harness.fail("no second stall") }
        check(watch.takeReplacement(for: second), "the fresh player claimed this stall")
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
