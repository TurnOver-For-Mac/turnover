// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

extension PluginLibrary {
    // The signed catalogue can name files under two fixed locations. It cannot
    // supply a URL or turn a community profile into an executable download.
    nonisolated static func valid(_ index: Index) -> Bool {
        func identifier(_ id: String) -> Bool {
            id.range(of: #"\A[a-z0-9][a-z0-9-]{0,63}\z"#, options: .regularExpression) != nil &&
                KeyboardStylePlugin(rawValue: id) == nil
        }
        let ids = index.withdrawn + index.plugins.map(\.id)
        guard index.sequence > 0, Set(ids).count == ids.count, ids.allSatisfy(identifier) else { return false }
        return index.plugins.allSatisfy { entry in
            guard entry.version.utf8.count <= 64,
                  entry.version.range(of: #"\A[0-9]+(?:\.[0-9]+)+\z"#, options: .regularExpression) != nil,
                  entry.file == "\(entry.id)-\(entry.version).zip",
                  entry.sha256.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil,
                  entry.size > 0, PluginPolicy.Level(rawValue: entry.level) != nil,
                  !entry.name.isEmpty, entry.author?.isEmpty == false, entry.summary?.isEmpty == false,
                  entry.privacy?.isEmpty == false, entry.sites?.isEmpty != false else { return false }
            if entry.id == NaturalVoices.id { return NaturalVoices.accepts(entry) }
            return entry.kind == nil && entry.size <= 4 * 1024 * 1024 && entry.apps?.isEmpty == false &&
                entry.abilities != nil
        }
    }

    /// The folder has to be exactly the one we installed. A renamed folder,
    /// extra file or hand edit is a personal copy and stays under the user's control.
    nonisolated static func profileHash(_ folder: URL, installed: Bool) -> String? {
        var names = ["manifest.json", "profile.json"]
        if installed { names.append(receiptName) }
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              Set(contents) == Set(names) else { return nil }
        var files: [(name: String, data: Data)] = []
        for name in names {
            let url = folder.appendingPathComponent(name)
            guard let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  attrs.isRegularFile == true, attrs.isSymbolicLink == false else { return nil }
            if name == receiptName { continue }
            guard let bytes = PluginFormat.readPluginFile(url), bytes.count <= PluginFormat.fileBytes else { return nil }
            files.append((name, bytes))
        }
        return ScriptTrust.hex(ScriptTrust.digest(files: files))
    }

    package static func managedReceipt(_ plugin: LoadedPlugin, in root: URL = ProfileStore.folder) -> Receipt? {
        guard let m = plugin.manifest, KeyboardStylePlugin(rawValue: m.id) == nil, m.id != NaturalVoices.id,
              plugin.folder.standardizedFileURL.path == root.appendingPathComponent(m.id).standardizedFileURL.path,
              let hash = profileHash(plugin.folder, installed: true), let saved = receipt(plugin.folder),
              saved.id == m.id, saved.version == m.version, saved.filesHash == hash else { return nil }
        return saved
    }

    package static func validateProfile(_ plugin: LoadedPlugin, entry: Entry) throws {
        guard let m = plugin.manifest, entry.id != NaturalVoices.id, entry.kind == nil,
              m.id == entry.id, m.version == entry.version, m.name == entry.name,
              m.script == nil, m.commands == nil, m.options == nil, m.provides == nil,
              (m.formatVersion ?? 1) == 1, (m.kind ?? "profile") == "profile",
              m.apps == entry.apps, (m.abilities ?? []) == entry.abilities, m.summary == entry.summary,
              m.privacy == entry.privacy, m.description == entry.description,
              let level = PluginPolicy.Level(rawValue: entry.level),
              PluginListing.check(plugin, others: [], level: level).problems == 0 else {
            throw failure(plugin.error ?? "the profile does not match its signed listing")
        }
    }

    /// The download can outlive its progress menu while consent is being asked.
    /// Releasing the menu also releases it when the person presses Escape.
    nonisolated package final class Download: Sendable {
        let folder: URL, tmp: URL
        let filesHash: String?
        init(_ unpacked: (folder: URL, tmp: URL), filesHash: String? = nil) {
            folder = unpacked.folder
            tmp = unpacked.tmp
            self.filesHash = filesHash
        }
        deinit { try? FileManager.default.removeItem(at: tmp) }
    }

    @discardableResult
    package static func installProfile(_ plugin: LoadedPlugin, entry e: Entry, hash: String,
                                       replacing old: Receipt?, in root: URL) throws -> URL {
        try validateProfile(plugin, entry: e)
        let saved = Receipt(id: e.id, version: e.version, sha256: e.sha256, level: e.level,
                            installed: ISO8601DateFormatter().string(from: Date()), author: e.author, filesHash: hash)
        return try PluginChecker.install(plugin, in: root, addReceipt: { folder in
            try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent(receiptName), options: .atomic)
        }, verifyReceipt: { folder in
            guard receipt(folder) == saved, profileHash(folder, installed: true) == hash else {
                throw failure("the installed plugin could not be verified")
            }
        }, checkDestination: { destination in
            if old == nil && destination == nil { return }
            guard let old, let destination, old.id == e.id, old.author == e.author,
                  PluginFormat.compare(e.version, old.version) == .orderedDescending,
                  managedReceipt(ProfileStore.load(folder: destination), in: root) == old else {
                throw failure("the existing plugin was left in place. Reopen the library to review it")
            }
        })
    }
}
