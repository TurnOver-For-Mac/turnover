// SPDX-License-Identifier: GPL-3.0-or-later
import AXFixtures
import ApplicationServices
import Foundation
import TurnOverCore

func userNotificationCenterTests() {
    /// An alert with the shape of "<app> quit unexpectedly" (macOS 27.3.1), in made-up words.
    func loadAlert(field: Bool = false) {
        let window: AXFixture.Value = .element(0)
        func button(_ id: Int, _ title: String) -> AXFixture.Node {
            .init(id: id, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string(title), "AXParent": window, "AXWindow": window], actions: ["AXPress"])
        }
        AXReplay.load(.init(app: "Alert", bundle: "com.apple.UserNotificationCenter", recorded: "synthetic", root: 0, application: nil, focus: 0, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWindow"), "AXSubrole": .string("AXSystemDialog"), "AXDefaultButton": .element(2),
                                 "AXChildren": .elements([1, 2, 3, 4])]),
            .init(id: 1, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Example quit unexpectedly."), "AXParent": window, "AXWindow": window]),
            button(2, "Reopen"), button(3, "Ignore"),
            field ? .init(id: 4, attrs: ["AXRole": .string("AXTextField"), "AXParent": window, "AXWindow": window]) : button(4, "Report"),
        ]))
    }
    func focused() -> [Int] { AXReplay.sets.filter { $0.attribute == kAXFocusedAttribute }.map(\.id) }

    test("alerts: the button the arrows reach gets the keyboard focus, and is said once") {
        let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedPage = API.focusTreeInterceptor
        let sink = Speech.sink
        var said: [String] = [], forwarded = 0
        Speech.sink = { said.append($0) }
        loadAlert()
        defer { Speech.sink = sink; API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage); AXReplay.unload() }
        BuiltInModules.register()
        check(AppModuleHandler.shared.moduleType(for: "com.apple.UserNotificationCenter") == UserNotificationCenterAppModule.self, "the agent uses its module")
        let module = UserNotificationCenterAppModule(pid: 0, bundleIdentifier: "com.apple.UserNotificationCenter", appName: "Alert")
        module.isInFront = { true }
        module.bringForward = { _ in check(false, "an alert in front is not brought forward again") }
        let down = KeyboardGesture(identifier: "kb:downArrow")!, up = KeyboardGesture(identifier: "kb:upArrow")!
        @MainActor
        func press(_ key: KeyboardGesture) { module.script(for: key)?.handler(key) }

        API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [])
        press(down)
        expect(said, ["Example quit unexpectedly."], "the text first")
        expect(focused(), [], "a text takes no focus")
        press(down); press(down)
        expect(said.last, "Ignore, button")
        expect(focused(), [2, 3], "each button reached has the focus")

        let ignore = ObjectFactory.make(AXReplay.element(3))
        check(module.ignoresFocus(Event(.gainFocus, ignore)), "the focus the arrows moved does not cut the button's name off")
        module.handleEvent(Event(.gainFocus, ignore)) { forwarded += 1 }
        expect(forwarded, 0, "and is not said again")
        // The button has the focus now, and the dialog is only its ancestor: the arrows still work.
        API.setFocusObject(ignore, ancestors: [])
        press(up)
        expect(said.last, "Reopen, button")
        press(down); press(down)
        expect(said.last, "Report, button")
        check(AXReplay.actions.isEmpty, "the arrows press nothing")
    }

    test("alerts: Tab is said as ever, and the arrows go on from it") {
        let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedPage = API.focusTreeInterceptor
        let sink = Speech.sink
        var said: [String] = [], forwarded = 0
        Speech.sink = { said.append($0) }
        loadAlert()
        defer { Speech.sink = sink; API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage); AXReplay.unload() }
        let module = UserNotificationCenterAppModule(pid: 0, bundleIdentifier: "com.apple.UserNotificationCenter", appName: "Alert")
        module.isInFront = { true }
        let ignore = ObjectFactory.make(AXReplay.element(3))
        API.setFocusObject(ignore, ancestors: [])
        check(!module.ignoresFocus(Event(.gainFocus, ignore)), "a focus the person moved")
        module.handleEvent(Event(.gainFocus, ignore)) { forwarded += 1 }
        expect(forwarded, 1, "is said")
        let down = KeyboardGesture(identifier: "kb:downArrow")!
        module.script(for: down)?.handler(down)
        expect(said.last, "Report, button", "Down goes on from it")
    }

    test("alerts: one read behind another application is brought forward, and a text field keeps its arrows") {
        let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedPage = API.focusTreeInterceptor
        let sink = Speech.sink
        Speech.sink = { _ in }
        loadAlert(field: true)
        defer { Speech.sink = sink; API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage); AXReplay.unload() }
        let module = UserNotificationCenterAppModule(pid: 0, bundleIdentifier: "com.apple.UserNotificationCenter", appName: "Alert")
        var brought: [Int] = []
        module.isInFront = { false }
        module.bringForward = { brought.append(AXReplay.id(of: $0) ?? -1) }
        let down = KeyboardGesture(identifier: "kb:downArrow")!
        API.setFocusObject(ObjectFactory.make(AXReplay.element(0)), ancestors: [])
        module.script(for: down)?.handler(down)
        module.script(for: down)?.handler(down)
        expect(brought, [0, 2], "the window for a text, the button for a button")
        API.setFocusObject(ObjectFactory.make(AXReplay.element(4)), ancestors: [])
        check(module.script(for: down) == nil, "the arrows belong to a text field")
    }
}
