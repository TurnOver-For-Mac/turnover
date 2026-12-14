// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverControl

nonisolated package enum PermissionRecovery: Equatable {
    case accessibility, inputMonitoring, audio

    package static func needed(trusted: Bool, inputGranted: @autoclosure () -> Bool, audioDenied: Bool) -> Self? {
        guard trusted else { return .accessibility }
        guard inputGranted() else { return .inputMonitoring }
        return audioDenied ? .audio : nil
    }

    package var settingsURL: URL? {
        let pane = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .audio: "Privacy_ScreenCapture"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }
}

@MainActor
public enum CoexistOnboarding {
    private static let seenKey = "coexistOnboarding26Seen"
    /// Every app ever put on the person's list by an update, so an app they gave back to VoiceOver isn't added again.
    private static let offeredKey = "coexistAppsOffered"
    private static let apps = Edition.coexistApps

    public static func firstRunSettings(defaults: UserDefaults = .standard,
                                        supported: Bool = CoexistAvailability.isSupported) -> Config {
        var settings = Config()
        guard supported else { return settings }
        settings.applications.perAppReaders = true
        settings.applications.leadMode = "everywhere"
        settings.applications.leadBundles = apps
        defaults.set(true, forKey: "coexist")
        // Keep the familiar voice on a new install. Runtime availability decides when
        // TurnOver must provide its own speech without changing VoiceOver permissions.
        settings.speech.useVoiceOver = true
        // The new welcome already explains CoExist (10 Dec 2026, build 26).
        defaults.set(true, forKey: seenKey)
        return settings
    }

    public static func takeUpdatePage(settingsExisted: Bool, build: String, defaults: UserDefaults = .standard,
                                      supported: Bool = CoexistAvailability.isSupported) -> Bool {
        let wholeBuild = build.split(separator: ".").first.flatMap { Int($0) } ?? 0
        guard supported, settingsExisted, wholeBuild >= 26, !defaults.bool(forKey: seenKey) else { return false }
        defaults.set(true, forKey: seenKey)
        return true
    }

    public static func settingsAfterUpdateChoice(useAlongside: Bool, defaults: UserDefaults = .standard,
                                                 supported: Bool = CoexistAvailability.isSupported,
                                                 load: () -> Config) -> Config? {
        guard supported else { return nil }
        let settings = load()
        if useAlongside {
            let offered = Set(defaults.stringArray(forKey: offeredKey) ?? [])
            defaults.set(Array(offered.union(apps)).sorted(), forKey: offeredKey)
        }
        defaults.set(useAlongside, forKey: "coexist")
        return settings
    }

    /// An update that adds apps to Edition.coexistApps gives them to people reading alongside VoiceOver, once each
    /// (the maintainer, 10 Dec 2026: "each time we update and have an app working better we'll add it"). An app the
    /// person gave back to VoiceOver stays theirs. Returns whether the list changed.
    public static func addNewApps(to settings: inout Config, defaults: UserDefaults = .standard,
                                  supported: Bool = CoexistAvailability.isSupported) -> Bool {
        let offered = Set(defaults.stringArray(forKey: offeredKey) ?? [])
        // VoiceOver users keep their chosen assignments on update, including an empty list.
        guard !settings.speech.useVoiceOver, supported, (defaults.object(forKey: "coexist") as? Bool) == true, settings.applications.perAppReaders,
              settings.applications.leadMode == "apps" else { return false }
        if offered.isEmpty || settings.applications.leadBundles.isEmpty {
            // Mark current apps as offered for an older setup or a deliberately empty list (the CoExist audit, 10 Dec 2026).
            defaults.set(Array(offered.union(apps)).sorted(), forKey: offeredKey)
            return false
        }
        let fresh = apps.filter {
            !offered.contains($0) && !settings.applications.leadBundles.contains($0) &&
                !settings.applications.explicitlyWithVoiceOver($0)
        }
        defaults.set(Array(offered.union(apps)).sorted(), forKey: offeredKey)
        settings.applications.leadBundles += fresh
        return !fresh.isEmpty
    }
}
