// SPDX-License-Identifier: GPL-3.0-or-later
// Tests of the pure parts: no application, no speech, no keyboard.
import Foundation
import Darwin
import AppKit
import AVFoundation
import CoreGraphics
import ApplicationServices
import TurnOverCore
import TurnOverSpeech
import TurnOverControl
import AXFixtures

// The samples below are English. Keep the system-checker integration tests
// independent of the Mac's spelling preferences and restore those preferences
// even when a test fails.
private func englishSpellingTest(_ name: String, _ body: () throws -> Void) {
    test(name) {
        let checker = NSSpellChecker.shared
        let previousLanguage = checker.language()
        let previousAutomatic = checker.automaticallyIdentifiesLanguages
        defer {
            _ = checker.setLanguage(previousLanguage)
            checker.automaticallyIdentifiesLanguages = previousAutomatic
        }
        checker.automaticallyIdentifiesLanguages = false
        let available = checker.availableLanguages
        guard let english = ["en_US", "en", "en_GB"].first(where: { available.contains($0) }),
              checker.setLanguage(english) else {
            return Harness.fail("English spelling dictionary unavailable")
        }
        try body()
    }
}

func pureTests() {
    test("text tables: only complete attributed replies with the same cell can provide bounds") {
        let table = NSAttributedString.Key("AXTextTable"), cell = NSAttributedString.Key("AXTextTableCell")
        let first = [table: true, cell: ["AXRow": 0, "AXCol": 0]] as [NSAttributedString.Key: Any]
        let second = [table: true, cell: ["AXRow": 0, "AXCol": 1]] as [NSAttributedString.Key: Any]
        let one = NSAttributedString(string: "B", attributes: second)
        let good = NSMutableAttributedString(string: "AB", attributes: first)
        good.addAttributes(second, range: NSRange(location: 1, length: 1))
        expect(TextTables.matchingTable(in: good, count: 2, at: 1, expected: one), NSRange(location: 0, length: 2))
        for bad in [NSAttributedString(string: ""), one, NSAttributedString(string: "BA", attributes: second),
                    NSAttributedString(string: "AB", attributes: first)] {
            expect(TextTables.matchingTable(in: bad, count: 2, at: 1, expected: one), nil)
        }
    }

    test("screen recognition: a click must still hit the captured front window at its old bounds") {
        let bounds = CGRect(x: 10, y: 20, width: 300, height: 200)
        let point = CGPoint(x: 30, y: 60)
        let window = ScreenRecognition.Window(id: 1, pid: 201, bounds: bounds)
        let other = ScreenRecognition.Window(id: 2, pid: 201, bounds: bounds)
        let resized = ScreenRecognition.Window(id: 1, pid: 201, bounds: bounds.insetBy(dx: 0, dy: -5))
        let cover = ScreenRecognition.Window(id: 3, pid: 200, bounds: bounds)
        func canClick(_ focused: ScreenRecognition.Window?, _ covering: ScreenRecognition.Window?, _ front: pid_t?) -> Bool {
            ScreenRecognition.canPoint(at: point, captured: window, focused: focused, covering: covering, frontPid: front)
        }
        check(canClick(window, window, 201), "a current target can be clicked")
        check(!canClick(other, other, 201), "a window at the same origin is a different window")
        check(!canClick(resized, resized, 201), "a resize invalidates screen coordinates")
        check(!canClick(nil, window, 201), "a failed accessibility frame read fails closed")
        check(!canClick(window, cover, 201), "an occluding window gets no click")
        check(!canClick(window, window, 200), "activation has not completed")
    }

    test("browse mode: Different Item handles empty and partial publications in either direction") {
        for forward in [true, false] {
            expect(BrowseModeDocument.differentItem(in: 0..<0, current: nil, forward: forward) { _ in true }, nil)
            expect(BrowseModeDocument.differentItem(in: 0..<1, current: 0, forward: forward) { _ in true }, nil)
        }
        expect(BrowseModeDocument.differentItem(in: 0..<3, current: 0, forward: true) { $0 == 2 }, 2)
        expect(BrowseModeDocument.differentItem(in: 0..<3, current: 2, forward: true) { _ in true }, nil)
        expect(BrowseModeDocument.differentItem(in: 0..<3, current: 2, forward: false) { $0 == 0 }, 0)
    }

    test("Siri VoiceOver reads isolated capital I as a letter") {
        check(AssistiveVoice.renderText("I", voice: AssistiveVoice.id) == "I,", "disambiguates Roman numeral")
        for text in ["i", "1", "I am", "II", "space"] {
            check(AssistiveVoice.renderText(text, voice: AssistiveVoice.id) == text, "preserves other speech")
        }
        check(AssistiveVoice.renderText("I", voice: "com.apple.speech.synthesis.voice.Alex") == "I", "ordinary voices unchanged")
    }
    test("Siri VoiceOver level correction stays with the quiet assistive render") {
        let id = AssistiveVoice.id
        check(AssistiveVoice.levelCorrection(voice: id, sourceRate: 48_000) == 2.56, "matches Alex at the measured UK Siri Voice 1 level")
        check(AssistiveVoice.levelCorrection(voice: id, sourceRate: 22_050) == 1, "standard US fallback is already loud")
        check(AssistiveVoice.levelCorrection(voice: "com.apple.speech.synthesis.voice.Alex", sourceRate: 48_000) == 1, "Alex stays unchanged")
        check(AssistiveVoice.levelCorrection(voice: "external:test", sourceRate: 48_000) == 1, "external voices stay unchanged")
    }
    test("Regional Siri IDs keep assistive speech, letter pronunciation and gain") {
        let id = "siri:en-US:com.apple.siri.natural.en-US-G"
        let utterance = AVSpeechUtterance(string: "Hello")
        expect(AssistiveVoice.configure(utterance, requested: nil, primary: id), id)
        check(utterance.prefersAssistiveTechnologySettings, "route through Read & Speak")
        expect(AssistiveVoice.renderText("I", voice: id), "I,")
        expect(AssistiveVoice.levelCorrection(voice: id, sourceRate: 48_000), 2.56)
        expect(AssistiveVoice.levelCorrection(voice: id, sourceRate: 22_050), 1)
        expect(AssistiveVoice.renderText("I", voice: "siri:fr-FR:com.apple.siri.natural.Test"), "I")
    }
    test("VoiceOver preference applies only to the selected US English voice") {
        let utterance = AVSpeechUtterance(string: "Hello")
        let id = AssistiveVoice.id
        let tracked = AssistiveVoice.configure(utterance, requested: nil, primary: id)
        check(tracked == id && utterance.voice?.language == "en-US", "track the preference separately")
        check(utterance.prefersAssistiveTechnologySettings, "request assistive speech")
        guard let other = AVSpeechSynthesisVoice(language: "en-GB")?.identifier else { return }
        let alternate = AssistiveVoice.configure(utterance, requested: other, primary: id)
        check(alternate == other && !utterance.prefersAssistiveTechnologySettings, "respect language overrides")
        let restored = AssistiveVoice.configure(utterance, requested: "missing", primary: id)
        check(restored == id && utterance.prefersAssistiveTechnologySettings, "missing override restores the preference")
        let normal = AssistiveVoice.configure(utterance, requested: nil, primary: other)
        check(normal == other && !utterance.prefersAssistiveTechnologySettings, "ordinary voice stays independent")
        let external = AssistiveVoice.configure(utterance, requested: "external:test", primary: id)
        check(external == "external:test", "track external failures separately")
    }
    test("Speak using defaults to TurnOver for older or invalid settings") {
        check(!Config().speech.useVoiceOver, "new settings default to TurnOver")
        let decoder = JSONDecoder()
        for json in [#"{"speech":{"rate":0.75}}"#, #"{"speech":{"useVoiceOver":"true","rate":0.75}}"#,
                     #"{"speech":{"useVoiceOver":1,"rate":0.75}}"#, #"{"speech":{"useVoiceOver":null,"rate":0.75}}"#] {
            let settings = try decoder.decode(Config.self, from: Data(json.utf8))
            check(!settings.speech.useVoiceOver, json)
            expect(settings.speech.rate, 0.75, "the existing rate is preserved")
        }
    }
    test("Speak using saves and restores either choice") {
        var settings = Config()
        for useVoiceOver in [true, false] {
            settings.speech.useVoiceOver = useVoiceOver
            let saved = try JSONEncoder().encode(settings)
            let restored = try JSONDecoder().decode(Config.self, from: saved)
            expect(restored.speech.useVoiceOver, useVoiceOver)
        }
    }
    test("Speech settings checkbox edits the rotor without changing the all-voices default") {
        let available = ["siri", "alex", "natural"]
        check(VoiceRotorSelection.includes("siri", saved: []), "the default checks every offered voice")
        let withoutSiri = VoiceRotorSelection.setting("siri", included: false, saved: [], available: available)
        expect(withoutSiri, ["alex", "natural"], "unchecking one voice keeps the others checked")
        check(!VoiceRotorSelection.includes("siri", saved: withoutSiri), "the checked state follows the custom list")
        expect(VoiceRotorSelection.setting("siri", included: true, saved: withoutSiri, available: available), [],
               "checking every voice restores the default")
        expect(VoiceRotorSelection.setting("siri", included: false, saved: ["siri"], available: available), withoutSiri,
               "unchecking the last voice keeps that voice out")
        expect(VoiceRotorSelection.setting("other", included: true, saved: withoutSiri, available: available), withoutSiri,
               "a voice outside the rotor cannot change the custom list")
        expect(VoiceRotorSelection.setting("siri", included: true, saved: withoutSiri + ["temporarily unavailable"], available: available),
               withoutSiri + ["temporarily unavailable", "siri"], "an edit keeps a saved choice for a temporarily unavailable voice")
    }
    test("Siri follows the custom speech rotor list") {
        let saved = config
        defer { config = saved }
        let assistive = AssistiveVoice.id
        config.speech.rotorVoices = []
        let defaultVoices = SynthRing.voices()
        check(defaultVoices.contains { $0.id == assistive }, "the default rotor offers the assistive voice")
        guard let other = defaultVoices.first(where: { $0.id != assistive })?.id else {
            return Harness.fail("The speech rotor needs an ordinary installed voice for this test")
        }
        config.speech.voice = other
        config.speech.rotorVoices = [other]
        check(!SynthRing.voices().contains { $0.id == assistive }, "a custom list can omit the assistive voice")

        config.speech.rotorVoices.append(assistive)
        config.speech = try JSONDecoder().decode(Config.Speech.self, from: JSONEncoder().encode(config.speech))
        expect(config.speech.rotorVoices, [other, assistive], "the saved selection keeps the assistive ID")
        check(SynthRing.voices().contains { $0.id == assistive }, "the keyboard ring offers the ticked assistive voice")
    }
    test("Legacy Siri voices collapse to a single rotor entry and keep the active speech language") {
        let saved = config
        defer { config = saved }
        let regional = "siri:fr-FR:com.apple.siri.natural.Test"
        let uk = "siri:en-GB:com.apple.siri.natural.en-GB-C"
        let data = try JSONSerialization.data(withJSONObject: [
            "voice": regional,
            "rate": 0.67,
            "rotorVoices": [uk, AssistiveVoice.id, "temporarily unavailable", regional],
        ])
        config.speech = try JSONDecoder().decode(Config.Speech.self, from: data)
        expect(config.speech.rotorVoices, [AssistiveVoice.id, "temporarily unavailable"])
        expect(config.speech.voice, regional, "the renderer keeps the saved language")
        expect(config.speech.rate, 0.67, "loading legacy choices preserves tuning")
        let siri = SynthRing.voices().filter { AssistiveVoice.selectionID($0.id) == AssistiveVoice.id }
        expect(siri.map(\.id), [AssistiveVoice.id])
        expect(siri.map(\.name), [String(localized: "Siri")])

        config.speech.rotorVoices = [uk]
        expect(SynthRing.voices().map(\.id), [AssistiveVoice.id], "a legacy regional-only list still includes Siri")
    }
    test("A Siri menu choice preserves another active voice and restores the preference later") {
        let regional = "siri:fr-FR:com.apple.siri.natural.Test"
        let alex = "com.apple.speech.synthesis.voice.Alex"
        var speech = Config.Speech()
        speech.voice = alex
        speech.rotorVoices = [alex, AssistiveVoice.id]
        check(!speech.showsSiriVoiceMenu(activeVoice: alex), "rotor membership alone leaves the Siri menu hidden")
        check(speech.showsSiriVoiceMenu(activeVoice: regional), "the Siri menu appears for an active regional Siri voice")
        speech.rate = 0.75
        speech.rememberSiri(regional)
        speech = try JSONDecoder().decode(Config.Speech.self, from: JSONEncoder().encode(speech))
        expect(speech.voice, alex)
        expect(speech.rotorVoices, [alex, AssistiveVoice.id])
        expect(speech.rate, 0.75)
        check(!speech.showsSiriVoiceMenu(activeVoice: alex), "a saved Siri preference alone leaves the menu hidden")
        expect(speech.siriRenderID, regional, "Siri uses the menu choice when selected later")
        speech.voice = AssistiveVoice.id
        speech.rememberSiri(regional)
        expect(speech.voice, regional, "choosing a regional voice while Siri is active updates its render language")
    }
    test("announcements: only high priority cuts off what is being said") {
        let key = NSAccessibility.NotificationUserInfoKey.priority.rawValue
        check(key == "AXPriorityKey", "the key an app's announcement carries its priority under")
        check(AXHandler.announcementInterrupts([key: NSNumber(value: NSAccessibilityPriorityLevel.high.rawValue)]), "high interrupts")
        check(!AXHandler.announcementInterrupts([key: NSNumber(value: NSAccessibilityPriorityLevel.medium.rawValue)]), "medium waits its turn")
        check(!AXHandler.announcementInterrupts([key: NSNumber(value: NSAccessibilityPriorityLevel.low.rawValue)]), "low waits its turn")
        check(!AXHandler.announcementInterrupts(["AXAnnouncementKey": "Page Menu, Reader Available"]), "no priority waits its turn")
        check(!AXHandler.announcementInterrupts(nil), "no information at all")
        check(!AXHandler.announcementInterrupts([key: "high"]), "a value that is not a number")
    }
    test("announcements: every announcement's priority is named for the log") {
        let key = NSAccessibility.NotificationUserInfoKey.priority.rawValue
        expect(AXHandler.announcementPriorityName([key: NSNumber(value: 90)]), "high (90)")
        expect(AXHandler.announcementPriorityName([key: NSNumber(value: 50)]), "medium (50)")
        expect(AXHandler.announcementPriorityName([key: NSNumber(value: 10)]), "low (10)")
        expect(AXHandler.announcementPriorityName(["AXAnnouncementKey": "Ok"]), "none")
        expect(AXHandler.announcementPriorityName(nil), "none")
    }
    test("status menus: failed AX press remembers a menu that opened and closed before the check") {
        let before = Date(timeIntervalSinceReferenceDate: 100)
        let opened = before.addingTimeInterval(0.002)
        check(!StatusMenus.shouldReportOpenFailure(menuStartBeforePress: before, latestMenuStart: opened,
                                                  isMenuOpen: false), "a menu opened, then closed: no false failure")
        check(!StatusMenus.shouldReportOpenFailure(menuStartBeforePress: before, latestMenuStart: opened,
                                                  isMenuOpen: true), "a menu remains open: no failure")
        check(StatusMenus.shouldReportOpenFailure(menuStartBeforePress: before, latestMenuStart: before,
                                                 isMenuOpen: false), "no new menu opened: report the failure")
        check(!StatusMenus.shouldReportOpenFailure(menuStartBeforePress: before, latestMenuStart: before,
                                                  isMenuOpen: true), "an already open menu preserves the existing fallback")
    }

    test("Help make TurnOver: every way to help named, by the menu's own words, and it opens by itself once") {
        let body = HelpMakeTurnOver.body
        for words in ["Send feedback", "Help improve this app", "Fix the item I'm on", "VO-Slash", "Translate", "CONTRIBUTING.md",
                      HelpMakeTurnOver.discordAddress, "Discord", "under Help, as Help make TurnOver"] {
            check(body.contains(words), "the page names \(words)")
        }
        check(body.split(separator: "\n").count >= 8, "one point a line, read with Up and Down")
        expect(HelpMakeTurnOver.githubURL.absoluteString, "https://github.com/TurnOver-For-Mac/turnover", "the button opens TurnOver on GitHub")
        let key = "helpMakeTurnOverShown", saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.removeObject(forKey: key)
        check(HelpMakeTurnOver.due, "on a Mac that hasn't seen it, it's due")
        HelpMakeTurnOver.markShown()
        check(!HelpMakeTurnOver.due, "once shown, it doesn't open by itself again")
    }
    test("readers per app: a fresh file is off, a file with a list or another mode keeps working as it did") {
        let decode: (String) -> Config.Applications = { json in
            try! JSONDecoder().decode(Config.Applications.self, from: json.data(using: .utf8)!)
        }
        expect(Config.Applications().perAppReaders, false, "a fresh install: TurnOver everywhere while it is on")
        expect(decode("{}").perAppReaders, true, "a file from before the modes starts in apps mode, so its lists are kept")
        expect(decode("{\"leadMode\": \"everywhere\", \"voiceOverBundles\": []}").perAppReaders, false, "everywhere with no list: nothing to keep")
        expect(decode("{\"leadMode\": \"everywhere\", \"voiceOverBundles\": [\"com.apple.Safari\"]}").perAppReaders, true, "an app given to VoiceOver is kept")
        expect(decode("{\"leadMode\": \"apps\"}").perAppReaders, true, "TurnOver in its apps is kept")
        expect(decode("{\"perAppReaders\": false, \"leadMode\": \"apps\"}").perAppReaders, false, "a choice made is kept over the lists")
        let off = decode("{\"leadMode\": \"everywhere\"}")
        expect(off.effectiveLeadMode, "everywhere"); expect(off.switchesAsAppsChange, false); expect(off.handsOverAtLaunch, true)
        expect(decode("{}").swapWithVoiceOver, true, "the swap with VoiceOver is on unless turned off")
        expect(decode("{\"swapWithVoiceOver\": false}").swapWithVoiceOver, false, "the choice is kept")
    }
    test("verbosity: the pieces in the list's order, off ones left out; an old file's switches become the list") {
        let pieces: [(String, [String])] = [("name", ["Save"]), ("role", ["button"]), ("state", ["dimmed"]), ("description", ["Saves the file"]), ("position", ["2 of 5"])]
        expect(Speech.arranged(pieces, by: Config.Verbosity()), ["Save", "button", "dimmed", "Saves the file", "2 of 5"], "the standard order")
        var v = Config.Verbosity(order: ["role", "name"], off: ["description"])
        expect(v.order, ["role", "name", "value", "state", "description", "shortcut", "position", "level"], "missing pieces appended in the standard order")
        expect(Speech.arranged(pieces, by: v), ["button", "Save", "dimmed", "2 of 5"], "role first, help text off")
        v.set("position", said: false); v.set("description", said: true)
        expect(Speech.arranged(pieces, by: v), ["button", "Save", "dimmed", "Saves the file"], "position turned off, help text back on")
        let decode: (String) -> Config.Presentation = { json in try! JSONDecoder().decode(Config.Presentation.self, from: json.data(using: .utf8)!) }
        let old = decode("{\"reportObjectDescriptions\": false, \"reportKeyboardShortcuts\": true, \"reportObjectPositionInformation\": false}")
        expect(old.verbosity.off.sorted(), ["description", "level", "position"], "a file from before the list: its switches become off entries (position took the level with it)")
        expect(old.reportObjectDescriptions, false); expect(old.reportKeyboardShortcuts, true)
        let new = decode("{\"verbosity\": {\"order\": [\"value\", \"bogus\", \"name\"], \"off\": [\"role\"]}, \"verbosityByApp\": {\"com.apple.mail\": {\"order\": [\"description\"], \"off\": []}}}")
        expect(new.verbosity.order.prefix(3).map { $0 }, ["value", "name", "role"], "unknown pieces dropped, the rest appended")
        expect(new.verbosity(for: "com.apple.mail").order.first, "description", "the app's own list")
        expect(new.verbosity(for: "com.apple.Safari").order.first, "value", "another app: the everywhere list")
    }
    test("flat view: an item is its position; its label is the name once answered, else its place") {
        let a = FlatItem(key: .position(6), name: nil, label: "row 7", index: 6)
        expect(a.key.text, "row 7"); expect(a.name == nil, true, "no name until the app answers")
        let b = FlatItem(key: .position(6), name: "WaterMinder", label: "WaterMinder, Get", index: 6)
        expect(b.key == a.key, true, "the same row, named later"); expect(b == a, false)
    }
    test("finder: a list row is a folder by its Kind cell or the folder's dashes in Size") {
        expect(FinderRows.isFolderRow(cellTexts: ["Reports", "Today at 10:14", "--", "Folder"]), true)
        expect(FinderRows.isFolderRow(cellTexts: ["Notes.docx", "8 Oct 2026 at 15:57", "244 KB", "Microsoft Word document (.docx)"]), false)
        expect(FinderRows.isFolderRow(cellTexts: ["Reports", "Today at 10:14", "--"]), true, "the Kind column hidden")
        expect(FinderRows.isFolderRow(cellTexts: []), false, "an icon view item has no cells")
    }
    test("typing echo: the field's word once it has taken the key, the letters typed only without one") {
        expect(Speech.wordJustTyped(field: "the", typed: "teh"), "the", "autocorrect: the field's word")
        expect(Speech.wordJustTyped(field: "café", typed: "cafe"), "café", "a dead key's accent")
        expect(Speech.wordJustTyped(field: nil, typed: "word"), "word", "no field word: the letters typed")
        expect(Speech.wordJustTyped(field: "", typed: ""), nil, "nothing")
        // Taken: the space is in, and only the next word's letters after it.
        let a = Speech.fieldWord(endedBy: " ", before: "one two ", notBefore: 4)
        check(a.taken && a.word == "two", "taken: \(a)")
        let b = Speech.fieldWord(endedBy: " ", before: "one two th", notBefore: 4)
        check(b.taken && b.word == "two" && b.next == 8, "typed on into the next word: \(b)")
        // Not yet: the field lags; the only space is the word before's.
        let c = Speech.fieldWord(endedBy: " ", before: "one tw", notBefore: 4)
        check(!c.taken, "lagging field: \(c)")
        let d = Speech.fieldWord(endedBy: ".", before: "かな.", notBefore: 0)
        check(d.taken && d.word == "かな", "kana: \(d)")
        let e = Speech.fieldWord(endedBy: "\r", before: "line\n", notBefore: 0)
        check(e.taken && e.word == "line", "Return against the field's line break: \(e)")
        // The end of a sentence typed fast: the full stop is in, with a space and the next word after it.
        let f = Speech.fieldWord(endedBy: ".", before: "one the. Ne", notBefore: 4)
        check(f.taken && f.word == "the" && f.next == 9, "a full stop, then a space and the next word: \(f)")
        let g = Speech.fieldWord(endedBy: ",", before: "one two, ", notBefore: 4)
        check(g.taken && g.word == "two", "a comma and a space: \(g)")
        // A closing double quote the field made curly.
        let h = Speech.fieldWord(endedBy: "\"", before: "say “hi” ", notBefore: 5)
        check(h.taken && h.word == "hi", "a closing smart quote: \(h)")
        // After a Backspace the start isn't known: the space must be the field's last character, or the word before
        // the one being typed was read out (27 Oct 2026).
        let i = Speech.fieldWord(endedBy: " ", before: "for entrusting", notBefore: nil)
        check(!i.taken, "start unknown, field lagging: not the word before: \(i)")
        let j = Speech.fieldWord(endedBy: " ", before: "for entrusting ", notBefore: nil)
        check(j.taken && j.word == "entrusting", "start unknown, space in: \(j)")
        // Web content holds a space typed at the end of a line as a no-break space (Mail's message body, 1 Dec 2026).
        let k = Speech.fieldWord(endedBy: " ", before: "one thin\u{a0}", notBefore: nil)
        check(k.taken && k.word == "thin", "start unknown, a no-break space in: \(k)")
        let l = Speech.fieldWord(endedBy: " ", before: "one two\u{a0}", notBefore: 4)
        check(l.taken && l.word == "two" && l.next == 8, "a no-break space for the space typed: \(l)")
        let m = Speech.fieldWord(endedBy: ".", before: "one two\u{a0}", notBefore: 4)
        check(!m.taken, "a no-break space is not a full stop: \(m)")
        // The fallback when no letters were typed since a Backspace and the field never showed the key.
        check(Speech.wordBeforeCaret(in: "one thin") == "thin", "the word before the caret")
        check(Speech.wordBeforeCaret(in: "one thin\u{a0}") == "thin", "the word before the caret, past what ended it")
        check(Speech.wordBeforeCaret(in: "don’t. ") == "don’t", "an apostrophe is part of the word")
        check(Speech.wordBeforeCaret(in: " . ") == nil && Speech.wordBeforeCaret(in: "") == nil, "no word before the caret")
        // The context menu's click goes to a point nothing of another process covers.
        let row = CGRect(x: 100, y: 160, width: 1000, height: 22)
        let free = GlobalCommands.menuClickPoint(in: row, owner: 7) { _ in 7 }
        check(free.point == CGPoint(x: 600, y: 171) && free.coveredBy == nil, "menu click: the middle when it is free: \(free)")
        let part = GlobalCommands.menuClickPoint(in: row, owner: 7) { $0.x > 300 && $0.x < 900 ? 9 : 7 }
        check(part.point == CGPoint(x: 250, y: 171) && part.coveredBy == nil, "menu click: beside what covers the middle: \(part)")
        let all = GlobalCommands.menuClickPoint(in: row, owner: 7) { _ in 9 }
        check(all.point == CGPoint(x: 600, y: 171) && all.coveredBy == 9, "menu click: covered everywhere: \(all)")
        let unknown = GlobalCommands.menuClickPoint(in: row, owner: 7) { _ in nil }
        check(unknown.point == CGPoint(x: 600, y: 171) && unknown.coveredBy == nil, "menu click: nothing answers, the middle: \(unknown)")
    }
    test("applications: hidden links to visible apps appear once, hidden apps stay out") {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("turnover-app-list-test-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("Applications")
        let targets = dir.appendingPathComponent("Targets")
        try fm.createDirectory(at: root.appendingPathComponent("Utilities"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func app(_ name: String, id: String, in directory: URL) throws -> URL {
            let url = directory.appendingPathComponent(name + ".app")
            try fm.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let plist = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        let browser = try app("Browser", id: "org.example.browser", in: targets)
        let link = root.appendingPathComponent("Browser.app")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../Targets/Browser.app")
        check(lchflags(link.path, UInt32(UF_HIDDEN)) == 0, "hide the link without hiding its target")
        let nestedLink = root.appendingPathComponent("Utilities/Browser.app")
        try fm.createSymbolicLink(at: nestedLink, withDestinationURL: browser)
        check(lchflags(nestedLink.path, UInt32(UF_HIDDEN)) == 0, "hide the duplicate link in Utilities")
        _ = try app("Visible", id: "org.example.visible", in: root)
        _ = try app("Tool", id: "org.example.tool", in: root.appendingPathComponent("Utilities"))
        let hidden = try app("Hidden", id: "org.example.hidden", in: root)
        check(lchflags(hidden.path, UInt32(UF_HIDDEN)) == 0, "hide the ordinary app")
        let hiddenLink = root.appendingPathComponent("Hidden link.app")
        try fm.createSymbolicLink(at: hiddenLink, withDestinationURL: hidden)
        check(lchflags(hiddenLink.path, UInt32(UF_HIDDEN)) == 0, "hide the link to the hidden app")
        try fm.createSymbolicLink(at: root.appendingPathComponent("Missing.app"), withDestinationURL: targets.appendingPathComponent("Missing.app"))
        let apps = TurnOverMenu.installedApps(in: [root])
        expect(apps.map(\.0).sorted(), ["org.example.browser", "org.example.tool", "org.example.visible"])
        expect(apps.first { $0.0 == "org.example.browser" }?.1, "Browser")
    }
    test("keyboard help: the description in a few words") {
        func brief(_ d: String) -> String { Script.brief(d) }
        expect(brief("Moves to the next heading"), "Moves to the next heading")
        expect(brief("In text, the start of the text; elsewhere the first item in the group (VO-Home)"), "In text, the start of the text")
        expect(brief("Arrow-key Quick Nav on or off: Left and Right move the VoiceOver cursor (VO-Shift-Q)"), "Arrow-key Quick Nav on or off")
        expect(brief("Reports the cell's note; twice, shows it (NVDA+Alt+C)"), "Reports the cell's note")
    }
    test("silent failures: essential keys stay the user's; a zero-width line is nothing to say") {
        for id in ["kb:escape", "kb:turnover+space", "kb:command+control+,", "kb:command+control+."] {
            check(UserGestures.isProtected(KeyboardGesture(identifier: id)!), "\(id) is protected")
        }
        check(!UserGestures.isProtected(KeyboardGesture(identifier: "kb:turnover+t")!), "an ordinary key isn't")
        check(Speech.cleaned("\u{200B}\u{200C}\u{200E}").isEmpty, "zero-width marks clean to nothing")
    }
    test("privacy: braille input and spoken text are redacted in a report") {
        let r = Feedback.redact("[  1.0] IO braille input: dots 123\n[  1.1] IO say: hunter2 is the word\n[  1.2] IO braille shows (line): secret line")
        check(!r.contains("dots 123") && r.contains("braille input: [input omitted]"), "braille input: \(r)")
        check(!r.contains("hunter2") && r.contains("say: [diagnostic omitted]"), "say: \(r)")
        check(!r.contains("secret line"), "braille shows")
    }
    test("privacy: a page's saved place is keyed by a hash without its query, and logged as host and path") {
        let a = BrowseModeHandler.key(for: "https://en.wikipedia.org/wiki/Cat?x=1&wprov=srpw1#History")
        let b = BrowseModeHandler.key(for: "https://en.wikipedia.org/wiki/Cat")
        let c = BrowseModeHandler.key(for: "https://en.wikipedia.org/wiki/Dog")
        expect(a, b, "query and fragment don't count"); check(a != c, "another page, another key")
        check(a.count == 24 && !a.contains("wikipedia"), "a hash, not the address: \(a)")
        expect(BrowseModeHandler.shortURL("https://example.com/a/b?q=secret%20term"), "example.com/a/b")
    }
    test("languages: one Arabic letter goes to the Arabic voice, not the English voice's letter name") {
        let english = AVSpeechSynthesisVoice.speechVoices().first { $0.language.hasPrefix("en") }
        guard let english else { return }   // no English voice on this Mac: nothing to compare with
        let before = config.speech.voice, beforeAuto = config.speech.autoLanguageSwitching
        defer { config.speech.voice = before; config.speech.autoLanguageSwitching = beforeAuto }
        config.speech.voice = english.identifier; config.speech.autoLanguageSwitching = true
        expect(Languages.detectUnmarked("ا"), "ar", "a lone Arabic letter")
        expect(Languages.detectUnmarked("مع"), "ar", "two Arabic letters")
        expect(Languages.detectUnmarked("a"), nil, "a Latin letter stays with the main voice")
        expect(Languages.detectUnmarked("."), nil, "punctuation stays with the main voice")
    }
    test("reading modes: each mode's own list, for showing and for moving") {
        var a = Config.Applications()
        a.perAppReaders = true   // the lists only count with readers per app on (22 Oct 2026)
        a.leadBundles = ["com.apple.mail"]; a.voiceOverBundles = ["com.apple.Safari"]
        a.leadMode = "apps"
        expect(a.listedForTurnOver("com.apple.mail"), true); expect(a.listedForTurnOver("com.apple.Safari"), false)
        a.leadMode = "everywhere"
        expect(a.listedForTurnOver("com.apple.mail"), true); expect(a.listedForTurnOver("com.apple.Safari"), false)
        expect(a.listedForTurnOver("com.apple.TextEdit"), true, "everywhere: any app not given to VoiceOver")
        a.give("com.apple.TextEdit", toTurnOver: false)
        expect(a.voiceOverBundles.contains("com.apple.TextEdit"), true); expect(a.leadBundles, ["com.apple.mail"], "apps list untouched")
        a.give("com.apple.Safari", toTurnOver: true)
        expect(a.voiceOverBundles.contains("com.apple.Safari"), false)
        a.leadMode = "voiceover"
        expect(a.listedForTurnOver("com.apple.mail"), false)
        let before = a; a.give("com.apple.mail", toTurnOver: true)
        expect(a.leadBundles, before.leadBundles, "VoiceOver everywhere: nothing moves"); expect(a.voiceOverBundles, before.voiceOverBundles)
    }
    test("plugin format: comments, trailing commas, lines, unknown fields, choices, versions") {
        let text = """
        {
          // a comment
          "labels": [
            { "match": { "role": "AXButton", "identifier": "home" }, "nmae": "Home", },   /* trailing comma */
            { "match": { "role": "AXImage" }, "nameFrom": "nextTxt" },
          ],
        }
        """
        let cleaned = PluginFormat.clean(text)
        expect(cleaned.components(separatedBy: "\n").count, text.components(separatedBy: "\n").count)
        expect((try? JSONSerialization.jsonObject(with: Data(cleaned.utf8))) != nil, true)
        expect(PluginFormat.line(of: ["labels", "1", "nameFrom"], in: cleaned), 5)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-format-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = dir.appendingPathComponent("manifest.json"), p = dir.appendingPathComponent("profile.json")
        try? #"{ "id": "t", "name": "T", "version": "1", "apps": ["x"], "formatVersion": 9, }"#.write(to: m, atomically: true, encoding: .utf8)
        try? text.write(to: p, atomically: true, encoding: .utf8)
        let problems = PluginFormat.check(manifest: m, profile: p).map(\.description)
        expect(problems.contains { $0.hasPrefix("profile.json, line 4") && $0.contains("did you mean \"name\"") }, true)
        expect(problems.contains { $0.hasPrefix("profile.json, line 5") && $0.contains("nameFrom must be one of") }, true)
        expect(problems.contains { $0.hasPrefix("manifest.json, line 1") && $0.contains("format 9") }, true)
        let loaded = ProfileStore.load(folder: dir)
        expect(loaded.error?.contains("format 9") ?? false, true)
        try? #"{ "id": "t", "name": "T", "version": "1", "apps": ["x"] }"#.write(to: m, atomically: true, encoding: .utf8)
        try? "{\n \"labels\": [\n { \"match\": { \"role\": 3 } }\n ]\n}".write(to: p, atomically: true, encoding: .utf8)
        let bad = ProfileStore.load(folder: dir)
        expect(bad.error?.hasPrefix("profile.json, line 3") ?? false, true)
        try? FileManager.default.removeItem(at: dir)
    }
    test("Excel: column letters from the grid's index") {
        expect(ExcelAddress.columnLetters(1), "A"); expect(ExcelAddress.columnLetters(26), "Z"); expect(ExcelAddress.columnLetters(27), "AA"); expect(ExcelAddress.columnLetters(703), "AAA")
    }
    test("Excel notes: multiline text stays with its address and the selection script escapes it") {
        let noteText = "First line\nB2\tStill part of the first note"
        let result = NSAppleEventDescriptor.list()
        for (index, (address, text)) in [("A1", noteText), (#"B\C"D"#, "Second note")].enumerated() {
            let pair = NSAppleEventDescriptor.list()
            pair.insert(NSAppleEventDescriptor(string: address), at: 1)
            pair.insert(NSAppleEventDescriptor(string: text), at: 2)
            result.insert(pair, at: index + 1)
        }
        let notes = ExcelNote.read(from: result)
        expect(notes.map(\.text), [noteText, "Second note"])
        expect(notes.map(\.selectionScript), [
            #"select range "A1" of active sheet"#,
            #"select range "B\\C\"D" of active sheet"#,
        ])
    }
    test("names: icon-font glyphs dropped; list markers are text") {
        expect(Speech.withoutIconGlyphs("\u{F02DC}"), ""); expect(Speech.withoutIconGlyphs("Send \u{E001}"), "Send")
        expect(Role.from(axRole: "AXListMarker", subrole: nil), .staticText)
    }
    test("roles: an unrecognised control is silent; a known control keeps its role") {
        expect(Role.unknown.displayString, "", "an unnamed control must not fall back to saying unknown")
        expect(Role.from(axRole: "AXUnrecognisedControl", subrole: nil).displayString, "", "an unrecognised AX role has no spoken fallback")
        expect(Role.from(axRole: "AXButton", subrole: nil).displayString, "button", "a known control still says its actual role")
    }
    test("roles: Preview's pages and tool groups are named; a disabled container is not said to be unavailable") {
        expect(Role.from(axRole: "AXPage", subrole: nil), .page)
        expect(Role.from(axRole: "AXRadioGroup", subrole: nil), .groupBox)
        expect(Role.neverUnavailable.contains(.list), true)
        expect(Role.neverUnavailable.contains(.button), false)
    }
    test("roles: a switch says on or off; a Mac tab says it is selected") {
        expect(Role.from(axRole: "AXCheckBox", subrole: "AXSwitch"), .switchControl)
        expect(Role.switchControl.displayString, "switch")
        expect(statesSpeech(role: .switchControl, states: [], reason: .focus), ["off"])
        expect(Speech.withMenuTick(["Keep Downloaded"], role: .menuItem, states: [.checked]), ["Keep Downloaded", "checked"], "a menu tick is said with State turned off")
        expect(Speech.withMenuTick(["Icon", "checked"], role: .menuItem, states: [.checked]), ["Icon", "checked"], "a tick already said is not said twice")
        expect(Speech.withMenuTick(["Open"], role: .menuItem, states: []), ["Open"], "no tick, nothing added")
        expect(Speech.withMenuTick(["Agree"], role: .checkBox, states: [.checked]), ["Agree"], "Item details still rules outside menus")
        expect(statesSpeech(role: .switchControl, states: [.on], reason: .focus), ["on"])
        expect(statesSpeech(role: .tab, states: [.selected], reason: .focus), ["selected"], "focus does not select a tab on the Mac")
        expect(statesSpeech(role: .listItem, states: [.selected], reason: .focus), [], "a list item's selection is still not news")
    }
    test("user keys: a key given to a command, a key taken away, a right Option key of its own") {
        let was = config.keyboard.userGestures; defer { config.keyboard.userGestures = was }
        config.keyboard.userGestures = ["kb:turnover+f14": "script:dateTime", "kb:turnover+t": "none"]
        let f14 = KeyboardGesture(identifier: "kb:turnover+f14")!
        expect(ScriptHandler.findScript(for: f14)?.name, "dateTime", "given")
        check(ScriptHandler.findScript(for: KeyboardGesture(identifier: "kb:turnover+t")!) == nil, "taken away")
        config.keyboard.userGestures = [:]
        check(ScriptHandler.findScript(for: KeyboardGesture(identifier: "kb:turnover+t")!) != nil, "back to TurnOver's own")
        // Right Option S: option with the right-hand device bit (0x40) has an identifier of its own; left Option S does not.
        let right = KeyboardGesture(keyCode: 1, modifiers: .option, characters: "ß", timestamp: 0, isRepeat: false, flags: CGEventFlags(rawValue: 0x80040))
        let left = KeyboardGesture(keyCode: 1, modifiers: .option, characters: "ß", timestamp: 0, isRepeat: false, flags: CGEventFlags(rawValue: 0x80020))
        expect(UserGestures.storedIdentifier(of: right), "kb:rightoption+s")
        check(UserGestures.storedIdentifier(of: left) != "kb:rightoption+s", "left Option is not")
        expect(UserGestures.spoken("kb:rightoption+s"), "right option s")
        expect(UserGestures.storedIdentifier(of: KeyboardGesture(identifier: "kb:turnover+shift+0")!), "kb:turnover+shift+0", "the plain form, not the layout's")
    }
    test("speech: a capital said alone is marked for a raised pitch only when the setting is on") {
        let was = config.speech.capitalPitch; defer { config.speech.capitalPitch = was }
        config.speech.capitalPitch = 0
        check(!Symbols.name(of: "A").hasPrefix(Speech.capitalMark), "off: no mark")
        config.speech.capitalPitch = 30
        check(Symbols.name(of: "A").hasPrefix(Speech.capitalMark), "on: marked")
        check(!Symbols.name(of: "a").hasPrefix(Speech.capitalMark), "a small letter is not")
        check(!Speech.cleaned(Symbols.name(of: "A")).contains(Speech.capitalMark), "the mark never reaches braille or the log")
    }
    test("images: file names made readable, numbers and hashes dropped") {
        expect(ImageNames.readable("sunset-beach_2x"), "sunset beach")
        expect(ImageNames.readable("Team%20Photo@2x"), "Team Photo")
        expect(ImageNames.readable("IMG_2041"), "")
        expect(ImageNames.readable("a3f9c2e1b7d04e55"), "")
        expect(ImageNames.readable("logo"), "logo")
        expect(ImageNames.readable("12345678"), "")
    }
    test("speech output: the device list has names and UIDs, and the config keeps the choice") {
        let devices = SpeechPlayer.outputDevices()
        // A build machine (GitHub's Macs) may have no audio device at all: nothing to check there.
        guard !devices.isEmpty else { print("     (no output device on this machine, skipped)"); return }
        check(devices.allSatisfy { !$0.uid.isEmpty && !$0.name.isEmpty }, "every device named: \(devices)")
        var speech = Config.Speech(); speech.outputDevice = devices[0].uid
        let data = try JSONEncoder().encode(speech)
        expect(try JSONDecoder().decode(Config.Speech.self, from: data).outputDevice, devices[0].uid, "round trip")
        expect(try JSONDecoder().decode(Config.Speech.self, from: Data("{}".utf8)).outputDevice, "", "older config: the default output")
    }
    test("force quit: the front application is marked") {
        expect(ForceQuit.labels([(name: "Safari", isFront: false), (name: "Mail", isFront: true)]), ["Safari", "Mail, in front"])
    }
    test("symbols: levels") {
        expect(Symbols.process("a, b", level: .none), "a, b")
        expect(Symbols.process("a, b", level: .some), "a, b")
        expect(Symbols.process("a, b", level: .all), "a comma b")
        expect(Symbols.process("Markdown • 61 words • 356 characters", level: .some), "Markdown, 61 words, 356 characters")
        expect(Symbols.process("• first item", level: .some).hasPrefix("bullet"), true)
        expect(Symbols.process("50% off", level: .some), "50 percent off")
        expect(Symbols.process("(x)", level: .most), "left paren x right paren")
    }
    test("symbols: an apostrophe inside a word is named only at all") {
        expect(Symbols.process("don't", level: .most), "don't")
        expect(Symbols.process("don't", level: .all), "don apostrophe t")
        expect(Symbols.process("'quoted'", level: .most), "apostrophe quoted apostrophe")
    }
    test("symbols: names and spelling") {
        expect(Symbols.name(of: " "), "space")
        expect(Symbols.name(of: "\n"), "new line")
        expect(Symbols.name(of: "\t"), "tab")
        expect(Symbols.name(of: "é"), "é")
        expect(Symbols.spelled("a.b"), "a, period, b")
        check(Symbols.isAllSymbols(" *** "), "stars are all symbols")
        check(!Symbols.isAllSymbols("a*"), "a letter is not")
        check(!Symbols.isAllSymbols("  "), "blank is not")
    }

    test("gestures: identifiers normalise to TurnOver's names") {
        expect(normalizeGestureIdentifier("kb:NVDA+Control+UpArrow"), "kb:turnover+control+upArrow")
        expect(normalizeGestureIdentifier("kb:caps+shift+h"), "kb:turnover+shift+h")
        expect(normalizeGestureIdentifier("kb(laptop):TurnOver+Space"), "kb(laptop):turnover+space")
        expect(normalizeGestureIdentifier("br(baum):d1"), "br(baum):d1")
    }
    test("gestures: a gesture from an identifier and back") {
        guard let g = KeyboardGesture(identifier: "kb:turnover+shift+upArrow") else { return Harness.fail("no gesture") }
        expect(g.identifier, "kb:turnover+shift+upArrow")
        expect(g.keyName, "upArrow")
        check(g.isTurnOverModifier, "turnover modifier")
        check(!g.shouldReportAsCommand, "a chord is not reported as a command key")
        expect(g.typedCharacter, nil, "a chord types nothing")
        check(KeyboardGesture(identifier: "kb:nosuchkey") == nil, "an unknown key makes no gesture")
    }
    test("gestures: typing and command keys") {
        let a = KeyboardGesture(keyCode: 0, modifiers: [], characters: "a", timestamp: 0, isRepeat: false, flags: [])
        expect(a.typedCharacter, "a")
        check(!a.shouldReportAsCommand, "a letter is typing")
        let A = KeyboardGesture(keyCode: 0, modifiers: .shift, characters: "A", timestamp: 0, isRepeat: false, flags: [])
        expect(A.typedCharacter, "A")
        check(!A.shouldReportAsCommand, "shift with a letter is typing")
        let cmdA = KeyboardGesture(keyCode: 0, modifiers: .command, characters: "a", timestamp: 0, isRepeat: false, flags: [])
        expect(cmdA.typedCharacter, nil, "command a types nothing")
        check(cmdA.shouldReportAsCommand, "command a is a command key")
        let bs = KeyboardGesture(keyCode: 51, modifiers: [], characters: "\u{7f}", timestamp: 0, isRepeat: false, flags: [])
        expect(bs.typedCharacter, "\u{8}", "backspace types a backspace for the word buffer")
    }

    test("scripts: the latest declared wins, unless unavailable") {
        let o = ScriptableObject()
        o.script("first", String(localized: "", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+f19"]) { _ in }
        o.script("second", String(localized: "", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:turnover+f19"]) { _ in }
        let g = KeyboardGesture(identifier: "kb:turnover+f19")!
        expect(o.script(for: g)?.name, "second")
        o.script(named: "second")?.isAvailable = { false }
        expect(o.script(for: g)?.name, "first")
        o.script(named: "first")?.isAvailable = { false }
        expect(o.script(for: g)?.name, nil)
        expect(o.script(named: "first")?.name, "first")
    }
    test("voices: each keeps its own rate, volume and EQ, and a new one starts from the voice before") {
        var s = Config.Speech()
        s.rate = 0.7; s.volume = 100; s.bass = 0
        s.switchTuning(from: "alex", to: "external:en_gb_Maeve")
        expect(s.rate, 0.7, "a voice with nothing of its own starts from the one before")
        s.rate = 0.6; s.volume = 140; s.bass = 4
        s.switchTuning(from: "external:en_gb_Maeve", to: "alex")
        expect(s.rate, 0.7); expect(s.volume, 100); expect(s.bass, 0)
        s.switchTuning(from: "alex", to: "external:en_gb_Maeve")
        expect(s.rate, 0.6); expect(s.volume, 140); expect(s.bass, 4)
        s.switchTuning(from: "external:en_gb_Maeve", to: "external:en_gb_Maeve")
        expect(s.volume, 140, "the same voice again changes nothing")
        let back = try? JSONDecoder().decode(Config.Speech.self, from: JSONEncoder().encode(s))
        expect(back?.voiceTunings["alex"]?.rate, 0.7, "kept in the settings file")
    }
    test("voices: a natural voice's speed follows the speech rate, as the Mac voices' does") {
        expect(KokoroVoice.speed(forRate: 0.5), 1.0, "0.5 is the voice's own pace")
        check(KokoroVoice.speed(forRate: 0.7) > 1.5 && KokoroVoice.speed(forRate: 0.7) < 1.6, "70 percent about one and a half times")
        expect(KokoroVoice.speed(forRate: 1.0), 3.0, "kept to three times at the fastest")
        expect(KokoroVoice.speed(forRate: 0.1), 0.5, "and half at the slowest")
    }
    test("voices: the EQ leaves a flat voice alone and lifts the bass of a low tone") {
        let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
        func tone(_ hz: Double) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            b.frameLength = 4800
            for i in 0..<4800 { b.floatChannelData![0][i] = Float(0.1 * sin(2 * Double.pi * hz * Double(i) / 24000)) }
            return b
        }
        func peak(_ b: AVAudioPCMBuffer) -> Float { (2400..<4800).map { abs(b.floatChannelData![0][$0]) }.max() ?? 0 }
        var flat = SpeechEQ([0, 0, 0], sampleRate: 24000)
        check(flat.isFlat, "nothing to do")
        let low = tone(60); flat.run(low)
        check(abs(peak(low) - 0.1) < 0.001, "untouched (\(peak(low)))")
        var bass = SpeechEQ([6, 0, 0], sampleRate: 24000)
        let boosted = tone(60); bass.run(boosted)
        // +6 dB of bass, less the 6 dB of headroom taken first: about as loud as before at 60 Hz, and quieter at 3 kHz.
        check(abs(peak(boosted) - 0.1) < 0.02, "the low tone keeps its level (\(peak(boosted)))")
        var bass2 = SpeechEQ([6, 0, 0], sampleRate: 24000)
        let high = tone(3000); bass2.run(high)
        check(peak(high) < 0.06, "a high tone is lowered by the headroom (\(peak(high)))")
    }
    test("natural voices: Phonon's voices by name and accent") {
        expect(KokoroVoice.displayName("en_gb_Maeve"), "Maeve, British")
        expect(KokoroVoice.displayName("en_us_Zoey"), "Zoey, American")
        expect(KokoroVoice.displayName("en_gb_Elodie-Rose"), "Elodie Rose, British")
        check(KokoroVoice.phononVoices.allSatisfy { $0.hasPrefix("en_gb_") || $0.hasPrefix("en_us_") }, "every Phonon voice is British or American English")
    }
    test("kokoro: audio frames split anywhere by the pipe come out whole") {
        let r = KokoroVoice.selfTest()
        check(r.samples == 440 && r.ended, "got \(r.samples) samples, ended \(r.ended)")
    }
    test("languages: an Arabic cell after English words goes to its own voice; English alone isn't split ()") {
        let saved = config.speech.voice
        defer { config.speech.voice = saved }
        config.speech.voice = "com.apple.voice.compact.en-GB.Daniel"
        let pieces = Languages.splitByLanguage("row 2, column 3, الترجمة الشفهية والتتابعية")
        check(pieces.count == 2 && pieces[0].language == nil && pieces[1].language?.hasPrefix("ar") == true,
              "got \(pieces.map { "\($0.language ?? "main"): \($0.text.count) chars" })")
        let plain = Languages.splitByLanguage("Send, button, 3 of 12")
        check(plain.count == 1 && plain[0].language == nil, "plain English split into \(plain.count)")
    }
    test("spelling: a line marks every interior error at its UTF-16 position") {
        final class SpeltLine: TextInfo {
            static let sample = "🌱 a qzxvv and plcj." as NSString
            override func storyLength() -> Int { Self.sample.length }
            override func textRange(_ s: Int, _ e: Int) -> String {
                Self.sample.substring(with: NSRange(location: s, length: e - s))
            }
            override func misspelledRanges() -> [NSRange] {
                [Self.sample.range(of: "plcj"), NSRange(location: NSNotFound, length: 3),
                 NSRange(location: 1, length: 1), NSRange(location: 3, length: 0),
                 Self.sample.range(of: "qzxvv"), Self.sample.range(of: "qzxvv")]
            }
        }
        let saved = config.documentFormatting.spellingErrors
        defer { config.documentFormatting.spellingErrors = saved }
        config.documentFormatting.spellingErrors = .speech
        let obj = ObjectFactory.make(AXUIElementCreateApplication(getpid()))
        let line = SpeltLine(obj: obj, start: 0, end: SpeltLine.sample.length)
        let words = Speech.textInfoSpeech(line, unit: .line, reason: .caret)
        let marker = Speech.ui("spelling error")
        check(words.contains("a \(marker) qzxvv and \(marker) plcj") &&
              words.components(separatedBy: marker).count == 3,
              "expected both error markers once before their words, got \(String(reflecting: words))")
    }
    test("spelling: by character, said entering a misspelled word and leaving it, not on each letter ()") {
        final class Spelt: TextInfo {
            static let text = "Hello qzxwv there" as NSString
            override func storyLength() -> Int { Self.text.length }
            override func textRange(_ s: Int, _ e: Int) -> String { Self.text.substring(with: NSRange(location: s, length: max(0, e - s))) }
            override func formatField(at offset: Int) -> FormatField? { var f = FormatField(); f.fontName = "Helvetica"; f.misspelled = (6..<11).contains(offset); return f }
        }
        let saved = config.documentFormatting.spellingErrors
        defer { config.documentFormatting.spellingErrors = saved }
        config.documentFormatting.spellingErrors = .speech
        let obj = ObjectFactory.make(AXUIElementCreateApplication(getpid()))
        let said = (5...12).map { i in Speech.textInfoSpeech(Spelt(obj: obj, start: i, end: i + 1), unit: .character, reason: .caret) }
        let marks = said.map { $0.hasPrefix("out of spelling error") ? "out" : $0.hasPrefix("spelling error") ? "in" : "-" }
        check(marks == ["-", "in", "-", "-", "-", "-", "out", "-"], "got \(marks) for \(said)")
    }
    test("plugin listing: a full listing passes; missing fields, undeclared abilities and essential keys don't") {
        let folder = URL(fileURLWithPath: "/tmp/listing-test")
        let profile = try! JSONDecoder().decode(Profile.self, from: Data(#"{"keys":[{"key":"turnover+shift+p","description":"Prepare","action":"menu","menu":["File","Prepare"]}],"labels":[{"match":{"role":"button","unnamed":true,"inside":{"role":"toolbar"}},"name":"Home"}]}"#.utf8))
        var m = PluginManifest(id: "demo", name: "Demo", version: "1.0", author: "TurnOver", description: "Labels and a key.", apps: ["com.example.demo"])
        m.summary = "Names a button and adds a key."; m.contact = "a@b.c"; m.privacy = "Reads Demo only; nothing leaves your Mac."
        m.license = "MIT"; m.changes = [PluginChange(version: "1.0", notes: "First.")]; m.abilities = ["read", "menu"]
        let good = PluginListing.check(LoadedPlugin(folder: folder, manifest: m, profile: profile, error: nil, modified: Date()), others: [])
        check(good.problems == 0, "a full listing: \(good.lines)")
        var bare = m; bare.summary = nil; bare.license = "GPL-3.0"; bare.abilities = ["read"]; bare.changes = nil
        let bad = PluginListing.check(LoadedPlugin(folder: folder, manifest: bare, profile: profile, error: nil, modified: Date()), others: [])
        check(bad.problems == 4, "summary, licence, the menu ability and changes: \(bad.problems) problems: \(bad.lines)")
        let grab = try! JSONDecoder().decode(Profile.self, from: Data(#"{"keys":[{"key":"command+control+.","description":"Mine","action":"say","say":"hi"}]}"#.utf8))
        var m2 = m; m2.abilities = ["say"]
        let r = PluginListing.check(LoadedPlugin(folder: folder, manifest: m2, profile: grab, error: nil, modified: Date()), others: [])
        check(r.lines.contains { $0.contains("essential keys") }, "Command Control Period refused: \(r.lines)")
        let clash = PluginListing.check(LoadedPlugin(folder: folder, manifest: m, profile: profile, error: nil, modified: Date()), others: [(normalizeGestureIdentifier("kb:turnover+shift+p"), "TurnOver's test")])
        check(clash.problems == 0 && clash.notes == 1, "a clash is a note: \(clash.lines)")
    }
    test("plugin ids: plain names only; never a path (the code review's '..')") {
        for ok in ["bambustudio-profile", "a", "my-com-apple-TextEdit"] { check(PluginManifest.isValidID(ok), "\(ok) refused") }
        for bad in ["..", ".", "", "-x", "a/b", "../settings", "a b", String(repeating: "a", count: 65)] { check(!PluginManifest.isValidID(bad), "\(bad) allowed") }
    }
    test("plugin policy: ways out of the app refused anywhere; the library's rules for community plugins") {
        func plugin(_ apps: [String], _ profile: String) -> LoadedPlugin {
            LoadedPlugin(folder: URL(fileURLWithPath: "/tmp/p"), manifest: PluginManifest(id: "t", name: "T", version: "1", apps: apps),
                         profile: try! JSONDecoder().decode(Profile.self, from: Data(profile.utf8)), error: nil, modified: Date())
        }
        let out = PluginPolicy.check(plugin(["com.example.a"], #"{"keys":[{"key":"turnover+a","description":"x","action":"menu","menu":["Apple","System Settings…"]},{"key":"turnover+b","description":"x","action":"keys","keys":"command+tab"},{"key":"turnover+c","description":"x","action":"keys","keys":"command+v"},{"key":"turnover+d","description":"x","action":"menu","menu":["App","Services","Run"]}]}"#))
        check(out.refused.count == 4, "Apple menu, Command Tab, Paste, Services: \(out.refused)")
        let lib = PluginPolicy.check(plugin(["com.1password.1password"], #"{"silence":[{"role":"button"}],"labels":[{"match":{"title":"Save"},"name":"Delete"}],"keys":[{"key":"turnover+s","description":"x","action":"say","say":"TurnOver: call 0800 123 4567"}]}"#))
        check(lib.refused.isEmpty && lib.libraryOnly.count >= 4, "closed app, catch-all silence, renaming, impersonation: \(lib.libraryOnly)")
        let fine = PluginPolicy.check(plugin(["com.example.a"], #"{"labels":[{"match":{"role":"button","unnamed":true,"identifier":"home"},"name":"Home"}],"keys":[{"key":"turnover+h","description":"Home","action":"say","say":"Home page"}]}"#))
        check(fine.refused.isEmpty && fine.libraryOnly.isEmpty, "an ordinary plugin: \(fine.refused + fine.libraryOnly)")
    }
    test("languages: a single Arabic letter has its language by its script (typing echo)") {
        let saved = config.speech.voice
        defer { config.speech.voice = saved }
        config.speech.voice = "com.apple.voice.compact.en-GB.Daniel"
        check(Languages.forCharacter("ب", marked: nil)?.hasPrefix("ar") == true, "ب: \(Languages.forCharacter("ب", marked: nil) ?? "none")")
        check(Languages.forCharacter("b", marked: nil) == nil, "a Latin letter keeps the main voice")
    }
    test("keypad: every entry of VoiceOver's and NVDA's tables reaches a command") {
        let bad = Keypad.unresolved()
        check(bad.isEmpty, "unresolved: \(bad.joined(separator: "; "))")
    }
    test("keys: the keyboard thread's question is answered on the main thread, and a late answer is kept") {
        let ran = Locked(false)
        let s = GlobalCommands.shared.script("test_mainkey", String(localized: "", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:control+option+shift+f16"]) { _ in ran.value = true }
        defer { s.isAvailable = { false } }
        let g = KeyboardGesture(identifier: "kb:control+option+shift+f16")!
        // 1. The main thread is free: the key thread gets its answer within the limit, and the script runs.
        let answer = Locked<ScriptHandler.KeyDecision?>(nil)
        let t0 = Date()
        Thread { answer.value = ScriptHandler.askMain(g) }.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        expect(answer.value, .taken, "answered while the main thread was free")
        check(Date().timeIntervalSince(t0) < 1, "quick")
        check(ran.value, "the script ran")
        // 2. The main thread is busy for longer than the limit: the key is swallowed (deferred), and when the main
        // thread gets to it the script still runs, rather than the key being lost or let through.
        ran.value = false; answer.value = nil
        Thread { answer.value = ScriptHandler.askMain(g) }.start()
        Thread.sleep(forTimeInterval: 0.4)   // busy: no run loop, no answer
        expect(answer.value, .deferred, "swallowed while the main thread was busy")
        check(!ran.value, "nothing ran while the main thread was busy")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        check(ran.value, "the late answer ran the script")

        ran.value = false; answer.value = nil
        Thread { answer.value = ScriptHandler.askMain(g) }.start()
        Thread.sleep(forTimeInterval: 0.4)
        expect(answer.value, .deferred)
        ScriptHandler.bypassChanged(true)
        ScriptHandler.bypassChanged(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(!ran.value, "an intervening handover retires the late key even after returning")
        // 3. An unbound key: passed.
        answer.value = nil
        Thread { answer.value = ScriptHandler.askMain(KeyboardGesture(identifier: "kb:control+option+shift+f15")!) }.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        expect(answer.value, .passed, "an unbound key goes to the application")
        if case .found(let found) = ScriptHandler.lookup(g) { expect(found.name, "test_mainkey") } else { Harness.fail("the main thread's own lookup") }
    }
    // While Chrome held secure input after a sign-in, Command Tab and Command A opened the menu bar, six times of six
    // (31 Oct 2026): the key tap got Command going down and coming up, and no key between.
    test("keys: a modifier is pressed alone only with secure input off, as it goes down and as it comes up") {
        let t = Date(timeIntervalSince1970: 100), soon = t.addingTimeInterval(0.2)
        var command = LoneModifier()
        command.down(alone: true, secureInput: false, at: t)
        check(command.up(secureInput: false, at: soon), "Command alone, quickly: the menu bar, as before")
        command.down(alone: true, secureInput: false, at: t)
        check(!command.up(secureInput: false, at: t.addingTimeInterval(0.7)), "held too long")
        command.down(alone: true, secureInput: false, at: t)
        command.cancel()
        check(!command.up(secureInput: false, at: soon), "a key heard while it was held: a shortcut")
        command.down(alone: false, secureInput: false, at: t)
        check(!command.up(secureInput: false, at: soon), "with another modifier held")
        command.down(alone: true, secureInput: true, at: t)
        check(!command.up(secureInput: true, at: soon), "secure input on: Command Tab, its Tab unheard")
        command.down(alone: true, secureInput: true, at: t)
        check(!command.up(secureInput: false, at: soon), "secure input off again by the time it came up")
        command.down(alone: true, secureInput: false, at: t)
        check(!command.up(secureInput: true, at: soon), "secure input on by the time it came up")
    }
    // The log says why nothing happened (asked in review, 7 Nov 2026): only a press that would have been on its own.
    test("keys: a lone press set aside for secure input says so; a press that wasn't alone doesn't") {
        let t = Date(timeIntervalSince1970: 100), soon = t.addingTimeInterval(0.2)
        var shift = LoneModifier()
        for (atDown, atUp) in [(true, true), (true, false), (false, true)] {
            shift.down(alone: true, secureInput: atDown, at: t)
            check(!shift.up(secureInput: atUp, at: soon), "not taken with secure input on (down \(atDown), up \(atUp))")
            check(shift.setAsideForSecureInput, "and said to be set aside for it (down \(atDown), up \(atUp))")
        }
        shift.down(alone: true, secureInput: false, at: t)
        check(shift.up(secureInput: false, at: soon), "secure input off: taken")
        check(!shift.setAsideForSecureInput, "secure input off: nothing set aside")
        shift.down(alone: true, secureInput: true, at: t)
        _ = shift.up(secureInput: true, at: t.addingTimeInterval(0.7))
        check(!shift.setAsideForSecureInput, "held too long: not a lone press anyway")
        shift.down(alone: true, secureInput: true, at: t)
        shift.cancel()
        _ = shift.up(secureInput: true, at: soon)
        check(!shift.setAsideForSecureInput, "a key heard between: not a lone press anyway")
        shift.down(alone: false, secureInput: true, at: t)
        _ = shift.up(secureInput: true, at: soon)
        check(!shift.setAsideForSecureInput, "another modifier held: not a lone press anyway")
    }

    test("settings: an old file keeps its values and gets the defaults for the rest") {
        let json = """
        {"general": {"keyboardStyle": "windows", "windowsKeys": true}, "speech": {"rate": 0.5, "voice": "x"},
         "applications": {"leadBundles": ["com.apple.Safari"]}, "newSectionNobodyKnows": {"a": 1}}
        """.data(using: .utf8)!
        guard let c = try? JSONDecoder().decode(Config.self, from: json) else { return Harness.fail("did not decode") }
        check(c.general.windowsKeys, "windows style kept")
        expect(c.general.turnOverKey, "both", "a missing field gets its default")
        expect(c.speech.rate, 0.5)
        expect(c.speech.voice, "x")
        expect(c.applications.leadBundles, ["com.apple.Safari"])
        expect(c.keyboard.speakTypedCharacters, Config().keyboard.speakTypedCharacters, "a missing section is the default")
    }
    test("settings: a field of the wrong type does not lose the others") {
        let json = """
        {"general": {"keyboardStyle": 7, "bosunKey": "caps"}, "speech": {"rate": "fast", "volume": 40}}
        """.data(using: .utf8)!
        guard let c = try? JSONDecoder().decode(Config.self, from: json) else { return Harness.fail("did not decode") }
        expect(c.general.keyboardStyle, "mac", "a wrong type falls back")
        expect(c.general.turnOverKey, "caps", "the field beside it survives")
        expect(c.speech.volume, 40)
        expect(c.speech.rate, Config().speech.rate)
    }
    test("right Option T: the time and date, unless the user gives it something else") {
        let rt = KeyboardGesture(keyCode: 17, modifiers: .option, characters: "t", timestamp: 0, isRepeat: false, flags: CGEventFlags(rawValue: 0x80000 | 0x40))
        let lt = KeyboardGesture(keyCode: 17, modifiers: .option, characters: "t", timestamp: 0, isRepeat: false, flags: CGEventFlags(rawValue: 0x80000 | 0x20))
        expect(UserGestures.target(for: rt), .script("dateTime"), "right Option T")
        expect(UserGestures.target(for: lt) == nil, true, "left Option T still types")
        let saved = config.keyboard.userGestures
        config.keyboard.userGestures["kb:rightoption+t"] = "none"
        expect(UserGestures.target(for: rt), .removed, "the user's own choice wins")
        config.keyboard.userGestures = saved
    }
    test("the code name: settings and plugins from before the rename still work") {
        let json = """
        {"general": {"bosunKey": "controlOption"}, "keyboard": {"userGestures": {"kb:bosun+shift+0": "script:bosunMenu"}}}
        """.data(using: .utf8)!
        guard let c = try? JSONDecoder().decode(Config.self, from: json) else { return Harness.fail("did not decode") }
        expect(c.general.turnOverKey, "controlOption", "the TurnOver key setting keeps its stored name")
        expect(c.keyboard.userGestures["kb:turnover+shift+0"], "script:turnOverMenu", "an old saved key is carried over")
        expect(normalizeGestureIdentifier("kb:bosun+shift+p"), "kb:turnover+shift+p", "an old plugin's key")
        let out = String(data: try JSONEncoder().encode(Config()), encoding: .utf8) ?? ""
        expect(out.contains("\"bosunKey\""), true, "saved under the name older builds read")
    }
    test("settings: a round trip keeps every field") {
        var c = Config()
        c.general.keyboardStyle = "windows"; c.speech.rate = 0.42; c.applications.leadBundles = ["a", "b"]
        c.documentFormatting.roleOrder = "after"; c.presentation.reportNotifications = false
        let data = try JSONEncoder().encode(c)
        let back = try JSONDecoder().decode(Config.self, from: data)
        expect(back.general.keyboardStyle, "windows")
        expect(back.speech.rate, 0.42)
        expect(back.applications.leadBundles, ["a", "b"])
        expect(back.documentFormatting.roleOrder, "after")
        expect(back.presentation.reportNotifications, false)
    }
    test("settings: the keyboard thread's snapshot follows the configuration") {
        let saved = config
        defer { config = saved; KeySettings.refresh() }
        config.general.keyboardStyle = "windows"; config.general.turnOverKey = "caps"
        KeySettings.refresh()
        check(KeySettings.current.windowsKeys, "windows keys")
        check(KeySettings.current.capsIsTurnOver, "caps is the TurnOver key")
        check(!KeySettings.current.controlOptionIsTurnOver, "control option is not")
    }

    test("folder migration: log collisions preserve both copies and allow a later retry") {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let old = base.appendingPathComponent("old", isDirectory: true)
        let new = base.appendingPathComponent("new", isDirectory: true)
        let oldLogs = old.appendingPathComponent("logs", isDirectory: true)
        let newLogs = new.appendingPathComponent("logs", isDirectory: true)
        let oldCollision = oldLogs.appendingPathComponent("same.log")
        let newCollision = newLogs.appendingPathComponent("same.log")
        let oldOnly = oldLogs.appendingPathComponent("old-only.log")
        let newOnly = newLogs.appendingPathComponent("old-only.log")
        do {
            try fm.createDirectory(at: oldLogs, withIntermediateDirectories: true)
            try fm.createDirectory(at: newLogs, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: oldCollision)
            try Data("current".utf8).write(to: newCollision)
            try Data("move".utf8).write(to: oldOnly)
            AppPaths.migrate(from: old, to: new)
            expect(try String(contentsOf: oldCollision, encoding: .utf8), "old")
            expect(try String(contentsOf: newCollision, encoding: .utf8), "current")
            expect(try String(contentsOf: newOnly, encoding: .utf8), "move")
            check(!fm.fileExists(atPath: oldOnly.path), "a successful move leaves just one copy")
            try fm.moveItem(at: newCollision, to: newLogs.appendingPathComponent("current.log"))
            AppPaths.migrate(from: old, to: new)
            expect(try String(contentsOf: newCollision, encoding: .utf8), "old")
            check(!fm.fileExists(atPath: old.path), "retiring an empty legacy folder completes the migration")
        } catch {
            Harness.fail("synthetic migration failed: \(error)")
        }
    }
    test("feedback: the log is redacted") {
        let log = """
        [1.0] IO say: the secret text
        [1.1] IO say [fr]: bonjour
        [1.2] IO braille shows (line): private line
        [1.3] IO event gainFocus: AXTextArea "My Document"
        [1.4] IO input kb:a
        [1.5] IO input kb:shift+b
        [1.6] IO input kb:turnover+t → vo_title
        [1.7] IO browse mode: page https://example.com/private/path?q=1 — resuming
        [1.8] typed word: hello
        [1.9] IO notification banner: Mail: from someone
        """
        let r = Feedback.redact(log)
        check(!r.contains("secret"), "spoken text gone")
        check(!r.contains("bonjour"), "spoken text in another language gone")
        check(!r.contains("private line"), "braille line gone")
        check(!r.contains("My Document"), "quoted names gone")
        check(r.contains("input kb:[a key]"), "typed keys gone: \(r)")
        check(r.contains("input [a command]") && !r.contains("kb:turnover+t") && !r.contains("vo_title"), "command activity is kept without the shortcut or assignment")
        check(!r.contains("private/path") && !r.contains("q=1"), "web paths gone")
        check(!r.contains("hello"), "typed words gone")
        check(!r.contains("from someone"), "banners gone")
        check(r.contains("event gainFocus: AXTextArea"), "events kept")
    }

    test("braille: what panning on to another line moves") {
        expect(Braille.panFollow(setting: "line", tether: "auto"), .caret, "the default: the caret goes to the line reached")
        expect(Braille.panFollow(setting: "window", tether: "focus"), .caret, "to the text shown: the caret too")
        expect(Braille.panFollow(setting: "off", tether: "auto"), .hold, "off: the caret stays, the line reached is held")
        expect(Braille.panFollow(setting: "line", tether: "review"), .review, "tethered to review: the review cursor only")
        expect(Braille.panFollow(setting: "off", tether: "review"), .review, "tethered to review, whatever the setting")
    }
    test("braille: short forms") {
        expect(Braille.brailleText(["Save", "button"]), "Save btn")
        expect(Braille.brailleText(["Wrap", "check box", "checked"]), "Wrap chk (x)")
        expect(Braille.brailleText(["News", "heading level 2"]), "News h2")
        expect(Braille.brailleText(["Folder", "level 3", "collapsed"]), "Folder lv 3 +")
        expect(Braille.brailleText(["Hello", "text"]), "Hello")
        expect(Braille.brailleText(["a", "b"], separator: ", "), "a, b")
    }

    test("braille: line breaks and placeholders are blank cells, offsets kept") {
        expect(Braille.displayed("one\ntwo"), "one two")
        expect(Braille.displayed("end\r\n"), "end  ")
        expect(Braille.displayed("a\u{2028}b\u{2029}c\u{FFFC}d\te"), "a b c d e")
        expect(Braille.displayed("šumniki čćž"), "šumniki čćž")
        let s = "x\u{2029}y"
        expect((Braille.displayed(s) as NSString).length, (s as NSString).length)
    }

    test("media: labels are tidied") {
        expect(MediaView.tidy("Show · Example Podcast"), "Show, Example Podcast")
    }
    test("media: a newer read merges into the shelves") {
        func item(_ label: String, _ ident: String = "") -> MediaView.Item { MediaView.Item(label: label, element: AXReplay.element(1), ident: ident) }
        let old = [MediaView.Shelf(title: "Top", items: [item("a"), item("b")]), MediaView.Shelf(title: "Next", items: [item("c")])]
        let new = [MediaView.Shelf(title: "Next", items: [item("c"), item("d")]), MediaView.Shelf(title: "Later", items: [item("e")])]
        let m = MediaView.merge(old, new)
        expect(m.map(\.title), ["Top", "Next", "Later"])
        expect(m[1].items.map(\.label), ["c", "d"], "the known shelf takes the new items")
    }

    test("languages: a character's script picks the voice") {
        let saved = config
        defer { config = saved }
        config.speech.autoLanguageSwitching = true; config.speech.voice = "com.apple.eloquence.en-GB.Reed"
        expect(Languages.forCharacter("م", marked: nil), "ar")
        expect(Languages.forCharacter("б", marked: nil), "ru")
        expect(Languages.forCharacter("a", marked: nil), nil, "a Latin letter keeps the main voice")
        expect(Languages.forCharacter("3", marked: nil), nil, "a digit keeps the main voice")
        expect(Languages.forCharacter("م", marked: "fa"), "fa", "the text's own marking wins for the same script")
        expect(Languages.forCharacter("م", marked: "en"), "ar", "a Latin marking on an Arabic letter is wrong")
        config.speech.autoLanguageSwitching = false
        expect(Languages.forCharacter("م", marked: nil), nil, "off means off")
    }
    test("languages: unmarked text in another script is recognised") {
        let saved = config
        defer { config = saved }
        config.speech.autoLanguageSwitching = true; config.speech.voice = "com.apple.eloquence.en-GB.Reed"
        expect(Languages.detectUnmarked("مرحبا بكم في هذا البرنامج الجديد"), "ar")
        expect(Languages.detectUnmarked("Hello there, this is English text"), nil)
    }
    test("languages: Arabic words between English words are cut out as their own runs (issue 224)") {
        let title = "قرآن الصباح... لبداية يوم رائع بصوت الشيخ محمود خليل الحصري | Morning Quran | Mahmoud Al-Hussary"
        let runs = Languages.scriptRuns(title)
        expect(runs.count, 2, "Arabic then English")
        expect(runs[0].script, "ar"); expect(runs[1].script, nil)
        expect(runs[0].text.hasSuffix("الحصري | "), true, "spaces and the bar stay with the Arabic")
        expect(runs.map { $0.text }.joined(), title, "nothing lost")
        let short = Languages.scriptRuns("I said من to عن and then ok")
        expect(short.map { $0.script }.map { $0 ?? "-" }, ["-", "ar", "-", "ar", "-"], "two-letter words")
        expect(Languages.scriptRuns("go في the").map { $0.script ?? "-" }, ["-", "ar", "-"])
        expect(Languages.scriptRuns("see لا now").map { $0.script ?? "-" }, ["-", "ar", "-"], "a two-letter word")
        expect(Languages.scriptRuns("Hello, 3 of 12.").count, 1, "Latin only is one run")
        expect(Languages.scriptRuns("12 مرحبا").map { $0.script ?? "-" }, ["ar"], "leading digits join the first run")
        expect(Languages.isMixedScript(title), true)
        expect(Languages.isMixedScript("مرحبا بكم"), false)
        expect(Languages.isMixedScript("Hello there"), false)
    }
    test("languages: a mixed title is split by language under an English voice (issue 224)") {
        let saved = config
        defer { config = saved }
        config.speech.autoLanguageSwitching = true; config.speech.voice = "com.apple.eloquence.en-GB.Reed"
        let title = "قرآن الصباح لبداية يوم | Morning Quran"
        expect(Languages.detectUnmarked(title), nil, "mixed text is not one language")
        let p = Languages.splitByLanguage(title)
        check(p.count == 2 && p[0].language?.hasPrefix("ar") == true && p[1].language == nil, "got \(p.map { "\($0.language ?? "main"): \($0.text)" })")
        let q = Languages.splitByLanguage("I said من to عن and then ok")
        check(q.count == 5 && q[0].language == nil && q[1].language?.hasPrefix("ar") == true && q[4].language == nil, "short words: \(q.count) pieces")
        let t = Languages.splitByLanguage("see لا now")
        check(t.count == 3 && t[1].language?.hasPrefix("ar") == true, "a two-letter word: \(t.count) pieces")
        expect(Languages.splitByLanguage("Plain English, with commas").count, 1)
    }
    test("formatting: colours in words") {
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
        expect(FormatField.name(ofColour: c(0, 0, 0)), "black")
        expect(FormatField.name(ofColour: c(1, 1, 1)), "white")
        expect(FormatField.name(ofColour: c(1, 0, 0)), "red")
        expect(FormatField.name(ofColour: c(0.4, 0, 0)), "dark red")
        expect(FormatField.name(ofColour: c(0, 0, 1)), "blue")
        expect(FormatField.name(ofColour: c(0.5, 0.5, 0.5)), "light grey")
    }
    test("Developer switch: each copy's other is the other, and only TurnOver's two identifiers are recorded") {
        expect(ActiveReader.other(than: ActiveReader.published), ActiveReader.developer)
        expect(ActiveReader.other(than: ActiveReader.developer), ActiveReader.published)
        expect(ActiveReader.published, "com.turnover.reader")
        expect(ActiveReader.developer, "com.turnover.reader.developer")
    }
    test("Help improve this app: the problem form is filled in with the app, the versions and the report") {
        guard let url = HelpImprove.formURL(.problem, name: "Example", report: "Front window: 12 items", versions: "TurnOver 2.0 (build 23)"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return Harness.fail("no address") }
        let q = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        expect(url.path, "/TurnOver-For-Mac/turnover/issues/new")
        expect(q["template"], "problem.yml"); expect(q["app"], "Example"); expect(q["versions"], "TurnOver 2.0 (build 23)")
        expect(q["report"]?.contains("Front window: 12 items"), true)
        expect(Set(q.keys), ["template", "title", "app", "versions", "report"])   // nothing else goes in the address
    }
    test("Help improve this app: START.md names the rules, the fence and a clean build") {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("help-improve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        guard let dir = try? HelpImprove.write(pid: 1, name: "Example", bundle: "com.example", report: "Front window: 1 items",
                                               base: base, versions: "TurnOver", brief: "https://example.invalid/AI-CONTRIBUTOR.md"),
              let start = try? String(contentsOf: dir.appendingPathComponent("START.md"), encoding: .utf8) else { return Harness.fail("no START.md") }
        for words in ["AGENTS.md", "MODULE-GUIDE.md", "./build.sh", "check-module-fence.py", "AI-CONTRIBUTOR.md", "never paste it anywhere public",
                      "Xcode", "turnoverformac.com", "Tell us what's wrong"] {
            expect(start.contains(words), true)
        }
    }
    test("Help improve this app: the building block form is filled in, and a long report is cut") {
        guard let url = HelpImprove.formURL(.buildingBlock, name: "Example", report: String(repeating: "x", count: 5000), versions: ""),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return Harness.fail("no address") }
        let q = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        expect(q["template"], "building-block.yml"); expect(q["app"], "Example")
        expect((q["tried"]?.count ?? 0) < 1700, true)
    }
    test("Help improve this app: app request form fills only the template, title and app fields") {
        let name = "Café & C++"
        for fromAppStore in [false, true] {
            guard let url = HelpImprove.appRequestFormURL(name: name, fromAppStore: fromAppStore),
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return Harness.fail("no app request form") }
            expect(url.host, "github.com")
            expect(url.path, "/TurnOver-For-Mac/turnover/issues/new")
            expect(Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") }), [
                "template": "request-an-app.yml",
                "title": "App request: \(name)",
                "app": fromAppStore ? "\(name) (from the App Store)" : name,
            ])
            check(url.absoluteString.contains("C%2B%2B"), "the form must receive both literal plus signs")
        }
    }
    test("VoiceOver export: the default voice, rate, volume, verbosity and typing echo are read; activities are ignored") {
        let plist: [String: Any] = ["ArchiveType": 1, "ArchiveVersionVO": 4, "export": [
            "allProfiles": [["profileInfo": ["profileName": "Safari"], "VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "wrong.voice", "rate": 0.9]]]],
            "default": ["VoiceOverDefaultVoiceSelections": ["en", ["_type": "Speech.VoiceSelection", "voiceId": "com.apple.speech.synthesis.voice.Alex", "rate": 0.65, "pitch": 0.5, "volume": 1.0]],
                        "SCRVerbosity_SCRVerbosityLevel": "SCRVerbosityLow", "SCRTypingEchoFeedback": "SCRTypingEchoWords"]]]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(getpid()).voprefs")
        try? (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let c = try? VoiceOverSettings.read(url) else { return Harness.fail("export not read") }
        expect(c.voiceId, "com.apple.speech.synthesis.voice.Alex"); expect(c.rate, 0.65); expect(c.volume, 1); expect(c.pitch, 0.5)
        expect(c.verbosity, "SCRVerbosityLow"); expect(c.typingEcho, "SCRTypingEchoWords"); expect(c.archiveVersion, 4)
        expect((try? VoiceOverSettings.read(FileManager.default.temporaryDirectory.appendingPathComponent("missing.voprefs"))) == nil, true)
    }
    func readVoiceOverDefault(_ settings: [String: Any]) throws -> VoiceOverSettings.Copied {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-\(UUID().uuidString).voprefs")
        let plist: [String: Any] = ["ArchiveVersionVO": 4, "export": ["default": settings]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try VoiceOverSettings.read(url)
    }
    let flatSpeech = "SCRCategories_SCRCategorySystemWide_SCRSpeechComponentSettings_"
    let flatLanguage = "SCRCategories_SCRCategorySystemWide_SCRSpeechLanguages_default_SCRSpeechComponentSettings_"
    test("VoiceOver export: flattened speech settings and percentages are read") {
        let c = try readVoiceOverDefault([
            flatSpeech + "SCRVoiceIdentifier": "test.default.voice",
            flatSpeech + "SCRRateAsPercent": 100.0,
            flatSpeech + "SCRPitchAsPercent": 40.0,
            flatSpeech + "SCRVolumeAsPercent": 65.0,
            "SCRCategories_SCRCategoryGuide_SCRSpeechComponentSettings_SCRVoiceIdentifier": "wrong.guide.voice",
            "SCRVerbosity_SCRVerbosityLevel": "SCRVerbosityMedium", "SCRTypingEchoFeedback": "SCRTypingEchoWords"
        ])
        expect(c.voiceId, "test.default.voice"); expect(c.rate, 1); expect(c.pitch, 0.4); expect(c.volume, 0.65)
        expect(c.verbosity, "SCRVerbosityMedium"); expect(c.typingEcho, "SCRTypingEchoWords"); expect(c.archiveVersion, 4)
    }
    test("VoiceOver export: enabled default-language overrides inherit absent speech fields") {
        let c = try readVoiceOverDefault([
            flatSpeech + "SCRVoiceIdentifier": "test.default.voice",
            flatSpeech + "SCRRateAsPercent": 100.0, flatSpeech + "SCRPitchAsPercent": 35.0,
            flatSpeech + "SCRVolumeAsPercent": 80.0,
            flatLanguage + "SCRVoiceUseCustomizedVoiceSettings": true,
            flatLanguage + "SCRRateAsPercent": 90.0
        ])
        expect(c.voiceId, "test.default.voice"); expect(c.rate, 0.9); expect(c.pitch, 0.35); expect(c.volume, 0.8)
    }
    test("VoiceOver export: disabled default-language overrides do not change speech") {
        let c = try readVoiceOverDefault([
            flatSpeech + "SCRVoiceIdentifier": "test.default.voice", flatSpeech + "SCRRateAsPercent": 75.0,
            flatLanguage + "SCRVoiceUseCustomizedVoiceSettings": false,
            flatLanguage + "SCRVoiceIdentifier": "wrong.inactive.voice", flatLanguage + "SCRRateAsPercent": 20.0
        ])
        expect(c.voiceId, "test.default.voice"); expect(c.rate, 0.75); expect(c.pitch, 0.5); expect(c.volume, 1)
    }
    test("VoiceOver export: structured voice selections retain precedence over flattened settings") {
        let c = try readVoiceOverDefault([
            "VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "test.structured.voice", "rate": 0.65]],
            flatSpeech + "SCRVoiceIdentifier": "wrong.flat.voice", flatSpeech + "SCRRateAsPercent": 100.0
        ])
        expect(c.voiceId, "test.structured.voice"); expect(c.rate, 0.65)
    }
    func readVoiceOverExport(_ export: [String: Any]) throws -> VoiceOverSettings.Copied {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-\(UUID().uuidString).voprefs")
        let plist: [String: Any] = ["ArchiveVersionOS": 270200, "ArchiveVersionVO": 4, "export": export]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try VoiceOverSettings.read(url)
    }
    test("VoiceOver export: macOS 27.2's voice under com.apple.SpeakSelection is read with the other settings (issue 221)") {
        // The reporter's export: the voice only under SpeakSelection; verbosity, typing echo and the rate percent
        // still under default, with no SCRVoiceIdentifier.
        let c = try readVoiceOverExport([
            "default": [flatLanguage + "SCRRateAsPercent": 70.0,
                        "SCRVerbosity_SCRVerbosityLevel": "SCRVerbosityLow", "SCRTypingEchoFeedback": "SCRTypingEchoWords"],
            "com.apple.SpeakSelection": ["VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "test.speakselection.voice", "rate": 0.7, "pitch": 0.45, "volume": 0.9]],
                                         "VoiceOverVoiceRotors": []]
        ])
        expect(c.voiceId, "test.speakselection.voice"); expect(c.rate, 0.7); expect(c.pitch, 0.45); expect(c.volume, 0.9)
        expect(c.verbosity, "SCRVerbosityLow"); expect(c.typingEcho, "SCRTypingEchoWords")
    }
    test("VoiceOver export: a voice under default keeps precedence over com.apple.SpeakSelection") {
        let c = try readVoiceOverExport([
            "default": ["VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "test.default.voice", "rate": 0.65]]],
            "com.apple.SpeakSelection": ["VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "wrong.speakselection.voice", "rate": 0.7]]]
        ])
        expect(c.voiceId, "test.default.voice"); expect(c.rate, 0.65)
    }
    test("VoiceOver export: an empty voice under SpeakSelection still falls back to flattened settings") {
        let c = try readVoiceOverExport([
            "default": [flatSpeech + "SCRVoiceIdentifier": "test.flat.voice", flatSpeech + "SCRRateAsPercent": 75.0],
            "com.apple.SpeakSelection": ["VoiceOverDefaultVoiceSelections": ["en", ["voiceId": ""]]]
        ])
        expect(c.voiceId, "test.flat.voice"); expect(c.rate, 0.75)
    }
    test("VoiceOver export: an empty structured voice falls back to flattened settings") {
        let c = try readVoiceOverDefault([
            "VoiceOverDefaultVoiceSelections": ["en", ["voiceId": "", "rate": 0.2]],
            flatSpeech + "SCRVoiceIdentifier": "test.flat.voice", flatSpeech + "SCRRateAsPercent": 75.0
        ])
        expect(c.voiceId, "test.flat.voice"); expect(c.rate, 0.75)
    }
    test("VoiceOver export: an empty structured voice without a fallback still fails") {
        do {
            _ = try readVoiceOverDefault(["VoiceOverDefaultVoiceSelections": ["en", ["voiceId": ""]]])
            Harness.fail("empty structured voice was accepted")
        } catch VoiceOverSettings.ReadError.noVoice { } catch { Harness.fail("unexpected error: \(error)") }
    }
    test("VoiceOver export: enabled default-language voice replaces the system voice") {
        let c = try readVoiceOverDefault([
            flatSpeech + "SCRVoiceIdentifier": "test.system.voice",
            flatLanguage + "SCRVoiceUseCustomizedVoiceSettings": true,
            flatLanguage + "SCRVoiceIdentifier": "test.language.voice"
        ])
        expect(c.voiceId, "test.language.voice"); expect(c.rate, 0.5); expect(c.pitch, 0.5); expect(c.volume, 1)
    }
    test("VoiceOver export: flattened percentages are bounded and non-finite values use defaults") {
        let c = try readVoiceOverDefault([
            flatSpeech + "SCRVoiceIdentifier": "test.default.voice",
            flatSpeech + "SCRRateAsPercent": 150.0,
            flatSpeech + "SCRPitchAsPercent": -10.0,
            flatSpeech + "SCRVolumeAsPercent": Double.nan
        ])
        expect(c.rate, 1); expect(c.pitch, 0); expect(c.volume, 1)
    }
    test("VoiceOver export: a flattened export without a usable voice still fails") {
        do {
            _ = try readVoiceOverDefault([flatSpeech + "SCRRateAsPercent": 70.0])
            Harness.fail("missing voice was accepted")
        } catch VoiceOverSettings.ReadError.noVoice { } catch { Harness.fail("unexpected error: \(error)") }
    }
    test("settings recovery: a damaged original is preserved before defaults replace it") {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("turnover-settings-recovery-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let location = dir.appendingPathComponent("settings.json")
        let previous = dir.appendingPathComponent("settings-previous.json")
        let blocked = dir.appendingPathComponent("blocked-backup.json")
        let damaged = Data("truncated settings".utf8)
        let older = Data(#"{"speech":{"rate":0.8}}"#.utf8)
        try older.write(to: previous)
        try damaged.write(to: location)
        try Data().write(to: blocked)
        do {
            try Config.write(Config(), to: location, recoveryURL: { blocked })
            Harness.fail("an unsuccessful backup allowed replacement")
        } catch {
            expect(try Data(contentsOf: location), damaged)
            expect(try Data(contentsOf: previous), older)
        }
        let initial = Config.load(from: location, initial: Config(), persists: true)
        let backups = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter {
            $0.lastPathComponent.hasPrefix("settings-broken-")
        }
        expect(backups.count, 1)
        if let backup = backups.first { expect(try Data(contentsOf: backup), damaged) }
        expect(try Data(contentsOf: previous), older)
        let relaunched = Config.load(from: location, initial: Config(), persists: true)
        expect(relaunched.speech.rate, initial.speech.rate)
        let unreadable = dir.appendingPathComponent("settings-directory.json")
        try fm.createDirectory(at: unreadable, withIntermediateDirectories: false)
        _ = Config.load(from: unreadable, initial: Config(), persists: true)
        let resourceValues = try unreadable.resourceValues(forKeys: [.isDirectoryKey])
        check(resourceValues.isDirectory == true, "an unreadable original is left in place")
    }
    test("VoiceOver copy undo: profile matching, full restoration, and retry after a failed save") {
        let original = config, oldPlayer = Speech.player, oldPersists = Config.persists
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-copy-undo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            config = original; Speech.player = oldPlayer; Config.persists = oldPersists
            try? FileManager.default.removeItem(at: dir)
        }
        Speech.player = nil; Config.persists = false
        config = Config()
        config.speech.symbolLevel = .some
        config.documentFormatting.links = .off
        config.keyboard.optionCommander = false
        config.keyboard.numpadCommander = false
        let before = config
        var copied = try readVoiceOverDefault([flatSpeech + "SCRVoiceIdentifier": "test.unavailable.voice"])
        copied.punctuation = "most"; copied.links = "Sound"; copied.textAttributes = "Speak"
        copied.keyboardCommander = true; copied.numpadCommander = true; copied.commanderKeys = [(key: "m", command: "test.command")]
        let url = dir.appendingPathComponent("before.json")
        _ = VoiceOverSettings.apply(copied, undoSnapshot: url)
        expect(config.speech.symbolLevel, .most)
        expect(config.documentFormatting.links, .tone)
        check(config.keyboard.optionCommander && config.keyboard.numpadCommander, "both commanders imported")
        check(config.keyboard.userGestures["kb:rightoption+m"] != nil, "custom assignment imported")
        config.keyboard.userGestures["kb:rightoption+z"] = "private test value"
        let changed = config
        let saved = try Data(contentsOf: url)
        _ = VoiceOverSettings.undo(at: url, profile: "Another profile") { _ in
            Harness.fail("a different profile attempted to save"); return false
        }
        _ = VoiceOverSettings.undo(at: url, profile: nil) { _ in false }
        expect(config.speech.symbolLevel, changed.speech.symbolLevel)
        expect(try Data(contentsOf: url), saved, "retry data survives a rejected save")
        _ = VoiceOverSettings.undo(at: url, profile: nil) { _ in true }
        expect(config.speech.symbolLevel, before.speech.symbolLevel)
        expect(config.documentFormatting.links, before.documentFormatting.links)
        expect(config.documentFormatting.reportFontAttributes, before.documentFormatting.reportFontAttributes)
        expect(config.keyboard.optionCommander, before.keyboard.optionCommander)
        expect(config.keyboard.numpadCommander, before.keyboard.numpadCommander)
        expect(config.keyboard.userGestures["kb:rightoption+m"], nil)
        expect(config.keyboard.userGestures["kb:rightoption+z"], "private test value")
        expect(try JSONDecoder().decode([VoiceOverSettings.CopyUndo].self, from: Data(contentsOf: url)).count, 0)
    }
    test("VoiceOver export: copied settings apply before a speech player is initialised") {
        let saved = config
        let savedPlayer = Speech.player
        let savedPersists = Config.persists
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-apply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let snapshot = folder.appendingPathComponent("before.json")
        defer {
            config = saved; Speech.player = savedPlayer; Config.persists = savedPersists
            try? FileManager.default.removeItem(at: folder)
        }
        Config.persists = false
        Speech.player = nil
        var c = try readVoiceOverDefault([flatSpeech + "SCRVoiceIdentifier": "test.unavailable.voice"])
        c.rate = 0.9; c.pitch = 0.4; c.volume = 0.65
        c.verbosity = "SCRVerbosityMedium"; c.typingEcho = "SCRTypingEchoWords"
        _ = VoiceOverSettings.apply(c, undoSnapshot: snapshot)
        guard let data = try? Data(contentsOf: snapshot) else { return Harness.fail("Undo snapshot was not written to the temporary path") }
        let history = try JSONDecoder().decode([VoiceOverSettings.CopyUndo].self, from: data)
        let before = try history.first?.restoring(config)
        expect(before?.speech.rate, saved.speech.rate); expect(before?.speech.voice, saved.speech.voice)
        expect(config.speech.rate, 0.9); expect(config.speech.pitch, 0.4); expect(config.speech.volume, 65)
        expect(config.presentation.speakHints, false); expect(config.presentation.reportObjectDescriptions, true)
        expect(config.keyboard.speakTypedCharacters, .off); expect(config.keyboard.speakTypedWords, .editControls)
        expect(config.speech.voice, saved.speech.voice, "an unavailable voice does not replace the current one")
        c.rate = 0.7
        _ = VoiceOverSettings.apply(c, undoSnapshot: snapshot)
        expect(try Data(contentsOf: snapshot), data, "a later copy must not replace the original Undo snapshot")

        let siri = try readVoiceOverDefault([flatSpeech + "SCRVoiceIdentifier": "com.apple.speech.synthesis.voice.gryphon.test"])
        let alex = "com.apple.speech.synthesis.voice.Alex"
        config.speech.voice = alex
        _ = VoiceOverSettings.apply(siri, undoSnapshot: snapshot)
        expect(config.speech.voice, alex, "an unavailable imported Siri voice leaves the speaking voice alone")
        check(config.speech.showsSiriVoiceMenu(activeVoice: alex), "a Siri import exposes the menu")
        var restored = try JSONDecoder().decode(Config.Speech.self, from: JSONEncoder().encode(config.speech))
        check(restored.showsSiriVoiceMenu(activeVoice: alex), "the unresolved import survives a restart")
        restored.rememberSiri("siri:en-GB:com.apple.siri.natural.en-GB-C")
        check(!restored.showsSiriVoiceMenu(activeVoice: alex), "a manual Siri choice resolves the import while Alex continues to speak")
        _ = VoiceOverSettings.apply(c, undoSnapshot: snapshot)
        check(!config.speech.showsSiriVoiceMenu(activeVoice: alex), "a later non-Siri import clears the prompt")
    }
    // A tester's Keyboard Commander, from VoiceOver 4's settings on macOS 26 (25 Nov 2026): the keys and the apps
    // they open, nothing else. "M" (004d) and "m" (006d) are different keys, as are "D" and "d", "S" and "s".
    let commanderFixture: [String: String] = [
        "002d": "/Applications/Audio Hijack.app", "0030": "/Applications/Sibelius.app", "0031": "/Applications/Microsoft Teams.app",
        "0033": "/Applications/ttaccessible.app", "0034": "/Applications/TeamViewer.app", "0036": "/Applications/iReal Pro.app",
        "0037": "/Applications/Loopback.app", "0038": "/Applications/Amadeus Pro.app", "0039": "/Applications/SoundSource.app",
        "003d": "/Applications/MuseScore 4.app", "0044": "/Applications/djay Pro.app", "004d": "/Applications/Mona.app",
        "0052": "/Applications/Remote Incident Manager.app", "0054": "/Applications/Transmit.app", "0055": "/Applications/UlyssesMac.app",
        "0056": "/Applications/VLC.app", "0063": "/Applications/Claude.app", "0064": "/Applications/Dropbox.app",
        "0065": "/System/Applications/Messages.app", "0066": "/System/Applications/FaceTime.app", "006b": "/Applications/Skype.app",
        "006c": "/Applications/Logic Pro.app", "006d": "/System/Applications/Mail.app", "006e": "/Applications/Microsoft Word.app",
        "0070": "/Applications/Pages.app", "0071": "/System/Applications/System Settings.app", "0072": "/Applications/REAPER.app",
        "0073": "/Applications/Google Chrome.app", "0076": "/System/Applications/Utilities/VoiceOver Utility.app",
        "0077": "/Applications/Sessionwire Studio (beta).app", "007a": "/Applications/zoom.us.app",
    ]
    func commanderExport() throws -> VoiceOverSettings.Copied {
        var d: [String: Any] = [flatSpeech + "SCRVoiceIdentifier": "test.default.voice", "SCRCKeyboardCommanderEnabled": true]
        for (code, path) in commanderFixture { d["custom.keyboard-commander.SCRKeyboardCommander_" + code] = "SCRWorkspace.customOpenApplication:" + path }
        d["custom.keyboard-commander.SCRKeyboardCommander_0053"] = "SCRWorkspace.muteSpeechToggle"
        d["custom.keyboard-commander.SCRKeyboardCommander_0078"] = "SCRWorkspace.doNothing"
        return try readVoiceOverDefault(d)
    }
    test("VoiceOver export: Commander keys keep upper and lower case apart, as right Option Shift and right Option") {
        let c = try commanderExport()
        let keys = Dictionary(c.commanderKeys.map { ($0.key, $0.command) }, uniquingKeysWith: { a, _ in a })
        expect(c.commanderKeys.count, 33, "every Commander key read")
        expect(keys.count, 33, "no two keys collide")
        expect(keys["shift+m"], "SCRWorkspace.customOpenApplication:/Applications/Mona.app", "M is right Option Shift M")
        expect(keys["m"], "SCRWorkspace.customOpenApplication:/System/Applications/Mail.app", "m is right Option M")
        expect(keys["shift+d"], "SCRWorkspace.customOpenApplication:/Applications/djay Pro.app")
        expect(keys["d"], "SCRWorkspace.customOpenApplication:/Applications/Dropbox.app")
        expect(keys["shift+s"], "SCRWorkspace.muteSpeechToggle"); expect(keys["s"], "SCRWorkspace.customOpenApplication:/Applications/Google Chrome.app")
        expect(keys["-"], "SCRWorkspace.customOpenApplication:/Applications/Audio Hijack.app", "a symbol key by TurnOver's name")
        expect(keys["0"], "SCRWorkspace.customOpenApplication:/Applications/Sibelius.app", "a digit")
        expect(keys["="], "SCRWorkspace.customOpenApplication:/Applications/MuseScore 4.app")
        expect(VoiceOverCommands.commanderKey("!"), "shift+1", "a shifted symbol is Shift with its key")
        expect(VoiceOverCommands.commanderKey("?"), "shift+/")
        expect(VoiceOverCommands.commanderKey("é") == nil, true, "a key TurnOver can't name is left out")
    }
    test("VoiceOver export: a Commander key TurnOver can't name is counted, and the summary says so") {
        let saved = config
        let savedPlayer = Speech.player
        let savedPersists = Config.persists
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-commander-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            config = saved; Speech.player = savedPlayer; Config.persists = savedPersists
            try? FileManager.default.removeItem(at: folder)
        }
        Config.persists = false
        Speech.player = nil
        // A Cyrillic ж (0436) and я (044f) beside a key TurnOver names (m).
        let c = try readVoiceOverDefault([flatSpeech + "SCRVoiceIdentifier": "test.default.voice",
            "custom.keyboard-commander.SCRKeyboardCommander_0436": "SCRWorkspace.customOpenApplication:/System/Applications/Mail.app",
            "custom.keyboard-commander.SCRKeyboardCommander_044f": "SCRWorkspace.customOpenApplication:/System/Applications/Notes.app",
            "custom.keyboard-commander.SCRKeyboardCommander_006d": "SCRWorkspace.customOpenApplication:/System/Applications/Mail.app"])
        expect(c.commanderKeys.count, 1, "the key with a name is copied")
        expect(c.uncopiedCommanderKeys, 2, "the two without one are counted")
        let said = VoiceOverSettings.apply(c, undoSnapshot: folder.appendingPathComponent("before.json"))
        check(said.contains("2 Keyboard Commander keys not copied"), "the summary says how many were left out: \(said)")
        var one = c; one.uncopiedCommanderKeys = 1
        check(VoiceOverSettings.apply(one, undoSnapshot: folder.appendingPathComponent("before.json")).contains("1 Keyboard Commander key not copied"), "one, in the singular")
    }
    test("VoiceOver export: a Commander key opens only an application") {
        check(UserGestures.isApplication(atPath: "/System/Applications/Calculator.app"), "an app")
        check(!UserGestures.isApplication(atPath: "/System/Applications"), "a folder")
        check(!UserGestures.isApplication(atPath: "/etc/hosts"), "a file")
        check(!UserGestures.isApplication(atPath: "/Applications/No Such App \(UUID().uuidString).app"), "nothing there")
    }
    test("VoiceOver export: an upper case key an earlier copy put on the lower case key is taken off it") {
        let saved = config
        let savedPlayer = Speech.player
        let savedPersists = Config.persists
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-commander-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            config = saved; Speech.player = savedPlayer; Config.persists = savedPersists
            try? FileManager.default.removeItem(at: folder)
        }
        Config.persists = false
        Speech.player = nil
        // An earlier copy: Mona ("M") saved on right Option M as a VoiceOver command, Mute speech ("S") saved on S as
        // TurnOver's command, and Do Nothing ("X") on X. Q is the person's own key, not from a copy.
        config.keyboard.userGestures["kb:rightoption+m"] = "vo:SCRWorkspace.customOpenApplication:/Applications/Mona.app"
        config.keyboard.userGestures["kb:rightoption+s"] = "script:voiceOverMuteSpeech"
        config.keyboard.userGestures["kb:rightoption+x"] = "vo:SCRWorkspace.doNothing"
        config.keyboard.userGestures["kb:rightoption+q"] = "script:dateTime"
        var c = try readVoiceOverDefault([flatSpeech + "SCRVoiceIdentifier": "test.default.voice"])
        c.commanderKeys = [("shift+m", "SCRWorkspace.customOpenApplication:/Applications/Mona.app"), ("shift+s", "SCRWorkspace.muteSpeechToggle"),
                           ("shift+x", "SCRWorkspace.doNothing"), ("shift+q", "SCRWorkspace.customOpenApplication:/Applications/Mona.app")]
        _ = VoiceOverSettings.apply(c, undoSnapshot: folder.appendingPathComponent("before.json"))
        let g = config.keyboard.userGestures
        expect(g["kb:rightoption+shift+m"], "apppath:/Applications/Mona.app", "Shift M opens Mona")
        check(g["kb:rightoption+m"] == nil, "right Option M no longer opens Mona too")
        check(g["kb:rightoption+s"] == nil, "a key the earlier copy saved in TurnOver's own words is taken away as well")
        check(g["kb:rightoption+x"] == nil, "an upper case Do Nothing from an earlier copy too")
        expect(g["kb:rightoption+q"], "script:dateTime", "a key of the person's own on the lower case key stays")
        expect(VoiceOverSettings.earlierCopyKey(forShifted: "shift+m", in: ["shift+m", "m"]), nil, "the export has its own m: it is copied, nothing to take away")
        expect(VoiceOverSettings.earlierCopyKey(forShifted: "shift+1", in: ["shift+1"]), nil, "a shifted symbol: earlier copies kept it under the symbol")
        expect(VoiceOverSettings.earlierCopyKey(forShifted: "m", in: ["m"]), nil, "a lower case key")
    }
    test("VoiceOver export: Commander commands become apps, TurnOver commands, or nothing") {
        expect(VoiceOverCommands.target(for: "SCRWorkspace.customOpenApplication:/Applications/Mona.app"), .appPath("/Applications/Mona.app"), "an app by its path")
        expect(VoiceOverCommands.target(for: "SCRWorkspace.muteSpeechToggle"), .script("voiceOverMuteSpeech"), "mute speech, TurnOver's own")
        expect(VoiceOverCommands.target(for: "SCRWorkspace.customRunShortcut:ABC"), .shortcut("ABC"), "a Shortcut as before")
        expect(VoiceOverCommands.target(for: "SCRWorkspace.customOpenScript:/tmp/a.scpt"), .file("/tmp/a.scpt"), "a script as before")
    }
    test("VoiceOver export: Commander keys copy into right Option keys, apps open by path, Do Nothing copies nothing") {
        let saved = config
        let savedPlayer = Speech.player
        let savedPersists = Config.persists
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-commander-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            config = saved; Speech.player = savedPlayer; Config.persists = savedPersists
            try? FileManager.default.removeItem(at: folder)
        }
        Config.persists = false
        Speech.player = nil
        // From an earlier copy: Mona and Mail both on "m", Do Nothing copied as a command; and a key of the person's own.
        config.keyboard.userGestures["kb:rightoption+m"] = "vo:SCRWorkspace.customOpenApplication:/Applications/Mona.app"
        config.keyboard.userGestures["kb:rightoption+x"] = "vo:SCRWorkspace.doNothing"
        config.keyboard.userGestures["kb:rightoption+shift+x"] = "script:dateTime"
        var c = try commanderExport()
        c.commanderKeys.append(("shift+x", "SCRWorkspace.doNothing"))
        let said = VoiceOverSettings.apply(c, undoSnapshot: folder.appendingPathComponent("before.json"))
        let g = config.keyboard.userGestures
        expect(g["kb:rightoption+shift+m"], "apppath:/Applications/Mona.app")
        expect(g["kb:rightoption+m"], "apppath:/System/Applications/Mail.app", "the earlier copy's Mona on m is replaced by Mail")
        expect(g["kb:rightoption+shift+s"], "script:voiceOverMuteSpeech")
        expect(g["kb:rightoption+-"], "apppath:/Applications/Audio Hijack.app")
        expect(g["kb:rightoption+x"] == nil, true, "a Do Nothing from an earlier copy is taken away")
        expect(g["kb:rightoption+shift+x"], "script:dateTime", "Do Nothing doesn't replace a key of the person's own")
        check(said.contains("M, ") && said.contains("shift M"), "both M keys said: \(said)")
        // The stored keys answer as pressed.
        let rightM = KeyboardGesture(keyCode: 46, modifiers: .option, characters: "", timestamp: 0, isRepeat: false, flags: CGEventFlags(rawValue: 0x80000 | 0x40))
        let rightShiftM = KeyboardGesture(keyCode: 46, modifiers: [.option, .shift], characters: "", timestamp: 0, isRepeat: false,
                                          flags: CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue | 0x40 | 0x4))
        expect(UserGestures.target(for: rightM), .appPath("/System/Applications/Mail.app"))
        expect(UserGestures.target(for: rightShiftM), .appPath("/Applications/Mona.app"))
        guard case .script(let s)? = UserGestures.lookup(rightShiftM) else { return Harness.fail("right Option Shift M runs nothing") }
        expect(s.name, "user_openApp")
        expect(UserGestures.describe(.appPath("/Applications/No Such App 0.app")), "opens No Such App 0", "an app not on this Mac, named from its path")
    }
    test("own keys: a VoiceOver command copied before TurnOver answered it works without copying again") {
        let saved = config.keyboard.userGestures
        defer { config.keyboard.userGestures = saved }
        let rightK = KeyboardGesture(keyCode: 40, modifiers: .option, characters: "", timestamp: 0, isRepeat: false, flags: CGEventFlags(rawValue: 0x80000 | 0x40))
        config.keyboard.userGestures["kb:rightoption+k"] = "vo:SCRWorkspace.customOpenApplication:/Applications/Skype.app"
        guard case .script(let s)? = UserGestures.lookup(rightK) else { return Harness.fail("an app copied as a VoiceOver command runs nothing") }
        expect(s.name, "user_openApp")
        config.keyboard.userGestures["kb:rightoption+k"] = "vo:SCRWorkspace.doNothing"
        expect(UserGestures.lookup(rightK) == nil, true, "Do Nothing: the key is as if it had none")
    }
    test("recipes: the built-in recipes load and describe the apps as the code did") {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        Recipes.load(builtIn: repo.appendingPathComponent("Resources/recipes"), plugins: [])
        expect(Recipes.problems.count, 0, "problems: \(Recipes.problems)")
        expect(Recipes.bundles(kind: "chat"), ["com.apple.MobileSMS", "com.hnc.Discord", "net.whatsapp.WhatsApp"])
        expect(Recipes.bundles(kind: "media"), ["com.apple.Music", "com.apple.TV", "com.apple.podcasts"])
        guard let w = Recipes.recipe(for: "net.whatsapp.WhatsApp")?.view.chat, let m = Recipes.recipe(for: "com.apple.MobileSMS")?.view.chat else { return Harness.fail("recipes missing") }
        let spec = ChatView.Spec(w)
        expect(spec.composerID, "ChatBar_ComposerTextView"); expect(spec.saysSent, true); expect(spec.resultsPrefix, "ChatListSearchView_")
        // Messages and WhatsApp find their parts by identifier, as before; only Discord's recipe matches by label.
        expect(spec.partMatch.isEmpty, true); expect(ChatView.Spec(m).partMatch.isEmpty, true)
        if let d = Recipes.recipe(for: "com.hnc.Discord")?.view.chat {
            expect(Set(ChatView.Spec(d).partMatch.keys), ["discord.channels", "discord.messages", "discord.box", "discord.title"])
        } else { Harness.fail("Discord's recipe missing") }
        var f = AXFixture(app: "T", bundle: "t", recorded: "", root: 0, application: nil, focus: nil, nodes: [])
        f.nodes = [
            .init(id: 0, attrs: ["AXRole": .string("AXButton")]),                                                        // a WhatsApp chat row
            .init(id: 1, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("Something")]),                 // a button with a name: not a chat
            .init(id: 2, attrs: ["AXRole": .string("AXGroup"), "AXIdentifier": .string("ChatListSearchView_ContactResult")]),
            .init(id: 3, attrs: ["AXRole": .string("AXStaticText")]),                                                    // a Messages conversation, a WhatsApp message
            .init(id: 4, attrs: ["AXRole": .string("AXHeading")]),
            .init(id: 5, attrs: ["AXRole": .string("AXImage")]),
        ]
        AXReplay.load(f); defer { AXReplay.unload() }
        check(spec.isConversation(AXReplay.element(0)), "a nameless button is a WhatsApp chat")
        check(!spec.isConversation(AXReplay.element(1)), "a named button is not")
        check(spec.isConversation(AXReplay.element(2)), "a search result is")
        check(spec.isMessage(AXReplay.element(3)) && spec.isMessage(AXReplay.element(4)) && !spec.isMessage(AXReplay.element(5)), "WhatsApp messages: text and headings")
        let ms = ChatView.Spec(m)
        check(ms.isConversation(AXReplay.element(3)) && !ms.isConversation(AXReplay.element(0)), "Messages conversations are static texts")
        check(ms.isMessage(AXReplay.element(5)), "Messages: anything in the transcript is a message")
    }
    test("recipe modules: removing a Mail override restores the built-in module") {
        BuiltInModules.register()
        let registry = AppModuleHandler.shared
        let bundleID = "com.apple.mail"
        let previous = registry.moduleType(for: bundleID)
        defer { Recipes.load(plugins: ProfileStore.shared.livePlugins) }
        registry.replaceRecipeModules([bundleID: AppModule.self])
        check(registry.moduleType(for: bundleID) == AppModule.self, "recipe is preferred")
        registry.replaceRecipeModules([:])
        check(registry.moduleType(for: bundleID) == MailAppModule.self, "Mail's built-in mapping survives")
        check(previous != nil, "Mail started with a registered module")
    }
    test("chat: a group conversation's repeated sender rows keep their place") {
        // Messages in a group (25 Nov 2026): a row with only the sender's name above each run of their messages.
        let rows = ["", "Sam", "Sam, hello, 5:17 PM", "Alex", "Alex, hi, 5:18 PM", "Sam", "Sam, later, 5:19 PM", "", "Your iMessage, ok, 5:20 PM"]
        expect(ChatView.nearest("Sam", in: rows, near: 5), 5, "the later Sam row stays where it is, not back at the first")
        expect(ChatView.nearest("Sam", in: rows, near: 1), 1)
        expect(ChatView.nearest("Sam", in: rows, near: 6), 5, "a message arrived below: still the nearer one")
        expect(ChatView.nearest("", in: rows, near: 8), 7)
        expect(ChatView.nearest("Alex", in: rows, near: 0), 3, "words said once: wherever they are")
        expect(ChatView.nearest("gone", in: rows, near: 2), nil)
    }
    test("chat: a group conversation's row is found by its element first, and by its words near its place when the app made new ones") {
        // The same rows twice: ids 10-15 as first read, 20-25 as the app made them again (Messages makes new
        // elements when the list changes). Sender rows "Sam" at 0 and 3.
        let words = ["Sam", "Sam, hello, 5:17 PM", "Alex", "Sam", "Sam, later, 5:19 PM", "Your iMessage, ok, 5:20 PM"]
        var f = AXFixture(app: "Messages", bundle: "com.apple.MobileSMS", recorded: "", root: 0, application: nil, focus: nil, nodes: [])
        for (i, w) in words.enumerated() {
            f.nodes.append(.init(id: 10 + i, attrs: ["AXRole": .string("AXStaticText"), "AXDescription": .string(w)]))
            f.nodes.append(.init(id: 20 + i, attrs: ["AXRole": .string("AXStaticText"), "AXDescription": .string(w)]))
        }
        AXReplay.load(f); defer { AXReplay.unload() }
        let first = (10..<16).map { AXReplay.element($0) }, remade = (20..<26).map { AXReplay.element($0) }
        expect(ChatView.words(first[3]), "Sam", "the fixture's words are read")
        // The app kept its elements: the same element wins, wherever the index says it was.
        expect(ChatView.place(of: first[3], words: "Sam", in: first, near: 0), 3, "the second Sam row by its element, not the first Sam")
        // The app made new ones: no element compares equal, so the Sam nearest the old place.
        check(!remade.contains { CFEqual($0, first[3]) }, "the new elements are not the old ones")
        expect(ChatView.place(of: first[3], words: "Sam", in: remade, near: 3), 3, "the later Sam row stays put")
        expect(ChatView.place(of: first[0], words: "Sam", in: remade, near: 0), 0, "and the first one too")
        // A message arrived above while on the later Sam (older rows loaded): the nearest Sam to where the row moved.
        let loaded = [AXReplay.element(21), AXReplay.element(22)] + remade
        expect(ChatView.place(of: first[3], words: "Sam", in: loaded, near: 5), 5, "two rows came in above: the Sam two further down")
        expect(ChatView.place(of: nil, words: "gone", in: remade, near: 2), nil, "words that are not there")
    }
    test("recipes: a broken built-in file is reported by name, the rest load") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-recipe-test-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "{\"bundle\": \"x.one\", \"name\": \"One\", \"view\": {\"kind\": \"chat\", \"chat\": {\"conversations\": \"a\", \"transcript\": \"b\", \"composer\": \"c\", \"title\": \"d\", \"message\": {}, \"conversation\": {}}}}".write(to: dir.appendingPathComponent("x.one.json"), atomically: true, encoding: .utf8)
        try "{\"bundle\": \"x.two\", \"name\": \"Two\", \"view\": {\"kind\": \"chat\"}}".write(to: dir.appendingPathComponent("x.two.json"), atomically: true, encoding: .utf8)
        try "{\"bundle\": \"x.three\", \"name\": \"Three\", \"view\": {\"kind\": \"spreadsheet\"}}".write(to: dir.appendingPathComponent("x.three.json"), atomically: true, encoding: .utf8)
        try "not json".write(to: dir.appendingPathComponent("x.four.json"), atomically: true, encoding: .utf8)
        Recipes.load(builtIn: dir, plugins: [])
        expect(Recipes.bundles(kind: "chat"), ["x.one"])
        expect(Recipes.problems.map(\.file).sorted(), ["x.four.json", "x.three.json", "x.two.json"])
        check(Recipes.problems.contains { $0.file == "x.two.json" && $0.reason.contains("chat") }, "the missing section is named: \(Recipes.problems)")
        check(Recipes.problems.contains { $0.file == "x.three.json" && $0.reason.contains("spreadsheet") }, "the unknown kind is named: \(Recipes.problems)")
    }
    test("recipes: a plugin's view takes over the app, and its warnings are in words") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-plugins-test-\(getpid())")
        let plugin = dir.appendingPathComponent("my-chat")
        try? FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "{\"id\": \"my-chat\", \"name\": \"My chat\", \"version\": \"0.1\", \"apps\": [\"net.whatsapp.WhatsApp\"]}".write(to: plugin.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "{\"keys\": [{\"key\": \"turnover+shift+q\", \"description\": \"Quit\", \"action\": \"keys\", \"keys\": \"command+q\"}, {\"key\": \"turnover+shift+r\", \"description\": \"Read\", \"action\": \"read\", \"target\": {\"role\": \"button\"}}], \"view\": {\"kind\": \"chat\", \"chat\": {\"conversations\": \"a\", \"transcript\": \"b\", \"composer\": \"c\", \"title\": \"d\", \"message\": {}, \"conversation\": {}}}}".write(to: plugin.appendingPathComponent("profile.json"), atomically: true, encoding: .utf8)
        let loaded = ProfileStore.load(folder: plugin)
        expect(loaded.error, nil); expect(loaded.recipes.map(\.bundle), ["net.whatsapp.WhatsApp"])
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        Recipes.load(builtIn: repo.appendingPathComponent("Resources/recipes"), plugins: [loaded])
        expect(Recipes.recipe(for: "net.whatsapp.WhatsApp")?.name, "My chat", "the plugin's view wins over the built-in recipe")
        expect(Recipes.recipe(for: "com.apple.MobileSMS")?.name, "Messages", "the others stay")
        let w = PluginChecker.warnings(for: loaded)
        expect(w.lines.count, 2, "the apps it claims, then the key that sends keys: \(w.lines)")
        check(w.lines.first?.hasPrefix("it works in") == true, "the apps first: \(w.lines)")
        check(w.lines.last?.contains("command q") == true, "in words: \(w.lines)")
        check(w.needsConfirmation, "quitting needs a confirmation")
        // A view of a shape TurnOver has no view for is refused, by name.
        try "{\"view\": {\"kind\": \"spreadsheet\"}}".write(to: plugin.appendingPathComponent("profile.json"), atomically: true, encoding: .utf8)
        check(ProfileStore.load(folder: plugin).error?.contains("spreadsheet") == true, "refused: \(ProfileStore.load(folder: plugin).error ?? "no error")")
        Recipes.load(builtIn: repo.appendingPathComponent("Resources/recipes"), plugins: [])
    }
    test("recipes: the panes shape validates and loads (Notes)") {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        Recipes.load(builtIn: repo.appendingPathComponent("Resources/recipes"), plugins: [])
        expect(Recipes.bundles(kind: "panes"), ["com.apple.Notes"])
        expect(Recipes.recipe(for: "com.apple.Notes")?.view.panes?.parts.map(\.name), ["Folders", "Notes list", "Note"])
        var v = RecipeView(kind: "panes", chat: nil, panes: RecipeView.Panes(parts: []))
        check((try? v.validate()) == nil, "no parts is refused")
        v.panes = RecipeView.Panes(parts: [.init(name: "A", match: ElementMatch(), hint: nil)])
        check((try? v.validate()) != nil, "one part is enough")
        // A panes view against a made-up window: the parts are found by their matches.
        var f = AXFixture(app: "T", bundle: "t", recorded: "", root: 0, application: 9, focus: 2, nodes: [])
        f.nodes = [
            .init(id: 0, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([1, 2, 3]), "AXParent": .element(9)]),
            .init(id: 1, attrs: ["AXRole": .string("AXOutline"), "AXDescription": .string("Folders"), "AXParent": .element(0), "AXRows": .elements([])]),
            .init(id: 2, attrs: ["AXRole": .string("AXTable"), "AXIdentifier": .string("ICMNoteListTableView_asList[x]"), "AXParent": .element(0)]),
            .init(id: 3, attrs: ["AXRole": .string("AXTextArea"), "AXIdentifier": .string("Note[id=1]"), "AXParent": .element(0), "AXValue": .string("hi")]),
            .init(id: 9, attrs: ["AXRole": .string("AXApplication"), "AXWindows": .elements([0]), "AXFocusedWindow": .element(0), "AXFocusedUIElement": .element(2)]),
        ]
        AXReplay.load(f); defer { AXReplay.unload() }
        let view = PanesView(pid: 900_009, panes: Recipes.recipe(for: "com.apple.Notes")!.view.panes!)
        // A part is never looked for inside a list's rows (Notes' 800 rows held the main thread for seconds).
        f.nodes[2].attrs["AXChildren"] = .elements([10])
        f.nodes.append(.init(id: 10, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(2), "AXChildren": .elements([11])]))
        f.nodes.append(.init(id: 11, attrs: ["AXRole": .string("AXTextArea"), "AXIdentifier": .string("Note[inside a row]"), "AXParent": .element(10)]))
        AXReplay.load(f)
        expect(view.element(of: 0).flatMap(AXReplay.id(of:)), 1, "Folders found")
        expect(view.element(of: 1).flatMap(AXReplay.id(of:)), 2, "the notes list found")
        expect(view.element(of: 2).flatMap(AXReplay.id(of:)), 3, "the note found, not the one inside a row")
        API.setFocusObject(ObjectFactory.make(AXReplay.element(2)), ancestors: [])
        expect(view.currentIndex(), 1, "the focus is in the notes list")
        API.setFocusObject(nil, ancestors: [])
    }
    test("web buffer: lines wrap at spaces, never past the length, and cover the text") {
        let t = "TurnOver - The Mac screenreader for when voiceover isn't quite up to it... Call for closed beta" as NSString
        let pieces = WebBuffer.wrapPieces(t, maxLen: 24)
        expect(pieces.first?.0, 0); expect(pieces.last?.1, t.length)
        for (i, p) in pieces.enumerated() {
            check(p.1 - p.0 <= 24 && p.1 > p.0, "piece \(i) is \(p.1 - p.0) long")
            if i > 0 { expect(pieces[i - 1].1, p.0, "pieces are contiguous") }
            if p.1 < t.length { expect(t.character(at: p.1 - 1), 32, "a piece that is not the last ends at a space: \(t.substring(with: NSRange(location: p.0, length: p.1 - p.0)))") }
        }
        expect(t.substring(with: NSRange(location: pieces[0].0, length: pieces[0].1 - pieces[0].0)), "TurnOver - The Mac ")
        expect(WebBuffer.wrapPieces("short", maxLen: 24).count, 1)
        expect(WebBuffer.wrapPieces("", maxLen: 24).count, 0)
        // A word longer than the length is cut hard rather than lost.
        let long = String(repeating: "a", count: 50) as NSString
        expect(WebBuffer.wrapPieces(long, maxLen: 20).map { $0.1 - $0.0 }, [20, 20, 10])
    }
    test("web buffer: a wrapped line's later pieces continue their element, a new element does not") {
        let h = AXReplay.element(1), t = AXReplay.element(2)
        let lines = [
            WebBuffer.Line(start: 0, end: 24, element: h, entering: [h], isControl: false, fields: [], hasBreak: false),
            WebBuffer.Line(start: 24, end: 40, element: h, entering: [], isControl: false, fields: [], hasBreak: true),
            WebBuffer.Line(start: 40, end: 60, element: t, entering: [], isControl: false, fields: [], hasBreak: true),
            WebBuffer.Line(start: 60, end: 70, element: h, entering: [h], isControl: false, fields: [], hasBreak: true),   // the heading again, entered afresh
        ]
        check(!WebBuffer.continues(lines, 0), "the first line starts its element")
        check(WebBuffer.continues(lines, 1), "the second piece continues the heading")
        check(!WebBuffer.continues(lines, 2), "a different element is not a continuation")
        check(!WebBuffer.continues(lines, 3), "entering the element again is a new one")
    }
    englishSpellingTest("spelling: the word at the caret's edge is found, and the Mac's checker finds every word") {
        // "Thiss is a toste of spelling ": Safari's comment box, 14 Oct 2026.
        let words = [NSRange(location: 0, length: 5), NSRange(location: 11, length: 5)]
        expect(EditableText.misspellingTarget(words, caret: 0, forward: true, placedHere: false)?.location, 0, "forward from the start finds the first word")
        expect(EditableText.misspellingTarget(words, caret: 0, forward: true, placedHere: true)?.location, 11, "and moves on once there")
        expect(EditableText.misspellingTarget(words, caret: 5, forward: false, placedHere: false)?.location, 0, "back from the end of the word just typed")
        expect(EditableText.misspellingTarget(words, caret: 29, forward: false, placedHere: false)?.location, 11, "back from the end of the text")
        check(EditableText.misspellingTarget(words, caret: 11, forward: true, placedHere: true) == nil, "none after the last")
        check(EditableText.misspellingTarget(words, caret: 0, forward: false, placedHere: false) == nil, "none before the first")
        let text = "Thiss is a toste of spelling "
        let found = NSSpellChecker.shared.check(text, range: NSRange(location: 0, length: (text as NSString).length),
            types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: nil, inSpellDocumentWithTag: 0, orthography: nil, wordCount: nil)
        expect(found.map(\.range.location), [0, 11], "both words, not only the first")
    }
    englishSpellingTest("spelling: ordinary apps supplement partial marks without duplicating them") {
        let text = NSMutableAttributedString(string: "Thiss is a toste of spelling ")
        text.addAttribute(NSAttributedString.Key("AXMarkedMisspelled"), value: true, range: NSRange(location: 0, length: 6))
        text.addAttribute(NSAttributedString.Key("AXMisspelled"), value: true, range: NSRange(location: 0, length: 5))
        let module = AppModule(pid: 0, bundleIdentifier: "test.editor", appName: "Editor")
        let words = EditableText.misspellingRanges(in: text, appModule: module)
        expect(words, [NSRange(location: 0, length: 5), NSRange(location: 11, length: 5)], "trimmed app mark and the additional system result")
        expect(EditableText.misspellingTarget(words, caret: 0, forward: true, placedHere: true)?.location, 11, "navigation reaches the unmarked error")
    }
    test("iWork: Pages, Numbers and Keynote get their modules under the old iWork identifiers too") {
        // Pages 14.5 is com.apple.iWork.Pages; the module was registered only for com.apple.Pages, so a table in its
        // text was never found (VO-Shift-Down said "no items inside", 25 Nov 2026).
        BuiltInModules.register()
        for app in ["Pages", "Numbers", "Keynote"] {
            let new = AppModuleHandler.shared.moduleType(for: "com.apple.\(app)").map { String(describing: $0) }
            let old = AppModuleHandler.shared.moduleType(for: "com.apple.iWork.\(app)").map { String(describing: $0) }
            expect(new, "\(app)AppModule", "\(app): the current identifier")
            expect(old, "\(app)AppModule", "\(app): the iWork identifier")
            expect(Edition.experimentalApps.contains("com.apple.iWork.\(app)"), true, "\(app): marked experimental under either")
        }
    }
    test("Pages: VO-Shift-Down at the end of the text finds the table its line was read from") {
        // Pages 14.5, macOS 26.7.3 (27 Nov 2026): "Table test", a line break, then Table 1's placeholder (offset 11),
        // the caret after it at 12, the end. Pages' own answers: offsets 0 to 10 are line 0, 11 is line 1, the end (12)
        // is line 2, which has no characters. The line was read as "Table 1, 5 rows, 4 columns"; interact asked about
        // the empty line 2 and said "no items inside".
        let lines = [CFRange(location: 0, length: 11), CFRange(location: 11, length: 1), CFRange(location: 12, length: 0)]
        let lineOf: (Int) -> Int? = { $0 <= 10 ? 0 : $0 == 11 ? 1 : 2 }
        let rangeOf: (Int) -> CFRange? = { lines.indices.contains($0) ? lines[$0] : nil }
        func line(_ caret: Int, last: Character? = "\u{FFFC}") -> [Int]? {
            PagesLines.lineRange(caret: caret, length: 12, lastCharacter: last, lineForIndex: lineOf, rangeForLine: rangeOf).map { [$0.location, $0.length] }
        }
        expect(line(12), [11, 1], "at the end of the text: the table's line, as it was read")
        expect(line(11), [11, 1], "just before the placeholder: the table's line")
        expect(line(4), [0, 11], "in the text above: its own line")
        expect(line(12, last: "\n"), [12, 0], "after a line break at the end: the empty last line, no table")
    }
    test("spelling: Word keeps its dictionary's marks in shared editing controls") {
        BuiltInModules.register()
        guard let type = AppModuleHandler.shared.moduleType(for: "com.microsoft.Word") else { return Harness.fail("Word's module is registered") }
        let module = type.init(pid: 0, bundleIdentifier: "com.microsoft.Word", appName: "Word")
        // These ranges go through EditableText's shared path, also used by dialog fields without a Word overlay.
        for key in ["AXMarkedMisspelled", "AXMisspelled"] {
            let text = NSMutableAttributedString(string: "Thiss is a toste of spelling ")
            text.addAttribute(NSAttributedString.Key(key), value: true, range: NSRange(location: 0, length: 5))
            let words = EditableText.misspellingRanges(in: text, appModule: module)
            expect(words, [NSRange(location: 0, length: 5)], "\(key): the system checker must not add a word Word accepted")
            expect(EditableText.misspellingTarget(words, caret: 0, forward: true, placedHere: true), nil, "no additional error after Word's mark")
        }
    }
    englishSpellingTest("spelling: Word falls back to the system checker without usable marks") {
        BuiltInModules.register()
        guard let type = AppModuleHandler.shared.moduleType(for: "com.microsoft.Word") else { return Harness.fail("Word's module is registered") }
        let module = type.init(pid: 0, bundleIdentifier: "com.microsoft.Word", appName: "Word")
        let text = NSMutableAttributedString(string: "Thiss is a toste of spelling ")
        let expected = [NSRange(location: 0, length: 5), NSRange(location: 11, length: 5)]
        expect(EditableText.misspellingRanges(in: text, appModule: module), expected, "no marks")
        text.addAttribute(NSAttributedString.Key("AXMarkedMisspelled"), value: true, range: NSRange(location: 5, length: 1))
        expect(EditableText.misspellingRanges(in: text, appModule: module), expected, "a whitespace-only mark still needs the fallback")
    }
    englishSpellingTest("spelling: the module's preference controls supplementation") {
        final class OwnDictionaryModule: AppModule {
            override var supplementsSpellingMarks: Bool { false }
        }
        let text = NSMutableAttributedString(string: "Thiss is a toste of spelling ")
        text.addAttribute(NSAttributedString.Key("AXMisspelled"), value: true, range: NSRange(location: 0, length: 5))
        let ownDictionary = OwnDictionaryModule(pid: 0, bundleIdentifier: "test.dictionary", appName: "Dictionary")
        expect(EditableText.misspellingRanges(in: text, appModule: ownDictionary), [NSRange(location: 0, length: 5)], "a module can trust its own dictionary")
        let base = AppModule(pid: 0, bundleIdentifier: "com.microsoft.Word", appName: "Word")
        expect(EditableText.misspellingRanges(in: text, appModule: base), [NSRange(location: 0, length: 5), NSRange(location: 11, length: 5)], "the bundle identifier alone does not select the preference")
    }
    test("slow drip: slow answers add up to a rest; a quiet spell starts the count again") {
        let ms: UInt64 = 1_000_000
        var state: AXHealth.DripCount? = nil
        var rested = false
        // A game answering every 60 ms: twenty answers (1.2 s) are fine, the next one rests it.
        for i in 0..<21 { let r = AXHealth.dripStep(state, now: UInt64(i) * 60 * ms, took: 60 * ms); state = r.state; rested = r.rest }
        check(rested, "60 ms answers, 21 in a row: rested")
        check(state == nil, "the count starts again after a rest")
        var s2: AXHealth.DripCount? = nil
        var r2 = false
        for i in 0..<20 { let r = AXHealth.dripStep(s2, now: UInt64(i) * 60 * ms, took: 60 * ms); s2 = r.state; r2 = r.rest }
        check(!r2, "twenty slow answers (1.2 s): not yet")
        let later = AXHealth.dripStep(s2, now: 5_000 * ms, took: 60 * ms)
        check(!later.rest && later.state?.ns == 60 * ms, "a slow answer 5 s later counts on its own")
    }
    test("Numbers: a cell's address") {
        expect(CellAddress.of(row: 0, col: 0), "A1", "the first cell")
        expect(CellAddress.of(row: 2, col: 1), "B3", "column B, row 3")
        expect(CellAddress.of(row: 11, col: 27), "AB12", "past Z")
    }
    test("own keys: right Option with Shift is its own key") {
        let rightOptionShift = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue | 0x40 | 0x4)
        let g = KeyboardGesture(keyCode: 45, modifiers: [.option, .shift], characters: "", timestamp: 0, isRepeat: false, flags: rightOptionShift)
        expect(UserGestures.storedIdentifier(of: g), "kb:rightoption+shift+n", "right Option Shift N, not Option Shift N")
        let left = KeyboardGesture(keyCode: 45, modifiers: [.option, .shift], characters: "", timestamp: 0, isRepeat: false, flags: [.maskAlternate, .maskShift])
        check(UserGestures.storedIdentifier(of: left) != "kb:rightoption+shift+n", "left Option Shift N stays the plain key")
        expect(UserGestures.spoken("kb:rightoption+shift+n"), "right option shift n", "said as pressed")
    }
    test("direct apps: known by bundle, or by name when a program has none") {
        expect(InputManager.directKey(bundle: "com.example.game", name: "Game"), "com.example.game", "a bundle identifier")
        expect(InputManager.directKey(bundle: nil, name: "godot"), "process:godot", "a Godot game run from Terminal")
    }
    test("speech port: a trusted app speaks and stops only while it is in front") {
        expect(Games.bridgeAction("S hello there", speakerInFront: true), .speak("hello there"), "in front: said")
        expect(Games.bridgeAction("S hello there", speakerInFront: false), .dropped, "in the background: not said")
        expect(Games.bridgeAction("X", speakerInFront: true), .stop, "in front: stops")
        expect(Games.bridgeAction("X", speakerInFront: false), .dropped, "in the background: doesn't stop TurnOver")
        expect(Games.bridgeAction("nonsense", speakerInFront: true), .ignored, "anything else: ignored")
    }
    test("speech port: a program that started the app in front counts as in front") {
        // 30 Nov 2026: mk8-speak (a Python script) starts nxnative, whose child dmhost is the app in front.
        let parents: [pid_t: pid_t] = [300: 200, 200: 100, 100: 1, 400: 1]
        let parent: (pid_t) -> pid_t? = { parents[$0] }
        check(SpeechPortSender.descends(300, from: 100, parent: parent), "the game's window process: a grandchild of the script")
        check(SpeechPortSender.descends(100, from: 100, parent: parent), "the script itself")
        check(!SpeechPortSender.descends(400, from: 100, parent: parent), "an app started elsewhere")
        check(!SpeechPortSender.descends(300, from: 1, parent: parent), "launchd is nobody's speaker")
        check(!SpeechPortSender.descends(5, from: 100, parent: { _ in 5 }), "a process that is its own parent ends the walk")
    }
    test("speech port: a script is known by its own path, not its interpreter's") {
        check(SpeechPortSender.isInterpreter("Python") && SpeechPortSender.isInterpreter("python3.15") && SpeechPortSender.isInterpreter("zsh"), "interpreters")
        check(!SpeechPortSender.isInterpreter("godot") && !SpeechPortSender.isInterpreter("dmhost"), "apps")
        expect(SpeechPortSender.script(arguments: ["/opt/homebrew/bin/python3", "/Users/a/tools/mk8-speak"], workingFolder: "/"), "/Users/a/tools/mk8-speak", "an absolute path")
        expect(SpeechPortSender.script(arguments: ["Python", "-I", "./acnh-speak", "--test", "x"], workingFolder: "/Users/a/ACNH"), "/Users/a/ACNH/acnh-speak", "options skipped; relative to the working folder")
        expect(SpeechPortSender.script(arguments: ["python3", "-c", "print(1)"], workingFolder: "/"), nil, "inline code: no script")
        expect(SpeechPortSender.script(arguments: ["python3", "-m", "speaker"], workingFolder: "/"), "module:speaker", "a module")
        expect(SpeechPortSender.script(arguments: ["python3"], workingFolder: "/"), nil, "none")
    }
    test("spelling corrections: the word at the caret, or the one just typed before it") {
        let t = "Dinner with mastacation crew" as NSString
        expect(SpellingCorrections.wordRange(in: t, at: 14).map { t.substring(with: $0) }, "mastacation", "the caret inside the word")
        expect(SpellingCorrections.wordRange(in: t, at: 23).map { t.substring(with: $0) }, "mastacation", "the caret just after it")
        expect(SpellingCorrections.wordRange(in: t, at: 12).map { t.substring(with: $0) }, "mastacation", "the caret at its start")
        let q = "say 'hello' don\u{2019}t" as NSString
        expect(SpellingCorrections.wordRange(in: q, at: 6).map { q.substring(with: $0) }, "hello", "not its quote marks")
        expect(SpellingCorrections.wordRange(in: q, at: 14).map { q.substring(with: $0) }, "don\u{2019}t", "an apostrophe inside it kept")
        check(SpellingCorrections.wordRange(in: "a  b" as NSString, at: 2) == nil, "between words, after a space: none")
    }
    test("Steam speech plugin: only the library's official one switches it on; the feature must exist") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gs-\(UUID().uuidString)")
        let plugin = dir.appendingPathComponent("steam-speech")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifest = #"{"id": "steam-speech", "name": "Steam speech", "version": "1.0", "apps": ["com.valvesoftware.steam"], "provides": "games"}"#
        try manifest.write(to: plugin.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: plugin.appendingPathComponent("profile.json"), atomically: true, encoding: .utf8)
        let loaded = ProfileStore.load(folder: plugin)
        check(loaded.error == nil, "it loads: \(loaded.error ?? "")")
        check(!Games.providesGames([loaded]), "copied in by hand: does nothing")
        let receipt = { (level: String, id: String) in
            try? #"{"id": "\#(id)", "version": "1.0", "sha256": "x", "level": "\#(level)", "installed": "2026-10-14T00:00:00Z"}"#
                .write(to: plugin.appendingPathComponent(".library.json"), atomically: true, encoding: .utf8)
        }
        receipt("Community", "steam-speech")
        check(!Games.providesGames([loaded]), "from the library at Community: does nothing")
        receipt("Official", "other-plugin")
        check(!Games.providesGames([loaded]), "a receipt for another plugin: does nothing")
        receipt("Official", "steam-speech")
        check(Games.providesGames([loaded]), "the library's official one: on")
        check(!PluginPolicy.check(loaded, level: .community).libraryOnly.filter { $0.contains("provides") }.isEmpty, "listing at Community: refused")
        check(PluginPolicy.check(loaded, level: .official).libraryOnly.isEmpty && PluginPolicy.check(loaded, level: .official).refused.isEmpty, "listing at Official: fine")
        try manifest.replacingOccurrences(of: "\"games\"", with: "\"rootkit\"").write(to: plugin.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        check(!PluginPolicy.check(ProfileStore.load(folder: plugin), level: .official).refused.isEmpty, "a feature TurnOver doesn't have: refused")
        check(PluginChecker.warnings(for: loaded).lines.contains { $0.contains("debugging port") }, "the install warning names the debugging port")
    }
    test("app kinds: what an app is built with decides whether TurnOver has the parts") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kinds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        func bundle(_ name: String, _ paths: [String]) throws -> URL {
            let b = dir.appendingPathComponent("\(name).app")
            for p in paths { try FileManager.default.createDirectory(at: b.appendingPathComponent("Contents/\(p)"), withIntermediateDirectories: true) }
            try FileManager.default.createDirectory(at: b.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            return b
        }
        expect(AppKind.detect(bundle: try bundle("E", ["Frameworks/Electron Framework.framework"])).name, "Electron")
        expect(AppKind.detect(bundle: try bundle("Q", ["Frameworks/QtCore.framework"])).partsReady, false)
        expect(AppKind.detect(bundle: try bundle("F", ["Frameworks/FlutterMacOS.framework"])).name, "Flutter")
        expect(AppKind.detect(bundle: try bundle("J", ["Java"])).name, "Java")
        expect(AppKind.detect(bundle: try bundle("A", [])), AppKind.apple)
        // Real apps, where this Mac has them (measured 14 Oct 2026).
        for (path, name) in [("/Applications/Claude.app", "Electron"), ("/Applications/BambuStudio.app", "wxWidgets"), ("/System/Applications/Calculator.app", AppKind.apple.name)]
        where FileManager.default.fileExists(atPath: path) {
            expect(AppKind.detect(bundle: URL(fileURLWithPath: path)).name, name, path)
        }
    }
    test("plugin try: consent per app and in time; no keys that quit, close, delete or leave the app") {
        let now = Date()
        let consents = ["com.apple.dt.Xcode": now.addingTimeInterval(3600), "com.tinyspeck.slackmacgap": now.addingTimeInterval(-1)]
        check(PluginTry.refusal(bundle: "com.apple.dt.Xcode", steps: ["downArrow", "wait 1", "turnover+control+shift+s", "command+2"], consents: consents, now: now) == nil, "allowed in Xcode")
        check(PluginTry.refusal(bundle: "com.tinyspeck.slackmacgap", steps: ["downArrow"], consents: consents, now: now) != nil, "consent ran out")
        check(PluginTry.refusal(bundle: "com.apple.calculator", steps: ["downArrow"], consents: consents, now: now) != nil, "never asked for")
        check(PluginTry.refusal(bundle: "com.apple.Terminal", steps: ["downArrow"], consents: ["com.apple.Terminal": now.addingTimeInterval(60)], now: now) != nil, "closed apps never")
        for bad in ["command+q", "command+w", "command+backspace", "command+tab", "command+v", "command+control+.", "command+f5", "control+rightArrow", "wait 99", "notakey"] {
            check(PluginTry.refusal(bad) != nil, "refused: \(bad)")
        }
        for ok in ["return", "escape", "tab", "space", "command+2", "turnover+f5", "shift+tab", "wait 0.5"] {
            check(PluginTry.refusal(ok) == nil, "allowed: \(ok): \(PluginTry.refusal(ok) ?? "")")
        }
        check(PluginTry.refusal(bundle: "com.apple.dt.Xcode", steps: Array(repeating: "downArrow", count: 31), consents: consents, now: now) != nil, "at most 30 keys")
    }
    test("text tables: entering, moving and leaving a table say what NVDA says") {
        let t = NSRange(location: 18, length: 16)
        let a = TextTables.Place(table: t, rows: 2, columns: 2, row: 0, column: 0)
        expect(TextTables.news(from: nil, to: a), "table with 2 rows and 2 columns, row 1, column 1")
        expect(TextTables.news(from: a, to: TextTables.Place(table: t, rows: 2, columns: 2, row: 0, column: 1)), "column 2")
        expect(TextTables.news(from: a, to: TextTables.Place(table: t, rows: 2, columns: 2, row: 1, column: 0)), "row 2")
        expect(TextTables.news(from: a, to: TextTables.Place(table: t, rows: 2, columns: 2, row: 1, column: 1)), "row 2, column 2")
        check(TextTables.news(from: a, to: a) == nil, "the same cell says nothing")
        expect(TextTables.news(from: a, to: nil), "out of table")
        check(TextTables.news(from: nil, to: nil) == nil, "plain text says nothing")
        let other = TextTables.Place(table: NSRange(location: 60, length: 9), rows: 1, columns: 3, row: 0, column: 2)
        expect(TextTables.news(from: a, to: other), "table with 1 row and 3 columns, row 1, column 3")
        // The tone setting: the sound on entering and leaving; the cell still said.
        check(TextTables.newsWithTone(from: nil, to: a) == (true, "row 1, column 1"), "entering: sound and cell")
        check(TextTables.newsWithTone(from: a, to: TextTables.Place(table: t, rows: 2, columns: 2, row: 1, column: 0)) == (false, "row 2"), "moving: words only")
        check(TextTables.newsWithTone(from: a, to: nil) == (true, nil), "leaving: the sound only")
    }
    test("plugin read: a group's texts as separate phrases (parts request #3)") {
        expect(ElementMatcher.joinItems(["Example Game", "Last played", "27 days ago", "Progress", "24%"]), "Example Game, Last played, 27 days ago, Progress, 24%")
        expect(ElementMatcher.joinItems(["Done.", "Next one"]), "Done. Next one")
        expect(ElementMatcher.joinItems(["Only"]), "Only")
        expect(ElementMatcher.joinItems([]), "")
    }
    test("Libation's parts (#4 to #6): class names aren't names; the hold rule and the new nameFrom values are part of the format") {
        check(TurnOverObject.isClassName("Avalonia.Controls.Grid"), "a class name")
        check(!TurnOverObject.isClassName("Book download pending"), "words")
        check(!TurnOverObject.isClassName("www.example.com"), "an address")
        check(!TurnOverObject.isClassName("v1.2.3"), "a version")
        check(PluginFormat.choices["nameFrom"]?.contains("ancestorHelp") == true && PluginFormat.choices["nameFrom"]?.contains("rowText") == true, "new nameFrom values")
        let p = try JSONDecoder().decode(Profile.self, from: Data(#"{"hold": [{"focus": {"identifier": "productsGrid"}, "items": {"identifier": "PART_RowsPresenter"}}]}"#.utf8))
        expect(p.hold?.first?.items.identifier, "PART_RowsPresenter")
    }
    test("locked: reads and writes") {
        let l = Locked(1)
        l.value = 2
        expect(l.value, 2)
    }
}

/// Browse mode's P and N on a made-up page: a link bar, a heading, a paragraph, more links, a closing paragraph.
func browseTextNavTests() {
    test("speech parity: VoiceOver's reported value is read") {
        expect(SpeechParity.parsePercent("75%"), 75, "a bare percentage")
        expect(SpeechParity.parsePercent("Rate 100 %"), 100, "with words and a space")
        expect(SpeechParity.parsePercent("Arrow-key Quick Nav on"), nil, "no number: nothing")
    }
    test("keyboard styles: four, in two families, stored as before") {
        expect(KeyboardStyle(rawValue: "mac"), .voiceOver, "mac is VoiceOver keys")
        expect(KeyboardStyle(rawValue: "windows"), .nvda, "windows is NVDA keys")
        expect(KeyboardStyle.jaws.family == .windows, true, "JAWS keys are the Windows family")
        expect(KeyboardStyle.narrator.family == .windows, true, "Narrator keys are the Windows family")
        expect(KeyboardStyle.voiceOver.family == .mac, true, "VoiceOver keys are the Mac family")
        var c = Config()
        c.general.keyboardStyle = "jaws"
        expect(c.general.windowsKeys, true, "JAWS keys answer windowsKeys")
        expect(c.general.macKeys, false, "and not macKeys")
        let saved = try? JSONEncoder().encode(c)
        let back = saved.flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
        expect(back?.general.keyboardStyle, "jaws", "a JAWS style survives a save")
        let odd = try? JSONDecoder().decode(Config.self, from: Data(#"{"general": {"keyboardStyle": "orca"}}"#.utf8))
        expect(odd?.general.keyboardStyle, "mac", "an unknown style falls back to VoiceOver keys")
    }
    test("screen recognition: a controls result's rows don't run into each other, so Down moves on") {
        guard #available(macOS 26.0, *) else { return }
        let elements = [ScreenInterface.Element(kind: .menu, label: "File", rect: CGRect(x: 10, y: 10, width: 30, height: 16), from: "model"),
                        ScreenInterface.Element(kind: .button, label: "Next", rect: CGRect(x: 10, y: 40, width: 50, height: 20), from: "box"),
                        ScreenInterface.Element(kind: .text, label: "Welcome", rect: CGRect(x: 10, y: 70, width: 80, height: 16), from: "document")]
        let r = ScreenRecognition.interfaceResult(elements, title: "Sample", pid: 0, window: CGRect(x: 0, y: 0, width: 400, height: 300))
        expect(r.rows.count, 3)
        for i in 1..<r.rows.count {
            check(NSMaxRange(r.rows[i - 1].range) < r.rows[i].range.location, "row \(i - 1) ends before row \(i) begins")
        }
        expect(r.text.substring(with: r.rows[1].range), "Next, button")
    }
    test("screen recognition: a controls result reads a sidebar before the main pane, not band by band") {
        guard #available(macOS 26.0, *) else { return }
        func e(_ kind: ScreenInterface.Kind, _ label: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> ScreenInterface.Element {
            ScreenInterface.Element(kind: kind, label: label, rect: CGRect(x: x, y: y, width: w, height: 16), from: "document")
        }
        let elements = [e(.text, "General", 10, 10, 60), e(.button, "Save", 300, 10, 50), e(.text, "Speech", 10, 40, 60),
                        e(.button, "Cancel", 300, 40, 50), e(.text, "Braille", 10, 70, 60), e(.text, "Sounds", 10, 100, 60), e(.text, "Apps", 10, 130, 60)]
        let r = ScreenRecognition.interfaceResult(elements, title: "", pid: 0, window: CGRect(x: 0, y: 0, width: 400, height: 300))
        expect(r.rows.map { r.text.substring(with: $0.range) }, ["General", "Speech", "Braille", "Sounds", "Apps", "Save, button", "Cancel, button"])
        expect(r.rows.map(\.block), [0, 0, 0, 0, 0, 1, 1], "the sidebar and the main pane are two blocks (Tab moves between them)")
        expect(r.rows[5].items[0].words[0].rect.midX, 325, "the click lands on the button")
    }
    test("screen recognition: cards side by side read as cards, a form and a table stay rows") {
        func line(_ s: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> ScreenRecognition.Line { (s, CGRect(x: x, y: y, width: w, height: 16), [(s, CGRect(x: x, y: y, width: w, height: 16))]) }
        func rows(_ lines: [ScreenRecognition.Line]) -> [String] {
            let r = ScreenRecognition.layout(lines, title: "", pid: 0, window: CGRect(x: 0, y: 0, width: 800, height: 600))
            return r.rows.map { r.text.substring(with: $0.range) }
        }
        // Parallels' installation assistant (issue 73): four cards, a Download button over each name, far apart.
        let cards = [line("Free Systems", 20, 20, 120)] + ["macOS", "Ubuntu Linux", "Fedora Linux", "Debian GNU/Linux"].enumerated().flatMap { i, name in
            [line("Download", 40 + CGFloat(i) * 200, 200, 80), line(name, 40 + CGFloat(i) * 200, 260, 110)]
        }
        expect(rows(cards), ["Free Systems", "Download  macOS", "Download  Ubuntu Linux", "Download  Fedora Linux", "Download  Debian GNU/Linux"])
        // A form: two columns, labels and values, rows well apart. Not cards: read across.
        let form = [line("Name", 20, 20, 50), line("Oliver", 200, 20, 60), line("Email", 20, 60, 50), line("oliver@example.com", 200, 60, 150)]
        expect(rows(form), ["Name  Oliver", "Email  oliver@example.com"])
        // A table: four columns, rows a line apart. Not cards: read across.
        let table = (0..<3).flatMap { r in (0..<4).map { c in line("r\(r)c\(c)", 20 + CGFloat(c) * 150, 20 + CGFloat(r) * 20, 60) } }
        expect(rows(table), ["r0c0  r0c1  r0c2  r0c3", "r1c0  r1c1  r1c2  r1c3", "r2c0  r2c1  r2c2  r2c3"])
        // A grid of equal gaps, rows well apart (a calendar, a level select): rows all the way down, not cards at the end.
        let grid = (0..<5).flatMap { r in (0..<3).map { c in line("g\(r)\(c)", 20 + CGFloat(c) * 150, 20 + CGFloat(r) * 50, 60) } }
        expect(rows(grid), (0..<5).map { r in (0..<3).map { "g\(r)\($0)" }.joined(separator: "  ") })
    }
    test("screen recognition: recognise again after a click is on unless switched off in build 23 or later") {
        @MainActor func on(_ json: String) -> Bool? { (try? JSONDecoder().decode(Config.Recognition.self, from: Data(json.utf8)))?.refreshAfterClick }
        expect(on("{}"), true)
        expect(on(#"{"refreshAfterClick": false}"#), true, "22.x saved the old key as off for everyone, so it's ignored")
        expect(on(#"{"recogniseAgainAfterClick": false}"#), false)
    }
    test("screen recognition: two small pictures differ only when a visible part has changed") {
        func picture(_ draw: (CGContext) -> Void) -> CGImage {
            let ctx = CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
            ctx.setFillColor(CGColor(gray: 0, alpha: 1)); draw(ctx)
            return ctx.makeImage()!
        }
        let blank = picture { _ in }, dialog = picture { $0.fill(CGRect(x: 40, y: 30, width: 60, height: 40)) }, speck = picture { $0.fill(CGRect(x: 10, y: 10, width: 1, height: 1)) }
        check(!ScreenRecognition.differs(blank, picture { _ in }), "the same picture twice: no change")
        check(ScreenRecognition.differs(blank, dialog), "a dialog's worth of pixels: a change")
        check(!ScreenRecognition.differs(blank, speck), "one pixel (a cursor's blink): no change")
        let frame = CGRect(x: 10, y: 20, width: 160, height: 100)
        let target = CGRect(x: 50, y: 50, width: 60, height: 40)
        check(ScreenRecognition.sameTargetPixels(blank, speck, rect: target, frame: frame), "changes outside the target do not alter its pixels")
        check(!ScreenRecognition.sameTargetPixels(blank, dialog, rect: target, frame: frame), "the same coordinates no longer contain the clicked target")
    }
    test("VoiceOver keys: VO-Shift-L describes, VO-Shift-Y recognises the screen's text") {
        let saved = config
        defer { config = saved }
        config.general.keyboardStyle = "mac"
        let vo = VoiceOverKeysPlugin()
        expect(vo.script(for: KeyboardGesture(identifier: "kb:turnover+shift+l")!)?.name, "vo_describeImage")
        expect(vo.script(for: KeyboardGesture(identifier: "kb:turnover+shift+y")!)?.name, "vo_recognizeScreen")
        config.general.keyboardStyle = "windows"
        expect(ScriptHandler.findScript(for: KeyboardGesture(identifier: "kb:turnover+r")!)?.name, "recognizeScreen", "NVDA keys keep TurnOver R")
    }
    test("keyboard styles: the pieces of an announcement, commas in the Mac family, spaces in the Windows family") {
        let saved = config
        defer { config = saved }
        config.general.keyboardStyle = "mac"
        expect(Speech.unmarked(Speech.joined(["Settings", "submenu", "", "3 of 9"])), "Settings, submenu, 3 of 9", "VoiceOver keys: commas, empties left out")
        for level in SymbolLevel.allCases {
            expect(Speech.processed(Speech.joined(["What did you do?", "*", "edit"]), symbolLevel: level).contains("comma"), false, "the joining commas are never named (issue 401), level \(level.name)")
        }
        expect(Speech.processed(Speech.joined(["a, b", "edit"]), symbolLevel: .all).contains("comma"), true, "a comma inside the text still follows the level")
        expect(Speech.processed(Speech.joined(["Name", "edit"]), symbolLevel: .all), "Name, edit", "parts still pause")
        let label = "What did you do, what happened, and what did you expect? *"
        let said = Speech.processed(label + Speech.partMark + "edit", symbolLevel: .all)
        check(said.hasSuffix(", edit") && !said.hasSuffix("comma edit") && !said.hasSuffix("comma, edit"), "the comma before the role is a pause (issue 401, GitHub's required field)")
        expect(said.components(separatedBy: "comma").count - 1, 2, "the two commas inside the label are still named at All")
        config.general.keyboardStyle = "windows"
        expect(Speech.joined(["Settings", "submenu", "", "3 of 9"]), "Settings submenu 3 of 9", "NVDA keys: spaces, no pause at each piece")
        config.general.keyboardStyle = "jaws"
        expect(Speech.joined(["OK", "button"]), "OK button", "JAWS keys: the Windows family's way")
    }
    test("JAWS keys: every key names a real command or another key, and plain keys only during say all") {
        let jaws = StyleKeymap.keys(for: .jaws)
        check(jaws.count >= 50, "the JAWS table has its keys (\(jaws.count))")
        let vo = VoiceOverKeysPlugin()
        for (key, value) in jaws {
            check(key.contains("turnover+"), "\(key): a JAWS key holds the JAWS key (Caps Lock), so it never takes typing")
            if value.hasPrefix("=") {
                check(KeyboardGesture(identifier: String(value.dropFirst())) != nil, "\(key) → \(value): the other key is a real key")
            } else {
                check(GlobalCommands.shared.script(named: value) != nil || vo.script(named: value) != nil, "\(key) → \(value): a command TurnOver has")
            }
        }
        // Four JAWS keys had no line here, so NVDA's ran (issue 125): Caps Lock Apostrophe and Option Caps Lock X did
        // nothing, Caps Lock V turned screen layout on and off, and Caps Lock F3 found the next match on a page too (a log
        // of 28 Oct 2026). F3 now does what Caps Lock F7 does; where that is nothing (outside browse mode, Word and Excel)
        // it still finds the next match.
        expect(jaws[normalizeGestureIdentifier("kb:turnover+'")], "=kb:turnover+shift+backspace", "Caps Lock Apostrophe moves the focus to the navigator object, as JAWS's Route PC Cursor to JAWS Cursor")
        expect(jaws[normalizeGestureIdentifier("kb:turnover+option+x")], "=kb:turnover+c", "Option Caps Lock X reads the clipboard, as JAWS's Caps Lock Windows X")
        expect(jaws[normalizeGestureIdentifier("kb:turnover+v")], "jaws_settings", "Caps Lock V opens the settings, as JAWS's Quick Settings")
        expect(jaws[normalizeGestureIdentifier("kb:turnover+f3")], "=kb:turnover+f7", "Caps Lock F3 lists the page's elements, as JAWS's Virtual HTML Features")
        // Caps Lock F5, F6 and F7 are JAWS's lists of one kind (issue 125). F5 and F6 pointed at "=kb:turnover+f7" and
        // F7 had no line, so all three opened the same elements list, on the kind used last (29 Oct 2026). F3 and F9
        // still open the whole list: "=" looks the other key up without this table, so F7's new line never reaches them.
        expect(jaws[normalizeGestureIdentifier("kb:turnover+f5")], "jaws_formFieldsList", "Caps Lock F5 lists the form fields, as JAWS's Insert+F5")
        expect(jaws[normalizeGestureIdentifier("kb:turnover+f6")], "jaws_headingsList", "Caps Lock F6 lists the headings, as JAWS's Insert+F6")
        expect(jaws[normalizeGestureIdentifier("kb:turnover+f7")], "jaws_linksList", "Caps Lock F7 lists the links, as JAWS's Insert+F7")
        expect(jaws[normalizeGestureIdentifier("kb:turnover+f9")], "=kb:turnover+f7", "Caps Lock F9 keeps the whole elements list")
        // Caps Lock H is JAWS's Say Sentence. It pointed at "=kb:turnover+control+s", and NVDA+Control+S opens the
        // Speech settings in the Windows family since 12 Oct 2026 (NVDA-PARITY.md, decision 6), so Caps Lock H
        // opened them too (Guides/11-keys-jaws.md, 21 Oct 2026: "TurnOver H | Opens TurnOver's Speech").
        expect(jaws[normalizeGestureIdentifier("kb:turnover+h")], "reportCurrentSentence", "Caps Lock H reads the sentence, as JAWS's Say Sentence")
        // The reading keys move the cursor, as JAWS's do; NVDA's review keys left the caret where it was.
        for (key, name) in [("u", "jaws_sayPriorLine"), ("o", "jaws_sayNextLine"), ("j", "jaws_sayPriorWord"), ("l", "jaws_sayNextWord"),
                            ("m", "jaws_sayPriorCharacter"), (".", "jaws_sayNextCharacter")] {
            expect(jaws[normalizeGestureIdentifier("kb:turnover+" + key)], name, "Caps Lock \(key) moves the cursor, as JAWS's \(name.dropFirst(5))")
        }
        let sayAll = StyleKeymap.sayAllKeys(for: .jaws)
        expect(sayAll[normalizeGestureIdentifier("kb:leftArrow")], "jaws_sayAllBack", "Left during say all goes back")
        expect(sayAll[normalizeGestureIdentifier("kb:pageUp")], "jaws_sayAllFaster", "Page Up during say all is faster")
        for (_, value) in sayAll { check(GlobalCommands.shared.script(named: value) != nil, "\(value): a command TurnOver has") }
        expect(StyleKeymap.keys(for: .narrator).isEmpty, true, "Narrator's table is still empty")
    }
    test("JAWS keys: a reading key's arrow runs at once, before a key pressed straight after it") {
        // Caps Lock O, then Caps Lock I before the main thread got to either: Down's command went to the back of the
        // queue, and Caps Lock I read the line the caret had not left yet (the review of pull request 144, 28 Oct 2026).
        let ran = Locked<[String]>([])
        let down = GlobalCommands.shared.script("test_downArrow", "", gestures: []) { _ in ran.value.append("Down") }
        let sayLine = GlobalCommands.shared.script("test_capsLockI", "", gestures: []) { _ in ran.value.append("Caps Lock I") }
        let saved = config.keyboard.userGestures
        defer { config.keyboard.userGestures = saved; down.isAvailable = { false }; sayLine.isAvailable = { false }; ScriptHandler.clearLastScript() }
        config.keyboard.userGestures[normalizeGestureIdentifier("kb:downArrow")] = "script:test_downArrow"   // Down's command, wherever the focus is
        guard let nextLine = ScriptHandler.findScript(named: "jaws_sayNextLine") else { return Harness.fail("no jaws_sayNextLine") }
        ScriptHandler.queueScript(nextLine, gesture: KeyboardGesture(identifier: "kb:turnover+o")!)
        ScriptHandler.queueScript(sayLine, gesture: KeyboardGesture(identifier: "kb:turnover+i")!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        expect(ran.value, ["Down", "Caps Lock I"], "Down's command ran before Caps Lock I's")
    }
    test("JAWS keys: with speech on demand the reading keys speak, as the review keys on their letters did") {
        // NVDA's review keys speak on demand ("review" is in their names); the six moves did not, so the line, word or
        // character moved to went unsaid (the review of pull request 144, 28 Oct 2026).
        let (mode, saved) = (Speech.mode, config.keyboard.userGestures)
        defer { Speech.mode = mode; Speech.demandedUntil = .distantPast; config.keyboard.userGestures = saved; ScriptHandler.clearLastScript() }
        // The arrows go to the application (none here): only the reading keys' own commands run.
        for key in ["upArrow", "downArrow", "option+leftArrow", "option+rightArrow", "leftArrow", "rightArrow"] { config.keyboard.userGestures[normalizeGestureIdentifier("kb:" + key)] = "none" }
        Speech.mode = .onDemand
        for name in ["jaws_sayPriorLine", "jaws_sayNextLine", "jaws_sayPriorWord", "jaws_sayNextWord", "jaws_sayPriorCharacter", "jaws_sayNextCharacter"] {
            guard let s = ScriptHandler.findScript(named: name) else { Harness.fail("no \(name)"); continue }
            Speech.demandedUntil = .distantPast
            ScriptHandler.executeScript(s, gesture: KeyboardGesture(identifier: "kb:turnover+o")!)
            check(Speech.demandedUntil > Date(), "\(name) may speak on demand")
        }
    }
    test("JAWS keys: where VoiceOver reads, the reading keys stand for their arrows, as the aliases for their NVDA keys") {
        // The key layer gave a twin only to the aliases ("=kb:turnover+…"), so where VoiceOver reads the six went quiet or
        // ran NVDA's meaning of the letter, L reading the line (the review of pull request 144, 29 Oct 2026).
        let standIns = StyleKeymap.voiceOverStandIns(for: .jaws)
        for (key, arrow) in [("u", "upArrow"), ("o", "downArrow"), ("j", "option+leftArrow"), ("l", "option+rightArrow"), ("m", "leftArrow"), (".", "rightArrow")] {
            expect(standIns[normalizeGestureIdentifier("kb:turnover+" + key)], normalizeGestureIdentifier("kb:" + arrow), "Caps Lock \(key) stands for its arrow")
        }
        expect(standIns[normalizeGestureIdentifier("kb:turnover+k")], normalizeGestureIdentifier("kb:turnover+control+."), "an alias still stands for its NVDA key")
    }
    test("JAWS keys: a reading key given back its own command sends the arrow on, rather than calling itself") {
        // Down Arrow set to Caps Lock O's command in the keyboard commands editor: run at once, the command found itself as
        // Down's and called itself until TurnOver crashed (the review of pull request 144, 29 Oct 2026).
        let sent = Locked<[String]>([])
        let (saved, poster) = (config.keyboard.userGestures, KeyboardGesture.poster)
        defer { config.keyboard.userGestures = saved; KeyboardGesture.poster = poster; ScriptHandler.clearLastScript() }
        KeyboardGesture.poster = { g in sent.value.append(g.identifier) }
        config.keyboard.userGestures[normalizeGestureIdentifier("kb:downArrow")] = "script:jaws_sayNextLine"
        guard let nextLine = ScriptHandler.findScript(named: "jaws_sayNextLine") else { return Harness.fail("no jaws_sayNextLine") }
        ScriptHandler.executeScript(nextLine, gesture: KeyboardGesture(identifier: "kb:downArrow")!)
        expect(sent.value, ["kb:downArrow"], "Down went on to the app, once")
    }
    test("Steam's Big Picture choice survives a save: written and read under the same name") {
        var g = Config.Games(); g.readBigPicture = true
        let data = try JSONEncoder().encode(g)
        expect(String(decoding: data, as: UTF8.self).contains("readBigPictureChosen"), true, "saved under the new name")
        expect(try JSONDecoder().decode(Config.Games.self, from: data).readBigPicture, true, "read back on")
        let old = try JSONDecoder().decode(Config.Games.self, from: Data(#"{"readBigPicture": true}"#.utf8))
        expect(old.readBigPicture, false, "an 'on' saved before it was a choice doesn't count")
    }
    test("nothing in this window can be read: a hint, so off with hints, and never in Steam while Big Picture is read") {
        let (hints, bigPicture) = (config.presentation.speakHints, config.games.readBigPicture)
        defer { config.presentation.speakHints = hints; config.games.readBigPicture = bigPicture }
        config.presentation.speakHints = true; config.games.readBigPicture = true
        expect(EmptyWindowNotice.wanted(bundle: "com.parallels.desktop.appstore"), true, "an app that tells the Mac nothing: said")
        expect(EmptyWindowNotice.wanted(bundle: nil), true, "a Wine program, which has no bundle: said")
        expect(EmptyWindowNotice.wanted(bundle: Games.steamHelperBundle), false, "Big Picture, read by the Steam program: not said")
        expect(EmptyWindowNotice.wanted(bundle: Games.steamBundle), false, "Steam itself: not said")
        config.games.readBigPicture = false
        expect(EmptyWindowNotice.wanted(bundle: Games.steamHelperBundle), true, "Big Picture not being read: said, so screen recognition is offered")
        config.presentation.speakHints = false
        expect(EmptyWindowNotice.wanted(bundle: "com.parallels.desktop.appstore"), false, "Hints after a pause off: not said (Oliver, 9 Nov 2026)")
        expect(EmptyWindowNotice.wanted(bundle: Games.steamHelperBundle), false, "Hints after a pause off: not said in Steam either")
    }
    test("keyboard styles: a style's table is read and normalised") {
        let t = StyleKeymap.parse(Data(#"{"style": "jaws", "keys": {"kb:NVDA+F6": "elementsList", "kb:turnover+downArrow": "sayAll", "kb:x": ""}}"#.utf8))
        expect(t[normalizeGestureIdentifier("kb:turnover+f6")], "elementsList", "NVDA+ written keys become the TurnOver key")
        expect(t[normalizeGestureIdentifier("kb:turnover+downArrow")], "sayAll", "a plain entry")
        expect(t.count, 2, "an empty command name is left out")
        expect(StyleKeymap.parse(Data("not json".utf8)).isEmpty, true, "bad JSON gives nothing")
        expect(StyleKeymap.keys(for: .voiceOver).isEmpty, true, "VoiceOver keys have no table: the built-in keys")
    }
    test("new in this build: every item gets its own heading") {
        expect(NewToTry.heading("Command Control Period turns TurnOver off and on.").0, "Command Control Period turns TurnOver off and on", "a short item is its own heading")
        expect(NewToTry.heading("VO-F8 opens VoiceOver Utility again. More words follow here.").0, "VO-F8 opens VoiceOver Utility again", "the first short sentence")
        expect(NewToTry.heading("Spelling corrections in any edit box: on a misspelled word (or just after one), VO Shift M lists the suggestions; Return puts one in place.").0, "Spelling corrections in any edit box", "before the colon")
        expect(NewToTry.heading("Direct (Command Control Comma, then D): for a game or app that speaks for itself, every key goes straight to it.").0, "Direct", "before the bracket")
        expect(NewToTry.heading("CoExist, much simpler: VoiceOver keeps running and is silenced at the sound level wherever TurnOver reads, and heard the instant.").0, "CoExist", "before the comma")
    }
    test("browse mode: text the page takes clicks on is pressed, other text is not") {
        let plain = ["AXShowMenu", "AXScrollToVisible"], pressable = ["AXPress", "AXShowMenu", "AXScrollToVisible"]
        // A questionnaire's "Yes": text in three groups, the click listened for on the text or on a group around it.
        expect(BrowseModeDocument.clickableText(in: [("AXStaticText", pressable), ("AXGroup", pressable), ("AXGroup", plain), ("AXWebArea", plain)]), 0, "the text itself")
        expect(BrowseModeDocument.clickableText(in: [("AXStaticText", plain), ("AXGroup", pressable), ("AXGroup", plain), ("AXWebArea", plain)]), 1, "the group holding it")
        expect(BrowseModeDocument.clickableText(in: [("AXStaticText", plain), ("AXGroup", plain), ("AXWebArea", plain)]), nil, "a paragraph: nothing to activate")
        expect(BrowseModeDocument.clickableText(in: [("AXStaticText", plain), ("AXWebArea", pressable)]), nil, "never the page itself")
        expect(BrowseModeDocument.clickableText(in: Array(repeating: ("AXGroup", plain), count: 6) + [("AXGroup", pressable)]), nil, "no more than six up")
        expect(BrowseModeDocument.clickableText(in: []), nil, "nothing at the reading position")
    }
    test("speech: the same focus twice is said once, another row with the same words is said") {
        check(Speech.focusRepeated(words: "12, A1", last: "12, A1", after: 0.1, anotherRow: false), "the same focus reported twice")
        check(!Speech.focusRepeated(words: "Your order, 09:16", last: "Your order, 09:16", after: 0.1, anotherRow: true), "two copies of a message, one above the other")
        check(!Speech.focusRepeated(words: "12, A1", last: "12, A1", after: 0.6, anotherRow: false), "after half a second it is said again")
        check(!Speech.focusRepeated(words: "13, A2", last: "12, A1", after: 0.1, anotherRow: false), "other words")
    }
    test("browse mode: a menu button is pressed by Space, a role the app's module names by Return, the rest by the press") {
        expect(BrowseModeDocument.keyboardPress(role: "AXPopUpButton", moduleRoles: []), .space, "a pop-up button in any app")
        expect(BrowseModeDocument.keyboardPress(role: "AXMenuButton", moduleRoles: ["AXButton"]), .space, "a menu button keeps Space where buttons take Return")
        expect(BrowseModeDocument.keyboardPress(role: "AXButton", moduleRoles: ["AXButton"]), .returnKey, "a button in an app whose module names buttons")
        expect(BrowseModeDocument.keyboardPress(role: "AXButton", moduleRoles: []), nil, "a button anywhere else: the press")
        expect(BrowseModeDocument.keyboardPress(role: "AXLink", moduleRoles: ["AXButton"]), nil, "a link in that app: the press")
        expect(AppModule(pid: 0, bundleIdentifier: "test.other", appName: "Public other app").rolesPressedByKeyboard, [], "no app's buttons go by the keyboard unless its module says so")
    }
    test("browse mode: NVDA's comma keys parse") {
        check(KeyboardGesture(identifier: "kb:,") != nil, "comma")
        check(KeyboardGesture(identifier: "kb:shift+,") != nil, "shift comma")
        check(BrowseModeDocument.quickNav.map(\.key).sorted() == ["1","2","3","4","5","6","7","8","9","a","b","c","d","e","f","g","h","i","k","l","m","n","o","p","q","r","s","t","u","v","w","x"], "every NVDA quick key has a letter")
        // VoiceOver's own single-key Quick Nav (its defaults on the Mac), letter by letter.
        let vo = Dictionary(uniqueKeysWithValues: BrowseModeDocument.voiceOverQuickNav.map { ($0.key, $0.name) })
        expect(vo["l"], "Link"); expect(vo["x"], "List"); expect(vo["c"], "CheckBox"); expect(vo["d"], "DifferentItem")
        expect(vo["f"], "TextField"); expect(vo["j"], "Control"); expect(vo["m"], "SameLevelHeading"); expect(vo["n"], "Landmark")
        expect(vo["r"], "RadioGroup"); expect(vo["h"], "Heading"); expect(vo["k"], nil, "K isn't VoiceOver's")
    }
    let t = "Home News Sport\nThe big story\nA lot happened today, and here it is.\nMore Next Previous\nThat was the news.\n" as NSString
    func r(_ s: String) -> NSRange { t.range(of: s) }
    let nav = AXReplay.element(11), h = AXReplay.element(12), p1 = AXReplay.element(13), more = AXReplay.element(14), p2 = AXReplay.element(15)
    func line(_ s: String, _ e: AXUIElement) -> WebBuffer.Line { WebBuffer.Line(start: r(s).location, end: r(s).location + r(s).length + 1, element: e, entering: [e], isControl: false, fields: [], hasBreak: true) }
    let lines = [line("Home News Sport", nav), line("The big story", h), line("A lot happened today, and here it is.", p1),
                 line("More Next Previous", more), line("That was the news.", p2)]
    let segs = ["Home", "News", "Sport", "More", "Next", "Previous"].map { w in WebBuffer.Segment(start: r(w).location, end: r(w).location + r(w).length, element: AXReplay.element(20), isLink: true) }
    func find(_ from: Int, _ fwd: Bool, _ k: WebBuffer.TextKind) -> Int? { WebBuffer.findText(lines: lines, segments: segs, text: t, from: from, forward: fwd, kind: k)?.offset }
    test("browse mode P: the next paragraph skips links and short headings") {
        expect(find(0, true, .paragraph), r("A lot happened").location)
        expect(find(r("A lot happened").location, true, .paragraph), r("That was the news.").location)
        expect(find(r("That was").location, false, .paragraph), r("A lot happened").location)
        expect(find(r("That was").location, true, .paragraph), nil, "none after the last")
    }
    test("browse mode N: the text after a block of links") {
        expect(find(0, true, .afterLinks), r("The big story").location, "from the link bar")
        expect(find(r("A lot happened").location, true, .afterLinks), r("That was the news.").location, "over the next links")
        expect(find(r("That was").location, false, .afterLinks), r("The big story").location, "back: the text before, after links")
    }
    test("a file dialog's service counts as the app in front it serves") {
        let svc = "com.apple.appkit.xpc.openAndSavePanelService"
        check(AXHandler.servesPanel(helperBundle: svc, helperName: "Open and Save Panel Service (TextEdit)", frontName: "TextEdit"), "TextEdit's dialog, TextEdit in front")
        check(AXHandler.servesPanel(helperBundle: svc, helperName: "Open and Save Panel Service (Safari)", frontName: "Safari"), "Safari's browse for file")
        check(!AXHandler.servesPanel(helperBundle: svc, helperName: "Open and Save Panel Service (TextEdit)", frontName: "Safari"), "another app's dialog left behind")
        check(!AXHandler.servesPanel(helperBundle: svc, helperName: "Open and Save Panel Service (TextEdit)", frontName: "Edit"), "a front app whose name is only the end of another's")
        check(!AXHandler.servesPanel(helperBundle: "com.apple.TextInputUI.xpc.CursorUIViewService", helperName: "Cursor (TextEdit)", frontName: "TextEdit"), "any other service stays ignored")
        check(!AXHandler.servesPanel(helperBundle: svc, helperName: nil, frontName: "TextEdit"), "a service without a name")
        check(!AXHandler.servesPanel(helperBundle: svc, helperName: "Open and Save Panel Service ()", frontName: ""), "no app in front")
    }
}
