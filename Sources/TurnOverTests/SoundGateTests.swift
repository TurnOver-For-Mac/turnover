// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

// 19 Nov 2026: the gate sits at the lowest level (Tones.beep, the bell, TurnOverSounds.play), and a sound is never
// prepared on the thread that asks for it. Logic evidence only: probes record what would play, nothing is played.
@MainActor func soundGateTests() {
    let named: [(String, () -> Void)] = [
        ("the waiting beep (HelpImprove, NVDAStoreMenu, PluginAI)", { Tones.waitingTick() }),
        ("the marked sound (GlobalCommands)", { Tones.marked() }),
        ("the installed beep (AppStoreView)", { Tones.installed() }),
        ("a plain beep", { Tones.beep(880, 30) }),
        ("a plain bell", { Tones.bell(frequencies: [880], spacingMs: 0, ringMs: 10) }),
        ("a file of TurnOver's set", { _ = TurnOverSounds.play("marked") }),
    ]
    let exceptions: [(String, () -> Void)] = [
        ("startup", { Tones.startup() }), ("take-over", { Tones.takeOver() }), ("hand-back", { Tones.handBack() }),
        ("the progress beep", { Tones.progress(50) }),
    ]
    test("sounds: with VoiceOver's chosen, the three named callers and every ungated primitive request nothing") {
        let saved = config.general.sounds
        defer { config.general.sounds = saved; Tones.outputProbe = nil }
        var heard: [String] = []
        Tones.outputProbe = { name, _ in heard.append(name) }
        config.general.sounds = "voiceover"
        for (what, play) in named { heard = []; play(); expect(heard, [], "\(what) is silent") }
    }
    test("sounds: the four exceptions and the stand-in fallbacks play in both sets") {
        let saved = config.general.sounds
        defer { config.general.sounds = saved; Tones.outputProbe = nil }
        var heard: [String] = []
        Tones.outputProbe = { name, _ in heard.append(name) }
        for set in ["voiceover", "turnover"] {
            config.general.sounds = set
            for (what, play) in exceptions { heard = []; play(); expect(heard.isEmpty, false, "\(what) plays with \(set)") }
            heard = []; Tones.beep(880, 30, exempt: true); expect(heard.isEmpty, false, "an exempt beep plays with \(set)")
            heard = []; Tones.bell(frequencies: [880], spacingMs: 0, ringMs: 10, exempt: true); expect(heard.isEmpty, false, "an exempt bell plays with \(set)")
            heard = []; _ = TurnOverSounds.play("marked", exempt: true); expect(heard.isEmpty, false, "an exempt file plays with \(set)")
        }
    }
    test("reader chimes: both directions request one file at 9 dB below the original level") {
        let saved = config.general.sounds, probe = Tones.outputProbe
        defer { config.general.sounds = saved; Tones.outputProbe = probe }
        var requests: [(name: String, volume: Float)] = []
        Tones.outputProbe = { requests.append(($0, $1)) }
        for set in ["voiceover", "turnover"] {
            config.general.sounds = set
            requests = []
            Tones.takeOver()
            Tones.handBack()
            expect(requests.map { $0.name }, ["sound take_over", "sound hand_back"], "one cue per direction with \(set)")
            for (name, volume) in requests {
                let relativeDecibels = 20 * log10(Double(volume) / 0.8)
                check(abs(relativeDecibels + 9) < 0.001, "\(name) is 9 dB quieter with \(set)")
            }
        }
        config.general.sounds = "voiceover"
        requests = []
        Tones.marked()
        _ = TurnOverSounds.play("marked")
        expect(requests.isEmpty, true, "the reader cues do not enable unrelated TurnOver sounds")
    }
    test("sounds: with TurnOver's chosen, the gated sounds play as before") {
        let saved = config.general.sounds
        defer { config.general.sounds = saved; Tones.outputProbe = nil }
        var heard: [String] = []
        Tones.outputProbe = { name, _ in heard.append(name) }
        config.general.sounds = "turnover"
        for (what, play) in named { heard = []; play(); expect(heard.isEmpty, false, "\(what) plays") }
    }
    test("Windows key layer: an unmapped reader chord requests one tone with either sound set") {
        let savedSounds = config.general.sounds, savedProbe = Tones.outputProbe, savedSink = Speech.sink
        defer { config.general.sounds = savedSounds; Tones.outputProbe = savedProbe; Speech.sink = savedSink }
        var heard: [String] = []
        Tones.outputProbe = { name, _ in heard.append(name) }
        Speech.sink = { _ in check(false, "the chord has no spoken feedback") }
        for set in ["voiceover", "turnover"] {
            config.general.sounds = set
            heard = []
            Tones.unmappedReaderChord()
            expect(heard, ["tone"], "one tone with \(set) sounds")
        }
    }
    test("keys: a TurnOver chord nothing handles makes the unmapped-chord tone once, not on repeat, in every keyboard style") {
        let savedStyle = config.general.keyboardStyle, savedProbe = Tones.outputProbe
        defer { config.general.keyboardStyle = savedStyle; KeySettings.refresh(); Tones.outputProbe = savedProbe }
        var heard: [String] = []
        Tones.outputProbe = { name, _ in heard.append(name) }
        for style in ["voiceover", "nvda", "jaws"] {
            config.general.keyboardStyle = style
            KeySettings.refresh()
            guard let g = KeyboardGesture(identifier: "kb:turnover+control+option+shift+command+f19") else { check(false, "the gesture is made"); continue }
            check(ScriptHandler.findScript(for: g) == nil, "\(style): nothing handles the chord")
            heard = []
            check(InputManager.handleKeyDown(g), "\(style): the chord is swallowed")
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            expect(heard, ["tone"], "\(style): one tone")
            let again = KeyboardGesture(keyCode: g.keyCode, modifiers: g.modifiers, characters: "", timestamp: 0, isRepeat: true, flags: g.flags)
            heard = []
            check(InputManager.handleKeyDown(again), "\(style): the repeat is swallowed")
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            expect(heard, [], "\(style): no tone on key repeat")
        }
    }
    test("sounds: a prepared file plays now; an unprepared one is skipped and plays nothing later; a failed one returns false") {
        let saved = config.general.sounds
        defer { config.general.sounds = saved; VoiceOverSounds.cache.setHold(nil) }
        config.general.sounds = "voiceover"
        let hold = DispatchSemaphore(value: 0)
        VoiceOverSounds.cache.setHold(hold)   // preparation waits here, so the request must return first
        let name = "NotFound.aiff"
        expect(VoiceOverSounds.cache.player(name) == nil, true, "not prepared before the request")
        expect(VoiceOverSounds.play(name), true, "an unprepared file: the request returns true at once")
        expect(VoiceOverSounds.cache.player(name) == nil, true, "nothing was prepared on this thread, and nothing is waiting to play")
        hold.signal()
        let until = Date().addingTimeInterval(5)
        while VoiceOverSounds.cache.player(name) == nil, !VoiceOverSounds.cache.hasFailed(name), Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        if VoiceOverSounds.cache.player(name) != nil {
            expect(VoiceOverSounds.play(name), true, "prepared: it plays now (muted in tests)")
        } else {
            expect(VoiceOverSounds.cache.hasFailed(name), true, "or it failed")
        }
        // A file that cannot be read fails once, and the request then says false so the caller's fallback plays.
        let bad = "NoSuchFile-test.aiff"
        VoiceOverSounds.cache.setHold(nil)
        expect(VoiceOverSounds.play(bad), true, "the first request skips")
        let until2 = Date().addingTimeInterval(5)
        while !VoiceOverSounds.cache.hasFailed(bad), Date() < until2 { Thread.sleep(forTimeInterval: 0.01) }
        expect(VoiceOverSounds.cache.hasFailed(bad), true, "its preparation failed")
        expect(VoiceOverSounds.play(bad), false, "a failed file returns exactly what ownTone says (false: no stand-in), so the caller's own tone plays as before")
    }
}
