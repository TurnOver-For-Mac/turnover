// SPDX-License-Identifier: GPL-3.0-or-later
import TurnOverCore

func turnOverMenuTests() {
    test("This App menu: Return chooses the opposite of the reader shown") {
        let menu = TurnOverMenu.shared
        let savedReadsApp = menu.readsApp, savedSwitchReader = menu.switchReader
        defer { menu.readsApp = savedReadsApp; menu.switchReader = savedSwitchReader }

        var requested: [Bool] = []
        menu.switchReader = { requested.append($0) }
        for shownTurnOver in [true, false] {
            menu.readsApp = { _ in shownTurnOver }
            let item = menu.thisAppReaderItem(name: "Example", bundle: "com.example.app")
            check(item.title.contains(shownTurnOver ? "TurnOver" : "VoiceOver"), "the item names its reader")
            menu.readsApp = { _ in !shownTurnOver }
            guard case .action(let run) = item.kind else { check(false, "Return runs a switch action"); return }
            run()
        }
        expect(requested, [false, true], "the displayed reader determines the destination in both directions")
    }
}
