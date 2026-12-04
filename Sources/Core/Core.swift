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
    /// Written once, on the main thread, as the start ends; read by the start watchdog's own thread (a single flag).
    nonisolated(unsafe) public private(set) static var started = false
    public private(set) static var active = false

    /// The step the start is at, for the startup watchdog (the app): a start that hung in the audio engine or the
    /// voices left TurnOver silent for five hours on 17 Oct 2026 (the log stopped at "recipes loaded").
    nonisolated(unsafe) public static var startStep = "not started"

    /// What the main thread last began, and when, for the watchdog's trip line (17 Nov 2026): twice on 16 Nov the main
    /// thread stopped 6 s and the log could not say in what (it was Mail's selection questions). Set at each notification
    /// and script, read on the watchdog's thread; a lock and a store, nothing formatted until a trip.
    /// 4 December 2026: also the step inside it (a focus rule, the event run at once, a delayed look), so that a wait
    /// is named by the question's step and not only by the news that began it. Labels are string literals: storing one
    /// copies a pointer and allocates nothing.
    nonisolated public struct MainWork: Sendable { public var what: String; public var pid: pid_t; public var at: UInt64
        public var step: String = ""; public var stepAt: UInt64 = 0
        public init(what: String, pid: pid_t, at: UInt64) { self.what = what; self.pid = pid; self.at = at }
        public init(what: String, pid: pid_t, at: UInt64, step: String, stepAt: UInt64) {
            self.what = what; self.pid = pid; self.at = at; self.step = step; self.stepAt = stepAt } }
    nonisolated public static let mainWork = Locked(MainWork(what: "", pid: 0, at: 0))
    /// New work for the main thread, with its first step if it has one. Delayed work labels itself here as it starts,
    /// so that it never runs under the label of the news that scheduled it (4 December 2026).
    nonisolated public static func noteMainWork(_ what: String, pid: pid_t = 0, step: String = "") {
        let now = DispatchTime.now().uptimeNanoseconds
        mainWork.value = MainWork(what: what, pid: pid, at: now, step: step, stepAt: now)
    }
    /// The step the current work has reached: a lock, two stores and a clock read; nothing formatted, nothing asked.
    nonisolated public static func noteMainStep(_ step: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        mainWork.lock.lock()
        mainWork.unsafeValue.step = step
        mainWork.unsafeValue.stepAt = now
        mainWork.lock.unlock()
    }
    /// For the trip line: "notification AXRowCountChanged (pid 123), begun 6.0 s ago". Old news is still said, with its
    /// age: work that sets no label may have come after it.
    nonisolated public static func mainWorkDescription(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> String {
        describe(mainWork.value, now: now)
    }
    nonisolated public static func describe(_ w: MainWork, now: UInt64) -> String {
        guard !w.what.isEmpty else { return "nothing labelled yet" }
        let begun = "\(w.what)\(w.pid > 0 ? " (pid \(w.pid))" : ""), begun \(String(format: "%.1f", Double(now &- w.at) / 1e9)) s ago"
        guard !w.step.isEmpty else { return begun }
        return begun + "; step: \(w.step), begun \(String(format: "%.1f", Double(now &- w.stepAt) / 1e9)) s ago"
    }

    /// The log line for one slow question (4 December 2026): how long, which process, on which thread, the attribute
    /// when it is known, and, for the main thread, what it had begun. No answer and no text from the app. Pure.
    nonisolated public static func slowQuestionLine(_ q: AXHealth.SlowQuestion, work: MainWork, now: UInt64) -> String {
        let attribute = q.attribute.map { "asking \($0)" } ?? "attribute not known here"
        let thread = q.onMain ? "on the main thread, which had begun: \(describe(work, now: now))" : "off the main thread"
        return "slow question: \(q.ns / 1_000_000) ms to pid \(q.pid), \(attribute), \(thread)"
    }

    /// The words added to the "not answering" line (4 December 2026): which thread asked, and what the main thread had
    /// begun when the question was asked. Pure.
    nonisolated public static func unansweredContext(onMain: Bool, work: MainWork, now: UInt64) -> String {
        "asked \(onMain ? "on" : "off") the main thread; the main thread had begun: \(describe(work, now: now))"
    }

    public static func start() throws {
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
        // A question slower than half a second is named in the log, with the main thread's step (4 December 2026).
        // The line is worded on the thread that asked, while the label is still the one it asked under; the log is
        // written on the main thread, as the other health lines are.
        AXHealth.onSlowQuestion = { q in
            let line = Core.slowQuestionLine(q, work: Core.mainWork.value, now: DispatchTime.now().uptimeNanoseconds)
            DispatchQueue.main.async { Log.io(line) }
        }
        AXHealth.onSlowRest = { pid in DispatchQueue.main.async { Log.info("pid \(pid) slow to answer; resting it 1.5 s") } }
        // What the main thread was doing when the question went unanswered is read here, on the thread that asked,
        // before the hop to the main thread can change it (4 December 2026).
        AXHealth.onUnresponsive = { pid in
            let onMain = Thread.isMainThread, work = Core.mainWork.value, askedAt = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.main.async {
                let context = Core.unansweredContext(onMain: onMain, work: work, now: askedAt)
                // A new stall starts clean: what was said of an earlier one that was never heard to end (forgotten
                // after ten minutes) is not held against this one.
                Core.saidNotResponding[pid] = nil
                guard let app = NSRunningApplication(processIdentifier: pid) ?? NSWorkspace.shared.frontmostApplication,
                      NSWorkspace.shared.frontmostApplication.map({ $0.processIdentifier == pid || app.bundleIdentifier?.hasPrefix("com.apple.WebKit") == true }) ?? false else {
                    Log.info("pid \(pid) not answering (in the background); \(context)"); return
                }
                let name = app.bundleIdentifier?.hasPrefix("com.apple.WebKit") == true ? (NSWorkspace.shared.frontmostApplication?.localizedName ?? "the page") : (app.localizedName ?? "the application")
                Log.error("\(name) (pid \(pid)) not answering; leaving it for 3 s; \(context)")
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
                guard Date().timeIntervalSince(Core.lastWaitSpoken) > 10 else { return }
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
        Speech.player = try SpeechPlayer(voice: config.speech.voice, rate: config.speech.rate)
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
        Log.info("speech: \(config.speech.voice) rate \(config.speech.rate), \(Int(Speech.player.sampleRate)) Hz, output latency \(String(format: "%.1f", Speech.player.outputLatencySeconds * 1000)) ms")
        _ = GlobalCommands.shared
        if Edition.includesPlugins { GlobalPluginHandler.shared.register(ProfilesPlugin.self) }   // first: the user's own fixes
        if Edition.includesPluginScripts { GlobalPluginHandler.shared.register(ScriptPlugins.self) }   // after ProfilesPlugin: it chains onto its reloads
        GlobalPluginHandler.shared.register(MenuNavigationPlugin.self)
        GlobalPluginHandler.shared.register(VoiceOverKeysPlugin.self)
        GlobalPluginHandler.shared.register(HeldListPlugin.self)
        GlobalPluginHandler.shared.register(SettingsPanePlugin.self)
        GlobalPluginHandler.shared.register(FilePanelPlugin.self)   // the Open and Save panels, read the light way (17 Nov 2026)
        started = true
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
        PluginLibrary.startDailyChecks()   // the withdrawn line acted on (once per run, however often TurnOver activates)
    }

    /// The reader is quiet (VoiceOver has the keyboard).
    public static func deactivate() { deactivate(quitting: false) }

    package static func deactivate(quitting: Bool) {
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
        BrailleDisplays.shared.stop(quitting: quitting)   // VoiceOver drives the display again
        Speech.cancel()
        Ducking.stop()   // VoiceOver reads now: other apps' sound goes back to them, unmuted
    }

    public static func stop() {
        deactivate(quitting: true)
        GlobalPluginHandler.shared.terminateAll()
        started = false
    }
}
