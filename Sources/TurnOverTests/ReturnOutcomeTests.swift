// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func returnOutcomeTests() {
    func outcome(length: (Int, Int), caret: (Int, Int)) -> ReturnOutcome {
        ReturnOutcome.decide(lengthBefore: length.0, lengthAfter: length.1, caretBefore: caret.0, caretAfter: caret.1)
    }

    test("Return outcome: a line made at the end, in the middle and at the start of the text is a new line") {
        for caret in [10, 5, 0] { expect(outcome(length: (10, 11), caret: (caret, caret + 1)), .newLine, "caret \(caret)") }
        expect(outcome(length: (0, 1), caret: (0, 1)), .newLine, "and in an empty field")
    }

    test("Return outcome: shorter text with the caret back where it was or before it was sent (Claude's prompt, a chat box)") {
        expect(outcome(length: (11, 0), caret: (11, 0)), .sentText)
        expect(outcome(length: (11, 1), caret: (11, 0)), .sentText, "an emptied prompt that keeps a line break")
        expect(outcome(length: (11, 0), caret: (0, 0)), .sentText, "sent with the caret at the start of the text")
        expect(outcome(length: (40, 12), caret: (33, 12)), .sentText, "a field that keeps some text after sending")
    }

    test("Return outcome: shorter text with the caret further on is a line made (Mail's message body, 3 Dec 2026)") {
        // 17:15:03: the length read shorter 67 ms after Return although a line had been made. The old rule looked only
        // at the length and called it a send, so nothing was said of the new line.
        expect(outcome(length: (412, 398), caret: (120, 121)), .newLine)
    }

    test("Return outcome: Return typed over a selection is a line made, though the text is shorter") {
        // "one two three" with "two three" selected, from 4: the selection goes and one line break comes.
        expect(outcome(length: (13, 5), caret: (4, 5)), .newLine)
        expect(outcome(length: (13, 1), caret: (0, 1)), .newLine, "everything selected, in an editor")
        expect(outcome(length: (13, 0), caret: (0, 0)), .sentText, "everything selected, in a chat box that sends")
    }

    test("Return outcome: an empty field has nothing to send") {
        expect(outcome(length: (0, 0), caret: (0, 0)), .newLine)
    }

    test("Return outcome: where the caret's place cannot be read (0 both times) the length decides, as it did before") {
        expect(outcome(length: (11, 0), caret: (0, 0)), .sentText)
        expect(outcome(length: (11, 12), caret: (0, 0)), .newLine)
    }

    test("Return outcome: known limit, a field that shows placeholder text after sending still reads as a line") {
        // As before 4 Dec 2026: the text is no shorter, so it is not called a send. The log line gives the lengths and
        // the caret's places, so that a real case can be told apart when one is found.
        expect(outcome(length: (5, 7), caret: (5, 0)), .newLine)
    }
}
