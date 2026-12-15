// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import TurnOverAX
import AXFixtures

func activationFeedbackTests() {
    test("activation feedback: a button that renamed itself says its new name, not pressed") {
        func state(_ title: String) -> AXUIElement {
            AXReplay.load(.init(app: "Public sample", bundle: "test.rename", recorded: "synthetic", root: 0, application: 0, focus: 1, nodes: [
                .init(id: 0, attrs: ["AXRole": .string("AXApplication")]),
                .init(id: 1, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string(title)]),
            ]))
            return AXReplay.element(1)
        }
        defer { AXReplay.unload() }
        let play = BrowseModeDocument.ControlState(state("play"))
        let pause = BrowseModeDocument.ControlState(state("pause"))
        check(BrowseModeDocument.ControlState.renamedSpeech(before: play, now: pause) == "pause", "play to pause says pause")
        check(BrowseModeDocument.ControlState.renamedSpeech(before: play, now: play) == nil, "same name says nothing here")
        var toggled = pause
        toggled.value = 1
        check(BrowseModeDocument.ControlState.renamedSpeech(before: play, now: toggled) == nil, "a state change is said as a state")
    }

    test("activation feedback: recovery uses the app's reported focus after OK") {
        func load(focused: Int, window: Int) {
            AXReplay.load(.init(app: "Public sample", bundle: "test.activation-feedback", recorded: "synthetic",
                                root: 0, application: 0, focus: focused, nodes: [
                .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(window),
                                     "AXFocusedUIElement": .element(focused)]),
                .init(id: 1, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("OK"), "AXWindow": .element(2)]),
                .init(id: 2, attrs: ["AXRole": .string("AXWindow")]),
                .init(id: 3, attrs: ["AXRole": .string("AXWindow")]),
                .init(id: 4, attrs: ["AXRole": .string("AXTextField"), "AXWindow": .element(3)]),
            ]))
        }
        defer { AXReplay.unload() }

        load(focused: 4, window: 3)
        let replacement = AXHandler.browseButtonReplacement(in: AXReplay.element(0), oldButton: AXReplay.element(1),
                                                            oldWindow: AXReplay.element(2))
        check(replacement?.focus.isSame(AXReplay.element(4)) == true, "adopt the control the app actually focused")
        check(replacement?.window?.isSame(AXReplay.element(3)) == true, "update the foreground for the new window")

        load(focused: 1, window: 3)
        let window = AXHandler.browseButtonReplacement(in: AXReplay.element(0), oldButton: AXReplay.element(1),
                                                       oldWindow: AXReplay.element(2))
        check(window?.focus.isSame(AXReplay.element(3)) == true, "use the app's focused window if the button is stale")

        load(focused: 1, window: 2)
        let unchanged = AXHandler.browseButtonReplacement(in: AXReplay.element(0), oldButton: AXReplay.element(1),
                                                          oldWindow: AXReplay.element(2))
        check(unchanged == nil, "a background window creation does not move focus")
    }

    test("activation feedback: return from Drive only when it confirms there are no windows") {
        func load(_ windows: AXFixture.Value?) {
            var attrs: [String: AXFixture.Value] = ["AXRole": .string("AXApplication")]
            attrs["AXWindows"] = windows
            AXReplay.load(.init(app: "Public sample", bundle: "test.activation-feedback", recorded: "synthetic",
                                root: 0, application: 0, focus: 0, nodes: [
                .init(id: 0, attrs: attrs),
                .init(id: 1, attrs: ["AXRole": .string("AXWindow")]),
            ]))
        }
        defer { AXReplay.unload() }
        load(.elements([]))
        check(AXHandler.driveAlertEnded(in: AXReplay.element(0)), "a successful empty windows list confirms closure")
        load(.elements([1]))
        check(!AXHandler.driveAlertEnded(in: AXReplay.element(0)), "an open window keeps the reader in Drive")
        load(nil)
        check(!AXHandler.driveAlertEnded(in: AXReplay.element(0)), "missing window data cannot switch apps")
    }

    for scenario in ["removed late", "stays on page", "detached but still accessible", "removed after navigation"] {
        test("browse VO-Space: \(scenario)") {
            guard AXReplay.isAvailable else { return }
            let address = "https://example.com/items"
            let root = 4_510, source = 4_511, destination = 4_512
            func load(buttonPresent: Bool, detached: Bool = false) {
                var nodes: [AXFixture.Node] = [
                    .init(id: root, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url(address),
                                            "AXChildren": .elements(buttonPresent ? [source, destination] : [destination])]),
                    .init(id: destination, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Next item"),
                                                   "AXParent": .element(root)])
                ]
                if buttonPresent || detached {
                    nodes.append(.init(id: source, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Remove"),
                                                          "AXParent": .element(root)], actions: ["AXPress"]))
                }
                AXReplay.load(.init(app: "Public sample", bundle: "test.press-removal", recorded: "synthetic",
                                    root: root, application: nil, focus: root, nodes: nodes))
            }
            let savedFocus = API.focusObject, savedAncestors = API.focusAncestors
            let savedPage = API.focusTreeInterceptor, savedSink = Speech.sink
            let savedKey = InputManager.lastKeyDownAt
            defer {
                API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage)
                BrowseModeHandler.shared.forget(pid: AXReplay.element(root).pid)
                Speech.sink = savedSink
                InputManager.lastKeyDownAt = savedKey
                AXReplay.unload()
            }
            load(buttonPresent: true)
            let webArea = AXReplay.element(root), button = AXReplay.element(source)
            let page = BrowseModeHandler.shared.document(root: webArea)
            waitForBuffer(page.buffer)
            check(page.makeTextInfo(.all) is BufferTextInfo, "the reader speaks from the published copy")
            page.announcedURL = address
            guard let offset = page.buffer.offset(of: button) else { Harness.fail("a button in the copy"); return }
            page.position = offset
            API.setFocusObject(ObjectFactory.make(webArea), ancestors: [], interceptor: page)
            var said: [String] = []
            Speech.sink = { said.append($0) }
            let plugin = VoiceOverKeysPlugin()
            guard let gesture = KeyboardGesture(identifier: "kb:turnover+space"),
                  let command = plugin.script(named: "vo_defaultAction") else { Harness.fail("the VO-Space command"); return }
            command.handler(gesture)
            expect(AXReplay.actions.map { $0.action }, ["AXPress"], "the actual button was pressed once")
            RunLoop.current.run(until: Date().addingTimeInterval(0.30))
            expect(said, [], "the button is still there after earlier checks")
            if scenario == "removed after navigation" {
                InputManager.lastKeyDownAt = Date()
                page.position = page.buffer.offset(of: AXReplay.element(destination)) ?? 0
            }
            let detached = scenario == "detached but still accessible"
            if scenario != "stays on page" { load(buttonPresent: false, detached: detached) }
            RunLoop.current.run(until: Date().addingTimeInterval(scenario == "stays on page" || detached ? 2.8 : 0.55))
            waitForBuffer(page.buffer)
            expect(said.filter { $0.contains("Next item") }.count, scenario == "removed late" || detached ? 1 : 0,
                   "only a removal at the current reading position announces the destination, heard \(said)")
            if scenario == "stays on page" { expect(said, ["pressed"], "an ordinary press has no new speech") }
        }
    }

    for scenario in ["silent button", "changed state", "later key", "focus departure", "new activation", "non-button"] {
        test("activation feedback integration: \(scenario)") {
            let savedFocus = API.focusObject, savedAncestors = API.focusAncestors
            let savedPage = API.focusTreeInterceptor, savedSink = Speech.sink
            let savedPoster = KeyboardGesture.poster, savedKey = InputManager.lastKeyDownAt
            let role = scenario == "non-button" ? "AXMenuItem" : "AXButton"
            AXReplay.load(.init(app: "Public sample", bundle: "test.activation-feedback", recorded: "synthetic",
                                root: 0, application: 2, focus: 1, nodes: [
                .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXParent": .element(2),
                                     "AXURL": .url("https://example.com/form"), "AXChildren": .elements([1])]),
                .init(id: 1, attrs: ["AXRole": .string(role), "AXTitle": .string("Submit"), "AXParent": .element(0),
                                     "AXExpanded": .bool(false)], actions: ["AXPress"]),
                .init(id: 2, attrs: ["AXRole": .string("AXApplication"), "AXFocusedUIElement": .element(1)])
            ]))
            let button = AXReplay.element(1)
            let moduleID = "pid.\(button.pid)"
            let previousType = AppModuleHandler.shared.moduleType(for: moduleID)
            AppModuleHandler.shared.register(ClaudeAppModule.self, for: moduleID)
            let page = BrowseModeDocument(webArea: AXReplay.element(0))
            page.buffer.buildForInspection()
            waitForBuffer(page.buffer)
            page.position = page.buffer.offset(of: button) ?? 0
            API.setFocusObject(ObjectFactory.make(button), ancestors: [], interceptor: page)
            var said: [String] = []
            let sent = Locked<[String]>([])
            Speech.sink = { said.append($0) }
            KeyboardGesture.poster = { sent.value.append($0.identifier) }
            defer {
                API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage)
                Speech.sink = savedSink
                KeyboardGesture.poster = savedPoster
                InputManager.lastKeyDownAt = savedKey
                if let previousType { AppModuleHandler.shared.register(previousType, for: moduleID) }
                else { AppModuleHandler.shared.unregister(bundleIdentifier: moduleID) }
                AXReplay.unload()
            }
            let gesture = KeyboardGesture(identifier: "kb:enter")!
            guard let activation = page.script(named: "activatePosition") else {
                Harness.fail("production activation script is available")
                return
            }
            activation.handler(gesture)
            expect(sent.value, ["kb:enter"], "the activation sends one native key")
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            switch scenario {
            case "changed state": _ = button.set("AXExpanded", kCFBooleanTrue)
            case "later key": InputManager.lastKeyDownAt = Date()
            case "focus departure": API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [], interceptor: page)
            case "new activation": activation.handler(gesture)
            default: break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            if scenario == "new activation" {
                check(!said.contains("pressed"), "the obsolete first activation is not acknowledged")
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
            let acknowledgements = said.filter { $0 == "pressed" }
            expect(acknowledgements.count, ["silent button", "new activation"].contains(scenario) ? 1 : 0,
                   "only a current silent button receives the one-second acknowledgement")
            expect(sent.value.count, scenario == "new activation" ? 2 : 1,
                   "feedback never retries a native activation")
            // Let the unchanged three-second state watch drain before restoring the shared replay and speech sink.
            RunLoop.current.run(until: Date().addingTimeInterval(2.1))
            waitForBuffer(page.buffer)
        }
    }
}
