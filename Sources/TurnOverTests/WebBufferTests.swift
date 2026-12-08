// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverCore
import TurnOverAX
import AXFixtures
import os

func waitForBuffer(_ buffer: WebBuffer, file: String = #fileID, line: Int = #line) {
    let deadline = Date().addingTimeInterval(6)
    while buffer.isLoading, Date() < deadline { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    check(!buffer.isLoading, "buffer collection completed", file: file, line: line)
}

nonisolated private func sampleCollection(_ root: AXUIElement, text: String, stop: AXWalkStop? = nil) -> WebBufferCollection {
    let child = AXUIElementCreateApplication(910_001)
    return WebBufferCollection(snapshot: AXSnapshot(nodes: [
        ElementKey(root): .init(attributes: ["AXRole": .string("AXWebArea"), "AXChildren": .array([.element(child)])]),
        ElementKey(child): .init(attributes: ["AXRole": .string("AXStaticText"), "AXValue": .string(text), "AXParent": .element(root)]),
    ]), documentText: text, focusedPart: nil, stop: stop, elapsedMs: 10)
}

/// A page of three headings, each followed by a line of text, for quick navigation (14 Nov 2026). Web area 0.
private func threeHeadingsPage() -> AXFixture {
    var f = AXFixture(app: "Public sample", bundle: "test.wrap", recorded: "", root: 0, application: 1, focus: 0, nodes: [])
    var kids: [Int] = []
    for k in 1...3 {
        let h = 100 + 4 * k, ht = h + 1, p = h + 2
        kids += [h, p]
        f.nodes.append(.init(id: h, attrs: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXParent": .element(0), "AXChildren": .elements([ht])]))
        f.nodes.append(.init(id: ht, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Heading \(k)"), "AXParent": .element(h)]))
        // Long enough that the page is not taken for one still filling in (watchWhileFilling).
        let text = String(repeating: "Text under heading \(k), long enough to be a page of its own. ", count: 12)
        f.nodes.append(.init(id: p, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(text), "AXParent": .element(0)]))
    }
    f.nodes.append(.init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://example.com/wrap"), "AXParent": .element(1), "AXChildren": .elements(kids)]))
    f.nodes.append(.init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXTitle": .string("Public sample"), "AXChildren": .elements([0])]))
    return f
}

/// A page with an introduction and a heading (17 Nov 2026 find tests).
nonisolated private func headingCollection(_ root: AXUIElement, base: Int32) -> WebBufferCollection {
    let ordinary = AXUIElementCreateApplication(base + 1), heading = AXUIElementCreateApplication(base + 2), text = AXUIElementCreateApplication(base + 3)
    return WebBufferCollection(snapshot: AXSnapshot(nodes: [
        ElementKey(root): .init(attributes: ["AXRole": .string("AXWebArea"), "AXChildren": .array([.element(ordinary), .element(heading)])]),
        ElementKey(ordinary): .init(attributes: ["AXRole": .string("AXStaticText"), "AXValue": .string("Public introduction.")]),
        ElementKey(heading): .init(attributes: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXChildren": .array([.element(text)])]),
        ElementKey(text): .init(attributes: ["AXRole": .string("AXStaticText"), "AXValue": .string("New public heading.")]),
    ]), documentText: "", focusedPart: nil, stop: nil, elapsedMs: 0)
}

func webBufferTests() {
    test("focus mode: a pop up button that opens a menu stays in browse mode; a choice list goes to focus mode (14 Nov 2026)") {
        AXReplay.load(AXFixture(app: "Public sample", bundle: "test.popup", recorded: "", root: 0, application: nil, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Model"), "AXPopupValue": .string("menu"), "AXChildren": .elements([])]),
            .init(id: 1, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Country"), "AXPopupValue": .string("menu"), "AXChildren": .elements([2])]),
            .init(id: 2, attrs: ["AXRole": .string("AXMenu"), "AXParent": .element(1)]),
            .init(id: 3, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Size")]),
            .init(id: 4, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Usage"), "AXPopupValue": .string("dialog"), "AXChildren": .elements([])]),
            // Chromium's <select>: "menu", with its options as menu items straight inside it.
            .init(id: 5, attrs: ["AXRole": .string("AXPopUpButton"), "AXTitle": .string("Colour"), "AXPopupValue": .string("menu"), "AXChildren": .elements([6, 7])]),
            .init(id: 6, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Red"), "AXParent": .element(5)]),
            .init(id: 7, attrs: ["AXRole": .string("AXMenuItem"), "AXTitle": .string("Blue"), "AXParent": .element(5)]),
        ]))
        defer { AXReplay.unload() }
        check(BrowseModeDocument.isMenuButton(AXReplay.element(0)), "Claude's Model button: a menu button, browse mode stays")
        check(!BrowseModeDocument.isMenuButton(AXReplay.element(1)), "a select holding its options as a menu is a choice list: focus mode, as before")
        check(!BrowseModeDocument.isMenuButton(AXReplay.element(3)), "no popup value: as before, a choice list")
        check(BrowseModeDocument.isMenuButton(AXReplay.element(4)), "a button that opens a dialog")
        check(!BrowseModeDocument.isMenuButton(AXReplay.element(5)), "Chromium's select, its options as menu items inside it, is a choice list")
    }
    test("focus: a nameless group around the page does not take the focus from a text field that still has the keyboard (14 Nov 2026)") {
        // The page's group (0) holds the web area (1); the Email field (2) is in a frame of its own; a button (3).
        AXReplay.load(AXFixture(app: "Public sample", bundle: "test.field", recorded: "", root: 0, application: nil, focus: 2, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXGroup"), "AXChildren": .elements([1])]),
            .init(id: 1, attrs: ["AXRole": .string("AXWebArea"), "AXParent": .element(0), "AXChildren": .elements([2, 3])]),
            .init(id: 2, attrs: ["AXRole": .string("AXTextField"), "AXTitle": .string("Email"), "AXFocused": .bool(true), "AXParent": .element(1)]),
            .init(id: 3, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Submit"), "AXFocused": .bool(true), "AXParent": .element(1)]),
            .init(id: 4, attrs: ["AXRole": .string("AXTextField"), "AXTitle": .string("Name"), "AXFocused": .bool(false), "AXParent": .element(1)]),
        ]))
        defer { AXReplay.unload() }
        let group = AXReplay.element(0)
        let page = AXReplay.element(1)
        check(AXHandler.fieldHoldsKeyboard(AXReplay.element(2), group, page: page), "a focused text field in the page keeps the keyboard: the group's report is ignored")
        check(!AXHandler.fieldHoldsKeyboard(AXReplay.element(4), group, page: page), "a field that no longer says it is focused does not")
        check(!AXHandler.fieldHoldsKeyboard(AXReplay.element(3), group, page: page), "nor does a control that is not a text field (other rules decide)")
        check(!AXHandler.fieldHoldsKeyboard(AXReplay.element(0), group, page: page), "the group itself is not a field holding the keyboard")
    }
    // 19 Nov 2026: H on a long AppleVis heading said its first wrapped line, Down Arrow the rest (the WebKit-search path
    // passed no element to speakQuickNavText). Logic only: WebKit's search cannot be replayed, so this drives the call that
    // path now makes (the element given) and the copy's own search; a real page's wording is the owner's ear.
    test("quick navigation: a heading wrapped over several lines, or split into a link and text, is read whole (19 Nov 2026)") {
        let long = (1...14).map { "word\($0)" }.joined(separator: " ") + " " + String(repeating: "and more words here ", count: 8)
        let first = "Announcing the first public beta of Runa TTS for iOS: bringing the high quality, natural sounding"
        let rest = "voices from ReadSpeaker to VoiceOver and other apps that rely on speech."
        var f = AXFixture(app: "Public sample", bundle: "test.longheading", recorded: "", root: 0, application: 1, focus: 0, nodes: [])
        // Heading 10: one long text. Heading 20: a link, then plain text, together longer than the line length.
        f.nodes.append(.init(id: 10, attrs: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXParent": .element(0), "AXChildren": .elements([11])]))
        f.nodes.append(.init(id: 11, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(long), "AXParent": .element(10)]))
        f.nodes.append(.init(id: 20, attrs: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXParent": .element(0), "AXChildren": .elements([21, 23])]))
        f.nodes.append(.init(id: 21, attrs: ["AXRole": .string("AXLink"), "AXParent": .element(20), "AXChildren": .elements([22])]))
        f.nodes.append(.init(id: 22, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(first + " "), "AXParent": .element(21)]))
        f.nodes.append(.init(id: 23, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(rest), "AXParent": .element(20)]))
        f.nodes.append(.init(id: 30, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(String(repeating: "Text after the headings, long enough to be a page of its own. ", count: 12)), "AXParent": .element(0)]))
        f.nodes.append(.init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://example.com/long"), "AXParent": .element(1), "AXChildren": .elements([10, 20, 30])]))
        f.nodes.append(.init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXTitle": .string("Public sample"), "AXChildren": .elements([0])]))
        AXReplay.load(f)
        defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        let buffer = WebBuffer(webArea: root, collect: { root, focus, request in WebBufferCollection.collect(root: root, focus: focus, request: request) })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        BrowseModeHandler.shared.adopt(page)
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        var said: [String] = []
        let savedSink = Speech.sink
        Speech.sink = { said.append($0) }
        defer { Speech.sink = savedSink; API.setFocusObject(nil, ancestors: []); BrowseModeHandler.shared.forget(pid: root.pid) }
        page.hasWebKitSearch = false
        page.refreshIfNavigated(); waitForBuffer(buffer)
        guard let heading = BrowseModeDocument.quickNav.first(where: { $0.name == "Heading" }) else { return check(false, "the heading key") }
        let hits = buffer.find(from: -1, forward: true, roles: ["AXHeading"]).map { [$0] } ?? []
        guard let one = hits.first else { return check(false, "the first heading is in the copy") }
        check(buffer.lines.filter { $0.start < buffer.text.range(of: "Text after").location }.count >= 5, "the headings wrap over more than one line each")
        // The copy's own search: the whole heading.
        page.position = -1; said = []
        page.quickNav(heading, forward: true)
        let heard1 = said.joined(separator: " ")
        check(heard1.contains("word1 ") && heard1.contains(String(long.suffix(20))), "a heading longer than the line length is read to its end")
        expect(page.position, one.0, "and the caret is at its start")
        // The call the WebKit-search path makes: the element it found, the offset of its start.
        guard let second = buffer.find(from: one.0, forward: true, roles: ["AXHeading"]) else { return check(false, "the second heading is in the copy") }
        said = []
        page.position = second.0
        page.speakQuickNavText(at: second.0, link: false, element: second.1)
        let heard2 = said.joined(separator: " ")
        check(heard2.contains("Announcing the first public beta") && heard2.contains("natural sounding"), "a heading that starts with a link: the link's text is read")
        check(heard2.contains("rely on speech"), "and the text after the link, to the end of the heading")
        // Without the element (what the WebKit-search path passed before): one line only.
        said = []
        page.speakQuickNavText(at: second.0, link: false)
        check(!said.joined(separator: " ").contains("rely on speech"), "(without the element only the first line is read: the fault this test guards)")
    }

    test("quick navigation: at the end of a page that has not changed, the wrap is at once; a changed page is read first (14 Nov 2026)") {
        AXReplay.load(threeHeadingsPage())
        defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, focus, request in
            reads.withLock { $0 += 1 }
            return WebBufferCollection.collect(root: root, focus: focus, request: request)
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        BrowseModeHandler.shared.adopt(page)   // the page's lines are read from this copy
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        var said: [String] = []
        let savedSink = Speech.sink, savedEdge = Tones.edgeSound
        Speech.sink = { said.append($0) }
        Tones.edgeSound = { _ in }
        defer { Speech.sink = savedSink; Tones.edgeSound = savedEdge; API.setFocusObject(nil, ancestors: []); BrowseModeHandler.shared.forget(pid: root.pid) }
        page.hasWebKitSearch = false   // the copy's own search, as in Chromium and when WebKit's answers nothing
        page.refreshIfNavigated(); waitForBuffer(buffer)
        guard let heading = BrowseModeDocument.quickNav.first(where: { $0.name == "Heading" }) else { return check(false, "the heading key") }
        let last = buffer.text.range(of: "Heading 3").location
        check(last != NSNotFound, "the copy holds the last heading")

        // A copy more than a second old, as in use: before 14 Nov 2026 the page was read again here before the wrap.
        RunLoop.current.run(until: Date().addingTimeInterval(1.1))

        // An unchanged page: wrapped at once, from the copy, with nothing read first.
        page.position = last; said = []
        let before = reads.withLock { $0 }
        page.quickNav(heading, forward: true)
        expect(said.first, "wrapped to the top", "the wrap is said at once, not after a read of the page")
        check(said.contains { $0.contains("Heading 1") }, "and lands on the first heading")
        waitForBuffer(buffer)
        expect(reads.withLock { $0 }, before + 1, "the page's end is read in the background, to learn whether it loads more")

        // The same again, the copy unchanged: wrapped at once, and no read of the end again.
        page.position = last; said = []
        page.quickNav(heading, forward: true)
        expect(said.first, "wrapped to the top")
        expect(reads.withLock { $0 }, before + 1, "an unchanged copy's end is not read again on every wrap")

        // A page that has changed since it was read: read again before the wrap, as before.
        buffer.isDirty = true
        page.position = last; said = []
        page.quickNav(heading, forward: true)
        check(!said.contains("wrapped to the top"), "a changed page is not wrapped before it is read again")
        waitForBuffer(buffer)
        expect(said.first, "wrapped to the top", "then wrapped, from the fresh copy")
        check(reads.withLock { $0 } >= before + 2, "the changed page was read again")
    }

    test("quick navigation: a page being read again is wrapped from the copy held, not reported as its top (14 Nov 2026)") {
        AXReplay.load(threeHeadingsPage())
        defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        let hold = OSAllocatedUnfairLock(initialState: false)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, focus, request in
            if hold.withLock({ $0 }) { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            return WebBufferCollection.collect(root: root, focus: focus, request: request)
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        BrowseModeHandler.shared.adopt(page)
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        var said: [String] = []
        let savedSink = Speech.sink, savedEdge = Tones.edgeSound
        Speech.sink = { said.append($0) }
        Tones.edgeSound = { _ in }
        defer { release.signal(); Speech.sink = savedSink; Tones.edgeSound = savedEdge; API.setFocusObject(nil, ancestors: []); BrowseModeHandler.shared.forget(pid: root.pid) }
        page.hasWebKitSearch = false
        page.refreshIfNavigated(); waitForBuffer(buffer)
        guard let heading = BrowseModeDocument.quickNav.first(where: { $0.name == "Heading" }) else { return check(false, "the heading key") }
        let first = buffer.text.range(of: "Heading 1").location

        // A read of the page under way (a refresh), the copy kept meanwhile.
        hold.withLock { $0 = true }
        buffer.build()
        check(entered.wait(timeout: .now() + 2) == .success, "the read is under way")
        check(buffer.isLoading && !buffer.lines.isEmpty, "the copy is kept while it is read again")
        page.position = first; said = []
        page.quickNav(heading, forward: false)
        expect(said.first, "wrapped to the bottom", "previous heading at the first heading wraps, rather than saying top")
        check(said.contains { $0.contains("Heading 3") }, "to the last heading")
        hold.withLock { $0 = false }
        release.signal(); waitForBuffer(buffer)
    }

    test("document snapshot: interpretation and navigation never fall back to live AX") {
        let root = AXUIElementCreateApplication(910_000)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), collected = DispatchSemaphore(value: 0)
        let worker = OSAllocatedUnfairLock(initialState: false)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            worker.withLock { $0 = !Thread.isMainThread }
            entered.signal(); _ = release.wait(timeout: .now() + 3)
            defer { collected.signal() }
            return sampleCollection(root, text: "A public sample paragraph.")
        })
        let before = AXStats.calls
        var complete = false
        buffer.build { complete = true }
        check(entered.wait(timeout: .now() + 2) == .success, "collection started on worker")
        expect(buffer.status, .loading)
        check(!complete && buffer.text.length == 0, "request returns before a blocked provider completes")
        var heartbeat = false
        DispatchQueue.main.async { heartbeat = true }
        let deadline = Date().addingTimeInterval(1)
        while !heartbeat, Date() < deadline { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        check(heartbeat && worker.withLock { $0 }, "main handles another event while provider is held")
        release.signal(); check(collected.wait(timeout: .now() + 2) == .success, "provider released")
        waitForBuffer(buffer)
        check(complete, "completion follows publication")
        expect(buffer.text as String, "A public sample paragraph.\n")
        expect(buffer.status, .complete)
        expect(buffer.offset(of: AXUIElementCreateApplication(910_001)), 0)
        check(buffer.find(from: -1, forward: true, roles: ["AXHeading"]) == nil, "complete snapshot has no heading")
        expect(AXStats.calls, before, "layout and snapshot searches made no live AX requests")
    }

    test("document snapshot: refresh retains old text and coalesces requests") {
        let root = AXUIElementCreateApplication(910_000)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), collected = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 2 { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            defer { collected.signal() }
            return sampleCollection(root, text: n == 1 ? "First page text." : "Updated page text.")
        })
        buffer.build(); waitForBuffer(buffer)
        _ = collected.wait(timeout: .now() + 1)
        let reading = buffer.frozen()
        buffer.build()
        check(entered.wait(timeout: .now() + 2) == .success, "refresh is held")
        for _ in 0..<20 { buffer.build() }
        expect(buffer.text as String, "First page text.\n", "last valid same-page snapshot stays readable")
        expect(calls.withLock { $0 }, 2, "refresh requests do not restart or multiply the running walk")
        release.signal(); check(collected.wait(timeout: .now() + 2) == .success, "refresh released")
        waitForBuffer(buffer)
        expect(buffer.text as String, "Updated page text.\n")
        expect(reading.text as String, "First page text.\n", "an existing reading range retains the text its offsets describe")
        expect(buffer.lines.last?.endWithBreak, buffer.text.length, "text and offsets publish together")
    }

    test("document snapshot: navigation cancels old results and their callbacks") {
        let root = AXUIElementCreateApplication(910_000)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), collected = DispatchSemaphore(value: 0)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let buffer = WebBuffer(webArea: root, collect: { root, _, request in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 {
                entered.signal(); _ = release.wait(timeout: .now() + 3)
                cancelled.withLock { $0 = request.isCancelled }
            }
            defer { collected.signal() }
            return sampleCollection(root, text: n == 1 ? "Obsolete page." : "Current page.")
        })
        var obsolete = false, current = false
        buffer.build { obsolete = true }
        check(entered.wait(timeout: .now() + 2) == .success, "first generation held")
        buffer.newPage()
        check(buffer.text.length == 0 && buffer.status == .idle, "navigation immediately removes the previous document")
        buffer.build { current = true }
        release.signal()
        check(collected.wait(timeout: .now() + 2) == .success, "old collection unwound without waiting on main")
        waitForBuffer(buffer)
        expect(buffer.text as String, "Current page.\n")
        check(current && !obsolete && cancelled.withLock { $0 }, "only current generation publishes or completes")
    }

    test("document snapshot: cancellation rejects a result already waiting for main delivery") {
        let root = AXUIElementCreateApplication(910_000)
        let returned = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            defer { returned.signal() }
            return sampleCollection(root, text: "Too late.")
        })
        var completed = false
        buffer.build { completed = true }
        check(returned.wait(timeout: .now() + 2) == .success, "result ready while main has not run delivery")
        buffer.cancel()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        expect(buffer.status, .cancelled)
        check(buffer.text.length == 0 && !completed, "deactivation cannot publish or call a stale continuation")
    }

    test("document snapshot: every collection limit remains incomplete") {
        let root = AXUIElementCreateApplication(910_000)
        for reason in [AXWalkStop.deadline, .visits, .queries, .axQueries, .depth, .cycle, .providerFailure, .backoff] {
            let buffer = WebBuffer(webArea: root, collect: { root, _, _ in sampleCollection(root, text: "Available prefix.", stop: reason) })
            buffer.build(); waitForBuffer(buffer)
            expect(buffer.status, .partial, reason.rawValue)
            check(buffer.isPartial, "a limited walk cannot report a complete page")
        }
        let empty = WebBuffer(webArea: root, collect: { _, _, _ in
            WebBufferCollection(snapshot: AXSnapshot(nodes: [:]), documentText: "", focusedPart: nil, stop: .providerFailure, elapsedMs: 0)
        })
        empty.build(); waitForBuffer(empty)
        expect(empty.status, .unavailable, "provider failure before any content is distinct from an empty complete page")
    }

    test("document snapshot: control names states values and verbosity use existing presentation") {
        let fixture = AXFixture(app: "Public sample", bundle: "test.buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([1, 2, 3])]),
            .init(id: 1, attrs: ["AXRole": .string("AXCheckBox"), "AXTitle": .string("Enable captions"), "AXValue": .number(1), "AXParent": .element(0)]),
            .init(id: 2, attrs: ["AXRole": .string("AXTextField"), "AXPlaceholderValue": .string("Search public examples"), "AXValue": .string("sample"), "AXParent": .element(0)]),
            .init(id: 3, attrs: ["AXRole": .string("AXSlider"), "AXTitle": .string("Volume"), "AXValue": .number(0.5), "AXMinValue": .number(0), "AXMaxValue": .number(1), "AXParent": .element(0)]),
        ])
        AXReplay.load(fixture); defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        let expected = (1...3).map { id -> (String, [String]) in
            let obj = ObjectFactory.make(AXReplay.element(id))
            let label = obj.name.isEmpty ? (obj.value ?? "") : obj.name
            return (label, Speech.objectPropertiesSpeech(obj, reason: .focus).filter { $0 != label })
        }
        let buffer = WebBuffer(webArea: root)
        buffer.build(); waitForBuffer(buffer)
        expect(buffer.lines.count, 3)
        for (index, entry) in expected.enumerated() where index < buffer.lines.count {
            let line = buffer.lines[index]
            expect(buffer.text.substring(with: NSRange(location: line.start, length: line.end - line.start)), entry.0)
            expect(line.fields, entry.1, "control presentation matches the live object rules")
        }
    }

    test("document snapshot: refresh anchors the caret at publication and focus departure cancels work") {
        let root = AXUIElementCreateApplication(910_000)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 2 { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            return sampleCollection(root, text: "A public sample paragraph.")
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        page.passThrough = true   // This test exercises publication ownership without automatic speech.
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        defer { API.setFocusObject(nil, ancestors: []) }
        waitForBuffer(buffer)
        page.position = 2
        buffer.build()
        check(entered.wait(timeout: .now() + 2) == .success, "refresh held while the user continues reading")
        page.position = 14
        release.signal(); waitForBuffer(buffer)
        expect(page.position, 14, "publication must not restore the position from request time")
        API.setFocusObject(nil, ancestors: [])
        expect(buffer.status, .cancelled, "leaving the document retires collection and deferred actions")
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        waitForBuffer(buffer)
        expect(buffer.status, .complete, "returning resumes collection rather than retaining a cancelled loading state")
        expect(page.position, 14)
        buffer.cancel()
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        waitForBuffer(buffer)
        expect(buffer.status, .complete, "reactivation resumes even when the interceptor identity is unchanged")
    }

    test("document snapshot: read scopes restore nested snapshots and never admit live fallback") {
        let element = AXUIElementCreateApplication(910_000)
        let outer = AXSnapshot(nodes: [ElementKey(element): .init(attributes: ["AXRole": .string("AXButton"), "AXChildren": .array([.element(element)])], actions: ["AXPress"])])
        let inner = AXSnapshot(nodes: [ElementKey(element): .init(attributes: ["AXRole": .string("AXHeading")])])
        let before = AXStats.calls
        enum Sample: Error { case stop }
        outer.with {
            expect(element.role, "AXButton")
            expect(element.attributeResult("AXRole").value as? String, "AXButton")
            expect(element.attributeValueCountResult("AXChildren").value, 1)
            expect(element.attributesResult(["AXRole"]).attributes["AXRole"]?.value as? String, "AXButton")
            expect(element.actionNamesResult().value as? [String], ["AXPress"])
            do { try inner.with { expect(element.role, "AXHeading"); throw Sample.stop } } catch {}
            expect(element.role, "AXButton", "throwing restored the parent snapshot")
            check(element.attr("AXTitle") == nil, "missing snapshot attributes stay absent")
            check(element.parameterizedResult("AXStringForRange", axRangeValue(0, 1)).value == nil, "uncaptured parameter reads cannot make a native call")
            check(element.set("AXFocused", kCFBooleanTrue) != .success, "interpretation cannot write through the read scope")
        }
        expect(AXStats.calls, before, "all snapshot reads and the rejected write stayed local")
    }

    test("document collection: depth cycles and cancellation are reported by the actual collector") {
        var nodes = (0..<62).map { id in
            AXFixture.Node(id: id, attrs: ["AXRole": .string("AXGroup"), "AXChildren": .elements(id < 61 ? [id + 1] : [])])
        }
        nodes[0].attrs["AXRole"] = .string("AXWebArea")
        AXReplay.load(AXFixture(app: "Public sample", bundle: "test.buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: nodes))
        defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        expect(WebBufferCollection.collect(root: root, focus: nil, request: AXWalkRequest()).stop, .depth)
        let request = AXWalkRequest(); request.cancel()
        let before = AXStats.calls
        expect(WebBufferCollection.collect(root: root, focus: nil, request: request).stop, .cancelled)
        expect(AXStats.calls, before, "cancelled work is rejected before its first provider query")
        nodes[1].attrs["AXChildren"] = .elements([0])
        AXReplay.load(AXFixture(app: "Public sample", bundle: "test.buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: nodes))
        expect(WebBufferCollection.collect(root: AXReplay.root!, focus: nil, request: AXWalkRequest()).stop, .cycle)
    }

    test("document snapshot: text ranges and their copies retain offsets across publication") {
        var fixture = AXFixture(app: "Public sample", bundle: "test.ranges", recorded: "", root: 80, application: nil, focus: nil, nodes: [
            .init(id: 80, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([81])]),
            .init(id: 81, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("The original public paragraph."), "AXParent": .element(80)]),
        ])
        AXReplay.load(fixture)
        defer { BrowseModeHandler.shared.forget(pid: 900_080); AXReplay.unload() }
        let page = BrowseModeHandler.shared.document(root: AXReplay.root!)
        waitForBuffer(page.buffer)
        guard let range = page.makeTextInfo(.all) as? BufferTextInfo else { return check(false, "buffer text range") }
        let copy = range.copy()
        fixture.nodes[1].attrs["AXValue"] = .string("Replacement text.")
        AXReplay.load(fixture)
        page.buffer.build(); waitForBuffer(page.buffer)
        expect(range.text, "The original public paragraph.\n")
        expect(copy.text, range.text, "copy preserves the same publication")
        expect(page.makeTextInfo(.all)?.text, "Replacement text.\n", "new ranges use the current publication")
        page.position = 4
        range.updateCaret()
        expect(page.position, 4, "a stale range cannot apply old offsets to the new document")
    }

    test("document collection: password values are excluded before attributes are copied") {
        let fixture = AXFixture(app: "Public sample", bundle: "test.secure-buffer", recorded: "", root: 82, application: nil, focus: nil, nodes: [
            .init(id: 82, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([83])]),
            .init(id: 83, attrs: ["AXRole": .string("AXTextField"), "AXSubrole": .string("AXSecureTextField"), "AXTitle": .string("Access code"), "AXValue": .string("public dummy secret"), "AXSelectedText": .string("dummy"), "AXParent": .element(82)]),
        ])
        AXReplay.load(fixture); defer { AXReplay.unload() }
        AXReplay.reads = []
        defer { AXReplay.reads = nil }
        let collection = WebBufferCollection.collect(root: AXReplay.root!, focus: nil, request: AXWalkRequest())
        check(!(AXReplay.reads ?? []).contains { $0.id == 83 && ["AXValue", "AXSelectedText"].contains($0.attribute) },
              "the provider is never asked for the password value or selection")
        collection.snapshot.with {
            let field = AXReplay.element(83)
            expect(field.string("AXTitle"), "Access code", "the safe label remains available")
            check(field.attr("AXValue") == nil && field.attr("AXSelectedText") == nil, "neither password value is retained in the snapshot")
        }
    }

    test("document snapshot: failed refresh preserves the last valid document and its caret") {
        let root = AXUIElementCreateApplication(910_000)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 { return sampleCollection(root, text: "Still available public text.") }
            return WebBufferCollection(snapshot: AXSnapshot(nodes: [:]), documentText: "", focusedPart: nil, stop: .providerFailure, elapsedMs: 0)
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        page.passThrough = true
        waitForBuffer(buffer)
        page.position = 7
        let revision = buffer.revision
        buffer.build(); waitForBuffer(buffer)
        expect(buffer.text as String, "Still available public text.\n")
        expect(buffer.revision, revision, "failure does not replace the readable publication")
        expect(page.position, 7, "failure does not reset or re-anchor the caret")
        expect(buffer.status, .partial)
        check(buffer.isPartial && buffer.isDirty, "failed refresh stays incomplete and eligible for retry")
    }

    test("document snapshot: notifications during collection are not cleared by publication") {
        let root = AXUIElementCreateApplication(910_000)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            return sampleCollection(root, text: "Public content.")
        })
        buffer.build()
        check(entered.wait(timeout: .now() + 2) == .success, "collection is held")
        buffer.isDirty = true
        release.signal(); waitForBuffer(buffer)
        check(buffer.isDirty, "publication did not acknowledge a notification newer than its request")
        buffer.build(); waitForBuffer(buffer)
        check(!buffer.isDirty, "a subsequent collection acknowledges that dirty generation")
    }

    test("document snapshot: a page changed before the first provider read cannot publish under the old address") {
        let root = AXUIElementCreateApplication(910_000)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in sampleCollection(root, text: "Another page.") })
        var invalidated = false, completed = false
        buffer.acceptsSnapshot = { _ in false }
        buffer.build { completed = true }
        // The document's invalidation hook normally requests its new URL; this test retains the retired state.
        buffer.didInvalidate = { invalidated = true }
        waitForBuffer(buffer)
        check(invalidated && !completed, "a different address retires the old continuation")
        check(buffer.text.length == 0 && buffer.status == .idle, "none of that page was published as the old document")
    }

    test("browse boundary: a dirty same-length replacement answers from a confirmed complete copy (14 Nov 2026)") {
        AXReplay.load(threeHeadingsPage())
        defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        let state = OSAllocatedUnfairLock(initialState: (text: String(repeating: "Public text. ", count: 160), hold: false, stop: Optional<AXWalkStop>.none))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let next = state.withLock { $0 }
            if next.hold { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            return sampleCollection(root, text: next.text, stop: next.stop)
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        BrowseModeHandler.shared.adopt(page)
        let saved = config, sink = Speech.sink
        var said: [String] = []
        config.general.keyboardStyle = "windows"
        Speech.sink = { said.append($0) }
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        defer {
            release.signal()
            API.setFocusObject(nil, ancestors: [])
            BrowseModeHandler.shared.forget(pid: root.pid)
            config = saved
            Speech.sink = sink
        }
        page.refreshIfNavigated(); waitForBuffer(buffer)
        page.passThrough = false
        let key = KeyboardGesture(identifier: "kb:rightArrow")!
        @MainActor func forward() {
            page.position = buffer.text.length
            said = []
            guard let command = page.script(for: key) else { return check(false, "forward command") }
            command.handler(key)
        }
        // The first dirty end must be checked before it is called complete.
        state.withLock { $0.hold = true }
        buffer.isDirty = true
        forward()
        check(entered.wait(timeout: .now() + 2) == .success, "the first end reread is held")
        check(!said.contains("bottom"), "the first dirty end waits")
        release.signal(); waitForBuffer(buffer)
        check(said.contains("bottom"), "the complete reread found no growth")
        check(page.endReadWithoutGrowth != nil, "this page has a confirmed end")

        // A changed link preview can replace text without adding any content after the reader.
        state.withLock { $0.text = String(repeating: "Other text!. ", count: 160) }
        buffer.isDirty = true
        forward()
        check(said.contains("bottom"), "the repeated forward edge answers immediately from its copy")
        check(!said.contains("loading page"), "its background reread does not change the edge answer")
        check(entered.wait(timeout: .now() + 2) == .success, "the dirty copy is checked in the background")
        release.signal(); waitForBuffer(buffer)
        expect(page.loadsMoreAtItsEnd, nil, "same-length replacement does not mark a growing feed")

        // A completed background check can have recorded this exact copy before later AX news arrives.
        // Even when nothing has changed in the published text, that news must request another background read.
        page.endReachedInBackground = (page.endReadWithoutGrowth?.generation ?? -1, buffer.text.hash)
        buffer.isDirty = true
        forward()
        check(said.contains("bottom"), "fresh AX news on an identical copy still answers immediately")
        check(entered.wait(timeout: .now() + 2) == .success, "the dirty identical copy gets a new background check")
        release.signal(); waitForBuffer(buffer)
        expect(page.loadsMoreAtItsEnd, nil, "another no-growth check does not classify a feed")

        // An ordinary refresh can grow the page without going through either end-reading helper.
        // Its longer publication invalidates the old length certification even when freshly built and clean.
        state.withLock { $0.hold = false; $0.text += " Added by an ordinary refresh." }
        buffer.build(); waitForBuffer(buffer)
        check(buffer.text.length > (page.endReadWithoutGrowth?.length ?? Int.max), "the ordinary publication outgrew the certified copy")
        state.withLock { $0.hold = true }
        forward()
        check(!said.contains("bottom"), "a longer ordinary publication invalidates the old confirmed end")
        check(entered.wait(timeout: .now() + 2) == .success, "the newly extended end is checked before answering")
        release.signal(); waitForBuffer(buffer)
        check(said.contains("bottom"), "the longer copy can certify its end after its own complete reread")

        // The same dirty-copy path must discover genuinely longer content that arrived after its last check.
        page.endReachedInBackground = (page.endReadWithoutGrowth?.generation ?? -1, buffer.text.hash)
        state.withLock { $0.text += " Newly arrived content after the prior end." }
        buffer.isDirty = true
        forward()
        check(said.contains("bottom"), "the dirty edge answers from the confirmed copy before new content arrives")
        check(entered.wait(timeout: .now() + 2) == .success, "new AX news checks the provider despite the matching copy hash")
        release.signal(); waitForBuffer(buffer)
        check(page.loadsMoreAtItsEnd != nil, "the background check classifies actual text-length growth")

        // A known feed still waits, including when the current copy is freshly built.
        state.withLock { $0.text += " New content after the end." }
        forward()
        check(!said.contains("bottom"), "a known growing feed waits for its new content")
        check(entered.wait(timeout: .now() + 2) == .success, "the feed end reread is held")
        release.signal(); waitForBuffer(buffer)
        check(page.loadsMoreAtItsEnd != nil, "real growth retains the feed classification")

        // A newer executed key owns the reading position; the older edge must not say bottom later.
        forward()
        check(entered.wait(timeout: .now() + 2) == .success, "another feed end reread is held")
        let left = KeyboardGesture(identifier: "kb:leftArrow")!
        guard let back = page.script(for: left) else { return check(false, "backward command") }
        back.handler(left)
        said = []
        release.signal(); waitForBuffer(buffer)
        check(!said.contains("bottom"), "a newer backward key retires the pending forward edge answer")

        // A complete end certified earlier cannot certify a later truncated copy as the page's bottom.
        state.withLock { $0.hold = false; $0.stop = .visits }
        buffer.build(); waitForBuffer(buffer)
        check(buffer.stoppedAtLimit, "the provider returned an incomplete huge-page prefix")
        page.loadsMoreAtItsEnd = nil
        state.withLock { $0.hold = true }
        forward()
        check(!said.contains("bottom"), "a partial copy bypasses the confirmed-end fast path")
        check(entered.wait(timeout: .now() + 2) == .success, "the partial copy is read again before reporting its edge")
        release.signal(); waitForBuffer(buffer)
        check(said.contains("page read in part, it is very long"), "a still-partial huge page is reported as incomplete")
        check(!said.contains("bottom"), "the huge-page prefix is never reported as a complete bottom")
    }

    test("document snapshot: one heading command cannot scroll an infinite feed indefinitely") {
        let root = AXUIElementCreateApplication(910_000)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            return sampleCollection(root, text: String(repeating: "Public feed text. ", count: n), stop: .visits)
        })
        let saved = config, sink = Speech.sink
        var said = ""
        Speech.sink = { said += $0 + " " }
        config.general.keyboardStyle = "windows"
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        page.passThrough = true
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        defer { API.setFocusObject(nil, ancestors: []); config = saved; Speech.sink = sink }
        waitForBuffer(buffer)
        page.passThrough = false
        said = ""
        let key = KeyboardGesture(identifier: "kb:h")!
        guard let command = page.script(for: key) else { return check(false, "next-heading command") }
        command.handler(key)
        waitForBuffer(buffer)
        expect(calls.withLock { $0 }, 2, "the initial collection and one edge refresh, despite the feed growing every time")
        check(said.contains("read in part") && !said.contains("no next heading"), "incomplete search reports available content, not a definitive missing heading")
    }

    test("document collection: a disappearing element and oversized attributes do not discard later siblings") {
        var many: [String: AXFixture.Value] = ["AXRole": .string("AXGroup"), "AXChildren": .elements([3])]
        for i in 0..<200 { many["Custom\(i)"] = .string("public metadata") }
        AXReplay.load(.init(app: "Public changing page", bundle: "test.changing-buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([1, 404, 2, 4])]),
            .init(id: 1, attrs: many),
            .init(id: 2, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(String(repeating: "x", count: 131_073))]),
            .init(id: 3, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Inside the large metadata element.")]),
            .init(id: 4, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("The surviving last sibling.")]),
        ]))
        defer { AXReplay.unload() }
        let result = WebBufferCollection.collect(root: AXReplay.root!, focus: nil, request: AXWalkRequest())
        expect(result.stop, nil, "local omissions do not make a changing page globally incomplete")
        expect(result.skippedElements, 1)
        result.snapshot.with {
            expect(AXReplay.element(3).string("AXValue"), "Inside the large metadata element.")
            expect(AXReplay.element(4).string("AXValue"), "The surviving last sibling.")
            check(AXReplay.element(2).attr("AXValue") == nil, "the oversized value alone was omitted")
        }
    }

    test("document collection: a real tree larger than the element cap remains bounded") {
        var nodes = [AXFixture.Node(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements(Array(1...6005))])]
        nodes += (1...6005).map { .init(id: $0, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Public row \($0).")]) }
        AXReplay.load(.init(app: "Public large page", bundle: "test.large-buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: nodes))
        defer { AXReplay.unload() }
        let result = WebBufferCollection.collect(root: AXReplay.root!, focus: nil, request: AXWalkRequest())
        check(result.stop.map { [AXWalkStop.visits, .axQueries, .deadline].contains($0) } == true, "the actual large traversal reports its cap")
        check(result.snapshot.nodes.count <= 6000, "the safety cap is retained, not presented as a solution to long-page reachability")
        result.snapshot.with {
            expect(AXReplay.element(1).string("AXValue"), "Public row 1.")
            check(AXReplay.element(6005).attr("AXValue") == nil, "a tail beyond the cap is not claimed to be available")
        }
    }

    test("document collection: app exit during the provider read remains a failed read") {
        AXReplay.load(.init(app: "Public exiting app", bundle: "test.exiting-buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([1, 2])]),
            .init(id: 1, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("First public row.")]),
            .init(id: 2, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Second public row.")]),
        ]))
        defer { AXReplay.unload() }
        let root = AXReplay.root!
        var queries = 0
        let result = AXReadScope.with(while: { true }, onQuery: {
            queries += 1
            if queries == 10 { AXReplay.unload() }   // every handle becomes invalid, like process exit
            return true
        }) { WebBufferCollection.collect(root: root, focus: nil, request: AXWalkRequest()) }
        expect(result.stop, .providerFailure, "a dead root is not mistaken for isolated disappearing children")
    }

    test("document collection: queued time does not consume the actual read deadline") {
        AXReplay.load(.init(app: "Public delayed read", bundle: "test.queued-buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([1])]),
            .init(id: 1, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Read after queueing.")]),
        ]))
        defer { AXReplay.unload() }
        let result = WebBufferCollection.collect(root: AXReplay.root!, focus: nil, request: AXWalkRequest(startedAt: 0))
        expect(result.stop, nil, "an arbitrarily old submission still receives its own collection budget")
        result.snapshot.with { expect(AXReplay.element(1).string("AXValue"), "Read after queueing.") }
    }

    test("document snapshot: the first browse key waits for initial content") {
        let root = AXUIElementCreateApplication(910_000)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            entered.signal(); _ = release.wait(timeout: .now() + 3)
            return sampleCollection(root, text: "The page has arrived.")
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        defer { API.setFocusObject(nil, ancestors: []) }
        check(entered.wait(timeout: .now() + 2) == .success, "initial read is held")
        var ran = false
        check(page.deferInitialContent { ran = true }, "the command is accepted for deferred execution")
        check(!ran, "no command searches an empty pending snapshot")
        release.signal(); waitForBuffer(buffer)
        check(ran, "the same command executes after initial publication")
        let arrow = KeyboardGesture(identifier: "kb:downArrow")!
        let first = page.script(for: arrow), second = page.script(for: arrow)
        check(first != nil && first === second, "loaded commands retain identity for ScriptHandler repeat tracking")
    }

    test("Say All: an existing reading snapshot continues through page refresh") {
        var nodes = [AXFixture.Node(id: 80, attrs: ["AXRole": .string("AXWebArea"), "AXChildren": .elements([81, 83, 85, 87, 89])])]
        for i in 0..<5 {
            nodes.append(.init(id: 81 + i * 2, attrs: ["AXRole": .string("AXGroup"), "AXChildren": .elements([82 + i * 2])]))
            nodes.append(.init(id: 82 + i * 2, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Original public line \(i + 1).")]))
        }
        AXReplay.load(.init(app: "Public reading", bundle: "test.sayall-buffer", recorded: "", root: 80, application: nil, focus: nil, nodes: nodes))
        let driver = Speech.enqueueTestDriver, saved = config
        var queued: [(String, (@Sendable () -> Void)?)] = []
        Speech.enqueueTestDriver = { text, start, _ in queued.append((text, start)) }
        defer {
            SayAll.stop(); Speech.enqueueTestDriver = driver; config = saved
            BrowseModeHandler.shared.forget(pid: 900_080); AXReplay.unload()
        }
        let page = BrowseModeHandler.shared.document(root: AXReplay.root!)
        waitForBuffer(page.buffer)
        guard let reading = page.makeTextInfo(.first) else { return check(false, "initial reading range") }
        SayAll.readText(info: reading)
        nodes[0].attrs["AXChildren"] = .elements([100, 81, 83, 85, 87, 89])
        nodes.append(.init(id: 100, attrs: ["AXRole": .string("AXGroup"), "AXChildren": .elements([101])]))
        nodes.append(.init(id: 101, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Inserted above the reader.")]))
        if let replaced = nodes.firstIndex(where: { $0.id == 88 }) { nodes[replaced].attrs["AXValue"] = .string("Replacement public text.") }
        AXReplay.load(.init(app: "Public reading", bundle: "test.sayall-buffer", recorded: "", root: 80, application: nil, focus: nil, nodes: nodes))
        page.buffer.build(); waitForBuffer(page.buffer)
        check(SayAll.isRunning, "publishing a new copy does not stop the existing reader")
        guard let start = queued.first?.1 else { return check(false, "queued speech start") }
        start()
        let until = Date().addingTimeInterval(2)
        while queued.count < 4, Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        expect(page.position, page.buffer.text.range(of: "Original public line 1").location, "the caret follows the spoken line after text is inserted above it")
        check(queued.contains { $0.0.contains("Original public line 4") }, "subsequent chunks still read the old snapshot")
        check(!queued.contains { $0.0.contains("Replacement public text") }, "a refresh cannot substitute new text under old reading offsets")
    }

    test("VoiceOver find: a dirty page is searched after its refreshed heading arrives") {
        let root = AXUIElementCreateApplication(910_000), heading = AXUIElementCreateApplication(910_002), text = AXUIElementCreateApplication(910_003)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 { return sampleCollection(root, text: "Public introduction.") }
            entered.signal(); _ = release.wait(timeout: .now() + 3)
            let ordinary = AXUIElementCreateApplication(910_001)
            return WebBufferCollection(snapshot: AXSnapshot(nodes: [
                ElementKey(root): .init(attributes: ["AXRole": .string("AXWebArea"), "AXChildren": .array([.element(ordinary), .element(heading)])]),
                ElementKey(ordinary): .init(attributes: ["AXRole": .string("AXStaticText"), "AXValue": .string("Public introduction.")]),
                ElementKey(heading): .init(attributes: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXChildren": .array([.element(text)])]),
                ElementKey(text): .init(attributes: ["AXRole": .string("AXStaticText"), "AXValue": .string("New public heading.")]),
            ]), documentText: "", focusedPart: nil, stop: nil, elapsedMs: 0)
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        let sink = Speech.sink; var heard = ""
        Speech.sink = { heard += $0 }
        defer { API.setFocusObject(nil, ancestors: []); Speech.sink = sink }
        waitForBuffer(buffer)
        buffer.isDirty = true
        page.searchKey("AXHeadingSearchKey", spoken: "heading", forward: true)
        check(entered.wait(timeout: .now() + 2) == .success, "VoiceOver find requested its refresh")
        expect(page.position, 0, "the old copy is not searched while collection is held")
        check(!heard.contains("no next heading"), "no premature missing-heading announcement")
        release.signal(); waitForBuffer(buffer)
        expect(page.position, buffer.find(from: -1, forward: true, roles: ["AXHeading"])?.offset ?? -1)
        check(page.position > 0 && !heard.contains("no next heading"), "find lands on the refreshed heading")
    }

    // 17 Nov 2026: VoiceOver's find answers from the copy held when what it looks for is there, and a find waiting for a
    // fresh copy is not dropped by a later key that moved nothing. Logic only: no timing on a real long page.
    test("VoiceOver find: a dirty page answers at once from the copy it holds") {
        let root = AXUIElementCreateApplication(911_000)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n > 1 { _ = release.wait(timeout: .now() + 3) }
            return headingCollection(root, base: 911_000)
        })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        let sink = Speech.sink; var heard = ""
        Speech.sink = { heard += $0 }
        defer { release.signal(); waitForBuffer(buffer); API.setFocusObject(nil, ancestors: []); Speech.sink = sink }
        waitForBuffer(buffer)
        buffer.isDirty = true
        page.searchKey("AXHeadingSearchKey", spoken: "heading", forward: true)
        let heading = buffer.find(from: -1, forward: true, roles: ["AXHeading"])?.offset ?? -1
        // (What is said there is not checked: the made-up elements give no text to read. The landing is what changed.)
        expect(page.position, heading, "the heading in the copy held is reached at once, without waiting for a fresh copy")
        check(!heard.contains("no next heading"), "and nothing says there is none")
    }

    for laterKeyMoves in [false, true] {
        test("VoiceOver find: a find waiting for the copy, a later key that \(laterKeyMoves ? "moves the reading" : "moves nothing")") {
            let root = AXUIElementCreateApplication(912_000)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let buffer = WebBuffer(webArea: root, collect: { root, _, _ in
                let n = calls.withLock { $0 += 1; return $0 }
                if n == 1 { return sampleCollection(root, text: "Public introduction.") }
                entered.signal(); _ = release.wait(timeout: .now() + 3)
                return headingCollection(root, base: 912_000)
            })
            let page = BrowseModeDocument(webArea: root, buffer: buffer)
            API.setFocusObject(nil, ancestors: [], interceptor: page)
            let sink = Speech.sink; var heard = ""
            Speech.sink = { heard += $0 }
            defer { API.setFocusObject(nil, ancestors: []); Speech.sink = sink }
            waitForBuffer(buffer)
            buffer.isDirty = true
            page.searchKey("AXHeadingSearchKey", spoken: "heading", forward: true)
            check(entered.wait(timeout: .now() + 2) == .success, "the heading is not in the copy held, so a fresh copy is waited for")
            // A later key: counted as arrived, and looked up on the page, as every key is.
            let later = KeyboardGesture(identifier: "kb:z")!
            ScriptHandler.noteKeyArrived(later)
            _ = page.script(for: later)
            if laterKeyMoves { page.position = 1 }
            release.signal(); waitForBuffer(buffer)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            if laterKeyMoves {
                expect(page.position, 1, "a later key that moved the reading has answered; the find is not")
                check(!heard.contains("New public heading"), "and is not read")
            } else {
                expect(page.position, buffer.find(from: -1, forward: true, roles: ["AXHeading"])?.offset ?? -1, "the waiting find is answered, not dropped")
            }
        }
    }

    test("document refresh: scrolling shares AX health and cancellation admission") {
        AXReplay.load(.init(app: "Public scroll", bundle: "test.scroll-buffer", recorded: "", root: 0, application: nil, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea")]),
            .init(id: 1, attrs: ["AXRole": .string("AXStaticText")], actions: ["AXScrollToVisible"]),
        ]))
        defer { AXReplay.unload() }
        let before = AXStats.calls
        let buffer = WebBuffer(webArea: AXReplay.root!, collect: { root, _, _ in sampleCollection(root, text: "After scrolling.") })
        buffer.build(scrollTo: AXReplay.element(1)); waitForBuffer(buffer)
        expect(AXStats.calls, before + 1, "the actual scroll action is timed and counted by AXHealth")
        expect(AXReplay.actions.count, 1)
        let request = AXWalkRequest(); request.cancel()
        let budget = AXWalkBudget(request: request)
        let result = AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }) { AXReplay.element(1).actionResult("AXScrollToVisible") }
        expect(result.status, .clientWorkStopped)
        check(!result.wasAttempted, "cancelled scroll never reaches the provider")
        expect(AXReplay.actions.count, 1)
    }

    // 25 Nov 2026: a Mail footer "Privacy Policy · Terms of Use · Unsubscribe" is one line. Every link on it is a stop.
    /// A page of blocks: a "\n" piece ends a block (a group, so a line of its own); a "link:" piece is a link with that
    /// text; any other piece is plain text. Runs `body` with the buffer, its page and the page's text, then unloads.
    @MainActor func withLinksPage(_ pieces: [String], _ body: (WebBuffer, BrowseModeDocument, NSString) -> Void) {
        var f = AXFixture(app: "Public sample", bundle: "test.links", recorded: "", root: 0, application: 1, focus: 0, nodes: [])
        var blocks: [[Int]] = [[]]
        var id = 100
        for piece in pieces {
            if piece == "\n" { blocks.append([]); continue }
            let owner = 10 + blocks.count - 1
            if piece.hasPrefix("titled:") {
                // A link whose words are its title, with no text inside: the line's own element is then this link.
                let link = id; id += 1
                f.nodes.append(.init(id: link, attrs: ["AXRole": .string("AXLink"), "AXTitle": .string(String(piece.dropFirst(7))), "AXParent": .element(owner), "AXChildren": .elements([])]))
                blocks[blocks.count - 1].append(link)
            } else if piece.hasPrefix("link:") {
                // "\u{1}" splits a link's text over several children (a link of several pieces).
                let parts = String(piece.dropFirst(5)).components(separatedBy: "\u{1}")
                let link = id, kids = Array((id + 1)...(id + parts.count)); id += parts.count + 1
                f.nodes.append(.init(id: link, attrs: ["AXRole": .string("AXLink"), "AXParent": .element(owner), "AXChildren": .elements(kids)]))
                for (t, part) in zip(kids, parts) { f.nodes.append(.init(id: t, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(part), "AXParent": .element(link)])) }
                blocks[blocks.count - 1].append(link)
            } else {
                let t = id; id += 1
                f.nodes.append(.init(id: t, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(piece), "AXParent": .element(owner)]))
                blocks[blocks.count - 1].append(t)
            }
        }
        for (n, kids) in blocks.enumerated() { f.nodes.append(.init(id: 10 + n, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements(kids)])) }
        f.nodes.append(.init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://example.com/links"), "AXParent": .element(1), "AXChildren": .elements(blocks.indices.map { 10 + $0 })]))
        f.nodes.append(.init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXTitle": .string("Public sample"), "AXChildren": .elements([0])]))
        withFixturePage(f, body)
    }
    /// Runs `body` on a page made from a fixture whose web area is node 0.
    @MainActor func withFixturePage(_ f: AXFixture, _ body: (WebBuffer, BrowseModeDocument, NSString) -> Void) {
        AXReplay.load(f)
        defer { AXReplay.unload() }
        guard let root = AXReplay.root else { return check(false, "fixture root") }
        let buffer = WebBuffer(webArea: root, collect: { root, focus, request in WebBufferCollection.collect(root: root, focus: focus, request: request) })
        let page = BrowseModeDocument(webArea: root, buffer: buffer)
        BrowseModeHandler.shared.adopt(page)
        API.setFocusObject(nil, ancestors: [], interceptor: page)
        let sink = Speech.sink, edge = Tones.edgeSound
        Speech.sink = { _ in }
        Tones.edgeSound = { _ in }
        defer { Speech.sink = sink; Tones.edgeSound = edge; API.setFocusObject(nil, ancestors: []); BrowseModeHandler.shared.forget(pid: root.pid) }
        page.hasWebKitSearch = false
        page.refreshIfNavigated(); waitForBuffer(buffer)
        body(buffer, page, buffer.text)
        waitForBuffer(buffer)   // no read of the page may outlive the fixture
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        waitForBuffer(buffer)
    }

    // 8 Dec 2026, the owner: in VoiceOver's order a heading or a list said after its words leaves the listener waiting to
    // know where they are. What a line is inside comes first; a form control's role still follows the words. 9 Dec 2026:
    // a link comes first too, and a jump (the heading key, the next link) says the words, then what they are, as VoiceOver.
    test("role order: in VoiceOver's order reading says headings, lists and links first, controls after; a jump says the words first") {
        var f = AXFixture(app: "Public sample", bundle: "test.order", recorded: "", root: 0, application: 1, focus: 0, nodes: [])
        f.nodes = [
            .init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXTitle": .string("Public sample"), "AXChildren": .elements([0])]),
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://example.com/order"), "AXParent": .element(1), "AXChildren": .elements([10, 20, 30, 40, 50])]),
            .init(id: 10, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([100])]),
            .init(id: 100, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Before."), "AXParent": .element(10)]),
            .init(id: 20, attrs: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXParent": .element(0), "AXChildren": .elements([200])]),
            .init(id: 200, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Title"), "AXParent": .element(20)]),
            .init(id: 30, attrs: ["AXRole": .string("AXList"), "AXParent": .element(0), "AXChildren": .elements([31])]),
            .init(id: 31, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXListItem"), "AXParent": .element(30), "AXChildren": .elements([310])]),
            .init(id: 310, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Apple"), "AXParent": .element(31)]),
            .init(id: 40, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([400])]),
            .init(id: 400, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string("Go"), "AXParent": .element(40), "AXChildren": .elements([])]),
            .init(id: 50, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([500])]),
            .init(id: 500, attrs: ["AXRole": .string("AXLink"), "AXParent": .element(50), "AXChildren": .elements([501])]),
            .init(id: 501, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("About"), "AXParent": .element(500)]),
        ]
        let saved = config.documentFormatting.roleOrder
        defer { config.documentFormatting.roleOrder = saved }
        config.documentFormatting.roleOrder = "after"
        withFixturePage(f) { _, page, _ in
            var said = ""
            Speech.sink = { said += $0 + " " }
            @MainActor func press() -> String {
                said = ""; page.script(named: "moveByLine_forward")?.handler(KeyboardGesture(identifier: "kb:downArrow")!)
                return String(said.unicodeScalars.filter { $0 != "\u{F8F0}" && $0 != "\u{F8F1}" }).trimmingCharacters(in: .whitespaces)
            }
            page.position = 0
            let heading = press(), item = press(), button = press(), link = press()
            check(heading.hasPrefix(Phrases.headingLevel(2)) && heading.hasSuffix("Title"), "the heading first: \(heading)")
            check(item.hasPrefix("list") && item.hasSuffix("Apple"), "the list first: \(item)")
            check(button.hasPrefix("Go") && button.contains(Role.button.displayString), "the button after its words: \(button)")
            check(link.contains("\(Role.link.displayString) About"), "the link before its words: \(link)")
            // A jump: the words, then what they are.
            @MainActor func jump(_ name: String) -> String {
                guard let q = BrowseModeDocument.quickNav.first(where: { $0.name == name }) else { check(false, "the \(name) key"); return "" }
                said = ""; page.position = -1; page.quickNav(q, forward: true)
                return String(said.unicodeScalars.filter { $0 != "\u{F8F0}" && $0 != "\u{F8F1}" }).trimmingCharacters(in: .whitespaces)
            }
            let h = jump("Heading"), l = jump("Link")
            check(h.hasPrefix("Title") && h.contains(Phrases.headingLevel(2)), "the heading key: the words, then the heading: \(h)")
            check(l.hasPrefix("About") && l.contains(Role.link.displayString), "the link key: the words, then the link: \(l)")
            expect(Phrases.landing(kind: "k", words: "w"), "w, k", "VoiceOver's order for any landing")
        }
        config.documentFormatting.roleOrder = "before"
        expect(Phrases.landing(kind: "k", words: "w"), "k, w", "NVDA's and JAWS's order for any landing")
    }

    test("links: every link on a line is a stop; Find leaves the reading position on the match (25 Nov 2026)") {
        @MainActor func stops(_ buffer: WebBuffer, forward: Bool) -> [Int] {
            var out: [Int] = [], at = forward ? -1 : buffer.text.length + 1
            while out.count < 20, let h = buffer.find(from: at, forward: forward, roles: ["AXLink"]) { out.append(h.offset); at = h.offset }
            return out
        }
        let footer = ["link:Privacy Policy", " · ", "link:Terms of Use", " · ", "link:Unsubscribe"]
        withLinksPage(footer) { three, page3, text in
            let starts = ["Privacy Policy", "Terms of Use", "Unsubscribe"].map { text.range(of: $0).location }
            check(three.lines.count == 1, "the footer is one line (\(three.lines.count))")
            expect(stops(three, forward: true), starts, "three links on a line: three stops forward, in order")
            expect(stops(three, forward: false), starts.reversed(), "and three backward")
            // Find: the reading position lands on the match itself, so the press goes to the link that holds it.
            page3.position = 0
            check(page3.find("sub", forward: true), "sub is found")
            expect(page3.position, starts[2] + 2, "the reading position is on the match, not the start of the line")
            check(three.segment(at: page3.position).map { $0.start == starts[2] } ?? false, "the segment there is the third link")
            check(page3.find("sub", forward: true), "Find Next wraps round to the one match")
            expect(page3.position, starts[2] + 2, "one match on the page: it wraps to it again")
            check(page3.find("o", forward: false), "a search backward finds an earlier o")
            check(page3.position < starts[2] + 2, "and goes backward")
        }
        withLinksPage(["link:Only link"]) { one, _, _ in
            expect(stops(one, forward: true).count, 1, "a line that is one link gives one stop")
            expect(stops(one, forward: false).count, 1, "and one backward")
        }
        withLinksPage(["link:" + String(repeating: "wrapped link words ", count: 30)]) { wrapped, _, _ in
            check(wrapped.lines.count > 1, "the long link wraps over lines")
            expect(stops(wrapped, forward: true).count, 1, "a link wrapped over lines is one stop forward")
            expect(stops(wrapped, forward: false).count, 1, "and one backward")
            expect(wrapped.items(inLine: 0).items.count, 1, "a wrapped link is one item, on the line it starts")
            check(wrapped.items(inLine: 1).continued && wrapped.items(inLine: 1).items.isEmpty, "and its carrying-on line has no item of its own")
        }
    }

    test("presentation categories: one per role, as NVDA has them (8 Dec 2026)") {
        expect(PresentationCategory.of(role: "AXHeading", subrole: ""), .singleLine)
        expect(PresentationCategory.of(role: "AXLink", subrole: ""), .singleLine)
        expect(PresentationCategory.of(role: "AXButton", subrole: ""), .singleLine)
        expect(PresentationCategory.of(role: "AXList", subrole: ""), .container)
        expect(PresentationCategory.of(role: "AXTable", subrole: ""), .container)
        expect(PresentationCategory.of(role: "AXGroup", subrole: "AXBlockQuote"), .container)
        expect(PresentationCategory.of(role: "AXGroup", subrole: "AXLandmarkMain"), .container)
        expect(PresentationCategory.of(role: "AXCell", subrole: ""), .cell)
        expect(PresentationCategory.of(role: "AXGroup", subrole: ""), .layout)
    }

    // 8 Dec 2026: a heading wrapped onto three lines said "heading level 2" on the first only; NVDA says it on each line.
    test("wrapped lines: each line of a heading, a link or a button says what it is; a block quote only where it begins") {
        var f = AXFixture(app: "Public sample", bundle: "test.wrap", recorded: "", root: 0, application: 1, focus: 0, nodes: [])
        let headingWords = "A heading long enough to wrap onto more than one line of the page"
        let linkWords = "words that go on long enough to wrap onto more than one line here"
        let buttonWords = "Press here to send all of the words of this long form"
        let quoteWords = "Words said by someone that go on long enough to wrap onto more lines"
        f.nodes = [
            .init(id: 1, attrs: ["AXRole": .string("AXApplication"), "AXTitle": .string("Public sample"), "AXChildren": .elements([0])]),
            .init(id: 0, attrs: ["AXRole": .string("AXWebArea"), "AXURL": .url("https://example.com/wrap"), "AXParent": .element(1), "AXChildren": .elements([10, 20, 11, 14, 12, 13])]),
            .init(id: 10, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([100])]),
            .init(id: 100, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("Before."), "AXParent": .element(10)]),
            .init(id: 20, attrs: ["AXRole": .string("AXHeading"), "AXValue": .number(2), "AXParent": .element(0), "AXChildren": .elements([200])]),
            .init(id: 200, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(headingWords), "AXParent": .element(20)]),
            .init(id: 11, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([110])]),
            .init(id: 110, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string("After."), "AXParent": .element(11)]),
            .init(id: 14, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXBlockQuote"), "AXParent": .element(0), "AXChildren": .elements([140])]),
            .init(id: 140, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(quoteWords), "AXParent": .element(14)]),
            .init(id: 12, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([120])]),
            .init(id: 120, attrs: ["AXRole": .string("AXLink"), "AXParent": .element(12), "AXChildren": .elements([121])]),
            .init(id: 121, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(linkWords), "AXParent": .element(120)]),
            .init(id: 13, attrs: ["AXRole": .string("AXGroup"), "AXParent": .element(0), "AXChildren": .elements([130])]),
            .init(id: 130, attrs: ["AXRole": .string("AXButton"), "AXTitle": .string(buttonWords), "AXParent": .element(13), "AXChildren": .elements([])]),
        ]
        let saved = (config.virtualBuffers.maxLineLength, config.documentFormatting.roleOrder)
        defer { config.virtualBuffers.maxLineLength = saved.0; config.documentFormatting.roleOrder = saved.1 }
        config.virtualBuffers.maxLineLength = 30
        let heading = Phrases.headingLevel(2), link = Role.link.displayString, button = Role.button.displayString
        for after in [false, true] {
            config.documentFormatting.roleOrder = after ? "after" : "before"
            withFixturePage(f) { buffer, page, _ in
                var said: [String] = []
                Speech.sink = { said.append($0) }
                @MainActor func press(_ name: String) { said = []; page.script(named: name)?.handler(KeyboardGesture(identifier: "kb:downArrow")!) }
                // Every line from the top, by line: lines[n] is what line n said.
                page.position = 0
                var lines: [String] = [buffer.lines.isEmpty ? "" : "Before."]
                while lines.count < 30 {
                    let was = page.position
                    press("moveByLine_forward")
                    if page.position == was { break }
                    lines.append(said.joined(separator: " "))
                }
                expect(lines.count, buffer.lines.count, "every line was read once")
                @MainActor func on(_ role: String) -> [Int] { buffer.lines.indices.filter { buffer.lines[$0].element?.role == role || buffer.lines[$0].inside.contains { $0.role == role } } }
                let headingLines = on("AXHeading"), buttonLines = buffer.lines.indices.filter { buffer.lines[$0].isControl }
                let quoteLines = buffer.lines.indices.filter { buffer.lines[$0].inside.contains { $0.string(kAXSubroleAttribute) == "AXBlockQuote" } }
                let linkLines = buffer.lines.indices.filter { n in buffer.segments.contains { $0.isLink && $0.start < buffer.lines[n].end && $0.end > buffer.lines[n].start } }
                for (name, rows) in [("heading", headingLines), ("quote", quoteLines), ("link", linkLines), ("button", buttonLines)] {
                    check(rows.count > 1, "the \(name) wraps (\(rows.count) lines)")
                }
                for n in headingLines { check(lines[n].contains(heading), "heading line \(n) says the heading (after: \(after)): \(lines[n])") }
                for n in linkLines { expect(lines[n].components(separatedBy: link).count - 1, 1, "link line \(n) says link once (after: \(after)): \(lines[n])") }
                for n in buttonLines { expect(lines[n].components(separatedBy: button).count - 1, 1, "button line \(n) says button once (after: \(after)): \(lines[n])") }
                // A block quote is a container: said where it begins, not on each line.
                for n in quoteLines.dropFirst() { check(!lines[n].lowercased().contains("quote"), "quote line \(n) is just its words (after: \(after)): \(lines[n])") }
                let afterHeading = lines.firstIndex { $0.contains("After.") } ?? 0
                check(!lines[afterHeading].contains(heading), "the line after the heading does not say it: \(lines[afterHeading])")
                // By word, inside the heading's second line: the heading is not said again.
                page.position = buffer.lines[headingLines[1]].start
                press("moveByWord_forward")
                check(!said.joined().contains(heading), "a word on the heading's second line does not repeat it: \(said)")
            }
        }
    }

    test("VO-Right and VO-Left: each link and each run of text is an item; a long link is read once (25 Nov 2026)") {
        let footer = ["link:Privacy Policy", " · ", "link:Terms of Use", " · ", "link:Unsubscribe"]
        withLinksPage(["Intro line here", "\n"] + footer + ["\n", "Closing line here"]) { rows, page, text in
            let at = { (w: String) in text.range(of: w).location }
            expect(rows.lines.count, 3, "intro, footer and closing are three lines")
            @MainActor func press(_ name: String) { page.script(named: name)?.handler(KeyboardGesture(identifier: "kb:downArrow")!) }
            page.position = 0
            var seen: [Int] = []
            for _ in 0..<5 { press("moveByItem_forward"); seen.append(page.position) }
            expect(seen, [at("Privacy Policy"), at("Terms of Use"), at("Unsubscribe"), at("Closing line here"), at("Closing line here")],
                   "forward: three links, then the closing line; the bottom stays at the bottom")
            check(rows.segment(at: seen[1]).map { $0.isLink } ?? false, "VO Space at the second stop presses a link")
            seen = []
            for _ in 0..<4 { press("moveByItem_back"); seen.append(page.position) }
            expect(seen, [at("Unsubscribe"), at("Terms of Use"), at("Privacy Policy"), 0], "backward: each link, then the line above")
            expect(rows.items(inLine: 1).items.count, 3, "separators are not stops")
            expect(rows.items(inLine: 0).items.count, 1, "a line with no link gives its one text item, which is moved by as a line")
            expect(rows.items(inLine: 99).items.count, 0, "a line that is not there has none")
        }
        withLinksPage(["Read the ", "link:docs", " for more"]) { mixed, _, _ in
            expect(mixed.items(inLine: 0).items.map { $0.isLink }, [false, true, false], "text, link, text is three items")
        }
        withLinksPage(["·  |  ·"]) { bars, _, _ in
            expect(bars.items(inLine: 0).items.count, 0, "a line of separators only has no item")
        }
        withLinksPage((0..<300).flatMap { ["link:tag\($0)", " "] }) { cloud, _, _ in
            check((0..<cloud.lines.count).reduce(0, { $0 + cloud.items(inLine: $1).items.count }) == 300, "a tag cloud of 300 links is exactly 300 items over its lines")
        }
        // A link piece with no length must not hold the walk for ever, and the other links on the line still count.
        withLinksPage(["link:One", " · ", "link:", " · ", "link:Two"]) { gap, _, _ in
            check(gap.items(inLine: 0).items.filter { $0.isLink }.count >= 2, "an empty link piece is passed over and the other links are items")
        }
        // A link whose pieces break exactly where the line does: the piece that starts the next line is its tail, not a link.
        let width = max(20, config.virtualBuffers.maxLineLength)
        withLinksPage(["link:" + String(repeating: "x", count: width - 1) + " \u{1}tail words of the link"]) { broken, _, _ in
            expect(broken.items(inLine: 0).items.filter { $0.isLink }.count, 1, "the link is one item, on the line it starts")
            check(broken.lines.count > 1 && broken.items(inLine: 1).continued && broken.items(inLine: 1).items.isEmpty, "its tail, a piece starting where the line starts, is carried over: no second stop")
        }
        // A link of many lines between two text lines: one stop at its start, read to its end; the tail lines are no stop.
        let longLink = "link:" + String(repeating: "a very long web address that wraps ", count: 12)
        withLinksPage(["Opening line", "\n", longLink, "\n", "Closing line"]) { long, page, text in
            @MainActor func press(_ name: String) { page.script(named: name)?.handler(KeyboardGesture(identifier: "kb:downArrow")!) }
            let linkAt = text.range(of: "a very long").location, closeAt = text.range(of: "Closing line").location
            check(long.lines.count >= 6, "the link runs over many lines (\(long.lines.count))")
            page.position = 0
            var stops: [Int] = []
            for _ in 0..<4 { press("moveByItem_forward"); stops.append(page.position) }
            expect(stops, [linkAt, closeAt, closeAt, closeAt], "forward: the link's start, then the closing line; no stop on the link's tail lines")
            let head = long.items(inLine: long.lineIndex(at: linkAt) ?? 0).items
            expect(head.first?.end ?? -1, long.linkEnd(at: linkAt) ?? -2, "the item read at the link's stop reaches the link's end")
            stops = []
            for _ in 0..<3 { press("moveByItem_back"); stops.append(page.position) }
            expect(stops, [linkAt, 0, 0], "backward: the link's start (not its tail lines), then the opening line")
        }
        // The text after the tail of a link carried over from above is the stop after the link, not the line's start.
        withLinksPage(["Opening line", "\n", longLink, " and then some words after it", "\n", "Closing line"]) { tail, page, text in
            @MainActor func press(_ name: String) { page.script(named: name)?.handler(KeyboardGesture(identifier: "kb:downArrow")!) }
            let linkAt = text.range(of: "a very long").location, after = tail.linkEnd(at: text.range(of: "a very long").location) ?? -1
            page.position = 0
            press("moveByItem_forward"); expect(page.position, linkAt, "forward: the link first")
            press("moveByItem_forward"); expect(page.position, after, "then the text after its tail, not the start of the tail line")
            press("moveByItem_back"); expect(page.position, linkAt, "backward from that text: the link")
        }
    }

    test("VO-Right and VO-Left: the edges, the middle of an item, separators and what VO-Space may press (25 Nov 2026)") {
        let footer = ["link:Privacy Policy", " · ", "link:Terms of Use", " · ", "link:Unsubscribe"]
        @MainActor func press(_ page: BrowseModeDocument, _ name: String) { page.script(named: name)?.handler(KeyboardGesture(identifier: "kb:downArrow")!) }
        // The footer ends the page: Find "sub", then VO-Right says bottom and stays inside Unsubscribe.
        withLinksPage(["Intro line here", "\n"] + footer) { buffer, page, text in
            var heard = ""; let saved = Speech.sink; Speech.sink = { heard += $0 + "|" }; defer { Speech.sink = saved }
            let third = text.range(of: "Unsubscribe").location, second = text.range(of: "Terms of Use").location
            page.position = 0
            check(page.find("sub", forward: true), "sub is found")
            let match = page.position
            expect(match, third + 2, "Find is on the match")
            heard = ""
            press(page, "moveByItem_forward")
            expect(page.position, match, "VO-Right at the page's end leaves the position where it was")
            check(heard.contains("bottom"), "and says the bottom (\(heard))")
            check(buffer.segment(at: page.position).map { $0.start == third } ?? false, "so VO-Space presses the third link")
            expect(page.itemHeardAlone?.start ?? -1, third, "the item read again is Unsubscribe")
            // D: VO-Left from the middle of an item goes to the item before it; from a separator, to the item before the separator.
            press(page, "moveByItem_back")
            expect(page.position, second, "VO-Left from the middle of Unsubscribe goes to Terms of Use")
            page.position = text.range(of: "·").location + 1
            press(page, "moveByItem_back")
            expect(page.position, text.range(of: "Privacy Policy").location, "VO-Left from a separator goes to the item before it")
        }
        // The same at the top with VO-Left.
        withLinksPage(footer) { buffer, page, text in
            var heard = ""; let saved = Speech.sink; Speech.sink = { heard += $0 + "|" }; defer { Speech.sink = saved }
            page.position = 0
            check(page.find("pri", forward: true), "pri is found")
            let match = page.position
            heard = ""
            press(page, "moveByItem_back")
            expect(page.position, match, "VO-Left at the page's top leaves the position where it was")
            check(heard.contains("top"), "and says the top (\(heard))")
            check(buffer.segment(at: page.position).map { $0.start == 0 } ?? false, "so VO-Space presses the first link")
        }
        // A link wrapping to the page's end: VO-Right says the end and stays on the link; its tail is not read as a line.
        let longLink = "link:" + String(repeating: "a very long web address that wraps ", count: 12)
        withLinksPage(["Opening line", "\n", longLink]) { buffer, page, text in
            var heard = ""; let saved = Speech.sink; Speech.sink = { heard += $0 + "|" }; defer { Speech.sink = saved }
            let linkAt = text.range(of: "a very long").location
            page.position = 0
            press(page, "moveByItem_forward"); expect(page.position, linkAt, "the link is reached")
            heard = ""
            press(page, "moveByItem_forward")
            expect(page.position, linkAt, "VO-Right at the end of a link that ends the page stays on the link")
            check(heard.contains("bottom"), "and says the bottom (\(heard))")
        }
        // VO-Space and text read alone: the fallback along the line must not press the link beside it.
        withLinksPage(["Header line", "\n", "You can permanently ", "link:Delete account"]) { buffer, page, text in
            page.position = 0
            press(page, "moveByItem_forward")
            check(page.itemHeardAlone.map { !$0.isLink && $0.start <= page.position && page.position < $0.end } ?? false, "text read alone is recorded, so the fallback does not choose the link")
            press(page, "moveByItem_forward")
            check(page.itemHeardAlone?.isLink == true, "after the link is read the fallback may press it")
            page.position = 0
            press(page, "moveByLine_forward")
            check(page.itemHeardAlone == nil, "after Down Arrow read the whole line the record is gone and the fallback is used")
        }
        // E: what is a separator.
        withLinksPage(["link:A", " 🙂 ", "link:B"]) { b, _, _ in expect(b.items(inLine: 0).items.count, 3, "an emoji between links is a stop") }
        withLinksPage(["link:A", " € ", "link:B"]) { b, _, _ in expect(b.items(inLine: 0).items.count, 3, "a currency sign between links is a stop") }
        withLinksPage(["link:A", " | > · ", "link:B"]) { b, _, _ in expect(b.items(inLine: 0).items.count, 2, "a bar, an arrow sign and a dot are separators") }
        // A footer whose first link has its words as a title and no text inside it: all three links are reached.
        withLinksPage(["titled:Privacy Policy", " · ", "link:Terms of Use", " · ", "link:Unsubscribe"]) { buffer, _, text in
            expect(buffer.lines.count, 1, "the footer is one line")
            // (The line's own element came out as the web area here, not the link: the exact shape of the Mail footer is not reproduced by this fixture.)
            var out: [Int] = [], at = -1
            while out.count < 10, let h = buffer.find(from: at, forward: true, roles: ["AXLink"]) { out.append(h.offset); at = h.offset }
            expect(out.count, 3, "the link keys reach all three links (\(out))")
        }
    }
}
