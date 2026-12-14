// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// An official data plugin exposes the built-in style choices. The saved style remains in use independently of the plugin.
package enum KeyboardStylePlugin: String, CaseIterable {
    case nvda = "nvda-keys"
    case jaws = "jaws-keys"

    var style: KeyboardStyle {
        switch self {
        case .nvda: .nvda
        case .jaws: .jaws
        }
    }

    static var installHint: String {
        String(localized: "Install the NVDA Keys or JAWS Keys plugin from the Plugin library.", comment: "Keyboard style choices available as plugins")
    }

    var installHint: String {
        String(localized: "Install the \(style.spokenName) plugin from the Plugin library.", comment: "The plugin for a requested keyboard style is unavailable")
    }

    static func refusal(_ manifest: PluginManifest, profile: Profile?) -> String? {
        let plugin = Self(rawValue: manifest.id)
        guard plugin != nil || manifest.provides.flatMap(Self.init(rawValue:)) != nil else { return nil }
        guard let plugin, manifest.provides == plugin.rawValue, manifest.kind == "profile",
              manifest.formatVersion == PluginFormat.dataVersion, manifest.apps.isEmpty,
              (manifest.abilities ?? []).isEmpty, manifest.script == nil, manifest.commands == nil,
              manifest.options == nil, manifest.reasons == nil, manifest.convertedFrom == nil,
              let profile, profile.labels == nil, profile.keys == nil, profile.watch == nil,
              profile.hold == nil, profile.silence == nil, profile.view == nil else {
            return "An NVDA Keys or JAWS Keys capability must match its official plugin ID and contain no apps, abilities, scripts, options or profile rules."
        }
        return nil
    }

    package func isAvailable(in root: URL, livePlugins: [LoadedPlugin], verified: (LoadedPlugin) -> Bool) -> Bool {
        let installedPath = root.appendingPathComponent(rawValue).standardizedFileURL.path
        return livePlugins.contains { plugin in
            guard plugin.folder.standardizedFileURL.path == installedPath, plugin.error == nil,
                  let manifest = plugin.manifest, manifest.id == rawValue,
                  Self.refusal(manifest, profile: plugin.profile) == nil else { return false }
            return verified(plugin)
        }
    }

    var isAvailable: Bool {
        Edition.includesPlugins && isAvailable(in: ProfileStore.folder, livePlugins: ProfileStore.shared.livePlugins) {
            PluginLibrary.matchesBundledPlugin($0)
        }
    }

    static func installed(at folder: URL) -> Self? {
        guard let plugin = Self(rawValue: folder.lastPathComponent),
              folder.deletingLastPathComponent().standardizedFileURL.path == ProfileStore.folder.standardizedFileURL.path,
              plugin.isAvailable else { return nil }
        return plugin
    }

    static func items(at folder: URL) -> [MenuItem] {
        guard let plugin = installed(at: folder) else { return [] }
        let current = config.general.style
        var items = [plugin.style, .voiceOver].map { style in
            let name = style.spokenName
            let title = style == current
                ? String(localized: "\(name), selected", comment: "The keyboard style in use")
                : String(localized: "Use \(name)", comment: "Choose a keyboard style")
            return MenuItem(verbatim: title, .action { GlobalCommands.setKeyboardStyle(style) })
        }
        if current == plugin.style {
            let title = plugin == .nvda
                ? String(localized: "NVDA shortcuts", comment: "The current app's shortcuts with NVDA keys")
                : String(localized: "JAWS shortcuts", comment: "The current app's shortcuts with JAWS keys")
            items.append(MenuItem(verbatim: title, .submenu {
                guard installed(at: folder) == plugin, config.general.style == plugin.style else { return [] }
                return GlobalCommands.shortcutItems()
            }))
        }
        return items
    }
}
