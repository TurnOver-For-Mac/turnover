// SPDX-License-Identifier: GPL-3.0-or-later
// Synthetic controls only: no live Settings window, speech engine or settings file is changed.
import AppKit
import Foundation
import TurnOverControl
import ApplicationServices
import TurnOverCore
import AXFixtures

private final class TurnOverSettingsRig {
    var fixture: AXFixture
    let object: TurnOverObject
    var spoken: [String] = []

    init?(role: String) {
        BuiltInModules.register()
        guard let type = AppModuleHandler.shared.moduleType(for: "com.turnover.settings") else {
            Harness.fail("TurnOver Settings module is registered"); return nil
        }
        fixture = .init(app: "TurnOver Settings sample", bundle: "com.turnover.settings", recorded: "", root: 0, application: nil, focus: 1, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([1, 2])]),
            .init(id: 1, attrs: ["AXRole": .string(role), "AXTitle": .string("Rate"), "AXValue": .number(70),
                                 "AXValueDescription": .string("70 percent"), "AXParent": .element(0), "AXWindow": .element(0)]),
            .init(id: 2, attrs: ["AXRole": .string("AXSlider"), "AXTitle": .string("Pitch"), "AXValue": .number(75),
                                 "AXValueDescription": .string("75 percent"), "AXParent": .element(0), "AXWindow": .element(0)]),
        ])
        AXReplay.load(fixture)
        let module = type.init(pid: AXReplay.floor + 1, bundleIdentifier: "com.turnover.settings", appName: "TurnOver Settings")
        guard let cls = module.objectClass(for: AXReplay.element(1), role: Role.from(axRole: role, subrole: nil), subrole: nil) else {
            AXReplay.unload(); Harness.fail("Settings supplies its labelled object"); return nil
        }
        object = cls.init(element: AXReplay.element(1))
    }

    func update(_ number: Double?, _ description: String?) {
        fixture.nodes[1].attrs["AXValue"] = number.map { .number($0) }
        fixture.nodes[1].attrs["AXValueDescription"] = description.map { .string($0) }
        AXReplay.load(fixture)
    }

    func notify(_ count: Int = 1) { for _ in 0..<count { object.event_valueChange() } }
}

private func withTurnOverSettings(role: String = "AXSlider", _ body: (TurnOverSettingsRig) -> Void) {
    let focus = API.focusObject, ancestors = API.focusAncestors, interceptor = API.focusTreeInterceptor
    let sink = Speech.sink, mode = Speech.mode, saved = config
    guard let rig = TurnOverSettingsRig(role: role) else { return }
    defer {
        API.setFocusObject(focus, ancestors: ancestors, interceptor: interceptor)
        Speech.sink = sink; Speech.mode = mode; config = saved; AXReplay.unload()
    }
    Speech.mode = .off
    config.presentation.speakHints = false
    Speech.sink = { if !$0.isEmpty { rig.spoken.append($0) } }
    API.setFocusObject(rig.object, ancestors: [])
    body(rig)
}

func turnOverSettingsTests() {
    test("VoiceOver direct controls stay available in each reading mode") {
        var settings = Config()
        settings.speech.useVoiceOver = true
        settings.applications.perAppReaders = true
        settings.applications.automaticHandOver = true
        for mode in Config.Applications.leadModes {
            settings.applications.leadMode = mode
            check(SettingsBridge.usesDirectControls(coexist: true, settings: settings), mode)
        }
        check(!SettingsBridge.usesDirectControls(coexist: false, settings: settings), "standalone keeps the full window")
        settings.speech.useVoiceOver = false
        check(!SettingsBridge.usesDirectControls(coexist: true, settings: settings), "TurnOver speech keeps the full window")
        settings.speech.useVoiceOver = true
        settings.applications.automaticHandOver = false
        check(!SettingsBridge.usesDirectControls(coexist: true, settings: settings), "manual switching keeps the full window")
    }
    test("VoiceOver direct menu offers app assignment, voice, login and speech permissions") {
        @MainActor func children(_ title: String, in items: [MenuItem]) -> [MenuItem] {
            guard let item = items.first(where: { $0.title == title }), case .submenu(let make) = item.kind else {
                Harness.fail("Missing submenu \(title)"); return []
            }
            return make()
        }
        let native = TurnOverMenu.shared.rootItems(simpleReader: true)
        check(native.contains { $0.title == "Apps TurnOver reads" }, "app assignment is on the main menu")
        check(!native.contains { $0.title == "Settings" }, "the main menu has no Settings destination")
        check(!native.contains { $0.title == "Keys" }, "VoiceOver help shortcuts replace the Keys submenu")
        let tools = children("Tools", in: native).map(\.title)
        check(tools.contains("Open TurnOver at login"), "login has a direct item")
        check(tools.contains("Open VoiceOver Voice Settings"), "voice has a direct item")
        let privacy = children("Privacy and permissions", in: children("Help", in: native))
        check(privacy.contains { $0.title == "Open macOS Privacy and Security" }, "macOS permissions have a direct item")
        check(!children("Apps that speak through TurnOver", in: privacy).isEmpty, "speech decisions are reachable")
        let legacy = TurnOverMenu.shared.rootItems(simpleReader: false)
        check(legacy.contains { $0.title == "Settings" }, "the full window is available on earlier setups")
        check(children("Tools", in: legacy).contains { $0.title == "Braille" }, "existing braille controls remain reachable")
    }
    test("Keyboard layout is a core choice independent of each style and plugin") {
        let saved = config
        defer { config = saved; KeySettings.refresh() }
        for simple in [true, false] {
            let menu = TurnOverMenu.shared.rootItems(simpleReader: simple)
            let title = simple ? "Tools" : "Keys"
            guard let keys = menu.first(where: { $0.title == title }), case .submenu(let open) = keys.kind,
                  let layout = open().first(where: { $0.title == "Keyboard layout" }),
                  case .cycle(let choices, let get, let set) = layout.kind else {
                return Harness.fail("\(title) must include a hardware layout choice")
            }
            expect(choices, ["Laptop", "Full-size"])
            for style in [KeyboardStyle.voiceOver, .nvda, .jaws] {
                config.general.keyboardStyle = style.rawValue
                for index in [1, 0] {
                    set(index)
                    KeySettings.refresh()
                    expect(get(), index)
                    expect(config.keyboard.layout, index == 1 ? "desktop" : "laptop")
                    expect(KeySettings.current.desktopLayout, index == 1)
                    expect(KeySettings.current.keyboardStyle, style)
                }
            }
        }
    }
    test("VoiceOver help: pressing VO-H again while Help is open reveals commands") {
        let trial = ModeWordsTrial()
        let menu = TurnOverMenu.shared
        defer { menu.close(); ScriptHandler.clearLastScript(); trial.restore() }
        let help = KeyboardGesture(identifier: "kb:turnover+h")!
        let bindings = VoiceOverKeysPlugin()
        guard let command = bindings.script(named: "vo_helpMenu") else { return Harness.fail("VoiceOver Help command exists") }
        config.general.keyboardStyle = KeyboardStyle.voiceOver.rawValue
        ScriptHandler.clearLastScript()
        ScriptHandler.noteKeyArrived(help)
        ScriptHandler.queueScript(command, gesture: help)
        trial.drain()
        expect(menu.debugPosition?.title, "Commands")

        ScriptHandler.noteKeyArrived(help)
        check(InputManager.handleKeyDown(help), "Help claims the second VO-H")
        trial.drain()
        check(menu.debugOutline(depth: 0).contains("Command Control Comma opens the TurnOver menu in any app"),
              "the second VO-H opens the shortcut list")
    }
    test("Shortcut list: shows JAWS bindings from its style table and respects removed keys") {
        let trial = ModeWordsTrial()
        let menu = TurnOverMenu.shared
        defer { menu.close(); trial.restore(); KeySettings.refresh() }
        config.general.keyboardStyle = KeyboardStyle.jaws.rawValue
        config.keyboard.userGestures = [:]
        KeySettings.refresh()

        let priorLine = "Moves to the previous line and reads it, as Up Arrow does (JAWS: Caps Lock U)"
        GlobalCommands.openShortcutsList()
        check(menu.debugOutline(depth: 1).contains(priorLine), "the JAWS prior line command is listed")

        config.keyboard.userGestures[normalizeGestureIdentifier("kb:turnover+u")] = "none"
        KeySettings.refresh()
        GlobalCommands.openShortcutsList()
        check(!menu.debugOutline(depth: 1).contains(priorLine), "the removed shortcut stays out of the list")
    }
    test("Settings shortcuts open direct controls alongside VoiceOver and keep legacy sections") {
        let cases: [(String?, TurnOverMenu.SettingsDestination)] = [
            (nil, .apps), ("Apps", .apps), ("Speech", .voice), ("Braille", .voiceOverUtility),
            ("Keyboard", .keys), ("Trackpad and mouse", .pointer), ("Other apps' speech", .speechPermissions), ("Web pages", .menu),
        ]
        for (section, destination) in cases {
            expect(TurnOverMenu.settingsDestination(section, simpleReader: true), destination)
            expect(TurnOverMenu.settingsDestination(section, simpleReader: false), .window)
        }
        check(TurnOverMenu.SettingsDestination.apps.isList, "the app list holds keyboard control until it closes")
        check(!TurnOverMenu.SettingsDestination.voice.isList, "VoiceOver Utility does not hold keyboard control")
    }
    test("TurnOver Settings: cold navigation works once and a delayed reply respects manual selection") {
        let speech = SettingsNavigation.Request(id: 100, section: "Speech")
        let keyboard = SettingsNavigation.Request(id: 200, section: "Keyboard")
        let sounds = SettingsNavigation.Request(id: 400, section: "Sounds")
        var cold = SettingsNavigation()
        expect(SettingsNavigation.Request(speech.fields), speech, "request identity survives encoding")
        expect(cold.receive(speech), .open, "cold initial state opens Speech")
        expect(cold.receive(speech), .alreadySeen, "the same broadcast is ignored")
        var connected = SettingsNavigation()
        expect(connected.receive(speech), .open, "the connected window follows the broadcast")
        connected.selected(at: 300)
        expect(connected.receive(speech), .alreadySeen, "the duplicate state reply can't return to Speech")
        expect(connected.receive(keyboard), .superseded, "a first delivery sent before the manual selection is also stale")
        expect(connected.receive(sounds), .open, "a new request can still open a pane")
    }
    test("TurnOver Settings: Escape ignores Caps Lock and still preserves editing and menus") {
        for flags: NSEvent.ModifierFlags in [[], .capsLock] {
            check(SettingsEscape.closesWindow(keyCode: 53, modifiers: flags, editing: false, menuOpen: false), "Escape closes the window")
            check(!SettingsEscape.closesWindow(keyCode: 53, modifiers: flags, editing: true, menuOpen: false), "editing can cancel")
            check(!SettingsEscape.closesWindow(keyCode: 53, modifiers: flags, editing: false, menuOpen: true), "menus can close first")
        }
        check(!SettingsEscape.closesWindow(keyCode: 53, modifiers: [.shift, .capsLock], editing: false, menuOpen: false), "Shift still changes the shortcut")
        check(!SettingsEscape.closesWindow(keyCode: 36, modifiers: .capsLock, editing: false, menuOpen: false), "Return leaves the window open")
    }
    test("TurnOver Settings: VoiceOver keeps the saved fallback without loading local controls") {
        var state: [String: Any] = ["speech": ["voice": "saved voice", "useVoiceOver": true] as [String: Any]]
        SettingsBridge.addLocalSpeechOptions(to: &state, useVoiceOver: true)
        expect(state.count, 1, "no local voice catalogs or audio device lists")
        expect((state["speech"] as? [String: Any])?["voice"] as? String, "saved voice")
    }
    test("Siri menu separates regional numbers and rejects uninstalled or incomplete models") {
        let orders = ["en-GB": [["name": "en-GB-D", "order": 4]], "en-US": [["name": "nora", "order": 4],
            ["name": "aaron", "order": 1], ["name": "simone", "order": 2]], "fr-FR": [["name": "test", "order": 1]]]
        let entries: [[String: Any]] = [("en-GB", "en-GB-D", 6), ("en-US", "Nora", 6), ("en-US", "Aaron", 5),
                                       ("en-US", "Simone", 6), ("fr-FR", "Test", 6), ("en-US", "Nora", 6)].map {
            ["Languages": [$0.0], "Name": $0.1, "Type": $0.2]
        }
        let assets = Set(["en_gb.en-gb-d", "en_us.nora", "en_us.aaron", "fr_fr.test"].map { "com.apple.siri.tts.voice." + $0 + ".natural.premium" })
        let voices = SiriVoice.catalog(orders: orders, subscriptions: ["com.apple.accessibility.axassetsd": entries], assets: assets, selections: [])
        expect(voices.map(\.number), [4, 4, 1])
        expect(voices.map(\.identifier), ["com.apple.siri.natural.en-GB-D", "com.apple.siri.natural.Nora", "com.apple.siri.natural.Test"])
        guard voices.count == 3 else { return }
        check(voices[0].id != voices[1].id, "UK and US Voice 4 have distinct menu IDs")
        let label = "Voice 4, Using 243 MB"
        check(voices[0].matches(identifier: voices[0].identifier, label: label), "installed UK button")
        check(!voices[0].matches(identifier: voices[1].identifier, label: label), "reject matching US number")
        for bad in ["Download Voice 4, 233 MB", "Stop downloading Voice 4, 50%", "Voice 4, 233 MB", "Voice 2, Using 243 MB"] {
            check(!voices[0].matches(identifier: voices[0].identifier, label: bad), "reject " + bad)
        }
        let pairs: [Any] = ["en", ["voiceId": voices[1].identifier], "fr", ["voiceId": voices[2].identifier]]
        expect(SiriVoice.current(in: voices, language: "en", preferred: voices[0].id, selections: pairs), voices[1],
               "an external Read & Speak change takes precedence over the old menu choice")
        expect(SiriVoice.current(in: voices, language: "fr", preferred: voices[2].id, selections: pairs), voices[2])
        check(SiriVoice.current(in: voices, language: "en", preferred: voices[0].id, selections: []) == nil,
              "an old menu choice cannot claim the system uses Siri")
    }
    test("Siri selection is language specific and tolerates incomplete preferences") {
        let pairs: [Any] = ["fr", ["voiceId": "French"], "en", ["voiceId": "English"], "de"]
        expect(SiriVoice.selected("en", in: pairs), "English")
        expect(SiriVoice.selected("fr", in: pairs), "French")
        check(SiriVoice.selected("de", in: pairs) == nil && SiriVoice.selected("en", in: []) == nil, "no complete selection")
    }
    test("Siri chooser preserves windows when the prior System Settings state is uncertain") {
        let prior = SystemVoiceChooser.PriorWindows.noWindows(100)
        check(prior.canClose(in: 100), "a confirmed empty app may open a temporary window")
        check(!prior.canClose(in: 101), "a replacement process has unknown windows")
        check(SystemVoiceChooser.PriorWindows.appNotRunning.canClose(in: 101), "the chooser may open a new process")
        check(!SystemVoiceChooser.PriorWindows.keepOpen.canClose(in: 100), "existing or unknown windows are preserved")
    }
    test("Siri chooser only gets the close button of the same focused Read & Speak window without a sheet") {
        var fixture = AXFixture(app: "System Settings sample", bundle: "com.apple.systempreferences", recorded: "",
                                root: 1, application: 0, focus: 2, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXWindows": .elements([1]), "AXFocusedWindow": .element(1)]),
            .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Read & Speak"),
                                 "AXChildren": .elements([2, 3]), "AXCloseButton": .element(3)]),
            .init(id: 2, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("AX_SPOKEN_VOICE.infoButton")]),
            .init(id: 3, attrs: ["AXRole": .string("AXButton")]),
            .init(id: 4, attrs: ["AXRole": .string("AXSheet")]),
            .init(id: 5, attrs: ["AXRole": .string("AXWindow")]),
        ])
        let original = fixture
        defer { AXReplay.unload() }
        func closeButton() -> AXUIElement? {
            AXReplay.load(fixture)
            return SystemVoiceChooser.closeButton(in: AXReplay.element(0), for: AXReplay.element(1), paneTitle: "Read & Speak")
        }
        check(closeButton().map { CFEqual($0, AXReplay.element(3)) } == true, "the original window has a close button")
        fixture.nodes[1].attrs["AXChildren"] = .elements([2, 3, 4])
        check(closeButton() == nil, "a sheet is still open")
        fixture = original
        fixture.nodes[1].attrs["AXTitle"] = .string("Accessibility")
        check(closeButton() == nil, "the pane changed")
        fixture = original
        fixture.nodes[1].attrs["AXChildren"] = .elements([3])
        check(closeButton() == nil, "the Read & Speak control is missing")
        fixture = original
        fixture.nodes[0].attrs["AXFocusedWindow"] = .element(5)
        check(closeButton() == nil, "the window lost focus")
        fixture = original
        fixture.nodes[0].attrs["AXWindows"] = .elements([1, 5])
        check(closeButton() == nil, "another window opened")
        fixture.nodes[0].attrs["AXWindows"] = nil
        check(closeButton() == nil, "the list of windows could not be read")
    }
    test("TurnOver Settings: a voice row reads the voice and rotor state once, keeping other buttons") {
        withTurnOverSettings(role: "AXRow") { rig in
            rig.fixture.nodes[1].attrs = ["AXRole": .string("AXRow"), "AXChildren": .elements([2, 3, 4])]
            rig.fixture.nodes[2].attrs = ["AXRole": .string("AXCheckBox"), "AXTitle": .string("Daniel, English"), "AXValue": .number(1)]
            rig.fixture.nodes.append(.init(id: 3, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Use Daniel for speech"),
                                                         "AXIdentifier": .string("turnover.settings.useVoiceForSpeech")]))
            rig.fixture.nodes.append(.init(id: 4, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Preview")]))
            AXReplay.load(rig.fixture)
            expect(rig.object.contentText(limit: 8), "Daniel, English, checked, Preview")
        }
    }
    test("TurnOver Settings: three slider notifications announce the new value once") {
        withTurnOverSettings { rig in
            expect(rig.object.value, "70 percent", "prime the focus object's cached value")
            rig.update(75, "75 percent"); rig.notify(3)
            expect(rig.spoken, ["75 percent"])
            rig.notify()
            expect(rig.spoken, ["75 percent"], "an unchanged endpoint is not another change")
        }
    }
    test("TurnOver Settings: rapid slider steps and returning to a previous value are all announced") {
        withTurnOverSettings { rig in
            for value in [75, 80, 75, 70] { rig.update(Double(value), "\(value) percent"); rig.notify(3) }
            expect(rig.spoken, ["75 percent", "80 percent", "75 percent", "70 percent"])
        }
    }
    test("TurnOver Settings: numeric changes are retained even when their descriptions match") {
        withTurnOverSettings { rig in
            rig.update(70.1, "70 percent"); rig.notify(2)
            rig.update(70.2, "70 percent"); rig.notify(2)
            expect(rig.spoken, ["70 percent", "70 percent"])
        }
    }
    test("TurnOver Settings: a settled value description is announced without parsing its language") {
        withTurnOverSettings { rig in
            rig.update(75, "70 Prozent"); rig.notify(2)
            rig.update(75, "75 Prozent"); rig.notify(2)
            expect(rig.spoken, ["70 Prozent", "75 Prozent"])
        }
    }
    test("TurnOver Settings: leaving and reentering a slider resets duplicate tracking") {
        withTurnOverSettings { rig in
            rig.update(75, "75 percent"); rig.notify(3)
            rig.object.event_loseFocus()
            rig.spoken = []; rig.notify(3)
            expect(rig.spoken, ["75 percent"], "losing focus retires the remembered value")
            rig.spoken = []; rig.object.event_gainFocus()
            check(!rig.spoken.isEmpty, "focus still reads the control")
            rig.spoken = []; rig.notify(3)
            expect(rig.spoken, ["75 percent"], "gaining focus starts a new value-change sequence")
        }
    }
    test("TurnOver Settings: an unfocused slider event does not speak or consume its next change") {
        withTurnOverSettings { rig in
            API.setFocusObject(nil, ancestors: [])
            rig.update(75, "75 percent"); rig.notify(3)
            expect(rig.spoken, [])
            API.setFocusObject(rig.object, ancestors: []); rig.notify(3)
            expect(rig.spoken, ["75 percent"])
        }
    }
    test("TurnOver Settings: two sliders can announce the same value") {
        withTurnOverSettings { rig in
            rig.update(75, "75 percent"); rig.notify(3)
            let other = type(of: rig.object).init(element: AXReplay.element(2))
            API.setFocusObject(other, ancestors: [])
            for _ in 0..<3 { other.event_valueChange() }
            expect(rig.spoken, ["75 percent", "75 percent"])
        }
    }
    test("TurnOver Settings: a missing value read does not suppress the next valid report") {
        withTurnOverSettings { rig in
            rig.update(75, "75 percent"); rig.notify(3)
            rig.update(nil, nil); rig.notify()
            rig.update(75, "75 percent"); rig.notify(3)
            expect(rig.spoken, ["75 percent", "75 percent"])
        }
    }
    test("TurnOver Settings: non-slider value changes keep their normal behavior") {
        withTurnOverSettings(role: "AXTextField") { rig in
            rig.update(75, nil); rig.notify(3)
            expect(rig.spoken, ["75", "75", "75"])
        }
    }
}
