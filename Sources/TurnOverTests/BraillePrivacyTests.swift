// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import AXFixtures

func braillePrivacyTests() {
    test("braille privacy: mixed display-key diagnostics never contain typed dot values") {
        for name in ["dot1", "dot1+dot2+thumb2", "joystickUp+dot8", "dot3+space+thumb4"] {
            expect(Braille.diagnosticKeyName(name), "(a braille input chord)")
        }
        for name in ["SCRBraille.panLeft", "joystickUp", "d1+d2", "thumb2", "routing4"] {
            expect(Braille.diagnosticKeyName(name), name, "non-typing command names remain useful")
        }
    }

    test("speech privacy: failed private speech cannot be repeated, copied or shown by the speech-output display") {
        let savedConfig = config, mode = Speech.mode, history = Speech.history.value
        let flag = Speech.voiceOverEnabledForOutput, coexist = Speech.coexistingForOutput
        let output = Speech.outputTestDriver, enqueue = Speech.enqueueTestDriver, clipboard = Speech.writeLastPhraseToClipboard
        defer {
            config = savedConfig; Speech.mode = mode; Speech.history.value = history
            Speech.voiceOverEnabledForOutput = flag; Speech.coexistingForOutput = coexist
            Speech.outputTestDriver = output; Speech.enqueueTestDriver = enqueue; Speech.writeLastPhraseToClipboard = clipboard
        }
        var heard: [String] = []
        var copied: [String] = []
        Speech.outputTestDriver = { phrase, _, completion in heard.append(phrase); completion?(true) }
        Speech.enqueueTestDriver = nil
        Speech.voiceOverEnabledForOutput = { false }; Speech.coexistingForOutput = { false }
        Speech.writeLastPhraseToClipboard = { copied.append($0) }
        Speech.mode = .off
        Speech.speakPrivate("PRIVATE_LAST_PHRASE")
        expect(Speech.lastRaw, "")
        expect(Speech.lastSpoken, "")
        check(!Speech.history.value.contains { $0.text.contains("PRIVATE_LAST_PHRASE") }, "even failed delivery leaves no private history")

        config.braille.mode = "speechOutput"
        let display = PrivacyTestDisplay()
        Braille.attach(display)
        defer { Braille.detach(display) }
        check(display.frames.last?.allSatisfy { $0 == 0 } == true, "the later speech-output refresh has no private cells")
        Speech.mode = .talk
        config.general.keyboardStyle = "mac"
        let voiceOver = VoiceOverKeysPlugin()
        guard let voKey = KeyboardGesture(identifier: "kb:turnover+z"),
              let voRepeat = voiceOver.script(for: voKey),
              let nvdaKey = KeyboardGesture(identifier: "kb:turnover+shift+z"),
              let nvdaRepeat = GlobalCommands.shared.script(named: "repeatLastSpoken") else {
            return Harness.fail("Repeat Last commands must be registered")
        }
        voRepeat.handler(voKey)
        config.general.keyboardStyle = "windows"
        nvdaRepeat.handler(nvdaKey)
        Speech.copyLastSpoken()
        expect(heard, ["Private speech cannot be repeated", "Private speech cannot be repeated", "Private speech cannot be copied"])
        expect(copied, [], "Copy Last leaves the clipboard alone")
        expect(Speech.lastRaw, "", "confirmation does not replace the protected phrase")
        expect(Speech.lastSpoken, "")
    }

    test("braille privacy: contracted words are typed and echoed privately") {
        withBrailleInput { output in
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [1, 2], space: false)
            expect(BrailleInput.pending, [1, 3])
            check(output.spoken.isEmpty, "word echo waits for the word to end")
            BrailleInput.chord(dots: [], space: true)
            expect(output.typed.value, ["ab", " "])
            expect(output.spoken.map(\.text), ["ab"])
            check(output.spoken.allSatisfy(\.isPrivate), "typed words are excluded from logs and speech history")
            expect(BrailleInput.pending, [])
            Speech.speakText("public notice")
            expect(output.spoken.last?.isPrivate, false, "typing does not make later speech private")
        }
    }

    test("braille privacy: contracted characters and deleted cells are echoed privately") {
        withBrailleInput { output in
            config.braille.inputEcho = "characters"
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [7], space: false)
            expect(output.spoken.map(\.text), ["a", "deleted a"])
            check(output.spoken.allSatisfy(\.isPrivate), "characters and deleted cells are private")
            expect(output.typed.value, [])
            expect(BrailleInput.pending, [])
        }
    }

    test("braille privacy: uncontracted character and word echo is private") {
        withBrailleInput { output in
            config.braille.contractedInput = false
            config.braille.inputEcho = "both"
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [1, 2], space: false)
            BrailleInput.chord(dots: [], space: true)
            expect(output.typed.value, ["a", "b", " "])
            expect(output.spoken.map(\.text), ["a", "b", "ab"])
            check(output.spoken.allSatisfy(\.isPrivate), "every part of typing echo is private")
        }
    }

    test("braille privacy: deleting a pending password cell never translates or speaks it") {
        for echo in ["both", "off"] {
            withBrailleInput(secure: true) { output in
                config.braille.inputEcho = echo
                BrailleInput.chord(dots: [1], space: false)
                BrailleInput.chord(dots: [1, 2], space: false)
                BrailleInput.chord(dots: [7], space: false)
                expect(BrailleInput.pending, [1], "only the last cell was removed")
                check(output.translations.isEmpty, "password cells are not translated for echo or deletion")
                check(output.spoken.isEmpty, "password deletion is silent even with echo set to \(echo)")
                BrailleInput.chord(dots: [], space: true)
                expect(output.typed.value, ["a", " "], "the surviving cell is still typed")
                check(output.spoken.isEmpty, "committing a password word does not echo it")
                expect(BrailleInput.pending, [])
            }
        }
    }

    test("braille privacy: uncontracted password typing remains silent") {
        withBrailleInput(secure: true) { output in
            config.braille.contractedInput = false
            config.braille.inputEcho = "both"
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [1, 2], space: false)
            BrailleInput.chord(dots: [], space: true)
            expect(output.typed.value, ["a", "b", " "])
            check(output.spoken.isEmpty, "neither password letters nor the word are echoed")
        }
    }

    test("braille privacy: an unrecognised space chord still types without public echo") {
        for secure in [false, true] {
            withBrailleInput(secure: secure) { output in
                BrailleInput.chord(dots: [2, 3, 4, 6], space: true)
                expect(output.typed.value, ["x", " "])
                expect(output.spoken.map(\.text), secure ? [] : ["x"])
                check(output.spoken.allSatisfy(\.isPrivate), "fallback typing uses the private echo path")
                expect(BrailleInput.pending, [])
            }
        }
    }

    test("braille privacy: a late space still finishes the typed word without public echo") {
        for secure in [false, true] {
            withBrailleInput(secure: secure) { output in
                BrailleInput.chord(dots: [1], space: false)
                // Space with dot 1 normally navigates. Once typing has started, a late space finishes the word.
                BrailleInput.chord(dots: [1], space: true, spaceLate: true)
                expect(output.typed.value, ["aa", " "])
                expect(output.spoken.map(\.text), secure ? [] : ["aa"])
                check(output.spoken.allSatisfy(\.isPrivate), "late-space typing uses the private echo path")
                expect(output.keys.value, [], "the navigation command was not sent")
            }
        }
    }
    test("braille input: focus changes clear the old correction even when fields share a prefix") {
        for firstDots: Set<Int> in [[1], [1, 2]] {
            withBrailleInput { output in
                config.braille.contractedInput = false
                BrailleInput.chord(dots: firstDots, space: false)
                let other = AXReplay.element(2)
                output.liveElement = other
                output.livePid = 200
                API.setFocusObject(ObjectFactory.make(other), ancestors: [])
                BrailleInput.focusChanged()
                BrailleInput.chord(dots: [1], space: false)
                expect(output.keys.value, [], "the existing text in the new field gets no corrective Backspace")
                expect(output.typed.value, [firstDots == [1] ? "a" : "b", "a"], "the first new letter is sent even with a shared prefix")
            }
        }
    }

    test("braille input: delayed focus events cannot send a correction, text or space to a different destination") {
        withBrailleInput { output in
            config.braille.contractedInput = false
            let translate = BrailleInput.backTranslate
            BrailleInput.backTranslate = { cells, contracted in
                if cells.count > 1 {
                    // Changes after the cell's initial focus check but before corrective posting.
                    output.liveElement = AXReplay.element(3)
                    return "z"
                }
                return translate(cells, contracted)
            }
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [1, 2], space: false)
            expect(output.keys.value, [], "no Backspace reached the intervening password field")
            expect(output.typed.value, ["a"], "no replacement reached it either")
            expect(BrailleInput.pending, [])

            config.braille.contractedInput = true
            output.liveElement = AXReplay.element(1)
            BrailleInput.chord(dots: [1], space: false)
            output.livePid = 300  // same AX identity alone is insufficient
            BrailleInput.chord(dots: [], space: true)
            expect(output.typed.value, ["a"], "no pending text or space reached the changed app")
            expect(BrailleInput.pending, [])
        }
    }

    test("braille input: an unchanged caret can correct its own suffix, and a moved caret starts a new prefix") {
        withBrailleInput { output in
            config.braille.contractedInput = false
            var field = "Existing"
            var caret = 8
            BrailleInput.readSelection = { _ in NSRange(location: caret, length: 0) }
            BrailleInput.readText = { _, range in
                let text = field as NSString
                guard NSMaxRange(range) <= text.length else { return nil }
                return text.substring(with: range)
            }
            output.afterCharacter = { character in
                let updated = NSMutableString(string: field)
                updated.insert(String(character), at: caret)
                field = updated as String
                caret += String(character).utf16.count
            }
            output.afterKey = { key in
                guard key == "kb:backspace", caret > 0 else { return }
                let updated = NSMutableString(string: field)
                updated.deleteCharacters(in: NSRange(location: caret - 1, length: 1))
                field = updated as String
                caret -= 1
            }
            let translate = BrailleInput.backTranslate
            BrailleInput.backTranslate = { cells, mode in cells.count > 1 ? "z" : translate(cells, mode) }

            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [1, 2], space: false)
            expect(field, "Existingz", "a verified suffix can still be corrected")
            expect(output.keys.value, ["kb:backspace"])
            caret = 2
            BrailleInput.chord(dots: [1, 2], space: false)
            expect(field, "Exbistingz", "new input keeps the existing text when the caret moved")
            expect(output.keys.value, ["kb:backspace"], "no corrective deletion near the moved caret")
        }
    }

    test("braille input: without an AX selection, a changing translation does not delete existing text") {
        withBrailleInput { output in
            config.braille.contractedInput = false
            let translate = BrailleInput.backTranslate
            BrailleInput.backTranslate = { cells, mode in cells.count > 1 ? "z" : translate(cells, mode) }
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [1, 2], space: false)
            expect(output.typed.value, ["a", "b"])
            expect(output.keys.value, [])
        }
    }

    test("braille input: a focus change between characters aborts the remaining PID-targeted edit") {
        withBrailleInput { output in
            BrailleInput.chord(dots: [1], space: false)
            BrailleInput.chord(dots: [2, 3, 4, 6], space: false)
            output.afterCharacter = { _ in
                output.liveElement = AXReplay.element(3)
                output.livePid = 300
            }
            BrailleInput.chord(dots: [], space: true)
            expect(output.typed.value, ["a"], "the second character and separator are never sent")
            expect(output.destinations, [100], "delivery kept the original process")
            check(output.spoken.isEmpty, "an aborted edit does not echo")
            expect(BrailleInput.pending, [])
        }
    }

    test("braille input: space fallbacks append their cell and assigned commands add no text") {
        for contracted in [false, true] {
            withBrailleInput { output in
                config.braille.contractedInput = contracted
                BrailleInput.chord(dots: [1], space: false)
                BrailleInput.chord(dots: [2, 3, 4, 6], space: true)
                expect(output.typed.value, contracted ? ["ax", " "] : ["a", "x", " "])
                BrailleInput.chord(dots: [1], space: false)
                BrailleInput.chord(dots: [1, 2], space: true, spaceLate: true)
                expect(output.typed.value.suffix(contracted ? 2 : 3).map { $0 }, contracted ? ["ab", " "] : ["a", "b", " "])
                let beforeCommand = output.typed.value
                BrailleInput.chord(dots: [4, 5], space: true)
                expect(output.typed.value, beforeCommand, "the assigned translate command inserts no literal cell or space")
            }
        }
    }

}

private final class BraillePrivacyCapture {
    struct Utterance {
        let text: String
        let isPrivate: Bool
    }
    var spoken: [Utterance] = []
    var translations: [[UInt8]] = []
    var liveElement: AXUIElement?
    var livePid: pid_t = 100
    var destinations: [pid_t] = []
    var afterCharacter: ((Character) -> Void)?
    var afterKey: ((String) -> Void)?
    let typed = Locked<[String]>([])
    let keys = Locked<[String]>([])
}

private func withBrailleInput(secure: Bool = false, _ body: (BraillePrivacyCapture) -> Void) {
    let savedConfig = config, savedSink = Speech.sink, savedMode = Speech.mode
    let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedInterceptor = API.focusTreeInterceptor
    let savedPoster = KeyboardGesture.poster, savedEdit = BrailleInput.postEdit
    let savedSelection = BrailleInput.readSelection, savedText = BrailleInput.readText
    let savedTranslator = BrailleInput.backTranslate, savedHelp = InputManager.isInputHelpActive
    let savedLiveFocus = BrailleInput.liveFocus
    let output = BraillePrivacyCapture()
    let typed = output.typed, keys = output.keys
    // No test can type into a real app, even when an uncontracted correction sends Backspace.
    KeyboardGesture.poster = { keys.value.append($0.identifier) }
    BrailleInput.readSelection = { _ in nil }
    BrailleInput.readText = { _, _ in nil }
    BrailleInput.postEdit = { edit, pid, valid in
        switch edit {
        case .text(let text):
            var sent = ""
            for character in text {
                guard valid() else {
                    if !sent.isEmpty { typed.value.append(sent) }
                    return false
                }
                sent.append(character)
                output.destinations.append(pid)
                output.afterCharacter?(character)
            }
            if !sent.isEmpty { typed.value.append(sent) }
            return true
        case .key(let gesture):
            guard valid() else { return false }
            keys.value.append(gesture.identifier)
            output.destinations.append(pid)
            output.afterKey?(gesture.identifier)
            return true
        }
    }
    Speech.mode = .off
    InputManager.isInputHelpActive = false
    config.braille.contractedInput = true
    config.braille.inputEcho = "words"
    BrailleInput.backTranslate = { cells, _ in
        output.translations.append(cells)
        let letters: [UInt8: String] = [1: "a", 3: "b", 46: "x"]
        return cells.map { letters[$0] ?? "?" }.joined()
    }
    Speech.sink = { _ in }
    BrailleInput.liveFocus = { nil }
    API.setFocusObject(nil, ancestors: [])
    BrailleInput.focusChanged()
    BrailleInput.chord(dots: [], space: true)
    typed.value = []; keys.value = []; output.translations = []

    let fieldAttrs: [String: AXFixture.Value] = [
        "AXRole": .string("AXTextField"), "AXSubrole": .string(secure ? "AXSecureTextField" : "AXTextField"),
        "AXValue": .string(""), "AXFocused": .bool(true), "AXParent": .element(0), "AXWindow": .element(0),
    ]
    let fixture = AXFixture(app: "Braille privacy test", bundle: "test.braille.privacy", recorded: "", root: 0, application: nil, focus: 1, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([1, 2, 3])]),
        .init(id: 1, attrs: fieldAttrs),
        .init(id: 2, attrs: fieldAttrs.merging(["AXValue": .string("Existing text")]) { _, new in new }),
        .init(id: 3, attrs: fieldAttrs.merging(["AXSubrole": .string("AXSecureTextField")]) { _, new in new }),
    ])
    AXReplay.load(fixture)
    defer {
        // Empty both pending and already-typed state while all output still goes to the test's sinks.
        output.afterCharacter = nil; output.afterKey = nil
        API.setFocusObject(nil, ancestors: [])
        BrailleInput.focusChanged()
        config.braille.inputEcho = "off"
        BrailleInput.chord(dots: [], space: true)
        AXReplay.unload()
        API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedInterceptor)
        config = savedConfig; Speech.sink = savedSink; Speech.mode = savedMode
        KeyboardGesture.poster = savedPoster; BrailleInput.postEdit = savedEdit
        BrailleInput.readSelection = savedSelection; BrailleInput.readText = savedText
        BrailleInput.backTranslate = savedTranslator; InputManager.isInputHelpActive = savedHelp
        BrailleInput.liveFocus = savedLiveFocus
    }
    guard let field = AXReplay.focus else { return Harness.fail("the braille fixture has no focus") }
    let object = ObjectFactory.make(field)
    API.setFocusObject(object, ancestors: [])
    output.liveElement = field
    BrailleInput.liveFocus = { output.liveElement.map { (output.livePid, $0) } }
    expect(object.role, secure ? .passwordEdit : .editableText)
    // The sink precedes speech mode and VoiceOver checks. Inspecting its private flag tests the real echo
    // boundary without disabling VoiceOver; an empty-history assertion with speech off would pass unfixed.
    Speech.sink = { output.spoken.append(.init(text: $0, isPrivate: Speech.isPrivateNow)) }
    body(output)
}

private final class PrivacyTestDisplay: BrailleDisplayDriver {
    let name = "Synthetic braille display"
    let cellCount = 20
    var frames: [[UInt8]] = []
    func write(_ cells: [UInt8]) { frames.append(cells) }
    func close() {}
}
