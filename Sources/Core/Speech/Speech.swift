// SPDX-License-Identifier: GPL-3.0-or-later
// Speech (NVDA: speech.speech). What to say for an object, a range of text, a
// typed character, a selection change — and the sequencing: speech queues; a
// gesture cancels it (the input manager does that, NVDA's way), so the reader
// never falls behind the user.
//
// The engine underneath is TurnOverSpeech's SpeechPlayer (the Mac-specific path:
// AVSpeechSynthesizer as a renderer, our own player for cancellation).
import Foundation
import TurnOverSpeech
import ApplicationServices
import AppKit
import TurnOverAX

public enum OutputReason { case focus, focusEntered, caret, query, change, message, sayAll, selection, mouse }

/// NVDA's speech modes, cycled by NVDA+S: talk; beeps (a short tone where speech would be); off; on demand (only
/// what a reporting command asks for: the time, the current line, the title …).
public enum SpeechMode { case off, talk, onDemand, beeps }

public enum Speech {
    public static var player: SpeechPlayer! {
        didSet {
            outputSubmissions.removeAll()
            oldValue?.monitorRequiredOutput(false)
            SpeechPlayer.current = player
            player?.monitorRequiredOutput(mode == .talk || mode == .onDemand)
        }
    }
    public static var mode: SpeechMode = .talk {
        didSet { player?.monitorRequiredOutput(mode == .talk || mode == .onDemand) }
    }
    /// On-demand mode: speech allowed until then, set as a reporting command starts (ScriptHandler).
    nonisolated(unsafe) public static var demandedUntil = Date.distantPast
    nonisolated(unsafe) private static var lastBeep = Date.distantPast
    public private(set) static var lastSpoken = ""
    // Keep only the privacy status of a protected phrase, even if the utterance cannot be delivered.
    static private(set) var lastPhraseIsPrivate = false
    /// What was said, kept in memory for a feedback report the tester asks to include speech in: the log on disk
    /// holds lengths only (a code review, 14 Oct 2026: it held 30 days of mail, chat and Terminal). The last
    /// 3,000 phrases; never the private ones.
    nonisolated public static let history = Locked<[(at: Date, text: String)]>([])
    /// Words in the log instead of lengths, for a developer's own Mac: defaults write com.turnover.reader logSpeech -bool true
    nonisolated static let logsWords = Edition.devDefault("logSpeech")
    public static var isPrivateNow: Bool { privateNext || redactedAnnouncement }
    private static var typedWord: [Character] = []
    /// The letters typed since the last word ended, as typed (Mail's autocorrect check compares them with the field).
    public static var typedWordSoFar: String { String(typedWord) }
    /// The word being typed had a Backspace in it, so typedWordSoFar is only its end.
    public static var typedWordWasEdited: Bool { backspacedSinceWord }
    /// The word said when the last word ended, nil if none was (Mail's autocorrect check: the field's word, already
    /// corrected, was said, so the correction isn't announced again).
    public private(set) static var lastTypedWordSpoken: String?

    // Starting AX observation synchronously reads the window and focus before
    // keyboard ownership is confirmed. Keep those announcements for this activation only.
    private static var activationSpeech: [(Bool) -> Void]?
    package static func beginActivationSpeech() {
        finishActivationSpeech(deliver: false)
        activationSpeech = []
    }

    package static func finishActivationSpeech(deliver: Bool) {
        let held = activationSpeech
        activationSpeech = nil
        held?.forEach { $0(deliver) }
    }

    private static func cancelActivationSpeech() {
        let held = activationSpeech
        activationSpeech?.removeAll()
        held?.forEach { $0(false) }
    }

    // MARK: - Primitives

    /// Stop now (NVDA: cancelSpeech). Every gesture does this before its script runs.
    public static func cancel(explicit: Bool = false) {
        ModeAnnouncement.cancelled(explicit: explicit)
        cancelActivationSpeech()
        cancelVoiceOverOutput?()
        voiceOverSession?.cancelWaiting()
        player?.cancel()
    }

    /// Control alone: pause speech, or carry on if it is paused (VoiceOver's way). Say All waits with it.
    public static func togglePause() {
        if player?.isPaused != true { ModeAnnouncement.cancelled(explicit: true) }
        cancelActivationSpeech()
        cancelVoiceOverOutput?()
        guard let p = player else { return }
        if p.isPaused { p.resume() } else if p.isBusy { p.pause() }
    }

    /// The lowest level: text already processed, queued behind what is playing.
    /// Receives everything that would be spoken, before the mode check (tests and the log viewer).
    public static var sink: ((String) -> Void)?
    /// Plugin scripts with the `hearSpeech` ability are told what TurnOver says (docs/PLUGIN-PLATFORM-PLAN.md, stage B; 16 Nov 2026).
    /// Nil unless plugin scripts are on and one listens, so with them off nothing here runs. It is told the text and can do nothing
    /// to it: this only watches. What a plugin itself said is never passed on (`attributedToPlugin`).
    public static var observer: ((String) -> Void)?
    private static var attributedDepth = 0
    /// Run `body` (which speaks) with the words marked as a plugin's: the observer does not hear them.
    public static func attributedToPlugin(_ body: () -> Void) { attributedDepth += 1; defer { attributedDepth -= 1 }; body() }
    /// An in-memory speech queue for lifecycle tests; production leaves this nil. Tests hold the real
    /// onStart/completion callbacks and deliver them through their existing return-to-main path.
    package static var enqueueTestDriver: ((String, (@Sendable () -> Void)?, (@Sendable (Bool) -> Void)?) -> Void)?

    // 14 Nov 2026: this seam is after the production output gates; no audio device is opened in tests.
    package static var outputTestDriver: ((String, (@Sendable () -> Void)?, (@Sendable (Bool) -> Void)?) -> Void)?
    // Main owns submissions from admission through the player's completion. isBusy alone is updated
    // asynchronously on the speech queue and can still be false immediately after enqueue (14 Nov 2026).
    private static var outputSubmissions: Set<UUID> = []
    static var hasPendingOutput: Bool { !outputSubmissions.isEmpty }
    package static var voiceOverEnabledForOutput: () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    package static var coexistingForOutput: () -> Bool = { Coexist.on }
    /// Installed by the app while VoiceOver handles output.
    package static var voiceOverSession: VoiceOverSpeechSession?
    package static var voiceOverOutput: ((String, String?, (@Sendable (Bool) -> Void)?) -> Bool)?
    package static var cancelVoiceOverOutput: (() -> Void)?
    package static var usesVoiceOverVoice: Bool { config.speech.useVoiceOver && coexistingForOutput() }

    /// Only give up an announcement entirely when native speech is audible in this app.
    package static var voiceOverReady: Bool {
        guard let session = voiceOverSession, session.keyboardReady, voiceOverOutput != nil,
              Core.turnOverReads, coexistingForOutput(), !voiceOverGoneForOutput, voiceOverEnabledForOutput()
        else { return false }
        return session.app == VoiceOverSpeak.frontPid()
    }

    /// macOS's flag says VoiceOver is on, but VoiceOver has gone (VoiceOverGoneWatch decided it): the flag no longer
    /// keeps TurnOver quiet, or nobody speaks at all, the recovery's own words included (Codex's review, 18 Nov 2026).
    public static var voiceOverGoneForOutput = false

    /// TurnOver's own words inside text being read ("link", "heading level 2"): marked, so that on a page in another
    /// language they are said by the reader's own voice, not by the page's ("link" read by the Arabic voice as a
    /// transliteration; a tester).
    public static func ui(_ words: String) -> String { words.isEmpty ? "" : "\u{F8F0}\(words)\u{F8F1}" }

    /// Put before a capital letter said on its own, so that it is said at a raised pitch (NVDA's capital pitch change).
    public static let capitalMark = "\u{F8F2}"

    enum OutputRoute { case reading, message, turnOverMessage, unlockWarning }

    // VoiceOver accepts a whole announcement. Keep pieces that depend on ordered playback or their own voices on the player.
    static func enqueue(_ text: String, language: String? = nil, route: OutputRoute = .reading,
                        allowVoiceOverOutput: Bool = true,
                        onStart: (@Sendable () -> Void)? = nil, completion: (@Sendable (Bool) -> Void)? = nil) {
        let coexisting = coexistingForOutput()
        let onlyVoiceOver = config.speech.useVoiceOver && coexisting
        // Gone VoiceOver has no voice to take the message, and a TurnOver that is taking over is about to mute it (10 Dec 2026).
        let voiceOverLeads = coexisting && !Core.turnOverReads && !voiceOverGoneForOutput
            && (onlyVoiceOver || route == .reading || route == .message)
        // Send one announcement to VoiceOver. Splitting by pitch or language forces the
        // individual pieces through the local player, even for a single deleted capital.
        let redacted = isPrivateNow
        if redacted {
            lastPhraseIsPrivate = true
            lastRaw = ""; lastSpoken = ""; rawPending = false
        }
        let permitsRedactedSpeech = redactedAnnouncement && API.focusObject?.role != .passwordEdit
        // Source tags support cancellation on both outputs. Only timed reading needs a playback callback.
        let localReason: String? = {
            if !onlyVoiceOver, route == .unlockWarning || route == .turnOverMessage { return "explicit fallback" }
            if privateNext || (redacted && !permitsRedactedSpeech) { return "protected content" }
            if readingNow || onStart != nil || (route == .reading && completion != nil) { return "timed reading" }
            if !onlyVoiceOver && !allowVoiceOverOutput { return "split utterance" }
            if !coexisting || voiceOverLeads { return "reader ownership" }
            if voiceOverGoneForOutput || voiceOverOutput == nil { return "no VoiceOver session" }
            if !voiceOverEnabledForOutput() { return "VoiceOver disabled" }
            return nil
        }()
        let useNativeSpeech = localReason == nil
        // Even before the session is ready, preserve a whole line for VoiceOver's
        // Detect Languages. Local voice preferences could split it at activation (14 Dec 2026).
        let canSplitForLocalVoices = !onlyVoiceOver && !voiceOverLeads && !useNativeSpeech
        if text.contains(capitalMark) {
            // Raised only when the capital is the whole utterance; inside longer speech ("word A") the mark just goes.
            let plain = text.replacingOccurrences(of: capitalMark, with: "")
            if text.hasPrefix(capitalMark), !plain.contains(capitalMark), cleaned(plain).count <= 6 {
                pitchNext = capitalPitch(pending: pitchNext, percent: config.speech.capitalPitch)
            }
            return enqueue(plain, language: language, route: route, allowVoiceOverOutput: allowVoiceOverOutput,
                           onStart: onStart, completion: completion)
        }
        if text.contains("\u{F8F0}") {
            // In another language's voice: TurnOver's words in the reader's voice, the text in the language's.
            if canSplitForLocalVoices, Languages.voice(for: language) != nil {
                var parts: [(String, Bool)] = []
                var cur = "", inUI = false
                for ch in text {
                    if ch == "\u{F8F0}" || ch == "\u{F8F1}" {
                        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { parts.append((cur, inUI)) }
                        cur = ""; inUI = ch == "\u{F8F0}"; continue
                    }
                    cur.append(ch)
                }
                if !cur.trimmingCharacters(in: .whitespaces).isEmpty { parts.append((cur, inUI)) }
                for (i, (t, isUI)) in parts.enumerated() {
                    enqueue(t, language: isUI ? nil : language, route: route, allowVoiceOverOutput: false,
                            onStart: i == 0 ? onStart : nil, completion: i == parts.count - 1 ? completion : nil)
                }
                if parts.isEmpty { completion?(true) }
                return
            }
            return enqueue(text.replacingOccurrences(of: "\u{F8F0}", with: "").replacingOccurrences(of: "\u{F8F1}", with: ""),
                           language: language, route: route, allowVoiceOverOutput: allowVoiceOverOutput,
                           onStart: onStart, completion: completion)
        }
        // Unmarked text with no language given (a Word table cell, an object's name, a chat row): a piece in another
        // script goes to that language's voice, the rest stays in the reader's. Arabic cells in Word were silent
        // under an English voice (a tester, 12 Oct 2026). Only where letters beyond Latin appear.
        // VoiceOver takes a whole message in one submission (10 Dec 2026).
        if canSplitForLocalVoices, language == nil || Languages.voice(for: language) == nil, !splittingLanguages, config.speech.autoLanguageSwitching,
           text.unicodeScalars.contains(where: { $0.value > 0x024F && CharacterSet.letters.contains($0) }) {
            let pieces = Languages.splitByLanguage(text)
            if pieces.contains(where: { $0.language != nil }) {
                splittingLanguages = true
                defer { splittingLanguages = false }
                for (i, piece) in pieces.enumerated() {
                    enqueue(piece.text, language: piece.language ?? language, route: route, allowVoiceOverOutput: false,
                            onStart: i == 0 ? onStart : nil, completion: i == pieces.count - 1 ? completion : nil)
                }
                return
            }
        }
        // Taken here, before the mode, VoiceOver and empty-text returns: a capital spelt while VoiceOver was talking
        // raised the pitch of the next real utterance instead (code review, 16 Oct 2026).
        let pitch = pitchNext; pitchNext = nil
        let s = cleaned(text)
        sink?(s)
        // Private speech (a password field's text) never reaches a plugin script's observer (review, 20 Nov 2026).
        if attributedDepth == 0, !redacted, let observer { observer(s) }
        if let enqueueTestDriver { enqueueTestDriver(s, onStart, completion); return }
        switch mode {
        case .talk: break
        case .onDemand where Date() < demandedUntil: break
        case .beeps:
            if !NSWorkspace.shared.isVoiceOverEnabled, Date().timeIntervalSince(lastBeep) > 0.1 { lastBeep = Date(); if Tones.invented("keystroke_beep") { Tones.beep(1000, 15, volume: 0.25) } }
            completion?(false); return
        default: completion?(false); return
        }
        // When VoiceOver leads in CoExist, it handles one-off messages. Reading belongs to the active reader
        // (10 Dec 2026: delayed hints and background notices were coming through in TurnOver's voice).
        if voiceOverLeads {
            // Clipboard echo can use speakMessage too. Keep private text out of the VoiceOver AppleScript (10 Dec 2026).
            if route != .reading, !redacted, !s.isEmpty {
                VoiceOverSpeak.say(s)
            }
            completion?(false)
            return
        }
        if route != .unlockWarning, !coexisting, voiceOverEnabledForOutput(), !voiceOverGoneForOutput {
            completion?(false)
            return
        }
        // Nothing left to say (zero-width marks, a bidi mark): it still "starts", or say all's count of queued
        // chunks never came down and three such lines stopped it for good (a code review, 14 Oct 2026).
        guard !s.isEmpty else { onStart?(); completion?(true); return }
        let submission = UUID()
        outputSubmissions.insert(submission)
        let session = voiceOverSession
        let finished: @Sendable (Bool) -> Void = { [weak session] done in
            // Preserve the caller's speech-queue completion contract; only admission bookkeeping returns to main.
            completion?(done)
            onMain {
                session?.playerFinished(submission)
                outputSubmissions.remove(submission)
                ModeAnnouncement.outputFinished()
            }
        }
        if let outputTestDriver { outputTestDriver(s, onStart, finished); return }
        if !redacted {
            lastSpoken = s
            lastPhraseIsPrivate = false
        }
        // Speech that came with its text as written (a message, text from the screen) keeps it for "copy last
        // spoken"; anything else (an object: "alert, dialog") is copied as spoken.
        if rawPending { rawPending = false } else { lastRaw = "" }
        echoOnly = false
        let voice = onlyVoiceOver ? nil : Languages.voice(for: language)
        if redacted { Log.io("say: (private, \(s.count) characters)") }
        else if Self.logsWords { Log.io("say\(voice != nil ? " [\(language ?? "")]" : ""): \(s.prefix(160))") }
        else { Log.io("say\(voice != nil ? " [\(language ?? "")]" : ""): [\(s.count) characters]") }
        if !redacted { history.value.append((Date(), s)); if history.value.count > 3000 { history.value.removeFirst(500) } }
        if let pitch { Log.io(Self.pitchLogLine(pitch)) }
        if useNativeSpeech, voiceOverOutput?(s, sourceNext, completion != nil ? finished : nil) == true {
            if completion == nil { finished(true) }
            return
        }
        // Kokoro (the maintainer's Mac): say all, or everything, in a natural voice; another language keeps its own voice, and
        // a capital said higher keeps the Mac voice (Kokoro has no pitch).
        // Private speech (a copied password, a two-factor code, what is typed) only to a helper signed by TurnOver's own
        // developer: otherwise the Mac's own voice says it.
        let kokoro: String? = !onlyVoiceOver && !redactedAnnouncement && voice == nil && pitch == nil
            && (!privateNext || KokoroVoice.helperTrusted.value) && KokoroVoice.wanted(reading: readingNow)
            ? "external:" + KokoroVoice.voice : nil
        // No player (the plugin tool and the tests start no speech): nothing to say it with (a plugin list crashed
        // here, 13 Oct 2026).
        let output = player
        let source = sourceNext, rate = voice == nil ? nil : Languages.rate(for: language)
        func submit(_ permitted: Bool) {
            guard permitted, let output, output === player else { finished(false); return }
            if config.speech.useVoiceOver {
                Log.io("speech: local output (\(localReason ?? "VoiceOver declined"))")
            }
            output.speak(s, interrupt: false, voice: kokoro ?? voice, rate: rate, pitch: pitch,
                         source: source, onStart: onStart, completion: finished)
        }
        if activationSpeech != nil, session == nil, voiceOverOutput == nil, !redacted,
           source == nil, (allowVoiceOverOutput || onlyVoiceOver), !readingNow, onStart == nil, completion == nil,
           onlyVoiceOver || route == .reading || route == .message {
            activationSpeech?.append { deliver in
                guard deliver else { finished(false); return }
                if voiceOverOutput?(s, nil, nil) == true { finished(true) }
                else if !onlyVoiceOver && voiceOverSession == nil { submit(true) }
                else { finished(false) } // The session no longer owns this application.
            }
            return
        }
        // VoiceOver keeps ownership of speech when selected. Protected text stays out of
        // Apple events, and a failed delivery cannot silently switch synthesizers.
        guard !onlyVoiceOver else { finished(false); return }
        guard output != nil else { finished(false); return }
        if let session { session.play(id: submission, source: source, submit: submit) }
        else { submit(true) }
    }
    private static var pitchNext: Float?
    /// The log line for an utterance with its own pitch: lowered (a deleted character or word), raised (a capital), or just changed.
    public static func pitchLogLine(_ pitch: Float) -> String {
        let how = pitch < 1 ? "lowered" : pitch > 1 ? "raised" : "changed"
        return "say: (pitch \(how) to \(Int(pitch * 100)) percent)"
    }
    /// Deleted text is said lower, not announced ("deleted"): VoiceOver's pitch change for deletions.
    public static var deletionByPitch: Bool { config.speech.deletedPitch > 0 }
    /// The pitch for a capital said on its own: raised, unless a pitch is already set. A deleted capital stays lowered, as in VoiceOver.
    public static func capitalPitch(pending: Float?, percent: Int) -> Float { pending ?? 1 + Float(percent) / 100 }
    /// Lowers the pitch of the next thing said, when the deletion is marked by pitch.
    public static func lowerForDeletion() {
        guard deletionByPitch else { return }
        pitchNext = max(0.5, 1 - Float(config.speech.deletedPitch) / 100)
    }
    /// Set by say all while it queues its text: Kokoro's "for reading" takes it.
    public static var readingNow = false
    /// The next utterance is private (the clipboard, a link's address, a notification: a copied password, a reset
    /// token, a two-factor code): spoken, but logged only as its length (the code review, 12 Oct 2026).
    private static var privateNext = false
    private static var redactedAnnouncement = false
    /// Who the next utterances are for, so that source alone can cancel them (the pointer's reading).
    private static var sourceNext: String?
    /// Whatever is spoken inside is tagged `source`; `cancel(source:)` then stops only that.
    public static func asSource(_ source: String, _ speak: () -> Void) { sourceNext = source; speak(); sourceNext = nil }
    /// Stop only the speech `asSource` tagged, leaving notifications, focus changes and typing echo alone.
    public static func cancel(source: String) {
        voiceOverSession?.cancel(source: source)
        voiceOverSession?.cancelWaiting(source: source)
        player?.cancel(source: source)
    }
    public static func speakPrivate(_ text: String) { asPrivate { speakText(text) } }
    /// Whatever is spoken inside is logged only as its length (every part, if the speech is split by language).
    public static func asPrivate(_ speak: () -> Void) {
        let previous = privateNext
        privateNext = true
        defer { privateNext = previous }
        speak()
    }

    /// Redacted screen announcements may go to the selected local VoiceOver session.
    /// Keep the text out of feedback history, plugins and the external renderer.
    package static func asRedactedAnnouncement(source: String? = nil, _ speak: () -> Void) {
        let previous = redactedAnnouncement
        redactedAnnouncement = true
        defer { redactedAnnouncement = previous }
        if let source { asSource(source, speak) } else { speak() }
    }

    /// Strip bidi isolates and marks the Finder puts in names ("⁨Desktop⁩ — iCloud").
    /// A name made of an icon font's private characters says nothing to the ear ("󰋜, button": Bambu Studio's web
    /// pages, Day 4, 11 Oct 2026); those characters are dropped, and a name of nothing else is no name.
    public static func withoutIconGlyphs(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { Self.isIconGlyph($0) }) else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter { !Self.isIconGlyph($0) })).trimmingCharacters(in: .whitespaces)
    }
    /// The private-use areas, less TurnOver's own marks (U+F8F0 to U+F8F2).
    static func isIconGlyph(_ u: Unicode.Scalar) -> Bool {
        (0xE000...0xF8EF).contains(u.value) || (0xF8F3...0xF8FF).contains(u.value) || u.value >= 0xF0000
    }

    public static func cleaned(_ raw: String) -> String {
        // Bidi isolates and marks, zero-width joiners and spaces, soft hyphens, byte order marks: e-mail previews are full of them.
        let raw = unmarked(raw)
        let invisible: Set<UInt32> = [0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x00AD, 0xFEFF, 0x2060, 0xFFFC, 0xF8F2]
        return String(String.UnicodeScalarView(raw.unicodeScalars.filter { !(0x2066...0x2069).contains($0.value) && !invisible.contains($0.value) && !isIconGlyph($0) }))
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// NVDA's expired focus events: when focus moves on within moments (Mail passes through the old message on
    /// its way to the list after Command+1), what was said for the focus it left is dropped, not finished.
    private static var lastFocusAt = Date.distantPast
    public static var sinceFocusSpoken: TimeInterval { Date().timeIntervalSince(lastFocusAt) }
    /// Set when a focus follows another within 0.4 s; the drop happens only once the new focus has words of its own
    /// (speakObject, reason focus). A nameless pane or a blip the module ignores on the way to a control used to cut
    /// the control's speech and say nothing in its place (code review, 16 Oct 2026).
    private static var dropForFocusUntil: Date?
    /// For the tests: whether a drop is waiting for the next focus's words, and whether a capital's pitch is pending.
    public static var testDropForFocusPending: Bool { dropForFocusUntil != nil }
    public static var testPitchPending: Bool { pitchNext != nil }
    public static func testResetFocusTiming() { lastFocusAt = .distantPast; dropForFocusUntil = nil; lastFocusWords = ""; lastFocusWordsAt = .distantPast }
    public static func focusMoving() {
        Tones.focusTick()
        if Date().timeIntervalSince(lastFocusAt) < 0.4 { dropForFocusUntil = Date().addingTimeInterval(0.5) }
        lastFocusAt = Date()
    }

    /// A message from the reader itself (NVDA: speakMessage / ui.message).
    public static func speakMessage(_ text: String) {
        speakMessage(text, completion: nil)
    }

    /// VoiceOver confirms acceptance. The local player confirms playback completion.
    package static func speakMessage(_ text: String,
                                     completion: (@Sendable (Bool) -> Void)?) {
        speakMessage(text, route: .message, completion: completion)
    }

    /// The status item must announce itself even when TurnOver has stepped back.
    package static func speakMenuMessage(_ text: String) {
        if config.speech.useVoiceOver && coexistingForOutput() { speakMessage(text) }
        else { speakMessageInTurnOverVoice(text) }
    }

    /// For announcements that need TurnOver's voice even when it has stepped back (10 Dec 2026).
    package static func speakMessageInTurnOverVoice(_ text: String) {
        speakMessage(text, route: .turnOverMessage, completion: nil)
    }

    /// The secure-input timeout after unlock is also announced when VoiceOver leads outside CoExist.
    package static func speakUnlockWarning(_ text: String) {
        speakMessage(text, route: .unlockWarning, completion: nil)
    }

    private static func speakMessage(_ text: String, route: OutputRoute,
                                     completion: (@Sendable (Bool) -> Void)?) {
        let text = unmarked(text)
        rememberRaw(text)
        enqueue(text, route: route, completion: completion)
        let isPrivate = isPrivateNow
        if Thread.isMainThread { Braille.message(text, isPrivate: isPrivate) }
        else { DispatchQueue.main.async { Braille.message(text, isPrivate: isPrivate) } }
    }

    /// Words for the ear only: the display already shows what they are about ("new line" while it shows the new line,
    /// a window's name while it shows the focus, "messages" while it shows the message). As a braille message they
    /// hid the line for seconds on a 20-cell display (7 Oct 2026).
    public static func speakOnly(_ text: String) {
        rememberRaw(text)
        enqueue(text)
    }

    /// TurnOver's own cursor landed on an item (a held list, the menu, the VoiceOver cursor): spoken, and kept on the
    /// display until the focus or caret moves (Braille.item).
    public static func speakItem(_ text: String, processed: Bool = false) {
        let braille = unmarked(text)
        if processed { speakText(text) } else { rememberRaw(braille); enqueue(text) }
        let isPrivate = isPrivateNow
        if Thread.isMainThread { Braille.item(braille, isPrivate: isPrivate) }
        else { DispatchQueue.main.async { Braille.item(braille, isPrivate: isPrivate) } }
    }

    /// TurnOver's own confirmations ("copied"): spoken, but not remembered as the last thing said.
    public static func speakMessage(_ text: String, remember: Bool) {
        let phrase = (lastRaw, lastSpoken, lastPhraseIsPrivate, rawPending)
        enqueue(text, route: .message)
        if !remember { (lastRaw, lastSpoken, lastPhraseIsPrivate, rawPending) = phrase }
    }

    /// What was last spoken, as written on screen (not "slash Users slash …"): what "copy last spoken" copies.
    public private(set) static var lastRaw = ""
    private static var rawPending = false

    private static func rememberRaw(_ text: String) {
        guard !isPrivateNow else { return }
        lastRaw = text
        rawPending = true
        lastPhraseIsPrivate = false
    }

    /// Text from the screen: symbols named at the user's level (NVDA: speakText).
    public static func speakText(_ text: String, symbolLevel: SymbolLevel? = nil, onStart: (@Sendable () -> Void)? = nil, completion: (@Sendable (Bool) -> Void)? = nil) {
        rememberRaw(unmarked(text))
        enqueue(processed(text, symbolLevel: symbolLevel), onStart: onStart, completion: completion)
    }

    /// Text that arrives by itself (a live region such as Claude's progress, new Terminal output, a reply): spoken,
    /// and shown on the braille display too, for as long as it takes to read (6 Oct 2026).
    public static func speakNews(_ text: String) {
        speakText(text)
        let isPrivate = isPrivateNow
        if Thread.isMainThread { Braille.message(text, isPrivate: isPrivate) }
        else { DispatchQueue.main.async { Braille.message(text, isPrivate: isPrivate) } }
    }

    /// NVDA: processText — symbol processing, with lone characters and pure punctuation always named.
    /// `locale`: the language a lone character is in, for a capital (Symbols.name(of:locale:)).
    public static func processed(_ text: String, symbolLevel: SymbolLevel? = nil, locale: Locale? = nil) -> String {
        // The separators TurnOver puts between the parts of a description are said as a pause, never as "comma", whatever
        // the punctuation level (issue 401): each part is processed on its own and the parts are joined after.
        if text.contains(partMark) {
            return text.components(separatedBy: partMark).map { processed($0, symbolLevel: symbolLevel, locale: locale) }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        let t = text.replacingOccurrences(of: "\r\n", with: "\n")
        if t.count == 1, let c = t.first { return Symbols.name(of: c, locale: locale) }
        if Symbols.isAllSymbols(t) { return Symbols.spelled(t.filter { !$0.isWhitespace }) }
        let flat = t.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        return Symbols.process(flat, level: symbolLevel ?? config.speech.symbolLevel)
    }

    private nonisolated static let spellingLimit = 500

    /// 11 Dec 2026: names are shared with CoExist, where the active reader controls pitch.
    nonisolated package static func spellingText(_ text: String, sayCap: Bool) -> String {
        text.prefix(spellingLimit).map { Symbols.name(of: $0, sayCap: sayCap) }.joined(separator: ", ")
    }

    /// Spell text character by character (NVDA: speakSpelling).
    public static func speakSpelling(_ text: String) {
        guard !text.isEmpty else { enqueue(Phrases.blank); return }
        // With capitals raised, each character is its own utterance, so each capital can have its pitch.
        if voiceOverOutput == nil, config.speech.capitalPitch > 0, text.contains(where: \.isUppercase) {
            for c in text.prefix(spellingLimit) { enqueue(Symbols.name(of: c), allowVoiceOverOutput: false) }
            return
        }
        enqueue(spellingText(text, sayCap: config.speech.sayCapForCapitals))
    }

    // MARK: - Objects

    /// The pieces of one announcement ("Settings", "submenu", "3 of 9") as one line to speak. The Mac family joins them
    /// with commas, as VoiceOver does; the Windows family with spaces, as NVDA does, so the voice doesn't pause at
    /// each piece (a tester in the Windows style, 20 Oct 2026: the pauses after "Settings" and "submenu" in menus).
    public static func joined(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: config.general.windowsKeys ? " " : partMark)
    }

    /// The mark between the parts of a description: a pause, not punctuation. `processed` splits on it, so the punctuation
    /// level never names it; `cleaned` turns what is left into ", " for the voice, the display and "copy last spoken".
    public static let partMark = "\u{F8F5}"
    /// The parts joined with the mark; use it wherever parts of one announcement are put together and may be spoken
    /// through `speakText` (issue 401).
    public static func marked(_ parts: [String]) -> String { parts.joined(separator: partMark) }
    /// The mark as the ", " that the voice and the display show.
    public static func unmarked(_ text: String) -> String { text.contains(partMark) ? text.replacingOccurrences(of: partMark, with: ", ") : text }

    /// Speak an object the way NVDA does on focus: name, role, value, states, description, shortcut, position; then its text if it has any.
    private static var lastFocusWords = ""
    private static var lastFocusWordsAt = Date.distantPast
    private static var lastFocusRow: AXUIElement?
    /// Whether a focus is the one just said, reported again: the same words within half a second, unless they are
    /// another row's.
    /// `anotherByTab` (24 Nov 2026): a focus on another element than the last one spoken, reached by Tab, always speaks. Two
    /// hidden controls with the same words reached by quick Tabs (two "Remove" buttons) were the second one dropped.
    /// The same element twice (Excel) and the same element with new words (Finder's outlines) keep the rule.
    public static func focusRepeated(words: String, last: String, after seconds: TimeInterval, anotherRow: Bool, anotherByTab: Bool = false) -> Bool {
        words == last && seconds < 0.5 && !anotherRow && !anotherByTab
    }
    /// Set while a focus is reported on purpose (Tab read the control that already has the keyboard): never dropped as a repeat.
    nonisolated(unsafe) public static var explicitFocusReport = false
    private static var lastFocusSpokenElement: AXUIElement?
    /// The one repeat decision, for `speakObject` and for the words a plugin gave (`speakFocusWords`): a focus on another
    /// element than the last spoken is not a repeat when a Tab was sent to a page after the last focus was spoken and within
    /// the second before (one Tab, one exemption; an unrelated focus event after it is dropped as before).
    static func focusWordsRepeated(_ words: String, for element: AXUIElement, anotherRow: Bool) -> Bool {
        if explicitFocusReport { return false }
        let tabSince = BrowseModeDocument.lastPageTabAt >= lastFocusWordsAt && Date().timeIntervalSince(BrowseModeDocument.lastPageTabAt) < 1.0
        // The Tab was sent to the page this element is in, and it is not the element last spoken.
        let anotherByTab = tabSince && element.pid == BrowseModeDocument.lastPageTabPid && (lastFocusSpokenElement.map { !element.isSame($0) } ?? false)
        return focusRepeated(words: words, last: lastFocusWords, after: Date().timeIntervalSince(lastFocusWordsAt), anotherRow: anotherRow, anotherByTab: anotherByTab)
    }
    public static func speakObject(_ obj: TurnOverObject, reason: OutputReason) {
        var parts = objectPropertiesSpeech(obj, reason: reason)
        // A table or list that takes focus on macOS keeps its selection inside it: say the selected row too,
        // as NVDA's focus on a list item does on Windows ("Internet accounts, table, GMail, IMAP, 3 of 3").
        if reason == .focus || reason == .query, [.table, .list, .treeView, .outline, .browser].contains(obj.role) {
            if let sel = obj.element.elements(kAXSelectedRowsAttribute).first ?? obj.element.elements(kAXSelectedChildrenAttribute).first {
                let row = ObjectFactory.make(sel)
                parts.append(contentsOf: objectPropertiesSpeech(row, reason: .focus))
                TurnOverObject.noteSelectionSpoken(sel)   // the selection event that follows is the same news
            } else {
                var count: CFIndex = 0
                AXUIElementGetAttributeValueCount(obj.element, kAXRowsAttribute as CFString, &count)
                // A plain list holds its items as children; a table or outline with no rows is empty (its children
                // are its columns: Finder's empty folder was "5 items", 21 Oct 2026).
                if count == 0, !["AXOutline", "AXTable"].contains(obj.element.role) { AXUIElementGetAttributeValueCount(obj.element, kAXChildrenAttribute as CFString, &count) }
                parts.append(count == 0 ? String(localized: "empty", comment: "A list or table with nothing in it")
                    : String(localized: "\(Phrases.items(count)), nothing selected", comment: "A list or table reached: %@ is the count of items"))
            }
        }
        let reportText = reason != .focusEntered && reason != .mouse && obj.hasNavigableText
        if reportText, obj.role == .passwordEdit {
            parts.append(secureCount(obj))
        } else if reportText, let info = try? obj.makeTextInfo(.selection) {
            if !info.isCollapsed {
                parts.append(String(localized: "selected \(processed(info.text))", comment: "Selected text, read: %@ is the text"))
            } else {
                let line = (try? obj.makeTextInfo(.caret)) ?? info
                line.expand(.line)
                let text = line.text
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let p = obj.placeholder, !p.isEmpty, p != obj.name { parts.append(p) }
                // An empty box whose value is elsewhere (a spinner's number, on the AXIncrementor around it: Libation)
                // says the value, not "blank" (parts request #5, 14 Oct 2026).
                if text.isEmpty, let v = obj.value, !v.isEmpty { parts.append(v) } else { parts.append(textInfoSpeech(line, unit: .line, reason: .caret)) }
            }
        } else if reportText, let v = obj.element.string(kAXValueAttribute), !v.isEmpty {
            // No caret to read from (LibreOffice Calc's cells report the selection at NSNotFound): the value itself.
            // Calc's cells were "A1, edit" with 12 in them (parts sweep, 14 Oct 2026).
            parts.append(v.count > 500 ? String(v.prefix(500)) : v)
        }
        let words = joined(parts)
        // The same focus reported twice within half a second says it once (Excel after Return and Up: "12, A1" twice;
        // the stress test of 17 Oct 2026). Compared once the words are whole: compared on the object alone, two
        // "list view" outlines in a row (Finder opening a folder) looked the same with different rows selected.
        // Another row with the same words is a move, not the same focus twice: two copies of one message in Mail's
        // list, and Up from the lower to the upper within half a second said nothing, so the upper one seemed not to
        // be there (11 Nov 2026).
        if reason == .focus {
            let row = obj.element.role == "AXRow" ? obj.element : nil
            let anotherRow = row.map { r in lastFocusRow.map { !r.isSame($0) } ?? false } ?? false
            if focusWordsRepeated(words, for: obj.element, anotherRow: anotherRow) { Log.io("focus: the same words again within 0.5 s; not repeated"); return }
            lastFocusWords = words; lastFocusWordsAt = Date(); lastFocusRow = row; lastFocusSpokenElement = obj.element
        }
        if reason == .focus, let until = dropForFocusUntil {
            dropForFocusUntil = nil
            if Date() < until,
               !words.isEmpty {
                cancel()
                Log.io("focus moved on at once: the speech for the focus before it dropped")
            }
        }
        enqueue(words)
        if reason == .focus { Hints.schedule(Hints.forObject(obj)) }
    }

    /// The words a plugin script gave for a focus, said in place of `speakObject`'s, with what `speakObject` does for a
    /// focus: the same words twice within half a second are said once, the speech for a focus that this one follows within
    /// moments is dropped once these have words of their own, and the hint for the object is scheduled. Empty words say
    /// nothing and schedule no hint.
    public static func speakFocusWords(_ words: String, for obj: TurnOverObject) {
        if !words.isEmpty {
            if focusWordsRepeated(words, for: obj.element, anotherRow: false) { Log.io("focus: the same words again within 0.5 s; not repeated"); return }
            lastFocusWords = words; lastFocusWordsAt = Date(); lastFocusSpokenElement = obj.element
        }
        if let until = dropForFocusUntil {
            dropForFocusUntil = nil
            if Date() < until, !words.isEmpty { cancel(); Log.io("focus moved on at once: the speech for the focus before it dropped") }
        }
        guard !words.isEmpty else { return }
        enqueue(words)
        Hints.schedule(Hints.forObject(obj))
    }

    /// NVDA: speakObjectProperties with reason CHANGE — only the named property.
    public static func speakObjectProperty(_ obj: TurnOverObject, value: Bool = false, name: Bool = false, description: Bool = false, states: Bool = false) {
        var parts: [String] = []
        if name { parts.append(obj.name) }
        if value, !Role.silentValues.contains(obj.role), let v = obj.value { parts.append(v) }
        if states { parts.append(contentsOf: statesSpeech(role: obj.role, states: obj.states, reason: .change)) }
        if description, let d = obj.description { parts.append(d) }
        enqueue(joined(parts))
    }

    /// What was last said of each control's state, and when (the newest eight): the page's own state event and a
    /// press's look at the control share it, so the same change is said once, and a different one is said at once
    /// (expanded, then collapsed a moment later; Codex's review, 14 Nov 2026).
    private static var statesSaid: [(element: AXUIElement, words: String, at: Date)] = []
    public static func noteStateSaid(_ words: String, of element: AXUIElement) {
        statesSaid.removeAll { CFEqual($0.element, element) }
        statesSaid.append((element, words, Date()))
        if statesSaid.count > 8 { statesSaid.removeFirst() }
    }
    /// Said since `date`: these states, every one of them (the press's look said "expanded", and the page's event says
    /// "expanded" too). One state more is news, and is said ("expanded, unavailable"; Codex's second review, 14 Nov
    /// 2026). States are compared whole: "not pressed" is not "pressed".
    public static func stateSaid(_ words: String, of element: AXUIElement, since date: Date) -> Bool {
        guard let last = statesSaid.last(where: { CFEqual($0.element, element) }), last.at >= date else { return false }
        let now = Set(words.components(separatedBy: ", ").filter { !$0.isEmpty })
        let then = Set(last.words.components(separatedBy: ", ").filter { !$0.isEmpty })
        guard !now.isEmpty else { return false }
        return now.isSubset(of: then)
    }

    /// A check box or radio button just pressed: "checked", "not checked" or "half checked", read fresh.
    /// What was last said for each box (the newest eight): the page's event and TurnOver's own look at a pressed box
    /// share these, and several boxes pressed in a row each keep their own (a code review, 25 Oct 2026).
    private static var checksSpoken: [(element: AXUIElement, at: Date, word: String)] = []
    private static func lastCheckSpoken(_ element: AXUIElement) -> (at: Date, word: String)? {
        checksSpoken.last { CFEqual($0.element, element) }.map { ($0.at, $0.word) }
    }
    private static func noteCheckSpoken(_ element: AXUIElement, _ word: String) {
        checksSpoken.removeAll { CFEqual($0.element, element) }
        checksSpoken.append((element, Date(), word))
        if checksSpoken.count > 8 { checksSpoken.removeFirst() }
    }
    /// Whether this box's state was said since `date` (the page's own event did it: no need to say it again).
    public static func checkStateSpoken(of element: AXUIElement, since date: Date) -> Bool {
        lastCheckSpoken(element).map { $0.at >= date } ?? false
    }
    /// `named`: the control's name first ("turnoverformac.com, on"): for a change that lands after the reader has
    /// moved on to another control, so it is clear which one changed (25 Oct 2026).
    public static func speakCheckState(of element: AXUIElement, named: Bool = false) {
        if let last = lastCheckSpoken(element), Date().timeIntervalSince(last.at) < 0.3 { return }   // event and press both
        let fresh = ObjectFactory.make(element)
        let s = fresh.states
        let word = fresh.role == .switchControl ? (s.contains(.on) ? State.on.displayString : State.off.displayString)
                : s.contains(.checked) ? State.checked.displayString : s.contains(.halfChecked) ? State.halfChecked.displayString
                : fresh.role == .toggleButton ? (s.contains(.pressed) ? State.pressed.displayString : State.pressed.negativeDisplayString) : State.checked.negativeDisplayString
        // The same state again, within two seconds: the page's late event after TurnOver's own look at the box (a code
        // review, 25 Oct 2026). A different state is news and is said at once.
        if let last = lastCheckSpoken(element), last.word == word, Date().timeIntervalSince(last.at) < 2 { return }
        noteCheckSpoken(element, word)
        let name = named ? fresh.name : ""
        enqueue(name.isEmpty ? word : "\(name), \(word)")
    }

    /// NVDA: getObjectPropertiesSpeech / getPropertiesSpeech, in NVDA's order.
    /// When a menu bar item was last announced: its menu opening a moment later is not announced again.
    public static var lastMenuBarItemSpoken = Date.distantPast

    public static func objectPropertiesSpeech(_ obj: TurnOverObject, reason: OutputReason) -> [String] {
        // A progress bar read is watched from now on, its climb said (ProgressWatch).
        if obj.role == .progressBar, Thread.isMainThread { MainActor.assumeIsolated { ProgressWatch.watch(obj) } }
        var parts: [String] = []
        let role = obj.role
        // A web list's number or bullet: just itself ("1", not "text, 1").
        if obj.axRole == "AXListMarker" { return [obj.value ?? obj.name].filter { !$0.isEmpty } }
        let name = Self.withoutIconGlyphs(obj.name)
        if !name.isEmpty { parts.append(name) }
        // A scroll area the keyboard itself lands on (Shortcuts' editor, Tab from the list, 10 Oct 2026): what it holds,
        // then "scroll area", as VoiceOver says it. Silence there left the user nowhere. Passing through, still nothing.
        if role == .scrollPane, name.isEmpty, reason == .focus, obj.element.elements(kAXChildrenAttribute).contains(where: { $0.role != "AXScrollBar" }) {
            let held = obj.contentText(limit: 2)
            return [held.isEmpty ? String(localized: "scroll area", comment: "A scroll area the keyboard lands on")
                    : String(localized: "\(held), scroll area", comment: "A scroll area the keyboard lands on: %@ is what it holds")]
        }
        if (role == .groupBox || role == .tabControl || role == .scrollPane || role == .splitPane), name.isEmpty, reason == .focus || reason == .focusEntered { return [] }   // focus passing through nameless containers
        if role == .menu, reason == .focus { return [] }   // the menu was announced when it opened
        if obj.axRole == "AXMenuBarItem" {
            // "View menu, 5 of 10" (not "View, subMenu"); the menu that opens under it then says nothing more.
            lastMenuBarItemSpoken = Date()
            var out = [name.isEmpty ? Role.menu.displayString : String(localized: "\(name) menu", comment: "A menu bar item: %@ is its name (View menu)")]
            if config.presentation.reportObjectPositionInformation, let p = obj.positionInfo, let i = p.index, let n = p.count, i > 0, i <= n { out.append(Phrases.position(i, of: n)) }
            return out
        }
        // A web page (Safari, a Mail message) is not announced as "document": where you are in it says it (NVDA says
        // "document" coming back to a page; the owner did not want it, 3 Oct 2026).
        let silentWebPage = obj.axRole == "AXWebArea" && (reason == .focus || reason == .focusEntered)
        // Text is never announced as "text": iPhone apps on the Mac (Books, Audible) name their texts by description,
        // and "Home, text, selected" said a word too many (Day 5, 11 Oct 2026).
        if !silentWebPage, role != .staticText, !(reason == .focus || reason == .focusEntered) || !Role.silentOnFocus.contains(role) {
            // Never "unknown": it tells nothing ("Download details, unknown, 722 MB of 787 MB" in an installer,
            // 18 Oct 2026).
            // (The app's own words are checked for "unknown"; TurnOver's by the role, as they may be translated.)
            if let words = obj.roleText { if words.lowercased() != "unknown" { parts.append(words) } }
            else if role != .unknown { parts.append(role.displayString) }
        }
        let reportsText = obj.hasNavigableText && reason != .focusEntered && reason != .mouse
        // The pieces, each as the rules above and below give it, then said in the order the verbosity list sets
        // (Settings, Item details; everywhere or for this app), the pieces turned off left out (27 Oct 2026).
        var pieces: [(String, [String])] = []
        if !name.isEmpty { pieces.append(("name", [name])) }
        if parts.count > (name.isEmpty ? 0 : 1) { pieces.append(("role", [parts.last!])) }
        // A value that only repeats the name is not said twice (Excel's headings give both, 10 Oct 2026).
        if !reportsText, reason != .focusEntered, !Role.silentValues.contains(role), let v = obj.value, !v.isEmpty, v != name { pieces.append(("value", [v])) }
        let states = statesSpeech(role: role, states: obj.states, reason: reason)
        if !states.isEmpty { pieces.append(("state", states)) }
        if let d = obj.description, !d.isEmpty, d != name { pieces.append(("description", [d])) }
        if reason != .focusEntered || role == .list, let k = obj.keyboardShortcut, !k.isEmpty { pieces.append(("shortcut", [k])) }
        if let p = obj.positionInfo {
            if let i = p.index, let n = p.count, i > 0, i <= n { pieces.append(("position", [Phrases.position(i, of: n)])) }
            if reason != .focusEntered, let l = p.level { pieces.append(("level", [Phrases.level(l)])) }
        }
        let bundle = obj.element.pid > 0 ? bundleIdentifier(of: obj.element.pid) : nil
        parts = arranged(pieces, by: config.presentation.verbosity(for: bundle))
        parts = withMenuTick(parts, role: role, states: obj.states)
        // A check box whose label is a paragraph (an agreement): what it is and whether it is checked first, so the
        // state is not lost at the end of a long sentence.
        if [.checkBox, .radioButton, .toggleButton, .switchControl].contains(role), name.count > 80, parts.first == name {
            return Array(parts.dropFirst()) + [name]
        }
        return parts
    }

    /// The pieces in the list's order, the ones turned off left out. Pure, for the tests.
    /// A menu item's tick is always said, whatever Item details turns off: in a menu the tick is what the item means,
    /// and VoiceOver says it. With State off for Finder, "Keep Downloaded" never said whether it was on (Oliver,
    /// 1 Dec 2026).
    public static func withMenuTick(_ parts: [String], role: Role, states: Set<State>) -> [String] {
        guard [.menuItem, .checkMenuItem, .radioMenuItem].contains(role) else { return parts }
        let word = states.contains(.checked) ? State.checked.displayString : states.contains(.halfChecked) ? State.halfChecked.displayString : nil
        guard let word, !parts.contains(word) else { return parts }
        guard let name = parts.first else { return [word] }
        return [name, word] + parts.dropFirst()
    }

    public static func arranged(_ pieces: [(String, [String])], by v: Config.Verbosity) -> [String] {
        var out: [String] = []
        for piece in v.order where v.says(piece) {
            for (k, words) in pieces where k == piece { out.append(contentsOf: words) }
        }
        return out
    }

    /// The bundle identifier of a process, kept once looked up (a dictionary of the last 32). Owned by `bundleLock`:
    /// every read and write is inside it, so the dictionary may be reached from any thread that speaks.
    nonisolated(unsafe) private static var bundleByPid: [pid_t: String] = [:]
    private static let bundleLock = NSLock()
    static func bundleIdentifier(of pid: pid_t) -> String? {
        bundleLock.lock(); defer { bundleLock.unlock() }
        if let b = bundleByPid[pid] { return b.isEmpty ? nil : b }
        let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        if bundleByPid.count > 32 { bundleByPid.removeAll() }
        bundleByPid[pid] = b
        return b.isEmpty ? nil : b
    }

    // MARK: - Text

    /// Speak a range (NVDA: speakTextInfo). A character unit is spelled; a blank range says "blank".
    public static func speakTextInfo(_ info: TextInfo, unit: TextUnit? = nil, reason: OutputReason, onStart: (@Sendable () -> Void)? = nil, completion: (@Sendable (Bool) -> Void)? = nil) {
        rememberRaw(info.text)
        let language: String?
        if usesVoiceOverVoice { language = nil }
        else if unit == .character { language = Languages.forCharacter(info.text, marked: info.language(at: info.start)) }
        else { language = info.language() }
        let speech = textInfoSpeech(info, unit: unit, reason: reason)
        // A character in another language: "spelling error" in the interface's voice, the letter in its own (the
        // Arabic voice said the English words; a tester, 12 Oct 2026).
        if voiceOverOutput == nil, unit == .character, language != nil, !characterPrefix.isEmpty, speech.hasPrefix(characterPrefix + " ") {
            enqueue(characterPrefix, language: nil, allowVoiceOverOutput: false)
            enqueue(String(speech.dropFirst(characterPrefix.count + 1)), language: language, allowVoiceOverOutput: false,
                    onStart: onStart, completion: completion)
            return
        }
        enqueue(speech, language: language,
                allowVoiceOverOutput: reason != .sayAll, onStart: onStart, completion: completion)
    }
    /// What the last character's speech began with (its formatting), so it can be said apart from the letter.
    private static var sayAllTones: [() -> Void] = []
    /// The element tones of the say-all chunk just made (textInfoSpeech, reason sayAll), for its onStart.
    public static func takeSayAllTones() -> [() -> Void] { let t = sayAllTones; sayAllTones.removeAll(); return t }
    private static var characterPrefix = ""
    /// Set while one utterance is said in pieces by language, so the pieces aren't split again.
    private static var splittingLanguages = false
    /// Whether the last character read was in a misspelled word: by character, "spelling error" is said on entering
    /// one and "out of spelling error" on leaving, not on every letter (as NVDA and VoiceOver;).
    private static var inMisspelling = false

    /// The language a lone capital is in: its line's, when the line is recognised clearly; nil (TurnOver's) otherwise,
    /// and for anything but a capital, which needs no language.
    static func characterLocale(_ info: TextInfo, _ text: String) -> Locale? {
        guard text.count == 1, text.first?.isUppercase == true else { return nil }
        let line = info.copy(); line.expand(.line)
        return Symbols.textLocale(line.text)
    }

    /// A typed word as it is echoed: a one-letter word ("I") is named, its capital lowered in the typing language.
    public static func typedWordSpeech(_ word: String, locale: Locale?) -> String { processed(word, locale: locale) }

    /// Whether a line of one whitespace character is a field's whole value, so the field is empty to the ear.
    public nonisolated static func wholeValueIsWhitespace(lineText: String, storyLength: Int, isField: Bool) -> Bool {
        isField && storyLength == lineText.count && !lineText.isEmpty && lineText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func textInfoSpeech(_ info: TextInfo, unit: TextUnit?, reason: OutputReason) -> String {
        var blank = false
        return textInfoSpeech(info, unit: unit, reason: reason, onlyBlank: &blank)
    }
    /// `onlyBlank`: set when the words are TurnOver's own blank and nothing more (no heading, link or formatting
    /// before it): the range holds no text. Say all skips those by this, not by the words, so a paragraph that is
    /// just the word "blank" (or "boş") is read.
    public static func textInfoSpeech(_ info: TextInfo, unit: TextUnit?, reason: OutputReason, onlyBlank: inout Bool) -> String {
        onlyBlank = false
        let spellingError = String(localized: "spelling error", comment: "Said before a misspelled word")
        var text = info.text
        var prefix: [String] = []
        if unit != .character {
            let fields = info.controlFieldSpeech()
            prefix.append(contentsOf: fields.prefix)
            if let t = fields.text { text = t }
            // Say all queues three chunks ahead: its tones sound when the chunk starts, not when it is queued (they
            // sounded two paragraphs early: code review, 16 Oct 2026). SayAll takes them with `takeSayAllTones`.
            if reason == .sayAll { sayAllTones.append(contentsOf: info.pendingTones) } else { info.pendingTones.forEach { $0() } }
            info.pendingTones.removeAll()
        }
        let format = reason != .sayAll ? info.formatField() : nil
        var wasInMisspelling = false
        if unit == .character, reason != .sayAll {
            let now = format?.misspelled ?? false
            wasInMisspelling = inMisspelling
            if !now, wasInMisspelling, config.documentFormatting.spellingErrors == .speech { prefix.append(String(localized: "out of spelling error", comment: "Moving by character out of a misspelled word")) }
            inMisspelling = now
        } else if reason != .sayAll {
            inMisspelling = false
        }
        if let f = format, !f.isEmpty {
            // NVDA reports formatting changes as the caret moves when configured; by default only spelling errors and headings.
            if f.misspelled, unit != .character || !wasInMisspelling {
                switch config.documentFormatting.spellingErrors {
                case .speech: prefix.append(spellingError)
                case .tone: Tones.spellingError()
                case .off: break
                }
            }
            if config.documentFormatting.reportFontName, let n = f.fontName { prefix.append(n) }
            if config.documentFormatting.reportFontSize, let s = f.fontSize { prefix.append(TextFormat.points(s)) }
            if config.documentFormatting.reportFontAttributes {
                if f.bold { prefix.append(TextFormat.bold) }; if f.italic { prefix.append(TextFormat.italic) }; if f.underline { prefix.append(TextFormat.underlined) }
            }
        }
        if unit == .character {
            characterPrefix = prefix.joined(separator: " ")
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
            // One character that stands for more (an attachment: Mail's recipient token) is said whole.
            if text.count > 1 { return (prefix + [text]).joined(separator: " ") }
            if text.isEmpty { onlyBlank = prefix.isEmpty; return (prefix + [Phrases.blank]).joined(separator: " ") }
            // A capital read by character: lowered in its line's language when the line says it clearly (an English
            // line under a Turkish TurnOver: I is i), else in TurnOver's (the owner's review of PR 123, 30 Oct 2026: this
            // return came before the check, so the line's language never reached it).
            return (prefix + [Symbols.spelled(text, locale: characterLocale(info, text))]).joined(separator: " ")
        }
        // A misspelled word inside the line, not only at its start: "spelling error" before it, as NVDA says it.
        if reason != .sayAll, unit == .line || unit == .paragraph || unit == .sentence, config.documentFormatting.spellingErrors != .off {
            let ranges = info.misspelledRanges()
            if !ranges.isEmpty {
                // By offset, last to first ("cat" after "concatenate" was marked in the wrong place: code review, 16 Oct 2026).
                let original = text as NSString
                let marked = NSMutableString(string: text)
                let length = original.length
                var markedOffsets: Set<Int> = []
                for r in ranges.sorted(by: { $0.location > $1.location }) {
                    guard r.location >= 0, r.location < length, r.length > 0, r.length <= length - r.location,
                          !(r.location == 0 && prefix.contains(spellingError)),
                          !(0xDC00...0xDFFF).contains(original.character(at: r.location)),
                          markedOffsets.insert(r.location).inserted else { continue }
                    if config.documentFormatting.spellingErrors == .speech {
                        marked.insert(ui(spellingError) + " ", at: r.location)
                    } else {
                        Tones.spellingError()
                    }
                }
                text = marked as String
            } else {
                var from = text.startIndex
                for w in info.misspelledWords() where !(prefix.contains(spellingError) && text.hasPrefix(w)) {
                    guard let r = text.range(of: w, range: from..<text.endIndex) else { continue }
                    if config.documentFormatting.spellingErrors == .speech { text.replaceSubrange(r, with: ui(spellingError) + " " + w); from = text.index(r.lowerBound, offsetBy: ui(spellingError).count + 1 + w.count) } else { Tones.spellingError(); from = r.upperBound }
                }
            }
        }
        // Highlights and comments on the line, after it ("light orange highlight: the words"): Pages, 18 Oct 2026.
        if reason != .sayAll, unit == .line || unit == .paragraph || unit == .sentence {
            // Not the spelling and grammar marks: Word announces those itself, by its setting (tone, words or nothing),
            // and they were read twice: the line, then "Grammatical error: after" (18 Oct 2026).
            let marks = info.annotations().filter { m in
                let l = m.label.lowercased()
                return !(l.contains("grammatical") || l.contains("grammar") || l.contains("spelling") || l.contains("misspell"))
            }
            // A comment says its own words ("Comment: Check this by A. Reviewer") and what it is on; a highlight its colour
            // and its words; a bare highlight under a comment is the comment's.
            func isComment(_ l: String) -> Bool { l.lowercased().contains("comment") }
            let hasComment = marks.contains { isComment($0.label) }
            let words = marks.compactMap { m -> String? in
                if isComment(m.label) {
                    // "light orange highlight, Comment: Check this by A. Reviewer": the comment, without the colour.
                    let l = m.label.range(of: "comment", options: .caseInsensitive).map { String(m.label[$0.lowerBound...]) } ?? m.label
                    return m.text.isEmpty ? l : String(localized: "\(l), on \(m.text)", comment: "A comment and the words it is on: the comment, then the words")
                }
                if hasComment, m.text.isEmpty { return nil }
                return m.text.isEmpty ? m.label : "\(m.label): \(m.text)"
            }
            if !words.isEmpty { text = text.trimmingCharacters(in: .whitespaces) + words.map { partMark + $0 }.joined() }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // NVDA: a line of only whitespace is "blank"; a lone space or tab is named.
            // (Not a lone non-breaking space: Mail fills each empty line of a message with one, and it was read as
            // "non breaking space" on every blank line, 5 Oct 2026.)
            // A text field whose whole value is whitespace is an empty field (PayPal's code box holds one space: "space"
            // was said for each empty box, 18 Nov 2026). A space typed or deleted inside text is still named, by character.
            let isField = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(info.obj.element.role)
            if text.count == 1, let c = text.first, c != "\r", c != "\n", c != "\u{2029}", c != "\u{a0}",
               !wholeValueIsWhitespace(lineText: text, storyLength: info.storyLength(), isField: isField) { return (prefix + [Symbols.name(of: c)]).joined(separator: " ") }
            onlyBlank = prefix.isEmpty
            return (prefix + [Phrases.blank]).joined(separator: " ")
        }
        let letterLocale = trimmed.count == 1 ? characterLocale(info, trimmed) : nil
        // VoiceOver's order: the words, then what they are, innermost first ("AppleVis, heading level 1").
        if config.documentFormatting.rolesAfterText, !prefix.isEmpty {
            return ([processed(trimmed, locale: letterLocale)] + [ui(prefix.reversed().joined(separator: ", "))]).filter { !$0.isEmpty }.joined(separator: ", ")
        }
        return ([ui(prefix.joined(separator: " "))] + [processed(trimmed, locale: letterLocale)]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: - Typing

    /// NVDA: speakTypedCharacters. Characters are echoed per the setting; a word is echoed when a non-word character ends it.
    /// True while what is queued is only the echo of typing: a typed key then does not cut it short
    /// (fast typing lost the "period" after "fast."). Any other speech clears it.
    public private(set) static var echoOnly = false
    /// The echo of typing is spoken as private: the log keeps only its length and the history a feedback report
    /// carries leaves it out, so what was typed never reaches a report (a contributor reading the code, 20 Oct 2026).
    private static func echo(_ text: String) {
        // VoiceOver already saw the physical key. Never forward typed text to it, or play
        // a second echo over its own. Preserve word tracking for autocorrection above.
        if voiceOverSession != nil, !voiceOverGoneForOutput, voiceOverEnabledForOutput() { return }
        asPrivate { echoSpeech(text) }
    }
    private static func echoSpeech(_ text: String) {
        let wasEcho = echoOnly || !(player?.isBusy ?? false)
        // A typed letter or short word in another script (Arabic in Safari, Brave, TextEdit) in that script's voice:
        // too short for the language guess, so silent under an English voice (a tester, ; wishlist 7).
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if !usesVoiceOverVoice, let first = letters.first, letters.allSatisfy({ $0.value > 0x024F }),
           let lang = Languages.forCharacter(String(Character(first)), marked: nil) {
            enqueue(text, language: lang)
            echoOnly = wasEcho
            return
        }
        enqueue(text)
        echoOnly = wasEcho
    }

    /// `wordBefore`: the word before the caret as the field now holds it. After Backspace the letters typed no longer
    /// match the field ("cat", Backspace, space said nothing, 4 Oct 2026); the field's own text is the truth.
    /// Typing goes into a password field that isn't TurnOver's focus: browse mode sent the keys to the field at the
    /// reading position while the app reported its focus elsewhere. Kindle's Amazon password was echoed word by word
    /// and written to the log that way (18 Oct 2026): the field typed into decides, not the focus.
    public static var typingIntoSecretField: Bool {
        guard let d = API.focusTreeInterceptor, d.passThrough, let e = d.editableAtPosition() else { return false }
        return Role.from(axRole: e.role, subrole: e.string(kAXSubroleAttribute)) == .passwordEdit
    }

    public static func speakTypedCharacter(_ ch: Character, inEditable editable: Bool, wordBefore: (() -> String?)? = nil) {
        if typingIntoSecretField { typedWord.removeAll(); backspacedSinceWord = false; return }
        var wordEchoed = false
        if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" {
            typedWord.append(ch)
        } else if ch == "\u{8}" {
            if !typedWord.isEmpty { typedWord.removeLast() }
            backspacedSinceWord = true
            return
        } else if let word = wordJustTyped(field: (!typedWord.isEmpty || backspacedSinceWord) ? wordBefore?() : nil, typed: String(typedWord)) {
            // (Only after typing or deleting since the last word: a second space would otherwise say the word again.)
            typedWord.removeAll()
            backspacedSinceWord = false
            Log.io("typed word (\(word.count) characters)")
            lastTypedWordSpoken = nil
            let mode = config.keyboard.speakTypedWords
            if mode == .always || (mode == .editControls && editable) {
                wordEchoed = true
                lastTypedWordSpoken = word
                // The word and the character that ended it in one breath ("fast period"): the next key cuts speech
                // short, and two separate echoes lost the second.
                let chars = config.keyboard.speakTypedCharacters
                if ch > " ", chars == .always || (chars == .editControls && editable) || (!ch.isLetter && !ch.isNumber) {
                    echo(typedWordSpeech(word, locale: Symbols.typingLocale) + " " + Symbols.name(of: ch, locale: Symbols.typingLocale)); return
                }
                echo(typedWordSpeech(word, locale: Symbols.typingLocale))
            }
        }
        let mode = config.keyboard.speakTypedCharacters
        guard ch >= " " else { return }
        // VoiceOver's keys: the word said as the space is typed already marks it, so "space" is not said after it.
        // NVDA's and JAWS's keys say both. A space typed on its own is still said.
        if ch == " ", wordEchoed, !config.general.windowsKeys { return }
        if mode == .always || (mode == .editControls && editable) { echo(Symbols.name(of: ch, locale: Symbols.typingLocale)); return }
        // Typed words only: a symbol is never part of a word, so it would never be heard. Say it as it is typed
        // (` grave, § section, / slash), as a word is said when it ends.
        let words = config.keyboard.speakTypedWords
        // (Not an apostrophe: it is part of a word, and "I've" was heard as "apostrophe", then "I've".)
        if ch != " ", ch != "'", ch != "’", !ch.isLetter, !ch.isNumber, words == .always || (words == .editControls && editable) {
            echo(Symbols.name(of: ch, locale: Symbols.typingLocale))
        }
    }

    /// The word to echo: the field's own, as it holds it once it has taken the key that ended the word (autocorrect's
    /// "the" for "teh", a dead key's "café", an input method's kana: the field's text is the truth, 4 Oct 2026); the
    /// letters typed only when the field gives none.
    public static func wordJustTyped(field: String?, typed: String) -> String? {
        if let field, !field.isEmpty { return field }
        return typed.isEmpty ? nil : typed
    }

    /// The word a key ended, read from the text before the caret once the field has taken that key. Typed fast, the
    /// field lags the keys: read at once, its word lacked the last letters or was the word before, and the echo
    /// sounded misspelt (21 Oct 2026). Taken means the text holds the ending character at or after `notBefore` (where
    /// the word began, a UTF-16 offset into `text`, as the caret's are): the first one there, whatever was typed on
    /// after it (a space after a full stop, the next word). A straight double quote also matches the curly ones the
    /// field puts in its place.
    public static func fieldWord(endedBy ch: Character, before text: String, notBefore: Int? = nil) -> (taken: Bool, word: String?, next: Int?) {
        func inWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" || c == "’" }
        // (A space typed at the end of a line in web content is held as a no-break space: Mail's message body never
        // showed the space typed, so every word there waited the full 100 ms, and a word with no letters typed since
        // a Backspace was not said at all, 1 Dec 2026.)
        func ends(_ c: Character) -> Bool {
            if c == ch { return true }
            if ch == " " && c == "\u{a0}" { return true }
            if ch.isNewline && c.isNewline { return true }
            return ch == "\"" && "“”„".contains(c)
        }
        let t = Array(text)
        var found: Int?
        if let start = notBefore {
            var offset = 0
            for (k, c) in t.enumerated() {
                if offset >= start, ends(c) { found = k; break }
                offset += String(c).utf16.count
            }
        } else if let i = t.lastIndex(where: ends), i == t.count - 1 {
            // Where the word began isn't known (a Backspace went back past it): the ending character must be the
            // last thing in the field. Letters after the last ending character were taken for the next word's, but
            // with the field lagging they are the word still being typed, and the word before it was read out: "for
            // entrusting", Backspace, a word, Space said "for" (the maintainer, TextEdit, 27 Oct 2026). Not taken yet
            // means another look in 10 ms, and after 100 ms the letters typed, which are right in this case.
            found = i
        }
        guard let i = found else { return (false, nil, nil) }
        let word = String(t[..<i].reversed().prefix(while: inWord).reversed())
        // (next: where the word after starts, past the ending character and any spaces or punctuation typed after it,
        // in UTF-16 units of text.)
        var j = i + 1
        while j < t.count, !inWord(t[j]) { j += 1 }
        return (true, word.isEmpty ? nil : word, String(t[..<j]).utf16.count)
    }

    /// The word that stands just before the caret, whatever follows it there (the space or full stop that ended it):
    /// nil when there is none.
    public static func wordBeforeCaret(in text: String) -> String? {
        func inWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" || c == "’" }
        let t = Array(text)
        var end = t.count
        while end > 0, !inWord(t[end - 1]) { end -= 1 }
        var start = end
        while start > 0, inWord(t[start - 1]) { start -= 1 }
        return start < end ? String(t[start..<end]) : nil
    }

    public static func clearTypedWordBuffer() { typedWord.removeAll(); backspacedSinceWord = false }
    /// Something before the caret was deleted: the next word end reads the word from the text.
    public static func noteBackspace() { typedWord.removeAll(); backspacedSinceWord = true }
    private static var backspacedSinceWord = false

    /// A key typed into a password field (NVDA: "star"): it is never spoken or kept as a word, and never logged.
    public static func speakSecureCharacter() {
        typedWord.removeAll()   // SecureEcho gives the feedback, from the field's length
    }

    /// How many characters a password field holds (its value is bullets, or nothing, never the password).
    /// Safari gives a password field's value as nothing at all, so its length is read wherever it shows: the count
    /// if given, the value (bullets in a Mac field), the end of the selection or caret, the visible range.
    public static func secureCount(_ obj: TurnOverObject) -> String {
        let n = SecureEcho.length(obj.element)
        return n == 0 ? Phrases.blank : Phrases.characters(n)
    }

    /// Return and Tab end a word as a space does: say it (NVDA), then start afresh.
    public static func finishTypedWord() {
        guard !typedWord.isEmpty else { return }
        let word = String(typedWord)
        typedWord.removeAll()
        Log.io("typed word (\(word.count) characters)")
        let mode = config.keyboard.speakTypedWords
        if mode != .off { echo(typedWordSpeech(word, locale: Symbols.typingLocale)) }
    }

    // MARK: - Selection

    /// A selection changed: say only the difference. What is in the new selection and not the old was selected; what
    /// was in the old and not the new was unselected. Each is at most two pieces (before and after the overlap).
    /// `generalize`: a big jump (Select All, a whole line) is said as the selection itself, not the pieces.
    public static func speakSelectionChange(old: TextInfo, new: TextInfo, generalize: Bool = false) {
        if old.isCollapsed && new.isCollapsed { return }
        // A password field: never its text (Safari gives none: "selected" alone was said), only how much.
        if new.obj.role == .passwordEdit { return }   // AutoFill's selection steps were read 10 times over
        typealias Span = (start: Int, end: Int)
        let before: Span? = old.isCollapsed ? nil : (old.start, old.end)
        let after: Span? = new.isCollapsed ? nil : (new.start, new.end)
        /// The parts of `a` outside `b`, in order.
        func outside(_ a: Span?, _ b: Span?) -> [Span] {
            guard let a else { return [] }
            guard let b, b.start < a.end, b.end > a.start else { return [a] }
            var parts: [Span] = []
            if a.start < b.start { parts.append((a.start, b.start)) }
            if b.end < a.end { parts.append((b.end, a.end)) }
            return parts
        }
        let added = outside(after, before).map { new.textRange($0.start, $0.end) }
        let removed = outside(before, after).map { old.textRange($0.start, $0.end) }
        if added.contains(where: { !$0.isEmpty }) { Tones.selectionAdded() }
        func spoken(_ t: String) -> String { t.count == 1 ? Symbols.name(of: t.first!) : (t.count > 1000 ? Phrases.characters(t.count) : processed(t)) }
        func selected(_ t: String) -> String { String(localized: "selected \(spoken(t))", comment: "Selected text, read: %@ is the text") }
        if generalize {
            if !added.isEmpty { enqueue(selected(new.text)) }
            if !removed.isEmpty { enqueue(new.isCollapsed ? String(localized: "selection removed", comment: "The selection went")
                : String(localized: "now selected \(spoken(new.text))", comment: "The selection changed: %@ is what is selected now")) }
            return
        }
        for t in added where !t.isEmpty { enqueue(selected(t)) }
        for t in removed where !t.isEmpty { enqueue(String(localized: "\(spoken(t)) unselected", comment: "Text no longer selected: %@ is the text")) }
    }
}

extension Speech {
    static func repeatLastSpoken() {
        if lastPhraseIsPrivate {
            speakMessage(String(localized: "Private speech cannot be repeated", comment: "Repeat Last on a private phrase"), remember: false)
            return
        }
        let text = lastRaw.isEmpty ? lastSpoken : lastRaw
        if text.isEmpty {
            speakMessage(String(localized: "nothing spoken yet", comment: "Spoken message"), remember: false)
        } else {
            speakText(text)
        }
    }

    package static var writeLastPhraseToClipboard: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }

    /// VoiceOver's VO-Shift-C: the last thing spoken, as written, to the clipboard.
    public static func copyLastSpoken() {
        if lastPhraseIsPrivate {
            speakMessage(String(localized: "Private speech cannot be copied", comment: "Copy Last on a private phrase"), remember: false)
            return
        }
        let t = lastRaw.isEmpty ? lastSpoken : lastRaw
        guard !t.isEmpty else { speakMessage(String(localized: "nothing spoken yet", comment: "Copying the last phrase when there is none"), remember: false); return }
        writeLastPhraseToClipboard(t)
        Log.io("copied the last spoken: [\(t.count) characters]")
        speakMessage(String(localized: "last phrase copied to clipboard", comment: "VO-Shift-C done"), remember: false)
    }
}
