// SPDX-License-Identifier: GPL-3.0-or-later
// Configuration (NVDA: config.conf). One JSON file; the names follow NVDA's
// sections where there is a counterpart so the User Guide reads across.
// ~/Library/Application Support/TurnOver/settings.json
import Foundation
import AVFoundation
import TurnOverSpeech

public enum SymbolLevel: Int, Codable, CaseIterable {
    case none = 0, some, most, all
    /// As spoken and shown.
    public var name: String {
        [String(localized: "none", comment: "A punctuation level"), String(localized: "some", comment: "A punctuation level"),
         String(localized: "most", comment: "A punctuation level"), String(localized: "all", comment: "A punctuation level")][rawValue]
    }
}

public enum ElementReport: String, Codable, CaseIterable {
    case speech, tone, off
    /// As spoken and shown.
    public var name: String {
        switch self {
        case .speech: return String(localized: "speech", comment: "How an element is reported: in words")
        case .tone: return String(localized: "tone", comment: "How an element is reported: a sound")
        case .off: return State.off.displayString
        }
    }
}

public enum TypingEcho: Int, Codable, CaseIterable {
    case off = 0, editControls, always
    /// As spoken and shown.
    public var name: String {
        [State.off.displayString, String(localized: "in edit controls", comment: "When typed characters or words are spoken"),
         String(localized: "always", comment: "When typed characters or words are spoken")][rawValue]
    }
}

public struct Config: Codable {
    public struct Speech: Codable {
        /// Use VoiceOver for TurnOver's announcements when VoiceOver is available.
        public var useVoiceOver = false
        /// Reed for an English Mac; elsewhere the system language's own voice (code review, 16 Oct 2026, item 33).
        public var voice = Speech.defaultVoice
        /// Which language TurnOver's Siri entry asks Read & Speak to render, even while another voice is in use.
        var siriPreference: String?
        // An imported Siri voice needs a manual choice because TurnOver cannot use VoiceOver's identifier.
        var siriImportNeedsChoice = false

        package func showsSiriVoiceMenu(activeVoice: String) -> Bool {
            siriImportNeedsChoice || AssistiveVoice.selectionID(activeVoice) == AssistiveVoice.id
        }

        package var siriRenderID: String {
            // A legacy or profile-supplied active Siri voice already specifies its language.
            if AssistiveVoice.selectionID(voice) != voice { return voice }
            return siriPreference ?? AssistiveVoice.id
        }
        package mutating func rememberSiri(_ id: String) {
            guard AssistiveVoice.selectionID(id) == AssistiveVoice.id else { return }
            siriPreference = id
            siriImportNeedsChoice = false
            if AssistiveVoice.selectionID(voice) == AssistiveVoice.id { voice = id }
        }
        nonisolated static let defaultVoice: String = {
            if AVSpeechSynthesisVoice.currentLanguageCode().hasPrefix("en") { return "com.apple.eloquence.en-GB.Reed" }
            return AVSpeechSynthesisVoice(language: nil)?.identifier ?? "com.apple.eloquence.en-GB.Reed"
        }()
        public var rate: Float = 0.55
        public var symbolLevel: SymbolLevel = .some
        public var sayCapForCapitals = true
        /// Speech volume in percent, 10 to 200. 100 is the voice as rendered, the level VoiceOver plays it at (the
        /// 3 dB make-up of 5 Oct 2026 rested on a mixer loss that isn't there; measured and removed 15 Oct).
        public var volume = 100
        /// NVDA's automatic language switching: text marked as another language is read with a voice for it.
        public var autoLanguageSwitching = true
        /// The voice chosen for each other language, by language code ("ar": a voice identifier).
        public var languageVoices: [String: String] = [:]
        /// A speech rate for each other language (0.1 to 1, as `rate`), when it should differ (a tester).
        public var languageRates: [String: Float] = [:]
        /// Where speech plays (VoiceOver Utility's Sound, NVDA's output device): a CoreAudio device UID, or empty
        /// for the Mac's default output, followed as it changes. A chosen device that is absent (headphones off)
        /// falls back to the default until it returns.
        public var outputDevice = ""
        /// NVDA's "capital pitch change": a capital letter said on its own (spelling, moving by character, typing) is
        /// raised by this percentage; 0 is off (a tester, 10 Oct 2026). Works with or without "cap".
        public var capitalPitch = 0
        /// VoiceOver's pitch change for deleted text: 0 says "deleted" before a deleted word; above 0, the deleted
        /// text is said that many percent lower instead, with no "deleted".
        public var deletedPitch = 0
        /// The voice's pitch on VoiceOver's scale, 0 to 1 with 0.5 the voice's own (copied from VoiceOver, 15 Oct 2026).
        public var pitch: Float = 0.5
        /// The pitch as the player's multiplier: 0 is half, 0.5 is 1, 1 is double.
        public var pitchMultiplier: Float { 0.5 * pow(4, min(1, max(0, pitch))) }
        /// NVDA's audio ducking: "off", "speech" (while TurnOver speaks) or "always" (Ducking.swift). Off, as in NVDA.
        public var ducking = "off"
        /// The voices the speech rotor (VO-Command-Shift, voice) steps through, by identifier; empty, every voice of the
        /// Mac's languages (18 Oct 2026: "just Alex and Eddy… rather than wading through all the novelty ones").
        public var rotorVoices: [String] = []
        var rotorSelection: [String] {
            var seen = Set<String>()
            return rotorVoices.map(AssistiveVoice.selectionID).filter { seen.insert($0).inserted }
        }
        /// Bass, middle and treble in decibels, -12 to 12, for the voice in use (SpeechEQ; 2 Nov 2026).
        public var bass = 0.0, middle = 0.0, treble = 0.0
        /// Each voice's own rate, volume and EQ, by voice (a Mac voice's identifier, or "external:" and a natural
        /// voice): kept as the voice is left and put back as it is chosen again (2 Nov 2026: "rate, volume,
        /// and the eq should be specific to each voice"). `rate`, `volume` and the EQ above are the voice in use's.
        public var voiceTunings: [String: VoiceTuning] = [:]
        public struct VoiceTuning: Codable, Equatable {
            public var rate: Float, volume: Int, bass: Double, middle: Double, treble: Double
        }
        /// Leaving one voice for another: the one left keeps what it has now; the one chosen gets back its own, or
        /// starts from these if it has none yet.
        public mutating func switchTuning(from old: String, to new: String) {
            guard old != new else { return }
            voiceTunings[old] = VoiceTuning(rate: rate, volume: volume, bass: bass, middle: middle, treble: treble)
            guard let t = voiceTunings[new] else { return }
            rate = t.rate; volume = t.volume; bass = t.bass; middle = t.middle; treble = t.treble
        }
        public init() {}
        // Each field falls back to its default, so a setting added later never resets the voice and rate.
        enum Keys: String, CodingKey { case useVoiceOver, voice, siriPreference, siriImportNeedsChoice, rate, symbolLevel, sayCapForCapitals, volume, autoLanguageSwitching, languageVoices, languageRates, outputDevice, capitalPitch, deletedPitch, ducking, pitch, rotorVoices, bass, middle, treble, voiceTunings }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            useVoiceOver = (try? c.decodeIfPresent(Bool.self, forKey: .useVoiceOver)) ?? useVoiceOver
            voice = (try? c.decodeIfPresent(String.self, forKey: .voice)) ?? voice
            if let id = try? c.decodeIfPresent(String.self, forKey: .siriPreference),
               AssistiveVoice.selectionID(id) == AssistiveVoice.id {
                siriPreference = id
            } else if AssistiveVoice.selectionID(voice) != voice {
                siriPreference = voice
            }
            siriImportNeedsChoice = (try? c.decodeIfPresent(Bool.self, forKey: .siriImportNeedsChoice)) ?? siriImportNeedsChoice
            rate = (try? c.decodeIfPresent(Float.self, forKey: .rate)) ?? rate
            symbolLevel = (try? c.decodeIfPresent(SymbolLevel.self, forKey: .symbolLevel)) ?? symbolLevel
            sayCapForCapitals = (try? c.decodeIfPresent(Bool.self, forKey: .sayCapForCapitals)) ?? sayCapForCapitals
            volume = (try? c.decodeIfPresent(Int.self, forKey: .volume)) ?? volume
            autoLanguageSwitching = (try? c.decodeIfPresent(Bool.self, forKey: .autoLanguageSwitching)) ?? autoLanguageSwitching
            languageVoices = (try? c.decodeIfPresent([String: String].self, forKey: .languageVoices)) ?? languageVoices
            languageRates = (try? c.decodeIfPresent([String: Float].self, forKey: .languageRates)) ?? languageRates
            outputDevice = (try? c.decodeIfPresent(String.self, forKey: .outputDevice)) ?? outputDevice
            capitalPitch = (try? c.decodeIfPresent(Int.self, forKey: .capitalPitch)) ?? capitalPitch
            deletedPitch = (try? c.decodeIfPresent(Int.self, forKey: .deletedPitch)) ?? deletedPitch
            pitch = (try? c.decodeIfPresent(Float.self, forKey: .pitch)) ?? pitch
            ducking = (try? c.decodeIfPresent(String.self, forKey: .ducking)) ?? ducking
            rotorVoices = (try? c.decodeIfPresent([String].self, forKey: .rotorVoices)) ?? rotorVoices
            rotorVoices = rotorSelection
            bass = (try? c.decodeIfPresent(Double.self, forKey: .bass)) ?? bass
            middle = (try? c.decodeIfPresent(Double.self, forKey: .middle)) ?? middle
            treble = (try? c.decodeIfPresent(Double.self, forKey: .treble)) ?? treble
            voiceTunings = (try? c.decodeIfPresent([String: VoiceTuning].self, forKey: .voiceTunings)) ?? voiceTunings
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(useVoiceOver, forKey: .useVoiceOver)
            try c.encode(voice, forKey: .voice); try c.encode(rate, forKey: .rate); try c.encode(symbolLevel, forKey: .symbolLevel)
            try c.encodeIfPresent(siriPreference, forKey: .siriPreference)
            if siriImportNeedsChoice { try c.encode(siriImportNeedsChoice, forKey: .siriImportNeedsChoice) }
            try c.encode(sayCapForCapitals, forKey: .sayCapForCapitals); try c.encode(volume, forKey: .volume)
            try c.encode(autoLanguageSwitching, forKey: .autoLanguageSwitching); try c.encode(languageVoices, forKey: .languageVoices)
            try c.encode(languageRates, forKey: .languageRates); try c.encode(outputDevice, forKey: .outputDevice)
            try c.encode(capitalPitch, forKey: .capitalPitch); try c.encode(deletedPitch, forKey: .deletedPitch); try c.encode(ducking, forKey: .ducking); try c.encode(pitch, forKey: .pitch)
            try c.encode(rotorSelection, forKey: .rotorVoices)
            try c.encode(bass, forKey: .bass); try c.encode(middle, forKey: .middle); try c.encode(treble, forKey: .treble)
            try c.encode(voiceTunings, forKey: .voiceTunings)
        }
        /// The EQ as the speech player takes it.
        public var eq: [Float] { [Float(bass), Float(middle), Float(treble)] }
    }
    public struct Keyboard: Codable {
        public var speakTypedCharacters: TypingEcho = .editControls
        public var speakTypedWords: TypingEcho = .off
        public var speakCommandKeys = false
        /// NVDA's multiPressTimeout: the same script again within this window is a repeat.
        public var multiPressTimeoutMs = 500
        /// NVDA's keyboard layout: "desktop" or "laptop". Macs are laptops.
        public var layout = "laptop"
        /// "New line" said on Return in a text field (asked for, 4 Oct 2026; a tester wanted it off).
        public var speakNewLine = true
        /// VoiceOver's Option key Commander: right Option with a letter runs a command (right Option T, the time).
        /// VO-Shift-K turns it off and on (12 Oct 2026).
        public var optionCommander = true
        /// The keypad (Keypad.swift): VoiceOver's NumPad Commander in the Mac style (off, as VoiceOver, until VO-Clear);
        /// NVDA's keypad commands in the Windows style (on, as NVDA with Num Lock off; Clear types numbers instead).
        public var numpadCommander = false
        public var keypadCommands = true
        public init() {}
        /// The user's own keys (UserGestures): key identifier → "script:<name>", "app:<bundle id>" or "none".
        public var userGestures: [String: String] = [:]
        enum Keys: String, CodingKey { case speakTypedCharacters, speakTypedWords, speakCommandKeys, multiPressTimeoutMs, layout, speakNewLine, userGestures, optionCommander, numpadCommander, keypadCommands }
        // Each setting falls back on its own, so adding one never resets the others.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            speakTypedCharacters = (try? c.decodeIfPresent(TypingEcho.self, forKey: .speakTypedCharacters)) ?? .editControls
            speakTypedWords = (try? c.decodeIfPresent(TypingEcho.self, forKey: .speakTypedWords)) ?? .off
            speakCommandKeys = (try? c.decodeIfPresent(Bool.self, forKey: .speakCommandKeys)) ?? false
            multiPressTimeoutMs = (try? c.decodeIfPresent(Int.self, forKey: .multiPressTimeoutMs)) ?? 500
            layout = (try? c.decodeIfPresent(String.self, forKey: .layout)) ?? "laptop"
            speakNewLine = (try? c.decodeIfPresent(Bool.self, forKey: .speakNewLine)) ?? true
            optionCommander = (try? c.decodeIfPresent(Bool.self, forKey: .optionCommander)) ?? true
            numpadCommander = (try? c.decodeIfPresent(Bool.self, forKey: .numpadCommander)) ?? false
            keypadCommands = (try? c.decodeIfPresent(Bool.self, forKey: .keypadCommands)) ?? true
            userGestures = (try? c.decodeIfPresent([String: String].self, forKey: .userGestures)) ?? [:]
            // Saved before the code name went (12 Oct 2026): "kb:bosun+n" is "kb:turnover+n"; "script:bosunMenu" is
            // "script:turnOverMenu".
            userGestures = Dictionary(userGestures.map { k, v in
                (k.replacingOccurrences(of: ":bosun+", with: ":turnover+"), v.replacingOccurrences(of: "bosunMenu", with: "turnOverMenu"))
            }, uniquingKeysWith: { a, _ in a })
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(speakTypedCharacters, forKey: .speakTypedCharacters); try c.encode(speakTypedWords, forKey: .speakTypedWords)
            try c.encode(speakCommandKeys, forKey: .speakCommandKeys); try c.encode(multiPressTimeoutMs, forKey: .multiPressTimeoutMs)
            try c.encode(layout, forKey: .layout); try c.encode(speakNewLine, forKey: .speakNewLine)
            try c.encode(userGestures, forKey: .userGestures); try c.encode(optionCommander, forKey: .optionCommander)
            try c.encode(numpadCommander, forKey: .numpadCommander); try c.encode(keypadCommands, forKey: .keypadCommands)
        }
    }
    public struct EditableText: Codable {
        /// NVDA's caretMoveTimeoutMs: how long a caret script waits for the caret to move.
        public var caretMoveTimeoutMs = 100
        public init() {}
        enum Keys: String, CodingKey { case caretMoveTimeoutMs }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            caretMoveTimeoutMs = (try? c.decodeIfPresent(Int.self, forKey: .caretMoveTimeoutMs)) ?? 100
        }
    }
    public struct VirtualBuffers: Codable {
        /// NVDA's maxLineLength: a browse mode line is at most this many characters.
        public var maxLineLength = 100
        /// NVDA's "Automatic say all on page load" (on by default in NVDA): a new page is read from where it starts.
        public var autoSayAllOnPageLoad = true
        /// Quick navigation (H, K, F…) carries on from the other end of the page, and says so (7 Oct 2026).
        public var wrapQuickNav = true
        /// NVDA's "Use screen layout": links and controls flow with the text as on screen; off, each is on a line of
        /// its own (a tester, 6 Oct 2026).
        public var screenLayout = true
        /// NVDA's "Automatic focus mode for focus changes": a field taking the focus switches to focus mode by itself;
        /// off, only TurnOver Space does (a tester, 6 Oct 2026).
        public var autoFocusMode = true
        /// Automatic focus mode when the virtual reading cursor reaches an interactive field.
        public var autoPassThroughOnCaretMove = true
        /// A picture with no description is read by its file name ("graphic, sunset beach"), as JAWS can; off, just
        /// "graphic" (a tester, AppleVis, 9 Oct 2026).
        public var imageFileNames = false
        public init() {}
        enum Keys: String, CodingKey { case maxLineLength, autoSayAllOnPageLoad, wrapQuickNav, screenLayout, autoFocusMode, autoPassThroughOnCaretMove, imageFileNames }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            maxLineLength = (try? c.decodeIfPresent(Int.self, forKey: .maxLineLength)) ?? 100
            autoSayAllOnPageLoad = (try? c.decodeIfPresent(Bool.self, forKey: .autoSayAllOnPageLoad)) ?? true
            wrapQuickNav = (try? c.decodeIfPresent(Bool.self, forKey: .wrapQuickNav)) ?? true
            screenLayout = (try? c.decodeIfPresent(Bool.self, forKey: .screenLayout)) ?? true
            autoFocusMode = (try? c.decodeIfPresent(Bool.self, forKey: .autoFocusMode)) ?? true
            autoPassThroughOnCaretMove = (try? c.decodeIfPresent(Bool.self, forKey: .autoPassThroughOnCaretMove)) ?? true
            imageFileNames = (try? c.decodeIfPresent(Bool.self, forKey: .imageFileNames)) ?? false
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(maxLineLength, forKey: .maxLineLength)
            try c.encode(autoSayAllOnPageLoad, forKey: .autoSayAllOnPageLoad)
            try c.encode(wrapQuickNav, forKey: .wrapQuickNav)
            try c.encode(screenLayout, forKey: .screenLayout)
            try c.encode(autoFocusMode, forKey: .autoFocusMode)
            try c.encode(autoPassThroughOnCaretMove, forKey: .autoPassThroughOnCaretMove)
            try c.encode(imageFileNames, forKey: .imageFileNames)
        }
    }
    /// Screen recognition (NVDA: the Windows OCR settings).
    public struct Recognition: Codable {
        /// NVDA's "Periodically refresh recognized content", by change rather than by the clock: while the result is
        /// open, a small picture of the window is taken each second, and when it differs the window is recognised
        /// again, the new rows said (3 Nov 2026: "or even if something on the screen changes"). Off by default,
        /// as in NVDA.
        public var autoRefresh = false
        /// NVDA's "Automatically say all on result".
        public var autoSayAll = false
        /// After Return clicks something in the result, recognise again instead of closing (28 Oct 2026: a
        /// dialog's OK, then the screen that follows, without pressing the key again). A feature for a whole build:
        /// hidden in 22.x (29 Oct 2026: "that's not a bug fix, it's a feature"), on for everyone from build 23
        /// (3 Nov 2026). Stored under a new name: 22.x wrote the old one as off in every settings file (a review).
        public var refreshAfterClick = true
        public init() {}
        enum Keys: String, CodingKey { case autoRefresh, autoSayAll, refreshAfterClick = "recogniseAgainAfterClick" }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            autoRefresh = (try? c.decodeIfPresent(Bool.self, forKey: .autoRefresh)) ?? false
            autoSayAll = (try? c.decodeIfPresent(Bool.self, forKey: .autoSayAll)) ?? false
            refreshAfterClick = (try? c.decodeIfPresent(Bool.self, forKey: .refreshAfterClick)) ?? true
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(autoRefresh, forKey: .autoRefresh); try c.encode(autoSayAll, forKey: .autoSayAll)
            try c.encode(refreshAfterClick, forKey: .refreshAfterClick)
        }
    }
    /// The rising tide: which applications TurnOver leads in; VoiceOver has the rest (NVDA: sleep mode, inverted).
    public struct Applications: Codable {
        // Word is a preview in the 1.0 beta, off until the user turns it on (TurnOver menu, Applications).
        public var leadBundles: [String] = ["com.apple.Safari", "com.apple.mail", "com.apple.Terminal"]
        /// TurnOver leads everywhere except the listed ones, instead of only in them.
        public var leadEverywhereElse = false
        /// Switch VoiceOver off and on by itself as the front application changes.
        public var automaticHandOver = true
        /// Who reads (wishlist 2, 13 Oct 2026; a tester, a tester a tester's report): "apps" (TurnOver in its apps,
        /// leadBundles), "everywhere" (TurnOver in every app but voiceOverBundles), "voiceover" (VoiceOver everywhere,
        /// TurnOver still running). Command Control Comma, A cycles them. Each mode keeps its own list.
        /// TurnOver everywhere by default (19 Oct 2026): VoiceOver keeps security, and any app can go back to
        /// it with Command Control Slash. A settings file that already has a mode keeps it.
        public var leadMode = "everywhere"
        /// The apps VoiceOver keeps when TurnOver reads everywhere.
        public var voiceOverBundles: [String] = []
        /// Explicit choices in Apps mode. Older lists omit both unoffered apps and apps given back to VoiceOver.
        public var voiceOverBundlesInAppsMode: [String] = []
        /// Direct apps (18 Oct 2026: "like a direct touch sort of thing"): every key goes straight to the app,
        /// VoiceOver never sees it, and TurnOver says nothing; for a game that speaks for itself. By bundle identifier,
        /// or "process:<name>" for a program without one (a Godot game run from Terminal). Command Control Comma, D.
        public var directApps: [String] = []
        /// Readers per app (experimental since 22 Oct 2026): the modes, the app lists and switching as apps change.
        /// Off, TurnOver is simply on or off and reads everywhere while on; VoiceOver is on or off by its own key.
        /// A settings file that already holds a list or a mode other than everywhere reads as on, so nobody's set-up
        /// changes with the build.
        public var perAppReaders = false
        /// TurnOver and VoiceOver swap: one comes on as the other goes off. TurnOver turns VoiceOver off as it starts and
        /// on as it quits, comes on when VoiceOver turns off and steps aside when VoiceOver comes on. Off, each reader
        /// has its own switch and neither turns the other on or off: a Mac with no reader on purpose, such as VoiceOver
        /// reading inside a virtual machine (23 Oct 2026). Either way one reader speaks at a time: while VoiceOver is
        /// on and running TurnOver is quiet (25 Oct 2026, when both talked). One switch since 25 Oct 2026: the quit had
        /// its own, which said the same thing by halves.
        public var swapWithVoiceOver = true
        public init() {}
        public static let leadModes = ["apps", "everywhere", "voiceover"]
        /// The mode in force: the chosen one with readers per app, everywhere without.
        public var effectiveLeadMode: String { perAppReaders ? leadMode : "everywhere" }
        /// The apps VoiceOver keeps, in force: none without readers per app.
        public var effectiveVoiceOverBundles: [String] { perAppReaders ? voiceOverBundles : [] }
        /// Whether readers switch as the front app changes: only with readers per app, and the switch on.
        public var switchesAsAppsChange: Bool { perAppReaders && automaticHandOver }
        /// Whether TurnOver takes over at launch: always without readers per app; with them, when switching is on.
        public var handsOverAtLaunch: Bool { !perAppReaders || automaticHandOver }
        /// Whether the saved lists give `bundle` to TurnOver in the current mode (not pins or games: LeadWatcher).
        public func listedForTurnOver(_ bundle: String) -> Bool {
            guard !LeadPolicy.prefersVoiceOver(bundle) else { return false }
            switch effectiveLeadMode {
            case "voiceover": return false
            case "everywhere": return !effectiveVoiceOverBundles.contains(bundle)
            default: return leadBundles.contains(bundle) && !explicitlyWithVoiceOver(bundle)
            }
        }
        public func explicitlyWithVoiceOver(_ bundle: String) -> Bool {
            effectiveLeadMode == "apps" && voiceOverBundlesInAppsMode.contains(bundle)
        }
        /// Saves `bundle` as TurnOver's or VoiceOver's in the current mode's own list (none in VoiceOver everywhere).
        public mutating func give(_ bundle: String, toTurnOver: Bool) {
            guard !LeadPolicy.prefersVoiceOver(bundle) else { return }
            switch leadMode {
            case "voiceover": return
            case "everywhere":
                voiceOverBundles.removeAll { $0 == bundle }
                if !toTurnOver { voiceOverBundles.append(bundle) }
            default:
                leadBundles.removeAll { $0 == bundle }
                voiceOverBundlesInAppsMode.removeAll { $0 == bundle }
                if toTurnOver { leadBundles.append(bundle) }
                else { voiceOverBundlesInAppsMode.append(bundle) }
            }
        }
        public static func leadModeName(_ m: String) -> String {
            m == "everywhere" ? String(localized: "TurnOver everywhere", comment: "Who reads: a mode")
                : m == "voiceover" ? String(localized: "VoiceOver everywhere", comment: "Who reads: a mode") : String(localized: "TurnOver in its apps", comment: "Who reads: a mode")
        }
        enum Keys: String, CodingKey { case leadBundles, leadEverywhereElse, automaticHandOver, leadMode, voiceOverBundles, voiceOverBundlesInAppsMode, directApps, perAppReaders, swapWithVoiceOver }
        // Each field falls back on its own: a new field must never wipe the list of apps TurnOver leads in (8 Oct 2026).
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            let d = Applications()
            leadBundles = (try? c.decodeIfPresent([String].self, forKey: .leadBundles)) ?? d.leadBundles
            leadEverywhereElse = (try? c.decodeIfPresent(Bool.self, forKey: .leadEverywhereElse)) ?? d.leadEverywhereElse
            automaticHandOver = (try? c.decodeIfPresent(Bool.self, forKey: .automaticHandOver)) ?? d.automaticHandOver
            voiceOverBundles = (try? c.decodeIfPresent([String].self, forKey: .voiceOverBundles)) ?? []
            voiceOverBundlesInAppsMode = (try? c.decodeIfPresent([String].self, forKey: .voiceOverBundlesInAppsMode)) ?? []
            directApps = (try? c.decodeIfPresent([String].self, forKey: .directApps)) ?? []
            if let m = try? c.decodeIfPresent(String.self, forKey: .leadMode) {
                leadMode = Applications.leadModes.contains(m) ? m : "apps"
            } else {
                // Settings from before the modes (code review, 13 Oct) had an "everywhere else" switch; it was never
                // honoured, so such a file starts in apps mode.
                leadMode = "apps"
            }
            swapWithVoiceOver = (try? c.decodeIfPresent(Bool.self, forKey: .swapWithVoiceOver)) ?? d.swapWithVoiceOver
            if let chosen = try? c.decodeIfPresent(Bool.self, forKey: .perAppReaders) {
                perAppReaders = chosen
            } else {
                // A set-up from before the switch that uses the lists keeps working as it did.
                let usesLists = leadMode != "everywhere" || !voiceOverBundles.isEmpty
                perAppReaders = usesLists
            }
        }
    }
    /// What is said about an item and in what order: the verbosity manager (27 Oct 2026). Eight pieces, each said
    /// or not, in the order given; one list for everywhere and one per app that differs (Mail: subject first).
    public struct Verbosity: Codable, Equatable, Sendable {
        public static let pieces = ["name", "role", "value", "state", "description", "shortcut", "position", "level"]
        /// What each piece is, for the Settings window.
        /// As the reading-order menu names the pieces (the Settings window's list has the same words).
        public static var titles: [String: String] {
            ["name": String(localized: "Name", comment: "A piece of an item's announcement, in the reading order"), "role": String(localized: "Kind, such as button or link", comment: "A piece of an item's announcement, in the reading order"),
                    "value": String(localized: "Value", comment: "A piece of an item's announcement, in the reading order"), "state": String(localized: "State, such as checked or expanded", comment: "A piece of an item's announcement, in the reading order"),
                    "description": String(localized: "Help text", comment: "A piece of an item's announcement, in the reading order"), "shortcut": String(localized: "Keyboard shortcut", comment: "A piece of an item's announcement, in the reading order"),
                    "position": String(localized: "Position, such as 3 of 10", comment: "A piece of an item's announcement, in the reading order"), "level": String(localized: "Level, in a tree or outline", comment: "A piece of an item's announcement, in the reading order")]
        }
        public var order: [String] = pieces
        public var off: [String] = []
        public init() {}
        public init(order: [String], off: [String]) { self.order = order; self.off = off; tidy() }
        public func says(_ piece: String) -> Bool { !off.contains(piece) }
        public mutating func set(_ piece: String, said: Bool) { off.removeAll { $0 == piece }; if !said { off.append(piece) } }
        /// Unknown pieces dropped, missing ones appended in the standard order, no piece twice.
        public mutating func tidy() {
            var seen: [String] = []
            for p in order where Self.pieces.contains(p) && !seen.contains(p) { seen.append(p) }
            for p in Self.pieces where !seen.contains(p) { seen.append(p) }
            order = seen
            off = off.filter { Self.pieces.contains($0) }
        }
        enum Keys: String, CodingKey { case order, off }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            order = (try? c.decodeIfPresent([String].self, forKey: .order)) ?? Self.pieces
            off = (try? c.decodeIfPresent([String].self, forKey: .off)) ?? []
            tidy()
        }
    }
    public struct Presentation: Codable {
        /// The three old switches read and write the everywhere list, so the code that asks them keeps working.
        public var reportObjectDescriptions: Bool { get { verbosity.says("description") } set { verbosity.set("description", said: newValue) } }
        public var reportKeyboardShortcuts: Bool { get { verbosity.says("shortcut") } set { verbosity.set("shortcut", said: newValue) } }
        /// (The old position switch covered the level too; it still sets both.)
        public var reportObjectPositionInformation: Bool { get { verbosity.says("position") } set { verbosity.set("position", said: newValue); verbosity.set("level", said: newValue) } }
        public var verbosity = Verbosity()
        public var verbosityByApp: [String: Verbosity] = [:]
        /// The list for an app (by bundle identifier), or the everywhere list.
        public func verbosity(for bundle: String?) -> Verbosity { bundle.flatMap { verbosityByApp[$0] } ?? verbosity }
        public var reportDynamicContentChanges = true
        /// VoiceOver's hints: after a pause on an item, what can be done with it ("Return opens its page"). On, as in
        /// VoiceOver, while people are learning TurnOver (7 Oct 2026).
        public var speakHints = true
        /// Notifications from other apps (a new message, a calendar alert) read as they appear, as VoiceOver and NVDA
        /// do (a tester, 6 Oct 2026).
        public var reportNotifications = true
        /// "Bambu Studio, with the Bambu Studio plugin" as an app with a plugin comes to the front (the plugin design notes 13).
        public var announcePlugins = true
        /// A progress bar as it moves (ProgressOutput, NVDA+U): "beep", "speak", "both" or "off". Beeps by
        /// default, as NVDA does (having heard them, 3 Nov 2026: "put the progress bar stuff in there").
        public var progressBars = "beep"
        /// What is under the mouse pointer read as the pointer moves, and the cursor taken there (VoiceOver's cursor
        /// following the mouse pointer; NVDA+M). Off until asked for: a nudged mouse would otherwise start speech.
        public var mouseTracking = false
        public init() {}
        enum Keys: String, CodingKey { case verbosity, verbosityByApp, reportObjectDescriptions, reportKeyboardShortcuts, reportObjectPositionInformation, reportDynamicContentChanges, speakHints, reportNotifications, announcePlugins, progressBars, mouseTracking }
        // Each setting falls back on its own: a settings file from before speakHints keeps the others.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            // A file from before the list (27 Oct 2026): its three switches become the list's off entries.
            if let v = try? c.decodeIfPresent(Verbosity.self, forKey: .verbosity) { verbosity = v } else {
                verbosity = Verbosity()
                reportObjectDescriptions = (try? c.decodeIfPresent(Bool.self, forKey: .reportObjectDescriptions)) ?? true
                reportKeyboardShortcuts = (try? c.decodeIfPresent(Bool.self, forKey: .reportKeyboardShortcuts)) ?? true
                reportObjectPositionInformation = (try? c.decodeIfPresent(Bool.self, forKey: .reportObjectPositionInformation)) ?? true
            }
            verbosityByApp = (try? c.decodeIfPresent([String: Verbosity].self, forKey: .verbosityByApp)) ?? [:]
            reportDynamicContentChanges = (try? c.decodeIfPresent(Bool.self, forKey: .reportDynamicContentChanges)) ?? true
            speakHints = (try? c.decodeIfPresent(Bool.self, forKey: .speakHints)) ?? true
            reportNotifications = (try? c.decodeIfPresent(Bool.self, forKey: .reportNotifications)) ?? true
            announcePlugins = (try? c.decodeIfPresent(Bool.self, forKey: .announcePlugins)) ?? true
            progressBars = (try? c.decodeIfPresent(String.self, forKey: .progressBars)).flatMap { ProgressOutput.modes.contains($0) ? $0 : nil } ?? "beep"
            mouseTracking = (try? c.decodeIfPresent(Bool.self, forKey: .mouseTracking)) ?? false
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(verbosity, forKey: .verbosity); try c.encode(verbosityByApp, forKey: .verbosityByApp)
            try c.encode(reportObjectDescriptions, forKey: .reportObjectDescriptions); try c.encode(reportKeyboardShortcuts, forKey: .reportKeyboardShortcuts)
            try c.encode(reportObjectPositionInformation, forKey: .reportObjectPositionInformation); try c.encode(reportDynamicContentChanges, forKey: .reportDynamicContentChanges)
            try c.encode(speakHints, forKey: .speakHints); try c.encode(reportNotifications, forKey: .reportNotifications)
            try c.encode(announcePlugins, forKey: .announcePlugins); try c.encode(progressBars, forKey: .progressBars)
            try c.encode(mouseTracking, forKey: .mouseTracking)
        }
    }
    public struct DocumentFormatting: Codable {
        public var reportFontName = false
        public var reportFontSize = false
        public var reportFontAttributes = false
        public var reportColor = false
        /// NVDA's element reporting, with VoiceOver's option of a sound instead of a word.
        public var headings: ElementReport = .speech
        public var reportHeadingLevel = true
        public var links: ElementReport = .speech
        public var lists: ElementReport = .speech
        public var landmarks: ElementReport = .speech
        public var tables: ElementReport = .speech
        public var graphics: ElementReport = .speech
        public var blockQuotes: ElementReport = .speech
        public var spellingErrors: ElementReport = .speech
        /// NVDA's table cell coordinates: "row 3, column 2" as you move between cells (a tester, 7 Oct 2026).
        public var tableCellCoordinates = true
        /// The row's and column's headers said as the caret moves into another row or column of a table (Word);
        /// off for just the cell (a tester, 8 Oct 2026).
        public var tableHeaders = true
        /// Where "heading level 1", "link", "button" go when reading: "before" the words (NVDA), "after" them
        /// (VoiceOver: "AppleVis, heading level 1"), or "auto", by the keyboard style (a tester T, 7 Oct 2026).
        public var roleOrder = "auto"
        /// The role and states come after the words.
        public var rolesAfterText: Bool { roleOrder == "after" || (roleOrder == "auto" && !config.general.windowsKeys) }
        public init() {}
        // Each setting falls back on its own, so a settings file from before one was added keeps the rest.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = DocumentFormatting.defaults
            func b(_ k: CodingKeys, _ v: Bool) -> Bool { (try? c.decodeIfPresent(Bool.self, forKey: k)) ?? v }
            func e(_ k: CodingKeys, _ v: ElementReport) -> ElementReport { (try? c.decodeIfPresent(ElementReport.self, forKey: k)) ?? v }
            reportFontName = b(.reportFontName, d.reportFontName); reportFontSize = b(.reportFontSize, d.reportFontSize)
            reportFontAttributes = b(.reportFontAttributes, d.reportFontAttributes); reportColor = b(.reportColor, d.reportColor)
            headings = e(.headings, d.headings); reportHeadingLevel = b(.reportHeadingLevel, d.reportHeadingLevel)
            links = e(.links, d.links); lists = e(.lists, d.lists); landmarks = e(.landmarks, d.landmarks); tables = e(.tables, d.tables)
            graphics = e(.graphics, d.graphics); blockQuotes = e(.blockQuotes, d.blockQuotes); spellingErrors = e(.spellingErrors, d.spellingErrors)
            tableCellCoordinates = b(.tableCellCoordinates, d.tableCellCoordinates)
            tableHeaders = b(.tableHeaders, d.tableHeaders)
            roleOrder = (try? c.decodeIfPresent(String.self, forKey: .roleOrder)) ?? d.roleOrder
        }
        static let defaults = DocumentFormatting()
    }
    /// Braille (NVDA's braille settings).
    public struct Braille: Codable {
        /// The output table's identifier; empty is the system's contracted table for the user's language.
        public var table = ""
        /// The word at the cursor in uncontracted braille (NVDA: expand to computer braille at the cursor).
        public var expandAtCursor = true
        /// Typing in contracted braille: each word is translated when it ends (space, Return). Off: letter by letter.
        public var contractedInput = true
        /// What is spoken while typing on the braille keyboard: "words", "characters", "both" or "off".
        public var inputEcho = "words"
        /// Messages and live text on the display (NVDA: show messages): "timeout", "indefinitely" (until a key) or "off".
        public var showMessages = "timeout"
        /// Seconds for each display's width of a message (NVDA: message timeout, 4).
        public var messageSeconds = 4
        /// NVDA's cursor settings: shown, blinking, how fast (ms), and its shape ("78" dots 7 and 8, "8", "all").
        public var showCursor = true
        public var blinkCursor = true
        public var blinkRateMs = 500
        public var cursorShape = "78"
        /// NVDA: avoid splitting words when possible (a window ends at a space, not in a word).
        public var wordWrap = true
        /// NVDA: show selection (dots 7 and 8 under selected text).
        public var showSelection = true
        /// NVDA: interrupt speech while scrolling.
        public var interruptSpeechWhileScrolling = true
        /// Look for a display paired over Bluetooth (macOS asks for Bluetooth permission the first time).
        public var bluetooth = false
        /// NVDA's tether (NVDA+Control+T): "auto" (the focus and caret, or TurnOver's own cursor), "focus", "review".
        public var tether = "auto"
        /// NVDA's braille mode (NVDA+Alt+T): "followCursors", or "speechOutput" (the display shows what is spoken).
        public var mode = "followCursors"
        /// NVDA's auto scroll (NVDA+Alt+K, L, J): seconds a window stays before the next.
        public var autoScrollSeconds = 3.0
        /// Panning on to another line moves the caret there ("line"), panning moves it to the start of each display's
        /// width ("window"), or panning leaves it where it was ("off").
        public var panMovesCaret = "line"
        public init() {}
        enum Keys: String, CodingKey { case table, expandAtCursor, contractedInput, inputEcho, showMessages, messageSeconds, showCursor, blinkCursor, blinkRateMs, cursorShape, wordWrap, showSelection, interruptSpeechWhileScrolling, bluetooth, tether, mode, autoScrollSeconds, panMovesCaret }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            table = (try? c.decodeIfPresent(String.self, forKey: .table)) ?? ""
            expandAtCursor = (try? c.decodeIfPresent(Bool.self, forKey: .expandAtCursor)) ?? true
            contractedInput = (try? c.decodeIfPresent(Bool.self, forKey: .contractedInput)) ?? true
            inputEcho = (try? c.decodeIfPresent(String.self, forKey: .inputEcho)) ?? "words"
            showMessages = (try? c.decodeIfPresent(String.self, forKey: .showMessages)) ?? "timeout"
            messageSeconds = (try? c.decodeIfPresent(Int.self, forKey: .messageSeconds)) ?? 4
            showCursor = (try? c.decodeIfPresent(Bool.self, forKey: .showCursor)) ?? true
            blinkCursor = (try? c.decodeIfPresent(Bool.self, forKey: .blinkCursor)) ?? true
            blinkRateMs = (try? c.decodeIfPresent(Int.self, forKey: .blinkRateMs)) ?? 500
            cursorShape = (try? c.decodeIfPresent(String.self, forKey: .cursorShape)) ?? "78"
            wordWrap = (try? c.decodeIfPresent(Bool.self, forKey: .wordWrap)) ?? true
            showSelection = (try? c.decodeIfPresent(Bool.self, forKey: .showSelection)) ?? true
            interruptSpeechWhileScrolling = (try? c.decodeIfPresent(Bool.self, forKey: .interruptSpeechWhileScrolling)) ?? true
            bluetooth = (try? c.decodeIfPresent(Bool.self, forKey: .bluetooth)) ?? false
            tether = (try? c.decodeIfPresent(String.self, forKey: .tether)) ?? "auto"
            mode = (try? c.decodeIfPresent(String.self, forKey: .mode)) ?? "followCursors"
            autoScrollSeconds = (try? c.decodeIfPresent(Double.self, forKey: .autoScrollSeconds)) ?? 3.0
            panMovesCaret = (try? c.decodeIfPresent(String.self, forKey: .panMovesCaret)) ?? "line"
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(table, forKey: .table); try c.encode(expandAtCursor, forKey: .expandAtCursor)
            try c.encode(contractedInput, forKey: .contractedInput); try c.encode(inputEcho, forKey: .inputEcho)
            try c.encode(showMessages, forKey: .showMessages); try c.encode(messageSeconds, forKey: .messageSeconds)
            try c.encode(showCursor, forKey: .showCursor); try c.encode(blinkCursor, forKey: .blinkCursor); try c.encode(blinkRateMs, forKey: .blinkRateMs)
            try c.encode(cursorShape, forKey: .cursorShape); try c.encode(wordWrap, forKey: .wordWrap); try c.encode(showSelection, forKey: .showSelection)
            try c.encode(interruptSpeechWhileScrolling, forKey: .interruptSpeechWhileScrolling); try c.encode(bluetooth, forKey: .bluetooth)
            try c.encode(tether, forKey: .tether); try c.encode(mode, forKey: .mode); try c.encode(autoScrollSeconds, forKey: .autoScrollSeconds)
            try c.encode(panMovesCaret, forKey: .panMovesCaret)
        }
    }
    /// Plugins that come from outside TurnOver's own library (16 Nov 2026): NVDA's add-on store, and the credit name for a conversion.
    public struct PluginSources: Codable {
        /// TurnOver's plugin tool may ask NVDA's add-on store for its list and download an add-on the person chooses. Off until a person
        /// says yes in the question the first use asks, and off again with the same toggle. Nothing about the person or the Mac is sent.
        public var connectToNVDAStore = false
        /// Who is credited as having converted an NVDA add-on: asked once, kept here, written into the plugin and shown at approval.
        public var convertedBy = ""
        public init() {}
        enum Keys: String, CodingKey { case connectToNVDAStore, convertedBy }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            connectToNVDAStore = (try? c.decodeIfPresent(Bool.self, forKey: .connectToNVDAStore)) ?? false
            convertedBy = (try? c.decodeIfPresent(String.self, forKey: .convertedBy)) ?? ""
        }
    }
    public var general = General()
    public var speech = Speech()
    public var keyboard = Keyboard()
    public var editableText = EditableText()
    public var presentation = Presentation()
    public var virtualBuffers = VirtualBuffers()
    public var applications = Applications()
    public var documentFormatting = DocumentFormatting()
    public var braille = Braille()
    public var recognition = Recognition()
    /// Steam and CrossOver games speaking through TurnOver (Games.swift; this Mac only).
    public var games = Games()
    public var pluginSources = PluginSources()
    /// Per-application settings, by bundle identifier, as the app module defines them.
    public var apps: [String: [String: String]] = [:]

    public func appSetting(_ bundle: String, _ key: String, default d: String) -> String { apps[bundle]?[key] ?? d }
    public mutating func setAppSetting(_ bundle: String, _ key: String, _ value: String) { apps[bundle, default: [:]][key] = value }

    public init() {}

    /// A settings file written by an older TurnOver lacks the sections added since; each one falls back
    /// to its defaults instead of the whole file being thrown away (which lost the owner's rate once). Keys it has
    /// that are gone ("addons", the add-on loader's list) are ignored.
    enum Keys: String, CodingKey { case general, speech, keyboard, editableText, presentation, virtualBuffers, applications, documentFormatting, braille, recognition, games, pluginSources, apps }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        general = (try? c.decodeIfPresent(General.self, forKey: .general)) ?? General()
        speech = (try? c.decodeIfPresent(Speech.self, forKey: .speech)) ?? Speech()
        keyboard = (try? c.decodeIfPresent(Keyboard.self, forKey: .keyboard)) ?? Keyboard()
        editableText = (try? c.decodeIfPresent(EditableText.self, forKey: .editableText)) ?? EditableText()
        presentation = (try? c.decodeIfPresent(Presentation.self, forKey: .presentation)) ?? Presentation()
        virtualBuffers = (try? c.decodeIfPresent(VirtualBuffers.self, forKey: .virtualBuffers)) ?? VirtualBuffers()
        applications = (try? c.decodeIfPresent(Applications.self, forKey: .applications)) ?? Applications()
        documentFormatting = (try? c.decodeIfPresent(DocumentFormatting.self, forKey: .documentFormatting)) ?? DocumentFormatting()
        braille = (try? c.decodeIfPresent(Braille.self, forKey: .braille)) ?? Braille()
        recognition = (try? c.decodeIfPresent(Recognition.self, forKey: .recognition)) ?? Recognition()
        games = (try? c.decodeIfPresent(Games.self, forKey: .games)) ?? Games()
        pluginSources = (try? c.decodeIfPresent(PluginSources.self, forKey: .pluginSources)) ?? PluginSources()
        apps = (try? c.decodeIfPresent([String: [String: String]].self, forKey: .apps)) ?? [:]
    }

    public static var url: URL {
        AppPaths.file("settings.json")
    }

    /// Set once this process has read the user's settings. Only then may it write them: the plugin tool, which
    /// never loads them, saved its built-in defaults over the user's (voice, rate, verbosity, keyboard style, apps) when
    /// listing plugins (13 Oct 2026).
    nonisolated(unsafe) public static var loaded = false
    /// Saving is TurnOver's alone: the app sets this before it starts; tools and tests never write the settings, even
    /// after reading them (the code review, 13 Oct 2026: turnover-coretest and explain load them, then could save).
    nonisolated(unsafe) public static var persists = false

    /// A copy a day in settings-history (the first of each day; the last 7 days kept): a bad write noticed late, after
    /// restarts, can still be undone (the code review, 13 Oct 2026).
    static func keepDailyCopy(_ data: Data, beside url: URL) {
        let dir = url.deletingLastPathComponent().appendingPathComponent("settings-history", isDirectory: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let today = dir.appendingPathComponent("settings-\(f.string(from: Date())).json")
        let fm = FileManager.default
        guard !fm.fileExists(atPath: today.path) else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: today, options: .atomic)
        let all = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("settings-") }.sorted()
        for old in all.dropLast(7) { try? fm.removeItem(at: dir.appendingPathComponent(old)) }
    }

    /// The onboarding defaults are only used when there is no settings file (10 Dec 2026, build 26).
    public static func load(initial: Config = Config()) -> Config {
        loaded = true
        return load(from: url, initial: initial, persists: persists)
    }

    package static func load(from location: URL, initial: Config, persists: Bool) -> Config {
        let initialSettings: Config
        do {
            if let data = try currentBytes(at: location) {
                if let saved = try? JSONDecoder().decode(Config.self, from: data) {
                    if persists { keepDailyCopy(data, beside: location) }
                    return saved
                }
                initialSettings = Config()
            } else { initialSettings = initial }
        } catch {
            Log.warning("settings: couldn't read the original; left it in place: \(error.localizedDescription)")
            return Config()
        }
        if persists {
            do { try write(initialSettings, to: location) }
            catch { Log.warning("settings: replacement failed: \(error.localizedDescription)") }
        }
        return initialSettings
    }

    private static func currentBytes(at location: URL) throws -> Data? {
        do { return try Data(contentsOf: location) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            // An unreadable file (including a broken link) isn't a first launch.
            do { _ = try FileManager.default.attributesOfItem(atPath: location.path) }
            catch let attributesError as NSError where attributesError.domain == NSCocoaErrorDomain &&
                [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(attributesError.code) { return nil }
            throw error
        }
    }

    package static func write(_ settings: Config, to location: URL, recoveryURL: (() -> URL)? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        let directory = location.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let old = try currentBytes(at: location), old != data {
            if (try? JSONDecoder().decode(Config.self, from: old)) == nil {
                let preserved = recoveryURL?() ?? directory.appendingPathComponent("settings-broken-\(UUID().uuidString).json")
                try old.write(to: preserved, options: .withoutOverwriting)
                guard try Data(contentsOf: preserved) == old else { throw CocoaError(.fileReadCorruptFile) }
                Log.warning("settings: couldn't decode the original; preserved as \(preserved.lastPathComponent)")
            } else {
                let previous = directory.appendingPathComponent("settings-previous.json")
                try old.write(to: previous, options: .atomic)
                guard try Data(contentsOf: previous) == old else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        try data.write(to: location, options: .atomic)
        guard try Data(contentsOf: location) == data else { throw CocoaError(.fileReadCorruptFile) }
        keepDailyCopy(data, beside: location)
    }

    public func save() {
        // Preserve the dispatch used by existing callers that save using a captured value.
        guard Thread.isMainThread else { let copy = self; DispatchQueue.main.async { copy.save() }; return }
        _ = saveVerified()
    }

    @discardableResult
    func saveVerified() -> Bool {
        guard Config.loaded, Config.persists else {
            Log.warning("settings: not saved: only TurnOver itself writes them (this is a tool or a test)")
            return false
        }
        defer { KeySettings.refresh() }
        do {
            let payload = try SettingsProfiles.forSaving(self)
            if let profile = payload.profile {
                do {
                    try profile.next.write(to: profile.url, options: .atomic)
                    guard try Data(contentsOf: profile.url) == profile.next else { throw CocoaError(.fileReadCorruptFile) }
                    try Config.write(payload.normal, to: Config.url)
                } catch {
                    do { try profile.previous.write(to: profile.url, options: .atomic) }
                    catch { Log.error("settings: profile rollback failed: \(error.localizedDescription)") }
                    throw error
                }
            } else { try Config.write(payload.normal, to: Config.url) }
            return true
        } catch {
            Log.warning("settings: not saved: \(error.localizedDescription)")
            return false
        }
    }

}

/// The live configuration (NVDA: config.conf). Written on the main thread; read from any (the script lookup
/// queue runs availability checks that read it), so each read and write takes a lock: a Config is a value, and a
/// torn read of one of its strings or arrays is undefined (code review, 8 Oct 2026). The keyboard thread reads
/// KeySettings instead.
private let configLock = NSLock()
private var _config = Config()
public var config: Config {
    get { configLock.lock(); defer { configLock.unlock() }; return _config }
    set { configLock.lock(); _config = newValue; configLock.unlock() }
}

/// The four keyboard styles (docs/KEYBOARD-STYLES-PLAN.md, 19 Oct 2026): VoiceOver's keys, and NVDA's, Narrator's and
/// JAWS's on Mac keys. The raw values are what the settings file keeps ("mac" and "windows" from before).
nonisolated public enum KeyboardStyle: String, CaseIterable, Sendable {
    // Narrator keys are parked: the style exists and its table (Resources/keymaps/narrator.json) is empty, and K does not
    // offer it (GlobalCommands.offeredStyles). docs/DECISIONS.md.
    case voiceOver = "mac", nvda = "windows", narrator, jaws
    public enum Family: Sendable { case mac, windows }
    public var family: Family { self == .voiceOver ? .mac : .windows }
    /// What TurnOver says for it.
    public var spokenName: String {
        switch self {
        case .voiceOver: return String(localized: "VoiceOver keys", comment: "A keyboard style")
        case .nvda: return String(localized: "NVDA keys", comment: "A keyboard style")
        case .narrator: return String(localized: "Narrator keys", comment: "A keyboard style")
        case .jaws: return String(localized: "JAWS keys", comment: "A keyboard style")
        }
    }
}
