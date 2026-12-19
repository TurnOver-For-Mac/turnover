// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import AXFixtures

func safariCaretFocusTests() {
    /// What a test is handed: the window TurnOver's focus starts on, the control whose caret Safari reports, the pid
    /// Safari's module answers for, and the log lines since the test began.
    struct Safari {
        let window: AXUIElement, control: AXUIElement, pid: pid_t, logged: () -> [String]
        func focusIs(_ element: AXUIElement) -> Bool { API.focusObject.map { CFEqual($0.element, element) } ?? false }
        func reportCaret() { EventHandler.queue(Event(.caret, ObjectFactory.make(control))) }
    }
    /// A Safari window (0) showing a page (1) with a frame (2) around an editor (3); a second window (4) with a page (5)
    /// and a field (6); and the page of a tab that was left (7) with a field (8), which still answers the first window.
    /// Ids start at `base`, different in each test: the focus rules take one element reported twice within half a
    /// second for a repeat. A replayed element is the application of its own pid, so `control` is also where Safari
    /// names its focused control (`named`), and Safari's module is registered for the control's pid. `focused` is
    /// what the control says of itself.
    func withSafari(base b: Int, control: Int, named: Int? = nil, focused: Bool = true, _ body: (Safari) -> Void) {
        guard AXReplay.isAvailable else { return }
        func field(_ id: Int, parent: Int, window: Int) -> AXFixture.Node {
            var attrs: [String: AXFixture.Value] = ["AXRole": .string("AXTextArea"), "AXValue": .string(""), "AXParent": .element(b + parent),
                                                    "AXWindow": .element(b + window), "AXFocused": .bool(id != control || focused)]
            if id == control, let named { attrs["AXFocusedUIElement"] = .element(b + named) }
            return .init(id: b + id, attrs: attrs)
        }
        func page(_ id: Int, _ address: String, parent: Int, window: Int, children: [Int]) -> AXFixture.Node {
            .init(id: b + id, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url(address), "AXParent": .element(b + parent),
                                      "AXWindow": .element(b + window), "AXChildren": .elements(children.map { b + $0 })])
        }
        func window(_ id: Int, _ title: String, children: [Int]) -> AXFixture.Node {
            .init(id: b + id, attrs: ["AXRole": .string("AXWindow"), "AXSubrole": .string("AXStandardWindow"), "AXTitle": .string(title),
                                      "AXChildren": .elements(children.map { b + $0 })])
        }
        AXReplay.load(AXFixture(app: "Public Safari sample", bundle: "com.apple.Safari", recorded: "synthetic", root: b,
                                application: nil, focus: b, nodes: [
            window(0, "First public window", children: [1]),
            page(1, "https://example.com/shown", parent: 0, window: 0, children: [2]),
            page(2, "about:blank", parent: 1, window: 0, children: [3]),
            field(3, parent: 2, window: 0),
            window(4, "Second public window", children: [5]),
            page(5, "https://example.com/other-window", parent: 4, window: 4, children: [6]),
            field(6, parent: 5, window: 4),
            page(7, "https://example.com/left-tab", parent: 0, window: 0, children: [8]),
            field(8, parent: 7, window: 0),
        ]))
        let lines = Locked<[String]>([])
        let safari = Safari(window: AXReplay.element(b), control: AXReplay.element(b + control), pid: AXReplay.element(b + control).pid,
                            logged: { lines.value })
        let moduleID = "pid.\(safari.pid)", previousType = AppModuleHandler.shared.moduleType(for: moduleID)
        AppModuleHandler.shared.register(SafariAppModule.self, for: moduleID)
        let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedInterceptor = API.focusTreeInterceptor
        let savedPid = AXHandler.shared.activePid, savedKeyAt = InputManager.lastKeyDownAt, savedWatchers = InputManager.passThroughWatchers
        let savedSink = Speech.sink, savedObserver = Log.observer, savedLevel = Log.level
        Speech.sink = { _ in }
        Log.level = .io
        Log.observer = { line in lines.value.append(line) }
        defer {
            Log.observer = savedObserver; Log.level = savedLevel; Speech.sink = savedSink
            InputManager.lastKeyDownAt = savedKeyAt; InputManager.passThroughWatchers = savedWatchers
            AXHandler.shared.activePid = savedPid
            API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedInterceptor)
            AppModuleHandler.shared.remove(pid: safari.pid)
            if let previousType { AppModuleHandler.shared.register(previousType, for: moduleID) }
            else { AppModuleHandler.shared.unregister(bundleIdentifier: moduleID) }
            for id in 0...8 { BrowseModeHandler.shared.forget(pid: AXReplay.element(b + id).pid) }
            AXReplay.unload()
        }
        // Safari in front, TurnOver's focus only its window, and nobody has done anything for a while.
        AXHandler.shared.activePid = safari.pid
        InputManager.lastKeyDownAt = .distantPast
        API.setFocusObject(ObjectFactory.make(safari.window), ancestors: [])
        body(safari)
    }

    test("Safari caret focus: a caret after a key moves the focus from the bare window to the editor in the shown page") {
        withSafari(base: 100, control: 3) { safari in
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.control), "the editor is the focus")
            check(safari.logged().contains { $0.contains("moved to the AXTextArea") }, "and the log says so")
        }
        withSafari(base: 280, control: 3, named: 0) { safari in
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.control), "Safari naming only its window is naming no control")
        }
    }
    test("Safari caret focus: a caret reported before Safari comes to the front gives the focus when its window is reported") {
        withSafari(base: 120, control: 3) { safari in
            AXHandler.shared.activePid = 0
            InputManager.lastKeyDownAt = Date()   // a key in the app in front
            safari.reportCaret()
            check(safari.focusIs(safari.window), "nothing moves while Safari is behind")
            InputManager.lastKeyDownAt = .distantPast
            AXHandler.shared.activePid = safari.pid
            AppModuleHandler.shared.appModule(for: safari.pid).event_appModuleGainFocus()   // as AXHandler.appActivated does
            AXHandler.shared.focusChanged(safari.window, pid: safari.pid)
            check(safari.focusIs(safari.control), "the editor is the focus")
        }
    }
    test("Safari caret focus: a window reported after a key, not as Safari comes to the front, is left to the focus rules") {
        withSafari(base: 300, control: 3) { safari in
            AXHandler.shared.activePid = 0
            safari.reportCaret()
            AXHandler.shared.activePid = safari.pid
            InputManager.lastKeyDownAt = Date()
            AXHandler.shared.focusChanged(safari.window, pid: safari.pid)
            check(safari.focusIs(safari.window), "the window stays the focus")
        }
    }
    test("Safari caret focus: no focus from a caret nobody caused, in a control that is not focused, another window or a tab that was left, or while Safari names a focus") {
        withSafari(base: 260, control: 3, focused: false) { safari in
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.window), "the editor does not say it is focused")
        }
        withSafari(base: 140, control: 3) { safari in
            safari.reportCaret()
            check(safari.focusIs(safari.window), "no key and no activation in the last second")
        }
        withSafari(base: 160, control: 6) { safari in
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.window), "a field in another window")
        }
        withSafari(base: 180, control: 8) { safari in
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.window), "a field in a page the window no longer shows")
        }
        withSafari(base: 200, control: 3, named: 1) { safari in
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.window), "Safari names the page as its focus")
        }
    }
    test("Safari caret focus: a control the focus rules set aside is not logged as the focus") {
        withSafari(base: 220, control: 3) { safari in
            AXHandler.shared.focusChanged(safari.control, pid: safari.pid)   // reported again within half a second: a repeat
            API.setFocusObject(ObjectFactory.make(safari.window), ancestors: [])
            InputManager.lastKeyDownAt = Date()
            safari.reportCaret()
            check(safari.focusIs(safari.window), "the window stays the focus")
            check(!safari.logged().contains { $0.contains("moved to the") }, "nothing says the focus moved")
        }
    }
    test("Safari caret focus: a caret in a frame does not replace the editor remembered before it") {
        withSafari(base: 240, control: 3) { safari in
            var caretFocus = SafariCaretFocus()
            caretFocus.noteCameToFront()
            caretFocus.rememberCaretControl(safari.control, role: "AXTextArea")
            caretFocus.rememberCaretControl(AXReplay.element(242), role: "AXWebArea")
            let found = caretFocus.findControlHoldingKeys(in: safari.window, pid: safari.pid)
            check(found.map { CFEqual($0, safari.control) } ?? false, "the editor is still the one found")
        }
    }
}
