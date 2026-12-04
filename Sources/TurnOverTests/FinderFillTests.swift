// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func finderFillTests() {
    test("Finder fill wait: a list with rows at the first look is not waited for") {
        var looks = 0
        let outcome = FinderRows.settleEmptyList(limit: 0.5) { looks += 1; return false }
        expect(outcome, .notEmpty)
        expect(looks, 1, "one look, no wait")
    }

    test("Finder fill wait: a list that reads empty and then fills is said after the rows (3 Dec 2026)") {
        var looks = 0
        let outcome = FinderRows.settleEmptyList(limit: 1.0) { looks += 1; return looks < 4 }
        expect(outcome, .filled)
        expect(looks, 4)
    }

    test("Finder fill wait: a truly empty folder is empty, after no more than the limit") {
        let began = Date()
        let outcome = FinderRows.settleEmptyList(limit: 0.1) { true }
        expect(outcome, .empty)
        let took = Date().timeIntervalSince(began)
        check(took >= 0.1 && took < 0.5, "waited about the limit, took \(took)")
    }

    test("Finder fill wait: another key ends the wait at once, with the list still empty") {
        var asked = 0
        let began = Date()
        let outcome = FinderRows.settleEmptyList(limit: 2.0, isEmpty: { true }, giveWay: { asked += 1; return asked >= 3 })
        expect(outcome, .gaveWay)
        expect(asked, 3, "asked before each later look")
        check(Date().timeIntervalSince(began) < 0.5, "did not wait out the limit")
    }

    test("Finder fill wait: a key already pressed gives way before the list is looked at again") {
        var looks = 0
        let outcome = FinderRows.settleEmptyList(limit: 2.0, isEmpty: { looks += 1; return true }, giveWay: { true })
        expect(outcome, .gaveWay)
        expect(looks, 1, "only the first look")
    }
}
