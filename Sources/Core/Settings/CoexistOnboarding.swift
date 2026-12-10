// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@MainActor
public enum CoexistOnboarding {
    private static let seenKey = "coexistOnboarding26Seen"
    private static let apps = Edition.coexistApps

    public static func firstRunSettings(defaults: UserDefaults = .standard) -> Config {
        var settings = Config()
        settings.applications.leadBundles = []
        enable(in: &settings, defaults: defaults)
        // The new welcome already explains CoExist (10 Dec 2026, build 26).
        defaults.set(true, forKey: seenKey)
        return settings
    }

    public static func takeUpdatePage(settingsExisted: Bool, build: String, defaults: UserDefaults = .standard) -> Bool {
        let wholeBuild = build.split(separator: ".").first.flatMap { Int($0) } ?? 0
        guard settingsExisted, wholeBuild >= 26, !defaults.bool(forKey: seenKey) else { return false }
        defaults.set(true, forKey: seenKey)
        return true
    }

    /// Load the person's settings only if they choose to use both readers.
    public static func settingsAfterUpdateChoice(useAlongside: Bool, defaults: UserDefaults = .standard,
                                                 load: () -> Config) -> Config? {
        guard useAlongside else { return nil }
        var settings = load()
        enable(in: &settings, defaults: defaults)
        return settings
    }

    private static func enable(in settings: inout Config, defaults: UserDefaults) {
        settings.applications.perAppReaders = true
        settings.applications.leadMode = "apps"
        settings.applications.automaticHandOver = true
        for bundle in apps where !settings.applications.leadBundles.contains(bundle) {
            settings.applications.leadBundles.append(bundle)
        }
        defaults.set(true, forKey: "coexist")
    }
}
