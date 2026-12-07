// SPDX-License-Identifier: GPL-3.0-or-later
// A Finder list that is reloading is not called empty (17 Nov 2026). Logic evidence only: the timing against
// Finder's real reload is for the owner's ear.
import Foundation
import TurnOverCore

func listReloadTests() {
    test("list selection: a newer key ends either wait while the app is still silent") {
        guard let next = KeyboardGesture(identifier: "kb:downArrow") else { check(false, "Down Arrow gesture"); return }
        for limit in [0.3, 0.5] {
            let keysAtStart = ScriptHandler.keysArrivedCount
            var looks = 0
            check(SelectableList.waitForSelection(limit: limit, keysAtStart: keysAtStart) {
                looks += 1
                ScriptHandler.noteKeyArrived(next)
                return false
            }, "give way to the key without selection news")
            expect(looks, 1, "stop looking on the next poll")
        }
    }

    test("list selection: a late event ends the wait, and an app that stays silent times out") {
        let keysAtStart = ScriptHandler.keysArrivedCount
        var looks = 0
        check(SelectableList.waitForSelection(limit: 0.3, keysAtStart: keysAtStart) {
            looks += 1
            return looks == 3
        }, "an event arrived after two missed looks")
        check(!SelectableList.waitForSelection(limit: 0.01, keysAtStart: keysAtStart) { false }, "no key or event arrived")
    }

    test("list reload: its own news or its rows coming back is not empty; nothing within the limit is") {
        expect(SelectableList.settleReload(limit: 0.05, eventPending: { true }, rowsBack: { false }), .event, "a selection or focus event")
        expect(SelectableList.settleReload(limit: 0.05, eventPending: { false }, rowsBack: { true }), .rows, "the rows came back")
        var looks = 0
        expect(SelectableList.settleReload(limit: 0.5, eventPending: { false }, rowsBack: { looks += 1; return looks >= 3 }), .rows, "rows after a few looks")
        expect(SelectableList.settleReload(limit: 0.03, eventPending: { false }, rowsBack: { false }), .empty, "nothing came: empty")
    }
}
