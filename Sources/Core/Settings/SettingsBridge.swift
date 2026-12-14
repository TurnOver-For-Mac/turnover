// SPDX-License-Identifier: GPL-3.0-or-later
// TurnOver Settings (18 Oct 2026: "why not a settings app now?"): a small app of its own inside TurnOver.app,
// read by TurnOver like any other app. (TurnOver can't read a window of its own process: its accessibility calls to
// itself would wait on its own main thread.) The app never writes the settings file: it sends each change here as a
// patch, part of the settings file's JSON ({"speech": {"rate": 0.6}}), TurnOver merges it into its settings, saves,
// puts it into effect, and answers with the whole settings so the app shows what is really set.
// A few settings live outside the file (the say all voice, CoExist): their patches start with "_".
// The talk goes through TurnOver's control channel (TurnOverControl), which only programs signed by TurnOver's own
// developer may use: before a code review on 18 Oct 2026 it was distributed notifications, which any program could
// post (and change TurnOver's settings with) or hear (and read them all).
import Foundation
import AppKit
import TurnOverControl
import TurnOverSpeech
import AVFoundation

public enum SettingsBridge {
    /// A section of the Settings window by its name there, as the window says it in the reader's language.
    nonisolated public static func sectionName(_ section: String) -> String {
        switch section {
        case "Speech": return String(localized: "Speech", comment: "A section of the Settings window")
        case "Sounds": return String(localized: "Sounds", comment: "A section of the Settings window")
        case "Keyboard": return String(localized: "Keyboard", comment: "A section of the Settings window")
        case "Trackpad and mouse": return String(localized: "Trackpad and mouse", comment: "A section of the Settings window")
        case "Item details": return String(localized: "Item details", comment: "A section of the Settings window")
        case "Web pages": return String(localized: "Web pages", comment: "A section of the Settings window")
        case "Documents": return String(localized: "Documents", comment: "A section of the Settings window")
        case "Braille": return String(localized: "Braille", comment: "A section of the Settings window")
        default: return section
        }
    }
    /// An EQ slider's name, as a change announces it: from a list in the window, so the catalog has the three
    /// spelled out (a tester heard "Treble" under a Russian interface, 8 Nov 2026).
    nonisolated public static func eqName(_ name: String) -> String {
        switch name {
        case "Bass": return String(localized: "Bass", comment: "An equalizer slider: the low frequencies")
        case "Middle": return String(localized: "Middle", comment: "An equalizer slider: the middle frequencies")
        case "Treble": return String(localized: "Treble", comment: "An equalizer slider: the high frequencies")
        default: return name
        }
    }
    private static var started = false
    /// Restart TurnOver (set by the app): CoExist changes need it.
    public static var restart: (() -> Void)?

    /// The control channel up, and the settings' ops on it: "subscribe" (Settings opening: the settings now, and
    /// every change after), "ask" (the settings now), "patch" (a change).
    /// Set by the app: the swap setting changed in the window (on or off).
    public static var onSwapChanged: ((Bool) -> Void)?
    /// Set by the app: the choice in Speech, Speak using changed in Settings or through a profile.
    public static var onSpeechOutputChanged: ((Bool) -> Void)?

    /// The last ordinary app in front, apart from TurnOver and its Settings: what the window's per-app verbosity
    /// list is for (27 Oct 2026).
    private static var frontApp: (bundle: String, name: String)?
    private static var frontObserver: NSObjectProtocol?

    // 10 Dec 2026, the CoExist audit review: TurnOver Key can send its first toggle before TurnOver leads any app.
    package static func startForCoexist(server: ControlServer = .shared,
                                        startListener: @MainActor () -> Void = { SettingsBridge.start() },
                                        toggle: @escaping @MainActor () -> Void) {
        server.handlers["toggle"] = { _, reply in
            reply(["op": "ack"])
            toggle()
        }
        startListener()
    }

    public static func start() {
        if !Coexist.on || !config.speech.useVoiceOver { SiriVoices.refresh() }
        guard !started else { return }
        started = true
        frontObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.activationPolicy == .regular,
                  let b = app.bundleIdentifier, !b.hasPrefix("com.turnover.") else { return }
            let name = app.localizedName ?? b
            // Only while the Settings window is running is the state sent: encoding it all on every app switch was
            // too much for nothing (a code review, 27 Oct 2026).
            let windowOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.turnover.settings").isEmpty
            MainActor.assumeIsolated {
                frontApp = (b, name)
                if windowOpen { sendState() }   // the window shows the app's name in its "For" list
            }
        }
        let server = ControlServer.shared
        server.log = { Log.info($0) }
        server.start(path: AppPaths.file("control.sock").path)
        // A window connecting, or asking (it does as it comes to the front), gets the voices as they are now; a change
        // made in the window is answered from the list kept since.
        server.handlers["subscribe"] = { _, reply in
            Log.info("settings app: connected")
            refreshState(to: reply, navigation: pendingSection)
        }
        server.handlers["shown"] = { message, _ in
            if let id = message["request"] as? String, id == pendingSection.map({ String($0.id) }) { pendingSection = nil }
        }
        server.handlers["ask"] = { _, reply in refreshState(to: reply) }
        server.handlers["patch"] = { message, _ in if let json = message["json"] as? String { apply(json) } }
    }

    private static func refreshState(to reply: @escaping @Sendable ([String: Any]) -> Void, navigation: SettingsNavigation.Request? = nil) {
        if !Coexist.on || !config.speech.useVoiceOver { SiriVoices.refresh() }
        languagesState = nil
        sendState(to: reply, navigation: navigation)
    }

    /// The voices for other languages, as the window shows them: kept, not made again for every change. Made again
    /// it asked the system for every voice once per language, about 1.6 s on the main thread after each switch was
    /// pressed, so the switch's new state was said late and the next key waited (25 Oct 2026). Cleared when a window
    /// connects or asks, and when a voice changes.
    private static var languagesState: [[String: Any]]?
    private static var outputSelectionRevision: UInt64 = 0
    static func speechVoiceChanged() {
        languagesState = nil
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.turnover.settings").isEmpty { sendState() }
    }
    private static func otherLanguagesState() -> [[String: Any]] {
        if let languagesState { return languagesState }
        let all = AVSpeechSynthesisVoice.speechVoices()
        let made: [[String: Any]] = Languages.otherLanguages(from: all).map { language in
            let voices = Languages.voices(for: language.code, from: all).map { ["id": $0.identifier, "name": $0.name, "language": $0.language] }
            return ["code": language.code, "name": language.name, "voices": voices]
        }
        languagesState = made
        return made
    }

    // The base config always keeps the saved TurnOver voice. Only enumerate
    // voices, languages and audio devices for the controls that can use them.
    package static func addLocalSpeechOptions(to dict: inout [String: Any], useVoiceOver: Bool) {
        guard !useVoiceOver else { return }
        dict["_kokoroAvailable"] = KokoroVoice.available
        dict["_naturalDownloaded"] = KokoroVoice.downloaded
        dict["_naturalDownloading"] = KokoroVoice.downloading
        dict["_naturalRemovable"] = KokoroVoice.removable
        dict["_kokoroMode"] = KokoroVoice.mode
        dict["_kokoroVoice"] = KokoroVoice.voice
        dict["_kokoroVoices"] = KokoroVoice.voices.map { ["id": $0, "name": KokoroVoice.displayName($0)] }
        let activeVoice = SiriVoices.activeID
        dict["_speechVoice"] = activeVoice
        dict["_showSiriVoiceMenu"] = config.speech.showsSiriVoiceMenu(activeVoice: activeVoice)
        dict["_siriCurrent"] = SiriVoices.current?.id
        dict["_siriVoices"] = SiriVoices.installed.map { ["id": $0.id, "name": $0.name] }
        let assistive = VoiceTunings.assistive
        dict["_assistiveVoice"] = ["id": assistive.id, "name": assistive.name]
        dict["_naturalVoiceEntries"] = KokoroVoice.voiceEntries.map { ["id": $0.id, "name": $0.name] }
        dict["_outputDevices"] = SpeechPlayer.outputDevices().map { ["uid": $0.uid, "name": $0.name] }
        dict["_otherLanguages"] = otherLanguagesState()
    }

    package static var simpleReader: Bool {
        usesDirectControls(coexist: Coexist.on, settings: config)
    }

    package static func usesDirectControls(coexist: Bool, settings: Config) -> Bool {
        coexist && settings.speech.useVoiceOver && settings.applications.switchesAsAppsChange
    }

    static func currentReaderApps() -> [(bundle: String, name: String)] {
        var current = frontApp
        if let app = AppRequest.frontApp, let bundle = app.bundleIdentifier, !bundle.hasPrefix("com.turnover.") {
            current = (bundle, app.localizedName ?? bundle)
        }
        return readerApps(config, front: current)
    }

    // Include the last foreground app so a plug-in can be used with an app outside the built-in list.
    package static func readerApps(_ settings: Config, front: (bundle: String, name: String)?) -> [(bundle: String, name: String)] {
        var names = [String: String]()
        for app in Edition.supportedApps + Edition.devApps {
            names[app.bundle] = TurnOverMenu.plainName(app.name)
        }
        names[Games.steamBundle] = "Steam"
        let apps = settings.applications
        let saved = apps.leadMode == "apps" ? apps.leadBundles + apps.voiceOverBundlesInAppsMode : apps.voiceOverBundles
        for id in Edition.coexistApps + saved where names[id] == nil {
            names[id] = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName ?? TurnOverMenu.appName(for: id)
        }
        if let front, front.bundle != Games.steamHelperBundle { names[front.bundle] = front.name }
        names.removeValue(forKey: Bundle.main.bundleIdentifier ?? "")
        names.removeValue(forKey: "com.turnover.settings")
        return names.filter { !LeadPolicy.prefersVoiceOver($0.key) }
            .sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }
            .map { (bundle: $0.key, name: $0.value) }
    }

    static func configuredReaderLeads(_ bundle: String, apps: Config.Applications) -> Bool {
        guard !LeadPolicy.prefersVoiceOver(bundle) else { return false }
        if Games.leads(bundle) {
            return LeadPolicy.leads(.init(gameLeads: true, pin: nil, leadMode: apps.effectiveLeadMode,
                                          supported: true, inVoiceOverList: apps.effectiveVoiceOverBundles.contains(bundle),
                                          inLeadList: apps.leadBundles.contains(bundle),
                                          explicitlyWithVoiceOver: apps.explicitlyWithVoiceOver(bundle)))
        }
        return apps.listedForTurnOver(bundle)
    }

    package static func changeReader(_ id: String, toTurnOver on: Bool, settings: inout Config) -> Bool {
        guard !id.isEmpty, id != Bundle.main.bundleIdentifier, id != "com.turnover.settings",
              !LeadPolicy.prefersVoiceOver(id),
              settings.applications.switchesAsAppsChange, settings.applications.leadMode != "voiceover",
              configuredReaderLeads(id, apps: settings.applications) != on else { return false }
        settings.applications.give(id, toTurnOver: on)
        return true
    }

    static func sendState(to reply: (@Sendable ([String: Any]) -> Void)? = nil, navigation: SettingsNavigation.Request? = nil) {
        guard let data = try? JSONEncoder().encode(config),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let navigation { dict["_navigation"] = navigation.fields }
        dict["_effectiveSounds"] = config.general.effectiveSounds
        dict["_soundSets"] = SoundSets.names()
        addLocalSpeechOptions(to: &dict, useVoiceOver: Coexist.on && config.speech.useVoiceOver)
        dict["_coexist"] = Coexist.wouldBeOn
        dict["_directControls"] = simpleReader
        // 2 Dec 2026 ("We probably need some sort of setting for trackpad and mouse in settings itself"): the trackpad's
        // gesture control lives outside the file, so the window asks for it here.
        dict["_trackpadAvailable"] = Trackpad.available
        dict["_trackpadControl"] = Trackpad.controlOn
        dict["_speechPortApps"] = SpeechPort.shared.appDecisions.map { ["id": $0.id, "name": $0.name, "allowed": $0.allowed] }
        // The app the window's "For this app" means: the last ordinary app in front that isn't TurnOver's own.
        if let f = frontApp { dict["_frontApp"] = ["bundle": f.bundle, "name": f.name] }
        guard let out = try? JSONSerialization.data(withJSONObject: dict), let s = String(data: out, encoding: .utf8) else { return }
        if let reply { reply(["op": "state", "json": s]) } else { ControlServer.shared.broadcast(["op": "state", "json": s]) }
    }

    /// A sample once a slider has stopped: one at each step of a drag was a run of cut-off pieces (a review, 2 Nov 2026).
    private static var previewGeneration = 0
    private static func previewSoon(_ text: String) {
        previewGeneration += 1
        let g = previewGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if g == previewGeneration { Speech.speakMessage(text) } }
    }

    /// The CoExist switch changes the replacement policy alone (the CoExist audit review, 10 Dec 2026).
    package static func applyCoexistPreference(_ on: Bool, defaults: UserDefaults = .standard,
                                              supported: Bool = CoexistAvailability.isSupported) -> Bool {
        let current = (defaults.object(forKey: "coexist") as? Bool) ?? false
        guard supported, on != current else { return false }
        defaults.set(on, forKey: "coexist")
        return true
    }

    private static func selectSpeechOutput(_ requested: String, previous: String) {
        outputSelectionRevision &+= 1
        let revision = outputSelectionRevision
        let profile = SettingsProfiles.activeName
        guard let player = Speech.player else { return }
        player.selectOutputDevice(requested.isEmpty ? nil : requested, previousUID: previous.isEmpty ? nil : previous) { name in
            DispatchQueue.main.async {
                guard outputSelectionRevision == revision, Speech.player === player else { return }
                guard SettingsProfiles.activeName == profile else {
                    player.outputDeviceUID = config.speech.outputDevice
                    sendState()
                    return
                }
                if let name {
                    var updated = config
                    updated.speech.outputDevice = requested
                    if requested == previous || updated.saveVerified() {
                        config = updated
                        Speech.speakMessage(String(localized: "Speech on \(name)", comment: "Speech moved to an audio device: %@ is the device"))
                    } else {
                        player.outputDeviceUID = previous
                        Speech.speakMessage(String(localized: "TurnOver could not save that speech output.", comment: "Spoken after saving a speech output choice failed"))
                    }
                } else {
                    Speech.speakMessage(String(localized: "TurnOver could not select that speech output.", comment: "Spoken after a speech output selection failed"))
                }
                sendState()
            }
        }
    }

    static func apply(_ json: String) {
        guard let data = json.data(using: .utf8), let patch = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        // Outside the file.
        if let on = patch["_trackpadControl"] as? Bool { Trackpad.set(on); sendState() }
        if let m = patch["_kokoroMode"] as? String { KokoroVoice.mode = ["off", "everything"].contains(m) ? m : "reading" }
        // The Voice list, Mac voices and natural ones alike: each voice with its own rate, volume and EQ.
        if let id = patch["_chooseSiri"] as? String {
            SystemVoiceChooser.choose(id)
            return
        }
        if let v = patch["_speechVoice"] as? String {
            VoiceTunings.switchTo(AssistiveVoice.selectionID(v))
            languagesState = nil
            if v.hasPrefix("external:") { KokoroVoice.preview(KokoroVoice.voice) }
        }
        if let v = patch["_kokoroVoice"] as? String, KokoroVoice.voices.contains(v) {
            KokoroVoice.voice = v
            if KokoroVoice.mode == "off" { KokoroVoice.mode = "reading" }
            KokoroVoice.preview(v)
        }

        if patch["_voiceOverVoiceSettings"] as? Bool == true { VoiceOverSettings.openVoiceSettings(); return }
        if patch["_manageSiriVoices"] as? Bool == true { SystemVoiceChooser.open(); return }
        if patch["_downloadNaturalVoices"] as? Bool == true { KokoroVoice.download(); sendState() }
        if patch["_removeNaturalVoices"] as? Bool == true { KokoroVoice.remove() }
        if patch["_restartSteam"] as? Bool == true { Games.restartSteam() }
        // Sound sets of the user's own (SoundSets): the Sounds pane asks for the list again each time it opens.
        if patch["_refreshSoundSets"] as? Bool == true { SoundSets.reload(); sendState() }
        if patch["_openSoundSets"] as? Bool == true { NSWorkspace.shared.open(SoundSets.ensureRoot()) }
        if patch["_makeStarterSet"] as? Bool == true {
            if let made = try? SoundSets.makeStarterSet() {
                Speech.speakMessage(String(localized: "Made the sound set \(made.lastPathComponent). Choose it in Whose sounds.", comment: "Spoken message after Make a starter set in Settings, Sounds; the name is the new folder's"))
            } else {
                Speech.speakMessage(String(localized: "The starter sound set could not be made.", comment: "Spoken message when Make a starter set in Settings, Sounds failed"))
            }
            sendState()
        }
        if let a = patch["_speechPortAllowed"] as? [String: Any], let id = a["id"] as? String, let on = a["allowed"] as? Bool { SpeechPort.shared.setAllowed(id, on); sendState(); return }
        if let on = patch["_coexist"] as? Bool, applyCoexistPreference(on) {
            Speech.speakMessage(on ? String(localized: "CoExist on. TurnOver restarts.", comment: "Spoken message") : String(localized: "CoExist off. TurnOver restarts.", comment: "Spoken message"))
            Log.info("settings app: CoExist \(on ? "on" : "off"); restarting")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { (restart ?? TurnOverMenu.shared.relaunch)?() }
            return
        }
        // The file's settings: merged section by section, then read back through Config, so a value of the wrong kind
        // is simply left as it was.
        let filePatch = patch.filter { !$0.key.hasPrefix("_") }
        if !filePatch.isEmpty {
            guard let current = try? JSONEncoder().encode(config),
                  var dict = (try? JSONSerialization.jsonObject(with: current)) as? [String: Any] else { return }
            for (section, value) in filePatch {
                if var existing = dict[section] as? [String: Any], let changes = value as? [String: Any] {
                    for (k, v) in changes { existing[k] = v }
                    dict[section] = existing
                } else { dict[section] = value }
            }
            guard let merged = try? JSONSerialization.data(withJSONObject: dict), var next = try? JSONDecoder().decode(Config.self, from: merged) else {
                Log.warning("settings app: a change TurnOver couldn't read; nothing changed"); sendState(); return
            }
            let before = config
            // The keyboard style commands own style changes, including the way back to VoiceOver keys.
            next.general.keyboardStyle = before.general.keyboardStyle
            let requestedOutput = (filePatch["speech"] as? [String: Any])?["outputDevice"] as? String
            next.speech.outputDevice = before.speech.outputDevice
            config = next
            if before.speech.useVoiceOver && !next.speech.useVoiceOver { SiriVoices.refresh() }
            config.save()
            SettingsProfiles.applyLive(previousSpeechOutput: before.speech.useVoiceOver)
            KeySettings.refresh()
            TurnOverMenu.shared.onGeneralChanged?()
            // The hooks the menu's own items run (the Settings window is the menu's equal since 21 Oct 2026).
            if before.general.screenCurtain != next.general.screenCurtain { TurnOverMenu.shared.onScreenCurtainChanged?() }
            if let requestedOutput {
                selectSpeechOutput(requestedOutput, previous: before.speech.outputDevice)
            }
            if before.braille.bluetooth != next.braille.bluetooth, next.braille.bluetooth { BrailleDisplays.shared.lookNow() }
            if before.applications.perAppReaders != next.applications.perAppReaders { TurnOverMenu.shared.leadModeChanged?() }
            if before.applications.swapWithVoiceOver != next.applications.swapWithVoiceOver { onSwapChanged?(next.applications.swapWithVoiceOver) }
            if before.presentation.mouseTracking != next.presentation.mouseTracking { MouseTracking.refresh() }
            // Steam's switches from the window do what the menu's do.
            if before.games.readBigPicture != next.games.readBigPicture { Games.restartBigPicture() }
            // The EQ heard as it is set: a short sample once the slider stops.
            for (name, was, now) in [("Bass", before.speech.bass, next.speech.bass), ("Middle", before.speech.middle, next.speech.middle), ("Treble", before.speech.treble, next.speech.treble)] where was != now {
                previewSoon(String(localized: "\(Self.eqName(name)) \(String(Int(now))). The harbour opens at nine.", comment: "The EQ changed: %1$@ is bass, middle or treble, %2$@ the decibels"))
            }
            let voiceChanged = before.speech.voice != next.speech.voice
            let languageVoicesChanged = before.speech.languageVoices != next.speech.languageVoices
            if voiceChanged || languageVoicesChanged { Languages.forget(); languagesState = nil }
            // The key layer where VoiceOver reads follows its own setting too (the style's change starts or stops it above).
            if before.general.keysWhereVoiceOverReads != next.general.keysWhereVoiceOverReads { GlobalCommands.onKeyboardStyleChanged?() }
            Log.info("settings app: \(filePatch.keys.sorted().joined(separator: ", ")) changed")
        }
        sendState()
    }

    /// The request survives a cold launch until a Settings client acknowledges it.
    private static var pendingSection: SettingsNavigation.Request?
    private static var lastSectionRequest: UInt64 = 0

    static func openWindow(section: String? = nil) {
        guard !simpleReader else { return }
        let request: SettingsNavigation.Request?
        if let section {
            let id = max(lastSectionRequest + 1, DispatchTime.now().uptimeNanoseconds)
            lastSectionRequest = id
            let destination = SettingsNavigation.Request(id: id, section: section)
            request = destination
            pendingSection = destination
            ControlServer.shared.broadcast(destination.fields.merging(["op": "show"]) { old, _ in old })
        } else { request = nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Applications/TurnOver Settings.app")
        guard FileManager.default.fileExists(atPath: url.path) else {
            if pendingSection == request { pendingSection = nil }
            Speech.speakMessage(String(localized: "TurnOver Settings isn't in this build", comment: "Spoken message"))
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            Log.warning("settings app: couldn't open: \(error)")
            DispatchQueue.main.async { if pendingSection == request { pendingSection = nil } }
        }
    }
}
