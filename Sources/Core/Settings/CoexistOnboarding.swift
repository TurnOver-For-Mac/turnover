// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@MainActor
public enum CoexistOnboarding {
    private static let seenKey = "coexistOnboarding26Seen"
    /// Every app ever put on the person's list by an update, so an app they gave back to VoiceOver isn't added again.
    private static let offeredKey = "coexistAppsOffered"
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
        defaults.set(Array(Set(defaults.stringArray(forKey: offeredKey) ?? []).union(apps)).sorted(), forKey: offeredKey)
    }

    /// An update that adds apps to Edition.coexistApps gives them to people reading alongside VoiceOver, once each
    /// (the maintainer, 10 Dec 2026: "each time we update and have an app working better we'll add it"). An app the
    /// person gave back to VoiceOver stays theirs. Returns whether the list changed.
    public static func addNewApps(to settings: inout Config, defaults: UserDefaults = .standard) -> Bool {
        let offered = Set(defaults.stringArray(forKey: offeredKey) ?? [])
        guard (defaults.object(forKey: "coexist") as? Bool) == true, settings.applications.perAppReaders,
              settings.applications.leadMode == "apps" else { return false }
        if offered.isEmpty {
            // Chosen before the list was remembered: what they have now counts as offered.
            defaults.set(Array(Set(apps)).sorted(), forKey: offeredKey)
            return false
        }
        let fresh = apps.filter { !offered.contains($0) && !settings.applications.leadBundles.contains($0) }
        defaults.set(Array(offered.union(apps)).sorted(), forKey: offeredKey)
        settings.applications.leadBundles += fresh
        return !fresh.isEmpty
    }
}
