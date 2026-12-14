// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func keyboardStylePluginTests() {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("plugins")

    test("keyboard style plugins: each official install offers only its own style") {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-styles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore()
        let savedStyle = config.general.style
        let activeStyle = KeySettings.current.keyboardStyle
        @MainActor func isAvailable(_ style: KeyboardStylePlugin, in store: ProfileStore) -> Bool {
            style.isAvailable(in: root, livePlugins: store.livePlugins) {
                PluginLibrary.matchesBundledPlugin($0, in: sources)
            }
        }

        let nvdaSource = ProfileStore.load(folder: sources.appendingPathComponent("nvda-keys"))
        let nvda = try PluginLibrary.installBundled(nvdaSource, in: root)
        store.addTesting(ProfileStore.load(folder: nvda))
        check(isAvailable(.nvda, in: store), "the exact, receipted plugin can expose NVDA keys")
        check(!isAvailable(.jaws, in: store), "NVDA Keys cannot expose JAWS keys")

        let jawsSource = ProfileStore.load(folder: sources.appendingPathComponent("jaws-keys"))
        let jaws = try PluginLibrary.installBundled(jawsSource, in: root)
        let jawsStore = ProfileStore()
        jawsStore.addTesting(ProfileStore.load(folder: jaws))
        check(isAvailable(.jaws, in: jawsStore), "the exact, receipted plugin can expose JAWS keys")
        check(!isAvailable(.nvda, in: jawsStore), "JAWS Keys cannot expose NVDA keys")
        expect(config.general.style, savedStyle, "installing the plugins leaves the saved style alone")
        expect(KeySettings.current.keyboardStyle, activeStyle, "installing the plugins leaves the keyboard's active style alone")

        store.addTesting(ProfileStore.load(folder: jaws))
        try FileManager.default.removeItem(at: nvda)
        check(!isAvailable(.nvda, in: store), "the removed files are refused even before the watcher reloads")
        check(isAvailable(.jaws, in: store), "removing NVDA Keys leaves JAWS Keys available")
        store.setPluginsOff()
        check(!isAvailable(.jaws, in: store), "temporarily disabling every plugin disables style selection")
    }

    test("keyboard style plugins: profile rules and impersonation are refused at load") {
        let source = sources.appendingPathComponent("nvda-keys").appendingPathComponent("manifest.json")
        let original = try String(contentsOf: source, encoding: .utf8)
        let invalid: [[String: String]] = [
            ["manifest.json": original.replacingOccurrences(of: #""id": "nvda-keys""#, with: #""id": "impostor""#), "profile.json": "{}"],
            ["manifest.json": original.replacingOccurrences(of: #""provides": "nvda-keys""#, with: #""provides": "jaws-keys""#), "profile.json": "{}"],
            ["manifest.json": original.replacingOccurrences(of: #""abilities": []"#, with: #""abilities": ["keys"]"#), "profile.json": "{}"],
            ["manifest.json": original, "profile.json": #"{"labels":[{"match":{"role":"button"},"name":"Other"}]}"#],
            ["manifest.json": original, "profile.json": "{}", "main.js": "0"],
        ]
        for files in invalid {
            let folder = scriptTempPlugin(files)
            defer { try? FileManager.default.removeItem(at: folder) }
            let plugin = ProfileStore.load(folder: folder)
            check(plugin.error != nil, "a style plugin can only claim its own fixed overlay")
        }

        let loaded = ProfileStore.load(folder: source.deletingLastPathComponent())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-untrusted-style-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try PluginChecker.install(loaded, in: root)
            check(false, "local installation must not grant the official capability")
        } catch {
            check(!FileManager.default.fileExists(atPath: root.path), "the installer refused before making a destination")
        }
    }

    test("keyboard style plugins: a saved style and layout survive unavailable plugins and failed saves") {
        let original = config
        let originalHook = GlobalCommands.onKeyboardStyleChanged
        defer {
            config = original
            KeySettings.refresh()
            GlobalCommands.onKeyboardStyleChanged = originalHook
        }

        config = try JSONDecoder().decode(Config.self, from: Data(#"{"general":{"keyboardStyle":"windows","bosunKey":"insert"},"keyboard":{"layout":"desktop"}}"#.utf8))
        KeySettings.refresh()
        expect(Config().general.style, .voiceOver)
        expect(KeySettings.current.keyboardStyle, .nvda)
        expect(GlobalCommands.nextKeyboardStyle(after: .nvda, installed: []), .voiceOver, "a legacy style can always return to VoiceOver")
        expect(GlobalCommands.nextKeyboardStyle(after: .voiceOver, installed: []), nil)
        expect(GlobalCommands.nextKeyboardStyle(after: .voiceOver, installed: [.jaws]), .jaws)
        expect(GlobalCommands.nextKeyboardStyle(after: .nvda, installed: [.jaws, .nvda]), .jaws)

        var updates: [KeyboardStyle] = []
        GlobalCommands.onKeyboardStyleChanged = { updates.append(KeySettings.current.keyboardStyle) }
        check(!GlobalCommands.applyKeyboardStyle(.jaws, pluginAvailable: false) { _ in
            check(false, "an unavailable style must not be written")
            return true
        }, "an unavailable style cannot replace the legacy choice")
        check(!GlobalCommands.applyKeyboardStyle(.jaws, pluginAvailable: true) { _ in false }, "rejecting the write cancels the change")
        expect(KeySettings.current.keyboardStyle, .nvda)
        expect(updates, [])

        var saved: Data?
        let save: (Config) -> Bool = {
            saved = try? JSONEncoder().encode($0)
            return saved != nil
        }
        check(GlobalCommands.applyKeyboardStyle(.jaws, pluginAvailable: true, save: save), "JAWS keys can be selected explicitly")
        expect(KeySettings.current.keyboardStyle, .jaws)
        let persisted = try JSONDecoder().decode(Config.self, from: saved ?? Data())
        expect(persisted.general.style, .jaws)
        expect(persisted.keyboard.layout, "desktop")
        expect(persisted.general.turnOverKey, "insert")

        check(GlobalCommands.applyKeyboardStyle(.voiceOver, pluginAvailable: false, save: save), "VoiceOver recovery remains available after removing the plugin")
        expect(updates, [.jaws, .voiceOver], "the app follows each saved style")
        let recovered = try JSONDecoder().decode(Config.self, from: saved ?? Data())
        expect(recovered.general.style, .voiceOver)
        expect(KeySettings.current.desktopLayout, true)
        expect(KeySettings.current.insertIsTurnOver, true)
    }
}
