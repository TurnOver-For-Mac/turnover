// SPDX-License-Identifier: GPL-3.0-or-later
import ApplicationServices
import Foundation
import TurnOverCore

/// VoiceOver gone under a flag that still says on: the four looks that make TurnOver take the keys also let its
/// speech through, the recovery's own words included (Codex's review, 18 Nov 2026). Driven through Speech's real
/// output gate up to the test seam after it; VoiceOver's flag is given, nothing touches the Mac. Logic evidence only.
func voiceOverGoneSpeechTests() {
    test("Recovery has a limit, tolerates lost replies and resets only on return or flag off") {
        let watch = VoiceOverGoneWatch(stopSpeech: {})
        var attempts = [Int](), endings = 0
        for i in 1...60 {
            watch.look(flagOn: true, running: false)
            switch watch.restartIfNeeded() {
            case .launch(let id, let announce):
                expect(announce, attempts.isEmpty)
                attempts.append(i)
                if attempts.count != 2 { watch.opened(id, accepted: attempts.count == 3) }
            case .exhausted: endings += 1
            case nil: break
            }
        }
        expect(attempts, [4, 7, 13])
        expect(endings, 1)
        watch.voiceOverStarted(flagOn: true)
        expect(watch.restartIfNeeded(), nil)
        for _ in 1...4 { watch.look(flagOn: true, running: false) }
        expect(watch.restartIfNeeded() != nil, true)
        watch.look(flagOn: false, running: false)
        expect(watch.restartIfNeeded(), nil)
    }
    test("Recovery warns once even when restarting had to wait for the Mac to unlock") {
        let previous = Speech.voiceOverGoneForOutput
        defer { Speech.voiceOverGoneForOutput = previous }
        let watch = VoiceOverGoneWatch(stopSpeech: {})
        for _ in 1...8 { watch.look(flagOn: true, running: false) }
        guard case .launch(let id, let announce) = watch.restartIfNeeded() else {
            Harness.fail("the deferred first restart did not launch")
            return
        }
        expect(announce, true)
        watch.opened(id, accepted: false)
        for _ in 1...3 { watch.look(flagOn: true, running: false) }
        guard case .launch(_, let announceRetry) = watch.restartIfNeeded() else {
            Harness.fail("the second restart did not launch")
            return
        }
        expect(announceRetry, false)
    }
    test("VoiceOver gone: speech is refused under the flag until the fourth look, then said; VoiceOver back quietens it") {
        let modeBefore = Speech.mode, gateBefore = Speech.voiceOverEnabledForOutput, coexistBefore = Speech.coexistingForOutput
        let enqueueBefore = Speech.enqueueTestDriver, outputBefore = Speech.outputTestDriver, goneBefore = Speech.voiceOverGoneForOutput
        defer {
            Speech.mode = modeBefore; Speech.voiceOverEnabledForOutput = gateBefore; Speech.coexistingForOutput = coexistBefore
            Speech.enqueueTestDriver = enqueueBefore; Speech.outputTestDriver = outputBefore; Speech.voiceOverGoneForOutput = goneBefore
        }
        var said: [String] = []
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { true }   // macOS's flag stays on
        Speech.coexistingForOutput = { false }
        Speech.enqueueTestDriver = nil
        Speech.outputTestDriver = { text, _, completion in said.append(text); completion?(true) }
        Speech.voiceOverGoneForOutput = false
        Speech.testResetFocusTiming()

        let watch = VoiceOverGoneWatch()
        var decided: [Int] = []
        for n in 1...3 {
            if watch.look(flagOn: true, running: false) { decided.append(n) }
            Speech.speakMessage("look \(n)")
        }
        expect(said, [], "VoiceOver may only be starting: TurnOver stays quiet")
        if watch.look(flagOn: true, running: false) { decided.append(4) }
        Speech.speakMessage("VoiceOver stopped. TurnOver is speaking.")
        expect(decided, [4], "decided once, on the fourth look")
        expect(said, ["VoiceOver stopped. TurnOver is speaking."], "the recovery's words are heard")
        watch.look(flagOn: true, running: false)
        Speech.speakMessage("still gone")
        expect(said.last, "still gone")
        watch.look(flagOn: true, running: true)   // VoiceOver running again
        Speech.speakMessage("over VoiceOver")
        expect(said.last, "still gone", "VoiceOver back: TurnOver quiet again")
        let warning = "TurnOver waits: secure input is on"
        let previousCount = said.count
        Speech.speakUnlockWarning(warning)
        Speech.speakMessage("still over VoiceOver")
        expect(Array(said.dropFirst(previousCount)), [warning], "only the explicit warning passes the VoiceOver gate")
        expect(watch.looks, 0)
    }
    test("VoiceOver gone: its process seen again stops TurnOver's speech already let through, at once") {
        // Codex's second review (18 Nov 2026): clearing the gate left admitted speech playing over VoiceOver for up to
        // about 4 s. Here the speech is admitted and still playing (never completed) when VoiceOver comes back.
        let goneBefore = Speech.voiceOverGoneForOutput
        defer { Speech.voiceOverGoneForOutput = goneBefore }
        var stops = 0
        let watch = VoiceOverGoneWatch(stopSpeech: { stops += 1 })
        for _ in 1...VoiceOverGoneWatch.looksToDecide { watch.look(flagOn: true, running: false) }
        check(watch.gone, "decided gone: TurnOver speaks")
        watch.voiceOverStarted(flagOn: true)   // macOS: VoiceOver's process launched, between two timer looks
        expect(stops, 1, "TurnOver's speech stopped at once")
        check(!Speech.voiceOverGoneForOutput, "and nothing new is let through under the flag")
        watch.look(flagOn: true, running: true)
        expect(stops, 1, "stopped once, not at every look while VoiceOver runs")
    }
    test("VoiceOver gone: VoiceOver merely starting, or its flag going off, stops nothing") {
        var stops = 0
        let watch = VoiceOverGoneWatch(stopSpeech: { stops += 1 })
        watch.look(flagOn: true, running: false)
        watch.voiceOverStarted(flagOn: true)   // not yet decided gone: TurnOver was quiet anyway
        expect(stops, 0)
        for _ in 1...VoiceOverGoneWatch.looksToDecide { watch.look(flagOn: true, running: false) }
        watch.look(flagOn: false, running: false)   // the flag off: TurnOver is the reader, it keeps speaking
        expect(stops, 0)
    }
    test("VoiceOver output: activation preserves mixed text and reading skips local language selection") {
        final class Sample: TextInfo {
            static let words = "bonjour" as NSString
            var lookups = 0
            override func storyLength() -> Int { Self.words.length }
            override func textRange(_ s: Int, _ e: Int) -> String {
                Self.words.substring(with: NSRange(location: s, length: e - s))
            }
            override func language(at offset: Int) -> String? { lookups += 1; return "fr" }
        }
        let speech = config.speech, history = Speech.history.value, mode = Speech.mode
        let output = Speech.voiceOverOutput, session = Speech.voiceOverSession
        let coexist = Speech.coexistingForOutput, enabled = Speech.voiceOverEnabledForOutput
        let gone = Speech.voiceOverGoneForOutput
        defer {
            Speech.finishActivationSpeech(deliver: false)
            config.speech = speech
            Speech.history.value = history
            Speech.mode = mode
            Speech.voiceOverOutput = output
            Speech.voiceOverSession = session
            Speech.coexistingForOutput = coexist
            Speech.voiceOverEnabledForOutput = enabled
            Speech.voiceOverGoneForOutput = gone
        }
        config.speech.useVoiceOver = true
        Speech.mode = .talk
        Speech.voiceOverSession = nil
        Speech.coexistingForOutput = { true }
        Speech.voiceOverEnabledForOutput = { true }
        Speech.voiceOverGoneForOutput = false
        let obj = ObjectFactory.make(AXUIElementCreateApplication(getpid()))
        Core.withActiveForTesting(true) {
            for automatic in [false, true] {
                config.speech.autoLanguageSwitching = automatic
                var offered: [String] = []
                Speech.voiceOverOutput = nil
                Speech.beginActivationSpeech()
                Speech.speakOnly("Document العربية \(Speech.ui("link"))")
                Speech.voiceOverOutput = { text, _, _ in offered.append(text); return true }
                Speech.finishActivationSpeech(deliver: true)
                expect(offered, ["Document العربية link"], "one intact announcement at activation")
                let info = Sample(obj: obj, start: 0, end: Sample.words.length)
                Speech.speakTextInfo(info, unit: .line, reason: .caret)
                info.end = 1
                Speech.speakTextInfo(info, unit: .character, reason: .caret)
                expect(info.lookups, 0, "VoiceOver chooses the voice for both lines and letters")
                expect(offered, ["Document العربية link", "bonjour", "b"])
            }
        }
    }
    test("VoiceOver output: regular reading and messages use the hook only while TurnOver leads in CoExist") {
        let mode = Speech.mode, flag = Speech.voiceOverEnabledForOutput, coexist = Speech.coexistingForOutput
        let enqueue = Speech.enqueueTestDriver, output = Speech.outputTestDriver, gone = Speech.voiceOverGoneForOutput
        let voOutput = Speech.voiceOverOutput, cancel = Speech.cancelVoiceOverOutput, readingNow = Speech.readingNow
        let player = Speech.player, history = Speech.history.value
        defer {
            Speech.player = player
            Speech.mode = mode
            Speech.voiceOverEnabledForOutput = flag
            Speech.coexistingForOutput = coexist
            Speech.enqueueTestDriver = enqueue
            Speech.outputTestDriver = output
            Speech.voiceOverGoneForOutput = gone
            Speech.voiceOverOutput = voOutput
            Speech.cancelVoiceOverOutput = cancel
            Speech.readingNow = readingNow
            Speech.history.value = history
        }
        Speech.player = nil
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { true }
        Speech.coexistingForOutput = { true }
        Speech.enqueueTestDriver = nil
        Speech.outputTestDriver = nil
        Speech.voiceOverGoneForOutput = false
        Speech.readingNow = false
        var offered: [String] = []
        Speech.voiceOverOutput = { text, _, reply in
            offered.append(text)
            guard text != "Declined speech" else { return false }
            reply?(true)
            return true
        }
        Core.withActiveForTesting(true) {
            let native = Speech.voiceOverOutput
            Speech.voiceOverOutput = nil
            Speech.beginActivationSpeech()
            Speech.speakOnly("Cancelled window")
            Speech.cancel()
            Speech.speakOnly("Initial field")
            Speech.asPrivate { Speech.speakOnly("Protected field") }
            Speech.voiceOverOutput = native
            Speech.finishActivationSpeech(deliver: true)
            expect(offered, ["Initial field"], "only current public focus reaches the newly confirmed session")
            offered.removeAll()
            Speech.voiceOverOutput = nil
            Speech.beginActivationSpeech()
            Speech.speakOnly("Previous app")
            Speech.voiceOverOutput = native
            Speech.finishActivationSpeech(deliver: false)
            expect(offered.count, 0, "failed activation discards stale speech")
            Speech.speakOnly("Screen\u{2066} text")
            expect(Speech.lastRaw, "Screen\u{2066} text")
            expect(Speech.lastSpoken, "Screen text")
            Speech.speakMessage("Public message")
            expect(Speech.lastSpoken, "Public message")
            expect(Speech.history.value.suffix(2).map(\.text), ["Screen text", "Public message"])

            let previous = Speech.voiceOverSession
            let pitch = config.speech.capitalPitch, sayCap = config.speech.sayCapForCapitals
            let language = config.speech.autoLanguageSwitching
            let session = VoiceOverSpeechSession(app: 11, voice: 22, activation: 3)
            Speech.voiceOverSession = session
            config.speech.capitalPitch = 30
            config.speech.sayCapForCapitals = false
            config.speech.autoLanguageSwitching = true
            Speech.lowerForDeletion()
            Speech.speakSpelling("A")
            Speech.speakSpelling("b")
            Speech.speakSpelling("AB")
            Speech.speakOnly("Document العربية")
            expect(offered.suffix(4).map { $0 }, ["A", "b", "A, B", "Document العربية"],
                   "deleted capitals, spelling and mixed scripts stay in the native voice")
            expect(Speech.testPitchPending, false)
            let rawBeforePaste = Speech.lastRaw
            ClipboardAnnouncer.announcePaste()
            expect(offered.last, String(localized: "pasted"))
            expect(Speech.lastSpoken, "Document العربية")
            Speech.voiceOverSession = nil
            Speech.voiceOverOutput = nil
            var localPhrases: [String] = []
            Speech.outputTestDriver = { text, _, completion in
                localPhrases.append(text)
                completion?(true)
            }
            ClipboardAnnouncer.announcePaste()
            expect(localPhrases, [String(localized: "pasted")], "local speech uses the same confirmation")
            expect(Speech.lastSpoken, "Document العربية", "confirmation does not replace Repeat Last")
            expect(Speech.lastRaw, rawBeforePaste, "confirmation does not replace Copy Last")
            Speech.outputTestDriver = nil
            Speech.voiceOverOutput = native
            Speech.voiceOverSession = previous
            config.speech.capitalPitch = pitch
            config.speech.sayCapForCapitals = sayCap
            config.speech.autoLanguageSwitching = language
            offered.removeSubrange(2...)
            Speech.speakOnly("Declined speech")
            expect(Speech.lastSpoken, "Declined speech")
            Speech.asPrivate { Speech.speakOnly("Private words") }
            expect(Speech.history.value.last?.text, "Declined speech")
            let privateResult = Locked<Bool?>(nil)
            Speech.asPrivate {
                Speech.speakMessage("Private message", completion: { privateResult.value = $0 })
            }
            expect(privateResult.value, false, "private messages still require the local player")
            Speech.asRedactedAnnouncement(source: "test source") {
                Speech.asPrivate { Speech.speakOnly("Sensitive content inside a redacted announcement") }
            }
            expect(Speech.history.value.last?.text, "Declined speech")
            Speech.speakUnlockWarning("Unlock warning")
            Speech.speakMessageInTurnOverVoice("TurnOver fallback")
            Speech.asSource("test source") { Speech.speakOnly("Source with cancellation") }
            let accepted = Locked<Bool?>(nil)
            Speech.speakMessage("focus mode", completion: { accepted.value = $0 })
            expect(accepted.value, true, "manual mode changes accept a VoiceOver reply")
            let enabled = config.speech.useVoiceOver
            config.speech.useVoiceOver = true
            Speech.speakMenuMessage("TurnOver menu")
            config.speech.useVoiceOver = enabled
            Speech.asRedactedAnnouncement { Speech.speakOnly("Document text") }
            expect(Speech.history.value.last?.text, "TurnOver menu")
            Speech.readingNow = true
            Speech.speakOnly("Say All line")
            Speech.readingNow = false
            Speech.speakText("Timed start", onStart: {})
            let result = Locked<Bool?>(nil)
            Speech.speakText("Timed completion", completion: { result.value = $0 })
            expect(result.value, false, "the normal no-player fallback finishes the caller's callback")

            Speech.voiceOverGoneForOutput = true
            Speech.speakOnly("VoiceOver gone")
            Speech.voiceOverGoneForOutput = false
            Speech.voiceOverEnabledForOutput = { false }
            Speech.speakOnly("VoiceOver off")
            Speech.voiceOverEnabledForOutput = { true }
            Speech.coexistingForOutput = { false }
            Speech.speakOnly("CoExist off")
            Speech.coexistingForOutput = { true }
            Speech.mode = .off
            Speech.speakOnly("Speech off")
            Speech.mode = .talk
        }
        Core.withActiveForTesting(false) {
            Speech.speakOnly("Stepped back reading")
        }
        expect(offered, ["Screen text", "Public message", "Declined speech", "Source with cancellation", "focus mode", "TurnOver menu", "Document text"])

        var cancellations = 0
        Speech.cancelVoiceOverOutput = { cancellations += 1 }
        Speech.cancel(explicit: true)
        Speech.togglePause()
        expect(cancellations, 2, "cancel and pause invalidate pending VoiceOver output")
    }

    test("VoiceOver voice selected: Read All cannot fall through to timed local speech") {
        let selected = config.speech.useVoiceOver
        let coexist = Speech.coexistingForOutput
        let enabled = Speech.voiceOverEnabledForOutput, mode = Speech.mode
        let output = Speech.voiceOverOutput, oldSession = Speech.voiceOverSession
        let front = VoiceOverSpeak.frontPid, read = SayAll.readWithVoiceOver
        defer {
            config.speech.useVoiceOver = selected
            Speech.coexistingForOutput = coexist
            Speech.voiceOverEnabledForOutput = enabled
            Speech.mode = mode
            Speech.voiceOverOutput = output
            Speech.voiceOverSession = oldSession
            VoiceOverSpeak.frontPid = front
            SayAll.readWithVoiceOver = read
        }
        config.speech.useVoiceOver = true
        Speech.coexistingForOutput = { true }
        Speech.voiceOverEnabledForOutput = { true }
        Speech.mode = .talk
        VoiceOverSpeak.frontPid = { 42 }
        let session = VoiceOverSpeechSession(app: 42, voice: 43, activation: 1)
        _ = session.step(muted: false)
        Speech.voiceOverSession = session
        Speech.voiceOverOutput = { _, _, _ in true }
        var starts = 0
        var requests = [(@Sendable () -> Bool, (Bool) -> Void)]()
        SayAll.readWithVoiceOver = { current, reply in starts += 1; requests.append((current, reply)) }
        Core.withActiveForTesting(true) {
            SayAll.readFromCursor()
            expect(starts, 0, "unmuting alone does not confirm output")
            _ = session.take(opening: true)
            session.replied()
            SayAll.readFromCursor()
            expect(starts, 1, "Read All starts VoiceOver's own continuous reading")
            expect(SayAll.isRunning, true)
            expect(SayAll.localReaderIsRunning, false)
            requests.first?.1(true)
            expect(SayAll.nativeAccepted, true)
            SayAll.readFromCursor()
            expect(requests.first?.0(), false)
            requests.first?.1(false)
            expect(SayAll.isRunning, true)
            requests.last?.1(false)
            expect(SayAll.isRunning, false)
            Speech.mode = .off
            SayAll.readFromCursor()
            expect(starts, 2, "speech off leaves VoiceOver silent")
            Speech.mode = .talk
            Speech.voiceOverOutput = nil
            SayAll.readFromCursor()
            expect(starts, 2, "no new command is sent when the VoiceOver session is unavailable")
        }
        check(!SayAll.isRunning, "the local reader did not start")
    }
}
