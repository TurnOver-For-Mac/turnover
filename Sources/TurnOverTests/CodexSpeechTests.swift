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
                check(page.isWaitingForNavigation, "the sent native key starts a wait in the current browse document")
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

    test("Codex numbered chats: Escape exits focus mode immediately and reaches Codex from browse mode") {
        withCodexSwitchReplay(body: "The first conversation describes Atlantic salmon.", composerFocused: true) { module, page, _, posted in
            page.passThrough = true
            let change = KeyboardGesture(identifier: "kb:control+2")!
            let escape = KeyboardGesture(identifier: "kb:escape")!
            guard let switchChat = module.script(for: change) else { Harness.fail("the gesture has a Codex command"); return }
            ScriptHandler.executeScript(switchChat, gesture: change)
            check(page.isWaitingForNavigation && page.passThrough, "the native shortcut leaves the composer in focus mode")

            runCodexReplayKey(escape, on: page)
            check(!page.passThrough, "the first Escape immediately leaves focus mode")
            expect(posted.withLock { $0 }, [change.identifier], "focus-mode Escape is consumed by TurnOver")

            runCodexReplayKey(escape, on: page)
            check(page.isWaitingForNavigation, "the second Escape is delivered before the transcript settles")
            expect(posted.withLock { $0 }, [change.identifier, escape.identifier], "Codex receives exactly one Escape in browse mode")
        }
    }

    test("Codex numbered chats: a quick navigation letter and an arrow replay in order on a replaced root") {
        let first = "The first conversation describes Atlantic salmon."
        let second = "The second conversation describes Pacific albatrosses."
        let action = "Destination example button"
        withCodexSwitchReplay(body: first, button: "Origin example button") { module, page, trial, posted in
            config.general.keyboardStyle = "mac"
            page.passThrough = false
            let change = KeyboardGesture(identifier: "kb:control+2")!
            let previousHeading = KeyboardGesture(identifier: "kb:turnover+command+shift+h")!
            let down = KeyboardGesture(identifier: "kb:downArrow")!
            let button = KeyboardGesture(identifier: "kb:b")!
            guard let switchChat = module.script(for: change), let heading = VoiceOverKeysPlugin().script(named: "vo_previousHeading") else {
                Harness.fail("the switch and previous heading commands exist"); return
            }
            ScriptHandler.executeScript(switchChat, gesture: change)
            trial.queued = []
            ScriptHandler.executeScript(heading, gesture: previousHeading)
            runCodexReplayKey(down, on: page, named: "moveByLine_forward")
            runCodexReplayKey(button, on: page, named: "vo_nextButton")
            check(trial.words.isEmpty && page.isWaitingForNavigation, "the review keys wait without reading the origin")
            expect(posted.withLock { $0 }, [change.identifier], "the review keys are consumed by TurnOver")

            AXReplay.load(codexSwitchFixture(title: "Second chat", body: second, web: 40, button: action))
            waitForCodexSwitch { trial.words.contains { $0.contains(action) } }
            guard let destination = API.focusTreeInterceptor else { Harness.fail("the destination has a browse document"); return }
            check(destination !== page && !page.isWaitingForNavigation, "the origin retires once the keys move to the destination")
            expect(AXReplay.id(of: destination.webArea), 40)
            expect(AXReplay.id(of: destination.elementAtPosition()), 17, "the button letter runs after the arrow")
            expect(trial.words.filter { $0.contains(second) || $0.contains(action) }.map { $0.contains(second) ? second : action },
                   [second, action], "Down reads the destination body exactly once before the button letter lands")
            check(!trial.words.contains { $0.contains(first) || $0.contains("Origin example button") }, "the departed buffer stays quiet")
            expect(posted.withLock { $0 }, [change.identifier])
        }
    }

    test("Codex numbered chats: an unconfirmed destination releases a held arrow at the discovery timeout") {
        let body = "The still-visible conversation describes Atlantic salmon."
        withCodexSwitchReplay(body: body) { module, page, trial, posted in
            page.passThrough = false
            let change = KeyboardGesture(identifier: "kb:control+2")!
            let down = KeyboardGesture(identifier: "kb:downArrow")!
            guard let switchChat = module.script(for: change), let start = page.buffer.offset(of: AXReplay.element(12)) else {
                Harness.fail("the switch command and the origin heading exist"); return
            }
            page.position = start
            ScriptHandler.executeScript(switchChat, gesture: change)
            AXReplay.load(codexSwitchFixture(title: "Incomplete destination", body: body))
            trial.queued = []
            runCodexReplayKey(down, on: page, named: "moveByLine_forward")
            check(page.isWaitingForNavigation && page.position == start, "the arrow waits for discovery to finish")
            check(!trial.words.contains { $0.contains(body) }, "the origin is quiet during discovery")

            waitForCodexSwitch { !page.isWaitingForNavigation && trial.words.contains { $0.contains(body) } }
            check(API.focusTreeInterceptor === page, "review resumes in the document that still owns focus")
            expect(AXReplay.id(of: page.elementAtPosition()), 14)
            expect(trial.words.filter { $0.contains(body) }.count, 1, "the held arrow is released once even without a confirmed destination")
            expect(posted.withLock { $0 }, [change.identifier])
        }
    }

    test("Codex numbered chats: the latest swallowed WebArea focus starts normal reading after the timeout") {
        let first = "The departed conversation describes Atlantic salmon."
        let second = "The late conversation describes Pacific albatrosses."
        withCodexSwitchReplay(body: first) { module, page, trial, posted in
            let change = KeyboardGesture(identifier: "kb:control+2")!
            guard let switchChat = module.script(for: change) else { Harness.fail("the gesture has a Codex command"); return }
            let started = Date()
            ScriptHandler.executeScript(switchChat, gesture: change)
            trial.queued = []

            var forwarded = 0
            module.handleEvent(Event(.gainFocus, page.rootObject)) { forwarded += 1 }
            AXReplay.load(codexSwitchFixture(title: "Second chat", body: nil, web: 40, hasComposer: false))
            let destination = BrowseModeHandler.shared.document(root: AXReplay.element(40))
            let focus = destination.rootObject
            destination.focusFromOutside = true
            API.setFocusObject(focus, ancestors: [], interceptor: destination)
            let gainFocus = Event(.gainFocus, focus)
            module.handleEvent(gainFocus) {
                forwarded += 1
                destination.handleEvent(gainFocus) {}
            }
            expect(forwarded, 0, "both WebArea events are held by the switch")
            check(!page.isWaitingForNavigation && destination.isWaitingForNavigation, "the new focus takes over the wait immediately")

            waitForCodexSwitch { !destination.isWaitingForNavigation }
            check(Date().timeIntervalSince(started) >= 2.45, "the transcript is still absent at the discovery deadline")
            check(API.focusTreeInterceptor === destination && !destination.isWaitingForNavigation, "the latest focused root is free to load normally")
            check(!destination.focusFromOutside, "the latest focus reaches the ordinary document handler after the timeout")

            // The provider finishes later without issuing another focus notification.
            AXReplay.load(codexSwitchFixture(title: "Second chat", body: second, web: 40))
            waitForCodexSwitch { destination.buffer.text.contains(second) }
            expect(AXReplay.id(of: API.focusObject?.element), 40, "the late transcript belongs to the latest native focus")
            check(!trial.words.contains { $0.contains(first) }, "no stale focus starts reading the origin")
            expect(posted.withLock { $0 }, [change.identifier])
        }
    }

    test("Codex numbered chats: a failed confirmed buffer releases review on the current root") {
        checkCodexConfirmedBufferFailure(atDeadline: false)
    }

    test("Codex numbered chats: the confirmed buffer deadline releases review while collection is blocked") {
        checkCodexConfirmedBufferFailure(atDeadline: true)
    }

    test("Codex numbered chats: VO-Shift-R waits for the destination reply") {
        let first = "The first reply describes Atlantic salmon."
        let second = "The second reply describes Pacific albatrosses."
        withCodexSwitchReplay(body: first) { module, page, trial, posted in
            config.setAppSetting("com.openai.codex", "readReplies", "off")
            let change = KeyboardGesture(identifier: "kb:control+2")!
            let read = KeyboardGesture(identifier: "kb:turnover+shift+r")!
            guard let switchChat = module.script(for: change), let readLatest = module.script(for: read) else {
                Harness.fail("both Codex commands exist"); return
            }
            ScriptHandler.executeScript(switchChat, gesture: change)
            AXReplay.load(codexSwitchFixture(title: "Second chat", body: first))
            trial.queued = []
            ScriptHandler.executeScript(readLatest, gesture: read)
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            check(page.isWaitingForNavigation, "the new title alone cannot release the manual read")
            check(!trial.words.contains { $0.contains(first) || $0.contains("no reply yet") }, "the stale reply and empty-reply message stay quiet")

            AXReplay.load(codexSwitchFixture(title: "Second chat", body: second, web: 40))
            waitForCodexSwitch { trial.words.contains { $0.contains(second) } }
            expect(AXReplay.id(of: API.focusTreeInterceptor?.webArea), 40)
            expect(trial.words.filter { $0 == "Second chat" || $0.contains(second) }.map { $0.contains(second) ? second : $0 },
                   ["Second chat", second],
                   "the title precedes a single manual read of the selected reply")
            check(!trial.words.contains { $0.contains(first) }, "the origin reply was never read")
            expect(posted.withLock { $0 }, [change.identifier])
        }
    }

    test("Codex numbered chats: activation cannot act on an origin button during a switch") {
        withCodexSwitchReplay(body: "A public sample conversation.", button: "Origin example button") { module, page, _, posted in
            page.passThrough = false
            let change = KeyboardGesture(identifier: "kb:control+2")!
            let enter = KeyboardGesture(identifier: "kb:enter")!
            let press = KeyboardGesture(identifier: "kb:turnover+space")!
            guard let switchChat = module.script(for: change), let activate = VoiceOverKeysPlugin().script(for: press),
                  let button = page.buffer.offset(of: AXReplay.element(17)) else {
                Harness.fail("the switch, activation command and origin button exist"); return
            }
            page.position = button
            ScriptHandler.executeScript(switchChat, gesture: change)
            runCodexReplayKey(enter, on: page, named: "activatePosition")
            runCodexReplayKey(KeyboardGesture(identifier: "kb:space")!, on: page, named: "activatePosition")
            ScriptHandler.executeScript(activate, gesture: press)
            check(page.isWaitingForNavigation && page.position == button, "activation attempts leave the held reading position alone")
            check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "Return, Space and VO-Space leave the native target alone")
            expect(posted.withLock { $0 }, [change.identifier], "none of the activation commands sends a native keystroke")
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

    test("Codex speech: a chat title and finished reply reach selected VoiceOver with redaction and source cancellation") {
        let title = "Sample chat"
        let answer = "The new answer is ready"
        guard let history = readCodex(documentTitle: title, body: ["An earlier reply"]),
              let finished = readCodex(documentTitle: title, body: [answer], turn: 220, prompt: 26) else {
            Harness.fail("both transcript snapshots are available"); return
        }
        let trial = ModeWordsTrial()
        let savedSession = Speech.voiceOverSession, savedOutput = Speech.voiceOverOutput
        let savedObserver = Speech.observer, savedHistory = Speech.history.value
        let module = CodexAppModule(pid: AXReplay.floor + 10, bundleIdentifier: "com.openai.codex", appName: "Codex")
        let session = VoiceOverSpeechSession(app: module.pid, voice: 22, activation: 3)
        defer {
            module.terminate()
            session.retire()
            Speech.voiceOverSession = savedSession
            Speech.voiceOverOutput = savedOutput
            Speech.observer = savedObserver
            Speech.history.value = savedHistory
            trial.restore()
        }
        Speech.outputTestDriver = nil
        Speech.voiceOverEnabledForOutput = { true }
        Speech.coexistingForOutput = { true }
        Speech.voiceOverSession = session
        var words: [String] = [], observed: [String] = []
        Speech.observer = { observed.append($0) }
        Speech.voiceOverOutput = { text, source, reply in
            words.append(text)
            session.offer(text, source: source, reply: reply)
            return true
        }
        config.presentation.reportDynamicContentChanges = true
        config.setAppSetting("com.openai.codex", "readReplies", "on")
        Core.withActiveForTesting(true) {
            let start = Date().addingTimeInterval(5)
            module.receive(history, manual: false, now: start)
            module.receive(finished, manual: false, now: start + 1)
            module.receive(finished, manual: false, now: start + 3)
            expect(words, [title, answer], "both announcements reach the selected VoiceOver route")
            module.receive(finished, manual: true, now: start + 4)
            expect(words, [title, answer, answer], "a reply explicitly requested for reading also reaches VoiceOver")
            check(observed.isEmpty, "no chat speech goes to plugin listeners")
            expect(Speech.history.value.map(\.text), savedHistory.map(\.text), "no chat speech reaches feedback history")

            Speech.speakOnly("Unrelated screen text")
            module.event_appModuleLoseFocus()
            expect(session.step(muted: false), .start)
            expect(session.take(), "Unrelated screen text", "leaving Codex drops its queued title and reply alone")
        }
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
                                nativeSiblingFocused: Bool = false, hasComposer: Bool = true, button: String? = nil) -> AXFixture {
    let focus = nativeHost ? 16 : (nativeSiblingFocused ? 41 : (composerFocused ? 15 : web))
    let webParent = nativeHost ? 16 : window
    let windowChildren = nativeHost ? [16, 41] : (nativeSiblingFocused ? [web, 41] : [web])
    func node(_ id: Int, _ role: String, _ attributes: [String: AXFixture.Value]) -> AXFixture.Node {
        var attrs = attributes
        attrs["AXRole"] = .string(role)
        return .init(id: id, attrs: attrs)
    }
    var webChildren = body == nil ? [] : [11]
    if button != nil { webChildren.append(17) }
    if hasComposer { webChildren.append(15) }
    var webAttributes: [String: AXFixture.Value] = ["AXTitle": .string(web == 10 ? title : "Codex"), "AXURL": .url(route),
                                                   "AXChildren": .elements(webChildren)]
    if !detachedComposer {
        webAttributes["AXParent"] = .element(webParent)
        webAttributes["AXWindow"] = .element(window)
    }
    var nodes = [
        node(0, "AXApplication", ["AXFocusedWindow": .element(window), "AXFocusedUIElement": .element(focus)]),
        node(window, "AXWindow", ["AXTitle": .string(windowTitle ?? title), "AXChildren": .elements(windowChildren),
                                  "AXParent": .element(0)]),
        node(web, "AXWebArea", webAttributes),
    ]
    if hasComposer {
        nodes.append(node(15, "AXTextArea", ["AXParent": .element(detachedComposer ? window : web),
                                              "AXTitle": .string("Work with Codex"), "AXValue": .string("")]))
    }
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
    if let button {
        var control = node(17, "AXButton", ["AXParent": .element(web), "AXTitle": .string(button)])
        control.actions = [kAXPressAction]
        nodes.append(control)
    }
    return .init(app: "Codex", bundle: "com.openai.codex", recorded: "synthetic", root: window, application: 0, focus: focus, nodes: nodes)
}

private func withCodexSwitchReplay(body: String, composerFocused: Bool = false, button: String? = nil,
                                  run: (CodexAppModule, BrowseModeDocument, ModeWordsTrial, OSAllocatedUnfairLock<[String]>) -> Void) {
    let previousPID = AXHandler.shared.activePid
    let poster = KeyboardGesture.poster
    let orderedPoster = KeyboardGesture.orderedPoster
    let trial = ModeWordsTrial()
    let posted = OSAllocatedUnfairLock(initialState: [String]())
    KeyboardGesture.poster = { key in posted.withLock { $0.append(key.identifier) } }
    KeyboardGesture.orderedPoster = KeyboardGesture.poster
    AXReplay.load(codexSwitchFixture(title: "First chat", body: body, composerFocused: composerFocused, button: button))
    let page = BrowseModeHandler.shared.document(root: AXReplay.element(10))
    let module = CodexAppModule(pid: page.webArea.pid, bundleIdentifier: "com.openai.codex", appName: "Codex")
    module.readerRunning = { true }
    AXHandler.shared.activePid = module.pid
    if composerFocused {
        API.setFocusObject(ObjectFactory.make(AXReplay.element(15)), ancestors: [page.rootObject], interceptor: page)
    } else { API.setFocusObject(page.rootObject, ancestors: [], interceptor: page) }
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

private func runCodexReplayKey(_ key: KeyboardGesture, on page: BrowseModeDocument, named name: String? = nil) {
    let script = page.script(for: key)
    if let name { expect(script?.name, name, "the browse key has its usual command") }
    if let script { ScriptHandler.executeScript(script, gesture: key) }
    else { key.send() }
}

private func checkCodexConfirmedBufferFailure(atDeadline: Bool) {
    let first = "The original conversation describes Atlantic salmon."
    let second = "The confirmed conversation describes Pacific albatrosses."
    withCodexSwitchReplay(body: first) { module, page, trial, posted in
        page.passThrough = false
        let change = KeyboardGesture(identifier: "kb:control+2")!
        let down = KeyboardGesture(identifier: "kb:downArrow")!
        guard let switchChat = module.script(for: change) else { Harness.fail("the gesture has a Codex command"); return }
        ScriptHandler.executeScript(switchChat, gesture: change)
        trial.queued = []
        runCodexReplayKey(down, on: page, named: "moveByLine_forward")
        var replayedOn: [Int] = []
        check(page.deferNavigationReading { replayedOn.append(AXReplay.id(of: $0.webArea) ?? -1) }, "the switch holds the replay probe")

        AXReplay.load(codexSwitchFixture(title: "Second chat", body: second, web: 40))
        let root = AXReplay.element(40)
        let release = DispatchSemaphore(value: 0)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let buffer = WebBuffer(webArea: root, collect: { _, focus, _ in
            // The first collection is created with origin focus. The confirmed rebuild starts after focus moves.
            if AXReplay.id(of: focus) == 40 {
                let firstConfirmedBuild = entered.withLock { started in
                    guard !started else { return false }
                    started = true
                    return true
                }
                if firstConfirmedBuild { _ = release.wait(timeout: .now() + 20) }
            }
            return WebBufferCollection(snapshot: AXSnapshot(nodes: [:]), documentText: "", focusedPart: nil,
                                       stop: .providerFailure, elapsedMs: 0)
        })
        let destination = BrowseModeDocument(webArea: root, buffer: buffer)
        BrowseModeHandler.shared.adopt(destination)
        defer { release.signal() }

        waitForCodexSwitch { entered.withLock { $0 } && API.focusTreeInterceptor === destination }
        guard buffer.isLoading && destination.isWaitingForNavigation else {
            Harness.fail("the confirmed destination owns the wait while its buffer is blocked"); return
        }
        check(!page.isWaitingForNavigation && replayedOn.isEmpty, "the origin retires and review waits for the destination buffer")

        if atDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(2.6))
            check(destination.isWaitingForNavigation && replayedOn.isEmpty, "confirmation extends the wait beyond discovery")
            waitForCodexSwitch(timeout: 12) { !destination.isWaitingForNavigation }
            check(buffer.isLoading, "the deadline releases review before the provider returns")
            expect(trial.words.filter { $0 == "loading page" }, ["loading page"], "the Down key reports the current buffer once")
        } else {
            release.signal()
            waitForCodexSwitch { !destination.isWaitingForNavigation }
            expect(buffer.status, .unavailable, "the failed collection reached the readiness check")
        }

        expect(replayedOn, [40], "the held reading queue drains once on the current Codex root")
        check(!trial.words.contains { $0.contains(first) || $0.contains(second) }, "review speaks no transcript from an unavailable buffer")
        expect(posted.withLock { $0 }, [change.identifier], "review sends no native keys")
        if atDeadline {
            release.signal()
            waitForBuffer(buffer)
            expect(replayedOn, [40], "the provider's late completion cannot replay review again")
        }
    }
}

private func waitForCodexSwitch(timeout: TimeInterval = 4, _ complete: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !complete(), Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    check(complete(), "the destination and its speech are ready")
}
