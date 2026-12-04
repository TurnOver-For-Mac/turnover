// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import os
import TurnOverCore
import AXFixtures

nonisolated private final class MediaTestGate: Sendable {
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    func hold() { entered.signal(); _ = release.wait(timeout: .now() + 3) }
}

nonisolated private final class MediaTestDeliveries: Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: [@MainActor @Sendable () -> Void]())
    func enqueue(_ body: @escaping @MainActor @Sendable () -> Void) { pending.withLock { $0.append(body) } }
    @MainActor func one() -> Bool {
        let body = pending.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        guard let body else { return false }; body(); return true
    }
}

nonisolated private final class MediaTestSource: Sendable {
    struct State: Sendable {
        var result: MediaView.ReadResult?
        var gate: MediaTestGate?
        var sidebars: [[String]] = []
        var windows: [Int?] = []
        var onMain: [Bool] = []
        var cancelled = 0
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    func read(_ input: MediaView.ReadInput, current: @escaping @Sendable () -> Bool) -> MediaView.ReadResult? {
        let values = state.withLock { state in
            let values = (state.result, state.gate)
            state.gate = nil
            state.sidebars.append(input.sidebar.map(\.label)); state.windows.append(AXReplay.id(of: input.window))
            state.onMain.append(Thread.isMainThread)
            return values
        }
        values.1?.hold()
        if !current() { state.withLock { $0.cancelled += 1 } }
        // Deliberately return even after retirement: main must independently reject a held reply.
        return values.0
    }
    func result(_ result: MediaView.ReadResult?) { state.withLock { $0.result = result } }
}

private final class MediaTestDelays {
    private var pending: [(TimeInterval, @MainActor @Sendable () -> Void)] = []
    func enqueue(_ seconds: TimeInterval, _ body: @escaping @MainActor @Sendable () -> Void) { pending.append((seconds, body)) }
    func fire(_ seconds: TimeInterval) -> Bool {
        guard let index = pending.firstIndex(where: { $0.0 == seconds }) else { return false }
        pending.remove(at: index).1(); return true
    }
}

private final class MediaTestRig {
    let source: MediaTestSource
    let deliveries: MediaTestDeliveries
    let worker: DispatchQueue
    let view: MediaView
    let delays: MediaTestDelays
    let keys: OSAllocatedUnfairLock<Int>
    private let allowed: OSAllocatedUnfairLock<Bool>

    init(liveCollector: Bool = false, actualWindow: Bool = false,
         sidebarNavigation: MediaView.SidebarNavigation = .pressCell, bundleIdentifier: String? = nil) {
        let source = MediaTestSource(), deliveries = MediaTestDeliveries()
        let worker = DispatchQueue(label: "turnover.tests.media-work")
        let allowed = OSAllocatedUnfairLock(initialState: true)
        let delays = MediaTestDelays(), keys = OSAllocatedUnfairLock(initialState: 0)
        self.keys = keys
        self.source = source; self.deliveries = deliveries; self.worker = worker; self.allowed = allowed
        self.delays = delays
        let fakeCollector: MediaView.Collector = { source.read($0, current: $1) }
        let collector: MediaView.Collector? = liveCollector ? nil : fakeCollector
        let fixedWindow: MediaView.WindowQuery = { _ in AXReplay.element(1) }
        let windowQuery: MediaView.WindowQuery? = liveCollector || actualWindow ? nil : fixedWindow
        // All dependencies are init-local checked values; no partially initialized self crosses to the worker.
        view = MediaView(pid: AXReplay.floor, collector: collector,
                         queue: worker, sidebarNavigation: sidebarNavigation, bundleIdentifier: bundleIdentifier, windowQuery: windowQuery,
                         keys: { keys.withLock { $0 } }, deliver: { deliveries.enqueue($0) },
                         delay: { delays.enqueue($0, $1) },
                         eligible: { allowed.withLock { $0 } })
    }

    func setEligible(_ value: Bool) { allowed.withLock { $0 = value } }
    func settle() { worker.sync {}; while deliveries.one() { worker.sync {} } }
    func gate() -> MediaTestGate {
        let gate = MediaTestGate(); source.state.withLock { $0.gate = gate }; return gate
    }
    func wait(_ gate: MediaTestGate) { check(gate.entered.wait(timeout: .now() + 3) == .success, "media worker reached its held provider") }
    func load(_ name: String = "A", items: [MediaView.Item]? = nil) {
        source.result(Self.result(name, items: items)); view.refresh {}; settle()
    }
    static func result(_ name: String, items: [MediaView.Item]? = nil) -> MediaView.ReadResult {
        let item = MediaView.Item(label: name, element: AXReplay.element(50))
        return .init(built: .init(sidebar: [.init(label: name + " sidebar", element: AXReplay.element(60))],
                                  shelves: [.init(title: "Featured", items: items ?? [item])],
                                  pageTitle: name, pageID: name))
    }
}

private func mediaActionFixture() {
    AXReplay.load(.init(app: "Public media sample", bundle: "test.media", recorded: "", root: 1, application: 0, focus: nil, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(1)]),
        .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([])]),
        .init(id: 99, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("reused"), "AXDescription": .string("Other")], actions: ["AXPress"]),
        .init(id: 100, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("sample[id=A]"), "AXDescription": .string("A")], actions: ["AXPress"]),
        .init(id: 101, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("sample[id=B]"), "AXDescription": .string("B")], actions: ["AXPress"]),
    ]))
}

private func mediaPlayable(_ name: String, element: Int) -> MediaView.Item {
    var item = MediaView.Item(label: name, element: AXReplay.element(element), ident: "sample[id=\(name)]", desc: name)
    item.play = item.element
    return item
}

/// Both native windows intentionally share a title and application PID. Only the provider's actual focused
/// window attribute can distinguish them; tests change it while no replay AX query is executing.
private func mediaTwoWindowFixture(focused: Int?, main: Int? = nil, firstScrollValue: Double = 0) -> AXFixture {
    var app: [String: AXFixture.Value] = ["AXRole": .string("AXApplication")]
    if let focused { app["AXFocusedWindow"] = .element(focused) }
    if let main { app["AXMainWindow"] = .element(main) }
    return .init(app: "Public Music window sample", bundle: "test.media", recorded: "synthetic", root: 1,
                 application: 0, focus: nil, nodes: [
        .init(id: 0, attrs: app),
        .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Shared public title"), "AXChildren": .elements([10])]),
        .init(id: 2, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Shared public title"), "AXChildren": .elements([20])]),
        .init(id: 10, attrs: ["AXRole": .string("AXScrollArea"), "AXIdentifier": .string("sample.window.one"),
                            "AXChildren": .elements([100]), "AXVerticalScrollBar": .element(11)]),
        .init(id: 11, attrs: ["AXRole": .string("AXScrollBar"), "AXValue": .number(firstScrollValue)]),
        .init(id: 20, attrs: ["AXRole": .string("AXScrollArea"), "AXIdentifier": .string("sample.window.two"),
                            "AXChildren": .elements([200]), "AXVerticalScrollBar": .element(21)]),
        .init(id: 21, attrs: ["AXRole": .string("AXScrollBar"), "AXValue": .number(0)]),
        .init(id: 99, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("reused"), "AXDescription": .string("Other")], actions: ["AXPress"]),
        .init(id: 100, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("sample[id=A]"), "AXDescription": .string("A"), "AXParent": .element(10)], actions: ["AXPress"]),
        .init(id: 200, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("sample[id=B]"), "AXDescription": .string("B"), "AXParent": .element(20)], actions: ["AXPress"]),
    ])
}

private func tvSidebarFixture(page: String = "Search", body: String? = "Public Browse item", homeSelected: Bool = false,
                              focusedWindow: Int = 1) -> AXFixture {
    .init(app: "Public TV sample", bundle: "test.tv", recorded: "synthetic", root: 1, application: 0, focus: nil, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(focusedWindow)]),
        .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string(page), "AXChildren": .elements([10, 20])]),
        .init(id: 2, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string(page), "AXChildren": .elements([])]),
        .init(id: 10, attrs: ["AXRole": .string("AXOutline"), "AXDescription": .string("Sidebar"),
                            "AXRows": .elements([30, 31]), "AXChildren": .elements([30, 31]), "AXSelectedRows": .elements(homeSelected ? [30] : [31])]),
        .init(id: 30, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(10), "AXChildren": .elements([40]), "AXSelected": .bool(homeSelected)]),
        .init(id: 31, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(10), "AXChildren": .elements([41]), "AXSelected": .bool(!homeSelected)]),
        // AXReplay deliberately reports AXPress success without changing the provider's selection.
        .init(id: 40, attrs: ["AXRole": .string("AXCell"), "AXDescription": .string("Home"), "AXParent": .element(30)], actions: ["AXPress"]),
        .init(id: 41, attrs: ["AXRole": .string("AXCell"), "AXDescription": .string("Search"), "AXParent": .element(31)], actions: ["AXPress"]),
        .init(id: 20, attrs: ["AXRole": .string("AXScrollArea"), "AXIdentifier": .string("public.tv.body"), "AXChildren": .elements(body == nil ? [] : [22]), "AXVerticalScrollBar": .element(23)]),
        .init(id: 22, attrs: ["AXRole": .string("AXButton"), "AXDescription": .string(body ?? ""), "AXIdentifier": .string(body ?? ""), "AXParent": .element(20)], actions: ["AXPress"]),
        .init(id: 23, attrs: ["AXRole": .string("AXScrollBar"), "AXValue": .number(0)]),
    ])
}

private func selectTVHome(_ rig: MediaTestRig) {
    rig.view.refresh {}; rig.settle()
    rig.view.switchPane(-1) // Page -> Sidebar; native Search row was selected.
    rig.view.move(-1)
    expect(rig.view.currentItem()?.label, "Home")
}

func mediaWorkTests() {
    test("media work: serial reads snapshot the latest commit and complete before the next read") {
        let rig = MediaTestRig(); defer { rig.view.stop() }
        var order: [String] = []
        rig.source.result(MediaTestRig.result("A"))
        let gate = rig.gate(); defer { gate.release.signal() }
        rig.view.refresh { order.append(rig.view.pageTitle) }; rig.wait(gate)
        rig.view.refresh { order.append(rig.view.pageTitle) }
        expect(rig.source.state.withLock { $0.sidebars.count }, 1, "second provider has not started in parallel")
        gate.release.signal(); rig.worker.sync {}
        rig.source.result(MediaTestRig.result("B")); rig.settle()
        expect(order, ["A", "B"])
        expect(rig.source.state.withLock { $0.sidebars }, [[], ["A sidebar"]])
        check(rig.source.state.withLock { $0.onMain.allSatisfy { !$0 } }, "both collectors leave main free")
        expect(rig.view.pageTitle, "B")
    }
    test("media work: stopped provider cannot publish, announce or replay its queued key") {
        let rig = MediaTestRig(); defer { rig.view.stop() }
        rig.source.result(MediaTestRig.result("Old"))
        let gate = rig.gate(); defer { gate.release.signal() }
        var completed = 0
        rig.view.refresh { completed += 1 }; rig.wait(gate)
        rig.view.move(1)
        rig.view.stop(); rig.view.beginSession()
        rig.source.result(MediaTestRig.result("New")); rig.view.refresh { completed += 10 }
        gate.release.signal(); rig.settle()
        expect(rig.view.pageTitle, "New"); expect(completed, 10)
        expect(rig.source.state.withLock { $0.cancelled }, 1)
        expect(rig.source.state.withLock { $0.sidebars.count }, 2, "retired initial-key build was discarded")
    }
    test("media work: actual foreground or reader rejection prevents a held main delivery") {
        let rig = MediaTestRig(); defer { rig.view.stop() }
        rig.source.result(MediaTestRig.result("Old"))
        var completed = false
        rig.view.refresh { completed = true }; rig.worker.sync {}
        rig.setEligible(false); rig.settle()
        expect(rig.view.pageTitle, ""); check(!completed, "a late completion cannot reset the pane")
    }
    test("media work: a retired failure cannot finish or clear a newer read") {
        let rig = MediaTestRig(); defer { rig.view.stop() }
        rig.source.result(nil)
        var old = 0, new = 0
        rig.view.refresh { old += 1 }; rig.worker.sync {}
        rig.view.beginSession()
        rig.source.result(MediaTestRig.result("New"))
        let gate = rig.gate(); defer { gate.release.signal() }
        rig.view.refresh { new += 1 }; rig.wait(gate)
        check(rig.deliveries.one(), "old failure was held for delivery")
        expect(old, 0); expect(new, 0); expect(rig.view.pageTitle, "")
        gate.release.signal(); rig.settle()
        expect(new, 1); expect(rig.view.pageTitle, "New")
    }
    test("media work: a search retires earlier refreshes and its delayed page read retires on focus loss") {
        let rig = MediaTestRig(); defer { rig.view.stop() }
        rig.load()
        rig.source.result(MediaTestRig.result("Stale"))
        var old = false
        rig.view.refresh { old = true }; rig.worker.sync {}
        rig.view.afterSearch()
        rig.source.result(MediaTestRig.result("Results"))
        check(rig.delays.fire(0.35), "actual page polling delay was held")
        rig.settle()
        check(!old, "the earlier arrival/refresh callback cannot reset the page")
        expect(rig.view.pageTitle, "Results")
        rig.view.afterSearch(); rig.view.stop()
        let reads = rig.source.state.withLock { $0.sidebars.count }
        check(rig.delays.fire(0.35), "retired delayed poll still reached its guarded callback")
        rig.settle()
        expect(rig.source.state.withLock { $0.sidebars.count }, reads, "no provider work starts after focus loss")
    }
    test("media work: resolved activation keeps the captured item and runs before queued movement") {
        mediaActionFixture(); defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        let stale = mediaPlayable("A", element: 99), fresh = mediaPlayable("A", element: 100), other = mediaPlayable("B", element: 101)
        rig.load(items: [stale, other])
        var result = MediaTestRig.result("A", items: [fresh, other]); result.found = fresh
        rig.source.result(result)
        let gate = rig.gate(); defer { gate.release.signal() }
        rig.view.activate(); rig.wait(gate); rig.view.move(1)
        expect(rig.view.currentItem()?.label, "A", "later key waits for the initiating action")
        gate.release.signal(); rig.settle()
        expect(AXReplay.actions.map(\.id), [100], "only the fresh captured app is played")
        expect(rig.view.currentItem()?.label, "B", "queued movement follows the activation")
    }
    test("media work: focus loss during stale-item resolution prevents the provider action") {
        mediaActionFixture(); defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        let stale = mediaPlayable("A", element: 99), fresh = mediaPlayable("A", element: 100)
        rig.load(items: [stale])
        var result = MediaTestRig.result("A", items: [fresh]); result.found = fresh
        rig.source.result(result)
        let gate = rig.gate(); defer { gate.release.signal() }
        rig.view.activate(); rig.wait(gate); rig.view.stop()
        gate.release.signal(); rig.settle()
        check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "no stale scroll, playback or focus action")
        expect(rig.source.state.withLock { $0.cancelled }, 1)
    }
    test("media work: a playback confirmation cannot announce after its media session ends") {
        mediaActionFixture(); defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        rig.load(items: [mediaPlayable("A", element: 100)])
        let oldSink = Speech.sink
        var spoken: [String] = []
        Speech.sink = { spoken.append($0) }; defer { Speech.sink = oldSink }
        rig.view.activate()
        check(!AXReplay.actions.isEmpty, "the original requested playback happened")
        let before = spoken
        rig.view.stop()
        check(rig.delays.fire(1.5), "the confirmation timer was pending")
        expect(spoken, before, "no late not-playing warning after leaving the reader/app")
    }
    test("media work: a provider cannot substitute another item when resolving activation") {
        mediaActionFixture(); defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        rig.load(items: [mediaPlayable("A", element: 99)])
        let other = mediaPlayable("B", element: 101)
        var result = MediaTestRig.result("A", items: [other]); result.found = other
        rig.source.result(result); rig.view.activate(); rig.settle()
        check(AXReplay.actions.isEmpty, "wrong identity was refused instead of pressing the old index")
    }
    test("media work: held refresh keeps the selected stable ID when identical titles reorder") {
        mediaActionFixture(); defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        var first = mediaPlayable("A", element: 100), second = mediaPlayable("B", element: 101)
        first.label = "Shared title"; second.label = "Shared title"
        rig.load(items: [first, second])
        expect(rig.view.currentItem()?.ident, first.ident)
        rig.source.result(MediaTestRig.result("Refreshed", items: [second, first]))
        let gate = rig.gate(); defer { gate.release.signal() }
        rig.view.refresh {}; rig.wait(gate)
        expect(rig.view.currentItem()?.ident, first.ident, "pending read cannot alter the committed selection")
        gate.release.signal(); rig.settle()
        expect(rig.view.shelves.flatMap(\.items).map(\.ident), [second.ident, first.ident], "fixture really changed item order")
        expect(rig.view.currentItem()?.ident, first.ident, "the logical item is retained rather than the first matching title")
        rig.view.activate()
        expect(AXReplay.actions.map(\.id), [100], "activation targets the originally selected episode")
    }
    test("media work: ambiguous duplicate keys refuse cursor relocation and preserve its position") {
        let identifier = "sample[id=duplicate]"
        AXReplay.load(.init(app: "Public media sample", bundle: "test.media", recorded: "", root: 1, application: 0, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(1)]),
            .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([])]),
            .init(id: 100, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string(identifier), "AXDescription": .string("Duplicate")], actions: ["AXPress"]),
            .init(id: 101, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string(identifier), "AXDescription": .string("Duplicate")], actions: ["AXPress"]),
        ]))
        defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        let first = MediaView.Item(label: "Duplicate", element: AXReplay.element(100), ident: identifier, desc: "Duplicate")
        let second = MediaView.Item(label: "Duplicate", element: AXReplay.element(101), ident: identifier, desc: "Duplicate")
        rig.load(items: [first, second]); rig.view.move(1)
        expect(AXReplay.id(of: rig.view.currentItem()?.element), 101)
        rig.source.result(MediaTestRig.result("Refreshed", items: [first, second]))
        rig.view.refresh {}; rig.settle()
        expect(AXReplay.id(of: rig.view.currentItem()?.element), 101, "ambiguous identity cannot select the first duplicate")
        check(AXReplay.actions.isEmpty, "selection retention alone performs no provider action")
    }
    test("media work: the real collector publishes a recorded page without changing the app") {
        AXReplay.load(.init(app: "Public Music sample", bundle: "test.media", recorded: "", root: 1, application: 0, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(1)]),
            .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXTitle": .string("Public page"), "AXChildren": .elements([2])]),
            .init(id: 2, attrs: ["AXRole": .string("AXScrollArea"), "AXIdentifier": .string("sample.page"), "AXChildren": .elements([3, 4]), "AXVerticalScrollBar": .element(5)]),
            .init(id: 3, attrs: ["AXRole": .string("AXHeading"), "AXTitle": .string("Featured")]),
            .init(id: 4, attrs: ["AXRole": .string("AXButton"), "AXDescription": .string("Public episode"), "AXIdentifier": .string("sample[id=1]"), "AXParent": .element(2)], actions: ["AXPress"]),
            .init(id: 5, attrs: ["AXRole": .string("AXScrollBar"), "AXValue": .number(0)]),
        ]))
        let rig = MediaTestRig(liveCollector: true)
        defer { rig.view.stop(); rig.worker.sync {}; AXReplay.unload() }
        rig.view.refresh {}; rig.settle()
        expect(rig.view.pageTitle, "Public page")
        expect(rig.view.shelves.flatMap(\.items).map(\.label), ["Public episode"])
        check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "initial reading did not scroll, play, buy or change focus")
    }
    test("media work: a real same-PID focused-window change rejects held refresh and clears the old model") {
        AXReplay.load(mediaTwoWindowFixture(focused: 1)); defer { AXReplay.unload() }
        let rig = MediaTestRig(actualWindow: true); defer { rig.view.stop(); rig.worker.sync {} }
        rig.load("First", items: [mediaPlayable("A", element: 100)])
        rig.source.result(MediaTestRig.result("Stale first"))
        var applied = false
        rig.view.refresh { applied = true }; rig.worker.sync {} // AX is idle; only main delivery is held.
        AXReplay.load(mediaTwoWindowFixture(focused: 2))
        rig.settle()
        check(!applied, "old-window completion cannot run despite the same PID and title")
        expect(rig.view.pageTitle, "")
        check(rig.view.shelves.isEmpty && rig.view.sidebar.isEmpty && rig.view.player.isEmpty, "all old-window model regions are retired")
        rig.source.result(MediaTestRig.result("Second", items: [mediaPlayable("B", element: 200)]))
        rig.view.move(0); rig.settle()
        expect(rig.view.pageTitle, "Second", "the next key builds the current native window")
        expect(rig.source.state.withLock { $0.windows }, [1, 1, 2])
        expect(rig.source.state.withLock { $0.sidebars.last ?? ["missing"] }, [], "new window cannot inherit the old sidebar cache")
        check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "refresh and cursor movement performed no stale UI action")
    }
    test("media work: a real same-PID window change rejects a held stale-item activation") {
        AXReplay.load(mediaTwoWindowFixture(focused: 1)); defer { AXReplay.unload() }
        let rig = MediaTestRig(actualWindow: true); defer { rig.view.stop(); rig.worker.sync {} }
        rig.load("First", items: [mediaPlayable("A", element: 99)])
        let fresh = mediaPlayable("A", element: 100)
        var found = MediaTestRig.result("First", items: [fresh]); found.found = fresh
        rig.source.result(found)
        let gate = rig.gate(); defer { gate.release.signal() }
        rig.view.activate(); rig.wait(gate)
        // The fake collector is held without AX reads, so only the actual window-query seam sees this change.
        AXReplay.load(mediaTwoWindowFixture(focused: 2))
        gate.release.signal(); rig.settle()
        check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "late resolution cannot play, scroll or focus the old native window")
        expect(rig.view.pageTitle, "")
    }
    test("media work: committed-model activation rebuilds the actual equal-title window before pressing") {
        AXReplay.load(mediaTwoWindowFixture(focused: 1)); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true); defer { rig.view.stop(); rig.worker.sync {} }
        rig.view.refresh {}; rig.settle()
        expect(rig.view.currentItem()?.label, "A", "real collector initially read window one")
        AXReplay.load(mediaTwoWindowFixture(focused: 2))
        rig.view.activate(); rig.settle()
        expect(rig.view.currentItem()?.label, "B", "real collector rebuilt only window two")
        expect(AXReplay.actions.map(\.id), [200], "the old committed item's button was never pressed")
    }
    test("media work: real worker refuses captured-window scrolling after an actual window switch") {
        AXReplay.load(mediaTwoWindowFixture(focused: 1, firstScrollValue: 0.8)); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true); defer { rig.view.stop(); rig.worker.sync {} }
        let gate = MediaTestGate(); defer { gate.release.signal() }
        rig.worker.async { gate.hold() }; rig.wait(gate)
        rig.view.refresh {} // Main snapshots window one; its collector has not started yet.
        AXReplay.load(mediaTwoWindowFixture(focused: 2, firstScrollValue: 0.8))
        gate.release.signal(); rig.settle()
        check(AXReplay.sets.isEmpty && AXReplay.actions.isEmpty, "window one's off-top scroller was not touched by the real collector")
        expect(rig.view.pageTitle, "", "a mismatched captured window cannot publish another window's content")
    }
    test("media work: missing focused window does not fall back to an unrelated main window") {
        AXReplay.load(mediaTwoWindowFixture(focused: 1)); defer { AXReplay.unload() }
        let rig = MediaTestRig(actualWindow: true); defer { rig.view.stop(); rig.worker.sync {} }
        rig.load("First", items: [mediaPlayable("A", element: 100)])
        let reads = rig.source.state.withLock { $0.windows.count }
        AXReplay.load(mediaTwoWindowFixture(focused: nil, main: 2))
        rig.view.activate(); rig.settle()
        expect(rig.source.state.withLock { $0.windows.count }, reads, "no collector is admitted without confirmed actual focus")
        check(rig.view.shelves.isEmpty && rig.view.pageTitle.isEmpty, "unconfirmed focus invalidates the old model")
        check(AXReplay.actions.isEmpty && AXReplay.sets.isEmpty, "neither old nor main-window controls were driven")
    }
    test("TV sidebar: actual Enter selects and verifies the row instead of pressing its ineffective cell") {
        AXReplay.load(tvSidebarFixture()); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
        defer { rig.view.stop(); rig.worker.sync {} }
        selectTVHome(rig)
        rig.view.activate(); rig.settle()
        expect(AXReplay.sets.map(\.attribute), [kAXSelectedRowsAttribute])
        expect(AXReplay.sets.first?.value, .elements([30]), "only the captured Home row was requested")
        check(AXReplay.actions.isEmpty, "no false-success cell press or playback")
        expect(rig.view.pageTitle, "Search", "selection alone did not invent page content")
        // Advance only after the actual replayed write/verification, as a controlled provider response.
        AXReplay.load(tvSidebarFixture(page: "Home", body: "Public Home item", homeSelected: true))
        check(rig.delays.fire(0.35), "existing page-change wait was scheduled after verification")
        rig.settle()
        expect(rig.view.pageTitle, "Home")
        expect(rig.view.shelves.flatMap(\.items).map(\.label), ["Public Home item"])
    }
    test("TV sidebar: unchanged or empty body cannot become Home merely from its sidebar-derived title") {
        for body: String? in ["Public Browse item", nil] {
            AXReplay.load(tvSidebarFixture())
            let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
            selectTVHome(rig); rig.view.activate(); rig.settle()
            let savedSink = Speech.sink
            var said: [String] = []; Speech.sink = { said.append($0) }
            AXReplay.load(tvSidebarFixture(page: "Home", body: body, homeSelected: true))
            for _ in 0...8 { check(rig.delays.fire(0.35), "the existing finite page poll remains pending"); rig.settle() }
            expect(rig.view.pageTitle, "Search", "old body was not relabeled as a confirmed Home page")
            expect(said, ["could not open that sidebar item"])
            Speech.sink = savedSink; rig.view.stop(); rig.worker.sync {}; AXReplay.unload()
        }
    }
    test("TV sidebar: verified already-open selection is idempotent without a false page timeout") {
        AXReplay.load(tvSidebarFixture(page: "Home", body: "Public Home item", homeSelected: true)); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
        defer { rig.view.stop(); rig.worker.sync {} }
        rig.view.refresh {}; rig.settle(); rig.view.switchPane(-1)
        expect(rig.view.currentItem()?.label, "Home")
        let savedSink = Speech.sink; var said: [String] = []; Speech.sink = { said.append($0) }
        defer { Speech.sink = savedSink }
        rig.view.activate(); rig.settle()
        check(AXReplay.sets.isEmpty && AXReplay.actions.isEmpty, "verified current page needs no new selection or press")
        check(!rig.delays.fire(0.35), "unchanged open content does not enter a false-failure poll")
        expect(said, [])
    }
    test("TV sidebar: ordinary refresh cannot bypass pending body confirmation with a changed title") {
        AXReplay.load(tvSidebarFixture()); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
        defer { rig.view.stop(); rig.worker.sync {} }
        selectTVHome(rig); rig.view.activate(); rig.settle()
        AXReplay.load(tvSidebarFixture(page: "Home", homeSelected: true))
        rig.view.refresh {}; rig.settle()
        expect(rig.view.pageTitle, "Search", "generic refresh cannot publish Home with old Search items")
        AXReplay.load(tvSidebarFixture(page: "Home", body: nil, homeSelected: true))
        rig.view.refresh {}; rig.settle()
        expect(rig.view.pageTitle, "Search", "an empty loader is not confirmed body content")
        AXReplay.load(tvSidebarFixture(page: "Home", body: "Public Home item", homeSelected: true))
        rig.view.refresh {}; rig.settle()
        expect(rig.view.pageTitle, "Home", "actual changed body clears the publication guard")
        expect(rig.view.shelves.flatMap(\.items).map(\.label), ["Public Home item"])
    }
    test("TV sidebar: later queued keys retain their pane after asynchronous selection and page delivery") {
        AXReplay.load(tvSidebarFixture()); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
        defer { rig.view.stop(); rig.worker.sync {} }
        selectTVHome(rig); rig.view.activate(); rig.worker.sync {}
        rig.keys.withLock { $0 += 2 }
        rig.view.switchPane(1); rig.view.switchPane(1)
        rig.settle()
        expect(rig.view.pane, .sidebar, "the later two Tab commands already own the pane")
        let savedSink = Speech.sink; var said: [String] = []; Speech.sink = { said.append($0) }
        defer { Speech.sink = savedSink }
        AXReplay.load(tvSidebarFixture(page: "Home", body: "Public Home item", homeSelected: true))
        check(rig.delays.fire(0.35), "held page result is delivered after newer input")
        rig.settle()
        expect(rig.view.pageTitle, "Home", "current content can still refresh")
        expect(rig.view.pane, .sidebar, "late selection did not reset the newer cursor")
        expect(said, [], "no late page announcement over newer keys")
    }
    test("TV sidebar: complete selected-row membership refuses wrong multiple and malformed selections") {
        for selection: AXFixture.Value in [.elements([31]), .elements([30, 31]), .strings(["not an element"])] {
            var fixture = tvSidebarFixture(); fixture.nodes[3].attrs[kAXSelectedRowsAttribute] = selection
            AXReplay.load(fixture)
            let worker = DispatchQueue(label: "turnover.tests.tv-membership"), confirmed = OSAllocatedUnfairLock(initialState: true)
            worker.sync {
                let outline = AXReplay.element(10)
                _ = AXUIElementSetMessagingTimeout(outline, 0.05)
                let value = MediaSidebarSelection.membership(row: AXReplay.element(30), outline: outline, current: { true }, windowCurrent: { true })
                confirmed.withLock { $0 = value }
            }
            check(!confirmed.withLock { $0 }, "a partial or wrong row never confirms navigation")
            check(AXReplay.sets.isEmpty && AXReplay.actions.isEmpty, "membership check is read-only")
            AXReplay.unload()
        }
    }
    test("TV sidebar: reparented or reused captured rows fail before selecting anything") {
        for changedParent in [false, true] {
            AXReplay.load(tvSidebarFixture())
            let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
            selectTVHome(rig)
            var fixture = tvSidebarFixture()
            if changedParent { fixture.nodes[4].attrs[kAXParentAttribute] = .element(20) }
            else { fixture.nodes[6].attrs[kAXDescriptionAttribute] = .string("Other public item") }
            AXReplay.load(fixture)
            let savedSink = Speech.sink; var said: [String] = []; Speech.sink = { said.append($0) }
            rig.view.activate(); rig.settle()
            check(AXReplay.sets.isEmpty && AXReplay.actions.isEmpty, "old row/cell identity caused no UI mutation")
            expect(said, ["could not select that sidebar item"])
            Speech.sink = savedSink; rig.view.stop(); rig.worker.sync {}; AXReplay.unload()
        }
    }
    test("TV sidebar: Return on an item TV won't open, such as a heading, says so plainly and selects nothing") {
        // Home's cell without AXPress, as TV's Library and Channels have it (8 Nov 2026).
        var fixture = tvSidebarFixture()
        fixture.nodes[6].actions = []
        AXReplay.load(fixture)
        defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
        defer { rig.view.stop(); rig.worker.sync {} }
        selectTVHome(rig)
        let savedSink = Speech.sink
        var said: [String] = []
        Speech.sink = { said.append($0) }
        defer { Speech.sink = savedSink }
        rig.view.activate(); rig.settle()
        expect(said, ["Home can't be opened"], "said plainly, not as a failure to select")
        check(AXReplay.sets.isEmpty && AXReplay.actions.isEmpty, "nothing selected or pressed")
    }
    test("TV sidebar: an actual window switch retires queued row selection before its worker write") {
        AXReplay.load(tvSidebarFixture()); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true, sidebarNavigation: .selectRow)
        defer { rig.view.stop(); rig.worker.sync {} }
        selectTVHome(rig)
        let gate = MediaTestGate(); defer { gate.release.signal() }
        rig.worker.async { gate.hold() }; rig.wait(gate)
        rig.view.activate()
        AXReplay.load(tvSidebarFixture(focusedWindow: 2))
        gate.release.signal(); rig.settle()
        check(AXReplay.sets.isEmpty && AXReplay.actions.isEmpty, "no selection reached the old native window")
        expect(rig.view.pageTitle, "")
    }
    test("media sidebar: default Music and Podcasts strategy retains the cell press") {
        AXReplay.load(tvSidebarFixture()); defer { AXReplay.unload() }
        let rig = MediaTestRig(liveCollector: true)
        defer { rig.view.stop(); rig.worker.sync {} }
        selectTVHome(rig); rig.view.activate(); rig.settle()
        expect(AXReplay.actions.map(\.id), [40], "default media path still presses the existing cell")
        check(AXReplay.sets.isEmpty, "TV row strategy was not applied to default media")
    }
    func withMediaAnnouncements(bundle: String = "com.apple.TV", _ body: (MediaView, () -> [String]) -> Void) {
        let savedConfig = config, savedSink = Speech.sink
        config.presentation.speakHints = false
        var said: [String] = []; Speech.sink = { said.append($0) }
        let rig = MediaTestRig(bundleIdentifier: bundle)
        defer { rig.view.stop(); rig.worker.sync {}; config = savedConfig; Speech.sink = savedSink }
        let first = MediaView.Item(label: "Public episode A", element: AXReplay.element(100))
        let second = MediaView.Item(label: "Public episode B", element: AXReplay.element(101))
        var home = MediaView.Item(label: "Home", element: AXReplay.element(30)); home.selected = true
        var library = MediaView.Item(label: "Library", element: AXReplay.element(31)); library.isHeader = true
        rig.source.result(.init(built: .init(sidebar: [home, library], shelves: [.init(title: "Featured", items: [first, second])],
                                            player: [.init(label: "Play", element: AXReplay.element(50))], pageTitle: "Public page",
                                            pageID: "public", toolbar: [.init(label: "Back", element: AXReplay.element(60))])))
        rig.view.refresh {}; rig.settle()
        body(rig.view, { said })
    }
    test("media jump: a shelf heading and a window spot hand the arrows to the destination pane") {
        AXReplay.load(.init(app: "Public media sample", bundle: "test.media", recorded: "", root: 1, application: 0, focus: nil, nodes: [
            .init(id: 1, attrs: ["AXRole": .string("AXWindow")]),
            .init(id: 2, attrs: ["AXRole": .string("AXScrollArea"), "AXParent": .element(1), "AXWindow": .element(1)]),
            .init(id: 3, attrs: ["AXRole": .string("AXHeading"), "AXParent": .element(2), "AXWindow": .element(1)]),
            .init(id: 30, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(1), "AXWindow": .element(1)]),
            .init(id: 31, attrs: ["AXRole": .string("AXRow"), "AXParent": .element(1), "AXWindow": .element(1)]),
            .init(id: 100, attrs: ["AXRole": .string("AXButton"), "AXParent": .element(2), "AXWindow": .element(1)]),
            .init(id: 101, attrs: ["AXRole": .string("AXButton"), "AXParent": .element(2), "AXWindow": .element(1)]),
            .init(id: 102, attrs: ["AXRole": .string("AXButton"), "AXParent": .element(2), "AXWindow": .element(1)]),
            .init(id: 103, attrs: ["AXRole": .string("AXHeading"), "AXWindow": .element(90)]),
        ]))
        defer { AXReplay.unload() }
        let rig = MediaTestRig()
        let savedSink = Speech.sink
        Speech.sink = { _ in }
        defer { rig.view.stop(); rig.worker.sync {}; Speech.sink = savedSink }
        let first = MediaView.Item(label: "Earlier shelf item", element: AXReplay.element(102))
        let a = MediaView.Item(label: "First recent item", element: AXReplay.element(100))
        let b = MediaView.Item(label: "Second recent item", element: AXReplay.element(101))
        var recent = MediaView.Shelf(title: "Recently Searched", items: [a, b])
        recent.heading = AXReplay.element(3)
        rig.source.result(.init(built: .init(sidebar: [
            .init(label: "Search", element: AXReplay.element(30)),
            .init(label: "Library", element: AXReplay.element(31)),
        ], shelves: [
            .init(title: "Earlier", items: [first]),
            recent,
        ], pageTitle: "Search")))
        rig.view.refresh {}; rig.settle()
        rig.view.pane = .sidebar

        let region = AXReplay.element(2)
        let landing = rig.view.adopt(AXReplay.element(3), within: region)
        check(landing?.isSame(AXReplay.element(3)) == true, "the cursor still announces the destination heading")
        rig.view.move(1)
        expect(rig.view.currentItem()?.label, a.label, "Down reads the first item after the heading")
        rig.view.move(1)
        expect(rig.view.currentItem()?.label, b.label, "another Down continues in the destination shelf")
        // VO-J starts from here, not from the review cursor left on the heading (TV, 8 Nov 2026).
        expect(AXReplay.id(of: rig.view.readingPosition()?.element), 101, "the reader says where it is reading: the second item")
        check(rig.view.adopt(AXReplay.element(103), within: nil) == nil, "a heading from another window cannot move this reader")
        expect(rig.view.currentItem()?.label, b.label)

        check(rig.view.adopt(AXReplay.element(30), within: nil)?.isSame(AXReplay.element(30)) == true, "the selected row becomes the sidebar landing")
        rig.view.move(1)
        expect(rig.view.currentItem()?.label, "Library", "Down after jumping back stays in the sidebar")
        expect(AXReplay.id(of: rig.view.readingPosition()?.element), 31, "and the reading is the sidebar's Library row")
        let before = rig.view.readingPosition()?.movedAt ?? .distantPast
        rig.view.move(-1)
        check((rig.view.readingPosition()?.movedAt ?? .distantPast) > before, "each move is noted, for VO-J to tell who moved last")
        check(rig.view.adopt(region, within: region)?.isSame(first.element) == true, "a spot can name the whole page")
        rig.view.move(1)
        expect(rig.view.currentItem()?.label, a.label, "Down after the window spot advances through its page")
    }

    test("media context menu: prefers the live reading item and falls back when it is missing or recycled") {
        mediaActionFixture(); defer { AXReplay.unload() }
        let rig = MediaTestRig(); defer { rig.view.stop(); rig.worker.sync {} }
        let review = AXReplay.element(101), focus = AXReplay.element(1)
        let missing = GlobalCommands.contextMenuTarget(mediaItem: rig.view.readingPosition(checkingIdentity: true)?.element,
                                                       fallback: review)
        expect(AXReplay.id(of: missing.element), 101, "with no reading item, keep the review element")
        check(!missing.fromMediaReader, "the review element is a fallback")

        rig.load(items: [mediaPlayable("A", element: 100)])
        let live = GlobalCommands.contextMenuTarget(mediaItem: rig.view.readingPosition(checkingIdentity: true)?.element,
                                                    fallback: review)
        expect(AXReplay.id(of: live.element), 100, "the live reading item wins over review")
        check(live.fromMediaReader, "the chosen element is from the media reader")

        rig.load(items: [mediaPlayable("A", element: 99)])
        let recycled = GlobalCommands.contextMenuTarget(mediaItem: rig.view.readingPosition(checkingIdentity: true)?.element,
                                                        fallback: review)
        expect(AXReplay.id(of: recycled.element), 101, "an element with a role but a different identity cannot win")
        check(!recycled.fromMediaReader, "a recycled element uses the fallback")

        rig.load(items: [mediaPlayable("A", element: 102)])
        let gone = GlobalCommands.contextMenuTarget(mediaItem: rig.view.readingPosition(checkingIdentity: true)?.element,
                                                    fallback: focus)
        expect(AXReplay.id(of: gone.element), 1, "when the reading element has gone and there is no review, use focus")
        check(!gone.fromMediaReader, "the focus element is a fallback")
    }

    test("media announcements: global position off applies to page sidebar player and toolbar") {
        withMediaAnnouncements { view, said in
            config.presentation.verbosity = Config.Verbosity()
            config.presentation.verbosity.set("position", said: false)
            config.presentation.verbosityByApp = [:]
            for pane in [MediaView.Pane.page, .sidebar, .player, .toolbar] {
                view.pane = pane; view.switchPane(0)
                check(said().last?.contains(" of ") == false, "position is absent from the actual \(pane) announcement")
            }
            view.pane = .page; view.switchPane(0)
            expect(said().last, "Featured, 2 items, Public episode A", "shelf context and item name remain")
            view.pane = .sidebar; view.switchPane(0)
            expect(said().last, "Home, selected", "selection state remains")
            view.move(1)
            expect(said().last, "Library, heading", "header role remains")
        }
    }
    test("media announcements: global position on retains correct item and shelf positions") {
        withMediaAnnouncements { view, said in
            config.presentation.verbosity = Config.Verbosity(); config.presentation.verbosityByApp = [:]
            view.pane = .page; view.switchPane(0)
            expect(said().last, "Featured, 2 items, Public episode A, 1 of 2")
            view.move(1)
            expect(said().last, "Public episode B, 2 of 2")
            view.pane = .sidebar; view.switchPane(0)
            expect(said().last, "Home, selected, 1 of 2")
            for pane in [MediaView.Pane.player, .toolbar] {
                view.pane = pane; view.switchPane(0)
                check(said().last?.hasSuffix("1 of 1") == true, "enabled position is retained in \(pane)")
            }
        }
    }
    test("media announcements: effective per-app position override wins in both directions") {
        for appSaysPosition in [false, true] {
            withMediaAnnouncements(bundle: "com.apple.TV") { view, said in
                var everywhere = Config.Verbosity(), app = Config.Verbosity()
                everywhere.set("position", said: !appSaysPosition); app.set("position", said: appSaysPosition)
                config.presentation.verbosity = everywhere; config.presentation.verbosityByApp = ["com.apple.TV": app]
                view.pane = .sidebar; view.switchPane(0)
                expect(said().last?.contains("1 of 2"), appSaysPosition, "TV's app-specific item details override the global policy")
            }
            withMediaAnnouncements(bundle: "com.apple.Music") { view, said in
                var everywhere = Config.Verbosity(), tv = Config.Verbosity()
                everywhere.set("position", said: !appSaysPosition); tv.set("position", said: appSaysPosition)
                config.presentation.verbosity = everywhere; config.presentation.verbosityByApp = ["com.apple.TV": tv]
                view.pane = .sidebar; view.switchPane(0)
                expect(said().last?.contains("1 of 2"), !appSaysPosition, "another app keeps the global policy")
            }
        }
    }
    test("media announcements: configured item-detail order and explicit state role switches are honored") {
        withMediaAnnouncements { view, said in
            config.presentation.verbosity = Config.Verbosity(order: ["position", "state", "role", "name"], off: [])
            config.presentation.verbosityByApp = [:]
            view.pane = .page; view.switchPane(0)
            expect(said().last, "Featured, 2 items, 1 of 2, Public episode A", "shelf context precedes reordered item pieces")
            view.pane = .sidebar; view.switchPane(0)
            expect(said().last, "1 of 2, selected, Home")
            view.move(1)
            expect(said().last, "2 of 2, heading, Library")
            config.presentation.verbosity.set("role", said: false)
            view.move(0)
            expect(said().last, "2 of 2, Library", "heading is omitted only when its role setting requests that")
            config.presentation.verbosity.set("state", said: false)
            view.move(-1)
            expect(said().last, "1 of 2, Home", "selection state is omitted only when its state setting requests that")
        }
    }
    test("media work: an expired request releases the lane without calling its provider") {
        let worker = DispatchQueue(label: "turnover.tests.media-deadline"), delivery = MediaTestDeliveries()
        let called = OSAllocatedUnfairLock(initialState: false)
        let owner = MediaWorkOwner<Int>(queue: worker, deliver: { delivery.enqueue($0) }, eligible: { true })
        defer { owner.stop() }
        var completed = false, next = false
        owner.enqueue {
            owner.perform(duration: 0, { _ in called.withLock { $0 = true }; return 1 }) { result in
                check(result == nil, "expired work is incomplete"); completed = true
                owner.enqueue { next = true }
            }
        }
        worker.sync {}; while delivery.one() { worker.sync {} }
        check(!called.withLock { $0 }, "no query begins after the deadline")
        check(completed && next && !owner.isWorking, "failure completion and the next command finish in order")
    }
}
