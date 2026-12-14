// SPDX-License-Identifier: GPL-3.0-or-later
// The core (NVDA: core.main): loads the configuration, brings up speech, the
// add-ons and the accessibility handler, and takes them down again. The app
// decides when (VoiceOver off: on; VoiceOver on: off) and owns the keyboard.
import Foundation
import AVFoundation
import AppKit
import TurnOverSpeech
import ApplicationServices
@_exported import TurnOverAX

public enum Core {
    /// The main voice last heard making sound (set as speech starts, from the speech queue).
    nonisolated static let voiceHeard = Locked("")
    /// Lend the app in front to VoiceOver for some seconds, then take it back (set by the app: its LeadWatcher). For
    /// apps that build their accessibility only for VoiceOver: Excel's grid (Day 3, 10 Oct 2026).
    nonisolated(unsafe) public static var lendToVoiceOver: ((TimeInterval) -> Void)?   // main thread only
    /// When "please wait" was last said for an app that stopped answering (main thread).
    static var lastWaitSpoken = Date.distantPast
    /// The apps "is not responding" has been said of, until each answers again, and whether it was said of the page
    /// alone: said once a stall, and "responding again" only after it.
    static var saidNotResponding: [pid_t: Bool] = [:]
    nonisolated private static let startup = StartupProgress()
    nonisolated package static var stalledStartupStep: String? { startup.stalledStep }
    nonisolated public private(set) static var started: Bool {
        get { startup.started }
        set { startup.started = newValue }
    }
    public private(set) static var active = false
    /// TurnOver is becoming the reader: an activation has begun and is not yet confirmed (10 Dec 2026). `active` is
    /// false in that gap, but messages must still be said in TurnOver's voice, not sent to a VoiceOver about to be muted.
    /// Set by `KeyboardActivation`, the one owner of the activation's life.
    public internal(set) static var takingOver = false
    /// TurnOver is, or is becoming, the reader.
    public static var turnOverReads: Bool { active || takingOver }

    nonisolated public static var startStep: String {
        get { startup.step }
        set { startup.step = newValue }
    }

    /// What the main thread last began, and when, for the watchdog's trip line (17 Nov 2026): twice on 16 Nov the main
    /// thread stopped 6 s and the log could not say in what (it was Mail's selection questions). Set at each notification
    /// and script, read on the watchdog's thread; a lock and a store, nothing formatted until a trip.
    nonisolated public struct MainWork: Sendable { public var what: String; public var pid: pid_t; public var at: UInt64
        public init(what: String, pid: pid_t, at: UInt64) { self.what = what; self.pid = pid; self.at = at } }
    nonisolated public static let mainWork = Locked(MainWork(what: "", pid: 0, at: 0))
    nonisolated public static func noteMainWork(_ what: String, pid: pid_t = 0) {
        mainWork.value = MainWork(what: what, pid: pid, at: DispatchTime.now().uptimeNanoseconds)
    }
    /// For the trip line: "notification AXRowCountChanged (pid 123), begun 6.0 s ago". Old news is still said, with its
    /// age: work that sets no label may have come after it.
    nonisolated public static func mainWorkDescription(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> String {
        describe(mainWork.value, now: now)
    }
    nonisolated public static func describe(_ w: MainWork, now: UInt64) -> String {
        guard !w.what.isEmpty else { return "nothing labelled yet" }
        return "\(w.what)\(w.pid > 0 ? " (pid \(w.pid))" : ""), begun \(String(format: "%.1f", Double(now &- w.at) / 1e9)) s ago"
    }

    public static func start(deferLocalSpeechForNativeVoiceOver: Bool = false) throws {
        guard !started else { return }
        startStep = "settings"
        config = Config.load()
        KeySettings.refresh()
        Recipes.load(plugins: [])
        // Every accessibility question waits at most 2 s (macOS's default is about 6): a page that stops answering
        // (Safari's web content, 2 Oct 2026) froze TurnOver call after call until the watchdog relaunched it.
        startStep = "accessibility"
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 2.0)
        // E12: an application that stops answering is left alone for a few seconds; say so, for the one in front.
        AXHealth.onSlowRest = { pid in DispatchQueue.main.async { Log.info("pid \(pid) slow to answer; resting it 1.5 s") } }
        AXHealth.onUnresponsive = { pid in
            DispatchQueue.main.async {
                // A new stall starts clean: what was said of an earlier one that was never heard to end (forgotten
                // after ten minutes) is not held against this one.
                Core.saidNotResponding[pid] = nil
                guard let app = NSRunningApplication(processIdentifier: pid) ?? NSWorkspace.shared.frontmostApplication,
                      NSWorkspace.shared.frontmostApplication.map({ $0.processIdentifier == pid || app.bundleIdentifier?.hasPrefix("com.apple.WebKit") == true }) ?? false else {
                    Log.info("pid \(pid) not answering (in the background)"); return
                }
                let name = app.bundleIdentifier?.hasPrefix("com.apple.WebKit") == true ? (NSWorkspace.shared.frontmostApplication?.localizedName ?? "the page") : (app.localizedName ?? "the application")
                Log.error("\(name) (pid \(pid)) not answering; leaving it for 3 s")
                StallSample.take(pid: pid, name: name, bundleID: app.bundleIdentifier, logPath: Log.path)
                // "Please wait", not "not responding": a slow answer is usually the app busy (a page loading), and
                // "not responding" alarmed for something that came right a moment later (5 Oct 2026). Once in 10 s.
                // When it answers again, look at the focus afresh: the stall can leave TurnOver on a focus that went
                // nowhere (Safari, 6 Oct 2026: after "please wait" the arrows said nothing until an app switch).
                if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    for delay in [4.0, 8.0] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            guard Core.active, NSWorkspace.shared.frontmostApplication?.processIdentifier == front else { return }
                            // Only when TurnOver was left with nothing: no page, an empty one, or a nameless group.
                            let lost = API.focusTreeInterceptor.map { $0.buffer.lines.isEmpty } ?? (API.focusObject.map { $0.axRole == "AXGroup" && $0.name.isEmpty } ?? true)
                            if lost { AXHandler.shared.refocus(pid: front) }
                        }
                    }
                }
                // VoiceOver handles its own apps in CoExist, including a wait for accessibility (10 Dec 2026).
                guard !Coexist.on || Core.active, Date().timeIntervalSince(Core.lastWaitSpoken) > 10 else { return }
                // A direct app speaks for itself: TurnOver says nothing there, "please wait" included.
                guard InputManager.directPid != pid else { return }
                Core.lastWaitSpoken = Date()
                Speech.speakMessage(String(localized: "please wait", comment: "Spoken message"))
            }
        }
        // An app that stays silent is asked again in the background, at growing gaps (AXHealth.check), and no key
        // waits on it meanwhile. "Please wait" was all that was ever said, however long the wait: Safari hung for
        // good, and the reader was told to wait for seven minutes (11 Nov 2026). Once the first look back finds it
        // still silent it is said to be not responding, once; and when it answers, that it is responding again.
        // Where the app answers and only its page does not, it is the page that is said not to respond.
        // Only for the app in front: one that recovers in the background is simply usable when it is come back to.
        AXHealth.onStillSilent = { pid, seconds, appAnswers in
            DispatchQueue.main.async {
                Log.io("pid \(pid) still not answering after \(Int(seconds)) s (\(appAnswers ? "the app answers, something in it does not" : "the app itself"))")
                Core.saidNotResponding = Core.saidNotResponding.filter { NSRunningApplication(processIdentifier: $0.key) != nil }
                guard Core.active else { return }
                guard seconds >= 4.5 else { return }
                guard Core.saidNotResponding[pid] == nil else { return }
                guard InputManager.directPid != pid else { return }
                guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid else { return }
                let pageAlone = appAnswers && API.focusTreeInterceptor?.webArea.pid == pid
                Core.saidNotResponding[pid] = pageAlone
                if pageAlone {
                    Speech.speakMessage(String(localized: "the page is not responding", comment: "Spoken message: a web page has stopped answering"))
                } else {
                    let name = front.localizedName ?? String(localized: "the application", comment: "An app whose name is not known")
                    Speech.speakMessage(String(localized: "\(name) is not responding", comment: "Spoken message: an app has stopped answering"))
                }
            }
        }
        AXHealth.onAnsweringAgain = { pid, seconds in
            DispatchQueue.main.async {
                Log.io("pid \(pid) answering again after \(Int(seconds)) s")
                let said = Core.saidNotResponding.removeValue(forKey: pid)
                guard Core.active else { return }
                guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid else { return }
                // The page may have moved on while it was silent. Its copy is read again in the background, where a
                // page that answers for its role and still not for its address harms nobody; a new address found
                // there is followed from there. Nothing is asked of it here, on the main thread.
                // The app may also have replaced the page while it was silent: a dead page's read fails and keeps its
                // old copy, so the window's current page is looked for first, in the background, and followed if it
                // is another one (a fourth review, 12 Nov 2026).
                if let document = API.focusTreeInterceptor, document.webArea.pid == pid {
                    document.followCurrentRoot(requireEmpty: false) { followed in
                        guard !followed else { return }
                        document.buffer.isDirty = true
                        document.buffer.build()
                    }
                } else if API.focusObject.map({ $0.axRole == "AXGroup" && $0.name.isEmpty }) ?? true {
                    AXHandler.shared.refocus(pid: pid)
                }
                guard let pageAlone = said else { return }
                if pageAlone {
                    Speech.speakMessage(String(localized: "the page is responding again", comment: "Spoken message: a web page that had stopped answering answers again"))
                } else {
                    let name = front.localizedName ?? String(localized: "the application", comment: "An app whose name is not known")
                    Speech.speakMessage(String(localized: "\(name) is responding again", comment: "Spoken message: an app that had stopped answering answers again"))
                }
            }
        }
        startStep = "the audio engine"
        let deferLocalSpeech = deferLocalSpeechForNativeVoiceOver && config.speech.useVoiceOver && Coexist.wouldBeOn
        Speech.player = try SpeechPlayer(voice: config.speech.voice, rate: config.speech.rate, startOnDemand: deferLocalSpeech)
        startStep = "the voice"
        Speech.player.volume = Float(config.speech.volume) / 100
        Speech.player.pitch = config.speech.pitchMultiplier
        Speech.player.eq = config.speech.eq
        Speech.player.onOutputChange = { line in Log.io(line) }
        if !config.speech.outputDevice.isEmpty {
            Log.info("speech: output chosen in settings: \(config.speech.outputDevice)")
            Speech.player.outputDeviceUID = config.speech.outputDevice
        }
        // How long from the key to the first sound (the owner found Safari's settings sluggish, 4 Oct 2026): logged, no text.
        Speech.player.onFirstAudio = { t in
            let render = t.requestToFirstBufferMs ?? -1
            let sinceKey = Date().timeIntervalSince(InputManager.lastKeyDownAt) * 1000
            // (No key yet since the start: the figure was the age of the universe in ms, 8 Oct 2026.)
            let key = sinceKey > 3_600_000 ? "no key yet" : String(format: "%.0f ms after the last key", sinceKey)
            Log.io(String(format: "speech: first audio %.0f ms after the request, %@ (last cancel %.0f ms)", render, key, Speech.player.lastCancelMs))
            if t.voice == config.speech.voice { Core.voiceHeard.value = t.voice }
        }
        // A voice that gives no sound: back to one that does, and say so (a tester, AppleVis, 7 Oct 2026: a voice chosen
        // in the menu left TurnOver silent, with no way to hear the menu to change it back).
        Speech.player.onVoiceSilent = { silent in
            DispatchQueue.main.async {
                // A language's own voice: that language goes back to automatic; the main voice stays.
                if silent != config.speech.voice {
                    Log.warning("speech: \(silent) gave no sound twice; its language goes back to automatic")
                    config.speech.languageVoices = config.speech.languageVoices.filter { $0.value != silent }
                    config.save(); Languages.forget()
                    return
                }
                // A voice already heard in this session does speak in TurnOver: silence now is something else (the
                // main thread stalled 12 s and a tester's Alex was swapped for Reed, for good;, 12 Oct 2026).
                if Core.voiceHeard.value == silent { Log.warning("speech: \(silent) was silent twice, but it has spoken this session; kept"); return }
                let fallbacks = ["com.apple.eloquence.en-GB.Reed", "com.apple.eloquence.en-US.Reed"]
                let fallback = fallbacks.first { $0 != silent && AVSpeechSynthesisVoice(identifier: $0) != nil }
                    ?? AVSpeechSynthesisVoice(language: nil)?.identifier ?? AVSpeechSynthesisVoice(language: "en-GB")?.identifier ?? AVSpeechSynthesisVoice(language: "en-US")?.identifier
                guard let fallback, fallback != silent else { return }
                let name = AVSpeechSynthesisVoice(identifier: silent)?.name ?? String(localized: "That voice", comment: "A voice with no name")
                // For this run only, and never saved: at a start with the sound output not yet running (AirPods Max, a
                // 10 s start), Alex was judged silent before it could speak, and Reed was written to the settings for
                // good (Oliver, 1 Dec 2026: "came back with the wrong voice"). The chosen voice is tried again next start.
                Log.warning("speech: \(silent) gave no sound twice; speaking with \(fallback) for this run, the chosen voice is kept in the settings")
                Speech.player.voiceIdentifier = fallback
                Speech.cancel()
                Speech.speakMessage(String(localized: "\(name) gave no sound, so TurnOver is speaking with \(AVSpeechSynthesisVoice(identifier: fallback)?.name ?? String(localized: "its usual voice", comment: "The fallback voice, unnamed")) until it next starts.", comment: "Said when the chosen voice gives no sound: the voice's name, then the voice used for now"))
            }
        }
        startStep = "the commands"
        if deferLocalSpeech {
            Log.info("speech: using native VoiceOver, local audio starts when needed")
        } else {
            Log.info("speech: \(config.speech.voice) rate \(config.speech.rate), \(Int(Speech.player.sampleRate)) Hz, output latency \(String(format: "%.1f", Speech.player.outputLatencySeconds * 1000)) ms")
        }
        _ = GlobalCommands.shared
        if Edition.includesPlugins { GlobalPluginHandler.shared.register(ProfilesPlugin.self) }   // first: the user's own fixes
        if Edition.includesPluginScripts { GlobalPluginHandler.shared.register(ScriptPlugins.self) }   // after ProfilesPlugin: it chains onto its reloads
        registerBuiltInCommandPlugins()
        started = true
    }

    /// 11 Dec 2026: the key reference uses the built-in command tables without starting a reader.
    package static func registerBuiltInCommandPlugins() {
        GlobalPluginHandler.shared.register(MenuNavigationPlugin.self)
        GlobalPluginHandler.shared.register(VoiceOverKeysPlugin.self)
        GlobalPluginHandler.shared.register(HeldListPlugin.self)
        GlobalPluginHandler.shared.register(SettingsPanePlugin.self)
        GlobalPluginHandler.shared.register(FilePanelPlugin.self)   // the Open and Save panels, read the light way (17 Nov 2026)
    }

    /// The reader is reading: watch the applications and speak.
    public static func activate() {
        guard started, !active else { return }
        active = true
        // Speech switched off by the trackpad's three-finger double-tap ends with the app: nothing else resets it, and
        // coexisting that was both readers silent (a code review on 17 Oct 2026).
        if Speech.mode == .off { Speech.mode = .talk; Log.info("speech: on again (it was off by gesture)") }
        AXHandler.shared.start()
        // Coexisting, VoiceOver's braille server has the display; two drivers on one display is a fight (17 Oct 2026).
        if Coexist.on { Log.info("braille: off while VoiceOver stays on (its braille server has the display)") } else { BrailleDisplays.shared.start() }
        NewToTry.announceIfUpdated()
        Ducking.apply()
        KokoroVoice.start()   // only where the "kokoro" default is set
        SettingsBridge.start()   // TurnOver Settings, the window (18 Oct 2026)
        SpeechPort.shared.start(port: config.games.bridgePort)   // apps that speak through TurnOver, with the user's say-so
        InputSourceAnnouncer.start()   // the keyboard input source said as it changes ()
        MouseTracking.refresh()   // the pointer read as it moves, where the Mouse tracking setting is on
        SettingsProfiles.start()   // VO-X Activities / NVDA's configuration profiles, by app
        SettingsProfiles.speakPending()   // a profile's name held back while VoiceOver still led (10 Dec 2026)
        PluginLibrary.startDailyChecks()   // the withdrawn line acted on (once per run, however often TurnOver activates)
    }

    /// The reader is quiet (VoiceOver has the keyboard).
    public static func deactivate(exiting: Bool = false) {
        // Retire waiting hints even if TurnOver takes another app before their delay ends (10 Dec 2026).
        Hints.cancel()
        // VoiceOver has the keyboard: Find's prompt closes, and keys already queued for it do nothing (Codex's review).
        FindPrompt.shared.close(because: "the reader stopped")
        FormattingFeedback.shared.cancel()
        ObjectNavigator.shared.cancelWindowSearch()
        BrowseModeHandler.shared.cancelBufferBuilds()
        guard active else { return }
        active = false
        MouseTracking.refresh()   // stops watching the pointer: VoiceOver reads now
        InputManager.isInputHelpActive = false
        SayAll.stop()
        AXHandler.shared.stop()
        BrailleDisplays.shared.stop(exiting: exiting)   // VoiceOver drives the display again
        Speech.cancel()
        Ducking.stop()   // VoiceOver reads now: other apps' sound goes back to them, unmuted
    }

    package static func withTakingOverForTesting(_ value: Bool, _ body: () -> Void) {
        let previous = takingOver
        takingOver = value
        defer { takingOver = previous }
        body()
    }

    /// Exercise reader ownership in tests without starting the Mac's accessibility and audio services (10 Dec 2026).
    package static func withActiveForTesting(_ value: Bool, _ body: () -> Void) {
        let previous = active
        active = value
        defer { active = previous }
        body()
    }

    public static func stop() {
        deactivate(exiting: true)
        GlobalPluginHandler.shared.terminateAll()
        started = false
    }
}
