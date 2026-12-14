// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import TurnOverAX
import AXFixtures

private func runClaudeInput(_ script: Script?, _ key: KeyboardGesture) {
    script?.onKeyQueued?(key)
    script?.handler(key)
}

// Queue delivery can take several run-loop turns under load. The tests still check
// the full result, including duplicate keys and the wording of the expiry message.
private func waitForClaudeDelivery(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(1)
    while !ready(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
}

private func drainClaudeInput() {
    RunLoop.current.run(until: Date().addingTimeInterval(0.03))
}

func claudeBrowserReturnTests() {
    func withReturn(promptCount: Int = 1, _ body: (ClaudeBrowserReturn, BrowseModeDocument, Locked<[String]>, Locked<[String]>, ScriptableObject) -> Void) {
        let focus = API.focusObject, ancestors = API.focusAncestors, before = API.focusTreeInterceptor
        let sink = Speech.sink, poster = KeyboardGesture.poster, orderedPoster = KeyboardGesture.orderedPoster
        var fixture = AXFixture(app: "Public browser return", bundle: "test.claude-return", recorded: "synthetic", root: 0, application: 1, focus: 0, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://example.com/browser"), "AXParent": .element(1), "AXChildren": .elements([3])]),
            .init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXChildren": .elements([0, 2])]),
            .init(id: 2, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://claude.ai/epitaxy/public"), "AXParent": .element(1), "AXChildren": .elements([3])]),
            .init(id: 3, attrs: ["AXRole": .string("AXTextArea"), "AXTitle": .string("Prompt"), "AXParent": .element(0)]),
            .init(id: 4, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Other control"), "AXParent": .element(0)])
        ])
        if let root = fixture.nodes.firstIndex(where: { $0.id == 0 }) {
            fixture.nodes[root].attrs["AXChildren"] = .elements(promptCount == 0 ? [] : promptCount == 2 ? [3, 4] : [3])
        }
        if promptCount == 2, let duplicate = fixture.nodes.firstIndex(where: { $0.id == 4 }) {
            fixture.nodes[duplicate].attrs["AXRole"] = .string("AXTextArea")
            fixture.nodes[duplicate].attrs["AXTitle"] = .string("Prompt")
        }
        AXReplay.load(fixture)
        let source = BrowseModeDocument(webArea: AXReplay.element(0))
        // Replay assigns a separate fake pid to each node. Reuse the root identity across
        // the two pages so the fixture preserves the production same-process boundary.
        _ = AXReplay.element(0).set("AXURL", "https://claude.ai/epitaxy/public" as CFString)
        let destination = BrowseModeDocument(webArea: AXReplay.element(0))
        waitForBuffer(source.buffer)
        waitForBuffer(destination.buffer)
        API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [], interceptor: source)
        let owner = ScriptableObject()
        let state = ClaudeBrowserReturn(pid: AXReplay.element(0).pid)
        state.frontmostPID = { AXReplay.element(0).pid }
        state.hasNativeFocus = { $0.isSame(AXReplay.element(3)) }
        let sent = Locked<[String]>([]), said = Locked<[String]>([])
        KeyboardGesture.poster = { sent.value.append($0.identifier) }
        KeyboardGesture.orderedPoster = {
            sent.value.append($0.identifier)
            ScriptHandler.orderedKeySeen()
        }
        Speech.sink = { said.value.append($0) }
        let shortcut = KeyboardGesture(identifier: "kb:command+shift+b")!
        state.script(for: shortcut, owner: owner)?.handler(shortcut)
        API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [], interceptor: destination)
        destination.passThrough = false
        defer {
            state.cancel()
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            Speech.sink = sink; KeyboardGesture.poster = poster; KeyboardGesture.orderedPoster = orderedPoster
            API.setFocusObject(focus, ancestors: ancestors, interceptor: before)
            AXReplay.unload()
        }
        body(state, destination, sent, said, owner)
    }
    func waitForConfirmation(_ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(1)
        while !ready(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        check(ready(), "the destination Prompt was validated on the worker")
    }
    func type(_ text: String, state: ClaudeBrowserReturn, owner: ScriptableObject) {
        for letter in text {
            let key = KeyboardGesture(identifier: "kb:\(letter)")!
            let script = state.script(for: key, owner: owner)
            check(script != nil, "return typing is held ahead of browse commands")
            runClaudeInput(script, key)
        }
    }

    test("Claude browser return: delayed first typing waits for verified native Prompt and replays in order") {
        withReturn { state, page, sent, _, owner in
            var time = Date()
            state.now = { time }
            var completion: ((Bool) -> Void)?
            state.confirm = { target, done in
                check(target.isSame(AXReplay.element(3)), "only the exact cached destination Prompt is focused")
                completion = done
            }
            time = time.addingTimeInterval(1.7)   // inside the two second arming window
            type("okay", state: state, owner: owner)
            waitForConfirmation { completion != nil }
            expect(sent.value, ["kb:command+shift+b"], "no letter reaches an unverified target")
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:command+shift+b", "kb:o", "kb:k", "kb:a", "kb:y"], "held letters reach the verified Prompt once and in order")
            check(page.passThrough, "native Prompt verification restores focus mode")
        }
    }
    test("Claude browser return: a letter after the two second arming window is not held") {
        withReturn { state, _, sent, _, owner in
            var time = Date()
            state.now = { time }
            state.confirm = { _, _ in Harness.fail("a lapsed arming never focuses the Prompt") }
            time = time.addingTimeInterval(2.2)
            check(state.script(for: KeyboardGesture(identifier: "kb:o")!, owner: owner) == nil, "a late letter keeps its browse mode meaning")
            time = time.addingTimeInterval(-1)
            check(state.script(for: KeyboardGesture(identifier: "kb:o")!, owner: owner) == nil, "the lapse retired the arming for good")
            expect(sent.value, ["kb:command+shift+b"], "nothing is typed")
        }
    }
    test("Claude browser return: a letter just inside the arming window is held and replayed") {
        withReturn { state, _, sent, _, owner in
            var time = Date()
            state.now = { time }
            var completion: ((Bool) -> Void)?
            state.confirm = { _, done in completion = done }
            time = time.addingTimeInterval(1.8)
            type("o", state: state, owner: owner)
            waitForConfirmation { completion != nil }
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:command+shift+b", "kb:o"], "the held letter is replayed")
        }
    }
    test("Claude browser return: Prompt focus news preserves held letters before confirmation") {
        withReturn { state, page, sent, _, owner in
            var completion: ((Bool) -> Void)?
            state.confirm = { _, done in completion = done }
            type("o", state: state, owner: owner)
            state.handleEvent(Event(.gainFocus, ObjectFactory.make(AXReplay.element(3))))
            waitForConfirmation { completion != nil }
            page.passThrough = true
            type("k", state: state, owner: owner)
            let backspace = KeyboardGesture(identifier: "kb:backspace")!
            let script = state.script(for: backspace, owner: owner)
            check(script != nil, "Backspace also joins the active browser-return hold")
            runClaudeInput(script, backspace)
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:command+shift+b", "kb:o", "kb:k", "kb:backspace"], "native focus news cannot drop or reorder held keys")
        }
    }
    test("Claude browser return: opening the browser does not own ordinary typing") {
        withReturn { state, _, sent, _, owner in
            var confirmations = 0
            state.confirm = { _, _ in confirmations += 1 }
            let shortcut = KeyboardGesture(identifier: "kb:command+shift+b")!
            state.script(for: shortcut, owner: owner)?.handler(shortcut)
            check(state.script(for: KeyboardGesture(identifier: "kb:o")!, owner: owner) == nil, "the opening direction leaves typing alone")
            expect(confirmations, 0, "opening the browser never focuses the conversation Prompt")
            expect(sent.value, ["kb:command+shift+b", "kb:command+shift+b"], "each browser toggle is sent once")
        }
    }
    for count in [0, 2] {
        test("Claude browser return: \(count) matching Prompts cannot receive held typing") {
            withReturn(promptCount: count) { state, _, sent, said, owner in
                var time = Date()
                state.now = { time }
                var confirmations = 0
                state.confirm = { _, _ in confirmations += 1 }
                type("o", state: state, owner: owner)
                time = time.addingTimeInterval(0.501)
                RunLoop.current.run(until: Date().addingTimeInterval(0.06))
                waitForClaudeDelivery { said.value.contains { $0.contains("held text was not typed") } }
                expect(confirmations, 0, "a missing or ambiguous target is never focused")
                expect(sent.value, ["kb:command+shift+b"], "held text is never sent to a guessed target")
                check(said.value.contains { $0.contains("held text was not typed") }, "expired ambiguous typing is explained")
            }
        }
    }
    test("Claude browser return: ignored shortcut search becomes inert after half a second") {
        withReturn { state, destination, _, _, owner in
            var confirmations = 0
            state.confirm = { _, _ in confirmations += 1 }
            let source = BrowseModeDocument(webArea: AXReplay.element(0))
            API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [], interceptor: source)
            state.now = { Date().addingTimeInterval(1) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [], interceptor: destination)
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            expect(confirmations, 0, "an expired search has no timer left to focus a later page")
            check(state.script(for: KeyboardGesture(identifier: "kb:escape")!, owner: owner) == nil, "the next ordinary command retires the inert arm")
        }
    }
    test("Claude browser return: late Prompt confirmation still focuses when no typing is held") {
        withReturn { state, page, sent, _, _ in
            var time = Date()
            state.now = { time }
            var completion: ((Bool) -> Void)?
            state.confirm = { target, done in
                check(target.isSame(AXReplay.element(3)), "the shortcut asks for the destination Prompt")
                completion = done
            }
            waitForConfirmation { completion != nil }
            time = time.addingTimeInterval(0.501)
            completion?(true)
            check(page.passThrough, "a validated Prompt still gets focus mode after the typing deadline")
            expect(sent.value, ["kb:command+shift+b"], "the shortcut sends no typing")
        }
    }
    test("Claude browser return: a newer command retires held text and late confirmation") {
        withReturn { state, page, sent, _, owner in
            var completion: ((Bool) -> Void)?
            state.confirm = { _, done in completion = done }
            type("o", state: state, owner: owner)
            waitForConfirmation { completion != nil }
            check(state.script(for: KeyboardGesture(identifier: "kb:escape")!, owner: owner) == nil, "Escape retains its ordinary command")
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:command+shift+b"], "late confirmation cannot type after Escape")
            check(!page.passThrough, "late confirmation cannot undo browse mode")
        }
    }
    test("Claude browser return: focus departure retires held text") {
        withReturn { state, _, sent, _, owner in
            var completion: ((Bool) -> Void)?
            state.confirm = { _, done in completion = done }
            type("o", state: state, owner: owner)
            waitForConfirmation { completion != nil }
            state.handleEvent(Event(.gainFocus, ObjectFactory.make(AXReplay.element(4))))
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:command+shift+b"], "no held text is sent to another focused control")
        }
    }
    test("Claude browser return: half second typing deadline rejects late native focus truthfully") {
        withReturn { state, page, sent, said, owner in
            var time = Date()
            state.now = { time }
            var completion: ((Bool) -> Void)?
            state.confirm = { _, done in completion = done }
            type("o", state: state, owner: owner)
            waitForConfirmation { completion != nil }
            time = time.addingTimeInterval(0.501)
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:command+shift+b"], "expired typing is never sent")
            check(!page.passThrough, "expired confirmation cannot change the reader mode")
            check(said.value.contains { $0.contains("held text was not typed") }, "failure says that typing was not delivered")
        }
    }

    claudeConversationTypingTests()
}

private func claudeConversationTypingTests() {
    func withPage(conversation: Bool = true, promptFocused: Bool = false,
                  promptCount: Int = 1, editFocused: Bool = false,
                  _ body: (ClaudeAppModule, BrowseModeDocument, Locked<[String]>, Locked<[String]>) -> Void) {
        let focusBefore = API.focusObject, ancestorsBefore = API.focusAncestors, pageBefore = API.focusTreeInterceptor
        let sink = Speech.sink, poster = KeyboardGesture.poster, orderedPoster = KeyboardGesture.orderedPoster
        let savedConfig = config
        let focusID = editFocused ? 6 : (promptFocused ? 2 : 0)
        let url = conversation ? "https://claude.ai/epitaxy/public" : "https://example.com/browser"
        let children = [3, 4, 6] + (promptCount > 0 ? [2] : []) + (promptCount == 2 ? [7] : [])
        AXReplay.load(.init(app: "Public Claude conversation", bundle: "test.claude-conversation", recorded: "synthetic",
                            root: 0, application: 1, focus: focusID, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url(url), "AXParent": .element(1),
                                 "AXChildren": .elements(children)]),
            .init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXFocusedUIElement": .element(focusID)]),
            .init(id: 2, attrs: ["AXRole": .string("AXTextArea"), "AXTitle": .string("Prompt"), "AXValue": .string(""),
                                 "AXSelectedTextRange": .range(0, 0), "AXFocused": .bool(promptFocused), "AXParent": .element(0)]),
            .init(id: 3, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Public opening text"), "AXParent": .element(0)]),
            .init(id: 4, attrs: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXParent": .element(0), "AXChildren": .elements([5])]),
            .init(id: 5, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Public heading"), "AXParent": .element(4)]),
            .init(id: 6, attrs: ["AXRole": .string("AXTextArea"), "AXTitle": .string("Edit message"), "AXParent": .element(0)]),
            .init(id: 7, attrs: ["AXRole": .string("AXTextArea"), "AXTitle": .string("Prompt"), "AXParent": .element(0)])
        ]))
        let root = AXReplay.element(0), focusElement = AXReplay.element(focusID)
        // Replay assigns each node its own PID. The shared page-change hook asks for the module of the root.
        let bundle = "pid.\(root.pid)"
        AppModuleHandler.shared.register(ClaudeAppModule.self, for: bundle)
        let sent = Locked<[String]>([]), said = Locked<[String]>([])
        KeyboardGesture.poster = { sent.value.append($0.identifier) }
        KeyboardGesture.orderedPoster = {
            sent.value.append($0.identifier)
            ScriptHandler.orderedKeySeen()
        }
        Speech.sink = { said.value.append($0) }
        config.general.keyboardStyle = "mac"
        config.keyboard.userGestures = [:]
        KeySettings.refresh()
        defer {
            API.setFocusObject(focusBefore, ancestors: ancestorsBefore, interceptor: pageBefore)
            AppModuleHandler.shared.unregister(bundleIdentifier: bundle)
            config = savedConfig
            KeySettings.refresh()
            Speech.sink = sink
            KeyboardGesture.poster = poster
            KeyboardGesture.orderedPoster = orderedPoster
            AXReplay.unload()
        }
        guard let module = AppModuleHandler.shared.appModule(for: root.pid) as? ClaudeAppModule else {
            Harness.fail("the replay web area has a registered Claude module")
            return
        }
        let page = BrowseModeDocument(webArea: root)
        API.setFocusObject(ObjectFactory.make(focusElement), ancestors: [], interceptor: page)
        page.passThrough = promptFocused
        waitForBuffer(page.buffer)
        module.browserReturn.frontmostPID = { root.pid }
        module.browserReturn.hasNativeFocus = { $0.isSame(AXReplay.element(2)) }
        defer {
            module.browserReturn.cancel()
            ScriptHandler.resetOrderedLane()
            drainClaudeInput()
        }
        body(module, page, sent, said)
    }

    func resolve(_ identifier: String) -> (Script?, KeyboardGesture) {
        let key = KeyboardGesture(identifier: identifier)!
        let arrival = ScriptHandler.noteKeyArrived(key)
        let script = ScriptHandler.$keyArrival.withValue(arrival) {
            ScriptHandler.findScript(for: key, frontmostBundle: { nil })
        }
        return (script, key)
    }

    func press(_ identifier: String) -> String? {
        let (script, key) = resolve(identifier)
        runClaudeInput(script, key)
        return script?.name
    }

    func sendScript(_ module: ClaudeAppModule, key: KeyboardGesture, arrival: Int? = nil) -> Script? {
        let arrival = arrival ?? ScriptHandler.noteKeyArrived(key)
        return ScriptHandler.$keyArrival.withValue(arrival) { module.script(for: key) }
    }

    func navigate(_ page: BrowseModeDocument, to path: String = "new") {
        expect(page.webArea.set("AXURL", "https://claude.ai/epitaxy/public-\(path)" as CFString), .success, "the conversation address changed")
        check(page.refreshIfNavigated(), "the web area recognized the changed address")
    }

    func gainRoot(_ module: ClaudeAppModule, _ page: BrowseModeDocument) {
        let root = ObjectFactory.make(page.webArea)
        API.setFocusObject(root, ancestors: [], interceptor: page)
        let event = Event(.gainFocus, root)
        module.handleEvent(event) { page.handleEvent(event) {} }
    }

    func waitForConfirmation(_ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(1)
        while !ready(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        check(ready(), "the real resolver requested native focus at the replay Prompt")
    }

    test("Claude conversation: sending the Prompt retains focus mode across a new address until a navigation key") {
        withPage(promptFocused: true) { module, page, sent, _ in
            @MainActor func sendPrompt() -> String? {
                let key = KeyboardGesture(identifier: "kb:enter")!
                let script = sendScript(module, key: key)
                runClaudeInput(script, key)
                return script?.name
            }
            expect(sendPrompt(), "claude_sendPrompt", "Enter in the focused Prompt takes Claude's send command")
            expect(page.webArea.set("AXURL", "https://claude.ai/epitaxy/public-first" as CFString), .success, "the first conversation address changed")
            check(page.refreshIfNavigated(), "the same web area recognized the first changed address")
            check(page.passThrough, "focus mode survives the address assigned to the sent message")

            page.passThrough = true
            expect(sendPrompt(), "claude_sendPrompt", "the next send also arms focus preservation")
            let (navigation, _) = resolve("kb:turnover+rightArrow")
            check(navigation != nil, "the intervening key resolves to a navigation command")
            expect(page.webArea.set("AXURL", "https://claude.ai/epitaxy/public-second" as CFString), .success, "the second conversation address changed")
            check(page.refreshIfNavigated(), "the same web area recognized the second changed address")
            check(!page.passThrough, "an intervening navigation key lets a new document start in browse mode")
            expect(sent.value, ["kb:enter", "kb:enter"], "both Enter presses reached Claude once")
        }
    }

    test("Claude conversation: root focus on the new conversation address restores the sent Prompt once") {
        withPage(promptFocused: true) { module, page, sent, _ in
            var completion: ((Bool) -> Void)?
            module.browserReturn.hasNativeFocus = { $0.isSame(page.webArea) || $0.isSame(AXReplay.element(2)) }
            module.browserReturn.confirm = { target, done in
                check(target.isSame(AXReplay.element(2)), "the changed page restores the unique Prompt")
                completion = done
            }
            let enter = KeyboardGesture(identifier: "kb:enter")!
            runClaudeInput(sendScript(module, key: enter), enter)
            expect(page.webArea.set("AXURL", "https://claude.ai/epitaxy/public-sent" as CFString), .success, "the send assigned a new address")
            gainRoot(module, page)
            waitForConfirmation { completion != nil }
            completion?(true)
            check(page.passThrough, "the reloaded conversation returns to focus mode")
            expect(sent.value, ["kb:enter"], "focus restoration does not send another message")
        }
    }

    for (description, identifiers) in [
        ("one letter", ["kb:z"]),
        ("a word containing a quick-key letter", ["kb:s", "kb:o", "kb:f"]),
        ("quick-key, Shift, Space and Backspace after typing starts", ["kb:s", "kb:h", "kb:shift+f", "kb:space", "kb:backspace"]),
        ("digits and punctuation", ["kb:0", "kb:-"])
    ] {
        test("Claude conversation: \(description) wait for the Prompt and replay in order") {
            withPage { module, page, sent, said in
                var completion: ((Bool) -> Void)?
                module.browserReturn.confirm = { target, done in
                    check(target.isSame(AXReplay.element(2)), "the native focus request targets the unique Prompt")
                    completion = done
                }
                for identifier in identifiers {
                    expect(press(identifier), "claude_typeInPrompt", "Claude handles the otherwise trapped typing")
                }
                waitForConfirmation { completion != nil }
                expect(sent.value, [], "no key is posted before native focus confirmation")
                completion?(true)
                drainClaudeInput()
                expect(sent.value, identifiers, "keys reach the verified Prompt once in arrival order")
                check(page.passThrough, "the verified Prompt is in focus mode")
                check(!said.value.contains { $0.localizedCaseInsensitiveContains("browse mode") }, "the held keys produce no browse-mode warning")
            }
        }
    }

    test("Claude conversation: H still navigates to the next heading before a typing hold starts") {
        withPage { module, page, sent, _ in
            module.browserReturn.confirm = { _, _ in Harness.fail("a quick key on its own does not open the Prompt") }
            page.position = 0
            guard let heading = page.buffer.find(from: page.position, forward: true, roles: ["AXHeading"])?.offset else {
                Harness.fail("the heading is in the replay buffer")
                return
            }
            expect(press("kb:h"), "vo_nextHeading", "the real resolver keeps the heading command")
            expect(page.position, heading, "the command moves the browse position to the heading")
            expect(sent.value, [], "the heading key is never sent to the Prompt")
            check(!page.passThrough, "heading navigation stays in browse mode")
        }
    }

    test("Claude conversation: an unbound letter keeps its browse trap on Claude's browser page") {
        withPage(conversation: false) { module, page, sent, _ in
            module.browserReturn.confirm = { _, _ in Harness.fail("the browser page must not request Prompt focus") }
            expect(press("kb:z"), BrowseModeDocument.trapScriptName, "the real resolver uses the ordinary trap")
            expect(sent.value, [], "the browser page receives no letter")
            check(!page.passThrough, "the browser page stays in browse mode")
        }
    }

    test("Claude conversation: Command, Control and TurnOver chords keep their ordinary resolution") {
        withPage { module, page, sent, _ in
            module.browserReturn.confirm = { _, _ in Harness.fail("a modified chord must not request Prompt focus") }
            for modifier in ["command", "control", "turnover"] {
                let (script, _) = resolve("kb:\(modifier)+z")
                check(script?.name != "claude_typeInPrompt", "typing does not capture a \(modifier) chord")
            }
            expect(sent.value, [], "no chord is replayed into the Prompt")
            check(!page.passThrough, "chord lookup does not switch modes")
        }
    }

    test("Claude conversation: half a second expires held typing before late native focus confirmation") {
        withPage { module, page, sent, _ in
            var time = Date()
            var completion: ((Bool) -> Void)?
            module.browserReturn.now = { time }
            module.browserReturn.confirm = { _, done in completion = done }
            expect(press("kb:z"), "claude_typeInPrompt", "Claude holds the letter before expiry")
            waitForConfirmation { completion != nil }
            time = time.addingTimeInterval(0.501)
            completion?(true)
            drainClaudeInput()
            expect(sent.value, [], "a late confirmation posts no held key")
            check(!page.passThrough, "a late confirmation cannot re-enter focus mode")
        }
    }

    for count in [0, 2] {
        test("Claude conversation: \(count) matching Prompts leave typing with the ordinary browse trap") {
            withPage(promptCount: count) { module, _, sent, _ in
                module.browserReturn.confirm = { _, _ in Harness.fail("only a unique Prompt can take focus") }
                expect(press("kb:s"), BrowseModeDocument.trapScriptName, "Claude leaves the ordinary browse trap in place")
                expect(sent.value, [], "no text is replayed")
            }
        }
    }

    test("Claude conversation: typing in a message-edit field does not redirect to the Prompt") {
        withPage(editFocused: true) { module, page, sent, _ in
            let key = KeyboardGesture(identifier: "kb:s")!
            // The fixture's edit has a distinct fake PID, so call the root's trap hook explicitly.
            check(module.scriptForBrowseModeTrap(key, in: page) == nil, "the editable field keeps its ordinary browse handling")
            expect(sent.value, [], "no key crosses from the message-edit field into the Prompt")
        }
    }

    for interruption in ["app loss", "page change", "native focus refusal", "frontmost app change", "navigation"] {
        test("Claude conversation: \(interruption) prevents replay and explains held typing loss") {
            withPage { module, page, sent, said in
                var completion: ((Bool) -> Void)?
                module.browserReturn.confirm = { _, done in completion = done }
                expect(press("kb:s"), "claude_typeInPrompt", "typing is first held")
                waitForConfirmation { completion != nil }
                switch interruption {
                case "app loss":
                    module.browserReturn.handleEvent(Event(.appModuleLoseFocus, ObjectFactory.make(page.webArea)))
                case "page change":
                    navigate(page)
                case "frontmost app change":
                    module.browserReturn.frontmostPID = { nil }
                case "navigation":
                    check(press("kb:turnover+rightArrow") != "claude_typeInPrompt", "navigation keeps its ordinary command")
                default:
                    break
                }
                completion?(interruption != "native focus refusal")
                drainClaudeInput()
                expect(sent.value, [], "the abandoned run cannot deliver its key")
                check(!page.passThrough, "the abandoned run does not enter focus mode")
                expect(said.value.count { $0.contains("held text was not typed") }, 1, "the held typing failure is spoken once")
            }
        }
    }

    test("Claude conversation: a counted burst joins the active hold through the input queue and stays masked") {
        withPage { module, _, sent, _ in
            let priorObserver = Log.observer
            let priorLevel = Log.level
            let priorPassThrough = InputManager.onPassThrough
            let lines = Locked<[String]>([])
            var noted: [String] = []
            Log.level = .io
            Log.observer = { lines.value.append($0) }
            InputManager.onPassThrough = { noted.append($0.identifier) }
            defer {
                Log.observer = priorObserver
                Log.level = priorLevel
                InputManager.onPassThrough = priorPassThrough
            }
            let ids = ["kb:s", "kb:o", "kb:f"]
            let keys = ids.map { KeyboardGesture(identifier: $0)! }
            var completion: ((Bool) -> Void)?
            module.browserReturn.confirm = { _, done in completion = done }
            @MainActor func input(_ key: KeyboardGesture, arrival: Int) {
                ScriptHandler.$keyArrival.withValue(arrival) {
                    check(InputManager.handleKeyDown(key), "the keyboard handler takes each key")
                }
            }
            input(keys[0], arrival: ScriptHandler.noteKeyArrived(keys[0]))
            waitForConfirmation { completion != nil }
            let second = ScriptHandler.noteKeyArrived(keys[1])
            let third = ScriptHandler.noteKeyArrived(keys[2])
            completion?(true)
            expect(sent.value, [], "confirmation waits for both counted keys to be decided")
            input(keys[1], arrival: second)
            input(keys[2], arrival: third)
            drainClaudeInput()
            waitForClaudeDelivery { sent.value.count >= ids.count && noted.count >= ids.count }
            expect(sent.value, ids, "all three keys are replayed in order")
            expect(noted, ids, "native delivery also notifies the typing echo path once per key")
            let records = lines.value.filter { $0.hasPrefix("input ") || $0.hasPrefix("script claude_typeInPrompt ") }
            expect(records.count { $0.contains("(a typed key)") }, 6, "three input and three script log lines are masked")
            check(records.allSatisfy { line in !ids.contains { line.contains($0) } }, "no held key identifier is logged")
        }
    }

    test("Claude conversation: a deferred script refused by the switcher cannot replay held typing") {
        withPage { module, page, sent, said in
            let priorObserver = Log.observer, priorLevel = Log.level
            let lines = Locked<[String]>([])
            Log.level = .io
            Log.observer = { lines.value.append($0) }
            defer { Log.observer = priorObserver; Log.level = priorLevel }
            var completion: ((Bool) -> Void)?
            module.browserReturn.confirm = { _, done in completion = done }
            expect(press("kb:s"), "claude_typeInPrompt", "the first key starts the hold")
            waitForConfirmation { completion != nil }

            let key = KeyboardGesture(identifier: "kb:o")!
            let arrival = ScriptHandler.noteKeyArrived(key)
            var destinationIsCurrent = true
            ScriptHandler.queueInput(key, isCurrent: { destinationIsCurrent }) { deferred in
                ScriptHandler.$keyArrival.withValue(arrival) {
                    check(InputManager.handleKeyDown(deferred), "the deferred key queues its typing script")
                }
                destinationIsCurrent = false
                completion?(true)
                check(!page.passThrough, "confirmation waits for the queued script's refusal check")
            }
            drainClaudeInput()

            expect(sent.value, [], "the interrupted hold posts no keys")
            check(!page.passThrough, "the refused script cannot finish the focus change")
            expect(said.value.count { $0.contains("held text was not typed") }, 1, "the interrupted typing run is explained once")
            let refusals = lines.value.filter { $0.contains("dropped: the switcher's destination changed") }
            expect(refusals.count, 1, "the script reaches the core's refusal check")
            check(refusals.allSatisfy { $0.contains("(a typed key)") }, "the refusal does not log the typed key")
        }
    }

    test("Claude conversation: the hold also admits a burst looked up before any of its scripts run") {
        withPage { module, _, sent, _ in
            let ids = ["kb:s", "kb:o", "kb:f"]
            let keys = ids.map { KeyboardGesture(identifier: $0)! }
            let arrivals = keys.map { ScriptHandler.noteKeyArrived($0) }
            var completion: ((Bool) -> Void)?
            module.browserReturn.confirm = { _, done in completion = done }
            for (key, arrival) in zip(keys, arrivals) {
                ScriptHandler.$keyArrival.withValue(arrival) {
                    check(InputManager.handleKeyDown(key), "every key is taken in the input decision")
                }
            }
            waitForConfirmation { completion != nil }
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ids, "the quick-key letter joins even when all lookups precede the first script")
        }
    }

    test("Claude conversation: typing resolved again in the ordered lane can start a Prompt hold") {
        withPage { module, _, sent, _ in
            var completion: ((Bool) -> Void)?
            module.browserReturn.confirm = { _, done in completion = done }
            let key = KeyboardGesture(identifier: "kb:s")!
            ScriptHandler.queueInOrder(key, lookUp: true, notes: true, masked: true)
            waitForConfirmation { completion != nil }
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:s"], "a key looked up in the lane is admitted and posted once")
        }
    }

    test("Claude conversation: holding uses the press timestamp even when lookup is delayed") {
        withPage { module, _, sent, _ in
            module.browserReturn.confirm = { _, _ in Harness.fail("expired input cannot request focus") }
            let base = KeyboardGesture(identifier: "kb:s")!
            let stamp = KeyboardEventTime.quartzTicks(DispatchTime.now().uptimeNanoseconds - 600_000_000)
            let key = KeyboardGesture(keyCode: base.keyCode, modifiers: base.modifiers, characters: base.characters,
                                      timestamp: stamp, isRepeat: false, flags: base.flags)
            let arrival = ScriptHandler.noteKeyArrived(key)
            ScriptHandler.$keyArrival.withValue(arrival) {
                expect(ScriptHandler.findScript(for: key, frontmostBundle: { nil })?.name,
                       BrowseModeDocument.trapScriptName, "a late lookup leaves input with browse mode")
            }
            expect(sent.value, [], "the expired key was never taken for the Prompt")
        }
    }

    test("Claude conversation: an ordered replay waiting for the tap still expires from the first press") {
        withPage { module, _, sent, said in
            var time = Date()
            module.browserReturn.now = { time }
            var completion: ((Bool) -> Void)?
            module.browserReturn.confirm = { _, done in completion = done }
            KeyboardGesture.orderedPoster = { sent.value.append($0.identifier) }
            _ = press("kb:s")
            _ = press("kb:o")
            waitForConfirmation { completion != nil }
            completion?(true)
            drainClaudeInput()
            expect(sent.value, ["kb:s"], "the second held key is still waiting for the tap")
            time = time.addingTimeInterval(0.501)
            ScriptHandler.orderedKeySeen()
            drainClaudeInput()
            expect(sent.value, ["kb:s"], "the second key has expired before it can be delivered")
            check(said.value.contains { $0.contains("held text was not typed") }, "the expired replay is explained")
        }
    }

    test("Claude conversation: Enter reaches Claude once even when focus changes before its script runs") {
        withPage(promptFocused: true) { module, page, sent, _ in
            let key = KeyboardGesture(identifier: "kb:enter")!
            let script = sendScript(module, key: key)
            expect(script?.name, "claude_sendPrompt", "Enter was resolved in the Prompt")
            script?.onKeyQueued?(key)
            API.setFocusObject(ObjectFactory.make(page.webArea), ancestors: [], interceptor: page)
            script?.handler(key)
            expect(sent.value, ["kb:enter"], "the failed focus check does not swallow Enter")
            check(!module.browserReturn.tracksSend, "an unverified send does not arm focus retention")
        }
    }

    test("Claude conversation: queued Enter reaches Claude before later native typing and is reported as pass-through") {
        withPage(promptFocused: true) { module, page, sent, _ in
            let previous = InputManager.onPassThrough
            var passed: [String] = []
            InputManager.onPassThrough = { passed.append($0.identifier) }
            defer { InputManager.onPassThrough = previous }
            let enter = KeyboardGesture(identifier: "kb:enter")!
            guard let script = sendScript(module, key: enter) else {
                Harness.fail("the focused Prompt takes Enter")
                return
            }
            ScriptHandler.queueScript(script, gesture: enter)
            let next = KeyboardGesture(identifier: "kb:s")!
            let arrival = ScriptHandler.noteKeyArrived(next)
            ScriptHandler.$keyArrival.withValue(arrival) {
                // The fixture's focused Prompt and web area use separate PIDs.
                _ = module.script(for: next)
                check(InputManager.handleKeyDown(next), "later native typing must wait for the queued Enter")
            }
            drainClaudeInput()
            expect(sent.value, ["kb:enter", "kb:s"], "the next letter cannot be sent as part of the message")
            expect(passed.count { $0 == "kb:enter" }, 1, "Enter reaches pass-through watchers once")
            navigate(page)
            check(page.passThrough, "typing in the focused Prompt advances the tracked send")
        }
    }

    test("Claude conversation: a navigation key already at the tap invalidates a deferred Enter record") {
        withPage(promptFocused: true) { module, page, sent, _ in
            let enter = KeyboardGesture(identifier: "kb:enter")!
            let arrival = ScriptHandler.noteKeyArrived(enter)
            ScriptHandler.noteKeyArrived(KeyboardGesture(identifier: "kb:turnover+rightArrow")!)
            runClaudeInput(sendScript(module, key: enter, arrival: arrival), enter)
            navigate(page)
            expect(sent.value, ["kb:enter"], "the deferred Enter still reaches Claude")
            check(!page.passThrough, "the send cannot include a navigation key counted before lookup")
        }
    }

    for retirement in ["no send", "other focus", "foreground", "reply finished", "two minutes"] {
        test("Claude conversation: \(retirement) leaves a later page change in browse mode") {
            withPage(promptFocused: true) { module, page, _, _ in
                var time = Date()
                module.browserReturn.now = { time }
                module.browserReturn.confirm = { _, _ in Harness.fail("an obsolete send cannot restore Prompt focus") }
                if retirement != "no send" {
                    let enter = KeyboardGesture(identifier: "kb:enter")!
                    runClaudeInput(sendScript(module, key: enter), enter)
                }
                switch retirement {
                case "other focus":
                    let other = ObjectFactory.make(AXReplay.element(6))
                    API.setFocusObject(other, ancestors: [], interceptor: page)
                    module.browserReturn.handleEvent(Event(.gainFocus, other))
                    API.setFocusObject(ObjectFactory.make(AXReplay.element(2)), ancestors: [], interceptor: page)
                case "foreground":
                    module.browserReturn.handleEvent(Event(.foreground, ObjectFactory.make(page.webArea)))
                case "reply finished":
                    module.browserReturn.replyFinished()
                case "two minutes":
                    time = time.addingTimeInterval(120.001)
                default:
                    break
                }
                navigate(page)
                check(!page.passThrough, "the obsolete or absent send does not keep focus mode")
                gainRoot(module, page)
                drainClaudeInput()
            }
        }
    }

    test("Claude conversation: root focus at the same address does not move the keyboard back to the Prompt") {
        withPage(promptFocused: true) { module, page, _, _ in
            let enter = KeyboardGesture(identifier: "kb:enter")!
            runClaudeInput(sendScript(module, key: enter), enter)
            module.browserReturn.confirm = { _, _ in Harness.fail("an unchanged page did not request Prompt focus") }
            gainRoot(module, page)
            drainClaudeInput()
            check(!module.browserReturn.tracksSend, "root focus on the unchanged page retires the send")
            check(API.focusObject?.isSameElement(as: page.webArea) == true, "root focus stays where Claude left it")
        }
    }

    test("Claude conversation: navigation during a pending page restore cannot move focus back") {
        withPage(promptFocused: true) { module, page, sent, _ in
            let enter = KeyboardGesture(identifier: "kb:enter")!
            runClaudeInput(sendScript(module, key: enter), enter)
            var completion: ((Bool) -> Void)?
            module.browserReturn.hasNativeFocus = { _ in true }
            module.browserReturn.confirm = { _, done in completion = done }
            expect(page.webArea.set("AXURL", "https://claude.ai/epitaxy/public-sent" as CFString), .success, "the send assigned a new address")
            gainRoot(module, page)
            waitForConfirmation { completion != nil }
            _ = resolve("kb:turnover+rightArrow")
            completion?(true)
            check(!page.passThrough, "the confirmation cannot re-enter focus mode after navigation")
            expect(sent.value, ["kb:enter"], "the abandoned restoration posts nothing")
        }
    }

    test("Claude conversation: failed restoration after sending explains subsequent held typing") {
        withPage(promptFocused: true) { module, page, sent, said in
            let enter = KeyboardGesture(identifier: "kb:enter")!
            runClaudeInput(sendScript(module, key: enter), enter)
            var completion: ((Bool) -> Void)?
            module.browserReturn.hasNativeFocus = { $0.isSame(page.webArea) }
            module.browserReturn.confirm = { _, done in completion = done }
            expect(page.webArea.set("AXURL", "https://claude.ai/epitaxy/public-sent" as CFString), .success, "the send assigned a new address")
            gainRoot(module, page)
            waitForConfirmation { completion != nil }
            expect(press("kb:s"), "claude_typeInPrompt", "typing may join the pending restore where the Prompt is unique")
            completion?(false)
            drainClaudeInput()
            expect(sent.value, ["kb:enter"], "the failed restore does not post the letter")
            check(said.value.contains { $0.contains("held text was not typed") }, "the letter lost after sending is explained")
        }
    }

}
