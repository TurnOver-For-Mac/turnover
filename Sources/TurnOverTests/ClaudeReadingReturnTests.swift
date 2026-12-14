// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import TurnOverAX
import AXFixtures

// 11 Dec 2026: back from another app onto a Claude conversation read in browse mode, Claude gives its Prompt the keyboard
// by itself and the reading place was lost. Public sample text only.
func claudeReadingReturnTests() {
    struct Trial {
        let state: ReadingReturn
        let page: BrowseModeDocument
        let trial: ModeWordsTrial
        let sent: Locked<[String]>
        let owner: ScriptableObject
        let reading: Int
        var prompt: TurnOverObject { ObjectFactory.make(AXReplay.element(5)) }
    }
    func withReturn(leftInFocusMode: Bool = false, codex: Bool = false, _ body: (Trial) -> Void) {
        let focus = API.focusObject, ancestors = API.focusAncestors, before = API.focusTreeInterceptor
        let poster = KeyboardGesture.poster
        let composer = codex ? "Work with Codex" : "Prompt"
        let url = codex ? "https://example.test/shell" : "https://claude.ai/epitaxy/public-sample"
        let fixture = AXFixture(app: "Public conversation return", bundle: "test.reading-return", recorded: "synthetic", root: 0, application: 6, focus: 5, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url(url), "AXTitle": .string("Sample discussion"), "AXParent": .element(6), "AXChildren": .elements([1, 10, 7, 8, 9, 5])]),
            .init(id: 1, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Hide sidebar"), "AXParent": .element(0)]),
            // Each line of the reply in a block of its own, as Claude's rows are.
            .init(id: 7, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([2])]),
            .init(id: 8, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([3])]),
            .init(id: 9, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([4])]),
            .init(id: 2, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("The reply starts here."), "AXParent": .element(7)]),
            .init(id: 3, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("The reading stopped on this line."), "AXParent": .element(8)]),
            .init(id: 4, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("The reply ends here."), "AXParent": .element(9)]),
            .init(id: 5, attrs: ["AXRole": .string("AXTextArea"), "AXTitle": .string(composer), "AXValue": .string(""), "AXParent": .element(0)]),
            .init(id: 6, attrs: ["AXRole": .string("AXApplication"), "AXChildren": .elements([0])]),
            .init(id: 10, attrs: ["AXRole": .string("AXHeading"), "AXTitle": .string("Codex said:"), "AXHeadingLevel": .number(4), "AXParent": .element(0)]),
        ])
        AXReplay.load(fixture)
        // Speech observed after Speech.enqueue's real gates, as the browse mode return tests observe it.
        let trial = ModeWordsTrial()
        let activePidBefore = AXHandler.shared.activePid
        AXHandler.shared.activePid = AXReplay.element(0).pid
        let page = BrowseModeHandler.shared.document(root: AXReplay.element(0))
        page.refreshIfNavigated()
        waitForBuffer(page.buffer)
        let sent = Locked<[String]>([])
        KeyboardGesture.poster = { sent.value.append($0.identifier) }
        defer {
            KeyboardGesture.poster = poster
            API.setFocusObject(focus, ancestors: ancestors, interceptor: before)
            AXHandler.shared.activePid = activePidBefore
            BrowseModeHandler.shared.forget(pid: AXReplay.element(0).pid)
            AXReplay.unload()
            trial.restore()
        }
        let pid = AXReplay.element(0).pid
        let state = codex
            ? ReadingReturn(pid: pid, composer: composer, category: "Codex", pasteCommand: "codex_pasteIntoComposer", pasteDescription: "Paste into the composer",
                            mayFocusDocumentFirst: true, conversation: { page, _ in CodexTranscript.readingReturnIdentity(in: page.webArea) })
            : ReadingReturn(pid: pid, composer: composer, category: "Claude", pasteCommand: "claude_pasteIntoPrompt", pasteDescription: "Paste into the prompt")
        // Reading down the reply in browse mode, with the Prompt's native focus left where it was.
        let prompt = ObjectFactory.make(AXReplay.element(5))
        API.setFocusObject(prompt, ancestors: [], interceptor: page)
        page.passThrough = leftInFocusMode
        let reading = page.buffer.offset(of: AXReplay.element(3)) ?? -1
        check(reading > 0, "the reading line is in the copy")
        page.position = reading
        state.observe(Event(.caret, prompt))
        // Away to another app, and back.
        state.departed()
        API.setFocusObject(nil, ancestors: [])
        state.arrived()
        trial.queued = []
        trial.events = []
        body(Trial(state: state, page: page, trial: trial, sent: sent, owner: ScriptableObject(), reading: reading))
    }
    /// Claude puts the keyboard in its Prompt, from outside the page, as presented by FocusChanges.
    func promptTakesFocus(_ t: Trial) -> Bool {
        let prompt = t.prompt
        Speech.testResetFocusTiming()
        t.page.focusFromOutside = true
        API.setFocusObject(prompt, ancestors: [], interceptor: t.page)
        let event = Event(.gainFocus, prompt)
        t.state.observe(event)
        return t.state.keepsPlace(on: event)
    }

    test("Claude reading return: the Prompt's own focus keeps browse mode at the line being read") {
        withReturn { t in
            let sets = AXReplay.sets.count
            check(promptTakesFocus(t), "the return is answered by the module, not by the page's focus mode")
            t.trial.advance(0.4)
            check(!t.page.passThrough, "browse mode stays")
            expect(t.page.position, t.reading, "the reading position stays on its line")
            check(!t.page.focusFromOutside, "the return is used up")
            check(t.trial.words.contains { $0.contains("The reading stopped on this line.") }, "the line is read: \(t.trial.events)")
            check(!t.trial.words.contains { $0.contains("Prompt") }, "the Prompt is not announced")
            expect(AXReplay.sets.count, sets, "nothing is set on the Prompt or anywhere else")
            check(API.focusObject?.element.isSame(AXReplay.element(5)) == true, "the Prompt keeps its native focus")
            check(t.state.isKeepingPlace, "the place is kept over the Prompt")
        }
    }
    test("Claude reading return: a transcript re-rendered on return keeps the same line") {
        withReturn { t in
            check(promptTakesFocus(t), "the return keeps the place")
            waitForBuffer(t.page.buffer)   // any collection already in flight read the old transcript
            _ = AXReplay.element(2).set(kAXValueAttribute, "The reply starts here, and grew longer while away." as CFString)
            var rebuilt = false
            t.page.buffer.build { rebuilt = true }
            let deadline = Date().addingTimeInterval(2)
            while !rebuilt, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            check(t.page.buffer.offset(of: AXReplay.element(3)) != t.reading, "the line moved in the new copy")
            check(t.page.position != t.reading, "the reading position moved with it")
            expect(t.page.position, t.page.buffer.offset(of: AXReplay.element(3)), "the reading position follows its line")
        }
    }
    test("Claude reading return: Command V goes to focus mode on the Prompt before the paste") {
        withReturn { t in
            check(promptTakesFocus(t), "the return keeps the place")
            let paste = KeyboardGesture(identifier: "kb:command+v")!
            guard let script = t.state.script(for: paste, owner: t.owner) else { Harness.fail("Command V is answered while the place is kept"); return }
            script.handler(paste)
            check(t.page.passThrough, "focus mode on the Prompt, so Space after the paste types")
            expect(t.page.position, t.page.buffer.offset(of: AXReplay.element(5)), "the reading position is on the Prompt")
            expect(t.sent.value, ["kb:command+v"], "the paste is sent once")
            check(!t.state.isKeepingPlace, "the kept place has ended")
            check(t.state.script(for: paste, owner: t.owner) == nil, "a later paste is the app's own")
        }
    }
    test("Claude reading return: moving the focus ends the kept place, and Command V is the app's again") {
        withReturn { t in
            check(promptTakesFocus(t), "the return keeps the place")
            t.state.observe(Event(.gainFocus, ObjectFactory.make(AXReplay.element(1))))
            check(!t.state.isKeepingPlace, "a focus elsewhere ends it")
            check(t.state.script(for: KeyboardGesture(identifier: "kb:command+v")!, owner: t.owner) == nil, "Command V is not taken")
        }
    }
    test("Claude reading return: switching to focus mode by hand ends the kept place") {
        withReturn { t in
            check(promptTakesFocus(t), "the return keeps the place")
            t.page.passThrough = true
            t.state.observe(Event(.caret, t.prompt))
            check(!t.state.isKeepingPlace, "focus mode ends it")
        }
    }
    test("Claude reading return: left in focus mode, the return goes into the Prompt as before") {
        withReturn(leftInFocusMode: true) { t in
            check(!promptTakesFocus(t), "the page's own focus handling runs")
            check(t.page.focusFromOutside, "the return is left for the page")
        }
    }
    test("Claude reading return: another conversation at the same page goes into the Prompt as before") {
        withReturn { t in
            _ = AXReplay.element(0).set("AXURL", "https://claude.ai/epitaxy/another-public-sample" as CFString)
            check(!promptTakesFocus(t), "a changed address is not the conversation left")
        }
    }
    test("Claude reading return: a key since the app came back means the person moved the focus") {
        withReturn { t in
            ScriptHandler.noteKeyArrived(KeyboardGesture(identifier: "kb:command+l")!)
            check(!promptTakesFocus(t), "the Prompt's focus after a key is the person's")
        }
    }
    test("Claude reading return: a Prompt focus long after the return is not the app's own") {
        withReturn { t in
            let later = Date().addingTimeInterval(ReadingReturn.arrivalWindow + 0.1)
            t.state.now = { later }
            check(!promptTakesFocus(t), "a late focus goes the ordinary way")
        }
    }
    test("Claude reading return: only the first focus after a return decides") {
        withReturn { t in
            let other = ObjectFactory.make(AXReplay.element(1))
            t.page.focusFromOutside = true
            API.setFocusObject(other, ancestors: [], interceptor: t.page)
            check(!t.state.keepsPlace(on: Event(.gainFocus, other)), "a button's focus is the page's")
            check(!promptTakesFocus(t), "a later Prompt focus is not the return")
        }
    }
    test("Codex reading return: the document can receive focus before the composer without replacing the reading line") {
        withReturn(codex: true) { t in
            let web = ObjectFactory.make(AXReplay.element(0))
            t.page.focusFromOutside = true
            API.setFocusObject(web, ancestors: [], interceptor: t.page)
            check(t.state.keepsPlace(on: Event(.gainFocus, web)), "the document briefly receives focus")
            API.setFocusObject(t.prompt, ancestors: [], interceptor: t.page)
            check(t.state.keepsPlace(on: Event(.gainFocus, t.prompt)), "the composer then receives focus inside the document")
            t.trial.advance(0.4)
            expect(t.page.position, t.reading, "the reading line is retained")
            expect(t.trial.words.filter { $0.contains("The reading stopped on this line.") }.count, 1, "the line is read once")
            let paste = KeyboardGesture(identifier: "kb:command+v")!
            t.state.script(for: paste, owner: t.owner)?.handler(paste)
            check(t.page.passThrough, "paste enters focus mode on the composer")
            expect(t.sent.value, ["kb:command+v"], "paste reaches the composer once")
        }
    }
    test("Codex reading return: another conversation can reuse the shell URL but must get normal focus") {
        withReturn(codex: true) { t in
            _ = AXReplay.element(0).set(kAXTitleAttribute, "Another sample discussion" as CFString)
            check(!promptTakesFocus(t), "a changed title invalidates the saved shell identity")
        }
    }
    test("Codex reading return: only automatic composer focus resumes the same reply") {
        withReturn(codex: true) { t in
            check(promptTakesFocus(t), "direct composer focus retains the reply")
            expect(t.page.position, t.reading, "the cursor stays on its line")
        }
        withReturn(codex: true) { t in
            ScriptHandler.noteKeyArrived(KeyboardGesture(identifier: "kb:tab")!)
            check(!promptTakesFocus(t), "composer focus following a key takes the ordinary path")
        }
    }
}
