// SPDX-License-Identifier: GPL-3.0-or-later
// Safari 27's live region announcements (19 Dec 2026): a web page's live region additions come as
// AXAnnouncementRequested, marked as a live region's, with attributed text. They are read by the general live region
// reader under its rules; other apps' announcements are read as before.
import Foundation
import AppKit
import ApplicationServices
import TurnOverCore
import AXFixtures

func safariLiveRegionTests() {
    test("announcement text: a plain string always; an attributed string's only when asked for") {
        expect(AXHandler.announcementText(["AXAnnouncementKey": "Saved"], attributed: false), "Saved")
        let attributed = NSAttributedString(string: "Status saved", attributes: [NSAttributedString.Key("AXLanguage"): "en"])
        expect(AXHandler.announcementText(["AXAnnouncementKey": attributed], attributed: true), "Status saved")
        expect(AXHandler.announcementText(["AXAnnouncementKey": attributed], attributed: false), nil)
        expect(AXHandler.announcementText(["AXAnnouncementKey": 3], attributed: true), nil)
        expect(AXHandler.announcementText(nil, attributed: true), nil)
        check(AXHandler.isLiveRegionAnnouncement(["AXAnnouncementIsLiveRegionKey": NSNumber(value: 1)]), "marked live region")
        check(!AXHandler.isLiveRegionAnnouncement(["AXAnnouncementIsLiveRegionKey": NSNumber(value: 0)]), "marked not")
        check(!AXHandler.isLiveRegionAnnouncement(["AXAnnouncementKey": "Saved"]), "not marked")
    }

    test("Safari live region announcements: said once in front, a nested region's second post too") {
        let restore = saveReaderState(), observer = Log.observer, level = Log.level
        defer { restore(); Log.observer = observer; Log.level = level }
        var lines: [String] = []
        Log.level = .io
        Log.observer = { lines.append($0) }
        loadRegions()
        let outer = AXReplay.element(0), inner = AXReplay.element(1)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        config.presentation.reportDynamicContentChanges = true
        AXHandler.shared.activePid = outer.pid
        announce("Basket updated, three items", from: outer)
        expect(said, ["Basket updated, three items"], "a polite region's addition")
        // Safari posts for the inner region and again for the one holding it, the same text at once.
        AXHandler.shared.activePid = inner.pid
        announce("Order placed for collection", from: inner)
        AXHandler.shared.activePid = outer.pid
        announce("Order placed for collection", from: outer)
        expect(said, ["Basket updated, three items", "Order placed for collection"], "the second post is not said")
        let polite = lines.filter { $0.contains("live region announcement from") && $0.hasSuffix("polite") }.count
        expect(polite, 3, "each polite post is taken as polite")
        announce("Payment declined", from: outer, priority: 90)
        expect(said.last, "Payment declined", "an assertive region's addition")
        check(lines.last { $0.contains("live region announcement from") }?.hasSuffix("assertive") == true, "taken as assertive")
        announce(" \n ", from: outer)
        expect(said.last, "Payment declined", "a separator alone is not said")
    }

    test("Safari live region announcements: held behind, asleep, direct, with dynamic content off, and in say all") {
        let restore = saveReaderState()
        defer { restore() }
        loadRegions()
        let region = AXReplay.element(0), other = AXReplay.element(1)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        config.presentation.reportDynamicContentChanges = true
        AXHandler.shared.activePid = other.pid
        announce("Held while behind", from: region)
        expect(said, [], "the browser not in front")
        AXHandler.shared.activePid = region.pid
        config.presentation.reportDynamicContentChanges = false
        announce("Held with the setting off", from: region)
        expect(said, [], "report dynamic content changes off")
        config.presentation.reportDynamicContentChanges = true
        InputManager.directPid = region.pid
        announce("Held for a direct app", from: region)
        expect(said, [], "a direct app speaks for itself")
        InputManager.directPid = nil
        config.general.keyboardStyle = "windows"; KeySettings.refresh()   // sleep mode is a Windows-style key
        check(InputManager.toggleSleep(region.pid), "the page asleep")
        announce("Held while asleep", from: region)
        expect(said, [], "asleep")
        check(!InputManager.toggleSleep(region.pid), "awake again")
        announce("Said when allowed again", from: region)
        expect(said, ["Said when allowed again"], "nothing held is said later")
    }

    test("Safari live region announcements during say all: skipped, and the log line holds no text") {
        let restore = saveReaderState(), observer = Log.observer, level = Log.level
        let stopSayAll = startSayAllOnPublicPage()
        defer { stopSayAll(); restore(); Log.observer = observer; Log.level = level }
        loadRegions()
        let region = AXReplay.element(0), status = AXReplay.element(1)
        var said: [String] = [], lines: [String] = []
        Speech.sink = { said.append($0) }
        config.presentation.reportDynamicContentChanges = true
        Log.level = .io
        Log.observer = { lines.append($0) }
        AXHandler.shared.activePid = region.pid
        announce("Quarterly figures", from: region)
        AXHandler.shared.activePid = status.pid
        AXHandler.shared.announcementRequested(status, info: ["AXAnnouncementKey": "Upload finished"], pid: status.pid)
        Log.observer = observer
        expect(said, [], "nothing said into say all")
        expect(lines.filter { $0.contains("during say all; skipped") }.count, 2, "both skipped")
        check(!lines.contains { $0.contains("Quarterly") || $0.contains("Upload") }, "no announcement text in the log")
    }

    test("Safari live region announcements: Google's region is left to Google Docs while it reads it") {
        let restore = saveReaderState()
        defer { restore() }
        AXReplay.load(.init(app: "Safari", bundle: "com.apple.Safari", recorded: "synthetic", root: 0, application: nil, focus: 1, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://docs.google.com/document/d/sample/edit"), "AXChildren": .elements([1, 2])]),
            .init(id: 1, attrs: ["AXRole": .string("AXTextArea"), "AXParent": .element(0)]),
            .init(id: 2, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string("docs-aria-speakable"), "AXParent": .element(0)]),
            .init(id: 3, attrs: ["AXRole": .string("AXButton")]),
        ]))
        let editor = AXReplay.element(1), region = AXReplay.element(2)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        config.presentation.reportDynamicContentChanges = true
        AXHandler.shared.activePid = region.pid
        GoogleDocs.focusMoved(to: editor)
        defer { GoogleDocs.focusMoved(to: AXReplay.element(3)) }
        check(GoogleDocs.isReadingRegion(region), "Docs reads its region while the editor has the focus")
        announce("Heading 2, sample move", from: region)
        expect(said, [], "Docs says it from its own reading")
        GoogleDocs.focusMoved(to: AXReplay.element(3))
        check(!GoogleDocs.isReadingRegion(region), "out of the editor")
        announce("Sample menu news", from: region)
        expect(said, ["Sample menu news"], "outside the editor the general reader says it")
    }

    test("announcements not from a live region: a plain string as before, an attributed one still unread") {
        let restore = saveReaderState()
        defer { restore() }
        loadRegions()
        let window = AXReplay.element(1)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        config.presentation.reportDynamicContentChanges = false
        AXHandler.shared.activePid = window.pid
        let attributed = NSAttributedString(string: "Export complete", attributes: [NSAttributedString.Key("AXLanguage"): "en"])
        AXHandler.shared.announcementRequested(window, info: ["AXAnnouncementKey": attributed], pid: window.pid)
        expect(said, [], "an app's attributed announcement is not read")
        AXHandler.shared.announcementRequested(window, info: ["AXAnnouncementKey": "Reader Available, plain"], pid: window.pid)
        expect(said, ["Reader Available, plain"], "a plain announcement is said whatever the dynamic content setting")
        AXHandler.shared.announcementRequested(window, info: ["AXAnnouncementKey": "Reader Available, plain"], pid: window.pid)
        expect(said, ["Reader Available, plain"], "the same announcement again is skipped")
    }
}

/// Posts Safari 27's announcement of a live region's addition from `element`: the text attributed, marked as a live
/// region's, at Safari's priority (10 for polite, 90 for assertive).
@MainActor private func announce(_ text: String, from element: AXUIElement, priority: Int = 10) {
    let info: [String: Any] = [
        "AXAnnouncementKey": NSAttributedString(string: text, attributes: [NSAttributedString.Key("AXLanguage"): "en"]),
        "AXAnnouncementIsLiveRegionKey": NSNumber(value: true),
        NSAccessibility.NotificationUserInfoKey.priority.rawValue: NSNumber(value: priority),
    ]
    AXHandler.shared.announcementRequested(element, info: info, pid: element.pid)
}

/// Loads a synthetic Safari page with two live regions, element 1 inside element 0. (Each replayed element has a pid
/// of its own, so either can stand for the app in front.)
private func loadRegions() {
    AXReplay.load(.init(app: "Safari", bundle: "com.apple.Safari", recorded: "synthetic", root: 0, application: nil, focus: 0, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string("outer"), "AXARIALive": .string("polite"), "AXChildren": .elements([1])]),
        .init(id: 1, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string("inner"), "AXARIALive": .string("polite")]),
    ]))
}

/// Starts say all reading a public page of its own (another app), for tests of what it holds back. The closure
/// returned stops it and forgets the page.
@MainActor private func startSayAllOnPublicPage() -> () -> Void {
    let driver = Speech.enqueueTestDriver
    var nodes = [AXFixture.Node(id: 80, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([81, 82, 83, 84, 85])])]
    nodes += (81...85).map { .init(id: $0, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Public line \($0).")]) }
    AXReplay.load(.init(app: "Public reading", bundle: "test.sayall-live-region", recorded: "", root: 80, application: nil, focus: nil, nodes: nodes))
    Speech.enqueueTestDriver = { _, _, _ in }
    let page = BrowseModeHandler.shared.document(root: AXReplay.root!)
    waitForBuffer(page.buffer)
    if let reading = page.makeTextInfo(.first) { SayAll.readText(info: reading) }
    check(SayAll.isRunning, "say all is reading")
    return { SayAll.stop(); Speech.enqueueTestDriver = driver; BrowseModeHandler.shared.forget(pid: AXReplay.element(80).pid) }
}

/// Saves what these tests change: speech's sink, the settings, the app in front and the direct app. The closure
/// returned puts them back and unloads the replayed page.
@MainActor private func saveReaderState() -> () -> Void {
    let sink = Speech.sink, saved = config, active = AXHandler.shared.activePid, direct = InputManager.directPid
    return {
        Speech.sink = sink; config = saved; KeySettings.refresh()
        AXHandler.shared.activePid = active; InputManager.directPid = direct
        AXReplay.unload()
    }
}
