// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func pagesPageReadingTests() {
    test("Pages pages: Right on the Mac says the page of what it passed over, every other key the caret's (4 Dec 2026)") {
        let right = KeyboardGesture(identifier: "kb:rightArrow")!, optionRight = KeyboardGesture(identifier: "kb:option+rightArrow")!
        expect(PagesPageReading.readsBack(key: right, macKeys: true), true, "Right reads the character it passed over")
        expect(PagesPageReading.readsBack(key: optionRight, macKeys: true), true, "Option Right reads the word it passed over")
        expect(PagesPageReading.readsBack(key: right, macKeys: false), false, "the Windows keys read the character after the caret")
        for other in ["kb:shift+rightArrow", "kb:command+rightArrow", "kb:leftArrow", "kb:option+leftArrow", "kb:downArrow"] {
            expect(PagesPageReading.readsBack(key: KeyboardGesture(identifier: other)!, macKeys: true), false, other)
        }
        // Page 1 is 0..<12, its paragraph mark at 11; page 2 starts at 12.
        expect(PagesPageReading.offset(caret: 12, readsBack: true), 11, "Right over the paragraph mark ending page 1: still page 1")
        expect(PagesPageReading.offset(caret: 13, readsBack: true), 12, "the next Right, over page 2's first letter: page 2")
        expect(PagesPageReading.offset(caret: 11, readsBack: false), 11, "Left onto the paragraph mark: page 1")
        expect(PagesPageReading.offset(caret: 0, readsBack: true), 0, "never before the story's start")
    }
    test("Pages pages: a selection is read on the page of its end that moved (4 Dec 2026)") {
        // Page 1 is 0..<12, page 2 from 12.
        expect(PagesPageReading.selectionOffset(before: (5, 11), start: 5, end: 12), 11, "Shift Right over page 1's paragraph mark: page 1")
        expect(PagesPageReading.selectionOffset(before: (5, 12), start: 5, end: 13), 12, "Shift Right over page 2's first letter: page 2")
        expect(PagesPageReading.selectionOffset(before: (13, 20), start: 12, end: 20), 12, "Shift Left over page 2's first letter: page 2")
        expect(PagesPageReading.selectionOffset(before: (12, 20), start: 11, end: 20), 11, "Shift Left over page 1's paragraph mark: page 1")
        expect(PagesPageReading.selectionOffset(before: (5, 13), start: 5, end: 12), 12, "Shift Left letting go of page 2's first letter: page 2")
        expect(PagesPageReading.selectionOffset(before: (11, 20), start: 12, end: 20), 11, "Shift Right letting go of page 1's paragraph mark: page 1")
        expect(PagesPageReading.selectionOffset(before: nil, start: 5, end: 14), 13, "no selection before: its last character")
    }
    test("Pages pages: the end of a line is read on the page of its last character (4 Dec 2026)") {
        expect(PagesPageReading.endsLine(key: KeyboardGesture(identifier: "kb:command+rightArrow")!, macKeys: true), true, "Command-Right with the VoiceOver style")
        expect(PagesPageReading.endsLine(key: KeyboardGesture(identifier: "kb:command+rightArrow")!, macKeys: false), false, "Command-Right with the NVDA and JAWS styles")
        expect(PagesPageReading.endsLine(key: KeyboardGesture(identifier: "kb:end")!, macKeys: false), false, "End with the NVDA and JAWS styles")
        expect(PagesPageReading.endsLine(key: KeyboardGesture(identifier: "kb:rightArrow")!, macKeys: true), false, "Right")
        expect(PagesPageReading.offset(caret: 12, readsBack: false, lineEndAfter: "t"), 11, "the end of page 1's last line: page 1")
        expect(PagesPageReading.offset(caret: 12, readsBack: false, lineEndAfter: "\n"), 12, "an empty line at the top of page 2: page 2")
    }
}
