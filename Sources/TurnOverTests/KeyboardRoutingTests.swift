// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics
import Carbon.HIToolbox
import TurnOverCore
import AXFixtures
import TurnOverAX

func keyboardRoutingTests() {
    test("A delayed key cannot change visits or survive loss of keyboard ownership") {
        var key = ScriptHandler.Target()
        key.pid = 42
        var now = key
        expect(key.matches(now, movingFocus: false), true)
        now.focus += 1
        expect(key.matches(now, movingFocus: false), false)
        expect(key.matches(now, movingFocus: true), true)
        now.pid = 43
        expect(key.matches(now, movingFocus: true), false)
        now = key
        now.visit += 2
        expect(key.matches(now, movingFocus: true), false)
        now = key
        now.ownership += 2
        expect(key.matches(now, movingFocus: false), false)
    }
    test("A Windows remap preflight keeps the key's original keyboard ownership and deadline") {
        let key = KeyboardGesture(identifier: "kb:control+c")!
        let preflightDone = DispatchSemaphore(value: 0)
        let decide = DispatchSemaphore(value: 0)
        let decided = DispatchSemaphore(value: 0)
        let preflight = Locked<Bool?>(nil)
        let answer = Locked<ScriptHandler.KeyDecision?>(nil)
        Thread {
            let arrival = ScriptHandler.captureArrival()
            preflight.value = ScriptHandler.mainHasScript(for: key, arrival: arrival)
            preflightDone.signal()
            decide.wait()
            answer.value = ScriptHandler.askMain(key, arrival: arrival)
            decided.signal()
        }.start()

        // Keep main busy through the lookup window, then simulate a handover before the tap asks for the decision.
        expect(preflightDone.wait(timeout: .now() + 2), .success)
        expect(preflight.value, nil)
        ScriptHandler.bypassChanged(true)
        ScriptHandler.bypassChanged(false)
        decide.signal()
        expect(decided.wait(timeout: .now() + 2), .success)
        expect(answer.value, .taken, "an expired key from before the handover is consumed without a new decision")
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
    }

    test("The ordered lane retains a physical typing key's focus and lets movement continue") {
        let savedPoster = KeyboardGesture.orderedPoster
        let savedLimit = ScriptHandler.orderedKeyLimit
        let savedFocus = API.focusObject, savedPage = API.focusTreeInterceptor, ancestors = API.focusAncestors
        let posted = Locked<[String]>([])
        ScriptHandler.resetOrderedLane()
        ScriptHandler.orderedKeyLimit = 2
        KeyboardGesture.orderedPoster = { posted.value.append($0.identifier) }
        API.setFocusObject(nil, ancestors: [])
        defer {
            ScriptHandler.resetOrderedLane()
            ScriptHandler.orderedKeyLimit = savedLimit
            KeyboardGesture.orderedPoster = savedPoster
            API.setFocusObject(savedFocus, ancestors: ancestors, interceptor: savedPage)
        }

        func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.025)) }
        @MainActor func ask(_ key: KeyboardGesture) -> ScriptHandler.KeyDecision? {
            let answer = Locked<ScriptHandler.KeyDecision?>(nil)
            Thread { answer.value = ScriptHandler.askMain(key) }.start()
            let deadline = Date().addingTimeInterval(0.5)
            while answer.value == nil && Date() < deadline { pump() }
            return answer.value
        }

        let first = KeyboardGesture(identifier: "kb:f15")!
        let text = KeyboardGesture(keyCode: 0, modifiers: [], characters: "a", timestamp: 0, isRepeat: false, flags: [])
        let tab = KeyboardGesture(identifier: "kb:tab")!
        ScriptHandler.sendInOrder(first)
        expect(ask(text), .taken)
        expect(ask(tab), .taken)
        expect(posted.value, ["kb:f15"], "the physical keys are waiting behind the first send")

        ScriptHandler.focusChanged()
        ScriptHandler.orderedKeySeen()
        pump()
        expect(posted.value, ["kb:f15", "kb:tab"], "only deliberate movement can continue at the newly focused field")
        ScriptHandler.orderedKeySeen()
        pump()

        ScriptHandler.sendInOrder(first)
        expect(ask(text), .taken)
        ScriptHandler.orderedKeySeen()
        pump()
        expect(posted.value, ["kb:f15", "kb:tab", "kb:f15", "kb:a"], "ordinary typing is posted once when its focus is unchanged")
        ScriptHandler.orderedKeySeen()
        pump()
    }

    test("Sleep and Insert use the same layout and custom wake commands, per process") {
        let saved = config
        defer { config = saved; KeySettings.refresh(); InputManager.forgetSleep(88888) }
        config.general.keyboardStyle = KeyboardStyle.nvda.rawValue
        config.keyboard.userGestures = [:]
        config.keyboard.layout = "desktop"
        KeySettings.refresh()
        expect(InputManager.toggleSleep(88888), true)
        expect(InputManager.isAsleep(88888), true)
        expect(InputManager.isAsleep(88889), false)
        InputManager.forgetSleep(88888)
        expect(InputManager.isAsleep(88888), false)
        @MainActor func wake(_ code: Int64) -> Bool {
            SleepInsertRouter.wakeGesture(keyboardEvent(.keyDown, code: code, flags: .maskShift)) != nil
        }
        expect(wake(6), true)
        expect(wake(1), true)
        config.keyboard.layout = "laptop"
        config.keyboard.userGestures[normalizeGestureIdentifier("kb:turnover+shift+z")] = "none"
        config.keyboard.userGestures[normalizeGestureIdentifier("kb:turnover+shift+a")] = "script:sleepMode"
        KeySettings.refresh()
        expect(wake(6), false)
        expect(wake(1), false)
        expect(wake(0), true)
    }
    test("Input help: VoiceOver K and NVDA 1 toggle once per press") {
        let savedStyle = config.general.keyboardStyle
        let savedHelp = InputManager.isInputHelpActive
        defer {
            config.general.keyboardStyle = savedStyle
            KeySettings.refresh()
            InputManager.isInputHelpActive = savedHelp
        }

        let voiceOver = VoiceOverKeysPlugin()
        for (style, key, commands) in [
            (KeyboardStyle.voiceOver.rawValue, "kb:turnover+k", voiceOver as ScriptableObject),
            (KeyboardStyle.nvda.rawValue, "kb:turnover+1", GlobalCommands.shared),
        ] {
            config.general.keyboardStyle = style
            KeySettings.refresh()
            InputManager.isInputHelpActive = false
            guard let gesture = KeyboardGesture(identifier: key), let script = commands.script(for: gesture) else {
                check(false, "\(style): the input help shortcut is bound")
                continue
            }
            let repeated = KeyboardGesture(keyCode: gesture.keyCode, modifiers: gesture.modifiers,
                                           characters: gesture.characters, timestamp: 0, isRepeat: true, flags: gesture.flags)
            check(script.bypassInputHelp, "\(style): the toggle runs while help is active")
            script.handler(gesture)
            check(InputManager.isInputHelpActive, "\(style): the first press enters help")
            script.handler(repeated)
            check(InputManager.isInputHelpActive, "\(style): holding the shortcut keeps help active")
            script.handler(gesture)
            check(!InputManager.isInputHelpActive, "\(style): another press leaves help")
            script.handler(repeated)
            check(!InputManager.isInputHelpActive, "\(style): holding the shortcut keeps help off")
        }
    }

    test("Input help: only two separate Escape presses leave help") {
        let savedHelp = InputManager.isInputHelpActive
        defer { InputManager.isInputHelpActive = savedHelp }
        InputManager.isInputHelpActive = false
        InputManager.toggleInputHelp()
        let escape = KeyboardGesture(identifier: "kb:escape")!
        let repeated = KeyboardGesture(keyCode: escape.keyCode, modifiers: [], characters: "",
                                       timestamp: 0, isRepeat: true, flags: [])
        InputManager.handleInputHelp(escape, script: nil)
        check(InputManager.isInputHelpActive, "the first Escape leaves help active")
        InputManager.handleInputHelp(repeated, script: nil)
        check(InputManager.isInputHelpActive, "holding Escape leaves help active")
        InputManager.handleInputHelp(escape, script: nil)
        check(!InputManager.isInputHelpActive, "a second Escape press leaves help")
    }

    test("Windows keys: Option typing chords require current non-editable TurnOver focus") {
        guard AXReplay.isAvailable else { return }
        let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedPage = API.focusTreeInterceptor
        AXReplay.load(.init(app: "Fixture", bundle: "org.example.fixture", recorded: "synthetic", root: 1,
                            application: 1, focus: 2, nodes: [
            .init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXFocusedUIElement": .element(2)]),
            .init(id: 2, attrs: ["AXRole": .string("AXButton"), "AXEditable": .bool(false), "AXEditableAncestor": .null]),
            .init(id: 3, attrs: ["AXRole": .string("AXButton")]),
            .init(id: 4, attrs: ["AXRole": .string("AXTextField")]),
            .init(id: 5, attrs: ["AXRole": .string("AXButton"), "AXProtectedContent": .bool(true)]),
            .init(id: 6, attrs: ["AXRole": .string("AXApplication"), "AXFocusedUIElement": .element(5)]),
        ]))
        defer {
            API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage)
            AXReplay.unload()
        }
        let button = TurnOverObject(element: AXReplay.element(2))
        let staleButton = TurnOverObject(element: AXReplay.element(3))
        let field = TurnOverObject(element: AXReplay.element(4))
        let protectedControl = TurnOverObject(element: AXReplay.element(5))
        @MainActor func allowed(front: pid_t?, secure: Bool = false, application: Int = 1) -> Bool {
            WindowsSystemKeys.optionTypingFocusIsCurrent(frontPid: front, secureInput: secure) { _ in AXReplay.element(application) }
        }
        API.setFocusObject(button, ancestors: [])
        check(allowed(front: button.pid), "a known button with the real keyboard focus")
        check(!allowed(front: button.pid, secure: true), "secure input blocks the shortcut even when a button is reported")
        check(!allowed(front: button.pid + 1), "focus belongs to the previous app")
        check(!allowed(front: nil), "the front application is unknown")
        API.setFocusObject(staleButton, ancestors: [])
        check(!allowed(front: staleButton.pid), "the current AX focus differs from TurnOver's cached object")
        API.setFocusObject(button, ancestors: [field])
        check(!allowed(front: button.pid), "a focus inside an editable control is treated as typing")
        API.setFocusObject(protectedControl, ancestors: [])
        check(!allowed(front: protectedControl.pid, application: 6),
              "a custom protected control is treated as typing even with a non-text role")
        API.setFocusObject(nil, ancestors: [])
        check(!allowed(front: button.pid), "TurnOver has no focus")
        check(WindowsSystemKeys.nativeTarget(for: "kb:option+l") == nil, "the shared table no longer locks")
        check(ScriptHandler.findScript(named: "windows_lock") == nil, "the Lock script is gone")
    }

    test("Windows keys: translated Control Down cannot minimise a list, table or outline window") {
        guard AXReplay.isAvailable else { return }
        let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedPage = API.focusTreeInterceptor
        let savedStyle = config.general.keyboardStyle
        defer {
            API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedPage)
            config.general.keyboardStyle = savedStyle
            KeySettings.refresh()
            AXReplay.unload()
        }
        config.general.keyboardStyle = "windows"
        KeySettings.refresh()
        let original = KeyboardGesture(identifier: "kb:control+downArrow")!
        let optionDown = KeyboardGesture(identifier: "kb:option+downArrow")!
        let translated = original.remappedForApplication(keyCode: optionDown.keyCode, modifiers: optionDown.modifiers,
                                                         characters: optionDown.characters, flags: optionDown.flags)
        for role in ["AXList", "AXTable", "AXOutline"] {
            AXReplay.load(.init(app: "Fixture", bundle: "org.example.fixture", recorded: "synthetic", root: 1,
                                application: 1, focus: 2, nodes: [
                .init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXFocusedUIElement": .element(2)]),
                .init(id: 2, attrs: ["AXRole": .string(role), "AXParent": .element(1)]),
            ]))
            API.setFocusObject(ObjectFactory.make(AXReplay.element(2)), ancestors: [])
            check(ScriptHandler.findScript(for: original)?.name != "windows_minimise", "\(role): Control Down does not minimise")
            check(ScriptHandler.findScript(for: translated)?.name != "windows_minimise", "\(role): lookup keeps translation out of the global shortcuts")
            check(ScriptHandler.findScript(for: translated, styleTable: false)?.name != "windows_minimise",
                  "\(role): lookup without the style table also excludes the global binding")
            expect(GlobalCommands.shared.script(for: optionDown)?.name, "windows_minimise", "physical Option Down remains bound")
        }
    }

    test("CoExist JAWS partial lines: bound the selected caret and line ranges") {
        let line = CFRange(location: 6, length: 10)
        let selection = CFRange(location: 8, length: 3)
        let left = WindowsKeyReports.partialLineRange(selection: selection, line: line, characterCount: 17, toCursor: true)
        expect(left?.location, 6)
        expect(left?.length, 5)
        let right = WindowsKeyReports.partialLineRange(selection: selection, line: line, characterCount: 17, toCursor: false)
        expect(right?.location, 11)
        expect(right?.length, 5)
        let end = CFRange(location: 16, length: 0)
        expect(WindowsKeyReports.partialLineRange(selection: end, line: line, characterCount: 16, toCursor: false)?.length, 0)
        expect(WindowsKeyReports.partialLineRange(selection: end, line: line, characterCount: 16, toCursor: true)?.length, 10)
        expect(WindowsKeyReports.partialLineRange(selection: .init(location: 6, length: 0), line: line, characterCount: 17, toCursor: true)?.length, 0)
        check(WindowsKeyReports.partialLineRange(selection: .init(location: 2, length: Int.max), line: line, characterCount: 17, toCursor: false) == nil,
              "rejects an overflowing selection")
        check(WindowsKeyReports.partialLineRange(selection: .init(location: -1, length: 0), line: line, characterCount: 17, toCursor: false) == nil,
              "rejects a negative selection offset")
        check(WindowsKeyReports.partialLineRange(selection: selection, line: line, characterCount: 12, toCursor: true) == nil,
              "rejects a line ending past the editor’s text")
        check(WindowsKeyReports.partialLineRange(selection: selection, line: .init(location: 12, length: 3), characterCount: 17, toCursor: true) == nil,
              "rejects a line starting after the caret")
        let longLine = CFRange(location: 0, length: 4097)
        check(WindowsKeyReports.partialLineRange(selection: .init(location: 0, length: 0), line: longLine, characterCount: 4097, toCursor: false) == nil,
              "rejects a line part beyond the read limit")
        expect(WindowsKeyReports.partialLineRange(selection: .init(location: 1, length: 0), line: longLine, characterCount: 4097, toCursor: false)?.length, 4096)
    }
    test("CoExist browse keys: classify real AX focus, missing attributes and settable values") {
        let nodes: [AXFixture.Node] = [
            .init(id: 2, attrs: ["AXRole": .string("AXWebArea"), "AXEditableAncestor": .null,
                                 "AXParent": .null, "AXReplayReadOnlyAttributes": .strings(["AXValue"])]),
            .init(id: 3, attrs: ["AXRole": .string("AXLink"), "AXEditable": .null,
                                 "AXParent": .element(2), "AXReplayReadOnlyAttributes": .strings(["AXValue"])]),
            .init(id: 4, attrs: ["AXRole": .string("AXTextField"), "AXParent": .element(2)]),
            .init(id: 5, attrs: ["AXRole": .string("AXGroup"), "AXValue": .string("editable"), "AXParent": .element(2)]),
            .init(id: 6, attrs: ["AXRole": .string("AXStaticText"), "AXEditableAncestor": .element(5),
                                 "AXReplayReadOnlyAttributes": .strings(["AXValue"])]),
            .init(id: 7, attrs: ["AXRole": .string("AXWindow")]),
            .init(id: 8, attrs: ["AXRole": .string("AXWebArea"), "AXParent": .element(4),
                                 "AXReplayReadOnlyAttributes": .strings(["AXValue"])]),
            .init(id: 9, attrs: ["AXRole": .string("AXButton"), "AXParent": .element(7),
                                 "AXReplayReadOnlyAttributes": .strings(["AXValue"])]),
        ]
        for (focus, expected) in [(2, "document 2"), (3, "document 2"), (4, "editable"), (5, "editable"),
                                   (6, "editable"), (7, "unknown"), (8, "editable"), (9, "other"), (10, "unknown")] {
            let app = AXFixture.Node(id: 1, attrs: ["AXFocusedUIElement": .element(focus), "AXFrontmost": .bool(true)])
            AXReplay.load(AXFixture(app: "Browser", bundle: "test.browser", recorded: "", root: 2, application: 1,
                                    focus: focus, nodes: [app] + nodes))
            defer { AXReplay.unload() }
            if focus == 2 {
                let reply = AXReplay.element(focus).attributesResult(["AXEditableAncestor", "AXEditable",
                                                                     "AXContainsProtectedContent", "AXProtectedContent"])
                expect(reply.attributes["AXEditableAncestor"]?.status, .batchNull)
                expect(reply.attributes["AXEditable"]?.error, .noValue)
                expect(reply.attributes["AXContainsProtectedContent"]?.error, .noValue)
                expect(reply.attributes["AXProtectedContent"]?.error, .noValue)
            }
            let result = BrowseModeDocument.focusedBrowseDocument(in: AXReplay.element(1), deadline: .now() + .seconds(1))
            let actual: String
            switch result {
            case .document(let element): actual = "document \(AXReplay.id(of: element) ?? -1)"
            case .editable: actual = "editable"
            case .other: actual = "other"
            case nil: actual = "unknown"
            }
            expect(actual, expected, "fixture focus \(focus)")
            check(BrowseModeDocument.focusedBrowseDocument(in: AXReplay.element(1), deadline: .now()) == nil,
                  "an expired deadline supplies no replacement focus")
        }
    }
    test("CoExist browse keys: find a single document in the focused window when keyboard focus is missing") {
        let path = ["AXWindow", "AXSplitGroup", "AXTabGroup", "AXGroup", "AXGroup", "AXScrollArea"]
        let ancestors = path.dropLast().enumerated().map { index, role in
            AXFixture.Node(id: index + 2, attrs: ["AXRole": .string(role),
                                                  "AXChildren": .elements(index == 0 ? [3, 10, 11] : [index + 3])])
        }
        let cases: [(String, AXFixture.Value?, [Int], Int?)] = [
            ("noValue with one web area", nil, [8], 8),
            ("noValue with no web areas", nil, [], nil),
            ("noValue with two web areas", nil, [8, 9], nil),
            ("batch null with one web area", .null, [8], 8),
        ]
        for (label, focus, pages, expected) in cases {
            var app: [String: AXFixture.Value] = ["AXFrontmost": .bool(true), "AXFocusedWindow": .element(2)]
            app["AXFocusedUIElement"] = focus
            AXReplay.load(.init(app: "Browser", bundle: "test.browser", recorded: "", root: 2, application: 1,
                                focus: nil, nodes: ancestors + [
                .init(id: 1, attrs: app),
                .init(id: 7, attrs: ["AXRole": .string("AXScrollArea"), "AXChildren": .elements(pages)]),
                .init(id: 8, attrs: ["AXRole": .string("AXWebArea"), "AXFocused": .bool(false)]),
                .init(id: 9, attrs: ["AXRole": .string("AXWebArea")]),
                .init(id: 10, attrs: ["AXRole": .string("AXToolbar"), "AXChildren": .elements([12])]),
                .init(id: 11, attrs: ["AXRole": .string("AXUnknown"), "AXChildren": .elements([12])]),
                .init(id: 12, attrs: ["AXRole": .string("AXWebArea")]),
            ]))
            AXReplay.reads = []
            defer { AXReplay.reads = nil; AXReplay.unload() }
            let focusResult = BrowseModeDocument.focusedBrowseDocument(in: AXReplay.element(1), deadline: .now() + .seconds(1))
            if let expected, case .document(let document) = focusResult {
                expect(AXReplay.id(of: document), expected, label)
            } else {
                check(expected == nil && focusResult == nil, label)
            }
            check(AXReplay.reads?.contains { $0.id == 12 } == false, "toolbar and unknown subtrees are skipped")
        }
    }
    test("CoExist browse keys: cannotComplete does not search the focused window") {
        AXReplay.load(.init(app: "Browser", bundle: "test.browser", recorded: "", root: 2, application: 1, focus: nil, nodes: [
            .init(id: 1, attrs: ["AXFrontmost": .bool(true), "AXFocusedWindow": .element(2)]),
            .init(id: 2, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([3])]),
            .init(id: 3, attrs: ["AXRole": .string("AXWebArea")]),
        ]), attributeErrors: [1: ["AXFocusedUIElement": .cannotComplete]])
        AXReplay.reads = []
        defer { AXReplay.reads = nil; AXReplay.unload() }
        let focus = BrowseModeDocument.focusedBrowseDocument(in: AXReplay.element(1), deadline: .now() + .seconds(1))
        check(focus == nil, "cannotComplete leaves focus unreadable")
        check(AXReplay.reads?.contains { $0.attribute == "AXFocusedWindow" } == false, "no focused window query was made")
    }
    test("CoExist native VoiceOver toggle: release passes even after the modifier lifts") {
        var toggle = VoiceOverKeyPolicy.NativeToggle()
        check(toggle.passes(.keyDown, isToggle: true, isRepeat: false), "the configured chord goes straight to macOS")
        check(toggle.passes(.keyDown, isToggle: false, isRepeat: true), "a repeat remains native")
        check(toggle.passes(.keyUp, isToggle: false, isRepeat: false), "the matching release remains native")
        check(!toggle.passes(.keyDown, isToggle: false, isRepeat: false), "a different chord with the same key uses normal routing")
        check(!toggle.passes(.keyDown, isToggle: true, isRepeat: true), "adding the modifier during a press cannot seize its repeat")
        check(!toggle.passes(.keyUp, isToggle: true, isRepeat: false), "adding the modifier during a press cannot seize its release")
        var unknownPress = VoiceOverKeyPolicy.NativeToggle()
        check(!unknownPress.passes(.keyUp, isToggle: true, isRepeat: false), "a release without a known press uses normal routing")
    }
    test("VoiceOver speech controls: the exact native arrow chords keep their repeats and releases") {
        var controls = VoiceOverKeyPolicy.SpeechControls()
        let chord: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
        func passes(_ code: Int, _ flags: CGEventFlags = [], type: CGEventType = .keyDown,
                    repeatPress: Bool = false, enabled: Bool = true) -> Bool {
            controls.passes(type, code: Int64(code), flags: flags, isRepeat: repeatPress, enabled: enabled, now: 0)
        }
        for arrow in [kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow] {
            check(!passes(arrow), "a plain arrow uses normal routing")
            check(!passes(arrow, chord.subtracting(.maskShift)), "the chord requires Shift")
            check(!passes(arrow, chord, repeatPress: true), "adding modifiers cannot adopt a held arrow")
            check(!passes(arrow, chord, type: .keyUp), "an unpaired release uses normal routing")
            check(!passes(arrow, chord, enabled: false), "the chord uses normal routing outside VoiceOver speech")
            check(passes(arrow, chord.union([.maskSecondaryFn, .maskAlphaShift, .maskNumericPad])), "device flags do not change the chord")
            check(passes(arrow, repeatPress: true), "a native repeat follows the original key down")
            check(passes(arrow, type: .keyUp, enabled: false), "the release stays paired even after VoiceOver speech disables")
            check(!passes(arrow, type: .keyUp), "a native release clears the held key")
        }
    }
    test("VoiceOver speech controls: only VO-V opens the rotor and only its native keys pass") {
        var controls = VoiceOverKeyPolicy.SpeechControls()
        let chord: CGEventFlags = [.maskControl, .maskAlternate]
        func passes(_ code: Int, _ flags: CGEventFlags = [], type: CGEventType = .keyDown,
                    repeatPress: Bool = false, enabled: Bool = true) -> Bool {
            controls.passes(type, code: Int64(code), flags: flags, isRepeat: repeatPress, enabled: enabled, now: 0)
        }
        check(!passes(kVK_ANSI_V, chord, enabled: false), "VO-V outside VoiceOver speech uses normal routing")
        check(!passes(kVK_ANSI_V), "plain V uses normal routing")
        check(!passes(kVK_ANSI_V, chord.union(.maskShift)), "modified VO-V uses normal routing")
        check(!passes(kVK_ANSI_V, chord, repeatPress: true), "a repeat cannot open the rotor")
        let closeKeys: [(Int, CGEventFlags)] = [(kVK_Space, []), (kVK_Return, []), (kVK_Escape, []),
                                               (kVK_ANSI_V, chord), (kVK_Tab, .maskSecondaryFn)]
        for (close, flags) in closeKeys {
            check(passes(kVK_ANSI_V, chord.union(.maskAlphaShift)), "VO-V opens the rotor regardless of the Caps Lock LED")
            check(passes(kVK_ANSI_V, type: .keyUp), "V's release still passes after Control and Option lift")
            check(passes(kVK_DownArrow, .maskSecondaryFn), "plain arrows pass despite their device flags")
            check(passes(close, flags), "the close command passes to VoiceOver")
            check(passes(close, type: .keyUp), "the close command release passes after the rotor closes")
            check(passes(kVK_DownArrow, type: .keyUp), "held navigation keys still release natively")
            check(!passes(kVK_DownArrow), "plain arrows use normal routing once the rotor closes")
        }
        let unrelatedKeys: [(Int, CGEventFlags)] = [(kVK_Tab, []), (kVK_LeftArrow, .maskShift), (kVK_ANSI_A, [])]
        for (code, flags) in unrelatedKeys {
            check(passes(kVK_ANSI_V, chord), "VO-V opens the rotor")
            check(!passes(code, flags), "unrelated keys use normal routing")
            check(!passes(kVK_DownArrow), "an unrelated key closes rotor routing")
        }
    }
    test("VoiceOver speech controls: during setup only the native speech arrows pass") {
        var controls = VoiceOverKeyPolicy.SpeechControls()
        let vo: CGEventFlags = [.maskControl, .maskAlternate]
        let speech = vo.union([.maskCommand, .maskShift])
        func passes(_ code: Int, _ flags: CGEventFlags = [], type: CGEventType = .keyDown, setting: Bool = true) -> Bool {
            controls.passes(type, code: Int64(code), flags: flags, isRepeat: false, enabled: false,
                            nativeArrowsDuringSetup: setting, now: 0)
        }
        check(!passes(kVK_ANSI_V, vo), "the verbosity rotor waits until VoiceOver speech is ready")
        check(!passes(kVK_ANSI_U, vo), "the web rotor's routing is unchanged")
        check(!passes(kVK_RightArrow), "plain arrows still navigate")
        check(!passes(kVK_RightArrow, speech.subtracting(.maskShift)), "VO-Command-Right still uses the web rotor")
        check(!passes(kVK_RightArrow, speech, setting: false), "the setting must be enabled for setup routing")
        check(passes(kVK_RightArrow, speech), "VoiceOver owns its native speech chord during setup")
        check(passes(kVK_RightArrow, type: .keyUp, setting: false), "the matching release stays native")
    }
    test("VoiceOver speech controls: Caps Lock, Insert and NVDA settings use VoiceOver's ring") {
        let saved = config, savedControls = SynthRing.voiceOverControls, savedSink = Speech.sink
        defer {
            config = saved
            KeySettings.refresh()
            SynthRing.voiceOverControls = savedControls
            Speech.sink = savedSink
        }
        config.speech.useVoiceOver = true
        var requests: [String?] = []
        var spoken: [String] = []
        SynthRing.voiceOverControls = { requests.append($0); return true }
        Speech.sink = { spoken.append($0) }
        let speech = config.speech
        let voiceOver = VoiceOverKeysPlugin()
        let shortcuts: [(KeyboardStyle, ScriptableObject, String, VoiceOverKeyPolicy.SpeechArrow?)] = [
            (.voiceOver, voiceOver, "kb:turnover+command+shift+leftArrow", .previous),
            (.voiceOver, voiceOver, "kb:turnover+command+shift+rightArrow", .next),
            (.voiceOver, voiceOver, "kb:turnover+command+shift+downArrow", .lower),
            (.voiceOver, voiceOver, "kb:turnover+command+shift+upArrow", .raise),
            (.nvda, GlobalCommands.shared, "kb:turnover+control+shift+leftArrow", .previous),
            (.nvda, GlobalCommands.shared, "kb:turnover+control+shift+rightArrow", .next),
            (.nvda, GlobalCommands.shared, "kb:turnover+control+shift+downArrow", .lower),
            (.nvda, GlobalCommands.shared, "kb:turnover+control+shift+upArrow", .raise),
            (.nvda, GlobalCommands.shared, "kb:turnover+control+shift+pageUp", nil),
        ]
        for (style, commands, key, arrow) in shortcuts {
            config.general.keyboardStyle = style.rawValue
            KeySettings.refresh()
            guard let gesture = KeyboardGesture(identifier: key), let script = commands.script(for: gesture) else {
                check(false, "\(style): \(key) resolves to a command")
                continue
            }
            let before = requests.count
            script.handler(gesture)
            expect(requests.count, before + 1, "\(key) reaches VoiceOver")
            if requests.count > before { expect(requests[before], arrow?.command) }
        }
        for (name, voiceOverCommand) in [("speechRateUp", "increase rate"), ("speechPitchDown", "decrease pitch"),
                                         ("speechVolumeUp", "increase volume")] {
            let before = requests.count
            GlobalCommands.shared.script(named: name)?.handler(KeyboardGesture(identifier: "kb:turnover+1")!)
            expect(requests.count, before + 1, "\(name) reaches VoiceOver")
            if requests.count > before { expect(requests[before], voiceOverCommand) }
        }
        check(spoken.contains(where: { $0.contains("Control Option Command Shift") }),
              "a large step explains how to use VoiceOver's own settings keys")
        expect(config.speech.rate, speech.rate)
        expect(config.speech.pitch, speech.pitch)
        expect(config.speech.volume, speech.volume)
        expect(config.speech.voice, speech.voice)
        expect(config.speech.symbolLevel, speech.symbolLevel)
    }
    test("VoiceOver speech controls: rotor routing expires after inactivity or disabling") {
        var controls = VoiceOverKeyPolicy.SpeechControls()
        let chord: CGEventFlags = [.maskControl, .maskAlternate]
        func passes(_ code: Int, _ flags: CGEventFlags = [], type: CGEventType = .keyDown,
                    repeatPress: Bool = false, enabled: Bool = true, time: TimeInterval) -> Bool {
            controls.passes(type, code: Int64(code), flags: flags, isRepeat: repeatPress, enabled: enabled, now: time)
        }
        check(passes(kVK_ANSI_V, chord, time: 0), "VO-V opens the rotor")
        check(passes(kVK_UpArrow, time: 19), "the rotor is still open before the deadline")
        check(passes(kVK_UpArrow, repeatPress: true, time: 38), "repeated navigation extends the deadline")
        check(!passes(kVK_DownArrow, time: 58), "after 20 seconds of inactivity plain arrows use normal routing")
        check(passes(kVK_UpArrow, type: .keyUp, time: 59), "expiration preserves a held navigation key's release")
        check(passes(kVK_ANSI_V, chord, time: 60), "VO-V opens the rotor again")
        check(!passes(kVK_UpArrow, enabled: false, time: 61), "disabling immediately ends rotor routing")
        check(!passes(kVK_UpArrow, time: 62), "enabling VoiceOver speech does not restore a stale rotor")
    }
    test("CoExist Windows keys: use the specific VoiceOver Quick Nav commands in each direction") {
        let items = [("1", "heading level 1"), ("2", "heading level 2"), ("3", "heading level 3"),
                     ("4", "heading level 4"), ("5", "heading level 5"), ("6", "heading level 6"),
                     ("e", "text field"), ("b", "button"), ("x", "checkbox"), ("r", "radio group")]
        for (key, item) in items {
            let code = KeyNames.code(for: key)!
            let fallback = KeyNames.code(for: key.first?.isNumber == true ? "h" : "j")!
            expect(VoiceOverKeyPolicy.browseCommand(code: code, backwards: false),
                   .search(commandName: "find next \(item)", fallbackKey: fallback))
            expect(VoiceOverKeyPolicy.browseCommand(code: code, backwards: true),
                   .search(commandName: "find previous \(item)", fallbackKey: fallback))
        }
        for backwards in [false, true] {
            expect(VoiceOverKeyPolicy.browseCommand(code: 2, backwards: backwards), .landmark)
            expect(VoiceOverKeyPolicy.browseCommand(code: 8, backwards: backwards), .search(commandName: nil, fallbackKey: 38))
            expect(VoiceOverKeyPolicy.browseCommand(code: 9, backwards: backwards), nil, "V uses the existing visited-link mapping")
        }
    }
    test("CoExist Windows keys: route JAWS chords before NVDA defaults and keep ordinary Option keys") {
        let jaws: [(String, Modifiers, VoiceOverKeyPolicy.Command)] = [
            (",", .turnover, .voiceOver("vo+c")), ("a", [.turnover, .shift], .voiceOver("vo+f6")),
            ("y", .turnover, .voiceOver("vo+command+pageUp")),
            ("n", .turnover, .voiceOver("vo+command+pageDown")), ("n", [.turnover, .shift], .statusBar),
            (",", [.turnover, .shift], .focusedShortcut),
            ("j", [.turnover, .shift], .partialLine(toCursor: true)),
            ("l", [.turnover, .shift], .partialLine(toCursor: false)),
            ("pageUp", [.turnover, .shift], .voiceOver("vo+r", times: 2)),
            ("pageDown", [.turnover, .shift], .voiceOver("vo+c", times: 2)),
            ("h", .turnover, .voiceOver("vo+s")), ("i", [.turnover, .control], .voiceOver("vo+p")),
            ("u", [.turnover, .control], .voiceOver("vo+shift+pageUp")),
            ("o", [.turnover, .control], .voiceOver("vo+shift+pageDown")),
            ("f5", .turnover, .voiceOver("vo+u")), ("f6", .turnover, .voiceOver("vo+u")), ("f7", .turnover, .voiceOver("vo+u")),
            ("f10", .turnover, .voiceOver("vo+f1", times: 2)), ("f11", .turnover, .voiceOver("vo+m", times: 2)),
            ("c", [.turnover, .option, .shift], .voiceOver("vo+c")), ("r", [.turnover, .option, .shift], .voiceOver("vo+r")),
            ("v", [.turnover, .option], .unavailable), ("x", [.turnover, .option], .clipboard),
            ("v", [.turnover, .control], .appVersion), ("q", .turnover, .appModule),
            ("f12", [.turnover, .control], .timeWithSeconds),
            (";", .turnover, .voiceOver("vo+shift+f4")), ("'", .turnover, .voiceOver("vo+command+f4")),
            ("\\", .turnover, .voiceOver("vo+\\")), ("f1", .turnover, .voiceOver("vo+shift+h")),
            ("f1", [.turnover, .shift], .voiceOver("vo+f3")),
            ("f1", [.turnover, .control], .openLog), ("f4", .turnover, .quit),
            ("j", [.turnover, .control, .shift], .menu), ("h", [.turnover, .control, .shift], .shortcuts),
            ("8", .turnover, .clickAtPointer(right: false)), ("9", .turnover, .clickAtPointer(right: true)),
        ]
        for (key, modifiers, command) in jaws {
            let code = KeyNames.code(for: key)!
            expect(VoiceOverKeyPolicy.command(style: .jaws, code: code, modifiers: modifiers), command, key)
            expect(VoiceOverKeyPolicy.command(style: .jaws, code: code, modifiers: modifiers.subtracting(.turnover)), nil, key)
        }
        for style in [KeyboardStyle.nvda, .jaws] {
            expect(VoiceOverKeyPolicy.command(style: style, code: 119, modifiers: [.turnover, .shift]), .statusBar)
            expect(VoiceOverKeyPolicy.command(style: style, code: 119, modifiers: .turnover, desktop: true), .statusBar)
            expect(VoiceOverKeyPolicy.command(style: style, code: 119, modifiers: .turnover), nil)
            expect(VoiceOverKeyPolicy.command(style: style, code: 47, modifiers: [.turnover, .control, .shift]), .focusedShortcut)
            expect(VoiceOverKeyPolicy.command(style: style, code: 119, modifiers: .shift), nil)
        }
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 45, modifiers: .turnover), .menu)
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 12, modifiers: .turnover), .quit)
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 122, modifiers: .turnover), .openLog)
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 98, modifiers: .turnover), .voiceOver("vo+u"))
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 8, modifiers: [.turnover, .option, .shift]), nil)
        expect(JAWSKeypad.voiceOverKey(for: "run:jaws_saySelection"), "vo+f6")
    }
    test("CoExist command list: native Return selects once and releases after the list closes") {
        var key = VoiceOverKeyPolicy.ListReturn()
        expect(key.route(.keyDown, isRepeat: false, canSelect: false), .normal, "Finder keeps normal Windows Return outside the list")
        expect(key.route(.keyDown, isRepeat: false, canSelect: true), .unchanged, "the open list gets unmodified Return")
        expect(key.route(.keyDown, isRepeat: true, canSelect: false), .consume, "holding Return cannot open a Finder item after selection")
        expect(key.route(.keyUp, isRepeat: false, canSelect: false), .unchanged, "the matching release bypasses translations")
        expect(key.route(.keyDown, isRepeat: false, canSelect: false), .normal, "Finder sees the next fresh Return")
    }
    test("keyboard routing: VoiceOver layer leaves Clear alone without keypad opt-in") {
        var s = routingSettings(); s.windowsKeys = true; s.keyboardStyle = .nvda
        s.insertIsTurnOver = false; s.desktopLayout = false
        var router = KeypadEventRouter()
        for type in [CGEventType.keyDown, .keyUp] {
            let decision = router.route(type, code: Keypad.clear, flags: [], isRepeat: false,
                                        settings: s, modifierHeld: false, modeOnly: true)
            if case .unhandled = decision {} else { check(false, "Clear must reach the application without choosing Insert or JAWS desktop") }
        }
    }
    test("keyboard routing A1: JAWS desktop reads the caret instead of navigating NVDA objects") {
        let saved = config
        defer { config = saved }
        config.general.keyboardStyle = "jaws"
        config.keyboard.layout = "desktop"
        for (key, expected) in [("turnover+numpad8", "run:reportCurrentLine"), ("turnover+numpad2", "run:sayAll"), ("turnover+numpad5", "run:reportCurrentWord"), ("numpad5", "run:reportCurrentCharacter")] {
            let g = KeyboardGesture(identifier: "kb:" + key)!
            expect(Keypad.action(for: g, windows: config.general.windowsKeys, jawsDesktop: true), expected, key)
        }
    }

    test("keyboard routing A1: dispatch captures JAWS actions and preserves NVDA") {
        var s = routingSettings(); s.windowsKeys = true; s.keyboardStyle = .jaws; s.desktopLayout = true
        var router = KeypadEventRouter()
        for (code, action) in [(Int64(91), "run:reportCurrentLine"), (84, "run:sayAll"), (87, "run:reportCurrentWord")] {
            let decision = router.route(.keyDown, code: code, flags: [], isRepeat: false, settings: s, modifierHeld: true)
            if case .command(let gesture, let actual) = decision {
                expect(actual, action)
                check(gesture.modifiers.contains(.turnover), "modifier reaches command")
                check(ScriptHandler.findScript(named: String(actual.dropFirst(4))) != nil, "dispatch names an existing command")
            } else { check(false, "expected JAWS command") }
            _ = router.route(.keyUp, code: code, flags: [], isRepeat: false, settings: s, modifierHeld: false)
        }
        s.keyboardStyle = .nvda
        if case .command(_, let action) = router.route(.keyDown, code: 91, flags: [], isRepeat: false, settings: s, modifierHeld: true) {
            expect(action, "run:reviewParent", "NVDA's existing object command is retained")
        } else { check(false, "expected NVDA command") }
    }
    test("keyboard routing A2: app Enter retains its release when Insert is pressed later") {
        var s = routingSettings(); s.windowsKeys = true; s.keyboardStyle = .nvda
        var router = KeypadEventRouter()
        var app: [String] = []
        for (type, held, label) in [(CGEventType.keyDown, false, "down"), (.keyDown, true, "repeat"), (.keyUp, true, "up")] {
            let d = router.route(type, code: 76, flags: [], isRepeat: label == "repeat", settings: s, modifierHeld: held)
            if case .unhandled = d { app.append(label) } else { check(false, "app-owned key was captured: \(label)") }
        }
        expect(app, ["down", "repeat", "up"], "app receives a complete pair and its repeats")
    }
    test("keyboard routing A2: consumed Enter retains its release after modifier and settings changes") {
        var s = routingSettings(); s.windowsKeys = true; s.keyboardStyle = .nvda
        var router = KeypadEventRouter()
        if case .command(_, let action) = router.route(.keyDown, code: 76, flags: [], isRepeat: false, settings: s, modifierHeld: true) {
            expect(action, "run:reviewActivate")
        } else { check(false, "command down must be owned") }
        s.keypadCommands = false
        if case .command(_, let action) = router.route(.keyDown, code: 76, flags: [], isRepeat: true, settings: s, modifierHeld: false) {
            expect(action, "run:reviewActivate", "repeat retains the original command")
        } else { check(false, "owned repeat must not become typing") }
        if case .consume = router.route(.keyUp, code: 76, flags: [], isRepeat: false, settings: s, modifierHeld: false) {} else { check(false, "owned up leaked") }
        if case .unhandled = router.route(.keyDown, code: 76, flags: [], isRepeat: false, settings: s, modifierHeld: false) {} else { check(false, "new number-mode down must pass") }
    }
    test("keyboard routing: reset retires keypad ownership after a disabled tap") {
        let s = routingSettings()
        var router = KeypadEventRouter()
        _ = router.route(.keyDown, code: 76, flags: [], isRepeat: false, settings: s, modifierHeld: true)
        router.reset()
        if case .unhandled = router.route(.keyDown, code: 76, flags: [], isRepeat: false, settings: s, modifierHeld: false) {} else {
            check(false, "a restarted tap must not reuse the old command owner")
        }
    }
    test("keyboard routing A3: Clear toggles once per press in both reader paths") {
        for modeOnly in [false, true] {
            var s = routingSettings(); s.windowsKeys = true; s.insertIsTurnOver = true
            var router = KeypadEventRouter(); var toggles = 0
            for (type, repeatKey) in [(CGEventType.keyDown, false), (.keyDown, true), (.keyUp, false), (.keyDown, false), (.keyUp, false)] {
                let result = router.route(type, code: 71, flags: [], isRepeat: repeatKey, settings: s, modifierHeld: false, modeOnly: modeOnly)
                if case .toggleNumbers = result { toggles += 1; s.keypadCommands.toggle() }
                else if case .consume = result {} else { check(false, "Clear event escaped") }
            }
            expect(toggles, 2); check(s.keypadCommands, "second Clear restores commands")
            if case .unhandled = router.route(.keyDown, code: 71, flags: [], isRepeat: false, settings: s, modifierHeld: false, passNext: true, modeOnly: modeOnly) {} else { check(false, "pass-next must take precedence over Clear") }
            _ = router.route(.keyUp, code: 71, flags: [], isRepeat: false, settings: s, modifierHeld: false, modeOnly: modeOnly)
            if case .unhandled = router.route(.keyDown, code: 71, flags: [], isRepeat: false, settings: s, modifierHeld: false, asleep: true, modeOnly: modeOnly) {} else { check(false, "sleep must take precedence over Clear") }
        }
    }
    test("keyboard routing A4: lone Insert is replayed as an ordinary matched pair in sleep") {
        for code in [Int64(82), 114] {
            var router = SleepInsertRouter()
            let down = keyboardEvent(.keyDown, code: code)
            expect(router.route(.keyDown, event: down, asleep: true, enabled: true, keypadEnabled: true, pid: 123).disposition, .consume)
            let up = keyboardEvent(.keyUp, code: code)
            let result = router.route(.keyUp, event: up, asleep: true, enabled: true, keypadEnabled: true, pid: 123)
            expect(result.disposition, .consume)
            expect(result.replay.map { $0.event.type }, [.keyDown, .keyUp])
            expect(result.replay.map { $0.event.getIntegerValueField(.keyboardEventKeycode) }, [code, code])
            expect(result.replay.map { $0.pid }, [123, 123])
        }
    }
    test("keyboard routing A4: wake consumes only its complete chord in either release order") {
        for order in [[Int64(6), 82], [82, 6]] {
            var router = SleepInsertRouter()
            _ = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 82), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
            let wake = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 6, flags: .maskShift), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
            expect(wake.disposition, .wake); check(wake.replay.isEmpty, "no zero typed by wake")
            for code in order {
                let up = router.route(.keyUp, event: keyboardEvent(.keyUp, code: code), asleep: false, enabled: true, keypadEnabled: true, pid: 123)
                expect(up.disposition, .consume, "waking cannot leak an owned release")
            }
            expect(router.route(.keyDown, event: keyboardEvent(.keyDown, code: 0), asleep: false, enabled: true, keypadEnabled: true, pid: 123).disposition, .pass)
        }
    }
    test("keyboard routing A4: non-wake keys and repeats preserve input order and target") {
        var router = SleepInsertRouter()
        _ = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 82), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
        let next = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 0), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
        expect(next.replay.map { $0.event.getIntegerValueField(.keyboardEventKeycode) }, [82, 0])
        for code in [Int64(0), 82] {
            expect(router.route(.keyUp, event: keyboardEvent(.keyUp, code: code), asleep: true, enabled: true, keypadEnabled: true, pid: 123).disposition, .consume)
        }
        _ = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 82), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
        let changed = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 0), asleep: true, enabled: true, keypadEnabled: true, pid: 456)
        expect(changed.disposition, .pass); expect(changed.replay.map { $0.pid }, [123], "old zero never migrates to the new app")
    }
    test("keyboard routing A4: focus and mode changes preserve the original Insert release target") {
        for pid in [Int32(123), 456] {
            var router = SleepInsertRouter()
            _ = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 82), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
            let up = router.route(.keyUp, event: keyboardEvent(.keyUp, code: 82), asleep: false, enabled: false, keypadEnabled: false, pid: pid)
            expect(up.disposition, .consume)
            expect(up.replay.map { $0.event.type }, [.keyDown, .keyUp])
            expect(up.replay.map { $0.pid }, [123, 123])
        }
        var router = SleepInsertRouter()
        _ = router.route(.keyDown, event: keyboardEvent(.keyDown, code: 82), asleep: true, enabled: true, keypadEnabled: true, pid: 123)
        let repeatEvent = keyboardEvent(.keyDown, code: 82)
        repeatEvent.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        let repeated = router.route(.keyDown, event: repeatEvent, asleep: true, enabled: true, keypadEnabled: true, pid: 123)
        expect(repeated.replay.count, 0, "repeat stays pending so a delayed wake remains available")
        let up = router.route(.keyUp, event: keyboardEvent(.keyUp, code: 82), asleep: false, enabled: false, keypadEnabled: false, pid: 456)
        expect(up.disposition, .consume); expect(up.replay.map { $0.pid }, [123, 123, 123])
    }
    test("keyboard routing A5: JAWS F2 and top-row 3 precede NVDA defaults") {
        expect(VoiceOverKeyPolicy.command(style: .jaws, code: 120, modifiers: .turnover), .settings)
        expect(VoiceOverKeyPolicy.command(style: .jaws, code: 20, modifiers: .turnover), .passNext)
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 120, modifiers: .turnover), .passNext)
        expect(VoiceOverKeyPolicy.command(style: .nvda, code: 20, modifiers: .turnover), nil)
        expect(VoiceOverKeyPolicy.command(style: .jaws, code: 120, modifiers: [.turnover, .shift]), nil)
        let saved = config; defer { config = saved }
        config.general.keyboardStyle = "jaws"
        expect(ScriptHandler.findScript(for: KeyboardGesture(identifier: "kb:turnover+f2")!)?.name, "jaws_settings")
        check(ScriptHandler.findScript(for: KeyboardGesture(identifier: "kb:turnover+3")!) != nil, "JAWS pass-next alias resolves in the primary reader too")
    }
}

private func keyboardEvent(_ type: CGEventType, code: Int64, flags: CGEventFlags = []) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: type == .keyDown)!
    event.type = type; event.flags = flags
    return event
}

private func routingSettings() -> KeySettings {
    var s = KeySettings.current
    s.windowsKeys = true; s.keyboardStyle = .nvda; s.desktopLayout = true
    s.keypadCommands = true; s.insertIsTurnOver = false
    s.capsIsTurnOver = true; s.controlOptionIsTurnOver = true; s.numpadCommander = false
    return s
}
