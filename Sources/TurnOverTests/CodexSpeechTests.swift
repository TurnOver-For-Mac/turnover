// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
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
