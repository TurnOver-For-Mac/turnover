// SPDX-License-Identifier: GPL-3.0-or-later
// Google Docs' live region announcements (6 Dec 2026): Safari's attributed text is read, Google's echo of each typed
// key is left to TurnOver's own typing echo, and moves are spoken even when they repeat.
import Foundation
import ApplicationServices
import TurnOverCore
import AXFixtures

func googleDocsAnnouncementTests() {
    func echo(_ text: String, _ typed: Character?, secondsSinceKey: TimeInterval = 0.1) -> String {
        GoogleDocs.textAfterTypingEcho(text, typed: typed, secondsSinceKey: secondsSinceKey)
    }

    test("announcement text: a plain string always; Safari's attributed string only when asked for") {
        expect(AXHandler.announcementText(["AXAnnouncementKey": "Saved"], attributed: false), "Saved")
        let attributed = NSAttributedString(string: "it is not bad.", attributes: [NSAttributedString.Key("AXLanguage"): "en"])
        expect(AXHandler.announcementText(["AXAnnouncementKey": attributed], attributed: true), "it is not bad.")
        expect(AXHandler.announcementText(["AXAnnouncementKey": attributed], attributed: false), nil)
        expect(AXHandler.announcementText(["AXAnnouncementKey": 3], attributed: true), nil)
        check(AXHandler.isLiveRegionAnnouncement(["AXAnnouncementIsLiveRegionKey": NSNumber(value: 1)]), "marked live region")
        check(!AXHandler.isLiveRegionAnnouncement(["AXAnnouncementKey": "Saved"]), "not marked")
    }

    test("Google Docs support check: one document whatever Google adds to its address") {
        let doc = "https://docs.google.com/document/d/abc/edit"
        expect(GoogleDocs.documentAddress(doc + "?tab=t.0#"), doc)
        expect(GoogleDocs.documentAddress(doc), doc)
        expect(GoogleDocs.documentAddress(doc + "#heading=h.1"), doc)
    }

    test("Google Docs typing echo: the typed key's echo goes, what follows it stays") {
        expect(echo("t", "t"), "")
        expect(echo("O", "O"), "")
        expect(echo("d", "e"), "", "a fast key one ahead of Google")
        expect(echo("space", " "), "")
        expect(echo("space Substituted with tried", " "), "Substituted with tried")
        expect(echo("dot", "."), "")
        expect(echo("dot", " "), "", "a symbol's name, a space ahead of Google")
        expect(echo("question mark", "?"), "")
        expect(echo("dot Substituted with …", "."), "Substituted with …")
        expect(echo("question mark Substituted with the", "?"), "Substituted with the")
        expect(echo("Spelling suggestion available", "a"), "Spelling suggestion available", "a letter's echo is one character")
    }

    test("Google Docs typing echo: a symbol's name is lower case and at most two words") {
        expect(echo("Spelling suggestion available", "."), "Spelling suggestion available", "a capital is Google's news")
        expect(echo("question mark it", "?"), "it", "a third lower-case word is news")
    }

    test("Google Docs typing echo: moves, deletions and old keys keep the whole announcement") {
        expect(echo("Interesting it is not bad.", nil), "Interesting it is not bad.", "an arrow types nothing")
        expect(echo("t", "\u{8}"), "t", "Backspace: Google says what went")
        expect(echo("new line", "\r"), "new line", "Return: TurnOver's echo says nothing here")
        expect(echo("tab", "\t"), "tab", "Tab: TurnOver's echo says no name for it either")
        expect(echo("t", "t", secondsSinceKey: 2), "t", "long after the key")
    }

    test("Google Docs typing echo of several pieces: leading echoes go, the first news keeps what follows") {
        func echo(_ pieces: [String], _ typed: Character?) -> String {
            GoogleDocs.textAfterTypingEcho(pieces, typed: typed, secondsSinceKey: 0.1)
        }
        expect(echo(["e", "l"], "l"), "", "two fast keys in one change")
        expect(echo(["dot", "Substituted with", "happening"], "."), "Substituted with happening")
        expect(echo(["word", "by"], nil), "word by", "a move keeps every piece")
        expect(echo([], "a"), "")
    }

    test("Google Docs in Chrome: a change speaks only the children added since the last one") {
        let restore = saveReaderState()
        defer { restore() }
        WebIntegrations.register(GoogleDocs.self)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        forgetGoogleRegion()
        loadGoogleRegion([10])
        AXHandler.shared.activePid = AXReplay.element(0).pid
        check(WebIntegrations.liveRegionOwner(AXReplay.element(1)) == nil, "another region is not Google's")
        changeGoogleRegion([10, 11, 12])
        expect(said, ["piece 12"], "a region seen for the first time: its newest child only")
        changeGoogleRegion([10, 11, 12])
        expect(said, ["piece 12"], "Chrome's second event for the same change adds nothing")
        changeGoogleRegion([10, 11, 12, 13, 14])
        expect(said, ["piece 12", "piece 13 piece 14"], "two children added at once")
        changeGoogleRegion([13, 14, 15], key: "kb:upArrow")
        expect(said, ["piece 12", "piece 13 piece 14", "piece 15"], "Google cut the old children back")
        let otherDocument = AXReplay.element(2)
        AXHandler.shared.activePid = otherDocument.pid
        AXHandler.shared.liveRegionChanged(otherDocument, pid: otherDocument.pid)
        expect(said.last, "piece 16", "another document's region, seen for the first time: its newest child only")
    }

    test("Google Docs in Chrome: changes while live region speech is held back are read, and never said later") {
        let restore = saveReaderState(), stopSayAll = startSayAllOnPublicPage()
        defer { stopSayAll(); restore() }
        WebIntegrations.register(GoogleDocs.self)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        forgetGoogleRegion()
        let pid = AXReplay.element(0).pid
        AXHandler.shared.activePid = pid
        changeGoogleRegion([10])
        changeGoogleRegion([10, 11])
        expect(said, [], "say all")
        stopSayAll()
        config.general.keyboardStyle = "windows"; KeySettings.refresh()   // sleep mode is a Windows-style key
        check(InputManager.toggleSleep(pid), "Google's page asleep")
        changeGoogleRegion([10, 11, 12])
        expect(said, [], "asleep")
        check(!InputManager.toggleSleep(pid), "awake again")
        InputManager.directPid = pid
        changeGoogleRegion([10, 11, 12, 13])
        expect(said, [], "a direct app")
        InputManager.directPid = nil
        changeGoogleRegion([10, 11, 12, 13, 14])
        expect(said, ["piece 14"], "only what was added since the last change, read or not")
    }

    test("Google Docs in Chrome: what Google adds while the browser is behind is not said when it comes back") {
        let restore = saveReaderState()
        defer { restore() }
        WebIntegrations.register(GoogleDocs.self)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        forgetGoogleRegion()
        let pid = AXReplay.element(0).pid, otherApp = AXReplay.element(1).pid
        AXHandler.shared.activePid = pid
        changeGoogleRegion([10])
        changeGoogleRegion([10, 11])
        expect(said, ["piece 10", "piece 11"])
        AXHandler.shared.activePid = otherApp
        changeGoogleRegion([10, 11, 12])
        changeGoogleRegion([10, 11, 12, 13])
        expect(said, ["piece 10", "piece 11"], "the browser behind: nothing said")
        AXHandler.shared.activePid = pid
        WebIntegrations.appCameToFront(pid: pid)   // what AXHandler.appActivated calls
        changeGoogleRegion([10, 11, 12, 13, 14])
        expect(said, ["piece 10", "piece 11", "piece 14"], "back in front: only what came after")
    }

    test("Google Docs in Chrome: another app coming to the front leaves Google's region as last read") {
        let restore = saveReaderState()
        defer { restore() }
        WebIntegrations.register(GoogleDocs.self)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        forgetGoogleRegion()
        let pid = AXReplay.element(0).pid, otherApp = AXReplay.element(1).pid
        AXHandler.shared.activePid = pid
        changeGoogleRegion([10])
        AXHandler.shared.activePid = otherApp
        loadGoogleRegion([10, 11])
        WebIntegrations.appCameToFront(pid: otherApp)
        AXHandler.shared.activePid = pid
        changeGoogleRegion([10, 11, 12])
        expect(said, ["piece 10", "piece 11 piece 12"], "what came while behind is still new")
    }

    test("announcements during say all: skipped, and the log line holds no text") {
        let restore = saveReaderState(), observer = Log.observer, level = Log.level
        let stopSayAll = startSayAllOnPublicPage()
        defer { stopSayAll(); restore(); Log.observer = observer; Log.level = level }
        WebIntegrations.register(GoogleDocs.self)
        loadTwoRegions(GoogleDocs.speakableRegionID)
        let region = AXReplay.element(0), status = AXReplay.element(1)
        var said: [String] = [], lines: [String] = []
        Speech.sink = { said.append($0) }
        Log.level = .io
        Log.observer = { lines.append($0) }
        AXHandler.shared.activePid = region.pid
        AXHandler.shared.announcementRequested(region, info: makeSafariLiveRegionInfo("Quarterly figures"), pid: region.pid)
        AXHandler.shared.activePid = status.pid
        AXHandler.shared.announcementRequested(status, info: ["AXAnnouncementKey": "Upload finished"], pid: status.pid)
        Log.observer = observer
        expect(said, [], "nothing said into say all")
        expect(lines.filter { $0.contains("during say all; skipped") }.count, 2, "both skipped")
        check(!lines.contains { $0.contains("Quarterly") || $0.contains("Upload") }, "no announcement text in the log")
    }

    test("Google Docs in Chrome: typing into Google's typing target is echoed as in an edit control") {
        let restore = saveReaderState()
        defer { restore() }
        AXReplay.load(.init(app: "Chrome", bundle: "com.google.Chrome", recorded: "synthetic", root: 0, application: nil, focus: 0, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string(GoogleDocs.typingTargetID)]),
            .init(id: 1, attrs: ["AXRole": .string("AXGroup")]),
        ]))
        WebIntegrations.register(GoogleDocs.self)
        config.keyboard.speakTypedCharacters = .editControls
        var said: [String] = []
        Speech.sink = { said.append($0) }
        ObjectFactory.make(AXReplay.element(1)).event_typedCharacter("b")
        expect(said, [], "another group is not an edit control")
        ObjectFactory.make(AXReplay.element(0)).event_typedCharacter("a")
        expect(said, ["a"], "Google's typing target")
    }

    test("Google Docs announcements: only Google's region is taken; a repeat after a new key is said again") {
        let restore = saveReaderState()
        defer { restore() }
        loadTwoRegions(GoogleDocs.speakableRegionID)
        let region = AXReplay.element(0), otherRegion = AXReplay.element(1)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        pressKey("kb:downArrow")
        check(!GoogleDocs.ownsLiveRegion(otherRegion), "another region is not Google's")
        check(GoogleDocs.ownsLiveRegion(region), "Google's region")
        GoogleDocs.speakAddition(["it is not bad."])
        GoogleDocs.speakAddition(["it is not bad."])   // Safari's second post
        expect(said, ["it is not bad."], "the second post with no key between is not said")
        InputManager.lastKeyDownAt = Date().addingTimeInterval(0.01)
        GoogleDocs.speakAddition(["it is not bad."])
        expect(said, ["it is not bad.", "it is not bad."], "Down again onto the same line")
        said = []
        pressKey("kb:t")
        GoogleDocs.speakAddition(["t"])
        expect(said, [], "Google's echo of a typed letter")
    }

    test("Google Docs announcements: a move's first announcement interrupts; more for that key and corrections queue") {
        let restore = saveReaderState(), cancelHook = Speech.cancelTestHook
        defer { restore(); Speech.cancelTestHook = cancelHook }
        var said: [String] = [], cancels = 0
        Speech.sink = { said.append($0) }
        Speech.cancelTestHook = { cancels += 1 }
        pressKey("kb:downArrow")
        GoogleDocs.speakAddition(["Heading 1"])
        expect(cancels, 1, "the move's news replaces what was being said")
        GoogleDocs.speakAddition(["Interesting it is not bad."])
        expect(cancels, 1, "more news for the same key waits its turn")
        pressKey("kb:t", at: Date().addingTimeInterval(0.01))
        GoogleDocs.speakAddition(["t Substituted with the"])
        expect(cancels, 1, "a correction while typing does not cut off the typing echo")
        expect(said, ["Heading 1", "Interesting it is not bad.", "Substituted with the"])
    }

    test("Safari live region announcements: Google's only in front, not direct, whatever the setting; others' text unread") {
        let restore = saveReaderState()
        defer { restore() }
        loadTwoRegions(GoogleDocs.speakableRegionID)
        let region = AXReplay.element(0), status = AXReplay.element(1)
        WebIntegrations.register(GoogleDocs.self)
        @MainActor func announce(_ text: String, from element: AXUIElement) {
            InputManager.lastKeyDownAt = Date()   // a new key each time, so no repeat is skipped
            AXHandler.shared.announcementRequested(element, info: makeSafariLiveRegionInfo(text), pid: element.pid)
        }
        var said: [String] = []
        Speech.sink = { said.append($0) }
        pressKey("kb:downArrow")
        AXHandler.shared.activePid = status.pid
        announce("Heading 2", from: region)
        expect(said, [], "an app not in front")
        AXHandler.shared.activePid = region.pid; InputManager.directPid = region.pid
        announce("Heading 2", from: region)
        expect(said, [], "a direct app speaks for itself")
        InputManager.directPid = nil
        config.presentation.reportDynamicContentChanges = false
        announce("Heading 2", from: region)
        expect(said, ["Heading 2"], "Google's moves are said with dynamic content off")
        config.presentation.reportDynamicContentChanges = true
        AXHandler.shared.activePid = status.pid
        announce("All changes saved in Drive", from: status)
        expect(said, ["Heading 2"], "another region's attributed text is not read")
        AXHandler.shared.announcementRequested(status, info: ["AXAnnouncementKey": "Page Menu, Reader Available"], pid: status.pid)
        expect(said, ["Heading 2", "Page Menu, Reader Available"], "a plain announcement is said")
    }

    test("announcements: a repeat is skipped, but not from a site's region") {
        let restore = saveReaderState()
        defer { restore() }
        loadTwoRegions(GoogleDocs.speakableRegionID)
        let region = AXReplay.element(0), status = AXReplay.element(1)
        WebIntegrations.register(GoogleDocs.self)
        var said: [String] = []
        Speech.sink = { said.append($0) }
        pressKey("kb:downArrow")
        AXHandler.shared.activePid = region.pid
        let text = "Heading 4, said twice"
        AXHandler.shared.announcementRequested(status, info: ["AXAnnouncementKey": text], pid: status.pid)
        AXHandler.shared.announcementRequested(region, info: makeSafariLiveRegionInfo(text), pid: region.pid)
        expect(said, [text, text], "Google's region says the text just announced")
        AXHandler.shared.announcementRequested(status, info: ["AXAnnouncementKey": text], pid: status.pid)
        expect(said, [text, text], "a plain announcement repeated is skipped")
    }

    test("web integrations: a site's own live region goes to it by either browser route") {
        let restore = saveReaderState()
        defer { restore(); TestSite.spoken = [] }
        loadTwoRegions("test-site-region", app: "Chrome", bundle: "com.google.Chrome")
        let owned = AXReplay.element(0), other = AXReplay.element(1)
        WebIntegrations.register(TestSite.self)
        WebIntegrations.register(TestSite.self)   // twice: still asked once
        TestSite.asked = 0
        check(WebIntegrations.liveRegionOwner(other) == nil, "a region no site owns")
        expect(TestSite.asked, 1, "a site registered twice is asked once")
        AXHandler.shared.activePid = owned.pid
        config.presentation.reportDynamicContentChanges = false
        var said: [String] = []
        Speech.sink = { said.append($0) }
        AXHandler.shared.announcementRequested(owned, info: makeSafariLiveRegionInfo("Saved"), pid: owned.pid)
        AXHandler.shared.liveRegionChanged(owned, pid: owned.pid)
        expect(TestSite.spoken, [["Saved"], ["read from the region"]], "Safari's text, then what the site read")
        expect(said, [], "the site speaks for itself")
        let observer = Log.observer, level = Log.level
        var lines: [String] = []
        Log.level = .io
        Log.observer = { lines.append($0) }
        AXHandler.shared.activePid = other.pid
        AXHandler.shared.liveRegionChanged(other, pid: other.pid)
        Log.observer = observer; Log.level = level
        expect(TestSite.spoken.count, 2, "a region no site owns is not handed to the site")
        check(lines.contains { $0.contains("event liveRegionChange") }, "it goes to the live region event")
    }
}

/// A site that owns the live region "test-site-region" and records what it is asked to speak.
private enum TestSite: WebIntegration {
    static var spoken: [[String]] = []
    static var asked = 0
    static func ownsLiveRegion(_ region: AXUIElement) -> Bool {
        asked += 1
        return region.string("AXDOMIdentifier") == "test-site-region"
    }
    static func addedPieces(in region: AXUIElement) -> [String] { ["read from the region"] }
    static func speakAddition(_ pieces: [String]) { spoken.append(pieces) }
}

/// Makes Safari 27's announcement of a live region's addition: the text attributed, marked as a live region's.
private func makeSafariLiveRegionInfo(_ text: String) -> [String: Any] {
    ["AXAnnouncementKey": NSAttributedString(string: text, attributes: [NSAttributedString.Key("AXLanguage"): "en"]),
     "AXAnnouncementIsLiveRegionKey": NSNumber(value: true)]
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
    return { SayAll.stop(); Speech.enqueueTestDriver = driver; BrowseModeHandler.shared.forget(pid: 900_080) }
}

/// Loads a synthetic page with two live regions: element 0 with the DOM id `regionID`, element 1 with "status".
private func loadTwoRegions(_ regionID: String, app: String = "Safari", bundle: String = "com.apple.Safari") {
    AXReplay.load(.init(app: app, bundle: bundle, recorded: "synthetic", root: 0, application: nil, focus: 0, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string(regionID)]),
        .init(id: 1, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string("status")]),
    ]))
}

/// Loads Chrome's page with Google's region (0) holding `children`, another live region (1), another document's
/// Google region (2) holding 15 and 16, and the message children 10 to 16, each saying "piece" and its id.
private func loadGoogleRegion(_ children: [Int]) {
    let regionID = GoogleDocs.speakableRegionID
    AXReplay.load(.init(app: "Chrome", bundle: "com.google.Chrome", recorded: "synthetic", root: 0, application: nil, focus: 0, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string(regionID), "AXChildren": .elements(children)]),
        .init(id: 1, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string("status")]),
        .init(id: 2, attrs: ["AXRole": .string("AXGroup"), "AXDOMIdentifier": .string(regionID), "AXChildren": .elements([15, 16])]),
    ] + (10...16).map { .init(id: $0, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("piece \($0)")]) }))
}

/// Makes GoogleDocs forget the Google region it read last, by reading the "status" region (1) in its place, so the
/// next change of region 0 counts as its first, whatever an earlier test left. Leaves Google's region empty.
@MainActor private func forgetGoogleRegion() {
    loadGoogleRegion([])
    _ = GoogleDocs.addedPieces(in: AXReplay.element(1))
}

/// Loads Google's region holding `children` (see `loadGoogleRegion`), presses `key`, and posts Chrome's
/// AXLiveRegionChanged from the region.
@MainActor private func changeGoogleRegion(_ children: [Int], key: String = "kb:downArrow") {
    loadGoogleRegion(children)
    pressKey(key)
    let region = AXReplay.element(0)
    AXHandler.shared.liveRegionChanged(region, pid: region.pid)
}

/// Makes `identifier` the last key pressed, at `time`.
private func pressKey(_ identifier: String, at time: Date = Date()) {
    InputManager.lastKeyGesture = KeyboardGesture(identifier: identifier)
    InputManager.lastKeyDownAt = time
}

/// Saves what these tests change: speech's sink, the settings, the app in front, the direct app and the last key
/// pressed. The closure returned puts them back and unloads the replayed page.
@MainActor private func saveReaderState() -> () -> Void {
    let sink = Speech.sink, saved = config, active = AXHandler.shared.activePid, direct = InputManager.directPid
    let keyDownAt = InputManager.lastKeyDownAt, gesture = InputManager.lastKeyGesture
    return {
        Speech.sink = sink; config = saved; KeySettings.refresh()
        AXHandler.shared.activePid = active; InputManager.directPid = direct
        InputManager.lastKeyDownAt = keyDownAt; InputManager.lastKeyGesture = gesture
        AXReplay.unload()
    }
}
