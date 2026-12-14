// SPDX-License-Identifier: GPL-3.0-or-later
import TurnOverCore

func menuAnywhereTests() {
    test("MenuAnywhere: a pending claim belongs to one app and one opening of the layer") {
        let claim = MenuLayerClaim(pid: 10, keys: ["m", "s"])
        check(claim.isForApp(10), "keys can run in the app where the layer opened")
        check(!claim.isForApp(20), "the claim cannot run in a different app")
        check(!claim.isForApp(nil), "the claim cannot run without a front app")
        check(claim != MenuLayerClaim(pid: 10, keys: ["m", "s"]), "a queued key from an old claim cannot run in a new one")
    }

    test("MenuAnywhere: the VoiceOver list only names shortcuts that the layer claims") {
        let claim = MenuLayerClaim(pid: 10, keys: ["s", "n", "m", "list", "escape"])
        expect(claim.listedKeys(in: ["m", "s", "e", "/"]), ["m", "s"], "unclaimed shortcuts are omitted and list order is kept")
    }

    test("MenuAnywhere: each keyboard style has a direct key with either reader leading") {
        let styles = MenuLayerKeys.keyboardStyles
        check(styles == ["j": .jaws, "v": .voiceOver, "n": .nvda], "direct keyboard selections")
        let claim = MenuLayerClaim(pid: 10, keys: ["s", "k", "j", "v", "n", "m", "c"])
        let listed = claim.listedKeys(in: MenuLayerKeys.listOrder)
        expect(listed, ["m", "s", "j", "v", "n", "c"], "menu, app selection, three styles and copy, without aliases")
        expect(claim.listedKeys(in: MenuLayerKeys.visibleKeys(installed: [])), ["m", "s", "v", "c"])
        expect(claim.listedKeys(in: MenuLayerKeys.visibleKeys(installed: [.nvda])), ["m", "s", "v", "n", "c"])
        expect(claim.listedKeys(in: MenuLayerKeys.visibleKeys(installed: [.jaws])), ["m", "s", "j", "v", "c"])
        expect(claim.listedKeys(in: MenuLayerKeys.visibleKeys(installed: [.nvda, .jaws])), listed)
        check(Set(MenuLayerKeys.listOrder).count == MenuLayerKeys.listOrder.count, "no duplicate keys")
    }
}
