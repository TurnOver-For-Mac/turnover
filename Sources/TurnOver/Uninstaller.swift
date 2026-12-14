// SPDX-License-Identifier: GPL-3.0-or-later
// TurnOver menu, Uninstall TurnOver (6 Oct 2026): a clean removal, so a tester with a muddle of copies,
// login items and half-granted permissions can start again, rather than dragging the app to the Bin and leaving
// the TurnOver Key login item, the settings and the permissions behind.
//
// Verify legacy Activity removal and bring VoiceOver back while TurnOver still has permissions.
// Then remove this edition's login item, data, app and permissions. If the other edition is installed,
// keep the shared files, login helper and its permissions.
import AppKit
import ServiceManagement
import TurnOverCore
import TurnOverControl

enum Uninstaller {
    /// While true, nothing turns VoiceOver off again (the lead watcher would, with Mail in front).
    static private(set) var running = false

    private static func removalPlan() -> ActiveReader.RemovalPlan? {
        let editions = [ActiveReader.published, ActiveReader.developer]
        let installed = editions.filter { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil ||
                !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/TurnOver Key.app")
        return ActiveReader.RemovalPlan(readerID: Bundle.main.bundleIdentifier, embeddedHelperID: Bundle(url: helper)?.bundleIdentifier,
                                        installedReaders: Set(installed))
    }

    static func menuItems() -> [MenuItem] {
        [
            MenuItem("Uninstall this edition and its permissions. Shared settings are kept if the other edition is installed", .action { confirm(keepSettings: false) }),
            // Settings and permissions belong to TurnOver's bundle identifier and signature, not to where the app was,
            // so a copy installed again anywhere (Downloads, Applications) picks them up; its login item is
            // registered again from wherever it is opened ().
            MenuItem("Remove the app only: keeps your settings and permissions, for installing again later", .action { confirm(keepSettings: true) }),
        ]
    }

    /// One keypress removed everything (a code review, 14 Oct 2026): a second list first, as the library's install.
    static func confirm(keepSettings: Bool) {
        DispatchQueue.main.async {
            let prompt: String
            if keepSettings { prompt = String(localized: "Remove the app only?", comment: "Uninstall confirmation") }
            else if removalPlan()?.keepsSharedData == true {
                prompt = String(localized: "Uninstall this edition? Settings, plugins, logs and TurnOver Key are shared and will be kept for the other edition.", comment: "Uninstall confirmation")
            } else {
                prompt = String(localized: "Uninstall TurnOver completely? Settings, plugins and permissions go too.", comment: "Uninstall confirmation")
            }
            TurnOverMenu.shared.openList(verbatim: prompt, items: [
                MenuItem("Cancel", .action { Speech.speakMessage(String(localized: "Not removed", comment: "Spoken message")) }),
                MenuItem(keepSettings ? "Remove the app" : "Uninstall everything", .action { DispatchQueue.main.async { run(keepSettings: keepSettings) } }),
            ])
        }
    }

    static func run(keepSettings: Bool) {
        guard !running else { return }
        guard let plan = removalPlan() else {
            stop(String(localized: "TurnOver could not identify this edition.", comment: "Uninstalling"))
            return
        }
        running = true
        Log.info("uninstall: starting (\(keepSettings ? "app only" : "complete")) for \(plan.readerID)")
        let activity = ActivityFlow.shared
        if activity.markerUnreadable {
            stop(String(localized: "The legacy VoiceOver activity marker could not be read.", comment: "Uninstalling"))
        } else if activity.running && !activity.marker.installed {
            stop(String(localized: "VoiceOver Utility is busy. Try again when it finishes.", comment: "Uninstalling"))
        } else if activity.marker.installed {
            Speech.speakMessage(String(localized: "Removing an old TurnOver activity first. VoiceOver Utility opens and closes by itself.", comment: "Spoken message"))
            activity.set(apps: nil) { result in
                Log.info("uninstall: legacy activity removal: \(result)")
                switch result {
                case .verified:
                    ensureReader(result: result, keepSettings: keepSettings, plan: plan)
                case .busy:
                    stop(String(localized: "VoiceOver Utility is busy. Try again when it finishes.", comment: "Uninstalling"))
                case .cancelled:
                    stop(String(localized: "The VoiceOver settings change was cancelled.", comment: "Uninstalling"))
                case .failed:
                    stop(String(localized: "Could not verify that the old VoiceOver activity was removed. You can retry.", comment: "Uninstalling"))
                }
            }
        } else {
            ensureReader(result: .verified, keepSettings: keepSettings, plan: plan)
        }
    }

    private static func stop(_ explanation: String) {
        running = false
        VoiceOverSpeak.say(String(localized: "TurnOver was kept. \(explanation)", comment: "Uninstalling"))
    }

    private static func ensureReader(result: VoiceOverActivity.ChangeResult, keepSettings: Bool, plan: ActiveReader.RemovalPlan) {
        ScreenCurtain.off()
        VoiceOverTap.endQuitHold("uninstall")
        VoiceOverTap.release()
        DispatchQueue.global(qos: .userInitiated).async {
            HandOver.turnVoiceOverOn()
            DispatchQueue.main.async {
                waitForReader(result: result, keepSettings: keepSettings, plan: plan,
                              deadline: ProcessInfo.processInfo.systemUptime + 3)
            }
        }
    }

    private static func waitForReader(result: VoiceOverActivity.ChangeResult, keepSettings: Bool,
                                      plan: ActiveReader.RemovalPlan, deadline: TimeInterval) {
        let available = HandOver.voiceOverReading && VoiceOverTap.unmutedForRemoval
        if result.permitsUninstall(readerAvailable: available) {
            removeEverything(keepSettings: keepSettings, plan: plan)
        } else if ProcessInfo.processInfo.systemUptime < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                waitForReader(result: result, keepSettings: keepSettings, plan: plan, deadline: deadline)
            }
        } else {
            stop(String(localized: "Could not confirm that VoiceOver was on and unmuted. You can retry.", comment: "Uninstalling"))
        }
    }

    private static func removeEverything(keepSettings: Bool, plan: ActiveReader.RemovalPlan) {
        if let remaining = plan.remainingEdition { ActiveReader.record(remaining) }
        DispatchQueue.global(qos: .userInitiated).async {
            removeLoginItems(helperID: plan.helperID)
            if !plan.keepsSharedData { removeSteamSwitchFiles() }
            let left = keepSettings ? [] : trashFiles(plan)
            let appTrashed = trashApp()
            let summary: String
            switch (keepSettings, appTrashed, plan.keepsSharedData) {
            case (true, true, _): summary = String(localized: "TurnOver is in the Bin. Your settings and permissions are kept for when you install it again.", comment: "Uninstalling")
            case (true, false, _): summary = String(localized: "The app could not be moved to the Bin; drag it there yourself. Your settings are kept.", comment: "Uninstalling")
            case (false, true, true): summary = String(localized: "This TurnOver edition is in the Bin. Shared settings and TurnOver Key are kept for the other edition.", comment: "Uninstalling")
            case (false, true, false): summary = String(localized: "TurnOver is uninstalled and in the Bin.", comment: "Uninstalling")
            case (false, false, _): summary = String(localized: "The app could not be moved to the Bin; drag it there yourself.", comment: "Uninstalling")
            }
            Log.info("uninstall: \(summary) Left behind: \(left)")
            DispatchQueue.main.async {
                VoiceOverSpeak.say(summary + (left.isEmpty ? "" : " " + String(localized: "Some files could not be moved.", comment: "Uninstalling")))
                Watchdog.shared.active = false
                // Last: once permissions are reset, this process can no longer turn VoiceOver on.
                if !keepSettings { resetPermissions(plan.resetIDs) }
                NSApp.terminate(nil)
            }
        }
    }

    /// Steam's debugging switch, if Big Picture reading ever put it there: Steam must not keep opening its port
    /// after TurnOver is gone (a code review on 20 Oct 2026). The Steam helper knows where every copy of Steam is.
    nonisolated private static func removeSteamSwitchFiles() {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/steam-speech")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return }
        let p = Process(); p.executableURL = helper; p.arguments = ["--remove-switch-files"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil { p.waitUntilExit() }
    }

    nonisolated private static func removeLoginItems(helperID: String?) {
        var services = [SMAppService.mainApp]
        if let helperID { services.append(SMAppService.loginItem(identifier: helperID)) }
        for service in services where service.status == .enabled || service.status == .requiresApproval {
            do { try service.unregister() } catch { Log.warning("uninstall: login item: \(error)") }
        }
        if let helperID {
            for helper in NSRunningApplication.runningApplications(withBundleIdentifier: helperID) { helper.terminate() }
        }
    }

    /// Settings, reading positions, logs, caches and preferences, to the Bin. Returns what could not be moved.
    nonisolated private static func trashFiles(_ plan: ActiveReader.RemovalPlan) -> [String] {
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        for id in plan.resetIDs {
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        UserDefaults.standard.synchronize()
        var items = plan.keepsSharedData ? [] : [AppPaths.support, AppPaths.pluginBriefs]
        for id in plan.resetIDs {
            items += [
                library.appendingPathComponent("Caches/\(id)"),
                library.appendingPathComponent("HTTPStorages/\(id)"),
                library.appendingPathComponent("HTTPStorages/\(id).binarycookies"),
                library.appendingPathComponent("Saved Application State/\(id).savedState"),
                library.appendingPathComponent("WebKit/\(id)"),
                library.appendingPathComponent("Preferences/\(id).plist"),
            ]
        }
        var left: [String] = []
        for url in items where fm.fileExists(atPath: url.path) {
            do { try fm.trashItem(at: url, resultingItemURL: nil) } catch { left.append(url.lastPathComponent) }
        }
        return left
    }

    nonisolated private static func trashApp() -> Bool {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return false }
        do { try FileManager.default.trashItem(at: app, resultingItemURL: nil); return true }
        catch { Log.warning("uninstall: app: \(error)"); return false }
    }

    /// The entries under Privacy & Security for TurnOver and TurnOver Key. tccutil resets an app's own entries
    /// without an administrator's password.
    nonisolated private static func resetPermissions(_ identifiers: [String]) {
        for id in identifiers {
            for service in ["Accessibility", "ListenEvent", "PostEvent", "AppleEvents"] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                p.arguments = ["reset", service, id]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do {
                    try p.run()
                    p.waitUntilExit()
                    if p.terminationStatus != 0 { Log.warning("uninstall: \(service) permissions for \(id) were not reset") }
                } catch { Log.warning("uninstall: permissions: \(error)") }
            }
        }
    }
}
