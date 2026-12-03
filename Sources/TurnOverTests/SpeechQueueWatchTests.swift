// SPDX-License-Identifier: GPL-3.0-or-later
import AXFixtures
import Foundation
import os
import TurnOverCore
import TurnOverAX
import TurnOverSpeech

func speechQueueWatchTests() {
    let start = Date(timeIntervalSince1970: 1_000)

    test("speech recovery: failed builds keep retrying without giving owed words a new deadline") {
        let health = SpeechOutputHealth()
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed", at: start), "even idle output needs rebuilding")
        guard let first = watch.claim(at: start), watch.beginBuilding(first) else {
            return Harness.fail("no first build")
        }
        watch.rejectBuild(first)

        let lateRetry = start.addingTimeInterval(60)
        let firstWord = SuspendingClock.now
        check(health.failure(at: firstWord, replacement: watch.replacement) == nil, "idle output cannot hand back")
        guard let second = watch.claim(at: lateRetry), watch.beginBuilding(second) else {
            return Harness.fail("no late retry")
        }
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: firstWord)
        check(health.failure(at: firstWord, replacement: watch.replacement) == nil, "an old build has not made new words overdue")
        watch.rejectBuild(second)
        guard let final = watch.claim(at: lateRetry.addingTimeInterval(2)), watch.beginBuilding(final) else {
            return Harness.fail("no retry for the final route")
        }
        let due = firstWord.advanced(by: .seconds(4))
        expect(health.failure(at: due, replacement: watch.replacement)?.stage, .replacement,
               "retrying does not move the deadline for unheard words")
    }

    test("speech recovery: a hung builder does not expire a slow usable replacement") {
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed", at: start), "the route starts recovery")
        guard let claim = watch.claim(at: start) else { return Harness.fail("no route claim") }
        check(watch.beginBuilding(claim), "one builder starts")
        watch.complete(claim, accepted: true)
        check(watch.claim(at: start.addingTimeInterval(60)) == nil, "a blocked build cannot spawn more threads")
        check(watch.takeReplacement(for: claim), "a slow valid engine can still install")
    }

    func withBlockedSpeech(_ body: (SpeechPlayer) -> Void) {
        let release = DispatchSemaphore(value: 0)
        let releaseBuilder = DispatchSemaphore(value: 0)
        let building = DispatchSemaphore(value: 0)
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 1, selectedOutputForTesting: {
            SpeechPlayer.OutputRoute(device: 1, sampleRate: 48_000, channels: 1)
        }, onQueueStuck: { stall in
            stall.rebuild(make: { _ in
                building.signal()
                releaseBuilder.wait()
                throw SpeechPlayer.Error.noOutputFormat
            }, mayInstall: { false }, install: { _ in Harness.fail("a blocked builder installed") })
        })
        let savedPlayer = Speech.player, savedMode = Speech.mode
        let savedVoiceOver = Speech.voiceOverEnabledForOutput
        let savedEnqueue = Speech.enqueueTestDriver, savedOutput = Speech.outputTestDriver
        Speech.player = old
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { false }
        Speech.enqueueTestDriver = nil
        Speech.outputTestDriver = nil
        old.blockQueueForTesting(until: release)
        defer {
            Speech.player = savedPlayer
            Speech.mode = savedMode
            Speech.voiceOverEnabledForOutput = savedVoiceOver
            Speech.enqueueTestDriver = savedEnqueue
            Speech.outputTestDriver = savedOutput
            old.retire()
            release.signal()
            releaseBuilder.signal()
        }
        old.outputChangedForTesting(to: 123)
        guard building.wait(timeout: .now() + 2) == .success else {
            return Harness.fail("a confirmed change did not start the builder")
        }
        body(old)
    }

    @discardableResult
    func receive(_ failure: SpeechOutputFailure, from old: SpeechPlayer, mode: SpeechMode? = nil,
                 handBack: () -> Void) -> Bool {
        SpeechOutputRecovery.receive(failure, from: old, isCurrent: Speech.player === old, active: true,
                                     mode: mode ?? Speech.mode, waking: { false }, handBack: handBack)
    }

    test("speech recovery: the independent watch hands back during held navigation with a stuck builder") {
        withBlockedSpeech { old in
            let delivered = OSAllocatedUnfairLock<(failure: SpeechOutputFailure, at: SuspendingClock.Instant)?>(initialState: nil)
            old.onOutputUnavailable = { _, failure in
                delivered.withLock {
                    if $0 == nil { $0 = (failure, .now) }
                }
            }
            let savedDemand = Speech.demandedUntil
            Speech.mode = .onDemand

            AXReplay.load(.init(app: "Navigation sample", bundle: "test.turnover.speech-recovery",
                                recorded: "synthetic", root: 1, application: 0, focus: 1, nodes: [
                .init(id: 0, attrs: ["AXRole": .string("AXApplication")]),
                .init(id: 1, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0)])
            ]))
            let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedDocument = API.focusTreeInterceptor
            let savedPass = InputManager.passNextKey, savedHelp = InputManager.isInputHelpActive, savedCapture = InputManager.captureNext
            InputManager.passNextKey = false
            InputManager.isInputHelpActive = false
            InputManager.captureNext = nil
            let focus = TurnOverObject(element: AXReplay.element(1))
            var line = 0
            var firstRequest: SuspendingClock.Instant?
            var postedFailure: SpeechOutputFailure?
            focus.script("readLineForSpeechRecovery", "Read the next sample line", gestures: ["kb:downArrow"]) { _ in
                line += 1
                Speech.cancel()
                if let postedFailure {
                    check(!receive(postedFailure, from: old) {}, "there are no words owed between cancelling and speaking")
                }
                if firstRequest == nil { firstRequest = .now }
                Speech.speakOnly("Public sample line \(line)")
            }
            API.setFocusObject(focus, ancestors: [])
            defer {
                Speech.demandedUntil = savedDemand
                API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedDocument)
                InputManager.passNextKey = savedPass
                InputManager.isInputHelpActive = savedHelp
                InputManager.captureNext = savedCapture
                AXReplay.unload()
            }

            @MainActor func press(repeating: Bool) {
                let down = KeyboardGesture(keyCode: 125, modifiers: [], characters: "\u{F701}", timestamp: 0,
                                           isRepeat: repeating, flags: [])
                check(InputManager.handleKeyDown(down), "the key runs the focused object's script")
                RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            }
            press(repeating: false)
            guard let firstRequest else { return Harness.fail("the first navigation script did not run") }
            let limit = firstRequest.advanced(by: .seconds(7))
            while SuspendingClock.now < limit, delivered.withLock({ $0 == nil }) {
                press(repeating: true)
            }
            guard let delivery = delivered.withLock({ $0 }) else {
                return Harness.fail("the independent watch did not deliver during repeat navigation")
            }
            check(line > 1, "the watch delivered while navigation was repeating")
            let elapsed = firstRequest.duration(to: delivery.at)
            check(elapsed >= .seconds(4) && elapsed <= .seconds(7), "the watch used the first request's deadline")
            expect(delivery.failure.stage, .replacement)

            postedFailure = delivery.failure
            let lineAtDelivery = line
            press(repeating: true)
            expect(line, lineAtDelivery + 1, "navigation kept running after the failure was posted")
            expect(old.unheard.requests.map(\.text), ["Public sample line \(line)"], "each key replaces the previous words")
            check(!receive(delivery.failure, from: old, mode: .off) {}, "speech mode off declines the posted failure")
            check(receive(delivery.failure, from: old) {}, "on-demand speech can hand back once words are owed again")
        }
    }

    test("speech recovery: Stop withdraws a builder failure already delivered to the reader") {
        withBlockedSpeech { old in
            Speech.speakOnly("The first request")
            let deadline = SuspendingClock.now.advanced(by: .seconds(4))
            guard let failure = old.outputFailureForTesting(at: deadline) else {
                return Harness.fail("the blocked builder did not offer handback")
            }
            @MainActor func rejectPostedFailure() {
                check(!receive(failure, from: old) {}, "the posted failure cannot hand back after Stop")
            }
            Speech.cancel(explicit: true)
            rejectPostedFailure()
            check(old.outputFailureForTesting(at: deadline) == nil, "Stop leaves no speech owed")
            Speech.speakOnly("A new request")
            rejectPostedFailure()
            check(old.outputFailureForTesting(at: deadline) == nil, "the new words have a fresh deadline after Stop")
        }
    }

    test("speech recovery: wake grace uses the original ordinary stall") {
        let now = SuspendingClock.now
        let watch = SpeechQueueWatch(now: start)
        guard let stall = watch.claim(at: start.addingTimeInterval(6)), watch.beginBuilding(stall) else {
            return Harness.fail("no ordinary stall")
        }
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: now)
        guard let failure = health.failure(at: now.advanced(by: .seconds(4)), replacement: watch.replacement),
              let replacement = failure.replacement else { return Harness.fail("no wake context") }
        expect(replacement, stall.replacement)
        expect(replacement.began, start)
        check(!replacement.outputChanged, "an ordinary stall stays ordinary")
        let wake = start.addingTimeInterval(60), end = wake.addingTimeInterval(30)
        for wallClock in [wake, wake.addingTimeInterval(5), end] {
            let waking = SpeechOutputRecovery.wakeGraceCovers(replacement, at: wallClock, until: end, awakeAt: wake,
                                                              sessionLocked: false, handingBack: true)
            let accepted = SpeechOutputRecovery.receive(failure, isCurrent: true, state: waking ? .waking : .required) {}
            expect(accepted, wallClock == end, "only the still-owed failure after grace hands back")
        }
    }

    test("speech recovery: a pre-unlock route failure keeps its remaining awake time and wakes with grace") {
        let now = SuspendingClock.now
        let wake = start.addingTimeInterval(60), end = wake.addingTimeInterval(30)
        let watch = SpeechQueueWatch(now: start)
        check(watch.outputChanged("device changed before lock", at: start), "the old route starts recovery")
        let health = SpeechOutputHealth()
        health.submit(1, hasWords: true, interrupting: false, source: nil, at: now)
        let early = now.advanced(by: .seconds(2))
        check(health.failure(at: early, replacement: watch.replacement) == nil, "wall time asleep does not spend the deadline")
        guard let failure = health.failure(at: now.advanced(by: .seconds(4)), replacement: watch.replacement),
              let oldRoute = failure.replacement else { return Harness.fail("no pre-unlock route failure") }

        func grace(_ route: SpeechOutputFailure.Replacement, at time: Date? = nil, locked: Bool = false,
                   handingBack: Bool = true) -> Bool {
            SpeechOutputRecovery.wakeGraceCovers(route, at: time ?? wake, until: end, awakeAt: wake,
                                                  sessionLocked: locked, handingBack: handingBack)
        }
        check(grace(oldRoute, locked: true), "nothing hands back while locked")
        check(!grace(oldRoute, handingBack: false), "a replacement may restore speech immediately after unlock")
        check(grace(oldRoute, at: wake.addingTimeInterval(2)), "a pre-unlock failure gets three seconds of grace")
        check(!grace(oldRoute, at: wake.addingTimeInterval(3)), "the expired failure can then hand back")
        let fresh = SpeechOutputFailure.Replacement(began: wake.addingTimeInterval(1), outputChanged: true)
        check(!grace(fresh, at: fresh.began), "a failure on a route chosen after unlock does not wait for grace")
    }

    test("output change: the last selected device is checked after the burst without another notice") {
        let budget = OutputReplacementBudget(quietPeriod: 0.15)
        let checked = DispatchSemaphore(value: 0)
        let selected = OSAllocatedUnfairLock(initialState: SpeechPlayer.OutputRoute(device: 1, sampleRate: 48_000, channels: 1))
        let missingReads = OSAllocatedUnfairLock(initialState: 0)
        let reason = OSAllocatedUnfairLock<String?>(initialState: nil)
        let old = SpeechPlayer(pendingSpeechForTesting: false, outputDeviceForTesting: 1,
                               selectedOutputForTesting: {
            let route = selected.withLock { $0 }
            if route.device == 4, missingReads.withLock({ reads in reads += 1; return reads == 1 }) {
                return SpeechPlayer.OutputRoute(device: 0, sampleRate: 0, channels: 0)
            }
            return route
        }, budgetForTesting: budget,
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
        check(missingReads.withLock { $0 >= 2 }, "an unavailable default was retried without another notice")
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

    test("speech recovery: one claim retries through grace until accepted or a fresh heartbeat arrives") {
        let watch = SpeechQueueWatch(now: start)
        check(watch.claim(at: start.addingTimeInterval(4)) == nil, "four seconds is not yet a stall")
        for second in [6.0, 8.0, 10.0] {
            let poll = start.addingTimeInterval(second)
            guard let stall = watch.claim(at: poll) else { return Harness.fail("deferred stall was lost") }
            check(watch.isCurrent(stall), "the current request can be used for recovery")
            check(watch.claim(at: poll) == nil, "only one recovery owns a heartbeat generation")
            expect(stall.seconds, second)
            watch.complete(stall, accepted: second == 10)
        }
        let heartbeat = start.addingTimeInterval(12)
        check(watch.claim(at: heartbeat) == nil, "accepted recovery is not repeated")
        watch.heartbeat(at: heartbeat)
        check(watch.claim(at: start.addingTimeInterval(18)) != nil, "a fresh heartbeat can stall independently")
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
