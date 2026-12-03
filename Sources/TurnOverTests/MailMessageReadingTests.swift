// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import AXFixtures

func mailMessageReadingTests() {
    func load(_ nodes: [AXFixture.Node]) {
        AXReplay.load(.init(app: "Mail public sample", bundle: "test.mail.message", recorded: "", root: 0, application: nil, focus: nil, nodes: nodes))
    }
    test("Mail message lookup: an editable sibling does not hide a read-only message") {
        load([
            .init(id: 0, attrs: ["AXRole": .string("AXScrollArea"), "AXChildren": .elements([1, 2])]),
            .init(id: 1, attrs: ["AXRole": .string("AXWebArea")]),
            .init(id: 2, attrs: ["AXRole": .string("AXWebArea")]),
        ])
        defer { AXReplay.unload() }
        let message = MailAppModule.messageIn(AXReplay.root!, isEditable: { AXReplay.id(of: $0) == 1 })
        expect(AXReplay.id(of: message), 2)
        check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "lookup does not focus or change Mail")
    }
    test("Mail message lookup: compose descendants are excluded while the next message level is searched") {
        load([
            .init(id: 0, attrs: ["AXRole": .string("AXScrollArea"), "AXChildren": .elements([1, 2])]),
            .init(id: 1, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([3])]),
            .init(id: 2, attrs: ["AXRole": .string("AXGroup"), "AXChildren": .elements([4])]),
            .init(id: 3, attrs: ["AXRole": .string("AXWebArea")]),
            .init(id: 4, attrs: ["AXRole": .string("AXWebArea")]),
        ])
        defer { AXReplay.unload() }
        var editabilityAsked: [Int] = []
        let message = MailAppModule.messageIn(AXReplay.root!, isEditable: {
            let id = AXReplay.id(of: $0)!; editabilityAsked.append(id); return id == 1
        })
        expect(AXReplay.id(of: message), 4)
        check(!editabilityAsked.contains(3), "a nested web area in the compose body is never considered received mail")
    }
    test("Mail message lookup: compose-only and message-list descendants remain excluded") {
        load([
            .init(id: 0, attrs: ["AXRole": .string("AXScrollArea"), "AXChildren": .elements([1, 2, 3, 4])]),
            .init(id: 1, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([5])]),
            .init(id: 2, attrs: ["AXRole": .string("AXTable"), "AXChildren": .elements([5])]),
            .init(id: 3, attrs: ["AXRole": .string("AXOutline"), "AXChildren": .elements([5])]),
            .init(id: 4, attrs: ["AXRole": .string("AXScrollBar"), "AXChildren": .elements([5])]),
            .init(id: 5, attrs: ["AXRole": .string("AXWebArea")]),
        ])
        defer { AXReplay.unload() }
        check(MailAppModule.messageIn(AXReplay.root!, isEditable: { AXReplay.id(of: $0) == 1 }) == nil,
              "no read-only message is exposed outside excluded containers")
    }
    test("Mail message lookup: an oversized first level is refused before inspecting message candidates") {
        var nodes: [AXFixture.Node] = [.init(id: 0, attrs: ["AXRole": .string("AXScrollArea"), "AXChildren": .elements(Array(1...201))])]
        for id in 1...201 { nodes.append(.init(id: id, attrs: ["AXRole": .string("AXWebArea")])) }
        load(nodes); defer { AXReplay.unload() }
        var inspected = 0
        check(MailAppModule.messageIn(AXReplay.root!, isEditable: { _ in inspected += 1; return false }) == nil, "level cap includes the initial children")
        expect(inspected, 0)
    }

    test("Mail read ahead: Mail confirming the row is not read twice; another row is read as the correction") {
        let a = AXReplay.element(1), b = AXReplay.element(2), c = AXReplay.element(3)
        var ahead = MailReadAhead()
        check(ahead.admits(a, now: 0), "with nothing read ahead, every selection is read")
        ahead.readingAhead(b, now: 10)
        check(ahead.admits(b, now: 10.001), "TurnOver's own reading of the row passes")
        check(!ahead.admits(b, now: 10.045), "Mail's news of the same row is not read again")
        check(!ahead.admits(b, now: 10.2), "nor a repeat of it")
        ahead.readingAhead(c, now: 20)
        check(ahead.admits(c, now: 20.001), "own reading")
        check(ahead.admits(a, now: 20.05), "Mail landing somewhere else is read")
        check(ahead.row == nil, "and ends the expectation")
        ahead.readingAhead(b, now: 30)
        _ = ahead.admits(b, now: 30.001)
        check(ahead.admits(b, now: 34), "news that comes far too late is read as news")
    }

    test("Mail read ahead: a quick second arrow steps from the row just read, not from where Mail still is") {
        let a = AXReplay.element(1), b = AXReplay.element(2)
        var ahead = MailReadAhead()
        check(ahead.base(selected: a, now: 0).map { CFEqual($0, a) } == true, "first press: from the selection")
        ahead.readingAhead(b, now: 1)
        check(ahead.base(selected: a, now: 1.03).map { CFEqual($0, b) } == true, "30 ms on, Mail still on the old row: from the row read ahead")
        check(ahead.base(selected: b, now: 1.03).map { CFEqual($0, b) } == true, "Mail caught up: the same row either way")
        check(ahead.base(selected: a, now: 2).map { CFEqual($0, a) } == true, "a second later and Mail never moved: from where Mail is")
        let s1 = ahead.serial; ahead.readingAhead(a, now: 3)
        expect(ahead.serial, s1 + 1, "each row read ahead is counted")
    }

    test("Mail read ahead in the mailbox list: held Down chains row to row, and a mailbox where Mail lands instead is read") {
        // The mailbox list uses the same bookkeeping as the message list (rows of an outline, 3 Dec 2026).
        let inbox = AXReplay.element(1), sent = AXReplay.element(2), drafts = AXReplay.element(3)
        var ahead = MailReadAhead()
        ahead.readingAhead(sent, now: 5)
        check(ahead.base(selected: inbox, now: 5.05).map { CFEqual($0, sent) } == true, "a second Down steps on from the mailbox just read")
        ahead.readingAhead(drafts, now: 5.05)
        check(ahead.admits(drafts, now: 5.051), "the reading of the mailbox ahead passes once")
        check(!ahead.admits(drafts, now: 5.1), "Mail's own news of it is not read again")
        ahead.readingAhead(sent, now: 8)
        _ = ahead.admits(sent, now: 8.001)
        check(ahead.admits(drafts, now: 8.05), "Mail landing on another mailbox (a mailbox added or removed) is read")
        check(ahead.row == nil, "and the guess is dropped, so the next press reads the rows afresh")
    }

    test("Mail viewer window reported as a dialog is read as a window; real dialogs are not") {
        func viewer(_ axRole: String, _ role: Role, _ title: String?) -> Bool {
            MailAppModule.isViewerSaidToBeDialog(axRole: axRole, role: role, title: title)
        }
        check(viewer("AXWindow", .dialog, "Inbox – Personal – 495 messages"), "the viewer with a dialog subrole")
        check(viewer("AXWindow", .dialog, "Inbox – Personal – 489 messages, 1 unread"), "with unread messages")
        check(viewer("AXWindow", .dialog, "Sent – Personal – 3,297 messages"), "a count with a thousands comma")
        check(viewer("AXWindow", .dialog, "Gelen Kutusu – Kişisel – 12 ileti"), "in another language")
        check(!viewer("AXWindow", .window, "Inbox – Personal – 495 messages"), "an ordinary window is left alone")
        check(!viewer("AXSheet", .dialog, "Inbox – Personal – 495 messages"), "a sheet stays a dialog")
        check(!viewer("AXWindow", .dialog, "General"), "Settings stays a dialog")
        check(!viewer("AXWindow", .dialog, "Accounts"), "Settings, Accounts, stays a dialog")
        check(!viewer("AXWindow", .dialog, ""), "an untitled alert stays a dialog")
        check(!viewer("AXWindow", .dialog, nil), "no title stays a dialog")
        check(!viewer("AXWindow", .dialog, "Enter the password for the account “Personal”."), "an account prompt stays a dialog")
        check(!viewer("AXWindow", .dialog, "Your order – All Inboxes"), "a message window is left as Mail reports it")
    }
    test("Mail: a message is read when it opens unless the setting is off") {
        check(MailAppModule.readsOnOpen(setting: "on"), "on reads")
        check(MailAppModule.readsOnOpen(setting: ""), "an unknown value keeps the default, which reads")
        check(!MailAppModule.readsOnOpen(setting: "off"), "off does not read")
    }
    test("Mail: a page's first line is silenced only for Mail's own read-only page with the setting off") {
        let mail = "com.apple.mail"
        check(MailAppModule.silencesOpening(bundleID: mail, setting: "off", isEditable: false), "off silences a message")
        check(!MailAppModule.silencesOpening(bundleID: mail, setting: "on", isEditable: false), "on reads as before")
        check(!MailAppModule.silencesOpening(bundleID: mail, setting: "", isEditable: false), "the default reads")
        check(!MailAppModule.silencesOpening(bundleID: mail, setting: "off", isEditable: true), "a compose body is not silenced")
        check(!MailAppModule.silencesOpening(bundleID: "com.apple.Safari", setting: "off", isEditable: false), "another app is not silenced")
        check(!MailAppModule.silencesOpening(bundleID: nil, setting: "off", isEditable: false), "an unknown app is not silenced")
    }
}
