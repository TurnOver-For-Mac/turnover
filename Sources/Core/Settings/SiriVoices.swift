// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TurnOverSpeech

/// Compiled AVSpeech clients cannot enumerate or instantiate these voices (macOS 27.2.1,
/// 12 Dec 2026). A model on disk alone may be a preview or an unused Siri download.
/// Intersect the natural models with VoiceServices subscriptions and Apple's numbering.
/// These are read-only hints. Read & Speak must still confirm the exact installed button.
nonisolated package struct SiriVoice: Equatable, Sendable {
    package let locale: String
    package let identifier: String
    package let number: Int
    package var id: String { "siri:" + locale + ":" + identifier }
    var language: String { String(locale.prefix { $0 != "-" }) }
    var name: String {
        let region = Locale.current.localizedString(forIdentifier: locale) ?? locale
        return String(localized: "Siri \(region), Voice \(number)")
    }

    package func matches(identifier: String?, label: String?) -> Bool {
        self.identifier == identifier && label?.hasPrefix("Voice \(number), Using ") == true
    }

    package static func selected(_ language: String, in selections: [Any]) -> String? {
        for i in stride(from: 0, to: selections.count - 1, by: 2) where selections[i] as? String == language {
            return (selections[i + 1] as? [String: Any])?["voiceId"] as? String
        }
        return nil
    }

    package static func current(in voices: [SiriVoice], language: String, preferred: String, selections: [Any]) -> SiriVoice? {
        guard let id = selected(language, in: selections) else { return nil }
        let matches = voices.filter { $0.language == language && $0.identifier == id }
        return matches.first { $0.id == preferred } ?? matches.first
    }

    static var selections: [Any] {
        UserDefaults(suiteName: "com.apple.Accessibility")?.array(forKey: "SpokenContentDefaultVoiceSelectionsByLanguage") ?? []
    }

    package static func catalog(orders: [String: [[String: Any]]], subscriptions: [String: [[String: Any]]],
                                assets: Set<String>, selections: [Any]) -> [SiriVoice] {
        var result = [String: SiriVoice]()
        for owner in ["com.apple.accessibility.axassetsd", "com.apple.AssistantServices"] {
            for entry in subscriptions[owner] ?? [] {
                guard let raw = entry["Name"] as? String, !raw.isEmpty,
                      let locales = entry["Languages"] as? [String] else { continue }
                for locale in locales {
                    guard let order = orders[locale]?.first(where: { ($0["name"] as? String)?.lowercased() == raw.lowercased() })?["order"] as? Int,
                          order > 0 else { continue }
                    let suffix = raw.contains("-") ? raw : raw.prefix(1).uppercased() + raw.dropFirst()
                    let appleID = "com.apple.siri.natural." + suffix
                    let voice = SiriVoice(locale: locale, identifier: appleID, number: order)
                    let asset = "com.apple.siri.tts.voice." + locale.replacingOccurrences(of: "-", with: "_") + "." + raw + ".natural.premium"
                    guard assets.contains(asset.lowercased()),
                          owner == "com.apple.AssistantServices" || entry["Type"] as? Int == 6 ||
                          selected(voice.language, in: selections) == appleID else { continue }
                    result[voice.id] = voice
                }
            }
        }
        return result.values.sorted { ($0.locale, $0.number, $0.id) < ($1.locale, $1.number, $1.id) }
    }

    static func discover() -> [SiriVoice] {
        let root = URL(fileURLWithPath: "/System/Library/AssetsV2/com_apple_MobileAsset_UAF_Siri_TextToSpeech/purpose_auto")
        let map = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/SiriTTSService.framework/Versions/A/Resources/AssistantVoiceMap.plist")
        guard let data = try? Data(contentsOf: map),
              let orders = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [[String: Any]]],
              let domains = UserDefaults(suiteName: "com.apple.voiceservices")?.dictionary(forKey: "subscribedAssets"),
              let subscriptions = domains[""] as? [String: [[String: Any]]],
              let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        let assets = files.filter { $0.pathExtension == "asset" }.compactMap { url -> String? in
            guard let data = try? Data(contentsOf: url.appendingPathComponent("Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
            return (info["CFBundleName"] as? String)?.lowercased()
        }
        return catalog(orders: orders, subscriptions: subscriptions, assets: Set(assets), selections: selections)
    }
}

enum SiriVoices {
    private static var refreshTask: Task<Void, Never>?
    static private(set) var installed: [SiriVoice] = []
    static func refresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            let voices = await Task.detached(priority: .utility) { SiriVoice.discover() }.value
            guard !Task.isCancelled, installed != voices else { return }
            installed = voices
            if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.turnover.settings").isEmpty { SettingsBridge.sendState() }
        }
    }

    static var current: SiriVoice? {
        let selections = SiriVoice.selections
        let preferred = config.speech.siriRenderID
        let language = Languages.base(AssistiveVoice.language(preferred) ?? "en")
        return SiriVoice.current(in: installed, language: language, preferred: preferred, selections: selections)
    }

    static var activeID: String {
        AssistiveVoice.selectionID(KokoroVoice.speechVoiceID)
    }
}
