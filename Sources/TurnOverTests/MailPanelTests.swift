// SPDX-License-Identifier: GPL-3.0-or-later
// Mail's Save Attachments panel (17 Nov 2026): Mail's own keys stay out of sheets, dialogs and the Open and Save panel.
// Logic evidence only: the decision from the focus's ancestors, not Mail's real tree, which only a live check shows.
import Foundation
import TurnOverCore
import AXFixtures

func mailPanelTests() {
    test("Mail settings: quick Tab and Shift Tab continue from the last requested control") {
        let focus = API.focusObject, ancestors = API.focusAncestors, document = API.focusTreeInterceptor
        let watchers = InputManager.passThroughWatchers
        let schedule = SettingsPanePlugin.scheduleFocusCheck
        var focusChecks: [@MainActor () -> Void] = []
        SettingsPanePlugin.scheduleFocusCheck = { _, check in focusChecks.append(check) }
        let plugin = SettingsPanePlugin()
        defer {
            SettingsPanePlugin.scheduleFocusCheck = schedule
            InputManager.passThroughWatchers = watchers
            API.setFocusObject(focus, ancestors: ancestors, interceptor: document)
            AXReplay.unload()
        }
        let controls: [AXFixture.Node] = ["AXButton", "AXPopUpButton", "AXTable", "AXCheckBox"].enumerated().map { index, role in
            .init(id: index + 1, attrs: [
                "AXRole": .string(role), "AXParent": .element(0),
                "AXPosition": .point(20, Double(index) * 30), "AXSize": .size(100, 20)
            ])
        }
        AXReplay.load(.init(app: "Mail", bundle: "com.apple.mail", recorded: "synthetic", root: 0, application: nil, focus: 4, nodes: controls + [
            .init(id: 0, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Accounts"), "AXChildren": .elements([1, 2, 3, 4, 5])]),
            .init(id: 5, attrs: ["AXRole": .string("AXToolbar"), "AXChildren": .elements([6, 7])]),
            .init(id: 6, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Accounts")]),
            .init(id: 7, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("General")])
        ]))
        API.setFocusObject(ObjectFactory.make(AXReplay.element(4)), ancestors: [])
        let previous = KeyboardGesture(identifier: "kb:shift+tab")!
        let next = KeyboardGesture(identifier: "kb:tab")!
        let moveBack = plugin.script(named: "settings_previous")
        moveBack?.handler(previous)
        moveBack?.handler(previous)
        plugin.script(named: "settings_next")?.handler(next)
        focusChecks.first?()
        expect(AXReplay.id(of: API.focusObject?.element), 4, "the first request for the table cannot settle a newer request for it")
        for _ in 0..<3 {
            moveBack?.handler(previous)
        }
        expect(AXReplay.sets.filter { $0.attribute == "AXFocused" }.map(\.id), [3, 2, 3, 2, 1, 6],
               "the requests step past the old checkbox, reverse direction, then return to the selected tab")
        for checkFocus in focusChecks { checkFocus() }
        expect(AXReplay.id(of: API.focusObject?.element), 4, "the previous focus checks have no effect after leaving the pane")
    }

    test("Mail: the Open and Save panel's file list is not Mail's mailbox list") {
        let service = MailAppModule.panelServiceBundle
        // The panel's outline as it arrived through Mail's observer: its application ancestor is the panel service.
        check(MailAppModule.isOutsideMailsOwnContent(ancestorRoles: [.scrollPane, .window, .application], ownerBundle: service),
              "an outline drawn by the panel service")
        // The same outline, its ancestors running through Mail's sheet.
        check(MailAppModule.isOutsideMailsOwnContent(ancestorRoles: [.scrollPane, .sheet, .window, .application], ownerBundle: "com.apple.mail"),
              "anything inside a sheet")
        check(MailAppModule.isOutsideMailsOwnContent(ancestorRoles: [.groupBox, .dialog, .application], ownerBundle: "com.apple.mail"),
              "a dialog of Mail's own (its Tab is the dialog's)")
        check(!MailAppModule.isOutsideMailsOwnContent(ancestorRoles: [.scrollPane, .splitPane, .window, .application], ownerBundle: "com.apple.mail"),
              "Mail's mailbox list in its viewer window keeps Mail's keys")
        check(!MailAppModule.isOutsideMailsOwnContent(ancestorRoles: [.groupBox, .scrollPane, .window, .application], ownerBundle: "com.apple.WebKit.WebContent"),
              "a message body drawn by WebKit is Mail's own content")
        check(!MailAppModule.isOutsideMailsOwnContent(ancestorRoles: [], ownerBundle: nil), "no ancestors known: Mail's keys as before")
    }
}
