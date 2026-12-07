// SPDX-License-Identifier: GPL-3.0-or-later
import ApplicationServices
import Foundation
import os
import TurnOverCore
import TurnOverAX
import AXFixtures

func codexSpeechTests() {
    test("Codex speech: a conversation route distinguishes chats in one generically titled window") {
        let route = "https://codex.example/#/local/first"
        let first = readCodex(route: route, documentTitle: "First chat – Codex")
        let renamed = readCodex(route: route, documentTitle: "Renamed chat — Codex")
        let second = readCodex(route: "https://codex.example/#/local/second", documentTitle: "First chat")

        expect(first?.page.title, "First chat")
        expect(first?.page.address, "local/first")
        if let first, let renamed, let second {
            check(first.page.sameChat(as: renamed.page), "renaming the chat preserves its identity")
            check(!first.page.sameChat(as: second.page), "two chats may have the same title")
        } else { Harness.fail("each conversation was collected") }
    }

    test("Codex speech: the current sidebar chat supplies a specific name and address") {
        let first = readCodex(route: "https://codex.example/", sidebar: ("First chat", "first", false))
        let second = readCodex(route: "https://codex.example/", sidebar: ("Second chat", "second", true))

        expect(first?.page.title, "First chat", "AXSelected identifies the current chat")
        expect(first?.page.address, "local/first")
        expect(second?.page.title, "Second chat", "aria-current=page identifies the current chat")
        expect(second?.page.address, "local/second")
    }

    test("Codex speech: the active chat tab supplies a title without a conversation route") {
        let home = "https://codex.example/"
        let active = readCodex(route: home, headerTab: ("Sample chat", "Sample chat", true))
        let inactive = readCodex(route: home, headerTab: ("Sample chat", "Sample chat", false))
        let mismatch = readCodex(route: home, headerTab: ("Workspace tools", "Sample chat", true))

        expect(active?.page.title, "Sample chat")
        expect(active?.page.address, "")
        expect(inactive?.page.title, "", "an unselected tab cannot name the chat")
        expect(mismatch?.page.title, "", "the group and selected tab must agree on the title")
    }

    test("Codex speech: manual read takes the full latest assistant reply behind a later prompt") {
        let body = ["First paragraph.", String(repeating: "A longer line with plain words. ", count: 90) + "End of the middle paragraph.",
                    "This is the final paragraph marker."]
        let waiting = readCodex(body: body, nextUser: true)
        let latest = readCodex(body: body, nextUser: true, latest: true)
        expect(waiting?.reply, "", "automatic collection waits at a new user turn")
        expect(latest?.reply, body.joined(separator: "\n"), "all paragraphs through the end, without the earlier reply, prompts or controls")
    }

    test("Codex speech: the Markdown reply takes precedence over reasoning and adjacent activity text") {
        let body = ["First answer paragraph.", "Last answer paragraph."]
        let reading = readCodex(body: body, markdownReply: true)

        expect(reading?.reply, body.joined(separator: "\n"))
    }

    test("Codex numbered chats: previous heading and Right wait for the new transcript on a reused root") {
        let first = "The first conversation describes Atlantic salmon."
        let second = "The second conversation describes Pacific albatrosses."
        withCodexSwitchReplay(body: first) { module, page, trial, posted in
            let keys = VoiceOverKeysPlugin()
            guard let heading = keys.script(named: "vo_previousHeading"),
                  let right = keys.script(named: "vo_next") else { Harness.fail("VoiceOver navigation commands exist"); return }

            for (number, title, body, departed) in [(2, "Second chat", second, first), (1, "First chat", first, second)] {
                trial.queued = []
                let control = KeyboardGesture(identifier: "kb:control+\(number)")!
                guard let command = module.script(for: control) else { Harness.fail("Control-number has a Codex command"); return }
                ScriptHandler.executeScript(command, gesture: control)
                check(page.isWaitingForNavigation, "the native key guards the current browse document before it is sent")
                // The native title can arrive before the AX transcript, even with the exact same heading handles.
                AXReplay.load(codexSwitchFixture(title: title, body: departed))
                ScriptHandler.executeScript(heading, gesture: KeyboardGesture(identifier: "kb:turnover+command+shift+h")!)
                ScriptHandler.executeScript(right, gesture: KeyboardGesture(identifier: "kb:turnover+rightArrow")!)
                RunLoop.current.run(until: Date().addingTimeInterval(0.32))
                check(page.isWaitingForNavigation, "a new title alone does not release held commands")
                check(!trial.words.contains { $0.contains(departed) }, "the departed transcript stays quiet")

                AXReplay.load(codexSwitchFixture(title: title, body: body))
                waitForCodexSwitch { !page.isWaitingForNavigation && trial.words.contains { $0.contains(body) } }
                check(API.focusTreeInterceptor === page, "the same WebArea and shell URL reuse the browse document")
                check(page.buffer.text.contains(body) && !page.buffer.text.contains(departed), "the buffer contains only the new conversation")
                expect(AXReplay.id(of: page.elementAtPosition()), 14, "Right lands on the destination body after previous heading")
            }
            expect(posted.withLock { $0 }, ["kb:control+2", "kb:control+1"], "each original keystroke goes to Codex once")
        }
    }

    test("Codex numbered chats: the focused title is spoken while the transcript is still unavailable") {
        let body = "The departed conversation describes Atlantic salmon."
        withCodexSwitchReplay(body: body) { module, page, trial, posted in
            trial.queued = []
            let control = KeyboardGesture(identifier: "kb:control+2")!
            guard let command = module.script(for: control) else { Harness.fail("Control-number has a Codex command"); return }
            ScriptHandler.executeScript(command, gesture: control)
            let title = "Second chat"
            // The destination composer and WebArea title arrive while the window title and transcript are still old.
            AXReplay.load(codexSwitchFixture(title: title, body: body, composerFocused: true, windowTitle: "First chat"))
            let deadline = Date().addingTimeInterval(1.5)
            while !trial.words.contains(title), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            expect(trial.words, [title], "the foreground title reaches speech without the transcript")
            check(page.isWaitingForNavigation, "the title does not release the held reading commands")

            RunLoop.current.run(until: Date().addingTimeInterval(2.6))
            check(!page.isWaitingForNavigation, "the unconfirmed transcript reaches its own timeout")
            expect(trial.words, [title], "the ordinary scan neither reannounces the departed title nor repeats the new one")
            AXReplay.load(codexSwitchFixture(title: title, body: body, composerFocused: true))
            let window = AXReplay.element(1)
            expect(module.windowAnnouncement(for: window, title: title), "", "a late same-window foreground event stays quiet")
            check(module.alreadyAnnouncedWindowTitle(title, in: window), "the late native title change is already handled")
            expect(posted.withLock { $0 }, ["kb:control+2"])
        }
    }

    test("Codex numbered chats: a pending title stays quiet after focus moves to a different window") {
        let body = "The departed conversation describes Atlantic salmon."
        withCodexSwitchReplay(body: body) { module, _, trial, _ in
            trial.queued = []
            let control = KeyboardGesture(identifier: "kb:control+2")!
            guard let command = module.script(for: control) else { Harness.fail("Control-number has a Codex command"); return }
            ScriptHandler.executeScript(command, gesture: control)
            AXReplay.load(codexSwitchFixture(title: "Unsettled chat", body: body))
            RunLoop.current.run(until: Date().addingTimeInterval(0.18))
            AXReplay.load(codexSwitchFixture(title: "Other window", body: body, web: 40, window: 2))
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))
            check(trial.words.isEmpty, "the shortcut has no title to announce in another window")
        }
    }

    test("Codex numbered chats: a WebArea caret event identifies the document inside the focused native host") {
        let body = "The departed conversation describes Atlantic salmon."
        withCodexSwitchReplay(body: body) { module, page, trial, _ in
            trial.queued = []
            let control = KeyboardGesture(identifier: "kb:control+2")!
            guard let command = module.script(for: control) else { Harness.fail("Control-number has a Codex command"); return }
            ScriptHandler.executeScript(command, gesture: control)
            let title = "Second chat"
            AXReplay.load(codexSwitchFixture(title: title, body: body, windowTitle: "First chat", nativeHost: true))
            var forwarded = 0
            module.handleEvent(Event(.caret, ObjectFactory.make(AXReplay.element(41)))) { forwarded += 1 }
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))
            check(trial.words.isEmpty, "the sibling pane's caret cannot name the focused chat")

            module.handleEvent(Event(.caret, ObjectFactory.make(AXReplay.element(10)))) { forwarded += 1 }
            let deadline = Date().addingTimeInterval(1.1)
            while !trial.words.contains(title), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            expect(trial.words, [title], "only the WebArea inside the still-focused native host names the chat")
            expect(forwarded, 2, "both caret events continue down the ordinary event chain")
            check(page.isWaitingForNavigation, "the caret event does not release the held reading commands")
        }
    }

    test("Codex numbered chats: the notified composer and caret repair a detached focus parent chain") {
        let first = "The departed conversation describes Atlantic salmon."
        let second = "The destination conversation describes Pacific albatrosses."
        withCodexSwitchReplay(body: first) { module, page, trial, posted in
            trial.queued = []
            let control = KeyboardGesture(identifier: "kb:control+2")!
            let keys = VoiceOverKeysPlugin()
            guard let command = module.script(for: control), let heading = keys.script(named: "vo_previousHeading"),
                  let right = keys.script(named: "vo_next") else { Harness.fail("switch and reading commands exist"); return }
            ScriptHandler.executeScript(command, gesture: control)
            let title = "Second chat"
            AXReplay.load(codexSwitchFixture(title: title, body: first, composerFocused: true, windowTitle: "First chat",
                                            detachedComposer: true, nativeSiblingFocused: true))
            let focus = ObjectFactory.make(AXReplay.element(15))
            module.handleEvent(Event(.caret, ObjectFactory.make(AXReplay.element(10)))) {}
            API.setFocusObject(focus, ancestors: [], interceptor: page)
            module.handleEvent(Event(.gainFocus, focus)) {}
            ScriptHandler.executeScript(heading, gesture: KeyboardGesture(identifier: "kb:turnover+command+shift+h")!)
            ScriptHandler.executeScript(right, gesture: KeyboardGesture(identifier: "kb:turnover+rightArrow")!)
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))
            check(trial.words.isEmpty, "conflicting native focus in another pane keeps both titles and review quiet")

            AXReplay.load(codexSwitchFixture(title: title, body: first, composerFocused: true, windowTitle: "First chat",
                                            detachedComposer: true))
            let deadline = Date().addingTimeInterval(1.1)
            while !trial.words.contains(title), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            expect(trial.words, [title], "the matching focus and caret events name the chat before the transcript arrives")
            check(page.isWaitingForNavigation, "the held reading commands still need the new transcript")

            AXReplay.load(codexSwitchFixture(title: title, body: second, composerFocused: true, windowTitle: "First chat",
                                            detachedComposer: true))
            waitForCodexSwitch { !page.isWaitingForNavigation && trial.words.contains { $0.contains(second) } }
            expect(trial.words.filter { $0 == title }, [title], "rebuilding does not repeat the title")
            expect(AXReplay.id(of: page.elementAtPosition()), 14, "review replays inside the destination transcript")
            check(!trial.words.contains { $0.contains(first) }, "the departed transcript stays quiet")
            expect(posted.withLock { $0 }, ["kb:control+2"], "the native shortcut is sent once")
        }
    }

    test("Codex numbered chats: the open or unassigned number releases review on the verified unchanged transcript") {
        let body = "The unchanged conversation describes Atlantic salmon."
        withCodexSwitchReplay(body: body) { module, page, trial, posted in
            let keys = VoiceOverKeysPlugin()
            guard let heading = keys.script(named: "vo_previousHeading"), let right = keys.script(named: "vo_next"),
                  let start = page.buffer.offset(of: AXReplay.element(15)) ?? page.buffer.offset(of: AXReplay.element(14)) else {
                Harness.fail("the WebArea has the review commands and a starting position"); return
            }
            let headingKey = KeyboardGesture(identifier: "kb:turnover+command+shift+h")!
            let rightKey = KeyboardGesture(identifier: "kb:turnover+rightArrow")!
            let buffer = page.buffer
            for number in [1, 9] {
                page.position = start
                trial.queued = []
                let control = KeyboardGesture(identifier: "kb:control+\(number)")!
                guard let command = module.script(for: control) else { Harness.fail("Control-number has a Codex command"); return }
                ScriptHandler.executeScript(command, gesture: control)
                ScriptHandler.executeScript(heading, gesture: headingKey)
                ScriptHandler.executeScript(right, gesture: rightKey)
                check(page.isWaitingForNavigation, "the two review keys wait for the native shortcut outcome")
                check(trial.words.isEmpty, "no transcript is spoken while the native shortcut is unresolved")

                waitForCodexSwitch { !page.isWaitingForNavigation && trial.words.contains { $0.contains(body) } }
                check(!trial.words.contains("First chat"), "the open or unassigned number does not repeat the chat title")
                check(API.focusTreeInterceptor === page && page.buffer === buffer && buffer.text.contains(body),
                      "an unchanged chat retains the browse document and transcript")
                expect(AXReplay.id(of: page.elementAtPosition()), 14, "Right speaks the body just after the previous heading")
            }
            expect(posted.withLock { $0 }, ["kb:control+1", "kb:control+9"], "both native shortcuts are sent exactly once")
        }
    }

    test("Codex numbered chats: late intermediate snapshots cannot release rapid replacement review") {
        let first = "Old conversation about the North Sea."
        let intermediate = "An intermediate conversation about the Irish Sea."
        let final = "Newest conversation about the Baltic Sea."
        withCodexSwitchReplay(body: first) { module, page, trial, posted in
            let keys = VoiceOverKeysPlugin()
            guard let heading = keys.script(named: "vo_previousHeading"),
                  let right = keys.script(named: "vo_next") else { Harness.fail("VoiceOver navigation commands exist"); return }
            let headingKey = KeyboardGesture(identifier: "kb:turnover+command+shift+h")!
            let rightKey = KeyboardGesture(identifier: "kb:turnover+rightArrow")!
            let second = KeyboardGesture(identifier: "kb:control+2")!
            let third = KeyboardGesture(identifier: "kb:control+3")!
            guard let switchChat = module.script(for: second), module.script(for: third) === switchChat else {
                Harness.fail("the two gestures both use the Codex switch command"); return
            }
            ScriptHandler.executeScript(switchChat, gesture: second)
            ScriptHandler.executeScript(heading, gesture: headingKey)
            AXReplay.load(codexSwitchFixture(title: "Intermediate chat", body: intermediate))
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            ScriptHandler.executeScript(switchChat, gesture: third)
            ScriptHandler.executeScript(heading, gesture: headingKey)
            ScriptHandler.executeScript(right, gesture: rightKey)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            AXReplay.load(codexSwitchFixture(title: "Newest chat", body: final, web: 40, prompt: true))
            waitForCodexSwitch {
                guard let destination = API.focusTreeInterceptor, destination !== page else { return false }
                return !destination.isWaitingForNavigation && trial.words.contains { $0.contains(final) }
            }
            guard let destination = API.focusTreeInterceptor else { Harness.fail("the destination has a browse document"); return }
            expect(AXReplay.id(of: destination.webArea), 40)
            expect(AXReplay.id(of: destination.elementAtPosition()), 14, "Right lands on the new prompt-only transcript")
            check(!page.isWaitingForNavigation && page.buffer.lines.isEmpty, "a replaced root retires its queue and stale buffer")
            expect(trial.words.filter { $0 == "Newest chat" }, ["Newest chat"], "the latest title is spoken once")
            check(!trial.words.contains { $0.contains(first) || $0.contains(intermediate) || $0.contains("Codex said") || $0 == "Intermediate chat" },
                  "superseded review and transcript speech stays quiet")
            expect(posted.withLock { $0 }, ["kb:control+2", "kb:control+3"])
        }
    }

    test("Codex numbered chats: an empty destination preserves its native composer and does not replay input") {
        let first = "Old conversation about the North Sea."
        withCodexSwitchReplay(body: first) { module, page, trial, posted in
            page.passThrough = true
            let key = KeyboardGesture(identifier: "kb:control+2")!
            guard let switchChat = module.script(for: key) else { Harness.fail("the gesture has a Codex command"); return }
            ScriptHandler.executeScript(switchChat, gesture: key)
            let typed = KeyboardGesture(identifier: "kb:q")!
            check(page.script(for: typed) == nil, "the held browse document leaves ordinary typing to the native editor")
            typed.send()
            AXReplay.load(codexSwitchFixture(title: "Empty chat", body: nil, web: 40, composerFocused: true,
                                            route: "https://codex.example/local/empty"))
            waitForCodexSwitch {
                guard let destination = API.focusTreeInterceptor, destination !== page else { return false }
                return !destination.isWaitingForNavigation && destination.passThrough
            }
            expect(AXReplay.id(of: API.focusObject?.element), 15)
            check(!trial.words.contains { $0.contains(first) }, "the departed transcript stays quiet")
            check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "the switch does not activate controls or set native focus")
            expect(posted.withLock { $0 }, ["kb:control+2", "kb:q"])
        }
    }

    test("Codex speech: the reply suffix tolerates line breaks in already spoken text") {
        let reply = "The first paragraph.\n\nThe next line.\nKeep this punctuation!"
        expect(CodexAppModule.suffix(of: reply, after: "The first paragraph.  The next line."), "Keep this punctuation!")
    }

    test("Codex speech: a live message with a different first word leaves the reply intact") {
        expect(CodexAppModule.suffix(of: "Actual reply.", after: "Other reply."), nil)
        expect(CodexAppModule.suffix(of: "ready to go", after: "read"), nil, "a partial first word does not count as spoken")
    }

    test("Codex speech: completion waits for streaming and quiet, then speaks once") {
        guard let old = readCodex(body: ["Earlier reply."]),
              let waiting = readCodex(body: ["Earlier reply."], nextUser: true),
              let partial = readCodex(body: ["First part."], turn: 220, prompt: 26, responding: true),
              let growing = readCodex(body: ["First part.", "Second part."], turn: 220, prompt: 26, responding: true),
              let finished = readCodex(body: ["First part.", "Second part.", "Final part."], turn: 220, prompt: 26) else {
            Harness.fail("stream snapshots were collected"); return
        }
        expect(partial.responding, true, "the stop button signals an active reply")
        expect(finished.responding, false)
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var state = CodexReplyState()
        expect(state.observe(old, at: start, maySpeak: true, quiet: true), nil, "existing history is quiet on entry")
        expect(state.observe(waiting, at: start + 1, maySpeak: true, quiet: true), nil, "the user turn is never read back")
        expect(state.observe(partial, at: start + 2, maySpeak: true, quiet: true), nil)
        expect(state.observe(growing, at: start + 4, maySpeak: true, quiet: true), nil, "streaming text stays quiet")
        expect(state.observe(growing, at: start + 5.6, maySpeak: true, quiet: true, completed: true), nil,
               "an app-wide completion from another chat cannot override the visible Stop button")
        expect(state.observe(finished, at: start + 6, maySpeak: true, quiet: true), nil, "completion starts the settling period")
        expect(state.observe(finished, at: start + 7, maySpeak: true, quiet: true), nil, "settling period has not elapsed")
        expect(state.observe(finished, at: start + 8, maySpeak: true, quiet: false), nil, "an active typist or speech queue delays release")
        expect(state.observe(finished, at: start + 9, maySpeak: true, quiet: true), "First part.\nSecond part.\nFinal part.")
        expect(state.observe(finished, at: start + 12, maySpeak: true, quiet: true), nil, "the same reply is not repeated")
    }

    test("Codex speech: a new reply is spoken in a generically titled chat without a route") {
        let home = "https://codex.example/"
        let answer = "Answer to the new prompt."
        guard let history = readCodex(route: home, body: ["Earlier reply."]),
              let waiting = readCodex(route: home, body: ["Earlier reply."], nextUser: true),
              let finished = readCodex(route: home, body: [answer], turn: 220, prompt: 26) else {
            Harness.fail("route-less chat snapshots were collected"); return
        }
        expect(finished.page.address, "")
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var state = CodexReplyState()
        expect(state.observe(history, at: start, maySpeak: true, quiet: true), nil, "history is quiet on entry")
        expect(state.observe(history, at: start + 2, maySpeak: true, quiet: true), nil, "quiet history does not become a new reply")
        expect(state.observe(waiting, at: start + 3, maySpeak: true, quiet: true), nil, "the new prompt remains quiet")
        expect(state.observe(finished, at: start + 4, maySpeak: true, quiet: true), nil, "the new reply is still settling")
        expect(state.observe(finished, at: start + 6, maySpeak: true, quiet: true), answer)
        expect(state.observe(finished, at: start + 8, maySpeak: true, quiet: true), nil, "the new reply is spoken once")
    }

    test("Codex speech: identical replies belong to separate turns only when there is a new prompt") {
        let reply = "The same reply."
        guard let old = readCodex(body: [reply]), let rebuilt = readCodex(body: [reply], turn: 220),
              let waiting = readCodex(body: [reply], turn: 220, nextUser: true),
              let next = readCodex(body: [reply], turn: 240, prompt: 26) else {
            Harness.fail("repeat snapshots were collected"); return
        }
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var state = CodexReplyState()
        expect(state.observe(old, at: start, maySpeak: true, quiet: true), nil)
        expect(state.observe(rebuilt, at: start + 2, maySpeak: true, quiet: true), nil)
        expect(state.observe(rebuilt, at: start + 4, maySpeak: true, quiet: true), nil, "rebuilding AX elements leaves the old reply quiet")
        expect(state.observe(waiting, at: start + 5, maySpeak: true, quiet: true), nil)
        expect(state.observe(next, at: start + 6, maySpeak: true, quiet: true), nil)
        expect(state.observe(next, at: start + 8, maySpeak: true, quiet: true), reply, "a genuine new turn can have the same answer")
        expect(state.observe(next, at: start + 10, maySpeak: true, quiet: true), nil)
    }

    test("Codex speech: changing chats or windows discards a pending reply and treats history as baseline") {
        let otherRoute = "https://codex.example/local/second"
        guard let old = readCodex(body: ["Earlier reply."]),
              let pending = readCodex(body: ["Pending reply."], turn: 220, prompt: 26),
              let second = readCodex(route: otherRoute, body: ["Other chat history."]),
              let secondPending = readCodex(route: otherRoute, body: ["Other pending reply."], turn: 220, prompt: 26),
              let otherWindow = readCodex(window: 2, route: otherRoute, body: ["Other window history."]) else {
            Harness.fail("window and chat snapshots were collected"); return
        }
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var state = CodexReplyState()
        expect(state.observe(old, at: start, maySpeak: true, quiet: true), nil)
        expect(state.observe(pending, at: start + 1, maySpeak: true, quiet: false), nil)
        expect(state.observe(second, at: start + 4, maySpeak: true, quiet: true), nil, "switching chats releases neither chat's previous text")
        expect(state.observe(second, at: start + 6, maySpeak: true, quiet: true), nil)
        expect(state.observe(secondPending, at: start + 7, maySpeak: true, quiet: false), nil)
        expect(state.observe(otherWindow, at: start + 10, maySpeak: true, quiet: true), nil, "the focused native window also scopes the chat")
        expect(state.observe(otherWindow, at: start + 12, maySpeak: true, quiet: true), nil)
    }

    test("Codex speech: a reply read manually or seen with automatic speech disabled is not repeated") {
        guard let old = readCodex(body: ["Earlier reply."]),
              let pending = readCodex(body: ["Read on request."], turn: 220, prompt: 26, latest: true),
              let muted = readCodex(body: ["Automatic speech is disabled."], turn: 240, prompt: 70) else {
            Harness.fail("manual and disabled snapshots were collected"); return
        }
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var state = CodexReplyState()
        expect(state.observe(old, at: start, maySpeak: true, quiet: true), nil)
        expect(state.observe(pending, at: start + 1, maySpeak: true, quiet: false), nil)
        state.markRead(pending.reply)
        expect(state.observe(pending, at: start + 4, maySpeak: true, quiet: true), nil)
        expect(state.observe(muted, at: start + 5, maySpeak: false, quiet: true), nil)
        expect(state.observe(muted, at: start + 8, maySpeak: true, quiet: true), nil)
    }
}

private func readCodex(window: Int = 1, route: String = "https://codex.example/local/first", documentTitle: String = "Codex",
                       sidebar: (title: String, id: String, ariaCurrent: Bool)? = nil,
                       headerTab: (groupTitle: String, tabTitle: String, selected: Bool)? = nil,
                       body: [String] = ["Current reply."], markdownReply: Bool = false,
                       turn: Int = 200, prompt: Int = 60, nextUser: Bool = false, responding: Bool = false,
                       latest: Bool = false) -> CodexTranscript.Reading? {
    func node(_ id: Int, _ role: String, _ attributes: [String: AXFixture.Value] = [:]) -> AXFixture.Node {
        var attrs = attributes
        attrs["AXRole"] = .string(role)
        return .init(id: id, attrs: attrs)
    }
    func heading(_ id: Int, _ title: String) -> AXFixture.Node {
        node(id, "AXHeading", ["AXParent": .element(20), "AXTitle": .string(title), "AXDOMClassList": .strings(["sr-only"])])
    }
    func text(_ id: Int, _ value: String) -> AXFixture.Node {
        node(id, "AXStaticText", ["AXValue": .string(value)])
    }
    let paragraphs = body.enumerated().map { text(100 + $0.offset, $0.element) }
    var documentChildren = [20, 30]
    if sidebar != nil { documentChildren.insert(40, at: 0) }
    if headerTab != nil { documentChildren.insert(45, at: 0) }
    var transcript = [21, 22, 23, 24, prompt, prompt + 1, turn]
    transcript += markdownReply ? [50, 51, turn + 1, 53, 28] : [turn + 1, 28]
    if nextUser { transcript += [26, 27] }
    var bodyAttributes: [String: AXFixture.Value] = ["AXChildren": .elements(paragraphs.map(\.id))]
    if markdownReply { bodyAttributes["AXDOMClassList"] = .strings(["MarkdownRoot-rZKhxa"]) }
    var nodes = [
        node(window, "AXWindow", ["AXTitle": .string("Codex"), "AXChildren": .elements([10])]),
        node(10, "AXWebArea", ["AXTitle": .string(documentTitle), "AXURL": .url(route),
                              "AXChildren": .elements(documentChildren)]),
        node(20, "AXGroup", ["AXChildren": .elements(transcript)]),
        heading(21, "You said:"), text(22, "Earlier user prompt."),
        heading(23, "Codex said:"), text(24, "Reply from the preceding turn."),
        heading(prompt, "You said:"), text(prompt + 1, "Prompt for this turn."),
        node(turn, "AXHeading", ["AXParent": .element(20), "AXChildren": .elements([turn + 2]), "AXDOMClassList": .strings(["sr-only"])]),
        text(turn + 2, "Codex said:"),
        node(turn + 1, "AXGroup", bodyAttributes),
        node(28, "AXButton", ["AXTitle": .string("Copy response")]),
        node(30, "AXGroup", ["AXChildren": .elements(responding ? [31, 32] : [31])]),
        node(31, "AXTextArea", ["AXValue": .string("Do not speak this draft.")]),
    ] + paragraphs
    if markdownReply {
        nodes += [
            text(50, "Unlabelled activity summary."),
            node(51, "AXGroup", ["AXDOMClassList": .strings(["MarkdownRoot-rZKhxa", "content-oxuumP"]),
                                 "AXChildren": .elements([52])]),
            text(52, "Reasoning notes."),
            node(53, "AXGroup", ["AXChildren": .elements([54])]),
            text(54, "Unlabelled tool output."),
        ]
    }
    if let headerTab {
        nodes += [
            node(45, "AXTabGroup", ["AXTitle": .string(headerTab.groupTitle), "AXChildren": .elements([46, 47])]),
            node(46, "AXRadioButton", ["AXSubrole": .string("AXTabButton"), "AXTitle": .string(headerTab.tabTitle),
                                       "AXValue": .number(headerTab.selected ? 1 : 0)]),
            node(47, "AXRadioButton", ["AXSubrole": .string("AXTabButton"), "AXTitle": .string("Another tab"),
                                       "AXValue": .number(0)]),
        ]
    }
    if nextUser { nodes += [heading(26, "You said:"), text(27, "Do not speak this newer prompt.")] }
    if responding {
        nodes += [node(32, "AXToolbar", ["AXChildren": .elements([33])]),
                  node(33, "AXButton", ["AXTitle": .string("Stop generating")])]
    }
    if let sidebar {
        let marker: [String: AXFixture.Value] = sidebar.ariaCurrent ? ["AXARIACurrent": .string("page")] : ["AXSelected": .bool(true)]
        var link: [String: AXFixture.Value] = ["AXTitle": .string(sidebar.title), "AXURL": .url("https://codex.example/local/\(sidebar.id)")]
        link.merge(marker) { _, current in current }
        nodes += [node(40, "AXGroup", ["AXSubrole": .string("AXLandmarkNavigation"), "AXChildren": .elements([41, 42])]),
                  node(41, "AXLink", ["AXTitle": .string("Unselected chat"), "AXURL": .url("https://codex.example/local/unselected")]),
                  node(42, "AXLink", link)]
    }
    AXReplay.load(.init(app: "Codex", bundle: "com.openai.codex", recorded: "synthetic", root: window,
                        application: nil, focus: nil, nodes: nodes))
    defer { AXReplay.unload() }
    let budget = AXWalkBudget(request: AXWalkRequest())
    return CodexTranscript.read(window: AXReplay.element(window), web: AXReplay.element(10), budget: budget, latest: latest)
}

private func codexSwitchFixture(title: String, body: String?, web: Int = 10, composerFocused: Bool = false,
                                prompt: Bool = false, route: String = "https://codex.example/", windowTitle: String? = nil,
                                window: Int = 1, nativeHost: Bool = false, detachedComposer: Bool = false,
                                nativeSiblingFocused: Bool = false) -> AXFixture {
    let focus = nativeHost ? 16 : (nativeSiblingFocused ? 41 : (composerFocused ? 15 : web))
    let webParent = nativeHost ? 16 : window
    let windowChildren = nativeHost ? [16, 41] : (nativeSiblingFocused ? [web, 41] : [web])
    func node(_ id: Int, _ role: String, _ attributes: [String: AXFixture.Value]) -> AXFixture.Node {
        var attrs = attributes
        attrs["AXRole"] = .string(role)
        return .init(id: id, attrs: attrs)
    }
    var webAttributes: [String: AXFixture.Value] = ["AXTitle": .string(web == 10 ? title : "Codex"), "AXURL": .url(route),
                                                   "AXChildren": .elements(body == nil ? [15] : [11, 15])]
    if !detachedComposer {
        webAttributes["AXParent"] = .element(webParent)
        webAttributes["AXWindow"] = .element(window)
    }
    var nodes = [
        node(0, "AXApplication", ["AXFocusedWindow": .element(window), "AXFocusedUIElement": .element(focus)]),
        node(window, "AXWindow", ["AXTitle": .string(windowTitle ?? title), "AXChildren": .elements(windowChildren),
                                  "AXParent": .element(0)]),
        node(web, "AXWebArea", webAttributes),
        node(15, "AXTextArea", ["AXParent": .element(detachedComposer ? window : web),
                              "AXTitle": .string("Work with Codex"), "AXValue": .string("")]),
    ]
    if nativeHost {
        nodes.append(node(16, "AXScrollArea", ["AXParent": .element(window), "AXChildren": .elements([web])]))
    }
    if nativeHost || nativeSiblingFocused {
        nodes.append(node(41, "AXWebArea", ["AXParent": .element(window), "AXWindow": .element(window), "AXTitle": .string("Other pane")]))
    }
    if web != 10 {
        // The shim uses a unique synthetic PID per element, so retain its application-level lookup.
        nodes.append(node(10, "AXGroup", [:]))
    }
    if let body {
        nodes += [
            node(11, "AXGroup", ["AXParent": .element(web), "AXChildren": .elements([12, 14])]),
            node(12, "AXHeading", ["AXParent": .element(11), "AXChildren": .elements([13]), "AXValue": .number(4),
                                   "AXDOMClassList": .strings(["sr-only"])]),
            node(13, "AXStaticText", ["AXParent": .element(12), "AXValue": .string(prompt ? "You said:" : "Codex said:")]),
            node(14, "AXStaticText", ["AXParent": .element(11), "AXValue": .string(body)]),
        ]
    }
    return .init(app: "Codex", bundle: "com.openai.codex", recorded: "synthetic", root: window, application: 0, focus: focus, nodes: nodes)
}

private func withCodexSwitchReplay(body: String,
                                  run: (CodexAppModule, BrowseModeDocument, ModeWordsTrial, OSAllocatedUnfairLock<[String]>) -> Void) {
    let previousPID = AXHandler.shared.activePid
    let poster = KeyboardGesture.poster
    let orderedPoster = KeyboardGesture.orderedPoster
    let trial = ModeWordsTrial()
    let posted = OSAllocatedUnfairLock(initialState: [String]())
    KeyboardGesture.poster = { key in posted.withLock { $0.append(key.identifier) } }
    KeyboardGesture.orderedPoster = KeyboardGesture.poster
    AXReplay.load(codexSwitchFixture(title: "First chat", body: body))
    let page = BrowseModeHandler.shared.document(root: AXReplay.element(10))
    let module = CodexAppModule(pid: page.webArea.pid, bundleIdentifier: "com.openai.codex", appName: "Codex")
    module.readerRunning = { true }
    AXHandler.shared.activePid = module.pid
    API.setFocusObject(page.rootObject, ancestors: [], interceptor: page)
    _ = module.windowAnnouncement(for: AXReplay.element(1), title: "First chat")
    page.buffer.build()
    waitForBuffer(page.buffer)
    defer {
        module.terminate()
        API.setFocusObject(nil, ancestors: [])
        BrowseModeHandler.shared.forget(pid: AXReplay.floor + 10)
        BrowseModeHandler.shared.forget(pid: AXReplay.floor + 40)
        AXHandler.shared.activePid = previousPID
        KeyboardGesture.poster = poster
        KeyboardGesture.orderedPoster = orderedPoster
        trial.restore()
        AXReplay.unload()
    }
    run(module, page, trial, posted)
}

private func waitForCodexSwitch(_ complete: () -> Bool) {
    let deadline = Date().addingTimeInterval(4)
    while !complete(), Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    check(complete(), "the destination and its speech are ready")
}
