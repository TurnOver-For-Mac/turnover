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
    func settle(_ duration: TimeInterval = 0.25) { RunLoop.current.run(until: Date().addingTimeInterval(duration)) }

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

    func withCodexMenu(content: [AXFixture.Node]? = nil,
                       _ body: (CodexAppModule, Locked<[String]>, @escaping (Int, String) -> Void) -> Void) {
        let bundle = "com.openai.codex"
        var fixture = AXFixture(app: "Codex", bundle: bundle, recorded: "synthetic", root: 1,
                                application: 0, focus: 4, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(1)]),
            .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Sample chat")])
        ] + (content ?? [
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
        ]))
        let originalFocus = API.focusObject, originalAncestors = API.focusAncestors, originalPage = API.focusTreeInterceptor
        let originalPid = AXHandler.shared.activePid, originalSink = Speech.sink
        let originalKey = InputManager.lastKeyIdentifier, originalKeyAt = InputManager.lastKeyDownAt
        let originalDynamicContent = config.presentation.reportDynamicContentChanges
        let originalWatchers = InputManager.passThroughWatchers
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
            InputManager.passThroughWatchers = originalWatchers
            AXHandler.shared.activePid = originalPid
            API.setFocusObject(originalFocus, ancestors: originalAncestors, interceptor: originalPage)
            AXReplay.unload()
        }
        body(module, said) { id, value in
            guard let index = fixture.nodes.firstIndex(where: { $0.id == id }) else {
                check(false, "fixture element \(id) does not exist")
                return
            }
            fixture.nodes[index].attrs["AXValue"] = .string(value)
            AXReplay.load(fixture)
        }
    }

    func withChromiumCodexMenu(_ body: (CodexAppModule, Locked<[String]>, (String) -> Void) -> Void) {
        withCodexMenu(content: [
            .init(id: 2, attrs: ["AXRole": .string("AXWebArea"), "AXWindow": .element(1), "AXParent": .element(1),
                                "AXChildren": .elements([3, 8, 17])]),
            .init(id: 3, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(2), "AXChildren": .elements([5, 9, 12]),
                                "AXDOMClassList": .strings(["ViewTrack-MubBQo"])]),
            .init(id: 4, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Power"), "AXParent": .element(11),
                                "AXDOMClassList": .strings(["SliderKeyboardControl-wao2b_"])]),
            .init(id: 5, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXApplicationStatus"),
                                "AXARIALive": .string("polite"), "AXParent": .element(3), "AXChildren": .elements([6]),
                                "AXDOMClassList": .strings(["KeyboardAnnouncement-cfumvn"])]),
            .init(id: 6, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Model High, 3 of 5."),
                                "AXParent": .element(5)]),
            .init(id: 8, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Model Medium"), "AXParent": .element(2)]),
            .init(id: 9, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(3), "AXChildren": .elements([10]),
                                "AXDOMClassList": .strings(["Container-qxn8NG"])]),
            .init(id: 10, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(9), "AXChildren": .elements([11]),
                                 "AXDOMClassList": .strings(["Root-MhaajB"])]),
            .init(id: 11, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(10), "AXChildren": .elements([4]),
                                 "AXDOMClassList": .strings(["Section-eHlrUZ"])]),
            .init(id: 12, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(3), "AXChildren": .elements([13]),
                                 "AXDOMClassList": .strings(["ViewControls-Qvy4rg"])]),
            .init(id: 13, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Select model"), "AXParent": .element(12),
                                 "AXChildren": .elements([14]), "AXDOMClassList": .strings(["ViewToggle-pjFOrG"])]),
            .init(id: 14, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(13), "AXChildren": .elements([15, 16]),
                                 "AXDOMClassList": .strings(["ViewToggleContent-W0th2p"])]),
            .init(id: 15, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Model"), "AXParent": .element(14)]),
            .init(id: 16, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Medium"), "AXParent": .element(14)]),
            .init(id: 17, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(2), "AXChildren": .elements([18]),
                                 "AXDOMClassList": .strings(["ViewTrack-MubBQo"])]),
            .init(id: 18, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXApplicationStatus"),
                                 "AXARIALive": .string("polite"), "AXParent": .element(17), "AXChildren": .elements([19]),
                                 "AXDOMClassList": .strings(["KeyboardAnnouncement-cfumvn"])]),
            .init(id: 19, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Model Low, 1 of 5."),
                                 "AXParent": .element(18)])
        ]) { module, said, setValue in body(module, said) { setValue(16, $0) } }
    }

    test("Codex menu: the focused Power status speaks promptly and once") {
        withCodexMenu { module, said, _ in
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
        withCodexMenu { module, said, _ in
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
        withCodexMenu { module, _, _ in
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

    test("Codex menu: nested Power speaks its track's right-arrow result once") {
        withChromiumCodexMenu { module, said, _ in
            InputManager.lastKeyIdentifier = "kb:rightArrow"
            InputManager.lastKeyDownAt = Date()
            let status = Event(.liveRegionChange, ObjectFactory.make(AXReplay.element(5)))
            module.handleEvent(status) { check(false, "Power status was forwarded") }
            settle()
            let expected = Speech.cleaned(Speech.processed("Model High, 3 of 5."))
            check(said.value == [expected], "the status on Power's track should speak, got \(said.value)")
            module.handleEvent(status) { check(false, "repeated Power status was forwarded") }
            settle()
            check(said.value == [expected], "the same key's nested status should speak once, got \(said.value)")
        }
    }

    test("Codex menu: nested Power ignores a status from another track") {
        withChromiumCodexMenu { module, said, _ in
            InputManager.lastKeyIdentifier = "kb:rightArrow"
            InputManager.lastKeyDownAt = Date()
            let status = Event(.liveRegionChange, ObjectFactory.make(AXReplay.element(18)))
            module.handleEvent(status) { check(false, "the unrelated keyboard announcement was forwarded") }
            settle()
            check(said.value.isEmpty, "a different track in the same web area should stay silent, got \(said.value)")
        }
    }

    test("Codex menu: Power leaves the opening level to the popup expansion") {
        withChromiumCodexMenu { module, said, _ in
            InputManager.lastKeyIdentifier = "kb:enter"
            InputManager.lastKeyDownAt = Date()
            module.handleEvent(Event(.loseFocus, ObjectFactory.make(AXReplay.element(8)))) {}
            var forwarded = false
            module.handleEvent(Event(.gainFocus, ObjectFactory.make(AXReplay.element(4)))) { forwarded = true }
            settle()
            check(forwarded && said.value.isEmpty, "opening should forward focus without repeating the level")
        }
    }

    test("Codex menu: focusing nested Power speaks the current effort once and forwards focus") {
        withChromiumCodexMenu { module, said, _ in
            InputManager.lastKeyIdentifier = "kb:upArrow"
            InputManager.lastKeyDownAt = Date()
            let power = Event(.gainFocus, ObjectFactory.make(AXReplay.element(4)))
            var forwarded = 0
            module.handleEvent(power) { forwarded += 1 }
            check(forwarded == 1, "Power should receive normal focus handling once")
            let staleStatus = Event(.liveRegionChange, ObjectFactory.make(AXReplay.element(5)))
            module.handleEvent(staleStatus) { check(false, "the stale Power status was forwarded") }
            settle()
            let medium = Speech.cleaned(Speech.processed("Medium"))
            check(said.value == [medium],
                  "Power should speak the current Medium effort once, got \(said.value)")
        }
    }

    func passArrowToCodex(_ identifier: String) {
        InputManager.lastKeyIdentifier = identifier
        InputManager.lastKeyDownAt = Date()
        guard let key = KeyboardGesture(identifier: identifier), let watch = InputManager.passThroughWatchers.last else {
            check(false, "Codex did not register an arrow watcher")
            return
        }
        watch(key)
    }

    test("Codex menu: Power reads changed effort without a live-region event and ignores a late status") {
        withChromiumCodexMenu { module, said, setLevel in
            InputManager.lastKeyIdentifier = "kb:enter"
            InputManager.lastKeyDownAt = Date()
            module.handleEvent(Event(.loseFocus, ObjectFactory.make(AXReplay.element(8)))) {}
            module.handleEvent(Event(.gainFocus, ObjectFactory.make(AXReplay.element(4)))) {}
            settle()
            check(said.value.isEmpty, "opening should let the popup announce the initial level")

            passArrowToCodex("kb:rightArrow")
            setLevel("High")
            settle()
            let high = Speech.cleaned(Speech.processed("High"))
            check(said.value == [high], "a silent right arrow should read the changed level, got \(said.value)")
            module.handleEvent(Event(.liveRegionChange, ObjectFactory.make(AXReplay.element(5)))) {
                check(false, "late status was forwarded")
            }
            settle()
            check(said.value == [high], "a late status should not repeat the same key's result")

            passArrowToCodex("kb:rightArrow")
            settle(0.45)
            check(said.value == [high], "an arrow at the end of the slider should stay silent")

            passArrowToCodex("kb:leftArrow")
            settle(0.18)
            setLevel("Medium")
            settle()
            let medium = Speech.cleaned(Speech.processed("Medium"))
            check(said.value == [high, medium], "a slower update should be picked up by the later read, got \(said.value)")
        }
    }

    test("Codex menu: selecting a model with Return reports the effort when focus returns to Power") {
        withChromiumCodexMenu { module, said, _ in
            InputManager.lastKeyIdentifier = "kb:enter"
            InputManager.lastKeyDownAt = Date()
            module.handleEvent(Event(.loseFocus, ObjectFactory.make(AXReplay.element(13)))) {}
            module.handleEvent(Event(.gainFocus, ObjectFactory.make(AXReplay.element(4)))) {}
            settle()
            let medium = Speech.cleaned(Speech.processed("Medium"))
            check(said.value == [medium], "returning from the model choices should report the effort, got \(said.value)")
        }
    }

    test("Codex menu: an immediate arrow works before the focus read has established a baseline") {
        withChromiumCodexMenu { module, said, setLevel in
            InputManager.lastKeyIdentifier = "kb:upArrow"
            InputManager.lastKeyDownAt = Date()
            module.handleEvent(Event(.gainFocus, ObjectFactory.make(AXReplay.element(4)))) {}
            passArrowToCodex("kb:rightArrow")
            setLevel("High")
            settle()
            let high = Speech.cleaned(Speech.processed("High"))
            check(said.value == [high], "the first arrow should still report the resulting level, got \(said.value)")
        }
    }
}
