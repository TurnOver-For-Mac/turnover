// SPDX-License-Identifier: GPL-3.0-or-later
// The decisions that can leave a blind user with no reader, as tables: who leads, what the speech queue drops; and
// every recorded window read once (code review, 16 Oct 2026).
import Foundation
import AppKit
import ApplicationServices
import TurnOverCore
import TurnOverControl
import AXFixtures

private let approvedCoexistApps = [
    "com.apple.mail", "com.apple.Safari", "com.microsoft.Word", "com.apple.MobileSMS", "net.whatsapp.WhatsApp",
    "com.apple.Music", "com.apple.podcasts", "com.apple.TV", "com.apple.AppStore", "com.valvesoftware.steam",
    "com.apple.Terminal",
]

private func withCoexistOnboardingDefaults(_ body: (UserDefaults) -> Void) {
    let suite = "TurnOverTests.CoexistOnboarding.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        Harness.fail("could not open isolated onboarding defaults")
        return
    }
    defer { defaults.removePersistentDomain(forName: suite) }
    body(defaults)
}

private func source(_ file: String) -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)) ?? ""
    return text.components(separatedBy: "\n").map { line in
        String(line.components(separatedBy: "//").first ?? "")
    }.joined(separator: "\n")
}

func policyTests() {
    test("VoiceOver output: returning before the activation notification needs a fresh visit") {
        let old = VoiceOverSpeechSession(app: 11, voice: 22, activation: 3)
        expect(old.step(muted: false), .start)
        old.offer("in flight")
        expect(old.take(), "in flight")
        old.offer("stale")
        old.leaveApp()
        expect(old.current(app: 11, voice: 22, activation: 3), false)
        old.replied()
        expect(old.take(), nil)
        let fresh = VoiceOverSpeechSession(app: 11, voice: 22, activation: 3)
        expect(fresh.step(muted: false), .start)
        fresh.offer("back")
        expect(fresh.take(), "back")
    }
    test("VoiceOver output: unmuting alone does not grant keyboard ownership") {
        let visit = VoiceOverSpeechSession(app: 10, voice: 20, activation: 30)
        expect(visit.step(muted: false), .start)
        expect(visit.keyboardReady, false)
        expect(visit.take(opening: true), "", "silent activation uses no personal text")
        expect(visit.take(opening: true), nil)
        expect(visit.keyboardReady, false)
        visit.replied()
        expect(visit.keyboardReady, true)
        expect(visit.take(opening: true), nil)
        visit.leaveApp()
        expect(visit.keyboardReady, false)
        let rejected = VoiceOverSpeechSession(app: 10, voice: 20, activation: 31)
        _ = rejected.step(muted: false)
        rejected.offer("Public activation")
        expect(rejected.take(opening: true), "Public activation")
        rejected.retire()
        expect(rejected.keyboardReady, false)
    }
    test("VoiceOver output: a replacement process must accept speech before it can keep the keys") {
        let failed = VoiceOverSpeechSession(app: 10, voice: 20, activation: 30)
        expect(failed.step(muted: false), .start)
        expect(failed.take(opening: true), "")
        failed.retire()
        expect(failed.keyboardReady, false)

        let replacement = VoiceOverSpeechSession(app: 10, voice: 21, activation: 31)
        expect(failed.current(app: 10, voice: 21, activation: 31), false)
        expect(replacement.step(muted: nil), .wait)
        expect(replacement.take(opening: true), nil)
        expect(replacement.step(muted: false), .start)
        expect(replacement.take(opening: true), "")
        failed.replied()
        expect(replacement.keyboardReady, false, "a reply from the failed process cannot take the keyboard")
        replacement.replied()
        expect(replacement.keyboardReady, true)
    }
    test("VoiceOver output: recover after Command Tab retired the old session with no mute lease") {
        let old = VoiceOverSpeechSession(app: 11, voice: 22, activation: 3)
        expect(old.step(muted: false), .start)
        old.offer("previous app")
        old.retire()
        expect(old.take(), nil)
        expect(VoiceOverSpeechSession.mayControlKeyboard(usesVoiceOver: true, sessionReady: false), false)
        expect(VoiceOverSpeechSession.mayControlKeyboard(usesVoiceOver: true, sessionReady: true), true)
        expect(VoiceOverSpeechSession.mayControlKeyboard(usesVoiceOver: false, sessionReady: false), true)
        expect(VoiceOverSpeechSession.canPrepare(hasLease: true, muteIsCurrent: false), false)
        expect(VoiceOverSpeechSession.canPrepare(hasLease: true, muteIsCurrent: true), true)
        expect(VoiceOverSpeechSession.canPrepare(hasLease: false, muteIsCurrent: false), true)
        let next = VoiceOverSpeechSession(app: 12, voice: 22, activation: 3)
        next.offer("new app")
        expect(next.step(muted: nil), .wait)
        expect(next.take(), nil)
        expect(next.step(muted: false), .start)
        expect(next.take(), "new app")
    }
    test("VoiceOver output: one foreground visit, one keyboard activation and one VoiceOver process") {
        let start = ContinuousClock.now
        let session = VoiceOverSpeechSession(app: 11, voice: 22, activation: 3, now: start)
        expect(session.current(app: 11, voice: 22, activation: 3), true)
        expect(session.current(app: 12, voice: 22, activation: 3), false)
        expect(session.current(app: 11, voice: 23, activation: 3), false)
        expect(session.current(app: 11, voice: 22, activation: 4), false)
        expect(session.step(muted: nil, now: start), .wait)
        expect(session.step(muted: true, now: start), .wait)
        session.offer("unconfirmed")
        expect(session.take(), nil)
        expect(session.step(muted: false, now: start + .seconds(2)), .stop)
    }
    test("VoiceOver output: wait for the release, group announcements and discard pending speech on cancel") {
        let start = ContinuousClock.now
        let session = VoiceOverSpeechSession(app: 11, voice: 22, activation: 3, now: start)
        expect(session.step(muted: false, now: start), .start)
        expect(session.step(muted: nil, now: start + .seconds(3)), .running)
        session.offer("shop")
        session.offer("link")
        expect(session.take(), "shop, link")
        session.offer("previous")
        expect(session.take(), nil)
        session.cancel()
        session.replied()
        expect(session.take(), nil)
        session.offer("next")
        expect(session.take(), "next")
        expect(session.step(muted: false, now: start + .seconds(3600)), .running)
    }


    test("VoiceOver output: never start the player before mute, or VoiceOver before the last player completion") {
        let session = VoiceOverSpeechSession(app: 1, voice: 2, activation: 3)
        var events: [String] = []
        session.beginPlayer = { events.append("mute") }
        session.endPlayer = { events.append("release") }
        session.offer("first")
        expect(session.take(), nil)
        expect(session.step(muted: false), .start)
        expect(session.take(), "first")
        session.replied()
        let first = UUID(), second = UUID(), third = UUID()
        session.play(id: first, source: "pointer") { events.append($0 ? "pointer" : "cancelled") }
        session.play(id: second, source: nil) { events.append($0 ? "second" : "lost") }
        expect(events, ["mute"])
        session.cancelWaiting(source: "pointer")
        session.playerFinished(first)
        session.offer("next")
        expect(session.take(), nil)
        session.playerMutedVoiceOver()
        session.play(id: third, source: nil) { events.append($0 ? "third" : "lost") }
        session.playerFinished(second)
        expect(events, ["mute", "cancelled", "second", "third"])
        expect(session.take(), nil)
        session.playerFinished(third)
        expect(events.last, "release")
        expect(session.step(muted: true), .wait)
        expect(session.take(), nil)
        expect(session.step(muted: false), .start)
        expect(session.take(), "next")
        session.play(id: UUID(), source: nil) { events.append($0 ? "leaked" : "retired") }
        session.retire()
        session.playerMutedVoiceOver()
        expect(events.last, "retired")
    }

    test("spoken lists: refreshing status items preserves the open list and cannot replace a newer list") {
        let menu = TurnOverMenu.shared
        let show = MenuItem(verbatim: "Show hidden items", .select {})
        let hidden = MenuItem(verbatim: "Revealed item", .action {})
        menu.openList(verbatim: "Status menus", items: [show])
        let generation = menu.listGeneration
        menu.refreshList(generation: generation, items: [show, hidden]) { _ in 1 }
        expect(menu.debugPosition?.title, "Revealed item", "announces the newly revealed item")
        expect(menu.debugPosition?.index, 1, "cursor moved to the revealed item")
        expect(menu.debugPosition?.count, 2, "both items are reachable")
        let other = MenuItem(verbatim: "Other item", .action {})
        menu.openList(verbatim: "Another list", items: [other])
        menu.refreshList(generation: generation, items: [show, hidden]) { _ in 1 }
        expect(menu.debugPosition?.title, "Other item", "stale refresh did not reopen the old list")
        expect(menu.debugPosition?.count, 1, "stale refresh did not replace the newer items")
        menu.close()
        menu.refreshList(generation: generation, items: [show, hidden]) { _ in 1 }
        expect(menu.isOpen, false, "an asynchronous refresh cannot reopen a closed list")
    }

    test("live regions: a growing Codex reply speaks past the old cap without repeating the prefix") {
        var progress = LiveRegions.ReplyProgress()
        let start = String(repeating: "word ", count: 100).trimmingCharacters(in: .whitespaces)
        let long = start + " " + String(repeating: "another sentence. ", count: 160) + "The final marker."
        expect(progress.pendingText(start), start, "first announcement")
        let tail = progress.pendingText(long)
        expect(tail.hasSuffix("The final marker."), true, "the end survives")
        expect(tail.hasPrefix("another sentence."), true, "only new text is spoken")
        expect(progress.pendingText(long), "", "a duplicate is not spoken")
        expect(progress.pendingText(start), "", "an older prefix is not spoken")
        expect(progress.pendingText("A different reply."), "A different reply.", "a new reply is read")
    }

    test("mode speech: complete readiness matrix selects only an exclusive ready reader") {
        for coexisting in [false, true] {
            for active in [false, true] {
                for enabled in [false, true] {
                    for running in [false, true] {
                        for known in [false, true] {
                            for silent in [false, true] {
                                func ready(_ reader: ModeSpeechPolicy.Reader, generation: Int = 7) -> Bool {
                                    ModeSpeechPolicy.canAnnounce(reader: reader, generation: generation, currentGeneration: 7,
                                                                coexisting: coexisting, turnOverActive: active,
                                                                voiceOverEnabled: enabled, voiceOverSilent: silent,
                                                                voiceOverRunning: running, voiceOverMuteKnown: known)
                                }
                                let expectedTurnOver = active && (coexisting || (!enabled && !running)) && (!running || (known && silent))
                                let expectedVoiceOver = enabled && running && !active && known && !silent
                                expect(ready(.turnOver), expectedTurnOver, "TurnOver requires activation and confirmed exclusive output")
                                expect(ready(.voiceOver), expectedVoiceOver, "VoiceOver requires running enabled unmuted output")
                                check(!(ready(.turnOver) && ready(.voiceOver)), "a mode never goes to both readers")
                                check(!ready(.turnOver, generation: 6), "an old TurnOver choice is discarded")
                                check(!ready(.voiceOver, generation: 6), "an old VoiceOver choice is discarded")
                            }
                        }
                    }
                }
            }
        }
    }
    test("mode speech: TurnOver can announce through a ready and unmuted native session") {
        func ready(_ reader: ModeSpeechPolicy.Reader = .turnOver, generation: Int = 7, active: Bool = true,
                   nativeReady: Bool? = true, muteKnown: Bool = true, muted: Bool = false) -> Bool {
            ModeSpeechPolicy.canAnnounce(reader: reader, generation: generation, currentGeneration: 7,
                                         coexisting: true, turnOverActive: active, voiceOverEnabled: true,
                                         voiceOverSilent: muted, voiceOverRunning: true,
                                         voiceOverMuteKnown: muteKnown, turnOverNativeReady: nativeReady)
        }
        expect(ready(), true)
        expect(ready(nativeReady: false), false)
        expect(ready(nativeReady: nil), false, "local output still requires a confirmed mute")
        expect(ready(muteKnown: false), false, "wait until the earlier mute has been released")
        expect(ready(muted: true), false)
        expect(ready(generation: 6), false)
        expect(ready(.voiceOver), false)
        expect(ready(.voiceOver, active: false), true)
    }

    test("mode delivery: foreground owner and readiness are checked again after settling") {
        var time = 0.0
        var queued: [(Double, @MainActor () -> Void)] = []
        var reader: ModeSpeechPolicy.Reader? = .voiceOver
        var current = true
        var output: [ModeSpeechPolicy.Reader] = []
        let delivery = ModeSpeechDelivery()
        delivery.announce("mode", now: { time }, schedule: { queued.append((time + $0, $1)) },
                          current: { current }, readyReader: { reader }, output: { _, r in output.append(r) })
        @MainActor func advance() {
            guard !queued.isEmpty else { Harness.fail("production delivery scheduled its continuation"); return }
            let next = queued.removeFirst()
            time = next.0
            next.1()
        }
        reader = nil
        advance()
        check(output.isEmpty, "readiness disappearing during the delay does not speak")
        reader = .turnOver
        advance()
        advance()
        check(output == [.turnOver], "the new foreground owner receives the pending words once")
        delivery.announce("old", now: { time }, schedule: { queued.append((time + $0, $1)) },
                          current: { current }, readyReader: { reader }, output: { _, r in output.append(r) })
        current = false
        advance()
        check(output.count == 1, "a newer choice retires delayed words")
        current = true
        reader = nil
        delivery.announce("timeout", now: { time }, schedule: { queued.append((time + $0, $1)) },
                          current: { current }, readyReader: { reader }, output: { _, r in output.append(r) })
        while !queued.isEmpty { advance() }
        check(output.count == 1, "unknown readiness expires without speaking")
    }
    test("mode delivery: TurnOver delivery reaches the real speech output gate") {
        let oldMode = Speech.mode
        let oldVoiceOver = Speech.voiceOverEnabledForOutput
        let oldOutput = Speech.outputTestDriver
        let oldEnqueue = Speech.enqueueTestDriver
        Speech.enqueueTestDriver = nil
        defer {
            Speech.mode = oldMode
            Speech.voiceOverEnabledForOutput = oldVoiceOver
            Speech.outputTestDriver = oldOutput
            Speech.enqueueTestDriver = oldEnqueue
        }
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { false }
        var spoken: [String] = []
        Speech.outputTestDriver = { text, _, completion in spoken.append(text); completion?(true) }
        var queued: [@MainActor () -> Void] = []
        let delivery = ModeSpeechDelivery()
        @MainActor func request(_ text: String) {
            delivery.announce(text, now: { 0 }, schedule: { _, action in queued.append(action) },
                              current: { true }, readyReader: { .turnOver },
                              output: { text, _ in Speech.speakMessage(text) })
            guard !queued.isEmpty else { Harness.fail("production delivery scheduled output"); return }
            queued.removeFirst()()
        }
        request("mode ready")
        check(spoken == ["mode ready"], "the shared delivery loop reaches output after the actual speech gates")
        Speech.mode = .off
        request("mode blocked")
        check(spoken == ["mode ready"], "speech off still blocks coordinator output")
    }
    func withSpeechRoutes(_ body: (_ turnOver: () -> [String], _ voiceOver: () -> [String]) -> Void) {
        let oldMode = Speech.mode
        let oldVoiceOver = Speech.voiceOverEnabledForOutput
        let oldCoexist = Speech.coexistingForOutput
        let oldGone = Speech.voiceOverGoneForOutput
        let oldEnqueue = Speech.enqueueTestDriver
        let oldOutput = Speech.outputTestDriver
        let oldVoiceOverOutput = VoiceOverSpeak.outputTestDriver
        defer {
            Speech.mode = oldMode
            Speech.voiceOverEnabledForOutput = oldVoiceOver
            Speech.coexistingForOutput = oldCoexist
            Speech.voiceOverGoneForOutput = oldGone
            Speech.enqueueTestDriver = oldEnqueue
            Speech.outputTestDriver = oldOutput
            VoiceOverSpeak.outputTestDriver = oldVoiceOverOutput
        }
        var turnOver: [String] = []
        var voiceOver: [String] = []
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { true }
        Speech.coexistingForOutput = { true }
        Speech.voiceOverGoneForOutput = false
        Speech.enqueueTestDriver = nil
        Speech.outputTestDriver = { text, _, completion in turnOver.append(text); completion?(true) }
        VoiceOverSpeak.outputTestDriver = { text, route in
            if case .appleScript = route { voiceOver.append(text) }
        }
        body({ turnOver }, { voiceOver })
    }
    test("CoExist speech: VoiceOver gets messages and TurnOver drops reading while stepped back") {
        withSpeechRoutes { turnOver, voiceOver in
            Core.withActiveForTesting(false) {
                Speech.speakMessage("An update")
                Speech.speakMessage("Copied", remember: false)
                Speech.speakText("Screen text")
                Speech.asPrivate { Speech.speakMessage("Clipboard echo", remember: false) }
            }
            expect(turnOver(), [])
            expect(voiceOver(), ["An update", "Copied"])
        }
    }
    test("CoExist speech: TurnOver leads for messages and reading, including VoiceOverSpeak handover words") {
        withSpeechRoutes { turnOver, voiceOver in
            Core.withActiveForTesting(true) {
                Speech.speakMessage("An update")
                Speech.speakText("Screen text")
                VoiceOverSpeak.say("TurnOver leads here")
            }
            expect(turnOver(), ["An update", "Screen text", "TurnOver leads here"])
            expect(voiceOver(), [])
        }
    }
    test("CoExist speech: VoiceOver's fallback and explicit TurnOver messages work while stepped back") {
        withSpeechRoutes { turnOver, voiceOver in
            Core.withActiveForTesting(false) {
                VoiceOverSpeak.say("VoiceOver leads here")
                Speech.speakMessageInTurnOverVoice("TurnOver menu")
                Speech.speakMessageInTurnOverVoice("VoiceOver stopped; starting it again.")
                Speech.voiceOverEnabledForOutput = { false }
                VoiceOverSpeak.say("Fallback while VoiceOver is off")
            }
            expect(turnOver(), ["TurnOver menu", "VoiceOver stopped; starting it again.", "Fallback while VoiceOver is off"])
            expect(voiceOver(), ["VoiceOver leads here"])
        }
    }
    test("CoExist speech: with CoExist off the existing VoiceOver output rule still applies") {
        withSpeechRoutes { turnOver, voiceOver in
            Speech.coexistingForOutput = { false }
            Core.withActiveForTesting(false) {
                Speech.speakMessage("VoiceOver is on")
                Speech.speakText("Screen text")
                Speech.speakMessageInTurnOverVoice("TurnOver menu")
                Speech.voiceOverEnabledForOutput = { false }
                Speech.speakMessage("VoiceOver is off")
                Speech.speakText("Screen text")
            }
            expect(turnOver(), ["VoiceOver is off", "Screen text"])
            expect(voiceOver(), [])
        }
    }
    test("CoExist hints: deactivation cancels a waiting hint even when TurnOver takes over again before it fires") {
        withSpeechRoutes { turnOver, voiceOver in
            let delay = Hints.delay
            let speakHints = config.presentation.speakHints
            defer {
                Hints.cancel()
                Hints.delay = delay
                config.presentation.speakHints = speakHints
            }
            Hints.delay = 0.01
            config.presentation.speakHints = true
            Core.withActiveForTesting(true) { Hints.schedule("Old hint") }
            Core.withActiveForTesting(false) { Core.deactivate() }
            Core.withActiveForTesting(true) {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                expect(turnOver(), [], "the old hint was canceled")
                Hints.schedule("Fresh hint")
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                expect(turnOver(), ["Fresh hint"], "the new hint can speak")
            }
            expect(voiceOver(), [])
        }
    }
    test("CoExist speech: while TurnOver is taking over, messages are said in its voice") {
        withSpeechRoutes { turnOver, voiceOver in
            Core.withActiveForTesting(false) {
                Core.withTakingOverForTesting(true) {
                    Speech.speakMessage("TurnOver leads in Mail")
                    VoiceOverSpeak.say("Command Control Period")
                }
            }
            expect(turnOver(), ["TurnOver leads in Mail", "Command Control Period"])
            expect(voiceOver(), [])
        }
    }
    test("CoExist speech: a gone VoiceOver gets nothing; TurnOver says the message") {
        withSpeechRoutes { turnOver, voiceOver in
            Speech.voiceOverGoneForOutput = true
            Core.withActiveForTesting(false) {
                Speech.speakMessage("An update")
                VoiceOverSpeak.say("Another")
            }
            expect(turnOver(), ["An update", "Another"])
            expect(voiceOver(), [])
        }
    }
    test("CoExist speech: with VoiceOver's AppleScript off the message is said in TurnOver's voice") {
        withSpeechRoutes { turnOver, voiceOver in
            let old = VoiceOverSpeak.appleScriptAllowedForOutput
            defer { VoiceOverSpeak.appleScriptAllowedForOutput = old }
            Core.withActiveForTesting(false) {
                VoiceOverSpeak.appleScriptAllowedForOutput = { false }
                Speech.speakMessage("Off")
                VoiceOverSpeak.appleScriptAllowedForOutput = { nil }
                Speech.speakMessage("Unknown")
            }
            expect(turnOver(), ["Off"])
            expect(voiceOver(), ["Unknown"])
        }
    }
    test("CoExist profiles: a held name is said when TurnOver takes over, and dropped when another app comes first") {
        withSpeechRoutes { turnOver, _ in
            let oldFront = SettingsProfiles.frontBundle
            defer { SettingsProfiles.frontBundle = oldFront; SettingsProfiles.pending = nil }
            SettingsProfiles.frontBundle = { "test.app" }
            SettingsProfiles.pending = ("test.app", "Writing profile")
            Core.withActiveForTesting(true) {
                SettingsProfiles.speakPending()
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            expect(turnOver(), ["Writing profile"])
            SettingsProfiles.pending = ("test.app", "Stale profile")
            SettingsProfiles.appCameToFront("other.app")
            Core.withActiveForTesting(true) {
                SettingsProfiles.speakPending()
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            expect(turnOver(), ["Writing profile"], "dropped by the app switch")
        }
    }
    test("CoExist profiles: a held name stays held while taking over, and withdrawal drops it (the CoExist audit)") {
        withSpeechRoutes { turnOver, _ in
            let oldFront = SettingsProfiles.frontBundle
            defer { SettingsProfiles.frontBundle = oldFront; SettingsProfiles.pending = nil }
            SettingsProfiles.frontBundle = { "test.app" }
            SettingsProfiles.pending = ("test.app", "Writing profile")
            Core.withActiveForTesting(true) {
                Core.withTakingOverForTesting(true) {
                    SettingsProfiles.speakPending()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
            }
            expect(turnOver(), [], "not said before activation is confirmed")
            check(SettingsProfiles.pending != nil, "still held")
            let activation = KeyboardActivation()
            activation.begin(1)
            activation.cancel()
            check(SettingsProfiles.pending == nil, "withdrawal drops the held name")
            check(!Core.takingOver, "and the takeover is over")
        }
    }
    test("CoExist speech: a refused hint is dropped if the app or reader changed (the CoExist audit)") {
        withSpeechRoutes { turnOver, _ in
            let oldPid = VoiceOverSpeak.frontPid
            defer { VoiceOverSpeak.frontPid = oldPid }
            VoiceOverSpeak.frontPid = { 200 }
            Core.withActiveForTesting(false) {
                VoiceOverSpeak.fallBackToTurnOver("Old hint", voPid: 0, askedPid: 100)
            }
            expect(turnOver(), [], "another app is in front")
            Core.withActiveForTesting(true) {
                VoiceOverSpeak.fallBackToTurnOver("Old hint", voPid: 0, askedPid: 200)
            }
            expect(turnOver(), [], "TurnOver reads there now")
            Core.withActiveForTesting(false) {
                VoiceOverSpeak.fallBackToTurnOver("Current hint", voPid: 0, askedPid: 200)
            }
            expect(turnOver(), ["Current hint"], "same app, VoiceOver still leads")
        }
    }
    test("mode speech: requested silence and a stale VoiceOver flag are not readiness") {
        check(!ModeSpeechPolicy.canAnnounce(reader: .voiceOver, generation: 1, currentGeneration: 1,
                                           coexisting: true, turnOverActive: false, voiceOverEnabled: true,
                                           voiceOverSilent: false, voiceOverRunning: false, voiceOverMuteKnown: true), "VoiceOver must be running")
        check(!ModeSpeechPolicy.canAnnounce(reader: .turnOver, generation: 1, currentGeneration: 1,
                                           coexisting: true, turnOverActive: true, voiceOverEnabled: true,
                                           voiceOverSilent: true, voiceOverRunning: true, voiceOverMuteKnown: false), "a request is not a mute acknowledgement")
    }
    test("CoExist: only the current prepared mute can take keys or renew") {
        var lease = CoexistMuteLease(2)
        check(!lease.wantedSilent && !lease.canRenew, "preparation leaves VoiceOver audible")
        check(lease.receive("on 2") == nil && lease.receive("prepared 1") == nil, "early and stale replies cannot take keys")
        check(lease.receive("prepared 2") == .mute && !lease.canRenew, "preparation alone cannot take keys or renew")
        check(lease.receive("on 1") == nil && lease.receive("on 2 extra") == nil, "only a matching acknowledgement counts")
        check(lease.receive("on 2") == .takeKeys && lease.canRenew, "a confirmed mute can renew")
        check(lease.receive("off 1") == nil && lease.canRenew, "an older loss cannot release the current reader")
        check(lease.receive("off 2") == .release(.unavailable) && !lease.canRenew, "expiry releases the keys and stops renewal")
        check(lease.receive("on 2") == nil, "late acknowledgement cannot revive an expired lease")
    }
    test("CoExist: delayed mute acknowledgements and renewals cannot reclaim an expired lease") {
        let start = ContinuousClock.now
        var late = CoexistMuteLease(1)
        _ = late.receive("prepared 1", at: start)
        check(late.receive("on 1", at: start + .seconds(3)) == .release(.unavailable), "a queued old acknowledgement releases the keys")

        var running = CoexistMuteLease(2)
        _ = running.receive("prepared 2", at: start)
        _ = running.receive("on 2", at: start)
        check(running.renew(at: start + .seconds(1)), "a live reader may renew")
        check(!running.isCurrent(at: start + .seconds(4)), "a stalled core cannot take keys on its return")
        check(!running.renew(at: start + .seconds(4)), "a late heartbeat cannot renew")
    }
    test("CoExist: a release counts only the helper's own answer to off, in order") {
        var acks = CoexistReleaseAcks()
        let first = acks.send(), second = acks.send()
        check(!acks.isAcknowledged(first) && !acks.settled, "a sent off is not a release")
        acks.receive("off 7")
        acks.receive("status 123 off a")
        check(!acks.isAcknowledged(first), "a lease expiry or status reply is not an answer to off")
        acks.receive("off")
        check(acks.isAcknowledged(first) && !acks.isAcknowledged(second), "one answer releases only the earlier request")
        acks.receive("off")
        acks.receive("off")
        check(acks.isAcknowledged(second) && acks.settled, "the second answer releases the second request")
        let third = acks.send()
        check(!acks.isAcknowledged(third), "a spare answer before a request cannot release it")
    }
    test("CoExist: a listed app's off toggle holds the mute through VoiceOver's quit, and only then") {
        var hold = CoexistQuitHold()
        check(!hold.begin(now: 10, flagOn: false, pid: 50, muted: true), "an off by hand, never armed, releases at once")
        hold.arm(now: 10)
        check(!hold.begin(now: 10.1, flagOn: true, pid: 50, muted: true), "VoiceOver still on: released at once")
        check(!hold.begin(now: 10.2, flagOn: false, pid: 50, muted: true), "the arming is used up by the first release")
        hold.arm(now: 20)
        check(!hold.begin(now: 20 + CoexistQuitHold.armWindow + 0.1, flagOn: false, pid: 50, muted: true), "a stale arming does not hold")
        hold.arm(now: 30)
        check(!hold.begin(now: 30.1, flagOn: false, pid: 50, muted: false), "an unconfirmed mute is not held")
        hold.arm(now: 30)
        check(!hold.begin(now: 30.1, flagOn: false, pid: 0, muted: true), "VoiceOver already gone: nothing to hold")
        hold.arm(now: 40)
        check(hold.begin(now: 40.1, flagOn: false, pid: 50, muted: true) && hold.isHolding, "the listed app's off holds")
        @MainActor func step(_ now: Double, flagOn: Bool = false, pid: Int32 = 50, coexist: Bool = true, helper: Bool = true) -> CoexistQuitHold.Step {
            hold.step(now: now, flagOn: flagOn, pid: pid, coexistOn: coexist, helperRunning: helper)
        }
        check(step(40.5) == .keep, "held while the quitting process is there")
        check(step(40.5, pid: 0) == .release("VoiceOver's process gone"), "released once VoiceOver's process goes")
        check(step(40.5, pid: 51) == .release("VoiceOver's process gone"), "a new VoiceOver is never muted by the old hold")
        check(step(40.5, flagOn: true) == .release("VoiceOver's flag back on"), "VoiceOver turned back on reads at once")
        check(step(40.5, coexist: false) == .release("CoExist off"), "CoExist off lets go")
        check(step(40.5, helper: false) == .release("the helper ended"), "a gone helper ends the hold")
        check(step(40.1 + CoexistQuitHold.cap) == .release("cap reached"), "never past the cap")
        check(CoexistQuitHold.cap < 3, "the cap is under the helper's own three-second lease")
        check(hold.end(now: 40.6) != nil && !hold.isHolding && hold.end(now: 40.7) == nil, "ended once")
        hold.arm(now: 50)
        hold.disarm()
        check(!hold.begin(now: 50.1, flagOn: false, pid: 50, muted: true), "disarmed by a new mute or a quit")
    }
    test("CoExist: a failed preparation or mute leaves VoiceOver the keys") {
        for prepared in [false, true] {
            var lease = CoexistMuteLease(3)
            if prepared { _ = lease.receive("prepared 3") }
            check(lease.receive("failed 3 permission denied") == .release(.unavailable), "failure releases either stage")
            check(!lease.canRenew && !lease.wantedSilent, "nothing remains to mute or renew")
            check(lease.receive("prepared 3") == nil && lease.receive("on 3") == nil, "late replies cannot complete the failed takeover")
        }
    }
    test("mode speech: helper confirmation handles pipe cuts pid changes expiry and failures") {
        var confirmation = VoiceOverMuteConfirmation()
        confirmation.expect("a")
        _ = confirmation.consume(Data("status 123 o".utf8), now: 1)
        check(confirmation.value(pid: 123, wanted: true, now: 1) == nil, "a partial reply proves nothing")
        _ = confirmation.consume(Data("n a\nstatus 123 on a\n".utf8), now: 1)
        check(confirmation.value(pid: 123, wanted: true, now: 1) == true, "split and coalesced replies are parsed")
        check(confirmation.value(pid: 124, wanted: true, now: 1) == nil, "a restarted VoiceOver has no confirmation")
        check(confirmation.value(pid: 123, wanted: false, now: 1) == nil, "changed requests invalidate old replies")
        check(confirmation.value(pid: 123, wanted: true, now: 2) == nil, "old replies expire")
        _ = confirmation.consume(Data("off\n".utf8), now: 1)
        check(confirmation.value(pid: 123, wanted: true, now: 1) == nil, "lease expiry invalidates silence")
        _ = confirmation.consume(Data("status 123 off a\n".utf8), now: 2)
        check(confirmation.value(pid: 123, wanted: false, now: 2) == false, "unmuting also needs confirmation")
        confirmation.expect("b")
        _ = confirmation.consume(Data("status 123 on a\n".utf8), now: 2)
        check(confirmation.value(pid: 123, wanted: true, now: 2) == nil, "an older request cannot confirm a newer probe")
        confirmation.reset()
        check(confirmation.value(pid: 123, wanted: false, now: 2) == nil, "helper exit invalidates confirmation")
    }
    test("mode speech: executable wiring retains delayed delivery activation and layer cue") {
        let lead = source("Sources/TurnOver/LeadWatcher.swift")
        let output = source("Sources/TurnOver/LeadWatcherModeSpeech.swift")
        let app = source("Sources/TurnOver/TurnOverApp.swift")
        let menu = source("Sources/TurnOver/MenuAnywhere.swift")
        check(output.contains("modeDelivery.announce(text"), "production calls the tested delivery loop")
        check(output.contains("self?.readyModeReader(generation: generation)"), "production supplies live foreground readiness")
        check(lead.contains("let front = app.map(Self.readerBundle)") &&
              lead.contains("!systemOwnsForeground(app) && shouldLead(front)"),
              "mode speech uses the effective app and honours the system handover")
        check(lead.contains("self.sayModeWhenReady(voiceOverWords, generation: generation)"), "settled handback schedules the mode words")
        check(app.contains("MenuAnywhere.shared.cycleLeadMode =") && app.contains("self?.lead.cycleMode()"), "the actual layer callback reaches the mode change")
        check(menu.contains("cycleLeadMode?(); return"), "the claimed layer A key invokes its callback")
        check(app.contains("lead.announceTakeoverMode(words)"), "activation delivers the pending mode name")
        expect(menu.components(separatedBy: "startClaimedLayer()").count - 1, 3,
               "both normal and Coexist layer paths call the one starter (its definition and two calls)")
        expect(menu.components(separatedBy: "announceClaimedLayer()").count - 1, 2,
               "the starter calls the cue owner (its definition and one call)")
        check(menu.contains("NSSound.beep()"), "the claimed layer retains its audible cue")
    }
    test("CoExist: only the current suspension releases the reader before restoring VoiceOver") {
        let suspension = CoexistSuspension()
        var actions: [String] = []
        @MainActor func finish(_ id: UUID) {
            suspension.finish(id, release: { actions.append("release") }, restore: { actions.append("restore") })
        }

        let cancelled = suspension.begin()
        suspension.resume(foreground: .ordinary, retireRestore: {})
        finish(cancelled)
        expect(actions, [], "resuming keeps the delayed handback from bringing VoiceOver back")
        let pending = suspension.begin()
        finish(cancelled)
        expect(actions, [], "an older timer cannot hand back a later suspension")
        finish(pending)
        finish(pending)
        expect(actions, ["release", "restore"], "the current suspension hands back once after releasing the reader")

        let interrupted = suspension.begin()
        suspension.finish(interrupted, release: { suspension.resume(foreground: .ordinary, retireRestore: {}) },
                          restore: { actions.append("late restore") })
        expect(actions, ["release", "restore"], "a resume during release retires the pending VoiceOver start")
    }
    test("CoExist: resuming in a direct app or game retires the VoiceOver fallback") {
        for foreground in [CoexistSuspension.Foreground.direct, .game, .ordinary] {
            let suspension = CoexistSuspension()
            let id = suspension.begin()
            var retired = false
            suspension.finish(id, release: {}, restore: {})
            check(suspension.mayRestore(id, foreground: foreground, suspended: true),
                  "VoiceOver can take over when TurnOver steps back")
            suspension.resume(foreground: foreground, retireRestore: { retired = true })
            expect(retired, foreground != .ordinary, "resuming in an exception cancels the old fallback")
            expect(suspension.mayRestore(id, foreground: foreground, suspended: false), foreground == .ordinary,
                   "ordinary resumption lets VoiceOver finish coming back")
            check(!suspension.mayRestore(id, foreground: .direct, suspended: false),
                  "a later switch to a direct app blocks the still-pending fallback")
            check(!suspension.mayRestore(id, foreground: .game, suspended: false),
                  "a later switch into a game blocks the still-pending fallback")
        }
    }
    test("TurnOver Key: replacing the signed executable at the same path invalidates the old live copy") {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let image = folder.appendingPathComponent("helper")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: folder) }
            try fm.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: image)
            let child = Process()
            child.executableURL = image
            child.arguments = ["10"]
            try child.run()
            defer {
                if child.isRunning { child.terminate() }
                child.waitUntilExit()
            }
            let pid = child.processIdentifier
            check(KeyHelperImage.matches(pid: pid, installed: image), "a live copy matches its installed image")
            try fm.removeItem(at: image)
            check(!KeyHelperImage.matches(pid: pid, installed: image), "an absent image is never verified")
            try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: image)
            check(!KeyHelperImage.matches(pid: pid, installed: image), "the prior process cannot stand in for a new helper")
        } catch { Harness.fail("could not exercise the helper replacement: \(error)") }
    }
    test("CoExist: TurnOver Key's toggle is acknowledged as soon as the listener starts") {
        let server = ControlServer()
        let events = Locked([String]())
        SettingsBridge.startForCoexist(server: server, startListener: {
            guard let handler = server.handlers["toggle"] else { Harness.fail("the listening server needs the toggle handler"); return }
            handler(["op": "toggle"]) { response in
                if let op = response["op"] as? String { events.value.append(op) }
            }
        }, toggle: { events.value.append("toggle") })
        expect(events.value, ["ack", "toggle"], "the early Key request gets a reply and reaches the toggle")
    }
    test("CoExist: a temporary menu takeover expires and only its originating app and activation may run the command") {
        let request = MenuTakeover(origin: 101, now: 10, existingActivation: nil, inheriting: false)
        request.bind(7)
        check(request.allows(front: 101, activation: 7, now: 14.8), "the original app is ready before the final delay")
        check(!request.allows(front: 102, activation: 7, now: 14.9), "a switch in the last 300 ms cancels the command")
        check(!request.allows(front: 101, activation: 7, now: 15), "a queued mute acknowledgement at the deadline is too late")
        check(request.owns(7), "timeout may cancel the keyboard this request started")
        request.bind(8)
        check(!request.owns(8) && !request.allows(front: 101, activation: 8, now: 14.9),
              "the old command cannot use or cancel a replacement activation")
        let borrowed = MenuTakeover(origin: 101, now: 10, existingActivation: 8, inheriting: false)
        check(!borrowed.owns(8), "a menu waiting on an independent activation cannot cancel it")
    }
    test("CoExist: native Quick Nav protects passed arrows in every keyboard style") {
        let saved = config
        defer { config = saved }
        for style in KeyboardStyle.allCases {
            config.general.keyboardStyle = style.rawValue
            var chord = VoiceOverArrowRouting.Chord()
            var mayBeOn = false
            func target(code: Int64 = 125, flags: CGEventFlags = [], focus: pid_t = 101, menu: Bool = false) -> pid_t? {
                VoiceOverArrowRouting.target(code: code, flags: flags, coexisting: true, mayBeOn: mayBeOn,
                                             front: 101, menuOpen: false, focused: focus, appMenuOpen: menu)
            }
            expect(target(), nil, "\(style): VoiceOver Quick Nav is off")
            check(!chord.observesToggle(.keyDown, code: 123, turnOverActive: false), "the first arrow alone is ordinary")
            check(!chord.observesToggle(.keyDown, code: 124, isPosted: true, turnOverActive: false), "posted arrows cannot change native Quick Nav")
            if chord.observesToggle(.keyDown, code: 124, turnOverActive: false) { mayBeOn.toggle() }
            expect(target(), 101, "\(style): the native chord protects the next passed arrow")
            expect(target(code: 100), nil, "other keys keep normal delivery")
            expect(target(flags: .maskCommand), nil, "Command shortcuts keep normal delivery")
            expect(target(focus: 102), nil, "the focused app keeps its arrows")
            expect(target(menu: true), nil, "an app menu keeps its arrows")
            _ = chord.observesToggle(.keyUp, code: 123, turnOverActive: true)
            check(!chord.observesToggle(.keyDown, code: 123, turnOverActive: true), "TurnOver owns the chord while active")
        }
    }
    test("one app: the full reader, CoExist off unless turned on, plugins on unless turned off") {
        check(Edition.editionName == "TurnOver", "named TurnOver")
        check(Edition.includesPlugins == ((UserDefaults.standard.object(forKey: "plugins") as? Bool) ?? true), "plugins on unless the default turns them off")
        let requested = (UserDefaults.standard.object(forKey: "coexist") as? Bool) ?? false
        expect(Coexist.wouldBeOn, CoexistAvailability.isSupported && requested)
        for app in Edition.supportedApps { check(app.bundle.contains("."), "\(app.name) has a bundle id") }
    }
    test("CoExist settings: the switch preserves application reader preferences in both directions") {
        withCoexistOnboardingDefaults { defaults in
            let previous = config
            defer { config = previous }
            for perAppReaders in [false, true] {
                var settings = Config()
                settings.applications.perAppReaders = perAppReaders
                settings.applications.leadMode = "apps"
                settings.applications.leadBundles = []
                settings.applications.voiceOverBundles = ["com.apple.Safari"]
                settings.applications.automaticHandOver = false
                config = settings
                for on in [true, false] {
                    check(SettingsBridge.applyCoexistPreference(on, defaults: defaults, supported: true),
                          "changing the switch requests a restart")
                    expect(defaults.bool(forKey: "coexist"), on)
                    expect(config.applications.perAppReaders, perAppReaders)
                    expect(config.applications.leadMode, settings.applications.leadMode)
                    expect(config.applications.leadBundles, settings.applications.leadBundles)
                    expect(config.applications.voiceOverBundles, settings.applications.voiceOverBundles)
                    expect(config.applications.automaticHandOver, settings.applications.automaticHandOver)
                }
            }
        }
    }
    test("permission recovery: handles the first missing permission and skips input while untrusted") {
        var inputChecks = 0
        func inputGranted() -> Bool {
            inputChecks += 1
            return false
        }

        expect(PermissionRecovery.needed(trusted: false, inputGranted: inputGranted(), audioDenied: true), .accessibility)
        expect(inputChecks, 0)
        expect(PermissionRecovery.needed(trusted: true, inputGranted: inputGranted(), audioDenied: true), .inputMonitoring)
        expect(inputChecks, 1)
        expect(PermissionRecovery.needed(trusted: true, inputGranted: true, audioDenied: true), .audio)
        expect(PermissionRecovery.needed(trusted: true, inputGranted: true, audioDenied: false), nil)
    }
    test("permission recovery: each permission opens its privacy pane") {
        let prefix = "x-apple.systempreferences:com.apple.preference.security?"
        expect(PermissionRecovery.accessibility.settingsURL?.absoluteString, prefix + "Privacy_Accessibility")
        expect(PermissionRecovery.inputMonitoring.settingsURL?.absoluteString, prefix + "Privacy_ListenEvent")
        expect(PermissionRecovery.audio.settingsURL?.absoluteString, prefix + "Privacy_ScreenCapture")
    }
    test("shortcut practice: follows the exercises and goes back to their prompts") {
        withCoexistOnboardingDefaults { defaults in
            var practice = ShortcutPractice()
            practice.back()
            expect(practice.step, .menu, "back stays at the first exercise")

            let exercises: [(ShortcutPractice.Key, ShortcutPractice.Step, ShortcutPractice.Step)] = [
                (.menu, .menuList, .menu),
                (.escape, .layer, .menu),
                (.layer, .layerPrompt, .layer),
                (.down, .layerList, .layer),
                (.escape, .turnOff, .layer),
                (.period, .turnOn, .turnOff),
                (.period, .giveToVoiceOver, .turnOff),
                (.slash, .giveToTurnOver, .giveToVoiceOver),
                (.slash, .finished, .giveToVoiceOver),
            ]
            for (key, next, previous) in exercises {
                expect(practice.press(key), .show, "show the \(next) page")
                expect(practice.step, next)
                var goingBack = practice
                goingBack.back()
                expect(goingBack.step, previous, "back from \(next)")
            }
            expect(practice.press(.slash), .hint, "finished does not wrap")
            expect(practice.press(.escape), .close)
            expect(practice.step, .finished)
            check(ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "reaching the last page leaves completion to the caller")
        }
    }
    test("shortcut practice: lets native arrows through and handles both layer exits") {
        var practice = ShortcutPractice()
        expect(practice.press(.layer), .hint)
        expect(practice.press(.up), .pass)
        expect(practice.press(.down), .pass)
        expect(practice.press(.escape), .close)
        expect(practice.step, .menu)

        expect(practice.press(.menu), .show)
        expect(practice.press(.down), .pass)
        expect(practice.press(.period), .hint)
        expect(practice.step, .menuList)
        expect(practice.press(.escape), .show)
        expect(practice.press(.layer), .show)

        var fromPrompt = practice
        expect(fromPrompt.press(.escape), .show)
        expect(fromPrompt.step, .turnOff)
        expect(practice.press(.up), .show)
        expect(practice.step, .layerList)
        expect(practice.press(.up), .pass)
        expect(practice.step, .layerList)
        expect(practice.press(.escape), .show)
        expect(practice.step, .turnOff)
    }
    test("shortcut practice: a permissions restart goes back to setup exactly until dismissed") {
        withCoexistOnboardingDefaults { defaults in
            @MainActor func resume(_ existed: Bool) -> Bool {
                ShortcutPractice.resumeSetup(settingsExisted: existed, defaults: defaults)
            }
            check(!resume(true), "the first upgrade begins with M")
            ShortcutPractice.reachedSetup(defaults: defaults)
            check(ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "return after Quit and Reopen")
            expect(ShortcutPractice(resumeSetup: resume(true)).step, .finished)
            expect(ShortcutPractice(resumeSetup: resume(false)).step, .menu, "a new profile starts at M")
            ShortcutPractice.markSeen(defaults: defaults)
            check(!resume(true), "no return after Done")
            check(!ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "completion persists")
        }
    }
    test("shortcut practice: the direct keymap cannot open a live menu during practice") {
        let menu = TurnOverMenu.shared
        let saved = menu.practiceMenuKey
        defer { menu.practiceMenuKey = saved }
        var pressed = 0
        menu.practiceMenuKey = { pressed += 1; return true }
        menu.open()
        expect(pressed, 1)
        check(!menu.isOpen, "practice intercepted the real menu")
    }
    test("shortcut practice: keeps its own completion marker and can replay") {
        withCoexistOnboardingDefaults { defaults in
            defaults.set(true, forKey: "welcomed-26")
            defaults.set(true, forKey: "coexistOnboarding26Seen")
            check(ShortcutPractice.isDue(settingsExisted: false, defaults: defaults), "due on a fresh install")
            check(ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "older welcomes leave practice due on upgrade")

            var practice = ShortcutPractice()
            expect(practice.press(.menu), .show)
            expect(practice.press(.escape), .show)
            expect(practice.press(.escape), .close)
            check(ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "closing an unfinished practice leaves it due")

            ShortcutPractice.markSeen(defaults: defaults)
            defaults.removeObject(forKey: "welcomed-26")
            defaults.removeObject(forKey: "coexistOnboarding26Seen")
            check(!ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "explicit completion or skip persists independently")
            check(ShortcutPractice.isDue(settingsExisted: false, defaults: defaults), "missing settings require a fresh practice")

            var replay = ShortcutPractice()
            expect(replay.step, .menu)
            expect(replay.press(.menu), .show)
            expect(replay.step, .menuList)
            check(!ShortcutPractice.isDue(settingsExisted: true, defaults: defaults), "replaying leaves the completion marker set")
        }
    }
    test("Speak using: default to VoiceOver on a fresh CoExist installation") {
        withCoexistOnboardingDefaults { defaults in
            expect(CoexistOnboarding.firstRunSettings(defaults: defaults, supported: true).speech.useVoiceOver, true)
            expect(CoexistOnboarding.firstRunSettings(defaults: defaults, supported: false).speech.useVoiceOver, false)
        }
    }
    test("CoExist onboarding: a new install gives TurnOver ordinary apps and VoiceOver system settings") {
        withCoexistOnboardingDefaults { defaults in
            let settings = CoexistOnboarding.firstRunSettings(defaults: defaults, supported: true)
            check(defaults.bool(forKey: "coexist"), "CoExist is enabled")
            expect(settings.applications.leadBundles, approvedCoexistApps)
            check(settings.applications.switchesAsAppsChange, "automatically switch readers")
            check(approvedCoexistApps.allSatisfy { settings.applications.listedForTurnOver($0) }, "TurnOver leads in the approved apps")
            expect(settings.applications.effectiveLeadMode, "everywhere")
            check(settings.applications.listedForTurnOver("com.apple.Notes"), "TurnOver also leads outside the starter list")
            for bundle in ["com.apple.systempreferences", "com.apple.VoiceOverUtility"] {
                check(LeadPolicy.prefersVoiceOver(bundle), "protect \(bundle)")
                check(!settings.applications.listedForTurnOver(bundle), "VoiceOver reads \(bundle)")
                var changed = settings
                check(!SettingsBridge.changeReader(bundle, toTurnOver: true, settings: &changed), "menu cannot override protection")
                check(!SettingsBridge.readerApps(changed, front: (bundle, bundle)).contains { $0.bundle == bundle },
                      "protected destinations have no reader toggle")
            }
            check(!CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "26", defaults: defaults, supported: true),
                  "a relaunch after the new welcome does not show the update page")
        }
    }
    test("CoExist onboarding: first run after a settings reset uses everywhere mode despite retained defaults") {
        withCoexistOnboardingDefaults { defaults in
            defaults.set(approvedCoexistApps, forKey: "coexistAppsOffered")
            defaults.set(true, forKey: "coexistOnboarding26Seen")
            defaults.set(false, forKey: "coexist")
            let settings = CoexistOnboarding.firstRunSettings(defaults: defaults, supported: true)
            check(defaults.bool(forKey: "coexist"), "the new settings use CoExist")
            expect(settings.applications.effectiveLeadMode, "everywhere")
            expect(settings.applications.leadBundles, approvedCoexistApps)
        }
    }
    test("Apps TurnOver reads preserves both assignment policies and foreground plug-in apps") {
        withCoexistOnboardingDefaults { defaults in
            var settings = CoexistOnboarding.firstRunSettings(defaults: defaults, supported: true)
            settings.applications.leadMode = "apps"
            let id = "org.example.Reader"
            let rows = SettingsBridge.readerApps(settings, front: (id, "Reader"))
            check(rows.contains { $0.bundle == id && $0.name == "Reader" }, "the unassigned foreground app is offered")
            check(!settings.applications.listedForTurnOver(id), "unassigned")
            check(SettingsBridge.changeReader(id, toTurnOver: true, settings: &settings), "assigned")
            let original = settings.applications.leadBundles
            settings.applications.leadMode = "everywhere"
            check(SettingsBridge.changeReader(id, toTurnOver: false, settings: &settings), "excluded")
            check(!settings.applications.listedForTurnOver(id), "VoiceOver gets it")
            check(SettingsBridge.readerApps(settings, front: nil).contains { $0.bundle == id }, "a saved exception is offered while the app is closed")
            expect(settings.applications.leadBundles, original)
            check(!SettingsBridge.changeReader(id, toTurnOver: false, settings: &settings), "idempotent")
            settings.applications.leadMode = "voiceover"
            check(!SettingsBridge.changeReader(id, toTurnOver: true, settings: &settings), "never override VoiceOver everywhere")
            expect(settings.applications.voiceOverBundles, [id], "VoiceOver everywhere preserves the exception")
        }
    }
    test("CoExist onboarding: an update gives newly listed apps once, never one given back to VoiceOver") {
        withCoexistOnboardingDefaults { defaults in
            var settings = CoexistOnboarding.firstRunSettings(defaults: defaults, supported: true)
            check(!CoexistOnboarding.addNewApps(to: &settings, defaults: defaults, supported: true), "nothing new straight after the welcome")
            settings.applications.leadMode = "apps"
            defaults.set(approvedCoexistApps, forKey: "coexistAppsOffered")
            // An app given back to VoiceOver, and an older list that lacked Music.
            settings.applications.leadBundles.removeAll { $0 == "com.apple.Music" || $0 == "com.apple.mail" }
            var offered = Set(defaults.stringArray(forKey: "coexistAppsOffered") ?? [])
            offered.remove("com.apple.Music")
            defaults.set(Array(offered), forKey: "coexistAppsOffered")
            check(!CoexistOnboarding.addNewApps(to: &settings, defaults: defaults, supported: true), "native updates respect assignments")
            check(!settings.applications.leadBundles.contains("com.apple.Music"), "native updates leave Music alone")
            settings.speech.useVoiceOver = false
            check(CoexistOnboarding.addNewApps(to: &settings, defaults: defaults, supported: true), "legacy update adds the new app")
            check(settings.applications.leadBundles.contains("com.apple.Music"), "Music added")
            check(!settings.applications.leadBundles.contains("com.apple.mail"), "Mail stays with VoiceOver")
            check(!CoexistOnboarding.addNewApps(to: &settings, defaults: defaults, supported: true), "once only")

            settings.applications.leadBundles = []
            defaults.set(Array(offered), forKey: "coexistAppsOffered")
            check(!CoexistOnboarding.addNewApps(to: &settings, defaults: defaults, supported: true), "a deliberately empty list stays empty")
            expect(settings.applications.leadBundles, [])
        }
    }
    test("CoExist onboarding: the update page is shown once to existing users from build 26") {
        withCoexistOnboardingDefaults { defaults in
            check(!CoexistOnboarding.takeUpdatePage(settingsExisted: false, build: "26", defaults: defaults, supported: true), "no settings file")
            check(!CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "25.3", defaults: defaults, supported: true), "before build 26")
            check(CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "26.1", defaults: defaults, supported: true), "existing user who first updates at a point build")
            check(!CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "26.1", defaults: defaults, supported: true), "already shown during this build")
            check(!CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "27", defaults: defaults, supported: true), "a later update never repeats it")
        }
    }
    test("CoExist onboarding: Alongside preserves the saved app lists, even an empty list") {
        withCoexistOnboardingDefaults { defaults in
            for bundles in [[], ["com.example.reader", "com.apple.Terminal"]] {
                var before = Config()
                before.applications.leadBundles = bundles
                before.applications.voiceOverBundles = ["com.apple.Safari"]
                before.applications.directApps = ["com.example.game"]
                before.applications.leadMode = "apps"
                before.applications.perAppReaders = true
                before.general.keyboardStyle = KeyboardStyle.jaws.rawValue
                guard let settings = CoexistOnboarding.settingsAfterUpdateChoice(useAlongside: true, defaults: defaults, supported: true, load: { before }) else {
                    Harness.fail("Alongside did not produce settings")
                    return
                }
                check(defaults.bool(forKey: "coexist"), "CoExist is enabled")
                expect(settings.applications.leadBundles, bundles)
                expect(settings.applications.voiceOverBundles, before.applications.voiceOverBundles)
                expect(settings.applications.directApps, before.applications.directApps)
                expect(settings.applications.effectiveLeadMode, "apps")
                check(settings.applications.switchesAsAppsChange, "automatically switch readers")
                expect(settings.general.style, .jaws)
            }
        }
    }
    test("CoExist onboarding: Alongside preserves the everywhere exception list and manual switching") {
        withCoexistOnboardingDefaults { defaults in
            for perAppReaders in [false, true] {
                var before = Config()
                before.applications.perAppReaders = perAppReaders
                before.applications.automaticHandOver = false
                before.applications.leadMode = "everywhere"
                before.applications.leadBundles = ["com.example.stale"]
                before.applications.voiceOverBundles = ["com.apple.Safari"]
                guard var settings = CoexistOnboarding.settingsAfterUpdateChoice(useAlongside: true, defaults: defaults, supported: true, load: { before }) else {
                    Harness.fail("Alongside did not produce settings")
                    return
                }
                expect(settings.applications.effectiveLeadMode, "everywhere")
                expect(settings.applications.perAppReaders, perAppReaders)
                expect(settings.applications.leadBundles, before.applications.leadBundles)
                expect(settings.applications.voiceOverBundles, before.applications.voiceOverBundles)
                check(!settings.applications.switchesAsAppsChange, "the existing manual switching choice stays in effect")
                check(!CoexistOnboarding.addNewApps(to: &settings, defaults: defaults, supported: true),
                      "every current app has already been offered")
            }
        }
    }
    test("CoExist onboarding: On Its Own keeps per-app readers and saved assignments") {
        withCoexistOnboardingDefaults { defaults in
            for perAppReaders in [false, true] {
                var before = Config()
                before.applications.perAppReaders = perAppReaders
                before.applications.automaticHandOver = false
                before.applications.leadMode = "apps"
                before.applications.leadBundles = []
                before.applications.voiceOverBundles = ["com.apple.Safari"]
                before.applications.directApps = ["com.example.game"]
                defaults.set(true, forKey: "coexist")
                guard let settings = CoexistOnboarding.settingsAfterUpdateChoice(useAlongside: false, defaults: defaults, supported: true, load: { before }) else {
                    Harness.fail("On Its Own did not produce settings")
                    return
                }
                check(!defaults.bool(forKey: "coexist"), "CoExist is off")
                expect(settings.applications.perAppReaders, perAppReaders)
                expect(settings.applications.effectiveLeadMode, before.applications.effectiveLeadMode)
                expect(settings.applications.automaticHandOver, before.applications.automaticHandOver)
                expect(settings.applications.leadMode, before.applications.leadMode)
                expect(settings.applications.leadBundles, before.applications.leadBundles)
                expect(settings.applications.voiceOverBundles, before.applications.voiceOverBundles)
                expect(settings.applications.directApps, before.applications.directApps)
            }
        }
    }
    test("CoExist onboarding: older macOS uses normal first-run settings and skips the migration") {
        withCoexistOnboardingDefaults { defaults in
            let settings = CoexistOnboarding.firstRunSettings(defaults: defaults, supported: false)
            check(defaults.object(forKey: "coexist") == nil, "first run does not write CoExist")
            expect(settings.applications.leadBundles, Config().applications.leadBundles)
            check(!settings.applications.perAppReaders, "first run uses the normal reader policy")
            check(!CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "26", defaults: defaults, supported: false),
                  "the CoExist update page is unavailable")
            check(CoexistOnboarding.takeUpdatePage(settingsExisted: true, build: "26", defaults: defaults, supported: true),
                  "skipping on older macOS does not mark the page as seen")
            let migration = CoexistOnboarding.settingsAfterUpdateChoice(useAlongside: true, defaults: defaults, supported: false) {
                Harness.fail("older macOS cannot apply an Alongside migration")
                return Config()
            }
            check(migration == nil, "no settings to write")
        }
    }
    test("lead policy: the three modes, the hand switch and games, as a table") {
        typealias I = LeadPolicy.Inputs
        func i(game: Bool = false, pin: Bool? = nil, mode: String = "apps", supported: Bool = true, vo: Bool = false, listed: Bool = false, excluded: Bool = false) -> I {
            I(gameLeads: game, pin: pin, leadMode: mode, supported: supported, inVoiceOverList: vo, inLeadList: listed,
              explicitlyWithVoiceOver: excluded)
        }
        let table: [(String, I, Bool)] = [
            ("apps mode, a supported app in the list", i(listed: true), true),
            ("apps mode, a supported app not in the list", i(), false),
            ("apps mode, an unsupported app", i(supported: false, listed: true), false),
            ("apps mode, an unsupported app switched on by hand", i(pin: true, supported: false), true),
            ("a listed app switched off by hand", i(pin: false, listed: true), false),
            ("everywhere: an unsupported app", i(mode: "everywhere", supported: false), true),
            ("everywhere: an app given to VoiceOver", i(mode: "everywhere", vo: true), false),
            ("everywhere: given to VoiceOver but switched on by hand", i(pin: true, mode: "everywhere", vo: true), true),
            ("VoiceOver everywhere: even a listed app", i(mode: "voiceover", listed: true), false),
            ("VoiceOver everywhere: even a game", i(game: true, mode: "voiceover"), false),
            ("a game in apps mode", i(game: true, supported: false), true),
            ("a game switched off by hand", i(game: true, pin: false), false),
            ("an everywhere game given to VoiceOver", i(game: true, mode: "everywhere", vo: true), false),
            ("a selected-mode game given to VoiceOver", i(game: true, excluded: true), false),
            ("a selected-mode game ignores the dormant everywhere list", i(game: true, vo: true), true),
        ]
        for (what, inputs, want) in table { expect(LeadPolicy.leads(inputs), want, what) }
    }
    test("Reader preferences: an explicit game exclusion in Apps mode survives settings reload") {
        let steam = Games.steamBundle
        var apps = Config.Applications()
        apps.perAppReaders = true
        apps.leadMode = "apps"
        check(!apps.explicitlyWithVoiceOver(steam), "a game never assigned has no explicit choice")
        apps.give(steam, toTurnOver: false)
        do {
            apps = try JSONDecoder().decode(Config.Applications.self, from: JSONEncoder().encode(apps))
        } catch {
            Harness.fail("Game reader choice could not round-trip: \(error)")
        }
        check(apps.explicitlyWithVoiceOver(steam), "an explicit refusal is decoded")
        apps.leadMode = "everywhere"
        check(!apps.explicitlyWithVoiceOver(steam), "the two modes keep distinct assignments")
        apps.leadMode = "apps"
        apps.give(steam, toTurnOver: true)
        check(!apps.explicitlyWithVoiceOver(steam), "a later choice clears the refusal")
        check(apps.listedForTurnOver(steam), "the game is now on the TurnOver list")
    }
    test("CoExist: only Steam, Steam Helper, and game keys can switch VoiceOver off") {
        for bundle in ["com.valvesoftware.steam", "com.valvesoftware.steam.helper", "com.notproton.launcher.12345", "game:12345"] {
            check(LeadPolicy.turnsVoiceOverOff(bundle: bundle), "\(bundle) can switch VoiceOver off")
        }
        for bundle in ["com.apple.finder", "com.example.other"] {
            check(!LeadPolicy.turnsVoiceOverOff(bundle: bundle), "\(bundle) keeps ordinary CoExist behavior")
        }
    }
    test("Steam Activity: only the dedicated navigation profile with tracking disabled qualifies") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "profile-" + UUID().uuidString
        let both = [Games.steamBundle, Games.steamHelperBundle]
        func write(_ plist: [String: Any], _ file: String) throws {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                .write(to: dir.appendingPathComponent(file + ".plist"))
        }
        @MainActor func install(_ apps: [String], mask: Int = 8, name: String = "TurnOver Steam", overlap: Bool = false) throws {
            var profiles: [String: [String: Any]] = [id: ["profileName": name, "profileMask": mask, "profileApps": apps]]
            if overlap { profiles["other"] = ["profileApps": [Games.steamHelperBundle]] }
            try write(["allProfiles": profiles], "master")
        }
        @MainActor func ready() -> Bool { VoiceOverSettings.steamNavigationActivity(in: dir) }
        check(!ready(), "missing settings retain the fallback")
        try install(both)
        check(!ready(), "a missing Activity file is not proof")
        try write(["SCRCUserDefaultsCursorTrackingEnabled": true], id)
        check(!ready(), "tracking on")
        try write(["SCRCUserDefaultsCursorTrackingEnabled": false], id)
        check(ready(), "both Steam processes use navigation only")
        try install([Games.steamBundle])
        check(!ready(), "Big Picture is missing")
        try install(both, mask: 10)
        check(!ready(), "a speech override cannot opt in")
        try install(both, name: "Personal")
        check(!ready(), "respect a different Activity")
        try install(both, overlap: true)
        check(!ready(), "ambiguous assignments cannot opt in")
        check(!VoiceOverSettings.steamNavigationActivity(in: dir, confirmedLocally: true), "readable conflicts win over a local trial")
    }
    test("Steam Activity: a local confirmation covers only an access denial") {
        for confirmed in [true, false] {
            for code in [CocoaError.Code.fileReadNoPermission, .fileReadNoSuchFile, .fileReadCorruptFile] {
                let allowed = VoiceOverSettings.steamNavigationActivity(confirmedLocally: confirmed) { _ in throw CocoaError(code) }
                expect(allowed, confirmed && code == .fileReadNoPermission, "only a verified trial without permission")
            }
        }
    }
    test("Steam Activity: keep VoiceOver for Steam and restore only our own game switch") {
        for bundle in [Games.steamBundle, Games.steamHelperBundle] {
            for leads in [true, false] {
                @MainActor func change(on: Bool, ours: Bool) -> Bool? {
                    LeadPolicy.coexistToggle(bundle: bundle, turnOverLeads: leads, voiceOverEnabled: on,
                                             offForApp: ours, steamActivity: true)
                }
                expect(change(on: true, ours: false), nil, "keep the running voice")
                expect(change(on: false, ours: false), nil, "manual off stays off")
                expect(change(on: false, ours: true), true, "returning from a game restores VoiceOver")
            }
        }
        expect(LeadPolicy.coexistToggle(bundle: "game:12345", turnOverLeads: true, voiceOverEnabled: true,
                                        offForApp: false, steamActivity: true), false, "games still switch off")
    }
    test("CoExist: leaving a game restores the voice TurnOver uses without undoing manual off") {
        for ours in [false, true] {
            for on in [false, true] {
                for bundle in ["com.openai.codex", Games.steamBundle, "game:12345"] {
                    let toggle = LeadPolicy.coexistToggle(bundle: bundle, turnOverLeads: true, voiceOverEnabled: on,
                                                          offForApp: ours, usesVoiceOverSpeech: true)
                    let expected: Bool? = ours && !on ? true : nil
                    expect(toggle, expected, "Steam and games keep the selected voice")
                }
            }
        }
    }
    test("CoExist: Steam, Steam Helper, and a game share one VoiceOver-off period") {
        let visits: [(bundle: String, turnOverLeads: Bool, toggle: Bool?)] = [
            ("com.valvesoftware.steam", true, false),
            ("com.valvesoftware.steam.helper", true, nil),
            ("game:12345", true, nil),
            ("com.apple.finder", false, true),
        ]
        var voiceOverEnabled = true
        var offForApp = false
        for visit in visits {
            let toggle = LeadPolicy.coexistToggle(bundle: visit.bundle, turnOverLeads: visit.turnOverLeads,
                                                  voiceOverEnabled: voiceOverEnabled, offForApp: offForApp)
            expect(toggle, visit.toggle, "\(visit.bundle) requests the expected VoiceOver switch")
            if let toggle {
                voiceOverEnabled = toggle
                offForApp = !toggle
            }
        }
    }
    test("CoExist: native VoiceOver switching respects the lead and preserves manual off") {
        let cases: [(String, String, Bool, Bool)] = [
            ("VoiceOver leads in Steam", "com.valvesoftware.steam", false, true),
            ("TurnOver leads in Finder with VoiceOver enabled", "com.apple.finder", true, true),
            ("VoiceOver is manually off when entering Steam", "com.valvesoftware.steam", true, false),
            ("VoiceOver stays manually off on returning to Finder", "com.apple.finder", false, false),
        ]
        for (description, bundle, turnOverLeads, voiceOverEnabled) in cases {
            expect(LeadPolicy.coexistToggle(bundle: bundle, turnOverLeads: turnOverLeads,
                                            voiceOverEnabled: voiceOverEnabled, offForApp: false), nil, description)
        }
        expect(LeadPolicy.coexistToggle(bundle: Games.steamHelperBundle, turnOverLeads: false,
                                        voiceOverEnabled: false, offForApp: true), true,
               "a listed app assigned to VoiceOver gets it back")
        expect(LeadPolicy.coexistToggle(bundle: "com.apple.finder", turnOverLeads: true,
                                        voiceOverEnabled: false, offForApp: true), nil,
               "an ordinary TurnOver app keeps VoiceOver off after a game, until an app VoiceOver reads")
    }
    test("game put-back: VoiceOver quitting allows one return within six seconds unless the user acted") {
        let initial = GameInputSnapshot(keys: 7)
        var armed: GameInputSnapshot? = initial
        let posted = GameInputSnapshot(readerKey: Date(), keys: 7)
        check(GamePutBack.takeAfterVoiceOverQuit(inputAtToggle: &armed, secondsSinceToggle: 5.99, input: posted),
              "a posted shortcut does not count as a hardware key")
        check(!GamePutBack.takeAfterVoiceOverQuit(inputAtToggle: &armed, secondsSinceToggle: 5.99, input: posted),
              "a second activation cannot use the same quit")
        for (seconds, input) in [(6.0, initial), (0.6, GameInputSnapshot(keys: 8)),
                                 (0.6, GameInputSnapshot(keys: 7, leftClicks: 1))] {
            armed = initial
            check(!GamePutBack.takeAfterVoiceOverQuit(inputAtToggle: &armed, secondsSinceToggle: seconds, input: input),
                  "expiry, a hardware key or a click lets the foreground change stand")
        }
    }
    test("game put-back: automatic Finder and Steam switches under CoExist, as a table") {
        func inputs(
            _ target: GamePutBack.Target = .steamGame,
            _ newcomer: GamePutBack.Newcomer = .finder,
            seconds: TimeInterval = 0.65,
            key: Bool = false,
            coexist: Bool = true,
            putBacks: Int = 0,
            requestAge: TimeInterval? = nil
        ) -> GamePutBack.Inputs {
            GamePutBack.Inputs(target: target, newcomer: newcomer, secondsSinceGame: seconds,
                               keySinceGame: key, coexistOn: coexist,
                               putBacksInWindow: putBacks, secondsSinceRequest: requestAge)
        }
        let table: [(String, GamePutBack.Inputs, GamePutBack.Decision)] = [
            ("Finder takes over from a Steam game", inputs(), .putBack),
            ("Finder takes over from Big Picture at 0.59 s", inputs(.bigPicture, seconds: 0.59), .putBack),
            ("Finder takes over from Big Picture at 1.6 s", inputs(.bigPicture, seconds: 1.6), .putBack),
            ("Finder takes over from another game at 2.5 s", inputs(.otherGame, seconds: 2.5), .putBack),
            ("Finder takes over after 2.5 s", inputs(seconds: 2.51), .leave),
            ("Finder's timestamp is earlier than the game's", inputs(seconds: -0.01), .leave),
            ("Steam takes over from a Steam game at 2.5 s", inputs(.steamGame, .steam, seconds: 2.5), .putBack),
            ("Steam Helper takes over from a Steam game at 0.359 s",
             inputs(.steamGame, .steamHelper, seconds: 0.359), .putBack),
            ("Steam follows 0.003 s after the Steam Helper put-back request",
             inputs(.steamGame, .steam, seconds: 0.362, putBacks: 1, requestAge: 0.003), .waiting),
            ("Steam Helper follows again 0.035 s after the put-back request",
             inputs(.steamGame, .steamHelper, seconds: 0.394, putBacks: 1, requestAge: 0.035), .waiting),
            ("In trial 16, Finder follows the game by 1.99 s and Steam Helper by 1.6 s",
             inputs(seconds: 1.995, putBacks: 1, requestAge: 1.636), .putBack),
            ("Steam takes over from another game", inputs(.otherGame, .steam), .leave),
            ("Steam Helper takes over from another game", inputs(.otherGame, .steamHelper), .leave),
            ("An unrelated app takes over from a Steam game", inputs(.steamGame, .other), .leave),
            ("A key was pressed before Finder came forward", inputs(key: true), .leave),
            ("A key was pressed before Steam came forward", inputs(.steamGame, .steam, key: true), .leave),
            ("CoExist is off", inputs(coexist: false), .leave),
            ("The second put-back in 10 s is allowed", inputs(putBacks: 1), .putBack),
            ("The third put-back in 10 s reaches the limit", inputs(putBacks: 2), .limitReached),
            ("Finder comes forward during a Steam game's put-back", inputs(putBacks: 1, requestAge: 0.2), .waiting),
            ("Steam comes forward at the end of the 0.25 s wait",
             inputs(.steamGame, .steam, putBacks: 1, requestAge: 0.25), .putBack),
            ("An unrelated app comes forward during a Steam game's put-back",
             inputs(.steamGame, .other, putBacks: 1, requestAge: 0.2), .leave),
            ("A key takes priority over waiting", inputs(key: true, putBacks: 1, requestAge: 0.2), .leave),
            ("Steam comes forward from Big Picture without a Finder put-back", inputs(.bigPicture, .steam), .leave),
            ("Steam answers Big Picture's Finder put-back within 2 s",
             inputs(.bigPicture, .steam, seconds: 2.5, putBacks: 1, requestAge: 1.9), .raiseBigPicture),
            ("Steam answers Big Picture's Finder put-back after the game window but within 2 s of the request",
             inputs(.bigPicture, .steam, seconds: 2.51, putBacks: 1, requestAge: 1.9), .raiseBigPicture),
            ("Steam answers Big Picture's Finder put-back at the request timestamp",
             inputs(.bigPicture, .steam, putBacks: 1, requestAge: 0), .raiseBigPicture),
            ("Steam's timestamp precedes Big Picture's Finder put-back request",
             inputs(.bigPicture, .steam, putBacks: 1, requestAge: -0.01), .leave),
            ("Steam answers Big Picture's Finder put-back at 2 s",
             inputs(.bigPicture, .steam, seconds: 2.5, putBacks: 1, requestAge: 2), .leave),
            ("Steam Helper is ineligible to answer Big Picture's Finder put-back",
             inputs(.bigPicture, .steamHelper, putBacks: 1, requestAge: 0.1), .leave),
            ("A key was pressed before Steam answered Big Picture's Finder put-back",
             inputs(.bigPicture, .steam, key: true, putBacks: 1, requestAge: 0.1), .leave),
            ("CoExist is off when Steam answers Big Picture's Finder put-back",
             inputs(.bigPicture, .steam, coexist: false, putBacks: 1, requestAge: 0.1), .leave),
            ("Raising Big Picture would be the third request in 10 s",
             inputs(.bigPicture, .steam, putBacks: 2, requestAge: 0.1), .limitReached),
        ]
        for (what, inputs, want) in table { check(GamePutBack.decide(inputs) == want, what) }
    }
    test("game put-back: Steam ancestry checks the parents and stops after eight hops") {
        let parents: [pid_t: pid_t] = [10: 20, 20: 30]
        check(GamePutBack.hasSteamAncestor(10, clients: [30], parent: { parents[$0] }),
              "Steam launched the game through an intermediate process")
        check(!GamePutBack.hasSteamAncestor(10, clients: [10], parent: { parents[$0] }),
              "The process itself does not count as an ancestor")
        check(!GamePutBack.hasSteamAncestor(10, clients: [40], parent: { parents[$0] }),
              "Steam is absent from the known parent chain")
        check(!GamePutBack.hasSteamAncestor(10, clients: [30], parent: { _ in nil }),
              "The first parent is unavailable")
        check(GamePutBack.hasSteamAncestor(10, clients: [18], parent: { $0 + 1 }),
              "The eighth parent counts")
        check(!GamePutBack.hasSteamAncestor(10, clients: [19], parent: { $0 + 1 }),
              "The ninth parent is beyond the search")
    }
    test("game put-back: Steam Play needs a fresh launch after Enter during the current Steam visit") {
        let now = Date(timeIntervalSince1970: 100)
        func matches(frontAge: TimeInterval? = 10, enterAge: TimeInterval? = 2, launchAge: TimeInterval? = 1) -> Bool {
            GamePutBack.matchesPlayLaunch(steamFrontSince: frontAge.map { now.addingTimeInterval(-$0) },
                                          enterAt: enterAge.map { now.addingTimeInterval(-$0) },
                                          launchedAt: launchAge.map { now.addingTimeInterval(-$0) },
                                          now: now)
        }
        check(matches(), "A fresh launch follows Enter during the current Steam visit")
        check(!matches(frontAge: nil), "Steam had no active visit")
        check(!matches(enterAge: nil), "There was no Enter keypress")
        check(!matches(launchAge: nil), "The process has no known launch time")
        check(!matches(frontAge: 1.5), "Enter was pressed before the current Steam visit")
        check(matches(enterAge: 3), "Enter at the three-second boundary still counts")
        check(!matches(enterAge: 3.1), "Enter is older than the three-second window")
        check(!matches(launchAge: 2.5), "The process was already running before Enter")
        check(!matches(enterAge: 5, launchAge: 4), "The process and Enter are both stale")
        check(!matches(launchAge: -0.1), "The reported launch is in the future")
    }
    struct GameActivationTrial {
        var activations = GameActivations<String>()
        var input = GameInputSnapshot()

        @discardableResult
        mutating func activate(_ app: String, at seconds: TimeInterval, blankClient: Bool = false,
                               launch: ((Date?, Date) -> GamePutBack.LaunchEvidence)? = nil) -> GamePutBack.Decision {
            let newcomer: GamePutBack.Newcomer
            switch app {
            case "Steam": newcomer = .steam
            case "Steam Helper": newcomer = .steamHelper
            case "Finder": newcomer = .finder
            default: newcomer = .other
            }
            let now = Date(timeIntervalSince1970: 100 + seconds)
            let decision = activations.activate(app, newcomer: newcomer, at: now, input: input,
                gameLeads: newcomer == .steam || newcomer == .steamHelper,
                blankSteamOverBigPicture: blankClient, launchEvidence: { since in launch?(since, now) ?? (app == "Game" ? .steamAncestor : .none) })
            if decision == .putBack || decision == .raiseBigPicture {
                activations.didRequest(at: now, raiseBigPicture: decision == .raiseBigPicture)
            }
            return decision
        }
    }
    test("game put-back: a blank Steam client displaced Big Picture on both returns") {
        var first = GameActivationTrial()
        first.activate("Steam", at: 0)
        first.activate("Steam Helper", at: 0.118)
        var named = first
        expect(named.activate("Steam", at: 0.286), .leave, "A real Steam window stays in front")
        var late = first
        expect(late.activate("Steam", at: 0.7, blankClient: true), .leave, "Only an immediate bounce qualifies")
        for input in [GameInputSnapshot(keys: 1), GameInputSnapshot(leftClicks: 1), GameInputSnapshot(commandDown: true)] {
            var user = first
            user.input = input
            expect(user.activate("Steam", at: 0.286, blankClient: true), .leave, "User input wins")
        }
        expect(first.activate("Steam", at: 0.286, blankClient: true), .putBack, "Direct bounce after 168 ms")
        expect(first.activations.visit?.app, "Steam Helper", "Keep the arrow keys with Big Picture")
        var second = GameActivationTrial()
        second.activate("Steam", at: 0)
        expect(second.activate("Finder", at: 0.709), .putBack, "Finder interrupted the client")
        second.activate("Steam Helper", at: 0.815)
        expect(second.activate("Steam", at: 1.019, blankClient: true), .putBack, "Bounce after 204 ms")
        expect(second.activate("Steam", at: 1.1, blankClient: true), .limitReached, "Stop at two corrections")
    }
    test("game put-back: restore Big Picture after Command-Tab from Claude and a Finder grab") {
        // 11 Dec 2026, trial 17: Finder took the front 0.614 s after Big Picture with VoiceOver off.
        var trial = GameActivationTrial()
        trial.activate("Claude", at: -1)
        let steamArrival = GameInputSnapshot(keys: 1, modifiers: 1, commandDown: true, secondsSinceKeyOrClick: 0.393)
        let commandReleased = GameInputSnapshot(keys: 1, modifiers: 2, secondsSinceKeyOrClick: 0.060)
        trial.input = steamArrival
        trial.activate("Steam", at: 0.393)
        trial.input = commandReleased
        trial.activate("Steam Helper", at: 0.514)
        expect(trial.activations.visit?.target, .bigPicture, "Steam Helper is the Big Picture target")
        check(!commandReleased.acted(since: steamArrival), "Releasing Command completes the switch")

        var anotherModifier = trial
        anotherModifier.input = GameInputSnapshot(keys: 1, modifiers: 3, modifierDown: true)
        expect(anotherModifier.activate("Finder", at: 1.128), .leave, "A further modifier still held lets Finder take focus")

        trial.input = GameInputSnapshot(keys: 1, modifiers: 2, secondsSinceKeyOrClick: 0.674)
        expect(trial.activate("Finder", at: 1.128), .putBack, "Finder took over without further input")
        expect(trial.activations.visit?.app, "Steam Helper", "Put Steam Helper back in front")
    }
    test("game put-back: a key carries through rapid Steam switches but a later visit can put Big Picture back") {
        var trial = GameActivationTrial()
        trial.activate("Steam Helper", at: 0)
        trial.input = GameInputSnapshot(keys: 1)
        expect(trial.activate("Steam", at: 0.1), .leave, "The key lets Steam take focus")
        var later = trial
        trial.activate("Steam Helper", at: 0.2)
        expect(trial.activate("Finder", at: 0.3), .leave, "The Helper still respects the key")
        later.activate("Steam Helper", at: 1.4)
        expect(later.activate("Finder", at: 1.5), .putBack, "A later Helper visit uses the current input counts")
    }
    test("game put-back: Finder's self-grab returns to the Big Picture the user chose while a game runs") {
        var trial = GameActivationTrial()
        trial.activate("Game", at: 0)
        trial.input = GameInputSnapshot(keys: 1, modifiers: 1, commandDown: true)
        expect(trial.activate("Steam", at: 0.1), .leave, "Command-Tab lets Steam take focus")
        trial.input = GameInputSnapshot(keys: 1, modifiers: 2)
        trial.activate("Steam Helper", at: 0.2)
        expect(trial.activate("Finder", at: 0.8), .putBack, "Finder took the front without further input")
        expect(trial.activations.visit?.app, "Steam Helper", "The return target is the chosen Big Picture")
        expect(trial.activations.launchedGame?.app, "Game", "Switching away keeps the confirmed launch")
    }
    test("game put-back: old gameplay keys do not let Big Picture put itself back over a confirmed game") {
        var trial = GameActivationTrial()
        trial.activate("Game", at: 0)
        trial.input = GameInputSnapshot(keys: 120, secondsSinceKeyOrClick: 8)
        expect(trial.activate("Steam Helper", at: 60), .leave, "Big Picture came forward without recent input")
        expect(trial.activate("Finder", at: 60.6), .leave, "Keys pressed during the game never chose Big Picture")
    }
    test("game put-back: a click 0.3 seconds before Steam arrives chooses Big Picture through the bounce") {
        for (left, right) in [(UInt32(1), UInt32(0)), (0, 1)] {
            var trial = GameActivationTrial()
            trial.activate("Game", at: 0)
            trial.input = GameInputSnapshot(leftClicks: left, rightClicks: right, secondsSinceKeyOrClick: 0.3)
            expect(trial.activate("Steam", at: 3), .leave, "The Dock click lets Steam take focus")
            trial.input = GameInputSnapshot(leftClicks: left, rightClicks: right, secondsSinceKeyOrClick: 0.7)
            trial.activate("Steam Helper", at: 3.4)
            trial.input = GameInputSnapshot(leftClicks: left, rightClicks: right, secondsSinceKeyOrClick: 1.3)
            expect(trial.activate("Finder", at: 4), .putBack, "The click still counts when Finder takes focus")
            expect(trial.activations.visit?.app, "Steam Helper", "Restore Big Picture")
        }
    }
    test("game put-back: keys two seconds before Steam arrives do not choose Big Picture") {
        var trial = GameActivationTrial()
        trial.activate("Game", at: 0)
        trial.input = GameInputSnapshot(keys: 1, secondsSinceKeyOrClick: 2)
        trial.activate("Steam", at: 3)
        trial.activate("Steam Helper", at: 3.1)
        expect(trial.activate("Finder", at: 3.8), .leave, "The user never chose Steam")
    }
    test("game put-back: unsolicited Steam and Helper arrivals keep the confirmed game as the return target") {
        var trial = GameActivationTrial()
        trial.activate("Game", at: 0)
        expect(trial.activate("Steam Helper", at: 0.36), .putBack, "The Helper initiates the return to the game")
        expect(trial.activate("Steam", at: 0.37), .waiting, "Steam cannot replace the game during the return")
        expect(trial.activate("Steam Helper", at: 0.39), .waiting, "The Helper cannot replace the game either")
        expect(trial.activations.visit?.app, "Game", "The game remains the return target")
        trial.activate("Game", at: 0.5)
        expect(trial.activate("Finder", at: 1.99), .putBack, "The confirmed return preserves the game visit")
    }
    test("game put-back: Play timing excludes known apps and its fallback lasts only for the visit") {
        for (app, browser, known) in [("Browser", true, false), ("Known app", false, true), ("Unknown app", false, false)] {
            var trial = GameActivationTrial()
            trial.activate("Steam", at: 0)
            let enter = Date(timeIntervalSince1970: 100.05)
            trial.input = GameInputSnapshot(readerKey: enter, keys: 1)
            trial.activate(app, at: 0.2) { since, now in
                GamePutBack.playLaunchEvidence(steamFrontSince: since, enterAt: enter, launchedAt: enter.addingTimeInterval(0.05),
                                               now: now, knownRegularApp: known, isDefaultBrowser: browser)
            }
            if browser || known {
                expect(trial.activations.visit?.app, nil, "\(app) does not qualify on Play timing")
                expect(trial.activations.launchedGame?.app, nil, "\(app) is never remembered as a game")
                trial.activate("Steam Helper", at: 0.5)
                expect(trial.activate("Finder", at: 1.1), .putBack, "The ordinary app leaves Big Picture's Finder guard available")
            } else {
                expect(trial.activations.visit?.app, app, "The unknown app qualifies during the Play launch visit")
                expect(trial.activations.launchedGame?.app, nil, "Timing alone never sets the running game")
                expect(trial.activate("Finder", at: 0.25), .putBack, "The current fallback visit can put the app back")
                trial.activate("Text Editor", at: 0.3)
                expect(trial.activations.launchedGame?.app, nil, "The fallback is forgotten when its visit ends")
                trial.activate(app, at: 0.4)
                expect(trial.activations.visit?.app, nil, "A later visit needs new launch evidence")
            }
        }
    }
    test("game put-back: Steam stays in front when a game quits on either side of the activation notice") {
        for terminationFirst in [true, false] {
            var trial = GameActivationTrial()
            trial.activate("Game", at: 0)
            trial.input = GameInputSnapshot(keys: 1, modifiers: 2)
            if terminationFirst { trial.activations.terminated("Game") }
            expect(trial.activate("Steam", at: 0.1), .leave, "Command-Q lets Steam take focus")
            if !terminationFirst { trial.activations.terminated("Game") }
            expect(trial.activations.visit?.app, "Steam", "The game's termination leaves the Steam visit in place")
            expect(trial.activations.launchedGame?.app, nil, "The game's termination clears the launch")
            trial.activate("Steam Helper", at: 0.2)
            var switchAway = trial
            expect(trial.activate("Finder", at: 0.8), .putBack, "Big Picture is protected after the game quits")
            expect(trial.activations.visit?.app, "Steam Helper", "Restore Big Picture")
            switchAway.input = GameInputSnapshot(keys: 2, modifiers: 4)
            switchAway.activate("Steam", at: 0.3)
            expect(switchAway.activate("Finder", at: 0.4), .leave, "Command-Tab through Steam can choose Finder")
            expect(switchAway.activations.visit?.app, nil, "The switch away ends the Steam visit")
        }
    }
    test("game put-back: either mouse button lets a new app take focus") {
        for click in [GameInputSnapshot(leftClicks: 1), GameInputSnapshot(rightClicks: 1)] {
            var trial = GameActivationTrial()
            trial.activate("Game", at: 0)
            trial.input = click
            expect(trial.activate("Finder", at: 0.1), .leave, "A click lets Finder take focus")
            expect(trial.activations.visit?.app, nil, "Finder ends the game visit")
        }
    }
    test("game put-back: Steam may answer Big Picture after the original visit window") {
        var trial = GameActivationTrial()
        trial.activate("Steam Helper", at: 0)
        expect(trial.activate("Finder", at: 2), .putBack, "Finder starts the put-back within the visit window")
        expect(trial.activate("Steam", at: 3), .raiseBigPicture, "Steam answers within the request window")
    }
    test("game put-back: a fresh Steam selection earns a new focus recovery allowance") {
        var trial = GameActivationTrial()
        trial.activate("Steam Helper", at: 0)
        expect(trial.activate("Finder", at: 0.6), .putBack)
        expect(trial.activate("Steam", at: 0.7), .raiseBigPicture)
        trial.activate("Steam Helper", at: 0.8)
        expect(trial.activate("Finder", at: 1.4), .limitReached)
        var automatic = trial
        automatic.activate("Steam Helper", at: 2)
        expect(automatic.activate("Finder", at: 2.6), .limitReached, "An automatic bounce does not reset the allowance")
        trial.input = GameInputSnapshot(keys: 1, secondsSinceKeyOrClick: 0.1)
        trial.activate("Steam", at: 3)
        trial.activate("Steam Helper", at: 3.1)
        expect(trial.activate("Finder", at: 3.7), .putBack, "A new user selection can recover again")
    }
    test("game put-back: the activation decision reports when the request limit ends a visit") {
        var trial = GameActivationTrial()
        trial.activate("Steam Helper", at: 0)
        expect(trial.activate("Finder", at: 0.6), .putBack, "Finder triggers the first request")
        trial.activate("Steam Helper", at: 0.7)
        expect(trial.activate("Finder", at: 1.3), .putBack, "Finder triggers the second request")
        trial.activate("Steam Helper", at: 1.4)
        expect(trial.activate("Finder", at: 2), .limitReached, "The third grab is reported as reaching the limit")
        expect(trial.activations.visit?.app, nil, "The limit lets Finder end the visit")
    }
    test("speech: a capital's pitch is used up by the next utterance even when nothing is said") {
        Speech.mode = .off
        Speech.speakMessage(Speech.capitalMark + "A")
        check(!Speech.testPitchPending, "the raised pitch was taken, not left for the next utterance")
    }
    test("speech: a focus within 0.4 s of another drops only once the new focus has words") {
        Speech.testResetFocusTiming()
        Speech.focusMoving()
        check(!Speech.testDropForFocusPending, "the first focus drops nothing")
        Speech.focusMoving()
        check(Speech.testDropForFocusPending, "the second, at once, waits to drop")
        Speech.speakMessage("not a focus")
        check(Speech.testDropForFocusPending, "a message is not the focus's words; still waiting")
    }
    test("TurnOver Key: a TurnOver started and quit between two looks lets its quit go, so the key quits the next one") {
        // TurnOver Key looks once a second. Between two looks, Command Control Period starts TurnOver 101 and quits it:
        // no look ever has 101 (the maintainer, 28 Oct 2026).
        var watch = ReaderWatch(seen: [])
        watch.quit(101)
        expect(watch.look([]), .init(quit: true), "101 gone, never seen: its quit")
        check(!watch.isQuitting(102), "the next TurnOver, 102, is not taken for one going: Command Control Period quits it")
        expect(watch.look([102]), .init(), "102 started")
        expect(watch.look([]), .init(stopped: true), "102 gone with no quit: a crash, so the restart's check runs")
        // The same with TurnOver's own notice as it quits (the menu, Command Q), which names no process.
        watch = ReaderWatch(seen: [])
        watch.quitAnnounced(running: [103])
        expect(watch.look([]), .init(quit: true), "103 gone, never seen: its quit")
        check(!watch.isQuitting(104), "the next TurnOver, 104, is not taken for one going")
    }
    test("TurnOver Key: an end is seen even when the next TurnOver starts within the same second") {
        var watch = ReaderWatch(seen: [101])
        watch.quit(101)
        expect(watch.look([102]), .init(quit: true), "101 quit, and 102 started before the next look")
        check(!watch.isQuitting(102), "102 is not going")
        expect(watch.look([103]), .init(stopped: true), "102 crashed, and 103 started before the next look")
    }
    test("focus: a system agent with no window on screen is not where the keys go (Spotlight's hidden panel, 31 Oct 2026)") {
        // What, the bundle, a window of it on screen, set aside, the window list asked.
        let table: [(String, String?, Bool, Bool, Bool)] = [
            ("Spotlight's panel closed (Siri AI)", "com.apple.campo", false, true, true),
            ("Spotlight's panel open", "com.apple.campo", true, false, true),
            ("Notification Centre closed, nothing of it on screen (a reviewer's Mac, 6 Nov 2026)", "com.apple.notificationcenterui", false, true, true),
            ("Notification Centre with widgets on the desktop, which are its windows on screen (7 Nov 2026)", "com.apple.notificationcenterui", true, false, true),
            ("Control Center closed", "com.apple.controlcenter", false, true, true),
            ("the Dock: its window is always on screen, so it is not asked", "com.apple.dock", false, false, false),
            ("an ordinary app with no window: the background rule's business", "com.apple.TextEdit", false, false, false),
            ("no bundle identifier", nil, false, false, false),
        ]
        for (what, bundle, onScreen, ignored, listAsked) in table {
            var asked = false
            expect(AXHandler.ignoresHiddenAgent(bundleID: bundle, windowOnScreen: { asked = true; return onScreen }()), ignored, what)
            expect(asked, listAsked, "\(what): the window list \(listAsked ? "is" : "is not") asked")
        }
    }
    test("focus: a window list that can't be read counts as on screen, so no agent's focus is set aside for it (6 Nov 2026)") {
        let siri: pid_t = 428, dock: pid_t = 389
        func window(of pid: pid_t) -> [String: Any] { [kCGWindowOwnerPID as String: Int(pid)] }
        check(AXHandler.hasWindowOnScreen(siri, in: nil), "the list could not be read: counted as on screen")
        check(!AXHandler.hasWindowOnScreen(siri, in: []), "an empty list: no window of it on screen")
        check(!AXHandler.hasWindowOnScreen(siri, in: [window(of: dock)]), "another process's window only")
        check(AXHandler.hasWindowOnScreen(siri, in: [window(of: dock), window(of: siri)]), "a window of its own on screen")
    }
    test("fixtures: every recorded window's focus reads as something, within a call budget") {
        let dir = fixtureURL("textedit-guide").deletingLastPathComponent()
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        check(files.count >= 15, "\(files.count) fixtures found")
        for url in files {
            guard let f = try? AXFixture.load(url) else { Harness.fail("\(url.lastPathComponent) would not load"); continue }
            AXReplay.load(f)
            defer { AXReplay.unload() }
            guard let focus = AXReplay.focus ?? AXReplay.root else { Harness.fail("\(url.lastPathComponent): nothing recorded as focused"); continue }
            let before = AXStats.calls
            let obj = ObjectFactory.make(focus)
            let parts = Speech.objectPropertiesSpeech(obj, reason: .focus).filter { !$0.isEmpty }
            let calls = AXStats.calls - before
            // A nameless group is silent by design (it would only cut what was being said); anything else speaks.
            let silentGroup = obj.axRole == "AXGroup" && obj.name.isEmpty
            check(!parts.isEmpty || silentGroup, "\(url.lastPathComponent): the focus says something (role \(obj.axRole))")
            check(calls < 400, "\(url.lastPathComponent): reading the focus took \(calls) accessibility calls")
        }
    }
    test("menu bar: with no owner, no app's bar is taken, not even the focus's (Siri AI's hidden menu took the keyboard, 31 Oct 2026)") {
        let owner = MenuBarOwner.current
        let saved = (API.focusObject, API.focusAncestors, API.focusTreeInterceptor)
        defer { MenuBarOwner.current = owner; API.setFocusObject(saved.0, ancestors: saved.1, interceptor: saved.2) }
        API.setFocusObject(ObjectFactory.make(AXUIElementCreateApplication(getpid())), ancestors: [])
        MenuBarOwner.current = { nil }
        expect(MenuBarOwner.pid, nil, "no owner, with TurnOver's focus in an app")
        MenuBarOwner.current = { 1352 }
        expect(MenuBarOwner.pid, 1352, "the owner's bar")
    }
    test("menu bar: leaving the held bar says the focus it was taken from, the Dock's too (a review, 6 Nov 2026)") {
        // (what, the focus's pid, named, the focus the bar was taken from, the bar's pid, the window named, said)
        let table: [(String, pid_t?, Bool, Bool, pid_t, Bool, MenuBarOwner.Leaving)] = [
            ("the Dock: its list has no name, and the bar is the front app's", 600, false, true, 1352, true, .focus),
            ("another app's named focus, the bar the front app's", 700, true, true, 1352, true, .focus),
            ("the front app's named focus", 1352, true, true, 1352, true, .focus),
            ("the front app's nameless focus: the window's name", 1352, false, true, 1352, true, .window),
            ("the focus went to another app while the bar was held: the window's name", 600, false, false, 1352, true, .window),
            ("no focus, and a nameless window: the app is asked", nil, false, false, 1352, false, .app),
        ]
        for (what, pid, named, cameFrom, bar, window, want) in table {
            expect(MenuBarOwner.leaving(focusPid: pid, focusNamed: named, focusIsWhereItCameFrom: cameFrom, barPid: bar, windowNamed: window), want, what)
        }
    }
    test("menu bar: leaving the held bar in browse mode on the focus's app says the browse cursor, not the focus (issue 353)") {
        let browse = MenuBarOwner.leaving(focusPid: 1352, focusNamed: true, focusIsWhereItCameFrom: true, barPid: 1352, windowNamed: true, browseCursorInFocusApp: true)
        expect(browse, .browse, "Prompt has the focus, the browse cursor is on a heading")
        let focusMode = MenuBarOwner.leaving(focusPid: 1352, focusNamed: true, focusIsWhereItCameFrom: true, barPid: 1352, windowNamed: true, browseCursorInFocusApp: false)
        expect(focusMode, .focus, "focus mode or no document: the focus, as before")
        let noFocus = MenuBarOwner.leaving(focusPid: nil, focusNamed: false, focusIsWhereItCameFrom: false, barPid: 1352, windowNamed: true, browseCursorInFocusApp: true)
        expect(noFocus, .window, "no focus to be in the app of: as before")
    }
    test("menu bar: a real move of the focus lets go of the held bar, holding it and quiet events do not (issue 353)") {
        // (what, the event, it is where the bar was taken from, lets go)
        let table: [(String, EventKind, Bool, Bool)] = [
            ("an app came to the front", .foreground, false, true),
            ("a new foreground window of the same app", .foreground, true, true),
            ("the focus landed on another element", .gainFocus, false, true),
            ("the app said its focus again: the element the bar came from", .gainFocus, true, false),
            ("the focus left something", .loseFocus, false, false),
            ("a value changed", .valueChange, false, false),
            ("a caret moved", .caret, false, false),
            ("a menu opened", .menuStart, false, false),
        ]
        for (what, kind, same, want) in table {
            expect(MenuBarOwner.letsGoOfBar(kind, isWhereItCameFrom: same), want, what)
        }
    }
    test("menu bar: after Escape closes a status menu the front app's focus is read, not the menu owner's (16 Nov 2026)") {
        // (what, the menu's pid, the front app's pid, the key, whose focus is asked)
        let table: [(String, pid_t, pid_t, String, pid_t)] = [
            ("Escape in another process's status menu: the front app", 673, 1352, "escape", 1352),
            ("Escape in the front app's own menu: that app, as before", 1352, 1352, "escape", 1352),
            ("Return chose a status menu item: its effect speaks, the menu's app as before", 673, 1352, "enter", 673),
            ("Space chose a status menu item: the menu's app as before", 673, 1352, "space", 673),
            ("Escape with no front app known: the menu's app", 673, 0, "escape", 673),
        ]
        for (what, menu, front, key, want) in table {
            expect(MenuBarOwner.focusOwnerAfterMenu(menuPid: menu, frontPid: front, key: key), want, what)
        }
    }
}

func activityTests() {
    test("uninstall: legacy activity and reader checks gate destruction") {
        for result: VoiceOverActivity.ChangeResult in [.busy, .cancelled, .failed("sample")] {
            check(!result.permitsUninstall(readerAvailable: true), "unverified activity must abort")
        }
        check(!VoiceOverActivity.ChangeResult.verified.permitsUninstall(readerAvailable: false), "reader is required")
        check(VoiceOverActivity.ChangeResult.verified.permitsUninstall(readerAvailable: true), "both checks passed")
    }
    test("uninstall: both editions keep the other's permissions and shared files") {
        let editions = [ActiveReader.published, ActiveReader.developer]
        for edition in editions {
            let helper = "com.turnover.key"
            let paired = ActiveReader.RemovalPlan(readerID: edition, embeddedHelperID: helper, installedReaders: Set(editions))
            expect(paired?.resetIDs, [edition])
            expect(paired?.remainingEdition, ActiveReader.other(than: edition))
            expect(paired?.keepsSharedData, true)
            expect(paired?.helperID, nil)
            let alone = ActiveReader.RemovalPlan(readerID: edition, embeddedHelperID: helper, installedReaders: [edition])
            expect(alone?.resetIDs, [edition, helper])
            expect(alone?.keepsSharedData, false)
        }
    }
    test("VoiceOver Activity: the archive gains TurnOver's profile, a person's own profile for the same app gets the setting, and removal undoes both") {
        let export: [String: Any] = ["ArchiveVersion": "993", "export": [
            "default": ["SCRVerbosity_SCRVerbosityLevel": "SCRVerbosityMedium", "VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "Alex", "volume": 1.0]]],
            "allProfiles": [["profileInfo": ["profileApps": ["com.apple.Safari"], "profileKey": "profile-ABC", "profileMask": 16392, "profileName": "Web Browsing"],
                             "profileValues": ["SCRVerbosity_SCRVerbosityLevel": "SCRVerbosityLow"]]],
        ]]
        let data = try PropertyListSerialization.data(fromPropertyList: export, format: .xml, options: 0)
        let on = try VoiceOverActivity.archive(data, apps: ["com.apple.Safari", "com.apple.mail"], touched: [])
        expect(VoiceOverActivity.installedApps(in: on.data) ?? [], ["com.apple.Safari", "com.apple.mail"], "the TurnOver profile lists the apps")
        expect(on.touched, ["Web Browsing"], "the person's Safari profile was given the setting (by name: keys change on import)")
        let top = try PropertyListSerialization.propertyList(from: on.data, format: nil) as! [String: Any]
        let profiles = ((top["export"] as! [String: Any])["allProfiles"] as! [[String: Any]])
        let web = profiles.first { (($0["profileInfo"] as! [String: Any])["profileName"] as! String) == "Web Browsing" }!
        expect(((web["profileValues"] as! [String: Any])["SCRCategories_SCRCategorySystemWide_SCRSpeechComponentSettings_SCRDisableSpeech"] as? Bool), true)
        expect((((web["profileInfo"] as! [String: Any])["profileMask"] as? NSNumber)?.intValue), 32767, "every category applied to the person's own Activity (speech off, tracking off; its own mask kept for the undo)")
        let turnOver = profiles.first { (($0["profileInfo"] as! [String: Any])["profileName"] as! String) == "TurnOver" }!
        expect(((turnOver["profileValues"] as! [String: Any])["SCRVerbosity_SCRVerbosityLevel"] as? String), "SCRVerbosityMedium", "the defaults are the profile's values")
        let off = try VoiceOverActivity.archive(on.data, apps: nil, touched: on.touched, masks: on.masks)
        check(VoiceOverActivity.installedApps(in: off.data) == nil, "removed")
        check(VoiceOverActivity.removalVerified(expected: off.data, actual: off.data, touched: on.touched), "fresh export confirms removal")
        check(!VoiceOverActivity.removalVerified(expected: off.data, actual: on.data, touched: on.touched), "unchanged export cannot confirm removal")
        check(!VoiceOverActivity.removalVerified(expected: off.data, actual: Data(), touched: on.touched), "invalid export is not proof")
        let top2 = try PropertyListSerialization.propertyList(from: off.data, format: nil) as! [String: Any]
        let web2 = ((top2["export"] as! [String: Any])["allProfiles"] as! [[String: Any]]).first { (($0["profileInfo"] as! [String: Any])["profileName"] as! String) == "Web Browsing" }!
        expect(((web2["profileValues"] as! [String: Any])["SCRCategories_SCRCategorySystemWide_SCRSpeechComponentSettings_SCRDisableSpeech"] as? Bool), false, "the person's profile put back")
        expect((((web2["profileInfo"] as! [String: Any])["profileMask"] as? NSNumber)?.intValue), 16392)
        expect(off.touched, [], "nothing touched on removal")
    }
}

func activityRealExportTest() {
    test("VoiceOver Activity: on a real export, the person's own profiles covering the apps are touched and put back") {
        // Only when asked (TURNOVER_VOPREFS=path): reading Downloads unasked made macOS ask for permission on others' Macs.
        guard let path = ProcessInfo.processInfo.environment["TURNOVER_VOPREFS"] else { print("     (TURNOVER_VOPREFS not set, skipped)"); return }
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else { print("     (no export in Downloads, skipped)"); return }
        let on = try VoiceOverActivity.archive(data, apps: ["com.apple.Safari", "com.anthropic.claudefordesktop", "com.valvesoftware.steam"], touched: [])
        check(on.touched.count >= 1, "profiles touched: \(on.touched.count)")
        let off = try VoiceOverActivity.archive(on.data, apps: nil, touched: on.touched, masks: on.masks)
        let top = try PropertyListSerialization.propertyList(from: off.data, format: nil) as! [String: Any]
        let profiles = ((top["export"] as! [String: Any])["allProfiles"] as! [[String: Any]])
        for p in profiles where on.touched.contains(((p["profileInfo"] as! [String: Any])["profileName"] as? String) ?? "") {
            let v = (p["profileValues"] as! [String: Any])["SCRCategories_SCRCategorySystemWide_SCRSpeechComponentSettings_SCRDisableSpeech"] as? Bool
            check(v != true, "\((p["profileInfo"] as! [String: Any])["profileName"] ?? ""): speech off undone")
        }
    }
}
