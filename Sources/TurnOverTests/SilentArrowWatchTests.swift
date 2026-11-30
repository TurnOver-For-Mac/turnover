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
            check(said.value.contains("Extra High"), "the level is said when the item takes the focus, got \(said.value)")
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
}
