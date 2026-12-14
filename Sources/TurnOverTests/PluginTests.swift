// SPDX-License-Identifier: GPL-3.0-or-later
// Every plugin TurnOver carries is tested in its build (docs/PLUGIN-TOOLKIT-PLAN.md, item 5): a change to TurnOver that
// breaks one is caught before it ships. Tests/Plugins/* (and Resources/plugins/* when there are built-in ones).
import Foundation
import TurnOverCore
import PluginTestKit
import CryptoKit

func pluginTests() {
    test("plugin match: the role word \"text\" means static text, as an item's role says") {
        check(ElementMatcher.roleMatches("text", "AXStaticText"), "text matches a static text")
        check(ElementMatcher.roleMatches("staticText", "AXStaticText"), "staticText matches it")
        check(!ElementMatcher.roleMatches("text", "AXTextField"), "text does not match a text field")
        check(ElementMatcher.roleMatches("textField", "AXTextField"), "textField still matches a text field")
        check(!ElementMatcher.roleMatches("text", "AXButton"), "or a button")
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for dir in ["Tests/Plugins", "Resources/plugins"] {
        for folder in PluginTestRunner.folders(under: root.appendingPathComponent(dir)) {
            test("plugin \(folder.lastPathComponent): its own tests") {
                let r = PluginTestRunner.run(folder: folder)
                for l in r.lines where l.hasPrefix("FAIL") { print("   " + l) }
                expect(r.failed, 0)
                expect(r.passed > 0, true)
            }
        }
    }
}

/// The plugin library's list (stage 2): only a signed, current, not-older list is taken.
func pluginLibraryTests() {
    // Claim both groups before touching the shared sequence preference. A
    // catalogue worker writing 81 would make the library reject its valid 5.
    guard Harness.runsHere(#fileID) else { return }
    pluginCatalogueTests()

    test("keyboard library: browse both signed maps, confirm one, keep the original and reject modified copies") {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("plugins")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var installed = [LoadedPlugin]()
        @MainActor func list() -> [MenuItem] {
            PluginLibrary.keyboardItems(in: sources, installed: installed) { plugin in
                do {
                    let folder = try PluginLibrary.installBundled(plugin, in: root)
                    installed.append(ProfileStore.load(folder: folder))
                } catch { Harness.fail("keyboard installation failed \(error)") }
            }
        }
        let library = list()
        expect(library.map(\.title), ["NVDA Keys", "JAWS Keys"])
        guard library.count == 2, case .submenu(let open) = library[1].kind,
              let choice = open().first, case .action(let confirm) = choice.kind else {
            return Harness.fail("the install command is missing")
        }
        expect(choice.title, "Install JAWS Keys")
        check(!FileManager.default.fileExists(atPath: root.path), "browsing and opening details leave the keyboard alone")
        confirm()
        guard let plugin = installed.first else { return Harness.fail("the plugin failed to load") }
        expect(try FileManager.default.contentsOfDirectory(atPath: root.path), ["jaws-keys"])
        expect(list().map(\.title), ["NVDA Keys", "JAWS Keys, installed"])
        let map = plugin.folder.appendingPathComponent("keymap.json")
        let original = try Data(contentsOf: map)
        expect(StyleKeymap.parse(original), StyleKeymap.keys(for: .jaws))
        expect(StyleKeymap.parse(original, section: "duringSayAll"), StyleKeymap.sayAllKeys(for: .jaws))
        expect(StyleKeymap.nvdaChords.count, 61)
        check(StyleKeymap.nvdaChords.contains { $0 == ("f7", VoiceOverKeyPolicy.rotorKey, 1) }, "NVDA F7 opens the rotor")
        try Data("{}".utf8).write(to: map)
        check(!PluginLibrary.matchesBundledPlugin(plugin, in: sources), "a receipt cannot enable a changed map")
        expect(list()[1].title, "JAWS Keys, name already in use")
        let from = ProfileStore.load(folder: sources.appendingPathComponent("jaws-keys"))
        do {
            try PluginLibrary.installBundled(from, in: root)
            Harness.fail("a competing installation overwrote the modified plugin")
        } catch { expect(try Data(contentsOf: map), Data("{}".utf8)) }
        try original.write(to: map)
        check(PluginLibrary.matchesBundledPlugin(plugin, in: sources), "the original files match the receipt")
        try FileManager.default.removeItem(at: plugin.folder.appendingPathComponent(".library.json"))
        check(!PluginLibrary.matchesBundledPlugin(plugin, in: sources), "a copied folder grants no overlay")
    }
    let key = Curve25519.Signing.PrivateKey()
    let pub = key.publicKey.rawRepresentation.base64EncodedString()
    let iso = ISO8601DateFormatter()
    func list(_ seq: Int, expires: Date = Date().addingTimeInterval(86400)) -> Data {
        Data("""
        {"format":1,"sequence":\(seq),"expires":"\(iso.string(from: expires))","withdrawn":["bad-one"],
         "plugins":[{"id":"x","version":"1.0","file":"x-1.0.zip","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size":1,"level":"Community","name":"X","author":"tester","apps":["test.x"],"abilities":["read"],"summary":"Read","privacy":"On device"}]}
        """.utf8)
    }
    func sig(_ d: Data) -> Data { Data(try! key.signature(for: d).base64EncodedString().utf8) }
    UserDefaults.standard.removeObject(forKey: PluginLibrary.sequenceKey)
    defer { UserDefaults.standard.removeObject(forKey: PluginLibrary.sequenceKey) }

    test("library: failed copies and receipt checks keep the old plugin loadable") {
        let manifest = #"{"id":"sample","name":"Sample","version":"2","apps":["com.example.sample"],"kind":"profile","formatVersion":1}"#
        let source = scriptTempPlugin(["manifest.json": manifest, "profile.json": "{}"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("sample")
        let manifestURL = destination.appendingPathComponent("manifest.json")
        let previous = manifest.replacingOccurrences(of: #""version":"2""#, with: #""version":"1""#)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try previous.write(to: manifestURL, atomically: true, encoding: .utf8)
        try "{}".write(to: destination.appendingPathComponent("profile.json"), atomically: true, encoding: .utf8)
        let receipt = ".library.json"
        try "1".write(to: destination.appendingPathComponent(receipt), atomically: true, encoding: .utf8)
        let plugin = ProfileStore.load(folder: source)
        @MainActor func verifyOld() throws {
            expect(ProfileStore.load(folder: destination).manifest?.version, "1")
            expect(try String(contentsOf: destination.appendingPathComponent(receipt), encoding: .utf8), "1")
        }
        func addReceipt(_ folder: URL) throws {
            try "2".write(to: folder.appendingPathComponent(receipt), atomically: true, encoding: .utf8)
        }
        do {
            _ = try PluginChecker.install(plugin, in: root, copy: { _, _ in throw CocoaError(.fileWriteUnknown) })
            Harness.fail("copy failure was accepted")
        } catch { try verifyOld() }
        do {
            _ = try PluginChecker.install(plugin, in: root, addReceipt: { _ in throw CocoaError(.fileWriteUnknown) })
            Harness.fail("receipt write failure was accepted")
        } catch { try verifyOld() }
        do {
            _ = try PluginChecker.install(plugin, in: root, addReceipt: addReceipt, verifyReceipt: { folder in
                if folder.lastPathComponent == "sample" { throw CocoaError(.fileReadCorruptFile) }
            })
            Harness.fail("live receipt verification failure was accepted")
        } catch { try verifyOld() }
        _ = try PluginChecker.install(plugin, in: root, addReceipt: addReceipt)
        expect(ProfileStore.load(folder: destination).manifest?.version, "2")
        expect(try String(contentsOf: destination.appendingPathComponent(receipt), encoding: .utf8), "2")
    }
    test("library: a signed, current list is taken") {
        let d = list(5)
        guard case .success(let i) = PluginLibrary.verify(d, signature: sig(d), key: pub) else { return Harness.fail("refused") }
        expect(i.plugins.first?.id, "x"); expect(i.withdrawn, ["bad-one"])
        expect(UserDefaults.standard.integer(forKey: PluginLibrary.sequenceKey), 5, "sequence recorded")
    }
    test("library: an altered list is refused") {
        let d = list(6), altered = Data(String(decoding: d, as: UTF8.self).replacingOccurrences(of: "Community", with: "Official").utf8)
        if case .success = PluginLibrary.verify(altered, signature: sig(d), key: pub) { Harness.fail("taken") }
    }
    test("library: another key's signature is refused") {
        let d = list(6), other = Curve25519.Signing.PrivateKey()
        if case .success = PluginLibrary.verify(d, signature: Data(try! other.signature(for: d).base64EncodedString().utf8), key: pub) { Harness.fail("taken") }
        if case .success = PluginLibrary.verify(d, signature: nil, key: pub) { Harness.fail("taken with no signature") }
    }
    test("library: an older list is refused") {
        let d = list(4)
        if case .success = PluginLibrary.verify(d, signature: sig(d), key: pub) { Harness.fail("taken") }
    }
    test("library: an expired list is refused") {
        let d = list(7, expires: Date().addingTimeInterval(-60))
        if case .success = PluginLibrary.verify(d, signature: sig(d), key: pub) { Harness.fail("taken") }
    }
    test("library: the built-in key is TurnOver's library key") {
        expect(PluginLibrary.publicKey, "glpzeHM7UV1IAwoisZ0SbNLDV5oPWRgJDogDgIZs74w=")
    }
}

/// The code review's refusals (13 Oct): menus and keys that reach outside the app, checked at load; levels; the
/// one-file signed list.
func pluginPolicyTests() {
    let fm = FileManager.default
    func plugin(keys: String, labels: String = "[]") -> LoadedPlugin {
        let dir = fm.temporaryDirectory.appendingPathComponent("turnover-policy-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try? #"{"id":"policy-test","name":"Policy test","version":"1","apps":["com.example.app"],"kind":"profile","formatVersion":1}"#
            .write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try? "{\"keys\": \(keys), \"labels\": \(labels)}".write(to: dir.appendingPathComponent("profile.json"), atomically: true, encoding: .utf8)
        return ProfileStore.load(folder: dir)
    }
    func menu(_ path: String) -> String { #"[{"key":"turnover+shift+m","description":"x","action":"menu","menu":\#(path)}]"# }
    func sends(_ k: String) -> String { #"[{"key":"turnover+shift+k","description":"x","action":"keys","keys":"\#(k)"}]"# }
    func refused(_ p: LoadedPlugin) -> Bool { p.manifest == nil && (p.error ?? "").hasPrefix("refused") }

    test("plugin maker: a refused key and failed reload preserve the previous profile") {
        let profileFolder = scriptTempPlugin([
            "manifest.json": #"{"id":"my-sample","name":"Sample","version":"1","apps":["com.example.sample"],"kind":"profile","formatVersion":1}"#,
            "profile.json": #"{"labels":[{"match":{"identifier":"sample"},"name":"Previous"}]}"#,
        ])
        defer { try? fm.removeItem(at: profileFolder) }
        let profileURL = profileFolder.appendingPathComponent("profile.json")
        let initial = try Data(contentsOf: profileURL)
        guard let (manifest, profile) = try PluginMaker.existing(at: profileFolder) else { return Harness.fail("fixture is missing") }
        var invalid = profile
        invalid.keys = try JSONDecoder().decode([KeyRule].self, from: Data(#"[{"key":"shift+j","description":"Sample","action":"say","say":"sample"}]"#.utf8))
        do {
            try PluginMaker.save(manifest, invalid, at: profileFolder) { ProfileStore.load(folder: $0) }
            Harness.fail("a typing key with Shift was accepted")
        } catch { expect(try Data(contentsOf: profileURL), initial) }
        do {
            try PluginMaker.save(manifest, profile, at: profileFolder) { _ in nil }
            Harness.fail("saving succeeded without reload confirmation")
        } catch { expect(try Data(contentsOf: profileURL), initial) }
        try PluginMaker.save(manifest, profile, at: profileFolder) { ProfileStore.load(folder: $0) }
        expect(try PluginMaker.existing(at: profileFolder)?.1.labels?.first?.name, "Previous")
    }
    test("policy: menus that reach the Mac are refused at load") {
        check(refused(plugin(keys: menu(#"["*", "Lock Screen"]"#))), "a pattern for the first menu")
        check(refused(plugin(keys: menu(#"["Edit", "Paste"]"#))), "Paste by menu")
        check(refused(plugin(keys: menu(#"["Edit", "*aste"]"#))), "Paste by pattern")
        check(refused(plugin(keys: menu(#"["File", "Log Out Example User…"]"#))), "Log Out with a name")
        check(refused(plugin(keys: menu(#"["Apple", "Restart…"]"#))), "the Apple menu")
        check(!refused(plugin(keys: menu(#"["Controls", "Sleep Timer"]"#))), "Sleep Timer is the app's own")
        check(!refused(plugin(keys: menu(#"["File", "Save"]"#))), "File, Save is fine")
    }
    test("policy: keys that reach the Mac are refused by shape") {
        for k in ["command+f5", "command+option+shift+q", "control+3", "control+leftArrow", "command+control+f", "command+shift+4", "f11", "command+v"] {
            check(refused(plugin(keys: sends(k))), "\(k) should be refused")
        }
        for k in ["command+s", "command+shift+n", "f5", "option+downArrow"] {
            check(!refused(plugin(keys: sends(k))), "\(k) should be allowed")
        }
    }
    test("policy: TurnOver's essential keys are refused at load") {
        check(refused(plugin(keys: #"[{"key":"command+control+,","description":"x","action":"say","say":"hi"}]"#)), "the layer key")
    }
    test("policy: Verified may rename; Community may not") {
        let p = plugin(keys: "[]", labels: #"[{"match":{"role":"AXButton","identifier":"save"},"name":"Save"}]"#)
        check(PluginPolicy.check(p).libraryOnly.contains { $0.contains("rename") }, "Community")
        check(!PluginPolicy.check(p, level: .verified).libraryOnly.contains { $0.contains("rename") }, "Verified")
    }
    test("library: the one-file signed list") {
        UserDefaults.standard.removeObject(forKey: PluginLibrary.sequenceKey)
        defer { UserDefaults.standard.removeObject(forKey: PluginLibrary.sequenceKey) }
        let key = Curve25519.Signing.PrivateKey(), pub = key.publicKey.rawRepresentation.base64EncodedString()
        let exp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let payload = Data(#"{"format":1,"sequence":3,"expires":"\#(exp)","plugins":[],"withdrawn":[]}"#.utf8)
        func envelope(_ p: Data, _ sig: Data) -> Data {
            try! JSONSerialization.data(withJSONObject: ["payload": p.base64EncodedString(), "signature": sig.base64EncodedString()])
        }
        let sig = try! key.signature(for: payload)
        if case .failure(let e) = PluginLibrary.verifySigned(envelope(payload, sig), key: pub) { Harness.fail("refused: \(e)") }
        let other = Data(#"{"format":1,"sequence":9,"expires":"\#(exp)","plugins":[],"withdrawn":[]}"#.utf8)
        if case .success = PluginLibrary.verifySigned(envelope(other, sig), key: pub) { Harness.fail("a list with another's signature was taken") }
        let newer = Data(#"{"format":2,"sequence":9,"expires":"\#(exp)","plugins":[],"withdrawn":[]}"#.utf8)
        if case .success = PluginLibrary.verifySigned(envelope(newer, try! key.signature(for: newer)), key: pub) { Harness.fail("format 2 taken") }
    }
}
