// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import TurnOverAX
import AXFixtures

func silentArrowWatchTests() {
    func fixture(level: String, parent: String = "AXGroup") -> AXFixture {
        AXFixture(app: "Effort menu", bundle: "test.effort-menu", recorded: "synthetic", root: 0, application: 1, focus: 2, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWindow"), "AXParent": .element(1)]),
            .init(id: 1, attrs: ["AXRole": .string("AXApplication")]),
            .init(id: 2, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Power"), "AXParent": .element(3), "AXChildren": .elements([4])]),
            .init(id: 3, attrs: ["AXRole": .string(parent), "AXParent": .element(0), "AXChildren": .elements([2])]),
            .init(id: 4, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(level), "AXParent": .element(2)])
        ])
    }
    func withFocus(_ f: AXFixture, _ body: (Locked<[String]>) -> Void) {
        let focus = API.focusObject, ancestors = API.focusAncestors, page = API.focusTreeInterceptor
        let sink = Speech.sink
        let said = Locked<[String]>([])
        Speech.sink = { said.value.append($0) }
        AXReplay.load(f)
        API.setFocusObject(ObjectFactory.make(AXReplay.element(2)), ancestors: [], interceptor: nil)
        defer {
            Speech.sink = sink
            API.setFocusObject(focus, ancestors: ancestors, interceptor: page)
            AXReplay.unload()
        }
        body(said)
    }
    func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }

    test("Silent arrows: a changed level inside a menu item is said") {
        withFocus(fixture(level: "Extra High")) { said in
            SilentArrowWatch.focusEntered(AXReplay.element(2))
            settle()
            check(said.value.isEmpty, "nothing more is said when the item takes the focus, got \(said.value)")
            said.value = []
            SilentArrowWatch.keyArrived(at: Date(), delays: [0.05])
            AXReplay.load(fixture(level: "Medium"))
            settle()
            check(said.value == ["Medium"], "the new level is said after Left or Right, got \(said.value)")
        }
    }
    test("Silent arrows: nothing changed says nothing, and a native menu is not watched") {
        withFocus(fixture(level: "High")) { said in
            SilentArrowWatch.focusEntered(AXReplay.element(2))
            settle()
            said.value = []
            SilentArrowWatch.keyArrived(at: Date(), delays: [0.02])
            settle()
            check(said.value.isEmpty, "no change, no words, got \(said.value)")
        }
        withFocus(fixture(level: "High", parent: "AXMenu")) { _ in
            check(!SilentArrowWatch.watches(AXReplay.element(2)), "an item of a real menu is left alone")
        }
    }
    test("Silent arrows: the news is what is new") {
        typealias W = SilentArrowWatch.Words
        check(SilentArrowWatch.news(from: W(title: "Power", extras: ["High"]), to: W(title: "Power", extras: ["Low"])) == "Low", "new extra")
        check(SilentArrowWatch.news(from: W(title: "Power", extras: []), to: W(title: "Power Medium", extras: [])) == "Power Medium", "new title")
        check(SilentArrowWatch.news(from: W(title: "Power", extras: ["High"]), to: W(title: "Power", extras: ["High"])) == nil, "same")
    }

    func withCodexMenu(_ body: (CodexAppModule, Locked<[String]>) -> Void) {
        let bundle = "com.openai.codex"
        let fixture = AXFixture(app: "Codex", bundle: bundle, recorded: "synthetic", root: 1,
                                application: 0, focus: 4, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(1)]),
            .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Sample chat")]),
            .init(id: 2, attrs: ["AXRole": .string("AXWebArea"), "AXWindow": .element(1), "AXParent": .element(1)]),
            .init(id: 3, attrs: ["AXRole": .string("AXGroup"), "AXTitle": .string("Model Medium"), "AXParent": .element(2)]),
            .init(id: 4, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Power"), "AXParent": .element(3),
                                "AXDOMClassList": .strings(["SliderKeyboardControl-fixture"])]),
            .init(id: 5, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXApplicationStatus"),
                                "AXARIALive": .string("polite"), "AXParent": .element(3), "AXChildren": .elements([6]),
                                "AXDOMClassList": .strings(["KeyboardAnnouncement-fixture"])]),
            .init(id: 6, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Model High, 3 of 5.")]),
            .init(id: 7, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Fast"), "AXParent": .element(3)]),
            .init(id: 8, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Model Medium"), "AXParent": .element(2)])
        ])
        let originalFocus = API.focusObject, originalAncestors = API.focusAncestors, originalPage = API.focusTreeInterceptor
        let originalPid = AXHandler.shared.activePid, originalSink = Speech.sink
        let originalKey = InputManager.lastKeyIdentifier, originalKeyAt = InputManager.lastKeyDownAt
        let originalDynamicContent = config.presentation.reportDynamicContentChanges
        let said = Locked<[String]>([])
        AXReplay.load(fixture)
        let module = CodexAppModule(pid: AXReplay.element(0).pid, bundleIdentifier: bundle, appName: "Codex")
        module.readerRunning = { true }
        AXHandler.shared.activePid = module.pid
        API.setFocusObject(ObjectFactory.make(AXReplay.element(4)), ancestors: [], interceptor: nil)
        config.presentation.reportDynamicContentChanges = true
        Speech.sink = { said.value.append($0) }
        defer {
            module.terminate()
            Speech.sink = originalSink
            config.presentation.reportDynamicContentChanges = originalDynamicContent
            InputManager.lastKeyIdentifier = originalKey
            InputManager.lastKeyDownAt = originalKeyAt
            AXHandler.shared.activePid = originalPid
            API.setFocusObject(originalFocus, ancestors: originalAncestors, interceptor: originalPage)
            AXReplay.unload()
        }
        body(module, said)
    }

    test("Codex menu: the focused Power status speaks promptly and once") {
        withCodexMenu { module, said in
            InputManager.lastKeyIdentifier = "kb:rightArrow"
            InputManager.lastKeyDownAt = Date()
            let status = Event(.liveRegionChange, ObjectFactory.make(AXReplay.element(5)))
            module.handleEvent(status) { check(false, "Power status was forwarded") }
            settle()
            let expected = Speech.cleaned(Speech.processed("Model High, 3 of 5."))
            check(said.value == [expected], "only the Power result should be spoken promptly, got \(said.value)")
            module.handleEvent(status) { check(false, "repeated Power status was forwarded") }
            settle()
            check(said.value.count == 1, "the same key's status should be spoken once")
        }
    }

    test("Codex menu: an intervening key and moving off Power invalidate an announcement") {
        withCodexMenu { module, said in
            InputManager.lastKeyIdentifier = "kb:rightArrow"
            InputManager.lastKeyDownAt = Date()
            let status = Event(.liveRegionChange, ObjectFactory.make(AXReplay.element(5)))
            module.handleEvent(status) { check(false, "Power status was forwarded") }
            InputManager.lastKeyIdentifier = "kb:leftArrow"
            InputManager.lastKeyDownAt = Date()
            settle()
            check(said.value.isEmpty, "the previous key's result should be stale")

            InputManager.lastKeyDownAt = Date()
            module.handleEvent(status) { check(false, "Power status was forwarded") }
            API.setFocusObject(ObjectFactory.make(AXReplay.element(7)), ancestors: [], interceptor: nil)
            settle()
            check(said.value.isEmpty, "another menu row should not receive Power's result")
        }
    }

    test("Codex menu: the opening group with the same model name does not repeat the opener") {
        withCodexMenu { module, _ in
            InputManager.lastKeyIdentifier = "kb:space"
            InputManager.lastKeyDownAt = Date()
            API.setFocusObject(ObjectFactory.make(AXReplay.element(8)), ancestors: [], interceptor: nil)
            let entering = Event(.focusEntered, ObjectFactory.make(AXReplay.element(3)))
            module.handleEvent(entering) { check(false, "the duplicate group name would speak") }
            InputManager.lastKeyIdentifier = "kb:tab"
            var forwarded = false
            module.handleEvent(entering) { forwarded = true }
            check(forwarded, "the same group should remain speakable on ordinary entry")
        }
    }
}
