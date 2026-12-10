// SPDX-License-Identifier: GPL-3.0-or-later
// Mail: a mailbox key that chooses the mailbox already shown is read without waiting for a new title (17 Nov 2026).
// Logic evidence only: the learning and the decision, not Mail's real timing, which is for the owner's ear.
import Foundation
import TurnOverCore
import AXFixtures

func mailMailboxKeyTests() {
    test("Mail mailbox keys: Command 1 from Accounts returns Shift Tab to Mail") {
        let mailType: AppModule.Type = MailAppModule.self
        let focus = API.focusObject, ancestors = API.focusAncestors, document = API.focusTreeInterceptor
        let key = InputManager.lastKeyIdentifier, keyAt = InputManager.lastKeyDownAt
        let sink = Speech.sink, watchers = InputManager.passThroughWatchers
        Speech.sink = { _ in }
        AXReplay.load(.init(app: "Mail", bundle: "com.apple.mail", recorded: "synthetic", root: 9010, application: nil, focus: 9011, nodes: [
            .init(id: 9010, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Accounts"), "AXChildren": .elements([9011, 9012])]),
            .init(id: 9011, attrs: ["AXRole": .string("AXTable"), "AXDescription": .string("accounts"), "AXWindow": .element(9010)]),
            .init(id: 9012, attrs: ["AXRole": .string("AXToolbar"), "AXChildren": .elements([9013, 9014])]),
            .init(id: 9013, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Accounts")]),
            .init(id: 9014, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("General")]),
            .init(id: 9020, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Sample inbox"), "AXChildren": .elements([9021, 9022])]),
            .init(id: 9021, attrs: ["AXRole": .string("AXTable"), "AXDescription": .string("messages"), "AXWindow": .element(9020)]),
            .init(id: 9022, attrs: ["AXRole": .string("AXOutline"), "AXWindow": .element(9020)])
        ]))
        let settingsType: GlobalPlugin.Type = SettingsPanePlugin.self
        let settings = settingsType.init()
        let accounts = ObjectFactory.make(AXReplay.element(9011))
        let messages = ObjectFactory.make(AXReplay.element(9021))
        let mail = mailType.init(pid: messages.pid, bundleIdentifier: "com.apple.mail", appName: "Mail")
        defer {
            InputManager.lastKeyIdentifier = key
            InputManager.lastKeyDownAt = keyAt
            InputManager.passThroughWatchers = watchers
            API.setFocusObject(focus, ancestors: ancestors, interceptor: document)
            mail.handleEvent(Event(.gainFocus, accounts), next: {})
            Speech.sink = sink
            AXReplay.unload()
        }

        let tab = KeyboardGesture(identifier: "kb:tab")!
        let previous = KeyboardGesture(identifier: "kb:shift+tab")!
        API.setFocusObject(accounts, ancestors: [])
        mail.handleEvent(Event(.gainFocus, accounts), next: { accounts.handleEvent(Event(.gainFocus, accounts)) })
        expect(settings.script(for: tab)?.name, "settings_next", "Accounts owns Tab")
        expect(settings.script(for: previous)?.name, "settings_previous", "Accounts owns Shift Tab")

        InputManager.lastKeyIdentifier = "kb:command+1"
        InputManager.lastKeyDownAt = Date()
        API.setFocusObject(messages, ancestors: [])
        var forwarded = false
        mail.handleEvent(Event(.gainFocus, messages), next: { forwarded = true })
        check(!forwarded, "the mailbox-change focus is consumed while Mail's rows settle")
        check(settings.script(for: previous) == nil, "the consumed event still retires the Accounts binding")
        let moveToMailboxes = mail.script(for: previous)
        expect(moveToMailboxes?.name, "mail_toMailboxes", "Mail owns Shift Tab from the message list")
        moveToMailboxes?.handler(previous)
        check(AXReplay.sets.contains { $0.id == 9022 && $0.attribute == "AXFocused" }, "Shift Tab requests the mailbox sidebar")
    }

    test("Mail mailbox keys: a key is known to choose the shown mailbox only once its title was seen") {
        var keys = MailAppModule.MailboxKeys()
        check(!keys.isShown(key: "kb:command+1", title: "Inbox – Personal"), "a key not seen yet takes the wait")
        keys.learn(key: "kb:command+1", title: "Inbox – Personal")
        check(keys.isShown(key: "kb:command+1", title: "Inbox – Personal"), "the same key on the same mailbox")
        check(!keys.isShown(key: "kb:command+1", title: "Junk – Personal"), "the same key, another mailbox shown")
        check(!keys.isShown(key: "kb:command+2", title: "Inbox – Personal"), "another key")
        keys.learn(key: "kb:command+2", title: "")
        check(!keys.isShown(key: "kb:command+2", title: ""), "no title is never a match")
    }
}
