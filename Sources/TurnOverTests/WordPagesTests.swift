// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func wordPagesTests() {
    test("Word pages: a page is said when the caret reaches another, forwards and back (2 Dec 2026)") {
        expect(WordPages.pageToSay(last: 2, now: 3, sameWindow: true), 3, "on to the next page")
        expect(WordPages.pageToSay(last: 3, now: 2, sameWindow: true), 2, "back to the previous page")
        expect(WordPages.pageToSay(last: 3, now: 3, sameWindow: true), nil, "the same page")
        expect(WordPages.pageToSay(last: nil, now: 1, sameWindow: true), nil, "the first page read")
        expect(WordPages.pageToSay(last: 4, now: 1, sameWindow: false), nil, "another document's window")
    }
    test("Word pages: a selection is read on the page of the character selected or let go (4 Dec 2026)") {
        // Page 4 ends at 12821 (its paragraph mark at 12820); page 5 starts there.
        expect(WordPages.selectionOffset(before: (12819, 12820), start: 12819, end: 12821), 12820, "Shift Right over page 4's paragraph mark: page 4")
        expect(WordPages.selectionOffset(before: (12819, 12821), start: 12819, end: 12822), 12821, "Shift Right over page 5's first letter: page 5")
        expect(WordPages.selectionOffset(before: (12819, 12822), start: 12819, end: 12821), 12821, "Shift Left letting go of page 5's first letter: page 5")
        expect(WordPages.selectionOffset(before: (12821, 12830), start: 12820, end: 12830), 12820, "Shift Left over page 4's paragraph mark: page 4")
        expect(WordPages.selectionOffset(before: (12820, 12830), start: 12821, end: 12830), 12820, "Shift Right letting go of page 4's paragraph mark: page 4")
    }
}
