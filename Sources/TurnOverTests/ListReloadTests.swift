// SPDX-License-Identifier: GPL-3.0-or-later
// A Finder list that is reloading is not called empty (17 Nov 2026). Logic evidence only: the timing against
// Finder's real reload is for the owner's ear.
import Foundation
import ApplicationServices
import AXFixtures
import TurnOverCore

func listReloadTests() {
    test("list reload: its own news or its rows coming back is not empty; nothing within the limit is") {
        expect(SelectableList.settleReload(limit: 0.05, eventPending: { true }, rowsBack: { false }), .event, "a selection or focus event")
        expect(SelectableList.settleReload(limit: 0.05, eventPending: { false }, rowsBack: { true }), .rows, "the rows came back")
        var looks = 0
        expect(SelectableList.settleReload(limit: 0.5, eventPending: { false }, rowsBack: { looks += 1; return looks >= 3 }), .rows, "rows after a few looks")
        expect(SelectableList.settleReload(limit: 0.03, eventPending: { false }, rowsBack: { false }), .empty, "nothing came: empty")
        expect(SelectableList.settleReload(limit: 0.05, superseded: { true }, eventPending: { false },
                                           rowsBack: { looks += 1; return true }), .superseded, "a newer key ends the wait")
        expect(looks, 3, "the old wait does not ask for the rows again")
    }
    test("list arrows: newer input ends the selection wait without sending an extra arrow") {
        let poster = KeyboardGesture.poster
        defer { KeyboardGesture.poster = poster; AXReplay.unload() }
        AXReplay.load(.init(app: "Lists", bundle: "test.list", recorded: "synthetic", root: 1, application: nil, focus: nil, nodes: [
            .init(id: 1, attrs: ["AXRole": .string("AXTable"), "AXRows": .elements([2, 3]), "AXSelectedRows": .elements([2])]),
            .init(id: 2, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(1)]),
            .init(id: 3, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(1)]),
        ]))
        let list = SelectableList(element: AXReplay.element(1))
        let down = KeyboardGesture(identifier: "kb:downArrow")!
        let up = KeyboardGesture(identifier: "kb:upArrow")!
        let sent = Locked<[String]>([])
        KeyboardGesture.poster = { key in
            sent.lock.withLock { sent.unsafeValue.append(key.identifier) }
            if key.identifier == down.identifier { ScriptHandler.noteKeyArrived(up) }
        }
        let start = Date()
        list.script(named: "list_downArrow")?.handler(down)
        check(Date().timeIntervalSince(start) < 0.2, "the old arrow gives way without a 300 ms wait")
        list.script(named: "list_upArrow")?.handler(up)
        expect(sent.value, [down.identifier, up.identifier], "both native arrows are sent once, in order")
        check(AXReplay.element(1).elements(kAXSelectedRowsAttribute).first?.isSame(AXReplay.element(2)) == true,
              "the first-row selection is preserved")
    }
}
