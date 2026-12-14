// SPDX-License-Identifier: GPL-3.0-or-later
// The "TurnOver" Activity put into VoiceOver and taken out again, through VoiceOver Utility, with every sheet
// answered by TurnOver (16 Oct 2026, when VoiceOver began staying on). Export fresh each time, so the person's
// other VoiceOver changes are never overwritten; the archive with (or without) the Activity is imported back.
// The marker file says whether the Activity is in, for which apps, and which of the person's own Activities were
// given the setting, so a crash and a relaunch, or a quit, can put things right.
import AppKit
import CoreGraphics
import TurnOverCore

@MainActor
final class ActivityFlow {
    static let shared = ActivityFlow()
    struct Marker: Codable { var installed: Bool; var apps: [String]; var touched: [String]; var hush: Bool?; var masks: [String: Int]?; var recipe: Int? }
    private var markerURL: URL { AppPaths.file("voiceover-activity.json") }
    private var folder: URL { AppPaths.file("voiceover") }
    private(set) var running = false

    typealias Result = VoiceOverActivity.ChangeResult

    private var recordedMarker: Marker? { try? JSONDecoder().decode(Marker.self, from: Data(contentsOf: markerURL)) }
    var marker: Marker { recordedMarker ?? Marker(installed: false, apps: [], touched: []) }
    var markerUnreadable: Bool { FileManager.default.fileExists(atPath: markerURL.path) && recordedMarker == nil }

    private func save(_ marker: Marker) throws {
        let data = try JSONEncoder().encode(marker)
        try data.write(to: markerURL, options: .atomic)
        guard try Data(contentsOf: markerURL) == data else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// A busy request returns immediately. The caller can retry after the current operation ends.
    func set(apps: [String]?, hush: Bool = false, completion: @escaping (Result) -> Void) {
        guard !running else { completion(.busy); return }
        running = true
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // An archive left from last time would make the save sheet ask "Replace?" (16 Oct 2026): gone first.
        for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "voprefs" { try? FileManager.default.removeItem(at: f) }
        let since = Date()
        VoiceOverSettings.pointSaveSheet(at: folder)
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: VoiceOverSettings.utilityBundleID) else { running = false; completion(.failed("VoiceOver Utility wasn't found.")); return }
        Log.info("activity: \(apps == nil ? "removing" : "installing for \(apps!.count) apps"): exporting first")
        // A Utility already open may have a sheet up (a run that stopped halfway), and its Export is disabled then:
        // start it clean.
        VoiceOverSettings.quitUtility()
        // (A Utility quitting from the last run was opened again too soon and its Export never pressed: 16 Oct 2026.)
        retry(every: 0.3, first: 0.5, times: 15, { NSRunningApplication.runningApplications(withBundleIdentifier: VoiceOverSettings.utilityBundleID).isEmpty }) { _ in
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        }
        // 1. File > Export Preferences… once the Utility has its window, then Save in the sheet (it opens on our folder).
        retry(every: 0.5, first: 1.2, times: 20, { VoiceOverSettings.utilityHasWindow() && VoiceOverSettings.pressFileMenuItem(prefix: "Export Preferences") }) { [weak self] pressed in
            guard let self else { return }
            guard pressed else { self.end(.failed("VoiceOver Utility's Export command couldn't be pressed."), completion); return }
            self.retry(every: 0.2, first: 0.3, times: 25, { VoiceOverSettings.utilitySheet() != nil }) { sheet in
                guard sheet else { self.end(.failed("The save sheet didn't appear."), completion); return }
                // Pressed by accessibility; the press's own answer isn't trusted (it reported failure while the sheet
                // went on to ask "Replace?", 16 Oct 2026): the file's arrival is the proof.
                _ = VoiceOverSettings.pressSheetButton("Save")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if VoiceOverSettings.utilitySheetText().contains("already exists") { _ = VoiceOverSettings.pressSheetButton("Replace") } }
                self.retry(every: 0.3, first: 0.4, times: 30, { VoiceOverSettings.newestExport(in: self.folder, since: since) != nil }) { saved in
                    guard saved, let file = VoiceOverSettings.newestExport(in: self.folder, since: since) else { self.end(.failed("No settings file was saved."), completion); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.generateAndImport(from: file, apps: apps, hush: hush, completion: completion) }
                }
            }
        }
    }

    /// The export from before TurnOver's first install, kept so the person's own Activities can be put back exactly
    /// even if the marker is lost (their masks were once recorded as the hush's; a code review on 17 Oct 2026).
    private var originalURL: URL { folder.appendingPathComponent("original-export.plist") }
    private func originalMasks() -> [String: Int] {
        guard let data = try? Data(contentsOf: originalURL), let top = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let export = top["export"] as? [String: Any], let profiles = export["allProfiles"] as? [[String: Any]] else { return [:] }
        var out: [String: Int] = [:]
        for p in profiles { if let info = p["profileInfo"] as? [String: Any], let name = info["profileName"] as? String, let mask = (info["profileMask"] as? NSNumber)?.intValue { out[name] = mask } }
        return out
    }

    private func generateAndImport(from file: URL, apps: [String]?, hush: Bool, completion: @escaping (Result) -> Void) {
        let m = marker
        if !m.installed, !FileManager.default.fileExists(atPath: originalURL.path) { try? FileManager.default.copyItem(at: file, to: originalURL) }
        let knownMasks = (m.masks?.isEmpty ?? true) ? originalMasks() : (m.masks ?? [:])
        let out: URL
        let expected: Data
        let next: Marker
        do {
            let archive = try VoiceOverActivity.archive(try Data(contentsOf: file), apps: apps, touched: m.touched, hush: hush, masks: knownMasks)
            out = folder.appendingPathComponent("TurnOver Activity.voprefs")
            expected = archive.data
            try expected.write(to: out, options: .atomic)
            next = Marker(installed: apps != nil, apps: apps ?? [], touched: archive.touched, hush: apps != nil ? hush : nil,
                          masks: apps != nil ? archive.masks : nil, recipe: VoiceOverActivity.recipe)
        } catch { end(.failed("The VoiceOver settings file couldn't be changed (\(error))."), completion); return }
        // 2. File > Import Preferences…, the path typed into the open panel, Open, and OK to "Are you sure".
        guard VoiceOverSettings.pressFileMenuItem(prefix: "Import Preferences") else { end(.failed("VoiceOver Utility's Import command couldn't be pressed."), completion); return }
        retry(every: 0.2, first: 0.4, times: 25, { VoiceOverSettings.utilitySheet() != nil }) { [weak self] panel in
            guard let self else { return }
            guard panel else { self.end(.failed("The open panel didn't appear."), completion); return }
            // The panel opens on our folder (the save sheet did): the archive's row is opened by accessibility.
            self.retry(every: 0.3, first: 0.3, times: 15, { VoiceOverSettings.openSheetRow(named: out.deletingPathExtension().lastPathComponent) }) { opened in
                guard opened else { _ = VoiceOverSettings.pressSheetButton("Cancel"); self.end(.failed("The archive wasn't found in the open panel."), completion); return }
                self.retry(every: 0.2, first: 0.3, times: 30, { VoiceOverSettings.utilitySheetText().contains("import") }) { alert in
                    guard alert else { self.end(.failed("VoiceOver Utility didn't ask to import."), completion); return }
                    _ = VoiceOverSettings.pressSheetButton("OK")   // (its answer isn't trusted either: the sheet going is)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        let still = VoiceOverSettings.utilitySheetText().contains("import")
                        Log.info("activity: import \(still ? "NOT confirmed: the question is still up" : "confirmed")")
                        if still { _ = VoiceOverSettings.pressSheetButton("Cancel") }
                        VoiceOverSettings.quitUtility()
                        if still { self.end(.cancelled, completion); return }
                        self.running = false
                        self.export { fresh in
                            let bytes = fresh.flatMap { try? Data(contentsOf: $0) }
                            if let fresh { try? FileManager.default.removeItem(at: fresh) }
                            guard let bytes else {
                                self.end(.failed("VoiceOver Utility did not export settings for verification."), completion)
                                return
                            }
                            let verified = if let apps {
                                VoiceOverActivity.installedApps(in: bytes) == apps
                            } else {
                                VoiceOverActivity.removalVerified(expected: expected, actual: bytes, touched: m.touched)
                            }
                            guard verified else {
                                self.end(.failed("VoiceOver's settings did not confirm the change."), completion)
                                return
                            }
                            do {
                                try self.save(next)
                                self.end(.verified, completion)
                            } catch {
                                self.end(.failed("The VoiceOver recovery marker could not be updated."), completion)
                            }
                        }
                    }
                }
            }
        }
    }

    /// VoiceOver's export alone, by accessibility (the settings copy; the person pressed nothing): the file, or nil.
    func export(completion: @escaping (URL?) -> Void) {
        guard !running else { completion(nil); return }
        running = true
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "voprefs" { try? FileManager.default.removeItem(at: f) }
        let since = Date()
        VoiceOverSettings.pointSaveSheet(at: folder)
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: VoiceOverSettings.utilityBundleID) else { running = false; completion(nil); return }
        let finish: (URL?) -> Void = { [weak self] file in
            VoiceOverSettings.quitUtility()
            self?.running = false
            Log.info("activity: export only \(file == nil ? "failed" : "done")")
            completion(file)
        }
        VoiceOverSettings.quitUtility()
        retry(every: 0.3, first: 0.5, times: 15, { NSRunningApplication.runningApplications(withBundleIdentifier: VoiceOverSettings.utilityBundleID).isEmpty }) { _ in
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        }
        retry(every: 0.5, first: 1.2, times: 20, { VoiceOverSettings.utilityHasWindow() && VoiceOverSettings.pressFileMenuItem(prefix: "Export Preferences") }) { [weak self] pressed in
            guard let self, pressed else { finish(nil); return }
            self.retry(every: 0.2, first: 0.3, times: 25, { VoiceOverSettings.utilitySheet() != nil }) { sheet in
                guard sheet else { finish(nil); return }
                _ = VoiceOverSettings.pressSheetButton("Save")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if VoiceOverSettings.utilitySheetText().contains("already exists") { _ = VoiceOverSettings.pressSheetButton("Replace") } }
                self.retry(every: 0.3, first: 0.4, times: 30, { VoiceOverSettings.newestExport(in: self.folder, since: since) != nil }) { saved in
                    guard saved, let file = VoiceOverSettings.newestExport(in: self.folder, since: since) else { finish(nil); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { finish(file) }
                }
            }
        }
    }

    private func end(_ result: Result, _ completion: @escaping (Result) -> Void) {
        running = false
        VoiceOverSettings.quitUtility()
        Log.info("activity: \(result)")
        completion(result)
    }

    private func retry(every: TimeInterval, first: TimeInterval, times: Int, _ test: @escaping () -> Bool, _ done: @escaping (Bool) -> Void) {
        var n = 0
        func go() {
            DispatchQueue.main.asyncAfter(deadline: .now() + (n == 0 ? first : every)) {
                n += 1
                if test() { done(true) } else if n < times { go() } else { done(false) }
            }
        }
        go()
    }

}
