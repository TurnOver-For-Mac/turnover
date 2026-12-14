// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import CryptoKit
import Security

/// A single companion app containing a macOS speech provider. This is separate
/// from profile plugins. They never acquire permission to launch an executable.
package enum NaturalVoices {
    nonisolated static let id = "natural-voices"
    nonisolated static let appName = "TurnOver Phonon Voice Trial.app"
    nonisolated static let bundleID = "com.turnover.phonon.trial"
    nonisolated static var installedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent(appName, isDirectory: true)
    }

    nonisolated static func accepts(_ e: PluginLibrary.Entry) -> Bool {
        e.id == id && e.kind == "speechProvider" && e.name == "Natural Voices" &&
            e.author == "TurnOver-For-Mac" && e.level == "Official" && e.abilities == ["speech"] &&
            e.apps == [] && e.size <= 256 * 1024 * 1024 && e.size > 0 && e.file == "\(id)-\(e.version).zip"
    }

    nonisolated package static func releaseURL(_ e: PluginLibrary.Entry) -> URL {
        URL(string: "https://github.com/TurnOver-For-Mac/turnover-plugins/releases/download/")!
            .appendingPathComponent("\(id)-\(e.version)").appendingPathComponent(e.file)
    }

    private static var supported: Bool {
        #if arch(arm64)
        if #available(macOS 15, *) { return true }
        #endif
        return false
    }

    private static var existing: URL? {
        if FileManager.default.fileExists(atPath: installedURL.path) { return installedURL }
        // Launch Services can discover our own extraction or an Xcode build.
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              app.pathComponents.contains("Applications") else { return nil }
        return app
    }

    static func item(_ e: PluginLibrary.Entry, start: @escaping (Bool) -> Void) -> MenuItem {
        let size = ByteCountFormatter.string(fromByteCount: Int64(e.size), countStyle: .file)
        let hasCopy = existing != nil
        let title = hasCopy ? String(localized: "Natural Voices, Official. Already on this Mac.") : String(localized: "Natural Voices for VoiceOver, Official")
        return MenuItem(verbatim: title, .submenu {
            guard supported else {
                return [MenuItem("Natural Voices needs an Apple silicon Mac with macOS 15 or later", .select {})]
            }
            let button = hasCopy ? String(localized: "Verify download, \(size)") : String(localized: "Download Natural Voices, \(size)")
            var items = [MenuItem(verbatim: button, .select { start(hasCopy) }, hint: e.privacy)]
            if hasCopy {
                items.append(MenuItem("Open VoiceOver Voice Settings", .action { VoiceOverSettings.openVoiceSettings() }))
            }
            items.append(MenuItem("About Natural Voices", .action {
                Speech.speakMessage([e.summary, e.privacy, e.description].compactMap { $0 }.joined(separator: " "))
            }))
            return items
        }, hint: e.summary)
    }

    // Keep the download on disk. The network task stops when it has received more
    // bytes than the signed list allowed, even when no Content-Length was sent.
    nonisolated private final class Limit: NSObject, URLSessionDownloadDelegate {
        let size: Int64
        init(_ size: Int) { self.size = Int64(size) }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > size || totalBytesExpectedToWrite > size { downloadTask.cancel() }
        }
    }

    @concurrent
    package static func download(_ e: PluginLibrary.Entry) async throws -> PluginLibrary.Download {
        guard accepts(e) else { throw PluginLibrary.failure("unexpected voice provider") }
        if PluginLibrary.previewKey != nil {
            guard let folder = Bundle.main.object(forInfoDictionaryKey: "TOPluginPreviewReleases") as? String else {
                throw PluginLibrary.failure("the voice preview is unavailable")
            }
            return try inspect(URL(fileURLWithPath: folder).appendingPathComponent(e.file), entry: e)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (file, response) = try await session.download(from: releaseURL(e), delegate: Limit(e.size))
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else {
            throw PluginLibrary.failure("the voice download was unavailable")
        }
        return try inspect(file, entry: e)
    }

    nonisolated static func inspect(_ url: URL, entry e: PluginLibrary.Entry) throws -> PluginLibrary.Download {
        guard accepts(e), try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == e.size,
              let data = PluginFormat.readBounded(url, limit: e.size), data.count == e.size,
              ScriptTrust.hex(Data(SHA256.hash(data: data))) == e.sha256 else {
            throw PluginLibrary.failure("the voice download did not match the library")
        }
        try Task.checkCancellation()
        let result = PluginLibrary.Download(try PluginArchive.unpackVoices(data))
        try verify(result.folder, version: e.version)
        return result
    }

    nonisolated private static func verify(_ url: URL, version: String) throws {
        let ext = url.appendingPathComponent("Contents/PlugIns/PhononTrial.appex")
        let helper = ext.appendingPathComponent("Contents/Helpers/phonon-helper")
        for (path, identifier) in [(url, bundleID), (ext, bundleID + ".extension"), (helper, bundleID + ".helper")] {
            let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"AV65T28PQ7\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            var code: SecStaticCode?, requirement: SecRequirement?
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
            guard SecStaticCodeCreateWithPath(path as CFURL, [], &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
                  SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
                throw PluginLibrary.failure("TurnOver could not verify the voice provider")
            }
            if path == helper { continue }
            guard let info = try? Data(contentsOf: path.appendingPathComponent("Contents/Info.plist")),
                  let fields = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
                  fields["CFBundleIdentifier"] as? String == identifier,
                  fields["CFBundleShortVersionString"] as? String == version else {
                throw PluginLibrary.failure("TurnOver could not verify the voice provider")
            }
        }
    }

    static func offer(_ download: PluginLibrary.Download, entry: PluginLibrary.Entry, verifyOnly: Bool) {
        let menu = TurnOverMenu.shared
        guard !verifyOnly && existing == nil else {
            menu.close()
            Speech.speakMessage(String(localized: "Natural Voices download verified. Your existing voices are unchanged."))
            return
        }
        menu.openList("Download verified. Install the signed voice app and open it to make its voices available to VoiceOver?", items: [
            MenuItem("Add Natural Voices to VoiceOver", .action {
                guard PluginLibrary.isCurrent(entry), existing == nil else {
                    Speech.speakMessage(String(localized: "Nothing changed. Please reopen the plugin library."))
                    return
                }
                Task {
                    do {
                        let url = try await install(download, entry: entry, to: installedURL)
                        let configuration = NSWorkspace.OpenConfiguration()
                        configuration.activates = false
                        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                        Speech.speakMessage(String(localized: "Natural Voices installed. Choose a voice in VoiceOver Utility under Speech. Your current voice is unchanged."))
                    } catch {
                        Speech.speakMessage(String(localized: "Natural Voices could not finish setup. \(error.localizedDescription)"))
                    }
                }
            }),
            MenuItem("Cancel", .action {}),
        ])
    }

    /// An explicit install adds a new app only. A user's existing provider is
    /// never unregistered, deleted, or replaced, even if it appeared mid-download.
    @concurrent
    package static func install(_ download: PluginLibrary.Download, entry: PluginLibrary.Entry, to destination: URL) async throws -> URL {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".turnover-voices-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let app = stage.appendingPathComponent(appName, isDirectory: true)
        try fm.copyItem(at: download.folder, to: app)
        try verify(app, version: entry.version)
        try Task.checkCancellation()
        guard renameatx_np(AT_FDCWD, app.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return destination
    }
}
