// SPDX-License-Identifier: GPL-3.0-or-later
// VoiceOver silenced at the system's audio level (18 Oct 2026: "voiceover must have some output stream
// somewhere that goes to the soundcard, can't we just intercept that and have a discrete signal to turn it on and
// off?"). The silencing itself is the open helper voiceover-quiet (Helpers/voiceover-quiet, MIT): a Core Audio
// process tap on VoiceOver, set to mute, that records and sends nothing. It is a separate program so anyone can read
// all of it (18 Oct 2026: publish "the little bit that kills VoiceOver audio"). TurnOver starts it once and
// prepares, mutes and releases it down a pipe; TurnOver going, for any reason, closes the pipe, the helper ends, and VoiceOver is
// heard. Tested by ear: switching between TurnOver's apps and VoiceOver's "absolutely seamless".
import AppKit
import TurnOverCore

@MainActor
enum VoiceOverTap {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "voMuteTap") as? Bool ?? true }
    static var on: Bool {
        guard #available(macOS 14.2, *) else { return false }
        return enabled && helperURL != nil
    }
    private static var lease: CoexistMuteLease?
    private static var nextLease: UInt64 = 0
    static var hasLease: Bool { lease != nil }
    static var muteIsCurrent: Bool { lease?.canRenew == true && process?.isRunning == true }
    static var wantedSilent: Bool { lease?.wantedSilent == true }
    // 14 Nov 2026: a mute request is not confirmation. A short-lived helper status is
    // tied to VoiceOver's actual pid; a restart, pipe loss or changed request invalidates it.
    private static var confirmation = VoiceOverMuteConfirmation()
    /// The current helper's answers to "off" (10 Dec 2026, the CoExist audit); a new helper starts a new count.
    private static var releaseAcks = CoexistReleaseAcks()
    private static var endingHelpers: [Process] = []
    /// Uninstall may proceed once the tap is off or its owning process has exited.
    static var unmutedForRemoval: Bool {
        endingHelpers.removeAll { !$0.isRunning }
        return lease == nil && !quitHold.isHolding && endingHelpers.isEmpty &&
            (process?.isRunning != true || releaseAcks.settled)
    }
    private static var lastProbe = -Double.infinity
    private static var probeSequence = 0
    // Only the isolated executable-source harness installs this boundary driver. The
    // actual getter and final confirmation read remain under test, without a helper.
    private static var announcementTestDriver: (() -> Void)?
    static var announcementConfirmation: Bool? {
        guard announcementTestDriver != nil || on else {
            if process?.isRunning == true { return nil }
            return wantedSilent ? nil : false
        }
        let now = announcementTestDriver == nil ? ProcessInfo.processInfo.systemUptime : 1
        let pid = announcementTestDriver == nil ? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver").first?.processIdentifier ?? 0 : 123
        if let announcementTestDriver { announcementTestDriver() }
        else if let input = ensureHelper() {
            // Reuse an unexpired acknowledgement while the helper remains alive. Probing
            // every readiness check would revoke it again before the settling delay ends.
            if now - lastProbe >= 0.1, confirmation.value(pid: pid, wanted: wantedSilent, now: now) == nil {
                lastProbe = now
                probeSequence += 1
                let token = String(probeSequence)
                confirmation.expect(token)
                send("status " + token, to: input)
            }
        }
        // Restarting, requesting status, or a failed pipe write can invalidate the old reply.
        return confirmation.value(pid: pid, wanted: wantedSilent, now: now)
    }
    /// Exercises this getter after each operation that can revoke a previously good reply.
    static func testAnnouncementInvalidation() -> Bool {
        let saved = confirmation
        let savedLease = lease
        defer { confirmation = saved; lease = savedLease; announcementTestDriver = nil }
        lease = CoexistMuteLease(1)
        _ = lease?.receive("prepared 1")
        func seed() {
            confirmation.reset()
            confirmation.expect("a")
            _ = confirmation.consume(Data("status 123 on a\n".utf8), now: 1)
        }
        seed()
        announcementTestDriver = {}
        guard announcementConfirmation == true else { return false }
        // Helper restart, new status probe, and a failed pipe write all revoke the reply.
        let invalidations: [() -> Void] = [
            { confirmation.reset() },
            { confirmation.expect("b") },
            {
                // A read-only descriptor produces a real failed write without SIGPIPE,
                // launching a helper, or changing the Mac's VoiceOver state.
                let handle = FileHandle(forReadingAtPath: "/dev/null")!
                defer { try? handle.close() }
                send("status b", to: handle)
            }
        ]
        for invalidate in invalidations {
            seed()
            announcementTestDriver = invalidate
            guard announcementConfirmation == nil else { return false }
        }
        return true
    }
    private static var mayMute: (() -> Bool)?
    private static var onMuted: (() -> Void)?
    private static var onLost: ((CoexistMuteLease.Loss, String?) -> Void)?
    private static var stillTimer: Timer?
    private static var process: Process?
    private static var input: FileHandle?
    /// The helper's pid, for the watchdog's thread.
    nonisolated private static let helperPid = Locked<pid_t>(0)

    private static var helperURL: URL? {
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/voiceover-quiet")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    static var permissionPromptInFront: Bool { SystemPrompts.permissionPromptInFront }

    /// 10 Dec 2026: the first device start can ask for audio access. Keep VoiceOver's
    /// sound and keys until the same helper has prepared unmuted and acknowledged the mute.
    static func prepare(mayMute: @escaping () -> Bool,
                        onMuted: @escaping () -> Void, onLost: @escaping (CoexistMuteLease.Loss, String?) -> Void) {
        guard lease == nil else { return }
        endQuitHold("a new mute")
        // Several preparations can belong to one keyboard request. A reply or timeout from an
        // earlier attempt must never confirm or release its replacement.
        nextLease &+= 1
        let generation = nextLease
        lease = CoexistMuteLease(generation)
        self.mayMute = mayMute
        self.onMuted = onMuted
        self.onLost = onLost
        guard on else { lost(detail: "audio tap or helper is unavailable"); return }
        guard let input = ensureHelper() else { return }
        send("prepare \(generation)", to: input)
        onMain(after: 10) {
            guard lease?.generation == generation, stillTimer == nil else { return }
            lost(detail: "the helper timed out")
        }
    }

    static func release() {
        guard let held = lease else { return }
        let wasMuted = muteIsCurrent
        lease = nil
        mayMute = nil
        onMuted = nil
        onLost = nil
        stillTimer?.invalidate()
        stillTimer = nil
        confirmation.reset()
        guard let input, process != nil else { endQuitHold(sendingOff: false); return }
        // 11 Dec 2026: a listed app's off toggle keeps VoiceOver's off announcement unheard (CoexistQuitHold). TurnOver
        // lets go now as before; only the helper's tap on the quitting process stays, renewed once, until it goes.
        if quitHold.begin(now: ProcessInfo.processInfo.systemUptime, flagOn: NSWorkspace.shared.isVoiceOverEnabled,
                          pid: voiceOverPid, muted: wasMuted) {
            Log.info(quitHoldIsHandOver ? "hand-over: holding VoiceOver's mute through its quit" : "coexist mute: holding through VoiceOver's quit")
            send("still \(held.generation)", to: input)
            watchQuitHold()
            return
        }
        sendOff()
    }

    /// Ends a hold through VoiceOver's quit now: a new mute, TurnOver quitting, or the helper gone.
    static func endQuitHold(_ why: String = "ended", sendingOff: Bool = true) {
        quitHold.disarm()
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        guard let ms = quitHold.end(now: ProcessInfo.processInfo.systemUptime).map({ Int($0 * 1000) }) else { return }
        Log.info("\(quitHoldIsHandOver ? "hand-over: VoiceOver's mute" : "coexist mute:") held through VoiceOver's quit, \(ms) ms (\(why))")
        if sendingOff { sendOff() }
    }

    /// The listed app's off toggle is posted: the next release, within a few seconds, may hold through the quit.
    static func holdNextReleaseThroughQuit() {
        guard quitHoldTimer == nil else { return }
        quitHoldIsHandOver = false
        quitHold.arm(now: ProcessInfo.processInfo.systemUptime)
    }

    /// 11 Dec 2026 (the maintainer: "that turn on and off thing is great, can we include that in the VoiceOver taking over
    /// in the non-CoExist?"). Without CoExist there is no standing tap, so the hand-over makes one: VoiceOver's running
    /// process is muted first, then `post` posts the off toggle, and the mute is held through VoiceOver's quit by the
    /// same CoexistQuitHold (its endings and 2.5 s cap). The toggle waits at most `limit` for the mute; unconfirmed by
    /// then, or with no helper, audio access or reading VoiceOver to tap, `post` runs straight away and VoiceOver is
    /// heard as before. Nothing here blocks main. `post` answers whether it posted the toggle.
    // The caller says whether VoiceOver is reading: Tools/tests/mode-wiring-test.sh compiles this file without HandOver.
    static func muteForHandOver(within limit: Double = 0.3, voiceOverReading: Bool, post: @escaping @MainActor () -> Bool) {
        let t0 = ProcessInfo.processInfo.systemUptime
        func ms() -> Int { Int((ProcessInfo.processInfo.systemUptime - t0) * 1000) }
        let pid = voiceOverPid
        // Audio access is never asked for in the middle of a hand-over: only once a mute has been confirmed on this Mac
        // (CoExist, or an earlier hand-over) is the helper's first, unmuted step known to bring no permission prompt.
        let unavailable: String? = !on ? "audio tap or helper unavailable"
            : !UserDefaults.standard.bool(forKey: tapProvenKey) ? "audio access not yet confirmed on this Mac"
            : lease != nil || quitHold.isHolding ? "a mute already in use"
            : permissionPromptInFront ? "a permission prompt is in front"
            : !voiceOverReading || pid == 0 ? "VoiceOver isn't reading" : nil   // never a VoiceOver starting
        if let unavailable {
            Log.info("hand-over: VoiceOver not muted (\(unavailable))")
            _ = post()
            return
        }
        handOverAttempt &+= 1
        let attempt = handOverAttempt
        handOverPending = attempt
        handOverLease = nil
        func ours() -> Bool { handOverLease?.attempt == attempt && lease?.generation == handOverLease?.generation }
        func settle(muted: Bool, _ why: String) {
            guard handOverPending == attempt else { return }
            handOverPending = nil
            guard muted, ours() else {
                Log.info("hand-over: VoiceOver not muted (\(why))")
                if ours() { release() }
                _ = post()
                return
            }
            Log.info("hand-over: VoiceOver muted for its quit (\(ms()) ms)")
            quitHoldIsHandOver = true
            quitHold.arm(now: ProcessInfo.processInfo.systemUptime)
            guard post() else {
                quitHold.disarm()
                if ours() { release() }
                Log.info("hand-over: toggle not posted; VoiceOver's mute let go")
                return
            }
            // Let go once the flag goes off: the release then becomes the hold through the quit. Let go anyway if the
            // flag stays on (the toggle swallowed) or the process changes, so VoiceOver is heard.
            let end = ProcessInfo.processInfo.systemUptime + 2
            func check() {
                guard ours() else { return }   // released elsewhere; that release held through the quit if it could
                let flagOn = NSWorkspace.shared.isVoiceOverEnabled
                if flagOn, voiceOverPid == pid, ProcessInfo.processInfo.systemUptime < end {
                    onMain(after: 0.05) { check() }
                    return
                }
                if flagOn { Log.info("hand-over: VoiceOver still on 2 s after the toggle, or a new VoiceOver; its mute let go") }
                release()
            }
            check()
        }
        prepare(mayMute: { (handOverPending == attempt || ours()) && voiceOverPid == pid },
                onMuted: { settle(muted: true, "") },
                onLost: { _, detail in settle(muted: false, detail ?? "the mute was lost") })
        if let generation = lease?.generation { handOverLease = (attempt, generation) }
        else { settle(muted: false, "the helper couldn't start") }
        onMain(after: limit) { settle(muted: false, "not confirmed within \(Int(limit * 1000)) ms") }
    }
    private static let tapProvenKey = "voMuteTapConfirmed"
    private static var handOverAttempt: UInt64 = 0
    private static var handOverPending: UInt64?
    /// The lease a hand-over's mute made, so a later CoExist lease is never let go by it.
    private static var handOverLease: (attempt: UInt64, generation: UInt64)?
    /// Whether the armed or current quit hold is a hand-over's (no CoExist), not a listed app's.
    private static var quitHoldIsHandOver = false

    private static var quitHold = CoexistQuitHold()
    private static var quitHoldTimer: Timer?
    private static var voiceOverPid: pid_t {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver").first?.processIdentifier ?? 0
    }

    private static func watchQuitHold() {
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in MainActor.assumeIsolated {
            let step = quitHold.step(now: ProcessInfo.processInfo.systemUptime, flagOn: NSWorkspace.shared.isVoiceOverEnabled,
                                     pid: voiceOverPid, coexistOn: Coexist.on || quitHoldIsHandOver, helperRunning: process?.isRunning == true)
            if case .release(let why) = step { endQuitHold(why) }
        } }
        quitHoldTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func sendOff() {
        guard let input, let helper = process else { return }
        // 10 Dec 2026, the CoExist audit: a helper held in Core Audio cannot run "off", and its tap would keep
        // VoiceOver muted. Past the deadline it is ended; its tap goes with it, so the deadline is not tied to that thread.
        let ticket = releaseAcks.send()
        send("off", to: input)
        onMain(after: 2) {
            guard process === helper, !releaseAcks.isAcknowledged(ticket) else { return }
            Log.warning("VoiceOver quiet: the helper did not confirm off within 2 s; ending it so VoiceOver is heard")
            helperEnded()
        }
    }

    private static func lost(_ reason: CoexistMuteLease.Loss = .unavailable, detail: String? = nil) {
        let notify = onLost
        release()
        if let notify { notify(reason, detail) }
        else if let detail { Log.warning("VoiceOver quiet: \(detail)") }
    }

    private static func send(_ word: String, to handle: FileHandle) {
        do { try handle.write(contentsOf: Data((word + "\n").utf8)) }
        catch {
            helperEnded(detail: word == "off" ? nil : "the helper didn't take \(word) (\(error.localizedDescription))")
        }
    }

    private static func helperEnded(detail: String? = nil) {
        // 10 Dec 2026: an unusable command pipe cannot deliver off. End its owner so
        // the tap also disappears if the helper is waiting in Core Audio.
        if let process, process.isRunning {
            endingHelpers.removeAll { !$0.isRunning }
            endingHelpers.append(process)
            process.terminate()
        }
        try? input?.close()
        input = nil
        process = nil
        helperPid.value = 0
        confirmation.reset()
        endQuitHold("the helper ended", sendingOff: false)
        lost(detail: detail)
    }

    /// The helper, started on first need; a fresh one if the last ended.
    private static func ensureHelper() -> FileHandle? {
        if let process {
            guard process.isRunning, let input else { helperEnded(); return nil }
            return input
        }
        confirmation.reset()
        guard let url = helperURL else { lost(detail: "the helper is missing"); return nil }
        let p = Process()
        p.executableURL = url
        let toHelper = Pipe(), fromHelper = Pipe()
        p.standardInput = toHelper
        p.standardOutput = fromHelper
        p.standardError = FileHandle.nullDevice
        fromHelper.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            // The helper gone: nothing more to read (left set, the handler was called again and again on the end).
            guard !data.isEmpty else {
                h.readabilityHandler = nil
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    guard process === p else { return }
                    helperEnded()
                } }
                return
            }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard process === p else { return }
                for text in confirmation.consume(data, now: ProcessInfo.processInfo.systemUptime) {
                    releaseAcks.receive(text)
                    handleReply(text)
                }
            } }
        }
        // Only if it's still the current helper: a terminated predecessor cannot confirm its successor.
        p.terminationHandler = { ended in DispatchQueue.main.async { MainActor.assumeIsolated {
            guard process === ended else { return }
            helperEnded()
        } } }
        do { try p.run() }
        catch { lost(detail: "couldn't start the helper: \(error.localizedDescription)"); return nil }
        confirmation.reset()
        process = p; input = toHelper.fileHandleForWriting; helperPid.value = p.processIdentifier
        releaseAcks = CoexistReleaseAcks()
        return input
    }

    private static func handleReply(_ text: String) {
        guard let action = lease?.receive(text) else { return }
        if case .release(let reason) = action {
            if reason == .permissionDenied { UserDefaults.standard.removeObject(forKey: tapProvenKey) }
            lost(reason, detail: text)
            return
        }
        guard mayMute?() == true, let generation = lease?.generation, let input else { lost(); return }
        switch action {
        case .mute:
            // The permission sheet may have appeared during the unmuted preparation.
            guard !permissionPromptInFront else { lost(); return }
            send("on \(generation)", to: input)
        case .takeKeys:
            // 11 Dec 2026: audio access is proven, so a hand-over without CoExist may mute VoiceOver (muteForHandOver).
            if !UserDefaults.standard.bool(forKey: tapProvenKey) { UserDefaults.standard.set(true, forKey: tapProvenKey) }
            let timer = Timer(timeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated {
                guard lease?.generation == generation else { return }
                guard mayMute?() == true, lease?.renew() == true else { lost(); return }
                send("still \(generation)", to: input)
            } }
            stillTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            onMuted?()
        case .release: break
        }
    }

    /// From the watchdog's thread while TurnOver's main thread is stuck: the helper ended, so VoiceOver is heard.
    nonisolated static func emergencyOff() -> Bool {
        helperPid.lock.lock(); defer { helperPid.lock.unlock() }
        let pid = helperPid.unsafeValue
        return pid != 0 && kill(pid, SIGTERM) == 0
    }
}
