// SPDX-License-Identifier: GPL-3.0-or-later
// TurnOver Settings (18 Oct 2026): TurnOver's settings in an ordinary window, sections down the side, ordinary
// controls. It lives inside TurnOver.app and is read by TurnOver like any app. It never writes the settings file:
// each change goes to TurnOver as a patch (SettingsBridge), and TurnOver answers with the settings as they now are.
// Through TurnOver's control channel, which only programs signed by TurnOver's developer may use (TurnOverControl).
import SwiftUI
import AVFoundation
import TurnOverControl

enum Pane: String, CaseIterable, Identifiable {
    // NVDA's order, with TurnOver's own at the end: every setting the menu offered lives here since 21 Oct 2026.
    case general = "General", speech = "Speech", sounds = "Sounds", braille = "Braille", keyboard = "Keyboard", trackpadMouse = "Trackpad and mouse", items = "Item details", webPages = "Web pages", documents = "Documents",
         recognition = "Screen recognition", otherApps = "Other apps' speech", readers = "Screen reader behaviour"
    var id: String { rawValue }

    /// As the sidebar shows it. (The raw value stays English: TurnOver asks for a section by it.)
    var title: String {
        switch self {
        case .general: return String(localized: "General", comment: "A section of the Settings window")
        case .speech: return String(localized: "Speech", comment: "A section of the Settings window")
        case .sounds: return String(localized: "Sounds", comment: "A section of the Settings window")
        case .braille: return String(localized: "Braille", comment: "A section of the Settings window")
        case .keyboard: return String(localized: "Keyboard", comment: "A section of the Settings window")
        case .trackpadMouse: return String(localized: "Trackpad and mouse", comment: "A section of the Settings window")
        case .items: return String(localized: "Item details", comment: "A section of the Settings window")
        case .webPages: return String(localized: "Web pages", comment: "A section of the Settings window")
        case .documents: return String(localized: "Documents", comment: "A section of the Settings window")
        case .recognition: return String(localized: "Screen recognition", comment: "A section of the Settings window")
        case .otherApps: return String(localized: "Other apps' speech", comment: "A section of the Settings window")
        case .readers: return String(localized: "Screen reader behaviour", comment: "A section of the Settings window")
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        let usesTurnOverSpeech = model.connected && !model.usesVoiceOverSpeech
        NavigationSplitView {
            List(Pane.allCases, selection: Binding(get: { model.section }, set: model.selectSection)) { s in Text(s.title).tag(s) }
                .navigationSplitViewColumnWidth(190)
                .accessibilityLabel("Settings sections")
        } detail: {
            if model.turnedAway {
                Text("TurnOver turned this window away: it was probably updated while the window was open. Quit Settings and open it again from the TurnOver menu.").padding()
            } else if !model.connected {
                Text("Waiting for TurnOver. Start it with Command Control Period.").padding()
            } else {
                switch model.section ?? .general {
                case .general: GeneralView()
                case .speech: SpeechView()
                case .sounds: SoundsView()
                case .braille: BrailleView()
                case .keyboard: KeyboardView()
                case .trackpadMouse: TrackpadMouseView()
                case .items: ItemsView()
                case .webPages: WebPagesView()
                case .documents: DocumentsView()
                case .recognition: RecognitionView()
                case .otherApps: OtherAppsView()
                case .readers: ReadersView()
                }
            }
        }
        .frame(minWidth: 700, minHeight: 500)
        .task(id: usesTurnOverSpeech) { @MainActor in
            if usesTurnOverSpeech { VoiceLists.shared.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if usesTurnOverSpeech { VoiceLists.shared.refresh() }
        }

    }
}

/// Load the voices in the background before opening Speech, and refresh when Settings comes to the front.
@MainActor
final class VoiceLists: ObservableObject {
    struct Catalog: Sendable {
        let all: [AVSpeechSynthesisVoice]
        let offered: [AVSpeechSynthesisVoice]
        let rotorIDs: [String]
        let labels: [String: String]
    }

    static let shared = VoiceLists()
    @Published private(set) var catalog: Catalog?
    private var refreshTask: Task<Void, Never>?

    private init() {}

    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task(priority: .userInitiated) { [weak self] in
            guard let catalog = try? await Self.loadCatalog(), !Task.isCancelled else { return }
            self?.catalog = catalog
        }
    }

    @concurrent nonisolated private static func loadCatalog() async throws -> Catalog {
        try Task.checkCancellation()
        let mine = Locale.preferredLanguages.map { String($0.prefix(2)) }
        let wanted = Set(mine + ["en"])
        let voices = AVSpeechSynthesisVoice.speechVoices()
        try Task.checkCancellation()
        // Not Apple's novelty voices (Bells, Bubbles, Zarvox and the rest, 15 of them: The owner, 2 Nov 2026, "a big list of
        // shit nonsense voices that apple like to ship"). A novelty voice already chosen stays selectable (voices).
        let eligible = voices.filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && wanted.contains(String($0.language.prefix(2)))
        }
        // English and the Mac's own languages, the Mac's languages first and Eloquence before the rest.
        let offered = eligible.sorted { a, b in
            let la = mine.firstIndex(of: String(a.language.prefix(2))) ?? 99, lb = mine.firstIndex(of: String(b.language.prefix(2))) ?? 99
            if la != lb { return la < lb }
            let ea = a.identifier.contains("eloquence"), eb = b.identifier.contains("eloquence")
            if ea != eb { return ea }
            return a.name < b.name
        }
        // The voices of the Mac's own languages and English, as the rotor offers them.
        let rotorIDs = eligible
            .sorted { $0.name == $1.name ? $0.language < $1.language : $0.name < $1.name }
            .map(\.identifier)
        var made: [String: String] = [:]
        for v in voices {
            let language = Locale.current.localizedString(forIdentifier: v.language) ?? v.language
            made[v.identifier] = v.quality == .premium ? String(localized: "\(v.name), \(language), premium", comment: "A voice: its name, language and quality")
                : v.quality == .enhanced ? String(localized: "\(v.name), \(language), enhanced", comment: "A voice: its name, language and quality") : "\(v.name), \(language)"
        }
        return Catalog(all: voices, offered: offered, rotorIDs: rotorIDs, labels: made)
    }
}

struct SpeechView: View {
    @EnvironmentObject var model: Model
    @ObservedObject private var voiceLists = VoiceLists.shared
    private var localVoiceStateReady: Bool { model.special("_speechVoice") is String }
    /// The voices offered, listed once (VoiceLists); a voice set earlier from outside the list stays selectable.
    private var voices: [AVSpeechSynthesisVoice] {
        guard let catalog = voiceLists.catalog else { return [] }
        let current = model.get("speech", "voice") as? String ?? ""
        if current.isEmpty || catalog.offered.contains(where: { $0.identifier == current }) { return catalog.offered }
        return catalog.offered + catalog.all.filter { $0.identifier == current }
    }
    private var assistiveVoice: (id: String, name: String)? {
        guard let entry = model.special("_assistiveVoice") as? [String: String],
              let id = entry["id"], let name = entry["name"] else { return nil }
        return (id, name)
    }
    private var siriVoices: [(id: String, name: String)] {
        ((model.special("_siriVoices") as? [[String: String]]) ?? []).compactMap { entry in
            guard let id = entry["id"], let name = entry["name"] else { return nil }
            return (id, name)
        }
    }
    private var chosenVoice: String {
        model.special("_speechVoice") as? String ?? (model.get("speech", "voice") as? String ?? "")
    }
    @State private var browsedVoice: String?
    @State private var showSpeechControls = false
    @State private var showLanguages = false
    private func rotorMembership(_ id: String) -> Binding<Bool> {
        Binding(
            get: { VoiceRotorSelection.includes(id, saved: rotorChosen) },
            set: { included in
                let updated = VoiceRotorSelection.setting(id, included: included, saved: rotorChosen, available: rotorAll)
                model.set("speech", "rotorVoices", updated)
            })
    }

    private func useVoice(_ id: String) {
        if id != chosenVoice || model.get("speech", "siriImportNeedsChoice") as? Bool == true {
            model.setSpecial("_speechVoice", id)
        }
    }

    private func voiceRow(_ id: String, _ name: String, canJoinRotor: Bool = true) -> some View {
        let isSpeaking = id == chosenVoice
        return HStack {
            if canJoinRotor {
                Toggle(name, isOn: rotorMembership(id))
                    .toggleStyle(.checkbox)
                    .accessibilityLabel(isSpeaking ? Text("\(name), current speaking voice") : Text(name))
                    .accessibilityHint("Toggles inclusion in the voice rotor.")
            } else {
                Text(name)
                    .accessibilityLabel(isSpeaking ? Text("\(name), current speaking voice") : Text(name))
            }
            Spacer()
            if isSpeaking {
                Text("Current speaking voice").foregroundStyle(.secondary).accessibilityHidden(true)
            } else {
                Button("Use for speech") { useVoice(id) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Use \(name) for speech")
                    .accessibilityIdentifier("turnover.settings.useVoiceForSpeech")
            }
        }
        .tag(id)
    }

    private var voiceBrowser: some View {
        let showRows = voiceLists.catalog != nil && localVoiceStateReady
        let rotorIDs = showRows ? Set(rotorAll) : []
        let naturalVoices = showRows ? naturalEntries : []
        return Section("Voices") {
            Text("Use Up or Down to browse, Space to check a voice for the rotor, and Return to use that voice for speech.")
                .font(.caption)
            if rotorChosen.isEmpty {
                Text("The voice rotor includes all voices.").font(.caption)
            }
            List(selection: $browsedVoice) {
                if !naturalVoices.isEmpty {
                    Section("Natural voices") {
                        ForEach(naturalVoices, id: \.id) { voice in voiceRow(voice.id, voice.name) }
                    }
                }
                Section("Mac voices") {
                    if showRows, let assistiveVoice { voiceRow(assistiveVoice.id, assistiveVoice.name) }
                    ForEach(showRows ? voices : [], id: \.identifier) { voice in
                        let label = voiceLists.catalog?.labels[voice.identifier] ?? voice.name
                        voiceRow(voice.identifier, label, canJoinRotor: rotorIDs.contains(voice.identifier))
                    }
                }
            }
            .frame(height: 220)
            .accessibilityLabel("Voices")
            .accessibilityHint("Use Up or Down to browse, Space to change rotor inclusion, and Return to use the selected voice for speech.")
            .onChange(of: showRows, initial: true) { _, ready in
                if ready { browsedVoice = chosenVoice }
            }
            .onKeyPress(keys: [.space, .return], phases: .down) { press in
                guard showRows, press.modifiers.isEmpty, let id = browsedVoice else { return .ignored }
                if press.key == .return {
                    useVoice(id)
                } else if rotorIDs.contains(id) {
                    let membership = rotorMembership(id)
                    membership.wrappedValue.toggle()
                }
                return .handled
            }
        }
    }

    /// The natural voices as entries of the Voice list and the rotor ("external:…"), named by TurnOver.
    private var naturalEntries: [(id: String, name: String)] {
        ((model.special("_naturalVoiceEntries") as? [[String: Any]]) ?? []).compactMap { d in
            guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
            return (id, name)
        }
    }
    /// The natural voices this Mac has (Phonon's), named by TurnOver.
    private var natural: [(id: String, name: String)] {
        ((model.special("_kokoroVoices") as? [[String: Any]]) ?? []).compactMap { d in
            guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
            return (id, name)
        }
    }
    /// An EQ slider's name: the labels come from a list, so SwiftUI does not put them in the catalog by itself
    /// (a tester heard "Treble" under a Russian interface, 8 Nov 2026).
    private func eqName(_ name: String) -> String {
        switch name {
        case "Bass": return String(localized: "Bass", comment: "An equalizer slider: the low frequencies")
        case "Middle": return String(localized: "Middle", comment: "An equalizer slider: the middle frequencies")
        case "Treble": return String(localized: "Treble", comment: "An equalizer slider: the high frequencies")
        default: return name
        }
    }
    private var rotorChosen: [String] { (model.state["speech"] as? [String: Any])?["rotorVoices"] as? [String] ?? [] }
    /// Every voice the rotor's list offers, the natural ones first.
    private var rotorAll: [String] {
        let assistiveIDs = assistiveVoice.map { [$0.id] } ?? []
        return naturalEntries.map(\.id) + assistiveIDs + (voiceLists.catalog?.rotorIDs ?? [])
    }
    private var outputDevices: [(uid: String, name: String)] {
        ((model.special("_outputDevices") as? [[String: Any]]) ?? []).compactMap { d in
            guard let uid = d["uid"] as? String, let name = d["name"] as? String else { return nil }
            return (uid, name)
        }
    }
    /// The languages with an installed voice other than the main voice's, each with its voices (from the bridge).
    private var otherLanguages: [OtherLanguage] {
        let raw = (model.special("_otherLanguages") as? [[String: Any]]) ?? []
        return raw.compactMap { entry in
            guard let code = entry["code"] as? String, let name = entry["name"] as? String else { return nil }
            let voices = ((entry["voices"] as? [[String: Any]]) ?? []).compactMap { voice -> OtherLanguage.Voice? in
                guard let id = voice["id"] as? String, let voiceName = voice["name"] as? String else { return nil }
                return OtherLanguage.Voice(id: id, name: voiceName, language: voice["language"] as? String ?? "")
            }
            return OtherLanguage(code: code, name: name, voices: voices)
        }
    }
    var body: some View {
        let useVoiceOver = model.bool("speech", "useVoiceOver")
        let usesVoiceOver = model.usesVoiceOverSpeech
        Form {
            if model.special("_coexist") as? Bool == true {
                Picker("Speak using", selection: useVoiceOver) {
                    Text("VoiceOver").tag(true)
                    Text("TurnOver").tag(false)
                }
            } else if CoexistAvailability.isSupported {
                Text("To use VoiceOver for speech, turn on CoExist in Screen reader behaviour.").font(.caption)
            }
            if usesVoiceOver {
                Button("Open VoiceOver Voice Settings") { model.setSpecial("_voiceOverVoiceSettings", true) }
                    .accessibilityHint("Opens VoiceOver Utility. If needed, choose Speech from the View menu.")
            } else {
                voiceBrowser
            }
            if usesVoiceOver || (showSpeechControls && localVoiceStateReady) {
                speechControls(useVoiceOver: usesVoiceOver)
            }
        }.formStyle(.grouped).navigationTitle("Speech")
            .task(id: usesVoiceOver) {
                guard !usesVoiceOver else {
                    showSpeechControls = false
                    return
                }
                // Keep the output picker and voice list available while the sidebar reports
                // its selection to accessibility, then lay out the remaining controls.
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                showSpeechControls = true
                model.ask()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if showSpeechControls && !usesVoiceOver { model.ask() }
            }
    }

    @ViewBuilder private var siriVoiceMenu: some View {
        let installed = siriVoices
        let current = model.special("_siriCurrent") as? String
        if installed.isEmpty {
            Text("No installed Siri voices. Use Manage Siri voices to download one.")
                .font(.caption)
        } else {
            Menu {
                ForEach(installed, id: \.id) { voice in
                    Button {
                        model.setSpecial("_chooseSiri", voice.id)
                    } label: {
                        if voice.id == current {
                            Label("\(voice.name), current", systemImage: "checkmark")
                        } else {
                            Text(voice.name)
                        }
                    }
                }
            } label: {
                if let selected = installed.first(where: { $0.id == current }) {
                    Text(selected.name)
                } else {
                    Text("Choose a Siri voice")
                }
            }
        }
    }

    @ViewBuilder private var localVoiceControls: some View {
        // Downloading and removing the natural voices, beside the Voice list they add to (6 Nov 2026: "an
        // option, like in windows, to download natural voices"; "next to voice selection"; "a choice to remove").
        // All 25 at once: the engine they share is most of the size.
        if model.special("_kokoroAvailable") as? Bool == true {
            if model.special("_naturalDownloaded") as? Bool == false {
                if model.special("_naturalDownloading") as? Bool == true {
                    Text("Downloading the natural voices…")
                } else {
                    Button("Download natural voices, about 170 MB") { model.setSpecial("_downloadNaturalVoices", true) }
                        .accessibilityHint("25 English voices made on your Mac. They download once, from Hugging Face; nothing you read or type leaves your Mac.")
                }
            } else if model.special("_naturalRemovable") as? Bool == true {
                Button("Remove natural voices") { model.setSpecial("_removeNaturalVoices", true) }
                    .accessibilityHint("Deletes the downloaded natural voices, about 170 MB, and goes back to your Mac voice.")
            }
        }
        if model.special("_showSiriVoiceMenu") as? Bool == true {
            siriVoiceMenu
            Text("Only one Siri voice can be selected at a time. TurnOver shares this choice with Read & Speak.")
                .font(.caption)
            if assistiveVoice?.id != chosenVoice {
                Text("Select Siri in Voices to use it for TurnOver speech.").font(.caption)
            }
        }
        Button("Manage Siri voices") { model.setSpecial("_manageSiriVoices", true) }
            .accessibilityHint("Opens the voice chooser in Read & Speak. If it doesn’t open, choose Show Detail beside System voice, then Voice.")
        Slider(value: model.percent("speech", "rate"), in: 10...100, step: 5) { Text("Rate") }
            .accessibilityValue("\(Int(model.percent("speech", "rate").wrappedValue)) percent")
        Slider(value: model.percent("speech", "pitch"), in: 0...100, step: 5) { Text("Pitch") }
            .accessibilityValue("\(Int(model.percent("speech", "pitch").wrappedValue)) percent")
        Slider(value: model.number("speech", "volume"), in: 10...200, step: 10) { Text("Volume") }
            .accessibilityValue("\(Int(model.number("speech", "volume").wrappedValue)) percent")
        // The EQ, for every voice (2 Nov 2026); each voice keeps its own, with its rate and volume.
        ForEach([("Bass", "bass"), ("Middle", "middle"), ("Treble", "treble")], id: \.1) { name, key in
            let db = model.number("speech", key).wrappedValue
            Slider(value: model.number("speech", key), in: -12...12, step: 1) { Text(eqName(name)) }
                .accessibilityValue(db == 0 ? "0" : String(localized: "\(String(format: "%+.0f", db)) decibels", comment: "An EQ slider's value"))
        }
    }

    @ViewBuilder private func speechControls(useVoiceOver: Bool) -> some View {
        if !useVoiceOver { localVoiceControls }
        Picker("Punctuation", selection: model.int("speech", "symbolLevel")) {
            Text("None").tag(0); Text("Some").tag(1); Text("Most").tag(2); Text("All").tag(3)
        }
        if !useVoiceOver {
            Toggle("Switch language when text says it is in another", isOn: model.bool("speech", "autoLanguageSwitching"))
            Picker("Where speech plays", selection: model.string("speech", "outputDevice", "")) {
                Text("The Mac's default output").tag("")
                ForEach(outputDevices, id: \.uid) { d in Text(d.name).tag(d.uid) }
            }
        }
        // Sections and switches, not fold-outs: SwiftUI's DisclosureGroup offers accessibility no action to open it
        // (measured 2 Nov 2026: pressed, it stayed shut), so its contents couldn't be reached by keyboard at all.
        Section("Capitals") {
            Toggle("Say cap before a capital", isOn: model.bool("speech", "sayCapForCapitals"))
                .accessibilityLabel("Say cap before a capital")
            if !useVoiceOver {
                Slider(value: model.number("speech", "capitalPitch"), in: 0...100, step: 10) { Text("Raise the pitch for a capital") }
                    .accessibilityValue(model.number("speech", "capitalPitch").wrappedValue == 0 ? String(localized: "off", comment: "A setting that is off")
                        : String(localized: "\(Int(model.number("speech", "capitalPitch").wrappedValue)) percent", comment: "A slider's value"))
            }
        }
        if !useVoiceOver { localLanguageAndReadingControls }
    }

    @ViewBuilder private var localLanguageAndReadingControls: some View {
        Section("Deleted text") {
            Slider(value: model.number("speech", "deletedPitch"), in: 0...50, step: 10) { Text("Lower the pitch for deleted text, instead of saying deleted") }
                .accessibilityValue(model.number("speech", "deletedPitch").wrappedValue == 0 ? String(localized: "off", comment: "A setting that is off")
                    : String(localized: "\(Int(model.number("speech", "deletedPitch").wrappedValue)) percent", comment: "A slider's value"))
        }
        // The speech rotor's own short list (18 Oct 2026): none ticked, every voice.
        // Folded until opened: a picker per language is the costliest part of the pane to draw (23 Oct 2026).
        Toggle("Show voices for other languages", isOn: $showLanguages).accessibilityLabel("Show voices for other languages")
        if showLanguages {
            if otherLanguages.isEmpty {
                Text("No voices for other languages are installed.").font(.caption)
            } else {
                Text("Text marked as another language is read in that language's voice, when language switching is on.").font(.caption)
                ForEach(otherLanguages, id: \.code) { language in
                    OtherLanguageRow(language: language)
                }
            }
        }
        // The natural voice (2 Nov 2026): chosen in Voice above for all speech, or here for say all only; its speed
        // and EQ.
        if model.special("_kokoroAvailable") as? Bool == true {
            let mode = model.special("_kokoroMode") as? String ?? "off"
            if model.special("_naturalDownloaded") as? Bool != false {
                Section("Natural voice") {
                    if mode == "everything" {
                        Text("The voice above is a natural voice, so it speaks everything, with the rate, volume and EQ above. Other languages and raised capitals keep the Mac voice chosen before it, which also steps in if the natural voice is slow.").font(.caption)
                    } else {
                        Picker("Say all voice", selection: Binding(
                            get: { mode == "reading" ? (model.special("_kokoroVoice") as? String ?? "") : "same" },
                            set: { v in if v == "same" { model.setSpecial("_kokoroMode", "off") } else { model.setSpecial("_kokoroVoice", v); model.setSpecial("_kokoroMode", "reading") } })) {
                            Text("Same as speech").tag("same")
                            ForEach(natural, id: \.id) { Text($0.name).tag($0.id) }
                        }
                    }
                }
            }
        }
    }
}

struct OtherLanguage {
    struct Voice { let id: String; let name: String; let language: String }
    let code: String
    let name: String
    let voices: [Voice]
}

/// One language: its voice (Automatic is the best installed one) and its own rate (the main rate until changed).
struct OtherLanguageRow: View {
    @EnvironmentObject var model: Model
    let language: OtherLanguage
    private var chosenVoices: [String: String] { model.get("speech", "languageVoices") as? [String: String] ?? [:] }
    private var rates: [String: Double] {
        let raw = model.get("speech", "languageRates") as? [String: Any] ?? [:]
        return raw.compactMapValues { ($0 as? NSNumber)?.doubleValue }
    }
    private var mainRatePercent: Double { ((model.get("speech", "rate") as? NSNumber)?.doubleValue ?? 0.55) * 100 }
    private var voiceChoice: Binding<String> {
        Binding(get: { chosenVoices[language.code] ?? "" }, set: { chosen in
            var all = chosenVoices
            if chosen.isEmpty { all.removeValue(forKey: language.code) } else { all[language.code] = chosen }
            model.set("speech", "languageVoices", all)
        })
    }
    private var ratePercent: Binding<Double> {
        Binding(get: { (rates[language.code] ?? (mainRatePercent / 100)) * 100 }, set: { percent in
            var all = rates
            all[language.code] = (percent / 100 * 100).rounded() / 100
            model.set("speech", "languageRates", all)
        })
    }
    var body: some View {
        Picker("\(language.name) voice", selection: voiceChoice) {
            Text("Automatic\(language.voices.first.map { ": \($0.name)" } ?? "")").tag("")
            ForEach(language.voices, id: \.id) { voice in Text("\(voice.name), \(voice.language)").tag(voice.id) }
        }
        Slider(value: ratePercent, in: 10...100, step: 5) { Text("\(language.name) rate") }
            .accessibilityValue(rates[language.code] == nil ? String(localized: "\(String(Int(ratePercent.wrappedValue))), same as the main voice", comment: "A language's speech rate, when it is the main voice's") : "\(Int(ratePercent.wrappedValue))")
    }
}

/// Braille: starts with the one setting that had no control once the menu lost its settings (#27, 22 Oct 2026); the
/// rest of braille's settings, still in Tools, join it in their own change.
struct BrailleView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        Form {
            Picker("Panning moves the cursor", selection: model.string("braille", "panMovesCaret", "line")) {
                Text("Line by line").tag("line"); Text("To the text shown").tag("window"); Text("Off").tag("off")
            }
            Text("Panning on to another line moves the caret there, so the arrows carry on from what was read. Tethered to review, panning moves only the review cursor.").font(.caption)
        }.formStyle(.grouped).navigationTitle("Braille")
    }
}

struct ItemsView: View {
    @EnvironmentObject var model: Model
    /// "everywhere", or the bundle identifier of the app the list is for.
    @State private var scope = "everywhere"
    // The verbosity manager (27 Oct 2026): what is said about an item, in order, each piece on or off; one list for
    // everywhere and one for the app last in front, kept apart. The three old switches (help text, shortcut,
    // position) are rows of this list now. The names match Config.Verbosity.titles.
    private static let pieces = ["name", "role", "value", "state", "description", "shortcut", "position", "level"]
    private static var titles: [String: String] {
        ["name": String(localized: "Name", comment: "A piece of an item's announcement, in the reading order"), "role": String(localized: "Kind, such as button or link", comment: "A piece of an item's announcement, in the reading order"),
         "value": String(localized: "Value", comment: "A piece of an item's announcement, in the reading order"), "state": String(localized: "State, such as checked or expanded", comment: "A piece of an item's announcement, in the reading order"),
         "description": String(localized: "Help text", comment: "A piece of an item's announcement, in the reading order"), "shortcut": String(localized: "Keyboard shortcut", comment: "A piece of an item's announcement, in the reading order"),
         "position": String(localized: "Position, such as 3 of 10", comment: "A piece of an item's announcement, in the reading order"), "level": String(localized: "Level, in a tree or outline", comment: "A piece of an item's announcement, in the reading order")]
    }
    private var frontApp: (bundle: String, name: String)? {
        guard let d = model.special("_frontApp") as? [String: Any], let b = d["bundle"] as? String, let n = d["name"] as? String else { return nil }
        return (b, n)
    }
    private var everywhere: [String: Any] { model.get("presentation", "verbosity") as? [String: Any] ?? [:] }
    private var byApp: [String: Any] { model.get("presentation", "verbosityByApp") as? [String: Any] ?? [:] }
    private var ownList: Bool { scope == "everywhere" || byApp[scope] != nil }
    private var current: [String: Any] { scope == "everywhere" ? everywhere : (byApp[scope] as? [String: Any] ?? everywhere) }
    private var order: [String] {
        var o = (current["order"] as? [String] ?? []).filter { Self.pieces.contains($0) }
        for p in Self.pieces where !o.contains(p) { o.append(p) }
        return o
    }
    private var off: [String] { current["off"] as? [String] ?? [] }
    private func save(order: [String], off: [String]) {
        let v: [String: Any] = ["order": order, "off": off]
        if scope == "everywhere" { model.set("presentation", "verbosity", v) } else { var d = byApp; d[scope] = v; model.set("presentation", "verbosityByApp", d) }
    }
    private func move(_ piece: String, by delta: Int) {
        var o = order
        guard let i = o.firstIndex(of: piece), o.indices.contains(i + delta) else { return }
        o.swapAt(i, i + delta)
        save(order: o, off: off)
    }
    var body: some View {
        Form {
            Section("What is said about an item, in order") {
                Picker("For", selection: $scope) {
                    Text("Everywhere").tag("everywhere")
                    if let f = frontApp { Text(f.name).tag(f.bundle) }
                }
                if scope != "everywhere", !ownList {
                    Text("Using the everywhere list. A change here starts a list for this app.")
                }
                ForEach(Array(order.enumerated()), id: \.element) { i, piece in
                    let title = Self.titles[piece] ?? piece
                    HStack {
                        Toggle(title, isOn: Binding(get: { !off.contains(piece) }, set: { on in
                            var o = off.filter { $0 != piece }; if !on { o.append(piece) }; save(order: order, off: o)
                        }))
                        Spacer()
                        Button("Up") { move(piece, by: -1) }.disabled(i == 0).accessibilityLabel("Move \(title) up")
                        Button("Down") { move(piece, by: 1) }.disabled(i == order.count - 1).accessibilityLabel("Move \(title) down")
                    }
                }
                if scope != "everywhere", ownList {
                    Button("Use the everywhere list for this app") { var d = byApp; d[scope] = nil; model.set("presentation", "verbosityByApp", d) }
                }
            }
            // Another app came to the front while the list was for the one before: back to everywhere, so the controls
            // never edit an app the picker no longer names (a code review, 27 Oct 2026).
            .onChange(of: frontApp?.bundle) { _, now in if scope != "everywhere", scope != now { scope = "everywhere" } }
            Toggle("Hints after a pause", isOn: model.bool("presentation", "speakHints"))
            Toggle("Say which plugin an app has as it comes to the front", isOn: model.bool("presentation", "announcePlugins"))
            Picker("Heading, link and button: when to say them", selection: model.string("documentFormatting", "roleOrder", "auto")) {
                Text("By keyboard style").tag("auto"); Text("Before the words, as NVDA").tag("before"); Text("After the words, as VoiceOver").tag("after")
            }
        }.formStyle(.grouped).navigationTitle("Item details")
    }
}

struct DocumentsView: View {
    @EnvironmentObject var model: Model
    private let kinds: [(String, String)] = [
        ("headings", String(localized: "Headings", comment: "A kind of element in Documents settings")), ("links", String(localized: "Links", comment: "A kind of element in Documents settings")),
        ("lists", String(localized: "Lists", comment: "A kind of element in Documents settings")), ("tables", String(localized: "Tables", comment: "A kind of element in Documents settings")),
        ("landmarks", String(localized: "Landmarks", comment: "A kind of element in Documents settings")), ("graphics", String(localized: "Graphics", comment: "A kind of element in Documents settings")),
        ("blockQuotes", String(localized: "Block quotes", comment: "A kind of element in Documents settings")), ("spellingErrors", String(localized: "Spelling errors", comment: "A kind of element in Documents settings"))]
    var body: some View {
        Form {
            ForEach(kinds, id: \.0) { k in
                Picker(k.1, selection: model.string("documentFormatting", k.0, "speech")) {
                    Text("Said").tag("speech"); Text("A sound").tag("tone"); Text("Nothing").tag("off")
                }
            }
            Toggle("Say heading levels", isOn: model.bool("documentFormatting", "reportHeadingLevel"))
            Section("Tables") {
                Toggle("Row and column headers", isOn: model.bool("documentFormatting", "tableHeaders"))
                Toggle("Cell positions", isOn: model.bool("documentFormatting", "tableCellCoordinates"))
            }
            Section("Fonts, said as the caret moves into new formatting") {
                Toggle("Font name", isOn: model.bool("documentFormatting", "reportFontName"))
                Toggle("Font size", isOn: model.bool("documentFormatting", "reportFontSize"))
                Toggle("Bold, italic and underline", isOn: model.bool("documentFormatting", "reportFontAttributes"))
            }
        }.formStyle(.grouped).navigationTitle("Documents")
    }
}

struct WebPagesView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        Form {
            Toggle("Type into a field as soon as it has the focus", isOn: model.bool("virtualBuffers", "autoFocusMode"))
            Toggle("Automatic focus mode for caret movement", isOn: model.bool("virtualBuffers", "autoPassThroughOnCaretMove"))
            Toggle("Read a page through as it opens", isOn: model.bool("virtualBuffers", "autoSayAllOnPageLoad"))
            Toggle("Single-letter keys go round the page", isOn: model.bool("virtualBuffers", "wrapQuickNav"))
            Toggle("Links and buttons in the line, as on screen", isOn: model.bool("virtualBuffers", "screenLayout"))
            Toggle("Name undescribed pictures by their file name", isOn: model.bool("virtualBuffers", "imageFileNames"))
            Slider(value: model.number("virtualBuffers", "maxLineLength"), in: 40...250, step: 10) { Text("Longest line") }
                .accessibilityValue("\(Int(model.number("virtualBuffers", "maxLineLength").wrappedValue)) characters")
        }.formStyle(.grouped).navigationTitle("Web pages")
    }
}

struct RecognitionView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        Form {
            Toggle("Recognise again when the screen changes, while a result is open", isOn: model.bool("recognition", "autoRefresh"))
            Text("The window is looked at each second; when it has changed, what is new is read.").font(.caption)
            Toggle("Read the whole result as it opens", isOn: model.bool("recognition", "autoSayAll"))
            // macOS 26 and later only: earlier, recognition reads text alone (ScreenInterface needs Vision's newer readers).
            if #available(macOS 26.0, *) {
                Text("Press the screen recognition key twice (VO-Shift-Y, or TurnOver R) for the window's controls: each row is one, such as \"Save, button\", and Return clicks it. Pressed once, it reads the text.").font(.caption)
            }
            Toggle("After Return clicks something, recognise again", isOn: model.bool("recognition", "refreshAfterClick"))
            Text("The screen that follows a click is read without pressing the key again; off, the result closes after the click.").font(.caption)
        }.formStyle(.grouped).navigationTitle("Screen recognition")
    }
}

struct OtherAppsView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        Form { SpeechPermissions() }.formStyle(.grouped).navigationTitle("Other apps' speech")
    }
}

struct SpeechPermissions: View {
    @EnvironmentObject var model: Model
    private var apps: [(id: String, name: String, allowed: Bool)] {
        ((model.special("_speechPortApps") as? [[String: Any]]) ?? []).compactMap { d in
            guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
            return (id, name, d["allowed"] as? Bool ?? false)
        }
    }
    var body: some View {
        Section("Steam") {
            Toggle("Read Steam's Big Picture", isOn: model.bool("games", "readBigPictureChosen"))
                .accessibilityLabel("Read Steam's Big Picture")
                .accessibilityHint("Makes Steam open a debugging port on this Mac while it runs, which other programs here could use too.")
            Text("Big Picture makes Steam open a debugging port on this Mac while it runs, which other programs here could use too. Off removes it. Steam needs restarting after this is turned on.").font(.caption)
            Button("Restart Steam") { model.setSpecial("_restartSteam", true) }
        }
        if !apps.isEmpty {
            Section("Apps allowed to request speech") {
                ForEach(apps, id: \.id) { a in
                    Toggle(a.name, isOn: Binding(get: { a.allowed }, set: { on in model.setSpecial("_speechPortAllowed", ["id": a.id, "allowed": on]) }))
                }
                Text("Allowed: it can make TurnOver speak while it is the app in front.").font(.caption)
            }
        } else {
            Text("No app has asked to speak through TurnOver yet.").font(.caption)
        }
    }
}

struct GeneralView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        Form {
            Section("Starting") {
                Toggle("Open TurnOver at login", isOn: model.bool("general", "openAtLogin"))
                Toggle("Show TurnOver in the menu bar", isOn: model.bool("general", "showInMenuBar"))
            }
            Section("Alerts") {
                Toggle("Read notifications from other apps", isOn: model.bool("presentation", "reportNotifications"))
                Toggle("Read changes on screen as they happen", isOn: model.bool("presentation", "reportDynamicContentChanges"))
            }
            Picker("Screen Curtain while TurnOver reads", selection: model.string("general", "screenCurtain", "follow")) {
                Text("The same as VoiceOver's").tag("follow"); Text("Always on").tag("on"); Text("Off").tag("off")
            }
        }.formStyle(.grouped).navigationTitle("General")
    }
}

/// Everything TurnOver plays, in one place (2 Nov 2026), as NVDA's Audio panel: whose sounds, the hand-over,
/// progress bars, and other apps' sound lowered while TurnOver speaks. Audio graphs will join them.
struct SoundsView: View {
    @EnvironmentObject var model: Model
    /// What you hear as TurnOver takes over and hands back: two flags in the file, one choice here.
    private var handOver: Binding<String> {
        Binding(get: {
            if model.get("general", "handOverNothing") as? Bool == true { return "nothing" }
            if model.get("general", "handOverChimes") as? Bool == true { return "sound" }
            return "words"
        }, set: { v in
            model.set("general", "handOverNothing", v == "nothing")
            model.set("general", "handOverChimes", v == "sound")
        })
    }
    /// Whose sounds: the file keeps "" until one is chosen, so the pop-up shows what plays meanwhile, as TurnOver works it
    /// out (Config.General.effectiveSounds; it showed nothing chosen, a review, 2 Nov 2026).
    private var whose: Binding<String> {
        Binding(get: {
            let s = model.get("general", "sounds") as? String ?? ""
            let shown = s.isEmpty ? model.special("_effectiveSounds") as? String ?? "voiceover" : s
            // A sound set whose folder has gone plays TurnOver's own sounds, so the pop-up shows that (the file keeps the choice).
            return shown.hasPrefix("set:") && !soundSets.contains(String(shown.dropFirst(4))) ? "turnover" : shown
        }, set: { model.set("general", "sounds", $0) })
    }
    /// The folders found in the sound sets folder, as of when the pane opened.
    private var soundSets: [String] { model.special("_soundSets") as? [String] ?? [] }
    var body: some View {
        Form {
            Picker("Whose sounds", selection: whose) {
                Text("VoiceOver's").tag("voiceover"); Text("TurnOver's").tag("turnover")
                ForEach(soundSets, id: \.self) { name in Text(name).tag("set:" + name) }
            }
            HStack {
                Button("Open the sound sets folder") { model.setSpecial("_openSoundSets", true) }
                    .accessibilityLabel("Open the sound sets folder")
                Button("Make a starter set") { model.setSpecial("_makeStarterSet", true) }
                    .accessibilityLabel("Make a starter set")
            }
            Text("Your own sound sets: a folder of audio files, one for each event, named for the event. A set's sounds play where it has a file, and TurnOver's own where it has none. Make a starter set to see the names.").font(.caption)
            Text("VoiceOver's: VoiceOver's own sounds where it has one, such as links and boundaries, and TurnOver's set for the rest. TurnOver's: its set throughout.").font(.caption)
            Toggle("Sounds as I move and press", isOn: model.bool("general", "navigationSounds"))
            Picker("When TurnOver takes over from VoiceOver", selection: handOver) {
                Text("Words").tag("words"); Text("A sound").tag("sound"); Text("Nothing").tag("nothing")
            }
            Picker("Progress bars", selection: model.string("presentation", "progressBars", "beep")) {
                Text("Beep").tag("beep"); Text("Speak the percentage").tag("speak"); Text("Beep and speak").tag("both"); Text("Off").tag("off")
            }
            Picker("Lower other sounds while TurnOver speaks", selection: model.string("speech", "ducking", "off")) {
                Text("No").tag("off"); Text("While speaking").tag("speech"); Text("Always").tag("always")
            }
        }.formStyle(.grouped).navigationTitle("Sounds")
            .onAppear { model.setSpecial("_refreshSoundSets", true) }
    }
}

/// TurnOver is on or off; VoiceOver is on or off. The two things that relate them live here, and the experimental
/// readers per app, folded away (22 Oct 2026; last in the list, the place for the things most people never touch).
struct ReadersView: View {
    @EnvironmentObject var model: Model
    private var coexist: Binding<Bool> {
        Binding(get: { model.special("_coexist") as? Bool ?? false }, set: { model.setSpecial("_coexist", $0) })
    }
    var body: some View {
        Form {
            if !coexist.wrappedValue {
                Section {
                    // Named and described for accessibility explicitly: the long label came through empty, read as "switch, on"
                    // with nothing said about what it does (25 Oct 2026), while the shorter one below was read.
                    // One switch for the two readers swapping (25 Oct 2026: a second, for the quit alone, said the same by halves).
                    Toggle("TurnOver and VoiceOver swap: one comes on as the other goes off", isOn: model.bool("applications", "swapWithVoiceOver"))
                        .accessibilityLabel("TurnOver and VoiceOver swap: one comes on as the other goes off")
                        .accessibilityHint("Off: each reader has its own switch and neither turns the other on or off; TurnOver is still quiet while VoiceOver is on.")
                    Text("On: TurnOver turns VoiceOver off as it starts and on as it quits, comes on when VoiceOver turns off and steps aside when VoiceOver comes on. Off: each reader has its own switch and neither turns the other on or off, for VoiceOver reading inside a virtual machine such as Parallels. Either way one reader speaks at a time: while VoiceOver is on, TurnOver is quiet.").font(.caption)
                }
            }
            // A plain section, not a disclosure group: the triangle took the focus but neither Return nor VO Space
            // opened it (28 Oct 2026: "I can't get into the experimental part").
            Section {
                if CoexistAvailability.isSupported {
                    Toggle("CoExist: VoiceOver stays running alongside TurnOver", isOn: coexist)
                    Text("Choose who speaks in Speech settings. VoiceOver handles password fields and system prompts. Changing CoExist restarts TurnOver. If macOS asks for audio permission while VoiceOver is muted, speech may stop.").font(.caption)
                }
                Toggle("Readers per app", isOn: model.bool("applications", "perAppReaders"))
                Text("A list of apps for each reader, a mode (TurnOver in its apps, everywhere, or VoiceOver everywhere), and switching between the readers as you change apps. The list is under Tools in the TurnOver menu while this is on. Off, TurnOver reads everywhere while it is on.").font(.caption)
            } header: {
                if CoexistAvailability.isSupported {
                    Text("Experimental: readers per app, CoExist")
                } else {
                    Text("Readers per app")
                }
            }
        }.formStyle(.grouped).navigationTitle("Screen reader behaviour")
    }
}

/// The window's manners (25 Oct 2026, an AppleVis reader's first evening with the window): Escape closes it, as it
/// closes TurnOver's menu; the app goes with its last window, and with TurnOver, instead of lingering with no window
/// where only a force quit found it.
final class SettingsAppDelegate: NSObject, NSApplicationDelegate {
    private var escapeMonitor: Any?
    /// Looks at which TurnOver was missing. Main-actor isolated; a static, since the timer's closure
    /// may not carry the delegate itself (Swift 6).
    @MainActor private static var turnOverGoneChecks = 0
    func applicationDidFinishLaunching(_ notification: Notification) {
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Escape with no modifier, outside a field being edited (there it cancels the edit) and with no menu open.
            guard let window = NSApp.keyWindow,
                  SettingsEscape.closesWindow(keyCode: event.keyCode, modifiers: event.modifierFlags,
                    editing: window.firstResponder is NSText, menuOpen: NSApp.mainMenu?.highlightedItem != nil) else { return event }
            window.performClose(nil)
            return nil
        }
        // TurnOver gone for four seconds: the window closes with it. An update's restart closes it too, which is wanted:
        // a window left open through an update showed TurnOver as off until reopened (build 22).
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated {
                // Either copy, the published TurnOver or TurnOver Developer (issue 248).
                let running = [ActiveReader.published, ActiveReader.developer].contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
                Self.turnOverGoneChecks = running ? 0 : Self.turnOverGoneChecks + 1
                if Self.turnOverGoneChecks >= 2 { NSApp.terminate(nil) }
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct TurnOverSettingsApp: App {
    @StateObject private var model = Model()
    @NSApplicationDelegateAdaptor(SettingsAppDelegate.self) private var delegate
    init() {
        // Tab reaches every control, pop-ups and sliders too, whatever the Mac's Keyboard navigation setting says: with
        // it off, a Tab through Speech met only the ducking pop-up (an AppleVis reader, 25 Oct 2026). This app's domain.
        UserDefaults.standard.set(2, forKey: "AppleKeyboardUIMode")
    }
    var body: some Scene {
        WindowGroup("TurnOver Settings") { ContentView().environmentObject(model) }
            .windowResizability(.contentSize)
    }
}
