// SPDX-License-Identifier: GPL-3.0-or-later
// The app's coordinator: when the reader is on, the Mac-specific pieces, and the hand-over between TurnOver and
// VoiceOver.
//
// With CoExist (the default since 18 Oct 2026) VoiceOver runs all the time: TurnOver is active in the apps it reads,
// takes the keys there and keeps VoiceOver quiet (VoiceOverTap); everywhere else, in password fields and in macOS's
// own prompts, it steps aside and VoiceOver is heard. Without CoExist, TurnOver is active exactly when VoiceOver is off
// (option C, 30 Sep 2026): VoiceOver's own toggle is the hand-over in both directions.
import Foundation
import AppKit
import IOKit.hid
import Carbon
import TurnOverCore
import TurnOverControl
import TurnOverSpeech

final class TurnOverApp {
    let keyboard = KeyboardHandler()
    let lead = LeadWatcher()
    private let status = StatusItem()
    private var voiceOverObservation: NSKeyValueObservation?
    private let inputActivation = KeyboardActivation()
    var active: Bool { inputActivation.isActive }
    var activation: UInt64? { inputActivation.generation }
    var pendingMuteRetry: UUID?
    var muteFailureCount = 0
    var yieldedAfterMuteFailure = false
    private var resumingAfterMuteLoss = false
    private var voiceOverGoneTimer: Timer?
    private var testSayObserver: NSObjectProtocol?
    private let goneWatch = VoiceOverGoneWatch()
    private var voiceOverLaunchObserver: NSObjectProtocol?
    private var announcedAtLaunch = CommandLine.arguments.contains("--announced")
    private let launchedAt = Date()

    // Help is also in the practice menu before the first Accessibility grant.
    static func installHelpItems() {
        TurnOverMenu.shared.aboutItems = [MenuItem("Read the guide", .action { TurnOverGuide.open() }, hint: "What TurnOver is and its keys"),
                                          MenuItem("The apps TurnOver reads", .action {
                                              if SettingsBridge.simpleReader { TurnOverMenu.shared.openSettings("Apps"); return }
                                              Speech.speakMessage(String(localized: "Experimental mode: the apps on your list under Apps, \(String(config.applications.leadBundles.count)) of them. Everywhere else VoiceOver reads.", comment: "Experimental mode: %@ is how many apps"))
                                          }),
                                          MenuItem("Undo the VoiceOver settings copy", .action { Speech.speakMessage(VoiceOverSettings.undo()) }, hint: "Puts back the voice, rate, pitch, volume, verbosity and typing echo from before the first copy"),
                                          MenuItem("Updates", .submenu { Updater.shared.menuItems() }),
                                          MenuItem("Previous builds", .action {
                                              NSWorkspace.shared.open(URL(string: Edition.releasesURL)!)
                                              Speech.speakMessage(String(localized: "TurnOver's releases page is open in your browser", comment: "Spoken message"))
                                          }, hint: "Every build on GitHub, newest first, to go back to one if the newest breaks something: download it, replace the app, and skip the newer one in Updates"),
            MenuItem("Uninstall TurnOver", .submenu { Uninstaller.menuItems() })]
    }

    init() throws {
        Config.persists = true   // TurnOver itself: the only process that writes the settings
        // A write to a helper that has died (Kokoro, a plugin brief, any pipe) returns an error instead of ending
        // TurnOver silently, which is SIGPIPE's default (code review, 13 Oct).
        signal(SIGPIPE, SIG_IGN)
        // A start that never finishes (17 Oct 2026: five silent hours) ends itself; the Key helper starts TurnOver again.
        let startDeadline = Thread {
            Thread.sleep(forTimeInterval: 20)
            if let step = Core.stalledStartupStep {
                Log.error("start: stalled for 20 s at \(step); ending so the Key helper can start TurnOver again")
                // Three stalled starts in five minutes is a fault that will not clear by itself: say so with the
                // system's voice and stop restarting (a code review on 17 Oct 2026: a silent restart loop).
                let url = AppPaths.file("start-stalls.txt")
                let history = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let stalls = StartupProgress.recordStall(in: history, at: Date().timeIntervalSince1970)
                try? stalls.map { String($0) }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                if stalls.count >= 3 {
                    Watchdog.sayOutside(String(localized: "TurnOver cannot start: it stops at \(String(describing: step)) every time. VoiceOver reads every app once TurnOver's Activity is removed: open VoiceOver Utility, Activities, and delete TurnOver.", comment: "TurnOver failed to start: %@ is where it stopped (in English)"))
                    Thread.sleep(forTimeInterval: 12)
                    exit(4)
                }
                Watchdog.sayOutside(String(localized: "TurnOver is not starting; trying again.", comment: "Spoken message"))
                exit(3)
            }
        }
        startDeadline.name = "turnover.start-deadline"
        startDeadline.start()
        try Core.start(deferLocalSpeechForNativeVoiceOver: true)
        BuiltInModules.register()   // the app modules live in TurnOverCore (so the probes see them too, 8 Oct 2026)
        // Apps with a module of their own are slow by nature and TurnOver is built round it: no drip rest for them
        // (AXHealth, the slow drip). Asked off the main thread, only for a slow question.
        let ownModules = Set(AppModuleHandler.shared.registeredBundleIdentifiers)
        AXHealth.dripExempt = { pid in NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map { ownModules.contains($0) } ?? false }
        GlobalCommands.shared.script("handOverToVoiceOver", String(localized: "Hand this app to VoiceOver; turns VoiceOver on and TurnOver off, and leaves this application to VoiceOver (Command Control Comma, then T)", comment: "A command, as the key list and keyboard help say it"), gestures: [], category: "System") { [weak self] _ in
            guard let self else { return }
            self.requestVoiceOverHandover()
        }
        TurnOverMenu.shared.onGeneralChanged = { [weak self] in self?.status.apply() }
        TurnOverMenu.shared.onScreenCurtainChanged = { [weak self] in if self?.active == true { ScreenCurtain.apply() } }
        status.apply()
        SayAll.readWithVoiceOver = { [weak self] current, reply in
            let sent = self?.keyboard.sendVoiceOverCommand("read contents of voiceover cursor",
                requestCurrent: current, onSuccess: { reply(true) }, onFailure: { reply(false) })
            if sent != true { reply(false) }
        }
        keyboard.onCapsLockToggled = { on in Speech.speakMessage(on ? String(localized: "caps lock on", comment: "Spoken message") : String(localized: "caps lock off", comment: "Spoken message")) }
        keyboard.onReadinessChanged = { [weak self] generation, ready in
            guard let self, self.activation == generation else { return }
            if ready { self.finishActivation(generation) }
            else { self.inputUnavailable(generation) }
        }
        SettingsBridge.onSpeechOutputChanged = { [weak self] _ in
            // Finish any focus change that applied a profile before changing the mute.
            DispatchQueue.main.async { [weak self] in
                self?.failedVoiceOutput = nil
                self?.refreshSpeechOutput()
            }
        }
        // The app's own items in the menu (docs/MENU-PLAN.md): the hand-over sits in "Hand over or quit"; updates and
        // uninstalling in "About and updates".
        TurnOverMenu.shared.handOverItem = MenuItem("Hand over to VoiceOver", .action { [weak self] in guard let self else { return }
            self.requestVoiceOverHandover()
        }, hint: "For this app, until TurnOver quits. Command Control Comma, then T, does the same and remembers it")
        TurnOverMenu.shared.readsApp = { [weak self] b in self?.lead.shouldLead(b) ?? false }
        TurnOverMenu.shared.switchReader = { [weak self] to in
            self?.inputActivation.readerSelected()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.lead.switchCurrent(toTurnOver: to) }
        }
        // Each style its own reader's key (the parity audit, 13 Oct 2026): NVDA+Control+Escape in the Windows style,
        // VoiceOver's VO-Shift-Minus (VO-Shift-Fn-Underscore) in the Mac style. VO-Shift-Minus in the Windows style was
        // NVDA 2026's "zoom out", and VO-Shift-Escape is VoiceOver's "top level", so neither is the curtain's there.
        GlobalCommands.shared.script("screenCurtain", String(localized: "Screen Curtain on or off: the screen goes black while TurnOver reads as normal (NVDA+Control+Escape)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+control+escape"]) { _ in
            ScreenCurtain.toggle()
        }.isAvailable = { config.general.windowsKeys }
        GlobalCommands.shared.script("vo_screenCurtain", String(localized: "Screen Curtain on or off: the screen goes black while TurnOver reads as normal (VO-Shift-Fn-Underscore)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+shift+-"]) { _ in
            ScreenCurtain.toggle()
        }.isAvailable = { config.general.macKeys }
    }


    /// An Activity left by a build before 18 Oct 2026 comes out, once: it kept VoiceOver's speech off in TurnOver's apps,
    /// password fields included.
    private func removeOldActivity() {
        guard ActivityFlow.shared.marker.installed else { return }
        Log.info("start: an Activity from an earlier build; taking it out")
        // Said first: VoiceOver Utility comes forward for about ten seconds and drives itself (an update from build
        // 19 or earlier; it was silent, and looked like something going wrong).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            Speech.speakMessage(String(localized: "Tidying up VoiceOver's settings from an earlier TurnOver. VoiceOver Utility opens and closes by itself; a moment.", comment: "Spoken message"))
            guard ActivityFlow.shared.marker.installed else { return }
            ActivityFlow.shared.set(apps: nil) { result in
                Log.info("legacy activity removal: \(result)")
                if result == .verified { Speech.speakMessage(String(localized: "Done.", comment: "Spoken message")) }
            }
        }
    }

    func start() {
        // Both sound sets are prepared on a background queue from the very start (it only queues the work), so no play
        // prepares on the main thread and the request is nearly always ready (19 Nov 2026).
        VoiceOverSounds.preload(); TurnOverSounds.preload(); SoundSets.preload()
        lead.onAppActivation = { [weak self] pid in
            guard let self, pid == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
            if self.failedVoiceOutput?.app != pid { self.failedVoiceOutput = nil }
            self.refreshSpeechOutput()
        }
        lead.turnOverActive = { [weak self] in self?.activation != nil }
        lead.turnOverReady = { [weak self] in self?.active == true }
        Watchdog.shared.mayResumeKeys = { [weak self] in
            if let self, let session = self.voiceSession { self.stopVoiceOutput(session) }
            guard let self, self.active, !self.usesNativeSpeech, let generation = self.activation else { return false }
            return self.keyboard.isReady(generation) && self.canTakeOver() && (!self.needsMute || VoiceOverTap.muteIsCurrent)
        }
        // An Activity left by a build before 18 Oct 2026 (the first CoExist) comes out whatever the switch says: it
        // keeps VoiceOver's speech off in the apps it lists (a review, 28 Oct 2026).
        removeOldActivity()
        if Coexist.on {
            // CoExist means VoiceOver running: off at start (an update from the old way, which turned it off), it's
            // turned on, after a moment so the two don't start talking over each other (19 Oct 2026). Until it
            // is, TurnOver reads every app.
            if !NSWorkspace.shared.isVoiceOverEnabled {
                Log.info("start: CoExist with VoiceOver off; turning VoiceOver on in 3 s")
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3) { HandOver.turnVoiceOverOn() }
            } else if !HandOver.voiceOverRunning {
                // The flag on with no VoiceOver (quit by script, or crashed): started now, not after the watchdog's 8 s.
                Log.info("start: CoExist, VoiceOver's flag on but it isn't running; starting it in 3 s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    guard NSWorkspace.shared.isVoiceOverEnabled, !HandOver.voiceOverRunning else { return }
                    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Library/CoreServices/VoiceOver.app"), configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
                }
            }
            startCoexist()
            SystemPrompts.shared.watchOwnership(voiceOverAvailable: { HandOver.voiceOverReading },
                                                whileRelevant: { [weak self] in self?.lead.watchingSystemReturn == true }) { [weak self] owns in
                self?.lead.promptOwnershipChanged(owns)
            }
        }
        TurnOverMenu.shared.quit = { [weak self] in self?.quitRestoringVoiceOver() ?? NSApp.terminate(nil) }
        lead.onCoexistLead = { [weak self] turnOver in
            guard let self else { return }
            if turnOver { self.activate() }
            else {
                // A permission sheet can itself become frontmost during preparation. Reconsider the
                // returning app even when per-app switching is off. The sheet keeps the keys meanwhile.
                if self.activation != nil, !self.active, self.needsMute,
                   NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.UserNotificationCenter" {
                    self.lead.initialTakeOverPending = true
                }
                self.deactivate()
            }
        }
        lead.onUnlockedAndFree = { [weak self] in
            self?.readerAfterUnlock()
            self?.refreshWindowsLayer()
        }
        MenuAnywhere.shared.turnOverActive = { [weak self] in self?.active ?? false }
        Speech.player?.onQueueStuck = { stall in Watchdog.shared.speechStuck(stall) }
        Speech.player?.onOutputUnavailable = { [weak self] source, failure in
            let choice = HandOver.choice.value
            onMain { [weak self] in self?.speechOutputUnavailable(failure, from: source, readerChoice: choice) }
        }
        QuickNavWatch.shared.turnOverActive = { [weak self] in self?.active ?? false }
        QuickNavWatch.shared.start()
        MenuAnywhere.shared.activation = { [weak self] in self?.activation }
        MenuAnywhere.shared.handOver = { [weak self] on, allowed in self?.lead.handOver(voiceOverOn: on, whileAllowed: allowed) }
        MenuAnywhere.shared.cancelTakeover = { [weak self] generation, origin in
            guard let self, self.activation == nil || self.activation == generation else { return }
            if Coexist.on, let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != origin {
                if self.activation == generation { self.deactivate() }
                self.lead.look(at: front)
            } else if self.activation == generation {
                self.lead.handOver(voiceOverOn: true)
            }
        }
        MenuAnywhere.shared.shouldLead = { [weak self] b in self?.lead.shouldLead(b) ?? false }
        MenuAnywhere.shared.switchLead = { [weak self] to in self?.inputActivation.readerSelected(); self?.lead.switchCurrent(toTurnOver: to) }
        MenuAnywhere.shared.toggleDirect = { [weak self] in self?.lead.toggleDirect() }
        // Words from a companion app (Windy: "Windows style"): said by TurnOver where TurnOver reads, since VoiceOver
        // is quiet there; the companion says them through VoiceOver as well, for VoiceOver's apps (17 Oct 2026).
        // Through the control channel, so only a program of TurnOver's own developer can make TurnOver speak (any
        // program could, by distributed notification, until a code review on 18 Oct 2026: a fake prompt, say).
        ControlServer.shared.handlers["say"] = { message, _ in
            guard let text = message["text"] as? String, !text.isEmpty, text.count < 400, Core.active else { return }
            Log.io("say for a companion: \(Log.words(String(text.prefix(60))))"); Speech.speakMessage(text)
        }
        MenuAnywhere.shared.cycleLeadMode = { [weak self] in
            self?.inputActivation.readerSelected()
            guard config.applications.perAppReaders else { MenuAnywhere.say(String(localized: "Readers per app are off: TurnOver reads everywhere while it is on. Settings, Screen reader behaviour, turns them on.", comment: "Spoken message")); return }
            self?.lead.cycleMode()
        }
        TurnOverMenu.shared.leadModeChanged = { [weak self] in self?.lead.refreshAfterModeChange() }
        Core.lendToVoiceOver = { [weak self] s in self?.lead.lend(seconds: s) }
        MenuAnywhere.shared.setMenuKey(voiceOverLeads: !active)
        TurnOverMenu.shared.relaunch = {
            let restart = {
                Log.info("mode changed: restarting")
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-n", Bundle.main.bundlePath]
                try? FileManager.default.createDirectory(at: AppPaths.file("restarting").deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: AppPaths.file("restarting").path, contents: nil)
                try? p.run(); Thread.sleep(forTimeInterval: 0.5); exit(0)
            }
            restart()
        }
        ScreenRecognition.warmUp()
        WindowsRemap.watchFrontApp()
        GlobalCommands.onKeyboardStyleChanged = { [weak self] in
            guard let self else { return }
            self.refreshWindowsLayer()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refreshWindowsLayer() }   // the app in front at start may be VoiceOver's
        Log.info("edition: \(Edition.editionName) (\(Edition.fullName))")
        Watchdog.shared.start()
        // Held and replayed in order while the main thread is busy (an application not answering for a second or two);
        // let through only once the main thread has been gone as long as the watchdog allows. At 1.5 s, a key pressed
        // late in a 1.8 s Safari stall went to Safari ahead of an earlier one still held (10 Oct 2026).
        ScriptHandler.mainStuck = { Watchdog.shared.secondsSinceBeat > 4 }
        Watchdog.shared.installTestHook()
        voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.initial, .new]) { [weak self] ws, _ in
            DispatchQueue.main.async { self?.voiceOverChanged(NSWorkspace.shared.isVoiceOverEnabled) }
        }
        watchForVoiceOverGone()
        lead.start()
        Games.startIfWanted()
        PluginTry.start()
        VoiceOverSettings.probeIfAsked()   // a one-off look at VoiceOver's settings, when asked (VoiceOverSettings.swift)
        // For tests and demonstrations only (the "testSpeech" default): a distributed notification makes TurnOver say
        // its object text, so a hand-over can be heard with a count passing between the readers (15 Oct 2026).
        if Edition.devDefault("testSpeech") {
            testSayObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.turnover.test.say"), object: nil, queue: .main) { n in
                guard let text = n.object as? String, !text.isEmpty else { return }
                MainActor.assumeIsolated { Speech.speakMessage(String(text.prefix(200))) }
            }
        }
        Trackpad.startIfWanted()   // the Trackpad gestures plugin, or the "trackpad" default (Trackpad.swift)   // an AI making a plugin may ask TurnOver to try keys in that app (PluginTry.swift)
        // Started while VoiceOver has the Mac (a login, a restart): no words, VoiceOver is talking, but a tone ().
        if NSWorkspace.shared.isVoiceOverEnabled { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { Tones.startup() } }
        watchForInputMonitoring()
        // The swap turned on in Settings while TurnOver waits for VoiceOver (the swap was off): the hand-over it would
        // have made at launch, now (25 Oct 2026).
        SettingsBridge.onSwapChanged = { [weak self] on in
            guard let self, on, self.heldForVoiceOver, !self.active, NSWorkspace.shared.isVoiceOverEnabled else { return }
            Log.info("swap turned on while TurnOver waits for VoiceOver: handing over")
            self.heldForVoiceOver = false
            self.lead.handOver(voiceOverOn: false)
        }
        // The front application at launch may already be one of TurnOver's.
        // Not coexisting, the launch hand-over turns VoiceOver off: only with the swap on, else neither changes the other.
        let launchMayTurnVoiceOverOff = Coexist.on || config.applications.swapWithVoiceOver
        if let front = NSWorkspace.shared.frontmostApplication, let b = front.bundleIdentifier, config.applications.handsOverAtLaunch, launchMayTurnVoiceOverOff,
           lead.shouldLead(b), NSWorkspace.shared.isVoiceOverEnabled || Coexist.on {
            Log.info("start: \(b) is TurnOver's and VoiceOver is on; handing over in a second")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                Log.info("start: the hand-over step runs (self \(self == nil ? "gone" : "here"))")
                guard let self, let current = NSWorkspace.shared.frontmostApplication else { return }
                if Coexist.on, current.processIdentifier != front.processIdentifier { self.lead.look(at: current) }
                else { self.lead.handOver(voiceOverOn: false) }
            }
        } else if !Coexist.on, !config.applications.swapWithVoiceOver, !lead.suspended {
            // Neither reader changes the other (22 Oct 2026), but one speaks at a time: VoiceOver on and running at the
            // start keeps the Mac, and TurnOver waits for it to go off (both spoke over each other, 25 Oct 2026).
            if NSWorkspace.shared.isVoiceOverEnabled, HandOver.voiceOverRunning {
                Log.info("start: VoiceOver is on and the swap is off; TurnOver waits for it to go off")
                heldForVoiceOver = true
                // The Settings window must reach TurnOver while it waits, or the advice can't be followed (a code review).
                SettingsBridge.start()
                VoiceOverSpeak.say(String(localized: "VoiceOver is on, so TurnOver waits. Turn VoiceOver off and TurnOver speaks; or turn the swap on in Settings, Screen reader behaviour.", comment: "Said by VoiceOver when TurnOver starts while VoiceOver is on: the swap is off"))
            } else {
                Log.info("start: TurnOver on without a hand-over (the swap is off)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self else { return }
                    // VoiceOver turned on during the second: TurnOver waits instead (a code review, 25 Oct 2026).
                    if NSWorkspace.shared.isVoiceOverEnabled, HandOver.voiceOverRunning { self.heldForVoiceOver = true; return }
                    self.activate()
                }
            }
        } else {
            Log.info("start: no hand-over at launch (front \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"), VoiceOver \(NSWorkspace.shared.isVoiceOverEnabled ? "on" : "off"))")
        }
    }

    /// Until Input Monitoring is granted, VoiceOver keeps every application. Look every two seconds; when the user
    /// turns it on in System Settings, say so and take over where TurnOver should, with no restart (a tester's
    /// Mac, 5 Oct 2026: granted later, TurnOver went on leaving everything to VoiceOver).
    private var inputTimer: Timer?
    func watchForInputMonitoring() {
        guard inputTimer == nil, !InputAccess.granted else { return }
        // Ask now, straight after Accessibility. It used to be asked only when TurnOver first took over from
        // VoiceOver, and without it TurnOver never takes over: on a fresh install the question never came (a
        // fresh-install test, 6 Oct 2026; a tester's first log shows the same).
        if InputAccess.askOnce() {
            Log.info("Input Monitoring: asked")
            // macOS 27 adds TurnOver to the list without showing a question (6 Oct 2026): if it is still not on a
            // moment later, say so in an alert VoiceOver reads, and open the right page of System Settings.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard self != nil, !InputAccess.granted else { return }
                (NSApp.delegate as? AppDelegate)?.recoverPermissions(automaticInput: true)
            }
        }
        inputTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated {
            guard let self, InputAccess.granted else { return }
            self.inputTimer?.invalidate(); self.inputTimer = nil
            Log.info("Input Monitoring granted")
            Speech.speakMessage(String(localized: "Input Monitoring is on. TurnOver is ready.", comment: "Spoken message"))
            self.keyboard.reopenKeyboardWatch()   // the keyboard watch opens again, now allowed
            self.lead.inputMonitoringGranted()
        } }
    }

    /// VoiceOver ended without turning itself off (it crashed, or was stopped from outside): macOS still says it's on,
    /// so TurnOver stayed quiet, and the Mac had no speech at all until VoiceOver was started again (14 Oct 2026, a
    /// test that stopped VoiceOver by its process). Every 2 s: the flag on and no VoiceOver for four looks in a row
    /// (VoiceOver starting shows its process within a second or two), and TurnOver speaks.
    private var pendingHandover: UUID?
    private var currentHandover: HandOverSettle.Request {
        .init(activation: activation, visit: WindowsRemap.frontApp.visit,
              choice: HandOver.choice.value, selection: lead.choiceGeneration)
    }

    private func requestVoiceOverHandover() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        inputActivation.readerSelected()
        let id = UUID(), request = currentHandover
        pendingHandover = id
        Speech.speakMessage("VoiceOver")
        onMain(after: 0.6) { [weak self] in
            guard let self, self.pendingHandover == id else { return }
            self.pendingHandover = nil
            guard !app.isTerminated, NSWorkspace.shared.frontmostApplication == app,
                  request == self.currentHandover,
                  !self.lead.locked, !self.lead.suspended, HandOver.shutdown.allowsHandOver else { return }
            self.lead.pinCurrentToVoiceOver()
        }
    }

    private var voiceOverOnChecks = 0
    private var voiceOverWasReading = HandOver.voiceOverReading
    private func watchForVoiceOverGone() {
        // VoiceOver's process starting while TurnOver speaks for it under its flag: TurnOver stops at once, not at the
        // next look 2 s on (Codex's second review, 18 Nov 2026).
        voiceOverLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            guard app.bundleIdentifier == "com.apple.VoiceOver" else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasGone = self.goneWatch.gone
                self.goneWatch.voiceOverStarted(flagOn: NSWorkspace.shared.isVoiceOverEnabled)
                QuickNavWatch.shared.voiceOverChanged(on: true, pid: app.processIdentifier)
                if wasGone { Log.info("VoiceOver's process started again: TurnOver's speech stopped; VoiceOver speaks") }
            }
        }
        voiceOverGoneTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lead.pollScreenLock()
                // Retry after secure input ends or VoiceOver is relaunched under an unchanged flag.
                self.retrySpeechIfAvailable()
                self.refreshSpeechOutput()
                // The flag on and no VoiceOver, four looks in a row: gone. The speech gate follows the same decision.
                let decidedGone = self.goneWatch.look(flagOn: NSWorkspace.shared.isVoiceOverEnabled, running: HandOver.voiceOverRunning)
                // Coexisting, VoiceOver's process coming or going under a flag that stays on sends no change notice:
                // the app in front is looked at afresh when it does, so TurnOver reads it while VoiceOver isn't there.
                let reading = HandOver.voiceOverReading
                if Coexist.on, reading != self.voiceOverWasReading {
                    self.voiceOverWasReading = reading
                    QuickNavWatch.shared.voiceOverChanged(on: reading)
                    if reading { self.lead.coexistVoiceOverBackOn() }
                    self.lead.initialTakeOverPending = true
                    if let front = NSWorkspace.shared.frontmostApplication { self.lead.look(at: front) }
                    self.reconcileVoiceOverMute()
                }
                // The other way round: VoiceOver on and running while TurnOver still leads. macOS's change notice never
                // came for a tester (15 Oct 2026: he turned VoiceOver on by hand, TurnOver kept the keys, and
                // only Activity Monitor could stop it). Two looks, 2 s apart, so a hand-over in progress isn't mistaken.
                if !Coexist.on, NSWorkspace.shared.isVoiceOverEnabled, HandOver.voiceOverRunning, self.activation != nil {
                    self.voiceOverOnChecks += 1
                    if self.voiceOverOnChecks >= 2 {
                        self.voiceOverOnChecks = 0
                        Log.warning("VoiceOver is on and running while TurnOver leads, and no change notice came: stepping aside")
                        self.voiceOverChanged(true)
                    }
                    return
                }
                self.voiceOverOnChecks = 0
                if Coexist.on {
                    guard !HandOver.shutdown.begun, !self.lead.locked,
                          let recovery = self.goneWatch.restartIfNeeded() else { return }
                    switch recovery {
                    case .launch(let id, let announce):
                        if announce {
                            Watchdog.sayOutside(String(localized: "VoiceOver stopped. Restarting it.", comment: "Recovery warning"))
                        }
                        HandOver.noteOwnStart()
                        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Library/CoreServices/VoiceOver.app"),
                            configuration: NSWorkspace.OpenConfiguration()) { [weak self] app, error in
                            let ok = app != nil && error == nil
                            DispatchQueue.main.async { self?.goneWatch.opened(id, accepted: ok) }
                        }
                    case .exhausted:
                        Watchdog.sayOutside(String(localized: "VoiceOver did not restart. Try your VoiceOver shortcut.", comment: "Recovery warning"))
                    }
                    return
                }
                guard decidedGone else { return }
                guard !self.active else { return }
                Log.warning("VoiceOver: macOS says it's on but it isn't running (crashed or stopped); TurnOver speaks")
                self.activate()
                Speech.speakMessage(String(localized: "VoiceOver stopped. TurnOver is speaking.", comment: "Spoken message"))
            }
        }
    }

    /// The first report of VoiceOver's state is TurnOver starting, not a change by hand: the swap setting does not apply to it.
    private var sawVoiceOverState = false
    /// The swap off and VoiceOver on while TurnOver was speaking: TurnOver is quiet until VoiceOver goes off.
    private var heldForVoiceOver = false

    private func voiceOverChanged(_ on: Bool) {
        QuickNavWatch.shared.voiceOverChanged(on: on)
        // The person's own toggle, heard by the key tap just before: theirs, over any recovery or hand-over of TurnOver's
        // (VoiceOverChangeOrigin; Codex's second review, 18 Nov 2026).
        let person = HandOver.personToggle.take(secureInputNow: IsSecureEventInputEnabled())
        let byPerson = person == .person
        if byPerson { Log.info("VoiceOver \(on ? "on" : "off"): your own toggle, heard by the keys") }
        let recoveryClaims = inputActivation.takeAutomaticVoiceOverRestore(on: on, readerChoice: HandOver.choice.value)
        let byInputRecovery = recoveryClaims && !byPerson
        HandOver.newChoice()   // VoiceOver turned on or off, by hand too: a recovery's late fallback stands down
        Log.info("VoiceOver is \(on ? "on" : "off")")
        let starting = !sawVoiceOverState
        sawVoiceOverState = true
        // TurnOver's own start of VoiceOver (its watchdog, quit or a failure), in this process or the one before a
        // restart: taken by this "on", so the person's own toggle after it is theirs; an "off" cancels it, except the
        // first report as TurnOver starts, when that start may still be coming (18 Nov 2026).
        let verdict = HandOver.ownStart.report(on: on, starting: starting)
        // Its start claims the "on" only when the keys were heard all the while with no press of the person's: one
        // heard, or keys not heard long enough to know, leaves it theirs (never overridden on a guess).
        let byOwnStart = OwnVoiceOverStart.isOwnStart(verdict, person: person)
        if byOwnStart { Log.info("VoiceOver on: TurnOver's own start (its watchdog, quit or a failure); no choice by hand") }
        if verdict == .ours, person == .unheard { Log.info("VoiceOver on: TurnOver had started it, but the keys were not heard long enough to tell it from your toggle; taken as yours") }
        if verdict == .stale { Log.info("VoiceOver on: TurnOver's own start was too long ago, or the clock went back; taken as a change by hand") }
        defer { refreshWindowsLayer() }
        // Recheck the foreground reader after either a manual VoiceOver change or a listed app's hand-over.
        // The lock's own VoiceOver, noticed late (after the wake, before or after the unlock): no pin, no yielding.
        let byLock = on && lead.takeLockVoiceOverOn()
        if byLock { Log.info("VoiceOver on: the lock screen's own, noticed late") }
        if Coexist.on {
            if on { lead.coexistVoiceOverBackOn() }
            Log.info("coexist: VoiceOver is \(on ? "on" : "off"); checking the foreground reader")
            if !on { lead.yieldedToVoiceOverByHand = false }
            if let front = NSWorkspace.shared.frontmostApplication { lead.look(at: front) }
            reconcileVoiceOverMute()
            return
        }
        lead.voiceOverChanged(on: on, byLock: byLock, byInputRecovery: byInputRecovery, byOwnStart: byOwnStart, byPerson: byPerson)
        // Screen reader behaviour (22 Oct 2026): the swap is a setting. Off, VoiceOver's key changes nothing of TurnOver's.
        // VoiceOver going off ends any yielding, whatever the swap setting says.
        if !on { lead.yieldedToVoiceOverByHand = false }
        if !config.applications.swapWithVoiceOver, !starting {
            // The swap off: neither reader turns the other on or off, but one speaks at a time (25 Oct 2026: with the
            // swap off, VoiceOver turned on by hand left both talking). VoiceOver on quietens TurnOver; VoiceOver off
            // brings it back only if that is what quietened it, since TurnOver's own key is the way it comes on.
            if on {
                if inputActivation.yieldToVoiceOver() {
                    Log.info("VoiceOver on; TurnOver is quiet until it goes off (the swap is off)")
                    heldForVoiceOver = true
                    deactivate()
                }
            } else if heldForVoiceOver {
                // Off while the Mac is still locked or asleep, TurnOver may not take the keys (activate refuses behind
                // the lock): it stays held, and takes them once the Mac is unlocked (readerAfterUnlock). Cleared here,
                // nothing brought it back at the unlock (13 Nov 2026: no reader for 16 s, until the owner restarted it).
                // The lock screen still up, by the session too (the watcher's flag clears at the unlock notice, before the
                // lock screen has gone; Codex's second review, 14 Nov 2026): the keys wait for readerAfterUnlock's checks.
                if lead.locked || LeadWatcher.screenIsLocked {
                    Log.info("VoiceOver off while the Mac is locked; TurnOver takes the keys once it is unlocked")
                    readerAfterUnlock()
                    return
                }
                heldForVoiceOver = false
                Log.info("VoiceOver off; TurnOver speaks again (the swap is off)")
                activate()
            }
            return
        }
        // Only a change made by hand counts as yielding: a hand-over TurnOver posted itself (the lock screen) does not.
        // Nor one noticed while the Mac is locked or asleep: the lock's own, its notice held back until the wake, long
        // after the three-second window (26 Oct 2026; the lead watcher clears the flag again on the unlock as well).
        if on, !starting, !lead.isOurChange(on: on, byPerson: byPerson), !lead.locked, !byLock, !byInputRecovery, !byOwnStart {
            lead.yieldedToVoiceOverByHand = true
            Log.info("VoiceOver turned on by hand: TurnOver steps back until it goes off or TurnOver's key")
        }
        // VoiceOver off with the lock screen still up: TurnOver's keys wait for the lock screen to go (readerAfterUnlock).
        if !on, lead.locked || LeadWatcher.screenIsLocked {
            Log.info("VoiceOver off while the Mac is locked; TurnOver takes the keys once it is unlocked")
            readerAfterUnlock()
            return
        }
        if on { deactivate() } else { activate() }
    }

    /// Once the Mac is unlocked and secure input is off: if neither reader is on, TurnOver takes the keys. VoiceOver can
    /// go off behind the lock, where TurnOver may not start, and no change of VoiceOver's follows the unlock to bring
    /// TurnOver back: the Mac had no reader at all for 16 s after an unlock (13 Nov 2026, 20:24:46). TurnOver turned off
    /// by its own key (suspended) is the user's choice and is left alone.
    /// Only once the Mac is ready for it, looked at again every half second for 30 s: the lock screen gone (by the
    /// session, not the watcher's own flag), secure input off, an ordinary app in front and TurnOver's input allowed
    /// (Codex's review, 14 Nov 2026: the wait for secure input gives up after 15 s, and the flag is cleared at the unlock).
    private func readerAfterUnlock(tries: Int = 0) {
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        guard activation == nil, !active else { return }
        guard !lead.suspended else { return }
        let ready = !LeadWatcher.screenIsLocked && !IsSecureEventInputEnabled()
            && NSWorkspace.shared.frontmostApplication?.activationPolicy == .regular && InputAccess.granted
        guard ready else {
            if tries < 60 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.readerAfterUnlock(tries: tries + 1) } }
            else { Log.warning("unlocked with neither reader on, and the Mac not ready for TurnOver's keys after 30 s") }
            return
        }
        heldForVoiceOver = false
        Log.warning("unlocked with neither reader on; TurnOver takes the keys")
        activate()
    }

    /// "NVDA and JAWS keys where VoiceOver reads too": the small key layer runs while VoiceOver leads (TurnOver's own
    /// layer does the same translations while TurnOver leads).
    private func refreshWindowsLayer() {
        // NVDA keys where VoiceOver reads (docs/KEYBOARD-STYLES-PLAN.md step 2, 19 Oct 2026; shelved since 6 Oct, back with
        // Windy folded in): on in a Windows-family style while TurnOver is running but not the reader of the app in
        // front. Off where TurnOver reads (its own tap has the keys) and when TurnOver is switched off.
        // Its setting turns it off: the layer takes Caps Lock where VoiceOver reads, so VoiceOver's own Caps Lock keys
        // (VO-F7, VO-F8, VO-M) are the NVDA key's there (21 Oct 2026).
        if config.general.windowsKeys, config.general.keysWhereVoiceOverReads, activation == nil, !active, !yieldedAfterMuteFailure,
           (Coexist.on ? canTakeOver() : !lead.suspended), InputAccess.granted, NSWorkspace.shared.isVoiceOverEnabled {
            WindowsKeyLayer.shared.start()
        } else {
            WindowsKeyLayer.shared.stop()
        }
    }

    private func speechOutputUnavailable(_ failure: SpeechOutputFailure, from source: SpeechPlayer, readerChoice: Int) {
        // A delivery can wait on main while a key cancels speech, the user picks a reader, or a replacement player
        // starts. Wake grace leaves the incident pending: the responsive speech queue offers it again afterwards.
        let state: SpeechOutputRecovery.ReaderState
        if !active || lead.suspended { state = .inactive }
        else if source.isPaused || (Speech.mode != .talk && Speech.mode != .onDemand) { state = .intentionallyQuiet }
        else if lead.locked || Watchdog.shared.inGrace { state = .waking }
        else { state = .required }
        SpeechOutputRecovery.receive(failure, isCurrent: Speech.player === source && HandOver.choice.value == readerChoice, state: state) {
            Log.error("speech: required output made no \(failure.stage == .rendering ? "rendered frames" : "playback progress") within 4 s; handing back to VoiceOver")
            lead.suspended = true   // no automatic take-back into the failed output path; TurnOver's key retries it
            KeyboardHandler.bypass = true
            // Release first: deactivation closes the braille driver, which may wait on hardware. A speech failure
            // must not keep VoiceOver muted or postpone starting it while that unrelated close finishes.
            VoiceOverTap.release()
            HandOver.bringVoiceOverBack("speech output failed")
            Watchdog.sayOutside(String(localized: "TurnOver's speech output stopped. Handing back to VoiceOver. Press Command Control Period to try TurnOver again.", comment: "Spoken message"))
            deactivate()
        }
    }

    // VoiceOver's output command shares its audio with native announcements. Only the user
    // choice persists. A request must never follow focus to another app or VoiceOver process.
    private var voiceSession: VoiceOverSpeechSession?
    var hasVoiceOutputSession: Bool { voiceSession != nil }
    var usesNativeSpeech: Bool { Speech.usesVoiceOverVoice && !directInput }
    private var voiceRequest: Task<Bool, Never>?
    private var failedVoiceOutput: (app: pid_t, voice: pid_t)?

    private static var voicePID: pid_t? {
        let voices = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver")
        return voices.count == 1 ? voices.first?.processIdentifier : nil
    }

    // A direct app supplies its own sound. Keep the tap available for leaving direct mode.
    private var directInput: Bool {
        guard let pid = InputManager.directPid else { return false }
        return pid == NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private var retryVoice: (app: pid_t, choice: Int)?
    private func returnUnreadyKeyboard(afterFailure session: VoiceOverSpeechSession? = nil) {
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let choice = HandOver.choice.value
        KeyboardHandler.bypass = true
        yieldedAfterMuteFailure = true
        deactivate()
        if let session { failedVoiceOutput = (session.app, session.voice) }
        if let pid, session == nil || pid == session?.app { retryVoice = (pid, choice) }
    }

    private func voiceOutputFailed(for app: pid_t?) -> Bool {
        guard let failedVoiceOutput else { return false }
        return failedVoiceOutput.app == app && failedVoiceOutput.voice == Self.voicePID
    }

    private func retrySpeechIfAvailable() {
        guard let retry = retryVoice, activation == nil else { return }
        guard retry.choice == HandOver.choice.value,
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == retry.app else {
            retryVoice = nil
            return
        }
        // A refusal blocks this VoiceOver process. Keep waiting for a replacement without retrying the same process.
        if usesNativeSpeech, voiceOutputFailed(for: retry.app) { return }
        guard canTakeOver() else {
            retryVoice = nil
            return
        }
        guard !usesNativeSpeech || (HandOver.voiceOverReading
            && Self.voicePID != nil && !IsSecureEventInputEnabled()
            && VoiceOverSettings.appleScriptEnabled() != false && !Self.systemFocusIsPasswordField()) else { return }
        retryVoice = nil
        lead.initialTakeOverPending = true
        lead.look(at: app)
    }

    private func refreshSpeechOutput() {
        guard !Uninstaller.running else { return }
        guard active, let generation = activation else { return }
        guard canTakeOver(), keyboard.isReady(generation) else {
            if usesNativeSpeech { returnUnreadyKeyboard() }
            return
        }
        guard usesNativeSpeech else {
            if let session = voiceSession { stopVoiceOutput(session) }
            return
        }
        guard HandOver.voiceOverReading,
              !IsSecureEventInputEnabled(), !Self.systemFocusIsPasswordField(),
              let app = NSWorkspace.shared.frontmostApplication, let voice = Self.voicePID else {
            returnUnreadyKeyboard()
            return
        }
        let pid = app.processIdentifier
        if let session = voiceSession, session.current(app: pid, voice: voice, activation: generation) { return }
        guard failedVoiceOutput?.app != pid || failedVoiceOutput?.voice != voice else { return }
        guard !config.applications.switchesAsAppsChange || lead.shouldLead(LeadWatcher.readerBundle(app)),
              VoiceOverSettings.appleScriptEnabled() != false,
              app == NSWorkspace.shared.frontmostApplication, activation == generation else {
            if activation == generation { returnUnreadyKeyboard() }
            return
        }
        // The previous app may also have used VoiceOver. Retire its outstanding work without
        // switching the mute on and off between two TurnOver-led apps.
        guard voiceSession != nil || VoiceOverSpeechSession.canPrepare(
            hasLease: VoiceOverTap.hasLease, muteIsCurrent: VoiceOverTap.muteIsCurrent
        ) else { returnUnreadyKeyboard(); return }
        KeyboardHandler.bypass = true
        clearVoiceOutput()
        let session = VoiceOverSpeechSession(app: pid, voice: voice, activation: generation)
        voiceSession = session
        Speech.player?.cancel()
        Speech.voiceOverSession = session
        session.beginPlayer = { [weak self, weak session] in
            if let session { self?.muteForPlayer(session) }
        }
        session.endPlayer = { [weak self, weak session] in
            guard let self, let session, self.voiceSession === session else { return }
            VoiceOverTap.release()
            self.confirmVoiceOutput(session)
        }
        VoiceOverTap.release()
        Speech.voiceOverOutput = { [weak self, weak session] text, source, reply in
            guard let self, let session, self.voiceSession === session else { return false }
            // The workspace can change before its activation notification. Never send
            // the old app's words to the new app or start the player for a stale request.
            guard !session.leftApp, session.app == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                self.scheduleSpeechRefresh(session)
                reply?(false)
                return true
            }
            guard self.outputIsCurrent(session) else { return false }
            session.offer(text, source: source, reply: reply)
            DispatchQueue.main.async { [weak self, weak session] in
                if let session { self?.sendPending(session) }
            }
            return true
        }
        Speech.cancelVoiceOverOutput = { [weak session] in session?.cancel() }
        confirmVoiceOutput(session)
    }

    private func scheduleSpeechRefresh(_ session: VoiceOverSpeechSession) {
        guard !session.leftApp else { return }
        session.leaveApp()
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session, self.voiceSession === session else { return }
            self.refreshSpeechOutput()
        }
    }

    // An app switch invalidates the request, not the user's choice of voice.
    // Retire old words immediately and let the activation observer replace the session.
    private func stillReading(_ session: VoiceOverSpeechSession) -> Bool {
        guard voiceSession === session else { return false }
        if outputIsCurrent(session) { return true }
        if session.leftApp || session.app != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            scheduleSpeechRefresh(session)
        } else {
            stopVoiceOutput(session)
        }
        return false
    }

    private func outputIsCurrent(_ session: VoiceOverSpeechSession) -> Bool {
        voiceSession === session && usesNativeSpeech && active && canTakeOver()
            && (!VoiceOverTap.hasLease || session.usingPlayer)
            && NSWorkspace.shared.isVoiceOverEnabled && !IsSecureEventInputEnabled()
            && session.current(app: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                               voice: Self.voicePID, activation: activation)
    }

    // Say All needs actual playback completions. Secrets must never enter an Apple
    // event. Let the player speak these only after the helper acknowledges the mute.
    private func muteForPlayer(_ session: VoiceOverSpeechSession) {
        guard outputIsCurrent(session), !VoiceOverTap.hasLease else { stopVoiceOutput(session); return }
        keyboard.voiceControls.value = nil
        VoiceOverTap.prepare(mayMute: { [weak self, weak session] in
            guard let self, let session else { return false }
            return session.usingPlayer && self.outputIsCurrent(session)
        }, onMuted: { [weak self, weak session] in
            guard let self, let session, self.outputIsCurrent(session), VoiceOverTap.muteIsCurrent else { return }
            session.playerMutedVoiceOver()
        }, onLost: { [weak self, weak session] _, _ in
            if let session { self?.stopVoiceOutput(session, failed: true) }
        })
    }

    private func confirmVoiceOutput(_ session: VoiceOverSpeechSession) {
        guard stillReading(session) else { return }
        // Wait out an earlier mute without starting a helper for this native session.
        switch session.step(muted: VoiceOverTap.unmutedForRemoval ? false : nil) {
        case .running: break
        case .stop: stopVoiceOutput(session, failed: true)
        case .start:
            guard let generation = activation, keyboard.isReady(generation), outputIsCurrent(session) else {
                stopVoiceOutput(session, failed: true)
                return
            }
            // Give activation speech a turn to enqueue. Until VoiceOver accepts a request
            // it keeps the keys, even after the mute helper has confirmed release.
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session else { return }
                self.sendPending(session, opening: true)
            }
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak session] in
                if let session { self?.confirmVoiceOutput(session) }
            }
        }
    }

    private func sendPending(_ session: VoiceOverSpeechSession, opening: Bool = false) {
        guard stillReading(session) else { return }
        guard let text = session.take(opening: opening) else { return }
        let app = session.app, voice = session.voice
        let request = Task.detached(priority: .userInitiated) {
            Self.output(text, in: app, via: voice)
        }
        voiceRequest = request
        Task { [weak self, weak session] in
            let ok = await request.value
            guard let self, let session, self.voiceSession === session else { return }
            self.voiceRequest = nil
            guard self.stillReading(session) else { return }
            guard ok else { self.stopVoiceOutput(session, failed: true); return }
            let first = session.replied()
            guard self.stillReading(session), let generation = self.activation, self.keyboard.isReady(generation) else { return }
            if first, session.keyboardReady {
                self.keyboard.voiceControls.value = (session.app, generation)
                KeyboardHandler.bypass = false
                Log.info("VoiceOver accepted the first speech request")
            }
            self.sendPending(session)
        }
    }

    // VoiceOver's "output" Apple event. Target this process only, never launch the app or ask for permission
    // during reading. A reply confirms acceptance only. It cannot advance continuous reading.
    nonisolated private static func output(_ text: String, in app: pid_t, via voice: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app,
              !IsSecureEventInputEnabled(), !Task.isCancelled
        else { return false }
        return VoiceOverOutput.send(text, to: voice)
    }

    private func clearVoiceOutput() {
        guard let session = voiceSession else { return }
        keyboard.voiceControls.value = nil
        voiceSession = nil
        SayAll.finishNativeReading()
        Speech.voiceOverSession = nil
        Speech.voiceOverOutput = nil
        Speech.cancelVoiceOverOutput = nil
        voiceRequest?.cancel()
        voiceRequest = nil
        if session.usingPlayer {
            Speech.player?.cancel()
            VoiceOverTap.release()
        }
        session.retire()
        Log.info("VoiceOver speech output ended")
    }

    private func stopVoiceOutput(_ session: VoiceOverSpeechSession, failed: Bool = false) {
        guard voiceSession === session else { return }
        if failed {
            Log.warning("VoiceOver output unavailable. Returning the keyboard to VoiceOver for this visit.")
            returnUnreadyKeyboard(afterFailure: session)
            return
        }
        if usesNativeSpeech, active { returnUnreadyKeyboard(); return }
        clearVoiceOutput()
        guard active, let generation = activation, needsMute else { return }
        // Return the keys to VoiceOver until the helper confirms a fresh mute.
        deactivate(forMuteRetry: true)
        finishActivation(generation)
    }

    func canTakeOver() -> Bool {
        guard !Uninstaller.running, !lead.systemOwnsForeground(NSWorkspace.shared.frontmostApplication) else { return false }
        if usesNativeSpeech, voiceOutputFailed(for: NSWorkspace.shared.frontmostApplication?.processIdentifier) {
            return false
        }
        return !HandOver.shutdown.begun && !lead.suspended && !lead.locked && (!Coexist.on || lead.sessionAvailable)
            && MenuAnywhere.shared.allowsActivation(activation)
    }

    private func activate() {
        guard activation == nil, !active, canTakeOver() else { return }
        retryVoice = nil
        yieldedAfterMuteFailure = false
        MenuAnywhere.shared.setMenuKey(voiceOverLeads: false)   // TurnOver's keymap answers Command Control M now
        WindowsKeyLayer.shared.stop()
        KeyboardHandler.bypass = true
        let inputGranted = InputAccess.granted
        if !inputGranted, InputAccess.askOnce() {
            Speech.speakMessage(String(localized: "TurnOver needs Input Monitoring for its keys. Opening System Settings, where VoiceOver will read: turn TurnOver on in the list.", comment: "Spoken message"))
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") { NSWorkspace.shared.open(url) }
        }
        let generation = keyboard.start()
        inputActivation.begin(generation)
        MenuAnywhere.shared.activationBegan(generation)
        // Caps Lock needs the physical HID watch. The event tap alone can work for Control+Option, but must
        // not swallow Caps Lock while its input permission is absent. A granted permission is accepted even
        // with Karabiner's existing exclusive-open result; that result alone does not prove missing reports.
        if KeySettings.current.capsIsTurnOver, !inputGranted { inputUnavailable(generation, awaitingPermission: true); return }
        // Setup can itself stall. Cancel the request rather than allowing a late tap to silence VoiceOver
        // after the user has already been handed back (review of #52, 28 Oct 2026).
        onMain(after: 3) { [weak self] in
            guard let self, self.activation == generation, !self.active, !self.keyboard.isReady(generation) else { return }
            self.inputUnavailable(generation)
        }
    }

    func inputUnavailable(_ generation: UInt64, awaitingPermission: Bool = false) {
        guard activation == generation else { return }
        Log.error("keyboard: input unavailable for the current activation; VoiceOver keeps the Mac")
        // Missing permission already gates the lead policy; its existing watch can retry once granted.
        // Other failures suspend automatic take-back until the user explicitly turns TurnOver on again.
        if !awaitingPermission { lead.suspended = true }
        KeyboardHandler.bypass = true
        VoiceOverTap.release()
        let needsVoiceOver = !HandOver.voiceOverReading
        HandOver.bringVoiceOverBack("TurnOver's keyboard is unavailable")
        if awaitingPermission {
            if needsVoiceOver { inputActivation.expectAutomaticVoiceOverRestore(readerChoice: HandOver.choice.value) }
            watchForInputMonitoring()   // reinstalls the watch if permission was revoked after a granted launch
        }
        Watchdog.sayOutside(String(localized: "TurnOver's keyboard is unavailable. VoiceOver is taking over. Check TurnOver's Accessibility and Input Monitoring permissions before turning TurnOver on again.", comment: "Spoken message"))
        deactivate()
    }

    private(set) var audioAccessDenied = false

    func reportAudioPermissionDenial(detail: String?) {
        audioAccessDenied = true
        let diagnostic = detail.map { " (\($0))" } ?? ""
        Log.error("coexist: Core Audio refused permission to mute VoiceOver\(diagnostic)")
        VoiceOverSpeak.sayToVoiceOver(String(localized: "VoiceOver has the keyboard. Allow TurnOver audio access in System Settings, Privacy and Security, Screen and System Audio Recording. Press Command Control Period to try TurnOver again.", comment: "VoiceOver reports a refused CoExist audio permission")) { [weak self] in
            self?.lead.suspended == true && self?.lead.locked == false && HandOver.voiceOverReading
        }
    }

    func commitActivation(_ generation: UInt64) {
        guard activation == generation, !active else { return }
        guard canTakeOver() else { deactivate(); return }
        guard keyboard.isReady(generation) else { inputUnavailable(generation); return }
        pendingMuteRetry = nil
        Watchdog.shared.active = true
        let holdSpeech = usesNativeSpeech && HandOver.voiceOverReading
        let initialApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if holdSpeech { Speech.beginActivationSpeech() }
        defer {
            if holdSpeech { Speech.finishActivationSpeech(deliver: false) }
        }
        Core.activate()
        guard activation == generation, !active, pendingMuteRetry == nil else { return }
        guard canTakeOver() else { deactivate(); return }
        // 10 Dec 2026: core setup can outlast the helper's three-second lease.
        guard !needsMute || VoiceOverTap.muteIsCurrent else { muteUnavailable(generation, .unavailable); return }
        guard inputActivation.confirm(generation, inputReady: keyboard.isReady(generation), coreActive: Core.active) else {
            if Core.active { inputUnavailable(generation) }
            else {
                Log.error("coexist: the reader did not activate; handing back to VoiceOver")
                lead.suspended = true
                deactivate()
                HandOver.bringVoiceOverBack("TurnOver could not activate")
            }
            return
        }
        refreshSpeechOutput()
        guard activation == generation, active, canTakeOver() else { return }
        if holdSpeech {
            Speech.finishActivationSpeech(deliver: initialApp == NSWorkspace.shared.frontmostApplication?.processIdentifier)
        }
        SettingsProfiles.speakPending()
        let resumed = resumingAfterMuteLoss
        resumingAfterMuteLoss = false
        KeyboardHandler.bypass = !VoiceOverSpeechSession.mayControlKeyboard(
            usesVoiceOver: usesNativeSpeech, sessionReady: voiceSession?.keyboardReady == true,
            usingPlayer: voiceSession?.playerReady == true)
        SecureInputWatch.start()
        // VoiceOver's speech settings may have been changed where it read: TurnOver takes them up (SpeechParity).
        if Coexist.on, SpeechParity.on { SpeechParity.followVoiceOver() }
        ScreenCurtain.apply()
        let gameHandover = lead.waitingGameHandover
        lead.waitingGameHandover = nil
        gameHandover?()
        // Started by Command+Control+T: TurnOver Key has just said "TurnOver on"; the first take-over is not said again.
        // At launch TurnOver names itself ("TurnOver on"); later take-overs say the usual "TurnOver on" or play the chime.
        let atLaunch = Date().timeIntervalSince(launchedAt) < 10
        if let words = LeadWatcher.nextTakeoverWords { LeadWatcher.nextTakeoverWords = nil; lead.announceTakeoverMode(words) }   // a mode's name, once
        else if resumed { return }
        else if config.general.handOverNothing { if atLaunch { announcedAtLaunch = false } }   // nothing, by choice
        else if announcedAtLaunch, atLaunch { announcedAtLaunch = false; Speech.speakMessage(Edition.editionName) }
        else if atLaunch { Speech.speakMessage(String(localized: "TurnOver on", comment: "Spoken message")) }
        else if config.general.handOverChimes { Tones.takeOver() } else { Speech.speakMessage(String(localized: "TurnOver on", comment: "Spoken message")) }
    }

    // MARK: Coexisting with VoiceOver: on and off while running

    /// The system's keyboard focus is a password field (asked briefly: a busy app is taken as no).
    private static func systemFocusIsPasswordField() -> Bool {
        // The front app's own element, with its own short timeout (the system-wide element's would set every call's).
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let f = app.element(kAXFocusedUIElementAttribute) else { return false }
        return f.string(kAXSubroleAttribute) == "AXSecureTextField"
    }

    private var secureTimer: Timer?
    private let coexistSuspension = CoexistSuspension()
    private func startCoexist() {
        // The Key helper asks, instead of quitting TurnOver: Command Control Period is on and off (16 Oct 2026). Through
        // the control channel: only TurnOver Key (signed by the same developer) can turn TurnOver off.
        SettingsBridge.startForCoexist { [weak self] in
            self?.toggleCoexist()
        }
    }
    private func toggleCoexist() {
        if PracticeWindow.route(.period) { return }
        // Period is the explicit retry after audio denial. Do not block that retry on the last result.
        if !active, !audioAccessDenied, MenuAnywhere.shared.recoverPermissions() { return }
        audioAccessDenied = false
        failedVoiceOutput = nil
        retryVoice = nil
        inputActivation.readerSelected()
        let manualUnlockTakeover = lead.allowManualTakeoverAfterUnlockTimeout()
        if lead.suspended || yieldedAfterMuteFailure || manualUnlockTakeover {
            lead.suspended = false
            // 10 Dec 2026, the CoExist audit review: resume retires a queued handback, and keeps VoiceOver off for direct apps and games.
            coexistSuspension.resume(foreground: lead.coexistRestoreForeground(NSWorkspace.shared.frontmostApplication),
                                     retireRestore: { HandOver.newChoice() })
            lead.initialTakeOverPending = true
            lead.yieldedToVoiceOverByHand = false   // turned on by its own key: it takes the app in front again
            if !yieldedAfterMuteFailure {
                Speech.speakMessage(String(localized: "TurnOver on", comment: "Spoken message"))
            }
            if manualUnlockTakeover {
                lead.handOver(voiceOverOn: false)
            } else if !Coexist.on, !config.applications.swapWithVoiceOver {
                activate()   // on by its key, whatever VoiceOver is doing: the swap is off
            } else if let front = NSWorkspace.shared.frontmostApplication {
                if yieldedAfterMuteFailure, front.activationPolicy == .regular,
                   let bundle = front.bundleIdentifier ?? Games.leadKey(for: front), lead.shouldLead(bundle) {
                    // The retry key requests a handover even when app changes do not switch readers.
                    lead.handOver(voiceOverOn: false)
                } else {
                    lead.look(at: front)
                }
            }
            refreshWindowsLayer()
        } else {
            lead.suspended = true
            let suspension = coexistSuspension.begin()
            // Said before TurnOver steps back, with its own voice: VoiceOver's is silent here (the code review, 17 Oct 2026).
            Speech.speakMessage(String(localized: "TurnOver off", comment: "Spoken message"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, !HandOver.shutdown.begun else { return }
                self.coexistSuspension.finish(suspension, release: { self.deactivate() }, restore: {
                    HandOver.bringVoiceOverBack("TurnOver was suspended", mayFallback: { [weak self] in
                        guard let self, !HandOver.shutdown.begun else { return false }
                        return self.coexistSuspension.mayRestore(
                            suspension, foreground: self.lead.coexistRestoreForeground(NSWorkspace.shared.frontmostApplication),
                            suspended: self.lead.suspended)
                    })
                    self.refreshWindowsLayer()
                })
            }
        }
    }
    /// Quit from the menu while coexisting: VoiceOver gets its apps back first, then TurnOver goes.
    func quitRestoringVoiceOver() {
        // AppKit shuts down input and restores VoiceOver before driver teardown.
        KeyboardHandler.bypass = true
        VoiceOverTap.release()
        NSApp.terminate(nil)   // applicationShouldTerminate removes the Activity first when coexisting (main.swift)
    }

    /// Quitting: the tap and the watchdog go first, before VoiceOver is turned on. The tap stayed up through the
    /// hand-over and swallowed keys for up to 4 s at a menu quit (code review, 16 Oct 2026).
    func shutDown() {
        clearVoiceOutput()
        // No reader decision runs from here on: the quit brings VoiceOver back (Codex's second review, 18 Nov 2026).
        HandOver.shutdown.begin()
        lead.stopForShutdown()
        inputActivation.cancel()
        KeyboardHandler.bypass = true
        Watchdog.shared.active = false
        VoiceOverTap.endQuitHold("TurnOver quitting")   // 11 Dec 2026: nothing of VoiceOver's stays muted past the quit
        VoiceOverTap.release()
        keyboard.stop()
        Log.info("quit: the keyboard tap stopped")
    }

    func deactivate(forMuteRetry: Bool = false) {
        retryVoice = nil
        pendingHandover = nil
        clearVoiceOutput()
        if !forMuteRetry { failedVoiceOutput = nil }
        MenuAnywhere.shared.setMenuKey(voiceOverLeads: true)   // the tap is down: Command Control M is a hot key
        SecureInputWatch.stop()
        Watchdog.shared.active = false
        let wasActive = active
        KeyboardHandler.bypass = true
        VoiceOverTap.release()
        if forMuteRetry, let generation = activation {
            resumingAfterMuteLoss = resumingAfterMuteLoss || wasActive
            inputActivation.begin(generation)
        } else {
            lead.waitingGameHandover = nil
            pendingMuteRetry = nil
            muteFailureCount = 0
            resumingAfterMuteLoss = false
            inputActivation.cancel()
            keyboard.stop()
        }
        if wasActive, !forMuteRetry {
            // The falling chime as VoiceOver takes over (words would collide with VoiceOver's own "VoiceOver on").
            if config.general.handOverChimes, !config.general.handOverNothing { Tones.handBack() }
        }
        // This also covers a reader choice which cancelled activation before this call.
        if TurnOverMenu.shared.isOpen { TurnOverMenu.shared.close() }
        Core.deactivate()
        refreshWindowsLayer()
        ScreenCurtain.off()   // VoiceOver's own takes over (its setting stays as the user left it)
    }
}
