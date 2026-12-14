// SPDX-License-Identifier: GPL-3.0-or-later
// The plugin library (the plugin design notes decisions 5 and 6, plugin stage 2; 13 Oct 2026): a signed list of plugins on
// TurnOver's updates site, browsed in the TurnOver menu, each installed after its consent summary is read out.
//
// Trust, in order: the list's signature (the library's own key, not the updates key), carried in
// the same file as the list so a half-updated site can't pair a new list with an old signature; its format; its
// sequence number, never lower than the last one seen (an old list can't be served in place of a newer one); its
// expiry (7 days; a list out of date is refused); each plugin's size (capped while it downloads) and SHA-256; regular
// files only in the zip; then the plugin's own checks (PluginPolicy, PluginChecker) as for any install. The author
// said is the one the list vouches for, never what a plugin claims.
//
// Only plugins installed from the library carry a receipt (.library.json), and only they are updated or withdrawn by
// it: a person's own plugin that happens to share an id is never replaced or moved (code review, 13 Oct). A withdrawn
// plugin is moved aside within a day, dated, never deleted.
//
// The network and the unpacking run off the main thread; what touches TurnOver's state runs on it.
import Foundation
import AppKit
import CryptoKit

public enum PluginLibrary {
    nonisolated public static let publicKey = "glpzeHM7UV1IAwoisZ0SbNLDV5oPWRgJDogDgIZs74w="
    /// The library's folder; the "pluginLibraryURL" default points it elsewhere for testing (a file:// folder works).
    /// Still signature-checked, but it cuts this Mac off from the real withdrawals, so it is logged at start.
    /// Honoured only in a developer's build (Edition.isDevBuild): another program could otherwise point the library at
    /// an old signed list and hold back a withdrawal (a code review on 20 Oct 2026).
    nonisolated static let testingURL = Edition.isDevBuild ? UserDefaults.standard.string(forKey: "pluginLibraryURL") : nil
    // A developer preview has its own sequence and verification key, both strictly
    // confined to files in that copy of the app. Network requests always use publicKey.
    nonisolated static let previewKey = Edition.isDevBuild ? Bundle.main.object(forInfoDictionaryKey: "TOPluginPreviewKey") as? String : nil
    nonisolated static let base: URL = {
        if previewKey != nil { return Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/plugin-preview", isDirectory: true) }
        return testingURL.flatMap { URL(string: $0.hasSuffix("/") ? $0 : $0 + "/") }
            ?? URL(string: "https://doll-eye.github.io/turnover-updates/plugins/")!
    }()
    nonisolated static let receiptName = ".library.json"
    /// The last sequence seen, per library address: a test list under "pluginLibraryURL" with a high number locked
    /// the Mac out of the real library (a code review, 14 Oct 2026).
    nonisolated public static var sequenceKey: String { "pluginIndexSequence:" + (previewKey ?? base.absoluteString) }
    nonisolated private static let sequenceLock = NSLock()

    nonisolated public struct Entry: Decodable, Equatable, Sendable {
        public let id: String, version: String, file: String, sha256: String, size: Int, level: String
        public let name: String, summary: String?, author: String?, privacy: String?, apps: [String]?, sites: [String]?, abilities: [String]?
        public let description: String?, kind: String?
    }
    nonisolated public struct Index: Decodable, Sendable { public let format: Int, sequence: Int, expires: String, plugins: [Entry], withdrawn: [String] }
    nonisolated struct Signed: Decodable { let payload: String; let signature: String }
    nonisolated package struct Receipt: Codable, Equatable { let id: String; let version: String; let sha256: String; let level: String; let installed: String
        /// The library's author, not the manifest's claim (the installed list said "by" the manifest's author where the library said TurnOver-For-Mac, 14 Oct 2026). Missing in older receipts.
        var author: String? = nil
        // A local edit makes the copy independent of future library updates.
        var filesHash: String? = nil
    }

    private static var lastFetch = Date.distantPast
    private static var started = false
    private static var latest: Index?

    nonisolated static func failure(_ s: String) -> Error { NSError(domain: "TurnOver", code: 10, userInfo: [NSLocalizedDescriptionKey: s]) }

    /// One session for the library, with timeouts (a stalled site never holds a fetch open for long).
    nonisolated private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15; c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()

    // MARK: Checking the list

    /// The list's checks, in order: signature, readable, format, sequence, expiry. Records the sequence when it passes.
    nonisolated public static func verify(_ data: Data, signature sigData: Data?, key: String = publicKey, now: Date = Date()) -> Result<Index, Error> {
        guard let sigText = sigData.flatMap({ String(data: $0, encoding: .utf8) })?.trimmingCharacters(in: .whitespacesAndNewlines),
              let sig = Data(base64Encoded: sigText), let pk = Data(base64Encoded: key),
              let k = try? Curve25519.Signing.PublicKey(rawRepresentation: pk), k.isValidSignature(sig, for: data)
        else { return .failure(failure("the library's list isn't signed by TurnOver; it was refused")) }
        guard let index = try? JSONDecoder().decode(Index.self, from: data) else { return .failure(failure("the library's list can't be read")) }
        guard index.format == 1 else { return .failure(failure("the library's list is a newer kind; update TurnOver to use it")) }
        guard valid(index) else { return .failure(failure("the plugin list contains an invalid or conflicting entry")) }
        guard let exp = ISO8601DateFormatter().date(from: index.expires), exp > now else { return .failure(failure("the library's list is out of date")) }
        sequenceLock.lock()
        defer { sequenceLock.unlock() }
        let lastSeen = UserDefaults.standard.integer(forKey: sequenceKey)
        guard index.sequence >= lastSeen else {
            return .failure(failure("the library's list (number \(index.sequence)) is older than the last one seen (\(lastSeen)); it was refused"))
        }
        UserDefaults.standard.set(index.sequence, forKey: sequenceKey)
        return .success(index)
    }

    /// index.signed.json: the list and its signature together.
    nonisolated public static func verifySigned(_ envelope: Data, key: String = publicKey, now: Date = Date()) -> Result<Index, Error> {
        guard let s = try? JSONDecoder().decode(Signed.self, from: envelope), let payload = Data(base64Encoded: s.payload) else {
            return .failure(failure("the library's list can't be read"))
        }
        return verify(payload, signature: Data(s.signature.utf8), key: key, now: now)
    }

    /// Fetches with a size cap: past `limit` bytes it stops (a plugin's size comes from the signed list). Only a 200
    /// counts: a missing page is "can't be reached", not "isn't signed".
    nonisolated static func fetch(_ url: URL, limit: Int) async throws -> Data {
        if url.isFileURL {
            guard let d = PluginFormat.readBounded(url, limit: limit), d.count <= limit else { throw failure("the plugin file could not be read or was too large") }
            return d
        }
        let (bytes, response) = try await session.bytes(from: url)
        if let h = response as? HTTPURLResponse, h.statusCode != 200 { throw failure("the library answered \(h.statusCode)") }
        var data = Data()
        for try await b in bytes {
            data.append(b)
            if data.count > limit { throw failure("it is larger than the library's list says") }
        }
        return data
    }

    /// The list, fetched and checked; tried twice (a site mid-update, a moment's network).
    @concurrent static func fetchIndex() async -> Result<Index, Error> {
        var last: Error = failure("the library can't be reached")
        for attempt in 0..<(base.isFileURL ? 1 : 2) {
            do {
                if attempt > 0 { try await Task.sleep(nanoseconds: 2_000_000_000) }
                try Task.checkCancellation()
                let envelope = try await fetch(base.appendingPathComponent("index.signed.json"), limit: 2_000_000)
                try Task.checkCancellation()
                let checked = verifySigned(envelope, key: previewKey ?? publicKey)
                if case .failure(let e) = checked { last = e } else { return checked }
            } catch { last = error }
        }
        return .failure(last)
    }

    /// Fetch and check the list; `done` with the entries, or why not.
    public static func refresh(_ done: ((Result<[Entry], Error>) -> Void)? = nil) {
        Task { @MainActor in
            let result = await refreshedEntries()
            done?(result)
        }
    }

    private static func refreshedEntries() async -> Result<[Entry], Error> {
        let result = await fetchIndex()
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        switch result {
        case .failure(let e):
            lastFetch = Date().addingTimeInterval(-19 * 3600)
            Log.warning("plugin library: \(e.localizedDescription)")
            return .failure(e)
        case .success(let index):
            guard index.sequence >= UserDefaults.standard.integer(forKey: sequenceKey) else {
                return .failure(failure("the library changed while it was open"))
            }
            lastFetch = Date()
            latest = index
            withdraw(index.withdrawn)
            return .success(index.plugins)
        }
    }

    /// Once per run (Core.activate runs on every hand-back from VoiceOver; each used to add a timer): a check a minute
    /// after start, then hourly, fetching at most daily, and only with plugins installed.
    public static func startDailyChecks() {
        guard !started, previewKey == nil else { return }
        started = true
        if let o = testingURL { Log.warning("plugin library: using \(o) instead of TurnOver's (testing)") }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { _ in MainActor.assumeIsolated { dailyCheck() } }
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { dailyCheck() } }
    }

    static func dailyCheck() {
        guard Edition.includesPlugins, Date().timeIntervalSince(lastFetch) > 20 * 3600,
              ProfileStore.shared.plugins.contains(where: { managedReceipt($0) != nil })
        else { return }
        refresh(nil)
    }

    // MARK: Receipts and withdrawing

    static func receipt(_ folder: URL) -> Receipt? {
        PluginFormat.readBounded(folder.appendingPathComponent(receiptName), limit: 8192).flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
    }

    /// Library plugins on the withdrawn line are switched off: moved aside (dated, never deleted), and said.
    static func withdraw(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let fm = FileManager.default
        let aside = ProfileStore.folder.deletingLastPathComponent().appendingPathComponent("plugins-withdrawn", isDirectory: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var gone: [String] = []
        for p in ProfileStore.shared.plugins {
            guard let m = p.manifest, ids.contains(m.id), managedReceipt(p) != nil else { continue }
            try? fm.createDirectory(at: aside, withIntermediateDirectories: true)
            if (try? fm.moveItem(at: p.folder, to: aside.appendingPathComponent("\(m.id) \(stamp)"))) != nil { gone.append(m.name) }
        }
        guard !gone.isEmpty else { return }
        ProfileStore.shared.reload(force: true)
        Log.warning("plugin library: withdrawn and switched off: \(gone.joined(separator: ", "))")
        Speech.speakMessage(String(localized: "Withdrawn from the plugin library and switched off: \(gone.joined(separator: ", ")).", comment: "Plugins withdrawn: %@ lists them"))
    }

    // MARK: Optional keyboards shipped with the app

    package static var bundledFolder: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("optional-plugins", isDirectory: true)
    }

    // The signed core pins the same three files it was built from. A writable receipt alone
    // never grants a keyboard style, and no files are read on a keyboard event.
    private static func keyboardDigest(_ folder: URL) -> String? {
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return nil }
        var files: [(name: String, data: Data)] = []
        for name in ["manifest.json", "profile.json", "keymap.json"] {
            let file = folder.appendingPathComponent(name)
            guard let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  attributes.isRegularFile == true, attributes.isSymbolicLink == false,
                  let data = PluginFormat.readPluginFile(file) else { return nil }
            files.append((name, data))
        }
        return ScriptTrust.hex(ScriptTrust.digest(files: files))
    }

    package static func matchesBundledPlugin(_ plugin: LoadedPlugin, in library: URL? = bundledFolder) -> Bool {
        guard let library, let m = plugin.manifest, let digest = EmbeddedResources.keyboardDigests[m.id],
              let saved = receipt(plugin.folder), saved.level == PluginPolicy.Level.official.rawValue,
              saved.id == m.id, saved.version == m.version, saved.sha256 == digest,
              saved.author == m.author, !FileManager.default.fileExists(atPath: plugin.folder.appendingPathComponent(PluginFormat.scriptName).path)
        else { return false }
        return keyboardDigest(plugin.folder) == digest && keyboardDigest(library.appendingPathComponent(m.id)) == digest
    }

    @discardableResult
    package static func installBundled(_ plugin: LoadedPlugin, in root: URL) throws -> URL {
        guard let m = plugin.manifest, plugin.folder.lastPathComponent == m.id,
              let digest = EmbeddedResources.keyboardDigests[m.id], keyboardDigest(plugin.folder) == digest,
              PluginListing.check(plugin, others: [], level: .official).problems == 0,
              !PluginChecker.warnings(for: plugin).needsConfirmation else {
            throw failure(String(localized: "TurnOver could not verify this keyboard plugin."))
        }
        let library = plugin.folder.deletingLastPathComponent()
        let saved = Receipt(id: m.id, version: m.version, sha256: digest, level: PluginPolicy.Level.official.rawValue,
                            installed: ISO8601DateFormatter().string(from: Date()), author: m.author)
        return try PluginChecker.install(plugin, in: root, addReceipt: { folder in
            try FileManager.default.copyItem(at: plugin.folder.appendingPathComponent("keymap.json"),
                                             to: folder.appendingPathComponent("keymap.json"))
            try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent(receiptName), options: .atomic)
        }, verifyReceipt: { folder in
            guard receipt(folder) == saved, matchesBundledPlugin(ProfileStore.load(folder: folder), in: library) else {
                throw failure(String(localized: "The keyboard plugin copy could not be verified."))
            }
        })
    }

    /// Offer the signed app's optional plugins immediately, even offline.
    package static func keyboardItems(in library: URL?, installed: [LoadedPlugin],
                                      install: @escaping (LoadedPlugin) -> Void) -> [MenuItem] {
        guard let library else { return [] }
        return KeyboardStylePlugin.allCases.compactMap { style -> MenuItem? in
            let folder = library.appendingPathComponent(style.rawValue, isDirectory: true)
            guard let expected = EmbeddedResources.keyboardDigests[style.rawValue], keyboardDigest(folder) == expected else { return nil }
            let plugin = ProfileStore.load(folder: folder)
            guard let m = plugin.manifest, m.id == style.rawValue else { return nil }
            if let existing = installed.first(where: { $0.manifest?.id == m.id || $0.folder.lastPathComponent == m.id }) {
                guard matchesBundledPlugin(existing, in: library) else {
                    return MenuItem("\(m.name), name already in use", .action {
                        Speech.speakMessage(String(localized: "Review the existing plugin under Plugins. Your files have been left in place."))
                    })
                }
                return MenuItem("\(m.name), installed", .action { TurnOverMenu.shared.openInstalledPlugin(existing) })
            }
            return MenuItem(verbatim: m.name, .submenu {
                [
                    MenuItem("Install \(m.name)", .action { install(plugin) },
                             hint: "Your keys stay the same until you choose to use this plugin."),
                    MenuItem("About", .action { Speech.speakMessage([m.description, m.privacy].compactMap { $0 }.joined(separator: " ")) }),
                ]
            }, hint: m.summary)
        }
    }

    static func menuItems() -> [MenuItem] {
        let store = ProfileStore.shared
        var items = keyboardItems(in: bundledFolder, installed: store.plugins) { plugin in
            do {
                let folder = try installBundled(plugin, in: ProfileStore.folder)
                store.reload(force: true, quiet: true)
                guard let added = store.livePlugins.first(where: { $0.folder.standardizedFileURL.path == folder.standardizedFileURL.path }),
                      matchesBundledPlugin(added) else {
                    Speech.speakMessage(String(localized: "Installed. Restart TurnOver to use disabled plugins."))
                    return
                }
                TurnOverMenu.shared.openInstalledPlugin(added)
            } catch {
                Speech.speakMessage(String(localized: "Could not install: \(error.localizedDescription)", comment: "A plugin not installed: %@ is why"))
            }
        }
        items.append(MenuItem("Browse plugins", .asyncSubmenu(waiting: String(localized: "Loading plugins"), load: browse),
                              hint: "Find new plugins and updates. Downloads start only when you choose one."))
        return items
    }

    // MARK: The signed catalogue

    public static func open() {
        TurnOverMenu.shared.openList("Plugin library", items: menuItems())
    }

    private static func browse() async -> [MenuItem] {
        switch await refreshedEntries() {
        case .failure(let error):
            return [MenuItem("Could not load plugins. \(error.localizedDescription). Back to the plugin library", .select { open() },
                             hint: "Press Left Arrow to go back. Your installed plugins still work.")]
        case .success(let entries):
            if entries.isEmpty { return [MenuItem("No downloads available yet", .select { open() })] }
            ProfileStore.shared.reload(quiet: true)
            let rows = entries.map { e -> (priority: Int, item: MenuItem) in
                if e.id == NaturalVoices.id {
                    return (0, NaturalVoices.item(e) { start(e, replacing: nil, verifyOnly: $0) })
                }
                let local = (e.apps ?? []).contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
                let installed = ProfileStore.shared.plugins.filter { plugin in
                    [plugin.manifest?.id, plugin.folder.lastPathComponent].contains { $0?.lowercased() == e.id }
                }
                var priority = local ? 2 : 3
                var status = ""
                var previous: Receipt?
                if let plugin = installed.first {
                    guard installed.count == 1, let saved = managedReceipt(plugin), saved.author == e.author else {
                        return (4, MenuItem("\(e.name), local copy", .action {
                            Speech.speakMessage(String(localized: "Your own copy is in place. The library will leave it alone."))
                        }))
                    }
                    guard PluginFormat.compare(e.version, saved.version) == .orderedDescending else {
                        return (4, MenuItem("\(e.name), installed", .submenu { TurnOverMenu.installedPluginItems(plugin) }))
                    }
                    priority = 1
                    previous = saved
                    status = String(localized: "update available") + ", "
                }
                let title = "\(e.name), \(status)\(e.level). \(e.summary ?? "")"
                return (priority, MenuItem(verbatim: title, .submenu { details(e, replacing: previous) }))
            }
            return rows.sorted { ($0.priority, $0.item.title.lowercased()) < ($1.priority, $1.item.title.lowercased()) }.map(\.item)
        }
    }

    private static func details(_ e: Entry, replacing old: Receipt?) -> [MenuItem] {
        let title = old == nil ? String(localized: "Install \(e.name)") : String(localized: "Update \(e.name)")
        let abilities = (e.abilities ?? []).compactMap { PluginListing.abilities[$0] }.joined(separator: ", ")
        let about = ["\(e.name), \(e.version). \(e.level), \(e.author ?? "").", e.description, e.privacy]
            .compactMap { $0 }.joined(separator: " ")
        var items = [
            MenuItem(verbatim: title, .select { start(e, replacing: old) }, hint: e.privacy),
            MenuItem("About and instructions", .action { Speech.speakMessage(about) }),
        ]
        if !abilities.isEmpty {
            items.append(MenuItem("What it can do", .action {
                Speech.speakMessage(String(localized: "It can \(abilities). \(e.privacy ?? "")"))
            }))
        }
        return items
    }

    static func isCurrent(_ entry: Entry) -> Bool {
        guard let latest, latest.sequence == UserDefaults.standard.integer(forKey: sequenceKey),
              let expiration = ISO8601DateFormatter().date(from: latest.expires), expiration > Date() else { return false }
        return latest.plugins.contains(entry)
    }

    @concurrent
    private static func download(_ e: Entry) async throws -> Download {
        if e.id == NaturalVoices.id { return try await NaturalVoices.download(e) }
        let data = try await fetch(base.appendingPathComponent(e.file), limit: e.size)
        guard data.count == e.size, ScriptTrust.hex(Data(SHA256.hash(data: data))) == e.sha256 else {
            throw failure("the download did not match the library's list")
        }
        try Task.checkCancellation()
        let unpacked = try PluginArchive.unpack(data)
        guard let hash = profileHash(unpacked.folder, installed: false) else {
            try? FileManager.default.removeItem(at: unpacked.tmp)
            throw failure("expected just a manifest and profile")
        }
        return Download(unpacked, filesHash: hash)
    }

    private static func start(_ entry: Entry, replacing old: Receipt?, verifyOnly: Bool = false) {
        let menu = TurnOverMenu.shared
        menu.openList("Getting \(entry.name)", items: [MenuItem("Cancel download", .action {})])
        let generation = menu.listGeneration
        let transfer = Task { @MainActor in
            do {
                try Task.checkCancellation()
                guard isCurrent(entry) else { throw failure("the library changed. Please reopen it") }
                let result = try await download(entry)
                guard !Task.isCancelled, menu.isOpen, menu.listGeneration == generation else { return }
                guard isCurrent(entry) else { throw failure("the library changed. Please reopen it") }
                if entry.id == NaturalVoices.id {
                    NaturalVoices.offer(result, entry: entry, verifyOnly: verifyOnly)
                    return
                }
                let plugin = ProfileStore.load(folder: result.folder)
                try validateProfile(plugin, entry: entry)
                let installed = ProfileStore.shared.plugins.first { $0.manifest?.id == entry.id }
                guard installed.flatMap({ managedReceipt($0) }) == old, (installed == nil) == (old == nil) else {
                    throw failure("the existing plugin has changed. Your files have been left in place")
                }
                let warnings = PluginChecker.warnings(for: plugin)
                let more = Set(entry.abilities ?? []).subtracting(installed?.manifest?.abilities ?? [])
                let acts = !Set(entry.abilities ?? []).isSubset(of: ["read", "say"])
                let changed = old != nil && (!more.isEmpty || installed?.manifest?.apps != entry.apps || old?.level != entry.level)
                let proceed = { finish(plugin, entry, download: result, replacing: old) }
                guard acts || warnings.needsConfirmation || changed else {
                    menu.close()
                    proceed()
                    return
                }
                let scope = (entry.abilities ?? []).compactMap { PluginListing.abilities[$0] }.joined(separator: ", ")
                let why = [entry.name, scope, warnings.lines.joined(separator: ". "), entry.privacy ?? ""].joined(separator: ". ")
                menu.openList(verbatim: why, items: [
                    MenuItem("Cancel", .action {}),
                    MenuItem("Allow and install", .action { proceed() }),
                ])
            } catch {
                guard !Task.isCancelled, menu.isOpen, menu.listGeneration == generation else { return }
                menu.close()
                Speech.speakMessage(String(localized: "Could not install \(entry.name). \(error.localizedDescription)"))
            }
        }
        let previous = menu.onClose
        menu.onClose = { transfer.cancel(); previous?() }
    }

    private static func finish(_ plugin: LoadedPlugin, _ entry: Entry, download: Download, replacing old: Receipt?) {
        do {
            guard isCurrent(entry), let hash = download.filesHash else { throw failure("please reopen the plugin library") }
            _ = try withExtendedLifetime(download) {
                try installProfile(plugin, entry: entry, hash: hash, replacing: old, in: ProfileStore.folder)
            }
            ProfileStore.shared.reload(force: true, quiet: true)
            let status = old == nil ? String(localized: "\(entry.name) installed.") : String(localized: "\(entry.name) updated.")
            Speech.speakMessage(status + " " + (plugin.manifest?.description ?? ""))
        } catch {
            Speech.speakMessage(String(localized: "Could not install \(entry.name). \(error.localizedDescription)"))
        }
    }
}
