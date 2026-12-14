// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore
import CryptoKit

func pluginCatalogueTests() {
    let key = Curve25519.Signing.PrivateKey()
    let pub = key.publicKey.rawRepresentation.base64EncodedString()
    let fm = FileManager.default
    let manifest: [String: Any] = [
        "id": "example", "name": "Example", "version": "1.0", "author": "Author",
        "kind": "profile", "formatVersion": 1, "apps": ["com.example.app"],
        "summary": "Names a label", "description": "Names a label in Example.", "abilities": [String](),
        "privacy": "On this Mac", "contact": "https://example.org", "license": "MIT",
        "changes": [["version": "1.0", "notes": "Initial version"]]
    ]
    func entry(_ values: [String: Any]) -> [String: Any] {
        var v = values
        v.removeValue(forKey: "kind")
        v["author"] = "maintainer"
        v["level"] = "Official"
        v["file"] = "example-\(v["version"]!).zip"
        v["sha256"] = String(repeating: "a", count: 64)
        v["size"] = 100
        return v
    }
    func decoded(_ values: [String: Any]) throws -> PluginLibrary.Entry {
        try JSONDecoder().decode(PluginLibrary.Entry.self, from: JSONSerialization.data(withJSONObject: values))
    }
    func index(_ entries: [[String: Any]], withdraw: [String] = []) throws -> PluginLibrary.Index {
        let raw: [String: Any] = ["sequence": 81, "format": 1, "expires": "2090-01-02T00:00:00Z", "plugins": entries, "withdrawn": withdraw]
        let data = try JSONSerialization.data(withJSONObject: raw)
        let sig = try key.signature(for: data).base64EncodedString()
        return try PluginLibrary.verify(data, signature: Data(sig.utf8), key: pub).get()
    }
    func refuse(_ label: String, _ body: () throws -> Void) {
        do { try body(); Harness.fail("unexpectedly accepted \(label)") } catch {}
    }
    let defaults = UserDefaults.standard, saved = defaults.object(forKey: PluginLibrary.sequenceKey)
    defaults.removeObject(forKey: PluginLibrary.sequenceKey)
    defer { defaults.set(saved, forKey: PluginLibrary.sequenceKey) }

    test("catalogue: signed malformed records cannot advance the sequence or claim keyboard ids") {
        let good = entry(manifest)
        for change: [String: Any] in [
            ["file": "../example-1.0.zip"], ["level": "Self-selected"], ["size": 0], ["size": 4194305],
            ["sha256": "aa"], ["id": "nvda-keys", "file": "nvda-keys-1.0.zip"],
            ["id": "natural-voices", "file": "natural-voices-1.0.zip"], ["kind": "speechProvider"],
            ["version": "1/x", "file": "example-1/x.zip"]
        ] {
            refuse("invalid entry") { _ = try index([good.merging(change) { _, b in b }]) }
        }
        refuse("duplicate") { _ = try index([good, good]) }
        refuse("withdrawn") { _ = try index([good], withdraw: ["example"]) }
        refuse("reserved") { _ = try index([], withdraw: ["jaws-keys"]) }
        expect(defaults.integer(forKey: PluginLibrary.sequenceKey), 0)
        expect(try index([good]).plugins.count, 1)
    }
    test("catalogue: only the official VoiceOver provider can use the large download and fixed GitHub release") {
        var voice = entry(manifest)
        voice["id"] = "natural-voices"
        voice["name"] = "Natural Voices"
        voice["kind"] = "speechProvider"
        voice["size"] = 155_000_000
        voice["apps"] = [String]()
        voice["abilities"] = ["speech"]
        voice["author"] = "TurnOver-For-Mac"
        voice["file"] = "natural-voices-1.0.zip"
        let parsed = try index([voice])
        expect(NaturalVoices.releaseURL(parsed.plugins[0]).absoluteString,
               "https://github.com/TurnOver-For-Mac/turnover-plugins/releases/download/natural-voices-1.0/natural-voices-1.0.zip")
        for change: [String: Any] in [["level": "Verified"], ["author": "another"], ["kind": "profile"],
                                     ["apps": ["some.app"]], ["size": 268435457], ["file": "other.zip"]] {
            refuse("voice substitution") { _ = try index([voice.merging(change) { _, b in b }]) }
        }
    }

    test("catalogue: reviewed scope, private files, exact receipts, upgrades and rollback") {
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: work) }
        let root = work.appendingPathComponent("plugins"), folder = work.appendingPathComponent("source")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        @MainActor func fixture(_ version: String) throws -> (LoadedPlugin, PluginLibrary.Entry, String) {
            var m = manifest
            m["version"] = version
            m["changes"] = [["version": version, "notes": "Updated"]]
            let bytes = try JSONSerialization.data(withJSONObject: m)
            try bytes.write(to: folder.appendingPathComponent("manifest.json"))
            let profile = Data("{}".utf8)
            try profile.write(to: folder.appendingPathComponent("profile.json"))
            let digest = ScriptTrust.hex(ScriptTrust.digest(files: [("manifest.json", bytes), ("profile.json", profile)]))
            return (ProfileStore.load(folder: folder), try decoded(entry(m)), digest)
        }
        let (one, e1, hash1) = try fixture("1.0")
        var wrong = entry(manifest)
        wrong["apps"] = ["com.example.another"]
        refuse("changed app") { try PluginLibrary.validateProfile(one, entry: decoded(wrong)) }
        let dest = try PluginLibrary.installProfile(one, entry: e1, hash: hash1, replacing: nil, in: root)
        @MainActor func receipt() -> PluginLibrary.Receipt? { PluginLibrary.managedReceipt(ProfileStore.load(folder: dest), in: root) }
        guard let old = receipt() else { return Harness.fail("missing receipt") }
        refuse("overwrite") { try PluginLibrary.installProfile(one, entry: e1, hash: hash1, replacing: nil, in: root) }
        refuse("same version") { try PluginLibrary.installProfile(one, entry: e1, hash: hash1, replacing: old, in: root) }
        let (two, e2, hash2) = try fixture("2.0")
        let local = dest.appendingPathComponent("profile.json")
        try Data("{ }".utf8).write(to: local)
        check(receipt() == nil, "a local edit releases the receipt")
        refuse("local edits") { try PluginLibrary.installProfile(two, entry: e2, hash: hash2, replacing: old, in: root) }
        expect(try Data(contentsOf: local), Data("{ }".utf8))
        try Data("{}".utf8).write(to: local)
        refuse("copied data changed") { try PluginLibrary.installProfile(two, entry: e2, hash: "invalid", replacing: old, in: root) }
        expect(receipt(), old)
        try PluginLibrary.installProfile(two, entry: e2, hash: hash2, replacing: old, in: root)
        expect(ProfileStore.load(folder: dest).manifest?.version, "2.0")
        guard let current = receipt() else { return Harness.fail("missing update receipt") }
        let (earlier, e0, hash0) = try fixture("1.0")
        refuse("downgrade") { try PluginLibrary.installProfile(earlier, entry: e0, hash: hash0, replacing: current, in: root) }
        try fm.removeItem(at: dest.appendingPathComponent(".library.json"))
        refuse("manual copy") { try PluginLibrary.installProfile(earlier, entry: e0, hash: hash0, replacing: nil, in: root) }
        expect(ProfileStore.load(folder: dest).manifest?.version, "2.0")
    }
}
