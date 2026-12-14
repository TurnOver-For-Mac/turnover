// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import AXFixtures

func mailMessageReadingTests() {
    test("Mail unread key reads each changing child once and stops at three text fields") {
        var reads: [Int] = []
        let fields: [String?] = [nil, "Sender", nil, "Subject", "Time", "Preview"]
        let key = MailUnread.textKey(Array(fields.indices)) { index in
            defer { reads.append(index) }
            return reads.contains(index) ? nil : fields[index]
        }
        expect(key, "Sender|Subject|Time")
        expect(reads, [0, 1, 2, 3, 4])
        expect(MailUnread.textKey([0, 1]) { _ in nil }, "")
        expect(MailUnread.textKey(["Sender", "Subject"]) { $0 }, "Sender|Subject")
    }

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

    test("Mail VoiceOver speech: only an expected arrow selection is left to VoiceOver") {
        let a = AXReplay.element(1), b = AXReplay.element(2), c = AXReplay.element(3)
        var rows = MailVoiceOverRows()
        check(!rows.defersSelection(a, now: 1, allowsNativeSpeech: true), "ordinary selections are announced by TurnOver")
        rows.expect(b, now: 2)
        check(rows.defersSelection(b, now: 2.097, allowsNativeSpeech: true), "VoiceOver has the confirmed arrow selection")
        check(rows.defersSelection(b, now: 2.15, allowsNativeSpeech: true), "a repeat confirmation is also quiet")
        check(!rows.defersSelection(c, now: 2.2, allowsNativeSpeech: true), "an unexpected selection still speaks")
        check(!rows.defersSelection(b, now: 2.3, allowsNativeSpeech: true), "the unexpected selection retired the expectation")
    }

    test("Mail VoiceOver speech: repeated arrows can confirm separately or as one selection change") {
        let a = AXReplay.element(1), b = AXReplay.element(2), c = AXReplay.element(3)
        var rows = MailVoiceOverRows()
        rows.expect(b, now: 1)
        expect(AXReplay.id(of: rows.base(selected: a, now: 1.03)), 2)
        rows.expect(c, now: 1.03)
        check(rows.defersSelection(b, now: 1.1, allowsNativeSpeech: true), "an intermediate confirmation stays quiet")
        check(rows.defersSelection(c, now: 1.13, allowsNativeSpeech: true), "the final confirmation stays quiet")
        rows.clear()
        rows.expect(b, now: 2)
        rows.expect(c, now: 2.03)
        check(rows.defersSelection(c, now: 2.13, allowsNativeSpeech: true), "Mail can skip the intermediate confirmation")
        check(!rows.defersSelection(b, now: 2.2, allowsNativeSpeech: true), "a later return to an earlier row is a new selection")
    }

    test("Mail VoiceOver speech: a lost speech session, another input or a stale prediction keeps TurnOver speech") {
        let a = AXReplay.element(1), b = AXReplay.element(2)
        var rows = MailVoiceOverRows()
        rows.expect(b, now: 1)
        check(!rows.defersSelection(b, now: 1.1, allowsNativeSpeech: false), "TurnOver handles the row when speech or input changed")
        check(!rows.defersSelection(b, now: 1.2, allowsNativeSpeech: true), "the old prediction remains retired if VoiceOver returns")
        rows.expect(b, now: 2)
        expect(AXReplay.id(of: rows.base(selected: a, now: 2.6)), 1)
        check(!rows.defersSelection(b, now: 3, allowsNativeSpeech: true), "a late change is handled normally")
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
