// SPDX-License-Identifier: GPL-3.0-or-later
// Apple's media apps (Music, Podcasts, TV) as three flat areas, with no groups to enter or leave:
// the sidebar, the page (shelves of items, read as one list), and the player.
//
// Measured 2 Oct 2026 (macOS 27):
// - Music and Podcasts share one framework: shelf headings carry identifiers with "shelf.header",
//   items "shelfItem" (their parts "shelfItemSubComponent"), and the player is a group whose
//   identifier holds "miniPlayer.contentView" (transport buttons, a "metadataRegion").
// - Music's and TV's sidebars are AXOutlines described "Sidebar"; Podcasts' sidebar is pressable
//   AXStaticTexts (and AXHeadings for its groups) with identifiers "podcasts.tabBar.…".
// - Music's shelves: an AXHeading, then a grid of AXButtons, each described. Podcasts': a header group
//   (its AXButton is the title and "see all"), then item groups whose parts are artwork (value: the
//   show), a description and a "Play, Remaining Time: …" button. TV's: AXList/AXSectionList described
//   with the shelf's title; items load as the view scrolls.
// - Library views (Music's Songs) are AXTables: each row is an item.
//
// Keys, while focus is not in a text field (MediaKeys in the app module): Tab and Shift+Tab move
// between the areas; Up and Down move through the area's items (the shelf is named when crossing
// into it); Left and Right jump between shelves; Home and End; Enter opens; Space plays the item or
// pauses; Escape goes back; a letter jumps to the next item starting with it.
import Foundation
import ApplicationServices
import AppKit
import TurnOverAX

public final class MediaView {
    /// A shelf with no name of its own, until the page's title is known (and replaced by it).
    nonisolated static var untitledShelf: String { Role.list.displayString.capitalized }
    nonisolated public struct Item: Sendable {
        public var label: String
        public var element: AXUIElement
        public var press: AXUIElement?
        public var play: AXUIElement?
        /// How to play it: a Play button's press, or Podcasts' own action on the episode ("Name:Play, Remaining Time:
        /// 15 minutes…", an AXCustomAction: its Home page episodes have no Play button, 7 Oct 2026).
        public var playAction = kAXPressAction as String
        public var isHeader = false
        public var selected = false
        public var tableRow = false
        /// What identifies the item again after the page has scrolled and its element gone or been reused: its
        /// identifier (Music's carry the item's id, "Music.shelfItem.HorizontalLockup[id=ra.68…,parentId=…]") and
        /// description, and where the page's scroll bar was when it was read.
        public var ident = ""
        public var desc = ""
        public var scrollValue: Double?
        /// The exact sidebar outline captured with its row; selecting it needs no main-thread ancestor walk.
        package var sidebarOutline: AXUIElement?
        /// Music's and TV's identifiers name the item ("…[id=ra.68…", "….id=\"umc.cmc.31qa8j…\""); others are
        /// shared by a shelf's items, so the words are added.
        var key: String { ident.contains("id=") ? ident : ident + "|" + label }
    }
    nonisolated public struct Shelf: Sendable {
        public var title: String; public var items: [Item]
        /// Where the shelf begins on the screen when read, then (in `build`) on the whole page: shelves read at
        /// different scroll positions are put in order by it.
        var top: CGFloat?
        package var heading: AXUIElement?
    }

    /// The toolbar: its buttons (More, Share; not Back, which Escape is), as Podcasts keeps Unfollow and Report in More.
    public enum Pane: Int { case sidebar, page, player, toolbar }

    nonisolated package enum SidebarNavigation: Sendable, Equatable { case pressCell, selectRow }
    nonisolated package enum ShelfLoading: Sendable, Equatable { case standard, tvEarly }

    public let pid: pid_t
    private let sidebarNavigation: SidebarNavigation
    private let bundleIdentifier: String?
    private let shelfLoading: ShelfLoading
    private let work: MediaWorkOwner<ReadResult>
    nonisolated private let collector: Collector
    nonisolated private let windowQuery: WindowQuery
    nonisolated private let keyCount: @Sendable () -> Int
    private let delay: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void

    public convenience init(pid: pid_t) {
        self.init(pid: pid, eligible: { Core.active && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid })
    }

    package convenience init(pid: pid_t, sidebarNavigation: SidebarNavigation, bundleIdentifier: String? = nil,
                             shelfLoading: ShelfLoading = .standard) {
        self.init(pid: pid, sidebarNavigation: sidebarNavigation, bundleIdentifier: bundleIdentifier, shelfLoading: shelfLoading,
                  eligible: { Core.active && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid })
    }

    package init(pid: pid_t, collector: Collector? = nil, queue: DispatchQueue? = nil,
                 sidebarNavigation: SidebarNavigation = .pressCell, bundleIdentifier: String? = nil,
                 shelfLoading: ShelfLoading = .standard,
                 windowQuery: WindowQuery? = nil, keys: @escaping @Sendable () -> Int = { ScriptHandler.keysArrivedCount },
                 deliver: @escaping @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { onMain($0) },
                 delay: @escaping @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void = { onMain(after: $0, $1) },
                 eligible: @escaping @MainActor () -> Bool) {
        self.pid = pid; self.collector = collector ?? Self.collect
        self.sidebarNavigation = sidebarNavigation
        self.bundleIdentifier = bundleIdentifier ?? Speech.bundleIdentifier(of: pid)
        self.shelfLoading = shelfLoading
        self.windowQuery = windowQuery ?? Self.focusedWindow
        self.keyCount = keys
        self.delay = delay
        work = MediaWorkOwner(queue: queue, deliver: deliver, eligible: eligible)
    }

    // The model, rebuilt when stale.
    public private(set) var sidebar: [Item] = []
    public private(set) var shelves: [Shelf] = []
    public private(set) var player: [Item] = []
    public private(set) var toolbar: [Item] = []
    public private(set) var pageTitle = ""
    private var builtAt = Date.distantPast

    // Where the user is.
    public var pane: Pane = .page
    private var index: [Pane: Int] = [:]
    // Executed navigation owns the pane/cursor even if it returns to the same item. Arrows waiting in queued
    // have not executed yet, so they leave this revision alone until their original turn (#188).
    private var navigationIntent: UInt64 = 0 { didSet { navigatedAt = Date() } }
    /// When this reader last moved (each executed navigation counts navigationIntent on): VO-J starts where it is only
    /// when it moved after the review cursor (Codex, 8 Nov 2026: VO navigation after the arrows was ignored).
    private var navigatedAt = Date.distantPast
    private var jumpedToHeading: UInt64?

    var flatPage: [(shelf: Int, item: Item)] {
        shelves.enumerated().flatMap { s, shelf in shelf.items.map { (s, $0) } }
    }

    nonisolated private static let windowWalkLimit = 6000
    private static let searchPageTries = 14
    private static let paneCount = 4

    private var currentSession: UUID { work.session }
    private var canUseResult: Bool { work.isCurrent(work.session) }
    private func isCurrent(_ session: UUID) -> Bool { work.isCurrent(session) }

    public func beginSession() {
        shelfReadiness?.cancel(); shelfReadiness = nil
        work.beginSession(); queued = []; loadingMore = false; refreshing = false; resolving = false
        jumpedToHeading = nil
        builtAt = .distantPast; pendingSidebarBody = nil
    }

    public func stop() {
        shelfReadiness?.cancel(); shelfReadiness = nil
        work.stop(); queued = []; loadingMore = false; refreshing = false; resolving = false; pendingSidebarBody = nil
        catalogRequest = UUID(); catalog?.cancel(); catalog = nil; catalogDrives = false
    }

    private func beginPageIntent() {
        shelfReadiness?.cancel(); shelfReadiness = nil
        work.beginSession(); queued = []; loadingMore = false; refreshing = false; resolving = false; pendingSidebarBody = nil
        jumpedToHeading = nil
    }
    private var pendingSidebarBody: [String]?

    private var modelWindow: AXUIElement?
    package typealias WindowQuery = @Sendable (pid_t) -> AXUIElement?

    /// One typed query on a fresh exact application handle. Failure/backoff refuses stale work; a main-window
    /// fallback cannot prove which native window currently has the keyboard (#182, 29 Oct 2026).
    nonisolated private static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.05) == .success else { return nil }
        let result = app.attributeResult(kAXFocusedWindowAttribute)
        guard let value = result.value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return value as! AXUIElement
    }

    /// This is deliberately separate from the worker's pure cancellation predicate: an AX scope admission
    /// callback must never recursively query AX. The worker makes the equivalent explicit boundary checks.
    private func synchronizedWindow() -> AXUIElement? {
        guard canUseResult else { stop(); return nil }
        guard let window = windowQuery(pid) else { retireWindow(); return nil }
        guard canUseResult else { stop(); return nil }
        if let old = modelWindow, !CFEqual(old, window) { retireWindow() }
        modelWindow = window
        return window
    }

    private func retireWindow() {
        beginPageIntent()
        modelWindow = nil
        sidebar = []; shelves = []; player = []; toolbar = []; pageTitle = ""; pageID = ""
        playerRoot = nil; pageScroll = nil; rowLabels = [:]; index = [:]; builtAt = .distantPast
        places = [:]; inVideo = false; openingTitle = ""; nowPlayingBefore = ""; playbackRequest = UUID()
        catalogRequest = UUID(); catalog?.cancel(); catalog = nil; catalogDrives = false
    }

    private func acceptsWindow(_ expected: AXUIElement?) -> Bool {
        guard let expected, let actual = synchronizedWindow() else { return false }
        return CFEqual(expected, actual)
    }

    /// Existing foreground events can retire work promptly. Equal-title windows may be deduplicated upstream,
    /// so reads, deliveries and actions also validate the actual focused window independently.
    public func windowChanged() { _ = synchronizedWindow() }

    // MARK: Building

    /// Rebuilding walks the window (about 0.7 s in Music and Podcasts), so arrows use the model as it is, and it is
    /// rebuilt on opening, going back and changing area, or when it is a few seconds old.
    /// True when the model can answer now. False when it was empty and is being read in the background (the
    /// first key after opening the app: 1 to 5 s of questions, which used to hold the main thread, 8 Oct 2026):
    /// the caller queues itself (`queued`) and is run again when the model is in; "please wait" is said if it is slow.
    @discardableResult
    public func rebuild(force: Bool = false) -> Bool {
        guard canUseResult else { stop(); return false }
        guard let window = synchronizedWindow() else { return false }
        if !force {
            // Stale but usable: answer this key from the model as it is, and refresh it in the background.
            if Date().timeIntervalSince(builtAt) > 8.0, !refreshing, !sidebar.isEmpty || !shelves.isEmpty {
                refreshing = true
                read(.build(keepSidebar: false, detectVideo: false), capturedWindow: window) { [weak self] result in
                    guard let self else { return }
                    apply(result?.built); refreshing = false
                }
                return true
            }
            guard sidebar.isEmpty && shelves.isEmpty else { return true }
            guard !loadingMore else { return false }
            loadingMore = true
            let session = currentSession
            delay(0.6) { [weak self] in
                guard let self, isCurrent(session), loadingMore, acceptsWindow(window) else { return }
                Speech.speakMessage(String(localized: "please wait", comment: "Spoken message"), remember: false)
            }
            read(.build(keepSidebar: false, detectVideo: false), capturedWindow: window) { [weak self] result in
                guard let self else { return }
                apply(result?.built)
                loadingMore = false
                runQueued()
            }
            return false
        }
        refresh {}
        return false
    }
    private var refreshing = false

    /// Read the window in the background, then carry on (arriving in the app).
    public func refresh(keepSidebar: Bool = false, then: @escaping @MainActor @Sendable () -> Void) {
        read(.build(keepSidebar: keepSidebar, detectVideo: false)) { [weak self] result in
            guard let self else { return }
            apply(result?.built); then()
        }
    }

    nonisolated package struct Built: Sendable {
        package var sidebar: [Item], shelves: [Shelf], player: [Item], pageTitle: String
        package var playerRoot: AXUIElement?, pageScroll: AXUIElement?
        package var pageID: String
        package var toolbar: [Item]
        package init(sidebar: [Item] = [], shelves: [Shelf] = [], player: [Item] = [], pageTitle: String = "",
                     playerRoot: AXUIElement? = nil, pageScroll: AXUIElement? = nil, pageID: String = "", toolbar: [Item] = []) {
            self.sidebar = sidebar; self.shelves = shelves; self.player = player; self.pageTitle = pageTitle
            self.playerRoot = playerRoot; self.pageScroll = pageScroll; self.pageID = pageID; self.toolbar = toolbar
        }
    }
    nonisolated package enum ReadOperation: Sendable {
        case build(keepSidebar: Bool, detectVideo: Bool)
        case resolve(Item, bar: AXUIElement?)
        /// `stillWanted`: false once a newer key has come, which ends the wait for TV to show the selection.
        case selectSidebar(row: AXUIElement, outline: AXUIElement, cell: AXUIElement, label: String, allowAlreadyOpen: Bool,
                           stillWanted: @Sendable () -> Bool)
    }
    nonisolated package struct ReadInput: Sendable {
        package let pid: pid_t
        package let sidebar: [Item]
        package let pageID: String
        package let window: AXUIElement
        package let windowQuery: WindowQuery
        package let operation: ReadOperation

        nonisolated func isWindowCurrent() -> Bool {
            guard let actual = windowQuery(pid) else { return false }
            return CFEqual(window, actual)
        }
    }
    nonisolated package struct ReadResult: Sendable {
        package var built: Built?
        package var found: Item?
        package var video: Bool
        package var sidebarSelected: Bool?
        package var sidebarAlreadyOpen: Bool
        package init(built: Built? = nil, found: Item? = nil, video: Bool = false, sidebarSelected: Bool? = nil, sidebarAlreadyOpen: Bool = false) {
            self.built = built; self.found = found; self.video = video; self.sidebarSelected = sidebarSelected; self.sidebarAlreadyOpen = sidebarAlreadyOpen
        }
    }
    package typealias Collector = @Sendable (ReadInput, @escaping @Sendable () -> Bool) -> ReadResult?

    private func read(_ operation: ReadOperation, capturedWindow: AXUIElement? = nil,
                      admitted: @escaping @MainActor () -> Bool = { true },
                      duration: UInt64 = 12_000_000_000,
                      then: @escaping @MainActor @Sendable (ReadResult?) -> Void) {
        guard let window = capturedWindow ?? synchronizedWindow() else { return }
        let session = currentSession
        work.enqueue { [weak self] in
            guard let self, isCurrent(session), modelWindow.map({ CFEqual($0, window) }) == true, admitted() else { return }
            let input = ReadInput(pid: pid, sidebar: sidebar, pageID: pageID, window: window, windowQuery: windowQuery, operation: operation)
            work.perform(duration: duration, { [collector] current in collector(input, current) }) { [weak self] result in
                guard let self, isCurrent(session), acceptsWindow(window) else { return }
                then(result)
            }
        }
    }
    /// Which page the model holds: a read of the same page is merged into it, as the page only shows the shelves
    /// near the screen.
    private var pageID = ""
    private var playerRoot: AXUIElement?
    private var pageScroll: AXUIElement?

    /// The player alone, read again (its few buttons: quick enough for any thread).
    private func refreshPlayer() { if let r = playerRoot { player = Self.playerItems(r) } }

    private func apply(_ b: Built?, shelfRead: MediaShelfReadiness? = nil) {
        guard let b else { return }
        if let pendingSidebarBody {
            let body = Self.bodySignature(b.shelves)
            guard !body.isEmpty, body != pendingSidebarBody else { return }
            self.pendingSidebarBody = nil
        }
        let keep = currentItem().flatMap { $0.tableRow ? nil : $0 }
        let keepIndex = index[pane]
        let isTable = b.shelves.contains { $0.items.first?.tableRow == true }
        if b.pageID != pageID { jumpedToHeading = nil }
        shelves = !isTable && !b.pageID.isEmpty && b.pageID == pageID ? Self.merge(shelves, b.shelves) : b.shelves
        sidebar = b.sidebar; pageID = b.pageID
        player = b.player; toolbar = b.toolbar; pageTitle = b.pageTitle; playerRoot = b.playerRoot; pageScroll = b.pageScroll
        builtAt = Date()
        rowLabels = [:]
        let all = items(of: pane)
        let matches = keep.map { captured in all.indices.filter { all[$0].key == captured.key } } ?? []
        // Identical titles can name different episodes/albums. Only a unique identity with the same
        // presentation may move the cursor; repeated/ambiguous keys retain the clamped position (#182).
        if let keep, matches.count == 1, let i = matches.first, all[i].label == keep.label { index[pane] = i }
        else if let k = keepIndex { index[pane] = min(k, max(0, all.count - 1)) }
        Log.io("media: \(sidebar.count) sidebar, \(shelves.count) shelves (\(flatPage.count) items), \(player.count) player, page \(Log.words(pageTitle))")
        // read() validated the current native window before apply(). Observe only the fully committed model,
        // so an overlapping refresh can satisfy a TV load without replaying its delayed completion (#188).
        if let load = shelfReadiness {
            load.observe(pageID: pageID, itemKeys: flatPage.map { $0.item.key }, fromRead: shelfRead === load)
        }
    }

    /// A request's local AX work is synchronous on the serial worker. The existing AX scope also stops nested
    /// recipe/label queries after cancellation or the 12 s deadline; an in-flight provider call can still finish.
    nonisolated private static func collect(_ input: ReadInput, current: @escaping @Sendable () -> Bool) -> ReadResult? {
        AXReadScope.with(while: current) {
            guard current(), input.isWindowCurrent(), current() else { return nil }
            switch input.operation {
            case .selectSidebar(let row, let outline, let cell, let label, let allowAlreadyOpen, let stillWanted):
                let outcome = MediaSidebarSelection.select(row: row, outline: outline, cell: cell, expectedLabel: label,
                                                           allowAlreadyOpen: allowAlreadyOpen, current: current,
                                                           stillWanted: stillWanted,
                                                           windowCurrent: { input.isWindowCurrent() })
                return current() ? ReadResult(sidebarSelected: outcome != .failed, sidebarAlreadyOpen: outcome == .alreadyOpen) : nil
            case .build(let keepSidebar, let detectVideo):
                if detectVideo, showsVideo(in: input.window) { return current() ? ReadResult(video: true) : nil }
                let built = build(input, keepSidebar: keepSidebar, current: current)
                return current() ? ReadResult(built: built) : nil
            case .resolve(let item, let bar):
                var last: Built?
                let places = [item.scrollValue].compactMap { $0 } + Array(stride(from: 0.0, through: 1.0, by: 0.15))
                for value in places {
                    guard current(), input.isWindowCurrent(), current() else { return nil }
                    if let bar {
                        _ = bar.set(kAXValueAttribute, NSNumber(value: value))
                        usleep(450_000)
                        guard current(), input.isWindowCurrent(), current() else { return nil }
                    }
                    guard let built = build(input, keepSidebar: true, current: current), current() else { return nil }
                    last = built
                    if let found = built.shelves.lazy.flatMap(\.items).first(where: { $0.key == item.key }) {
                        return ReadResult(built: built, found: found)
                    }
                    if bar == nil { break }
                }
                return current() ? ReadResult(built: last) : nil
            }
        }
    }

    /// Read the app's window into a model (worker only: immutable input and accessibility calls).
    /// `keepSidebar`: the page alone, as it scrolls (Music's sidebar takes 3 to 4 s to read, 7 Oct 2026).
    nonisolated private static func build(_ input: ReadInput, topped: Bool = false, keepSidebar: Bool = false,
                                          current: @escaping @Sendable () -> Bool) -> Built? {
        guard current(), input.isWindowCurrent(), current(), !Self.showsVideo(in: input.window) else { return nil }
        let window = input.window
        let (sidebarRoot, playerRoot, tabBarItems) = Self.regions(in: window)
        let sidebar = keepSidebar ? input.sidebar : sidebarRoot.map(Self.outlineItems) ?? tabBarItems.map(Self.tabBarItem)
        let player = playerRoot.map(Self.playerItems) ?? []
        // Podcasts' sidebar is a block of tab-bar items with the account name beside it: leave the whole block out.
        let tabBarBlock = tabBarItems.first?.element(kAXParentAttribute)?.element(kAXParentAttribute)
        // Podcasts keeps the page you came from in the tree behind the new one, the same size (the search behind a
        // show's page, 7 Oct 2026): the one named as the window is titled is showing; the others are skipped.
        let behind = Self.hiddenPages(in: window)
        var shelves = Self.shelves(in: window, skipping: [sidebarRoot, playerRoot, tabBarBlock].compactMap { $0 } + tabBarItems + behind)
        // The window's own title when it names the page (Podcasts: "Example Podcast", not the sidebar's "Search");
        // the sidebar's choice when the window is just the app's name (Music).
        let appName = NSRunningApplication(processIdentifier: input.pid)?.localizedName ?? ""
        let windowName = window.string(kAXTitleAttribute) ?? ""
        let pageTitle = !windowName.isEmpty && windowName != appName ? windowName : (sidebar.first(where: { $0.selected })?.label ?? windowName)
        // A table with no name of its own is the page's list ("Songs", not the window's "Music").
        let windowTitle = window.string(kAXTitleAttribute) ?? ""
        for i in shelves.indices where shelves[i].title == windowTitle || shelves[i].title == Self.untitledShelf { shelves[i].title = pageTitle }
        // The scroll area holding the page: scrolling it loads more shelves. The first item's nearest ancestor that
        // scrolls up and down (a carousel inside may be a scroll area of its own, sideways). Podcasts' is a group
        // with a scroll bar ("podcasts.listen[viewState=loaded,sections=19]").
        var scroll: AXUIElement?
        var x = shelves.first?.items.first?.element.element(kAXParentAttribute)
        var hops = 0
        while let e = x, hops < 30, current() {
            if e.element(kAXVerticalScrollBarAttribute) != nil { scroll = e; break }
            if e.role == "AXScrollArea", scroll == nil { scroll = e }
            x = e.element(kAXParentAttribute); hops += 1
        }
        let barValue = (scroll?.element(kAXVerticalScrollBarAttribute)?.attr(kAXValueAttribute) as? NSNumber)?.doubleValue
        Self.rememberPositions(in: &shelves, scroll: scroll, barValue: barValue)
        // The page: its title, and the scroll area (its identifier, "Music.Genre[id=176843,sections=15]", or the
        // element itself, which stays the same while the page is shown).
        // (Less what changes as it loads: Podcasts' "podcasts.listen[viewState=loaded,sections=19]".)
        let pageID = scroll.map { sc -> String in
            let id = (sc.string(kAXIdentifierAttribute) ?? "").replacingOccurrences(of: "(viewState|sections)=[^,\\]]*,?", with: "", options: .regularExpression)
            return pageTitle + "|" + id + "|\(CFHash(sc))"
        } ?? ""
        // A page new to the model, shown part way down (Music keeps where it was): read it from the top, since the
        // shelves above the screen are not there to read.
        if !topped, pageID != input.pageID, let v = barValue, v > 0.01, let bar = scroll?.element(kAXVerticalScrollBarAttribute), current(), input.isWindowCurrent(), current(),
           bar.set(kAXValueAttribute, NSNumber(value: 0)) == .success {
            Log.io("media: a new page part way down (\(String(format: "%.2f", v))): reading it from the top")
            usleep(400_000)
            guard current(), input.isWindowCurrent(), current() else { return nil }
            return build(input, topped: true, keepSidebar: keepSidebar, current: current)
        }
        // Podcasts' scroll bar has no value to read or set: up a page at a time to the top. A page scrolls only once
        // the one before has finished (measured 7 Oct 2026), so each waits, and it stops when nothing moves.
        if !topped, pageID != input.pageID, barValue == nil, let sc = scroll, let size = Self.cgSize(sc, kAXSizeAttribute),
           let content = Self.cgSize(sc, "AXContentSize"), size.height > 0, content.height > size.height * 1.2 {   // a zero height made Int(infinity), a crash (code review, 20 Oct 2026)
            func shown() -> String { sc.elements(kAXChildrenAttribute).prefix(3).map { $0.string(kAXIdentifierAttribute) ?? "" }.joined(separator: "|") }
            var n = 0
            var before = shown()
            // A malformed/unbounded content height must not make a provider-controlled scroll loop infinite.
            let rounds = min(100, max(0, Int(min(100, content.height / size.height)) + 2))
            while n < rounds, current(), input.isWindowCurrent(), current(), AXUIElementPerformAction(sc, "AXScrollUpByPage" as CFString) == .success {
                usleep(350_000)
                guard current(), input.isWindowCurrent(), current() else { return nil }
                let now = shown()
                if now == before { break }
                before = now; n += 1
            }
            Log.io("media: a new page, up \(n) pages to read it from the top")
            if n > 0 { return build(input, topped: true, keepSidebar: keepSidebar, current: current) }
        }
        let bar = Self.toolbarItems(in: window)
        guard current(), input.isWindowCurrent(), current() else { return nil }
        return Built(sidebar: sidebar, shelves: shelves, player: player, pageTitle: pageTitle, playerRoot: playerRoot, pageScroll: scroll, pageID: pageID, toolbar: bar)
    }

    nonisolated private static func rememberPositions(in shelves: inout [Shelf], scroll: AXUIElement?, barValue: Double?) {
        // Shelves' places on the whole page: on screen, less the page's top, plus how far it is scrolled.
        if let sc = scroll, let v = barValue, let origin = Self.position(sc), let size = Self.cgSize(sc, kAXSizeAttribute),
           let content = Self.cgSize(sc, "AXContentSize") {
            let offset = CGFloat(v) * max(0, content.height - size.height)
            for i in shelves.indices { shelves[i].top = shelves[i].top.map { $0 - origin.y + offset } }
        } else {
            for i in shelves.indices { shelves[i].top = nil }
        }
        for s in shelves.indices {
            for i in shelves[s].items.indices where !shelves[s].items[i].tableRow {
                let e = shelves[s].items[i].element
                shelves[s].items[i].ident = e.string(kAXIdentifierAttribute) ?? ""
                shelves[s].items[i].desc = e.string(kAXDescriptionAttribute) ?? ""
                shelves[s].items[i].scrollValue = barValue
            }
        }
    }

    nonisolated private static func regions(in window: AXUIElement) -> (AXUIElement?, AXUIElement?, [AXUIElement]) {
        var sidebarRoot: AXUIElement?
        var playerRoot: AXUIElement?
        var tabBarItems: [AXUIElement] = []
        // Find the regions.
        var stack = [window]
        var visited = 0
        while let e = stack.popLast(), visited < Self.windowWalkLimit {
            visited += 1
            let id = e.string(kAXIdentifierAttribute) ?? ""
            if sidebarRoot == nil, e.role == "AXOutline", e.string(kAXDescriptionAttribute) == "Sidebar" { sidebarRoot = e; continue }
            if playerRoot == nil, id.contains("miniPlayer.contentView") { playerRoot = e; continue }
            if id.contains(".tabBar.") { tabBarItems.append(e); continue }
            // A library table can hold thousands of songs: finding the areas never goes inside one.
            if e.role == "AXTable" || e.role == "AXOutline" || e.role == "AXRow" { continue }
            stack.append(contentsOf: e.elements(kAXChildrenAttribute).reversed())
        }
        return (sidebarRoot, playerRoot, tabBarItems)
    }

    nonisolated private static func hiddenPages(in window: AXUIElement) -> [AXUIElement] {
        var pages: [AXUIElement] = []
        do {
            var st = [window], n = 0
            while let e = st.popLast(), n < 4000 {
                n += 1
                let id = e.string(kAXIdentifierAttribute) ?? ""
                if id.contains("[viewState="), !id.contains("miniPlayer") { pages.append(e); continue }
                if e.role == "AXTable" || e.role == "AXOutline" { continue }
                st.append(contentsOf: e.elements(kAXChildrenAttribute))
            }
        }
        let title = window.string(kAXTitleAttribute) ?? ""
        var behind: [AXUIElement] = []
        if pages.count > 1, pages.contains(where: { ($0.string(kAXDescriptionAttribute) ?? "") == title }) {
            behind = pages.filter { ($0.string(kAXDescriptionAttribute) ?? "") != title }
        }
        return behind
    }

    nonisolated private static func toolbarItems(in window: AXUIElement) -> [Item] {
        // The window's toolbar buttons (Podcasts' More, Share): Back is Escape's.
        var bar: [Item] = []
        if let tb = window.elements(kAXChildrenAttribute).first(where: { $0.role == "AXToolbar" }) {
            var st = tb.elements(kAXChildrenAttribute), n = 0
            while !st.isEmpty, n < 200 {
                let e = st.removeFirst(); n += 1
                if ["AXButton", "AXMenuButton", "AXPopUpButton"].contains(e.role) {
                    let t = e.string(kAXDescriptionAttribute) ?? e.string(kAXTitleAttribute) ?? ""
                    if !t.isEmpty, t != "Back", e.string(kAXIdentifierAttribute) != "BackButton" { bar.append(Item(label: t + ", " + (e.role == "AXButton" ? Role.button.displayString : Role.menuButton.displayString), element: e, press: e)) }
                    continue
                }
                st.append(contentsOf: e.elements(kAXChildrenAttribute))
            }
        }
        return bar
    }

    /// A newer read of the same page into the model: shelves already known take the new items and fresher elements;
    /// new shelves go in after the last known one before them. Music keeps only the shelves near the screen, so the
    /// ones scrolled past stay as they were read.
    public static func merge(_ old: [Shelf], _ new: [Shelf]) -> [Shelf] {
        func same(_ a: Shelf, _ b: Shelf) -> Bool {
            if !a.title.isEmpty || !b.title.isEmpty { return a.title == b.title }
            return a.items.first?.key == b.items.first?.key
        }
        var out = old
        // New shelves before the first known one go just above it; with none known (Podcasts scrolls a few
        // screens at a time, and has no places to sort by), the new ones are further down: after the rest.
        var at = new.lazy.compactMap { ns in out.firstIndex { same($0, ns) } }.first ?? out.count
        for ns in new {
            if let j = out.firstIndex(where: { same($0, ns) }) {
                var items = out[j].items
                for it in ns.items {
                    if let k = items.firstIndex(where: { $0.key == it.key }) { items[k] = it } else { items.append(it) }
                }
                out[j].items = items
                if out[j].top == nil { out[j].top = ns.top }
                out[j].heading = ns.heading ?? out[j].heading
                at = j + 1
            } else {
                out.insert(ns, at: min(at, out.count))
                at += 1
            }
        }
        // In the page's order, where every shelf's place is known (a stable sort: equal places keep their order).
        if out.allSatisfy({ $0.top != nil }) {
            out = out.enumerated().sorted { ($0.element.top!, $0.offset) < ($1.element.top!, $1.offset) }.map(\.element)
        }
        return out
    }

    nonisolated static func outlineItems(_ outline: AXUIElement) -> [Item] {
        outline.elements(kAXRowsAttribute).compactMap { row in
            let cell = row.elements(kAXChildrenAttribute).first
            // The cell's description, else the row's text (slow to gather: 4 s for Music's 35 rows, 7 Oct 2026).
            var label = cell?.string(kAXDescriptionAttribute) ?? ""
            if label.isEmpty { label = ElementMatcher.text(of: row) }
            guard !label.isEmpty else { return nil }
            var acts: CFArray?
            if let c = cell { AXUIElementCopyActionNames(c, &acts) }
            let pressable = ((acts as? [String]) ?? []).contains("AXPress")
            // TV's group rows (Library, Channels) cannot be pressed; Music's carry an Edit button.
            let header = cell.map { c in c.elements(kAXChildrenAttribute).contains { $0.role == "AXButton" && $0.string(kAXTitleAttribute) == "Edit" } } ?? false
            var item = Item(label: label, element: row, press: pressable ? cell : nil, isHeader: header,
                            selected: (row.attr(kAXSelectedAttribute) as? Bool) == true)
            item.sidebarOutline = outline
            return item
        }
    }

    nonisolated static func tabBarItem(_ e: AXUIElement) -> Item {
        let label = e.string(kAXDescriptionAttribute) ?? ElementMatcher.text(of: e)
        return Item(label: label, element: e, press: e, isHeader: e.role == "AXHeading",
                    selected: (e.attr(kAXSelectedAttribute) as? Bool) == true || (e.attr("AXValue") as? NSNumber)?.boolValue == true)
    }

    nonisolated static func playerItems(_ root: AXUIElement) -> [Item] {
        var out: [Item] = []
        func walk(_ e: AXUIElement) {
            let role = e.role
            if ["AXButton", "AXPopUpButton", "AXCheckBox", "AXSlider"].contains(role) {
                var label = e.string(kAXDescriptionAttribute) ?? e.string(kAXTitleAttribute) ?? ""
                if let v = e.attr(kAXValueAttribute).map({ "\($0)" }), !v.isEmpty, role != "AXCheckBox", !v.hasPrefix("<") { label += ", \(v)" }
                if (e.attr(kAXEnabledAttribute) as? Bool) == false { label += ", unavailable" }
                if !label.isEmpty, !["More", "Mini Player Artwork"].contains(label) { out.append(Item(label: label, element: e, press: e)) }
                return
            }
            if (e.string(kAXIdentifierAttribute) ?? "").contains("metadataRegion") {
                let t = ElementMatcher.text(of: e)
                let desc = e.elements(kAXChildrenAttribute).compactMap { $0.string(kAXDescriptionAttribute) }
                    .filter { !$0.isEmpty && !["Show Now Playing", "Mini Player Artwork", "More", "Track Position"].contains($0) }
                    .map { $0.replacingOccurrences(of: "Mini Player Artwork, ", with: "").replacingOccurrences(of: ", Track Position, More", with: "") }
                let label = ([t] + desc).filter { !$0.isEmpty }.joined(separator: ", ")
                out.append(Item(label: label.isEmpty ? String(localized: "Nothing playing", comment: "The player with nothing in it") : label, element: e, press: nil))
                return
            }
            for c in e.elements(kAXChildrenAttribute) { walk(c) }
        }
        walk(root)
        return out
    }

    /// Everything that is not the sidebar or the player, as shelves of items, in reading order.
    nonisolated static func shelves(in window: AXUIElement, skipping: [AXUIElement]) -> [Shelf] {
        var shelves: [Shelf] = []
        var current = Shelf(title: "", items: [])
        var visited = 0
        func startShelf(_ title: String, at e: AXUIElement? = nil) {
            if !current.items.isEmpty { shelves.append(current) }
            current = Shelf(title: title, items: [], top: e.flatMap { Self.position($0)?.y }, heading: e)
        }
        func pressable(_ e: AXUIElement) -> Bool {
            var acts: CFArray?
            AXUIElementCopyActionNames(e, &acts)
            return ((acts as? [String]) ?? []).contains("AXPress")
        }
        func addLeaf(_ e: AXUIElement, role: String, desc: String, title: String) -> Bool {
            if ["AXButton", "AXLink", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXCell"].contains(role) {
                let label = tidy(desc.isEmpty ? (title.isEmpty ? ElementMatcher.text(of: e) : title) : desc)
                if !label.isEmpty, !label.hasSuffix("Chevron") { current.items.append(Item(label: label, element: e, press: e)) }
                return true
            }
            if role == "AXStaticText" || role == "AXGenericElement" {
                let v = e.string(kAXValueAttribute) ?? ""
                let t = role == "AXStaticText" && !v.isEmpty ? v : desc   // TV's texts carry their words as a description
                if !t.trimmingCharacters(in: .whitespaces).isEmpty { current.items.append(Item(label: tidy(t), element: e, press: pressable(e) ? e : nil)) }
                return true
            }
            if role == "AXImage" {
                // The value read once: Music reuses elements as it scrolls, and a second read could be nil (code review, 20 Oct 2026).
                let value = e.attr(kAXValueAttribute).map { "\($0)" } ?? ""
                if pressable(e), !desc.isEmpty || !value.isEmpty {
                    current.items.append(Item(label: desc.isEmpty ? value : desc, element: e, press: e))
                }
                return true
            }
            if role == "AXGroup", pressable(e), !desc.isEmpty, e.elements(kAXChildrenAttribute).isEmpty {
                current.items.append(Item(label: desc, element: e, press: e)); return true
            }
            return false
        }
        func walk(_ e: AXUIElement, depth: Int) {
            visited += 1
            guard visited < Self.windowWalkLimit, depth < 40 else { return }
            if skipping.contains(where: { $0.isSame(e) }) { return }
            let role = e.role, sub = e.string(kAXSubroleAttribute) ?? "", id = e.string(kAXIdentifierAttribute) ?? ""
            if ["AXScrollBar", "AXSplitter", "AXValueIndicator", "AXToolbar", "AXMenuBar"].contains(role) { return }
            if ["AXCloseButton", "AXZoomButton", "AXMinimizeButton", "AXFullScreenButton"].contains(sub) { return }
            if id.lowercased().contains("account") { return }   // the account button is not part of the page
            let desc = e.string(kAXDescriptionAttribute) ?? "", title = e.string(kAXTitleAttribute) ?? ""
            // A shelf begins.
            if role == "AXHeading" { startShelf(desc.isEmpty ? (title.isEmpty ? ElementMatcher.text(of: e) : title) : desc, at: e); return }
            if id.contains("shelf.header") {
                // Music: the header is itself a button carrying the shelf's name; Podcasts: a group with the button inside.
                let own = [desc, title].first { !$0.isEmpty }
                let t = own ?? e.elements(kAXChildrenAttribute).compactMap { $0.string(kAXDescriptionAttribute) ?? $0.string(kAXTitleAttribute) }.first { !$0.isEmpty } ?? ElementMatcher.text(of: e)
                startShelf(t, at: e)
                return
            }
            if role == "AXList", sub == "AXSectionList" {
                startShelf(desc, at: e)
                let kids = e.elements(kAXChildrenAttribute)
                for c in kids { walk(c, depth: depth + 1) }
                // TV: a carousel holds only the cells near the screen; the rest follow by AXNextContentSibling.
                var next = kids.last?.element("AXNextContentSibling")
                var n = 0
                // (Not one already read: a show's header cell names itself as the next.)
                var seenCells = kids
                while let c = next, n < 80, (c.string(kAXIdentifierAttribute) ?? "").hasPrefix("UIA.TV.Cell"), !seenCells.contains(where: { CFEqual($0, c) }) {
                    seenCells.append(c)
                    walk(c, depth: depth + 1)
                    next = c.element("AXNextContentSibling"); n += 1
                }
                return
            }
            // A TV cell: its button holds the words ("Example Show, New Movie 16 Oct, Apple Tv Logo, Context Menu"). A cell
            // far along a carousel has none until it is shown; it is kept, and read when it is reached.
            // TV's page header (a show's: Play Episode, Remove from Watchlist) is a cell with real buttons in it.
            if id.hasPrefix("UIA.TV.Cell"), first(in: e, depth: 6, where: { ($0.string(kAXIdentifierAttribute) ?? "").hasPrefix("UIA.TV.Button") }) != nil {
                current.items.append(contentsOf: splitHeader(e)); return
            }
            if id.hasPrefix("UIA.TV.Cell") {
                var it = item(e)
                if it.press == nil { it.press = first(in: e, depth: 4) { $0.role == "AXButton" && pressable($0) } }
                if !it.label.isEmpty { current.items.append(it) }
                return
            }
            if id.contains("seeAll"), role == "AXButton" { current.items.append(Item(label: "See all", element: e, press: e)); return }
            // An item.
            // A page's header (Podcasts' show and episode headers): its words as one item, then each of its buttons
            // (Follow, Play, Download, Save) as an item of its own, so they can be reached and pressed.
            if id.contains("shelfItem"), id.contains("Header") { current.items.append(contentsOf: splitHeader(e)); return }
            if id.contains("shelfItem"), !id.contains("SubComponent") { let it = item(e); if !it.label.isEmpty { current.items.append(it) }; return }
            if role == "AXTable" || (role == "AXOutline" && desc != "Sidebar") {
                startShelf(desc.isEmpty ? (title.isEmpty ? Self.untitledShelf : title) : desc)
                // Rows are read when they are reached, not now: reading every song took seconds.
                for row in e.elements(kAXRowsAttribute).prefix(20_000) {
                    current.items.append(Item(label: "", element: row, press: nil, tableRow: true))
                }
                return
            }
            if addLeaf(e, role: role, desc: desc, title: title) { return }
            for c in e.elements(kAXChildrenAttribute) { walk(c, depth: depth + 1) }
        }
        walk(window, depth: 0)
        if !current.items.isEmpty { shelves.append(current) }
        // The apps' own status lines are not items: Podcasts' "Refreshing content" was the first thing read on Home
        // every time; Music's "Loading Cloud Library…", "Updating artist artwork…".
        let status = try? NSRegularExpression(pattern: "^(Refreshing content|Content refreshed|Loading.*…|Updating.*…|Adding item to Library)$", options: .caseInsensitive)
        for i in shelves.indices {
            shelves[i].items.removeAll { it in
                // (Pressable or not: every Catalyst text can be pressed.)
                !it.tableRow && it.play == nil
                    && status?.firstMatch(in: it.label, range: NSRange(it.label.startIndex..., in: it.label)) != nil
            }
        }
        // A shelf's own name read again as its first item (TV's heading text).
        for i in shelves.indices where !shelves[i].title.isEmpty && shelves[i].items.first?.label == shelves[i].title && shelves[i].items.first?.press == nil {
            shelves[i].items.removeFirst()
        }
        return shelves.filter { !$0.items.isEmpty }
    }

    nonisolated private static func headerParts(_ e: AXUIElement) -> ([String], [AXUIElement]) {
        var words: [String] = []
        var buttons: [AXUIElement] = []
        func gather(_ x: AXUIElement, _ d: Int) {
            for c in x.elements(kAXChildrenAttribute) {
                let r = c.role
                if r == "AXButton" { buttons.append(c); continue }
                if r == "AXStaticText" || r == "AXHeading" || r == "AXTextArea" {
                    if let t = [c.string(kAXDescriptionAttribute), c.string(kAXValueAttribute)].compactMap({ $0 }).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0 != "·" }) { words.append(t) }
                    continue
                }
                if d < 8 { gather(c, d + 1) }
            }
        }
        gather(e, 0)
        return (words, buttons)
    }

    /// A page's header: its words as one item, then each of its buttons (Follow, Play, Remove from Watchlist…)
    /// as an item of its own, so they can be reached and pressed.
    nonisolated private static func splitHeader(_ e: AXUIElement) -> [Item] {
        var items: [Item] = []
        let (words, buttons) = headerParts(e)
        if !words.isEmpty { items.append(Item(label: tidy(words.joined(separator: ", ")), element: e, press: nil)) }
        for b in buttons {
            let t = b.string(kAXDescriptionAttribute) ?? b.string(kAXTitleAttribute) ?? (b.attr(kAXValueAttribute) as? String) ?? ""
            guard !t.isEmpty, t.uppercased() != "MORE" else { continue }
            var it = Item(label: tidy(t) + ", " + Role.button.displayString, element: b, press: b)
            if t.hasPrefix("Play") { it.play = b }
            items.append(it)
        }
        return items
    }

    nonisolated static func position(_ e: AXUIElement) -> CGPoint? {
        guard let v = e.attr(kAXPositionAttribute), CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return axValue(v, .cgPoint, &p) ? p : nil
    }

    nonisolated static func first(in e: AXUIElement, depth: Int, where test: (AXUIElement) -> Bool) -> AXUIElement? {
        for c in e.elements(kAXChildrenAttribute) {
            if test(c) { return c }
            if depth > 1, let f = first(in: c, depth: depth - 1, where: test) { return f }
        }
        return nil
    }

    /// Words that only get in the way: TV names each item's context menu and the Apple TV logo.
    nonisolated public static func tidy(_ label: String) -> String {
        // Podcasts separates details with middle dots ("Show · Example Podcast"), which were read as "middle dot".
        let label = label.replacingOccurrences(of: "\\s*[·•]\\s*", with: ", ", options: .regularExpression)
        let junk: Set<String> = ["Context Menu", "Apple Tv Logo", "Apple TV Logo"]
        let parts = label.components(separatedBy: ", ").filter { !junk.contains($0) }
        return parts.joined(separator: ", ")
    }

    /// One shelf item, its parts read as one line: "Example Podcast, 1d ago, Episode Title…, Remaining Time: 15 Minutes".
    nonisolated static func item(_ e: AXUIElement) -> Item {
        var parts: [String] = []
        var press: AXUIElement?
        var play: AXUIElement?
        var playAction = kAXPressAction as String
        var acts: CFArray?
        AXUIElementCopyActionNames(e, &acts)
        if ((acts as? [String]) ?? []).contains("AXPress") { press = e }
        /// A custom "Play" action on the element: play with it, and say how long is left.
        func customPlay(_ x: AXUIElement, _ names: [String]) {
            guard play == nil, let a = names.first(where: { $0.hasPrefix("Name:Play") }) else { return }
            play = x; playAction = a
            playWords = String((a.components(separatedBy: "\n").first ?? "").dropFirst(5))   // "Play, Remaining Time: 1 minute"
        }
        var playWords = ""
        var firstButton: AXUIElement?
        customPlay(e, (acts as? [String]) ?? [])
        func add(_ s: String?) {
            guard var t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return }
            if ["Podcast Artwork", "Artwork"].contains(t) { return }
            if t.hasPrefix("Play, ") { t = String(t.dropFirst(6)) } else if t == "Play" { return }
            if !parts.contains(t) { parts.append(t) }
        }
        add(e.string(kAXDescriptionAttribute))
        add(e.string(kAXTitleAttribute))
        func walk(_ x: AXUIElement, _ depth: Int) {
            guard depth < 8 else { return }
            for c in x.elements(kAXChildrenAttribute) {
                let r = c.role
                var a: CFArray?
                AXUIElementCopyActionNames(c, &a)
                let canPress = ((a as? [String]) ?? []).contains("AXPress")
                customPlay(c, (a as? [String]) ?? [])
                if r == "AXButton", let d = c.string(kAXDescriptionAttribute) ?? c.string(kAXTitleAttribute), d.hasPrefix("Play") || d.hasPrefix("Replay") || d.hasPrefix("Resume") { play = c; add(d); continue }
                if r == "AXImage" { add((c.attr(kAXValueAttribute) as? String) ?? c.string(kAXDescriptionAttribute)); if press == nil, canPress { press = c }; continue }
                // (An empty value is no value: Podcasts' search results keep their words in the description, and
                // were read as just "Explicit", 7 Oct 2026.)
                // Both, description first: an episode's words are its description and "Explicit" its value.
                if r == "AXStaticText" { add(c.string(kAXDescriptionAttribute)); add(c.string(kAXValueAttribute)); continue }
                if r == "AXGenericElement" || r == "AXButton" {
                    add(c.string(kAXDescriptionAttribute) ?? c.string(kAXTitleAttribute))
                    if press == nil, canPress, r != "AXButton" { press = c }
                    if firstButton == nil, canPress, r == "AXButton" { firstButton = c }
                    continue
                }
                walk(c, depth + 1)
            }
        }
        walk(e, 0)
        // An item that is just a button (a show in Podcasts' search results): pressing it opens it ("nothing to open").
        if press == nil { press = firstButton }
        add(playWords)   // how long is left, after the title
        var it = Item(label: tidy(parts.joined(separator: ", ")), element: e, press: press, play: play)
        it.playAction = playAction
        return it
    }

    // MARK: Moving

    func items(of p: Pane) -> [Item] {
        switch p { case .sidebar: return sidebar; case .page: return flatPage.map(\.item); case .player: return player; case .toolbar: return toolbar }
    }

    /// An item's words; a table row's are read the first time it is reached.
    private var rowLabels: [Int: String] = [:]
    func label(_ item: Item, at i: Int) -> String {
        if !item.tableRow, item.label.isEmpty {
            // A TV cell far along its carousel: shown, then read.
            if let l = rowLabels[i] { return l }
            let window = modelWindow
            var l = Self.item(item.element).label
            if l.isEmpty {
                guard acceptsWindow(window) else { return "item not loaded yet" }
                _ = AXUIElementPerformAction(item.element, "AXScrollToVisible" as CFString)
                l = Self.item(item.element).label
            }
            if !l.isEmpty { rowLabels[i] = l }
            return l.isEmpty ? String(localized: "item not loaded yet", comment: "A row of a long list not loaded yet") : l
        }
        guard item.tableRow, item.label.isEmpty else { return item.label }
        if let l = rowLabels[i] { return l }
        let l = Self.rowText(item.element).joined(separator: ", ")
        rowLabels[i] = l
        return l.isEmpty ? Phrases.blank : l
    }

    /// A row's columns, in order: Music's song rows hold them as text fields ("Song Title",
    /// "3:36", "Artist", "Album", "Rock", "3 plays"); other tables as static text in cells.
    static func rowText(_ row: AXUIElement, limit: Int = 12) -> [String] {
        var out: [String] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard out.count < limit, depth < 4 else { return }
            for c in e.elements(kAXChildrenAttribute) {
                switch c.role {
                case "AXStaticText", "AXTextField":
                    if let v = c.string(kAXValueAttribute)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { out.append(v) }
                case "AXButton", "AXCheckBox": continue   // "More", "not loved"
                default: walk(c, depth + 1)
                }
            }
        }
        walk(row, 0)
        return out
    }
    package func currentItem() -> Item? {
        let all = items(of: pane)
        guard !all.isEmpty else { return nil }
        return all[max(0, min(all.count - 1, index[pane] ?? 0))]
    }

    /// Where this reader is reading, and when it last moved, for VO-J to start from: the current pane's current item.
    /// These arrows don't move the review cursor, and TV makes its shelves anew as the page scrolls, so the cursor's item
    /// and the keyboard's button were gone and VO-J said "no linked item" (TV, 8 Nov 2026). Nil in a video, while a
    /// catalog has the page (its own position), when the model is another window's, or when the item has gone (Codex).
    package func readingPosition(checkingIdentity: Bool = false) -> (element: AXUIElement, movedAt: Date)? {
        if inVideo { return nil }
        if catalogHasThePage { return nil }
        guard let window = modelWindow else { return nil }
        guard let front = windowQuery(pid) else { return nil }
        guard CFEqual(window, front) else { return nil }
        guard let item = currentItem() else { return nil }
        if item.element.role == "?" { return nil }
        // A menu acts on the item. Music can reuse an element that still has a role for a different item
        // (4 Dec 2026, #348), so use the same identity check as Enter when the caller is going to act on it.
        if checkingIdentity, !isCurrent(item) { return nil }
        return (item.element, navigatedAt)
    }

    /// The catalog's list is the page's reader (Catalog.swift), with its own position.
    private var catalogHasThePage: Bool {
        guard catalog != nil else { return false }
        guard catalogDrives else { return false }
        return pane == .page
    }

    public func move(_ delta: Int) {
        if let c = catalog, catalogDrives, pane == .page { c.move(delta); return }
        guard rebuildOrQueue(waitForLoading: true, retry: { [weak self] in self?.move(delta) }) else { return }
        let startsAtHeading = pane == .page && jumpedToHeading == navigationIntent
        navigationIntent &+= 1
        jumpedToHeading = nil
        let all = items(of: pane)
        guard !all.isEmpty else { Speech.speakMessage(pane == .page ? String(localized: "nothing on this page yet", comment: "Spoken message") : String(localized: "empty", comment: "Spoken message")); return }
        let old = max(0, min(all.count - 1, index[pane] ?? 0))
        let new = startsAtHeading && delta > 0 ? old + (delta - 1) : old + delta
        guard all.indices.contains(new) else {
            if pane == .page, delta > 0 { loadMore(then: { [weak self] in self?.move(delta) }) } else { Tones.edge() }
            return
        }
        index[pane] = new
        announce(crossedFrom: old)
    }

    /// Music and TV show a page's later shelves only as it scrolls: at the end of what is known, scroll on by most
    /// of a screen, read what came into view and add it; the edge sound only when nothing more comes.
    /// Measured 7 Oct 2026: Music's page has a scroll bar whose value can be set (0 to 1), though "scroll down by
    /// page" fails and the wheel does nothing; it keeps only the shelves near the screen, so the model keeps the
    /// rest. TV keeps every shelf once loaded, and its bar's value drops as the page grows.
    private var loadingMore = false
    private var shelfReadiness: MediaShelfReadiness?
    private var resolving = false
    private var drainingKeys = false
    /// Arrows pressed while more of the page was loading, answered in turn once it has.
    private var queued: [() -> Void] = []
    private func rebuildOrQueue(waitForLoading: Bool = false, retry: @escaping () -> Void) -> Bool {
        guard canUseResult else { stop(); return false }
        if resolving || (waitForLoading && loadingMore) {
            guard synchronizedWindow() != nil else { return false }
        }
        if resolving || (waitForLoading && loadingMore) || !rebuild() {
            queued.append(retry)
            return false
        }
        return true
    }

    private func runQueued() {
        guard !drainingKeys else { return }
        let session = currentSession
        drainingKeys = true
        defer { drainingKeys = false }
        while isCurrent(session), !loadingMore, !resolving, !queued.isEmpty { queued.removeFirst()() }
    }

    /// Music's video player is up (opened from the page): the app has the keys until it closes.
    public var inVideo = false
    private func loadMore(attempts: Int = 3, then: @escaping () -> Void, nothing: (() -> Void)? = nil) {
        guard canUseResult else { stop(); return }
        let session = currentSession
        let window = modelWindow
        let none = nothing ?? { Tones.edge() }
        // A key while more is loading: that load answers it (an edge sound here was wrong, 7 Oct 2026).
        if loadingMore { return }
        guard let scroll = pageScroll else {
            Log.io("media: no more to load (scroll area \(pageScroll != nil), loading \(loadingMore))")
            none(); return
        }
        let countBefore = flatPage.count
        var scrolled = false
        if let bar = scroll.element(kAXVerticalScrollBarAttribute), let cur = (bar.attr(kAXValueAttribute) as? NSNumber)?.doubleValue {
            var step = 0.2
            if let size = Self.cgSize(scroll, kAXSizeAttribute), let content = Self.cgSize(scroll, "AXContentSize"), content.height > size.height {
                // Music keeps the shelves a screen or two either side (at quarter steps through Radio's 15 shelves,
                // none was missed): a screen and a half at a time. TV keeps few beyond the screen: most of a screen.
                let screens = (scroll.string(kAXIdentifierAttribute) ?? "").hasPrefix("Music.") ? 1.5 : 0.8
                step = max(0.03, screens * size.height / (content.height - size.height))
            }
            if cur < 0.999, isCurrent(session), acceptsWindow(window) { scrolled = bar.set(kAXValueAttribute, NSNumber(value: min(1.0, cur + step))) == .success }
            Log.io("media: scrolling the page from \(String(format: "%.2f", cur)) by \(String(format: "%.2f", step)) → \(scrolled)")
        } else {
            var acts: CFArray?
            AXUIElementCopyActionNames(scroll, &acts)
            if ((acts as? [String]) ?? []).contains("AXScrollDownByPage") {
                for _ in 0..<3 where isCurrent(session) && acceptsWindow(window) { scrolled = AXUIElementPerformAction(scroll, "AXScrollDownByPage" as CFString) == .success || scrolled }
            }
            Log.io("media: scrolling the page by its action → \(scrolled)")
        }
        if !scrolled { loadingMore = false; none(); return }
        loadingMore = true
        if shelfLoading == .tvEarly, !pageID.isEmpty {
            beginShelfReadiness(session: session, window: window, attempts: attempts, then: then, nothing: nothing)
            return
        }
        delay(0.5) { [weak self] in
            guard let self, isCurrent(session), acceptsWindow(window) else { return }
            refresh(keepSidebar: true) { [weak self] in
                guard let self, isCurrent(session) else { return }
                loadingMore = false
                if flatPage.count > countBefore { then() }
                // A step that showed only shelves already known: on, while the page still scrolls.
                else if attempts > 1 { loadMore(attempts: attempts - 1, then: then, nothing: nothing); return }
                else { none() }
                runQueued()
            }
        }
    }

    private func beginShelfReadiness(session: UUID, window: AXUIElement?, attempts: Int,
                                     then: @escaping () -> Void, nothing: (() -> Void)?) {
        let capturedPage = pageID, capturedIntent = navigationIntent
        let load = MediaShelfReadiness(pageID: capturedPage, itemKeys: flatPage.map { $0.item.key }, current: { [weak self] in
            guard let self, isCurrent(session), pageID == capturedPage else { return false }
            return acceptsWindow(window)
        }, read: { [weak self] load, phase, done in
            guard let self, shelfReadiness === load else { return }
            read(.build(keepSidebar: true, detectVideo: false), capturedWindow: window,
                 admitted: { [weak self, weak load] in self?.shelfReadiness === load && load != nil },
                 duration: phase == .early ? 250_000_000 : 12_000_000_000) { [weak self, weak load] result in
                guard let self, let load, shelfReadiness === load else { return }
                // An overlapping publication may already have fulfilled the token while this read was held.
                // A different page must never be published by the retired load, even in the same window.
                guard pageID == capturedPage else { load.invalidate(); return }
                if let built = result?.built {
                    guard built.pageID == capturedPage else { load.invalidate(); return }
                    apply(built, shelfRead: load)
                }
                done()
            }
        }, completed: { [weak self] load, outcome in
            guard let self, shelfReadiness === load else { return }
            shelfReadiness = nil
            loadingMore = false
            // Queued arrows still follow their initiating move. Immediate Tab/letter/Home intent owns its
            // newer pane/cursor, so the old move must not run against that new location.
            if navigationIntent == capturedIntent {
                switch outcome {
                case .ready: then()
                case .unchanged:
                    if attempts > 1 { loadMore(attempts: attempts - 1, then: then, nothing: nothing) }
                    else { (nothing ?? { Tones.edge() })() }
                case .cancelled: break
                }
            }
            runQueued()
        })
        shelfReadiness = load
        load.start(delay: delay)
    }

    /// Music's video player fills the window (an interview opened from Radio, 7 Oct 2026): its own buttons, and Escape
    /// to leave it, are the app's, not the media view's.
    nonisolated public static func showsVideo(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let w = app.element(kAXFocusedWindowAttribute) else { return false }
        return showsVideo(in: w)
    }

    nonisolated private static func showsVideo(in window: AXUIElement) -> Bool {
        first(in: window, depth: 3) { $0.string(kAXIdentifierAttribute) == "Toggle Controls" } != nil
    }

    nonisolated static func cgSize(_ e: AXUIElement, _ name: String) -> CGSize? {
        guard let v = e.attr(name), CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return axValue(v, .cgSize, &s) ? s : nil
    }

    /// Every shelf of the page, scrolling to the bottom (End).
    private func loadAll(rounds: Int = 25, then: @escaping () -> Void) {
        guard canUseResult else { stop(); return }
        guard rounds > 0 else { then(); return }
        loadMore(then: { [weak self] in self?.loadAll(rounds: rounds - 1, then: then) }, nothing: then)
    }

    public func toEnd(_ last: Bool) {
        if let c = catalog, catalogDrives, pane == .page { c.toEnd(last); return }
        guard rebuildOrQueue(retry: { [weak self] in self?.toEnd(last) }) else { return }
        navigationIntent &+= 1
        if last, pane == .page, pageScroll != nil, !loadingMore {
            let t = Date()
            let session = currentSession
            let window = modelWindow
            var done = false
            // Reading to the bottom of a long page takes a few seconds: say so, rather than silence.
            delay(0.8) { [weak self] in
                guard let self, isCurrent(session), !done, acceptsWindow(window) else { return }
                Speech.speakMessage(String(localized: "reading the whole page", comment: "Spoken message"), remember: false)
            }
            loadAll { [weak self] in
                guard let self, isCurrent(session) else { return }
                done = true
                Log.io("media: End loaded \(shelves.count) shelves in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
                goToEnd(true); onEnd?()
            }
            return
        }
        goToEnd(last)
    }

    /// For the test tool: End has finished loading.
    public var onEnd: (() -> Void)?

    private func goToEnd(_ last: Bool) {
        let all = items(of: pane)
        guard !all.isEmpty else { return }
        let old = index[pane] ?? 0
        index[pane] = last ? all.count - 1 : 0
        announce(crossedFrom: old)
    }

    /// The previous or next shelf of the page (in the sidebar, the previous or next group heading).
    public func jumpShelf(_ delta: Int) {
        guard rebuildOrQueue(waitForLoading: true, retry: { [weak self] in self?.jumpShelf(delta) }) else { return }
        navigationIntent &+= 1
        if pane != .page { move(delta * 5); return }
        let flat = flatPage
        guard !flat.isEmpty else { return }
        let cur = max(0, min(flat.count - 1, index[.page] ?? 0))
        let shelf = flat[cur].shelf + delta
        guard shelves.indices.contains(shelf), let first = flat.firstIndex(where: { $0.shelf == shelf }) else {
            if delta > 0 { loadMore(then: { [weak self] in self?.jumpShelf(delta) }) } else { Tones.edge() }
            return
        }
        let old = cur
        index[.page] = first
        announce(crossedFrom: old, forceShelf: true)
    }

    public func letter(_ ch: Character) {
        if let c = catalog, catalogDrives, pane == .page { c.letter(ch); return }
        guard rebuildOrQueue(retry: { [weak self] in self?.letter(ch) }) else { return }
        navigationIntent &+= 1
        let all = items(of: pane)
        guard !all.isEmpty else { return }
        let cur = min(index[pane] ?? 0, all.count - 1)   // (a stale index past a shorter page made an invalid range, 8 Oct 2026)
        let lower = String(ch).lowercased()
        let order = Array((cur + 1)..<all.count) + Array(0...cur)
        // A table row is matched by its first column (a song's title) alone: reading whole rows of a library is slow.
        func key(_ j: Int) -> String { all[j].tableRow && all[j].label.isEmpty ? (Self.rowText(all[j].element, limit: 1).first ?? "") : all[j].label }
        guard let hit = order.prefix(5000).first(where: { key($0).lowercased().hasPrefix(lower) }) else { Tones.edge(); return }
        let old = cur
        index[pane] = hit
        announce(crossedFrom: old)
    }

    /// Music's Recently Searched heading is shelf context, separate from the items the arrows visit (macOS 27.2,
    /// 8 Nov 2026). A jump to it puts the reader just before that shelf's first item.
    package func adopt(_ element: AXUIElement, within region: AXUIElement?) -> AXUIElement? {
        guard !inVideo, rebuild(), let window = modelWindow,
              element.element(kAXWindowAttribute)?.isSame(window) == true else { return nil }
        let page = flatPage
        let lists: [(Pane, [Item])] = [(.sidebar, sidebar), (.page, page.map(\.item)), (.player, player), (.toolbar, toolbar)]
        func land(_ pane: Pane, at position: Int, in items: [Item], heading: AXUIElement? = nil) -> AXUIElement {
            navigationIntent &+= 1
            if pane == .page { catalogDrives = false }
            self.pane = pane
            index[pane] = position
            jumpedToHeading = heading == nil ? nil : navigationIntent
            Log.io("media: the reading adopted the landing, \(pane) \(heading == nil ? "" : "heading before ")item \(position + 1) of \(items.count)")
            return heading ?? items[position].element
        }

        // Walk the landing's parents once. Exact items and shelf headings take precedence over overlapping frames.
        var ancestor: AXUIElement? = element
        for _ in 0..<12 {
            guard let current = ancestor, !current.isSame(window) else { break }
            for (pane, items) in lists {
                if let position = items.firstIndex(where: { $0.element.isSame(current) }) {
                    return land(pane, at: position, in: items)
                }
            }
            if let shelf = shelves.firstIndex(where: { $0.heading?.isSame(current) == true }),
               let position = page.firstIndex(where: { $0.shelf == shelf }) {
                let heading = current.isSame(element) && current.role == "AXHeading" ? current : nil
                return land(.page, at: position, in: lists[1].1, heading: heading)
            }
            ancestor = current.element(kAXParentAttribute)
        }

        // A window spot can be a container. Adopt it only when the model's first item identifies one pane inside
        // it. Check a representative per pane so a library with thousands of rows does not require an AX walk.
        let destination = region ?? element
        let matches = lists.filter { _, items in
            var child = items.first?.element
            for _ in 0..<12 {
                guard let current = child, !current.isSame(window) else { break }
                if current.isSame(destination) { return true }
                child = current.element(kAXParentAttribute)
            }
            return false
        }
        if matches.count == 1, let (pane, items) = matches.first { return land(pane, at: 0, in: items) }
        return nil
    }

    public func switchPane(_ delta: Int) {
        guard rebuildOrQueue(retry: { [weak self] in self?.switchPane(delta) }) else { return }
        navigationIntent &+= 1
        var p = pane.rawValue
        for _ in 0..<Self.paneCount {
            p = (p + delta + Self.paneCount) % Self.paneCount
            if !items(of: Pane(rawValue: p)!).isEmpty { break }
        }
        pane = Pane(rawValue: p)!
        if pane == .sidebar, index[.sidebar] == nil, let sel = sidebar.firstIndex(where: { $0.selected }) { index[.sidebar] = sel }
        if index[pane] == nil { index[pane] = 0 }
        let name: String
        switch pane {
        case .sidebar: name = String(localized: "sidebar", comment: "An area of the Music, Podcasts or TV window")
        case .page: name = pageTitle.isEmpty ? Role.page.displayString : String(localized: "\(pageTitle) page", comment: "An area of the Music, Podcasts or TV window: %@ is the page's title")
        case .player: name = String(localized: "player", comment: "An area of the Music, Podcasts or TV window")
        case .toolbar: name = Role.toolBar.displayString
        }
        Speech.speakOnly(name)   // the area's name: the display shows its item
        announce(crossedFrom: -1, forceShelf: pane == .page)
    }

    private func announce(crossedFrom old: Int, forceShelf: Bool = false) {
        let all = items(of: pane)
        guard let i = index[pane], all.indices.contains(i) else { return }
        let item = all[i]
        var parts: [String] = []
        var pieces: [(String, [String])] = []
        if pane == .page {
            let flat = flatPage
            let s = flat[i].shelf
            let inShelf = flat.filter { $0.shelf == s }
            let pos = (flat[..<i].filter { $0.shelf == s }.count) + 1
            if forceShelf || old < 0 || !flat.indices.contains(old) || flat[old].shelf != s {
                let title = shelves[s].title
                if !title.isEmpty { parts.append("\(title), \(Phrases.items(inShelf.count))") }
            }
            pieces.append(("name", [label(item, at: i)]))
            pieces.append(("position", ["\(pos) of \(inShelf.count)"]))
        } else {
            pieces.append(("name", [item.label]))
            if item.isHeader { pieces.append(("role", ["heading"])) }
            if item.selected { pieces.append(("state", ["selected"])) }
            pieces.append(("position", ["\(i + 1) of \(all.count)"]))
        }
        // Flat media items use the same Item details policy/order as ordinary objects. Shelf context remains
        // outside the item pieces; Number in list must not be hardcoded back on here (#187, 29 Oct 2026).
        parts += Speech.arranged(pieces, by: config.presentation.verbosity(for: bundleIdentifier))
        Speech.speakItem(Speech.marked(parts), processed: true)
        Hints.schedule(hint(for: item))
    }

    private func hint(for item: Item) -> String {
        switch pane {
        case .sidebar: return item.isHeader ? String(localized: "Down moves to its places.", comment: "A hint in Music, Podcasts or TV") : String(localized: "Return goes there; Tab moves to the page.", comment: "A hint in Music, Podcasts or TV")
        case .player: return String(localized: "Return presses it; Space plays and pauses. Tab moves on.", comment: "A hint in Music, Podcasts or TV")
        case .toolbar: return String(localized: "Return presses it. Tab moves to the sidebar.", comment: "A hint in Music, Podcasts or TV")
        case .page:
            if item.play != nil { return String(localized: "Return plays it; Shift Return opens its page. Left and Right move between shelves.", comment: "A hint in Music, Podcasts or TV") }
            if item.press != nil || item.tableRow { return String(localized: "Return opens it. Left and Right move between shelves; Tab moves to the sidebar and player.", comment: "A hint in Music, Podcasts or TV") }
            return String(localized: "Left and Right move between shelves; Tab moves to the sidebar and player.", comment: "A hint in Music, Podcasts or TV")
        }
    }

    // MARK: Acting

    /// Enter: play the item when it has its own Play button (a Podcasts episode); otherwise open it (or, in the
    /// sidebar, go to the section), then read the new page. `openOnly` (Shift+Enter) always opens.
    public func activate(openOnly: Bool = false) {
        if let c = catalog, catalogDrives, pane == .page { c.openCurrent(); return }
        guard rebuildOrQueue(retry: { [weak self] in self?.activate(openOnly: openOnly) }) else { return }
        guard let item = currentItem() else { return }
        whenCurrent(item) { [weak self] in self?.press($0, openOnly: openOnly) }
    }

    /// The item with an element that still shows it. Music drops and reuses its items' elements as the page scrolls
    /// (as the App Store does), so one read before scrolling on may be gone, or now show another item: pressing it
    /// would open the wrong thing. Such an item is found again by scrolling back to where it was read.
    private func whenCurrent(_ item: Item, _ go: @escaping @MainActor (Item) -> Void) {
        let window = modelWindow
        guard canUseResult else { stop(); return }
        if pane != .page || item.tableRow || isCurrent(item) {
            guard acceptsWindow(window) else { return }
            go(item); return
        }
        guard acceptsWindow(window) else { return }
        Log.io("media: \(Log.words(String(item.label.prefix(40)))) has scrolled away; finding it again")
        resolving = true
        let capturedPage = pageID
        read(.resolve(item, bar: pageScroll?.element(kAXVerticalScrollBarAttribute)), capturedWindow: window) { [weak self] result in
            guard let self else { return }
            resolving = false
            // A numeric index or the provider's reused element cannot substitute another requested item.
            guard pageID == capturedPage, result?.built?.pageID == capturedPage else { runQueued(); return }
            apply(result?.built)
            if let found = result?.found, found.key == item.key, isCurrent(found) { go(found) }
            else { Speech.speakMessage(String(localized: "cannot find that item on the page now", comment: "Spoken message")) }
            runQueued()
        }
    }

    private func isCurrent(_ item: Item) -> Bool {
        if item.ident.isEmpty && item.desc.isEmpty { return true }   // nothing to tell it by: as read
        let e = item.element
        guard (e.string(kAXIdentifierAttribute) ?? "") == item.ident, (e.string(kAXDescriptionAttribute) ?? "") == item.desc else { return false }
        // Music's identifiers name the item ("[id=ra.6812860223,…]"); others (TV's cells) are shared by a shelf's
        // items, so the words are compared too.
        if item.ident.contains("id=") { return true }
        return item.ident.contains("shelfItem") ? Self.item(e).label == item.label : true
    }

    private func press(_ item: Item, openOnly: Bool) {
        let window = modelWindow
        guard canUseResult, acceptsWindow(window) else { return }
        if !openOnly, pane == .page, let play = item.play {
            let r = AXUIElementPerformAction(play, item.playAction as CFString)
            Log.io("media: play \(Log.words(String(item.label.prefix(50)))) → \(r.rawValue)")
            let title = item.label.components(separatedBy: ", ").prefix(2).joined(separator: ", ")
            Speech.speakText(String(localized: "playing, \(title)", comment: "Something started playing: %@ is its title"))
            confirmPlaying()
            return
        }
        let originalKeys = keyCount()
        let sidebarAlreadyOpen = pendingSidebarBody == nil && item.selected && pageTitle == item.label
            && !Self.bodySignature(shelves).isEmpty
        beginPageIntent()
        let before = signature()
        if pane == .sidebar, sidebarNavigation == .selectRow {
            selectSidebar(item, window: window, before: before, keys: originalKeys, allowAlreadyOpen: sidebarAlreadyOpen)
            return
        }
        if pane == .page { places[pageKey()] = item.key }
        if pane == .sidebar, item.press == nil, let outline = item.element.element(kAXParentAttribute) {
            guard acceptsWindow(window) else { return }
            _ = outline.set(kAXSelectedRowsAttribute, [item.element] as CFArray)
        } else if item.tableRow, let table = item.element.element(kAXParentAttribute) {
            guard acceptsWindow(window) else { return }
            _ = table.set(kAXFocusedAttribute, kCFBooleanTrue)
            guard acceptsWindow(window) else { return }
            _ = table.set(kAXSelectedRowsAttribute, [item.element] as CFArray)
            guard acceptsWindow(window) else { return }
            KeyboardGesture(identifier: "kb:enter")?.send()   // Music plays the selected song on Return
            // Said, as for a Play button (Return on a song in the library was silent, 8 Oct 2026), and checked.
            Speech.speakMessage(String(localized: "playing", comment: "Spoken message"), remember: false)
            confirmPlaying()
            return
        } else if let target = item.press ?? (item.playAction == kAXPressAction as String ? item.play : nil) {
            guard acceptsWindow(window) else { return }
            let r = AXUIElementPerformAction(target, kAXPressAction as CFString)
            Log.io("media: press \(Log.words(String(item.label.prefix(50)))) → \(r.rawValue)")
        } else {
            Speech.speakMessage(String(localized: "nothing to open", comment: "Spoken message")); return
        }
        if pane == .player {
            let session = currentSession
            let window = modelWindow
            delay(0.4) { [weak self] in
                guard let self, isCurrent(session), pane == .player, acceptsWindow(window) else { return }
                refreshPlayer(); announce(crossedFrom: -2)
            }
            return
        }
        nowPlayingBefore = playingText()
        waitForNewPage(different: before)
    }

    private func selectSidebar(_ item: Item, window: AXUIElement?, before: String, keys: Int, allowAlreadyOpen: Bool) {
        // An item TV won't open: its group headings, Library and Channels, whose cells can't be pressed. Said plainly; Return
        // there said "could not select that sidebar item", which sounded like a fault (8 Nov 2026). Not called a heading,
        // since a cell whose actions couldn't be read looks the same (Codex).
        if item.isHeader { sayCannotOpen(item); return }
        if item.press == nil { sayCannotOpen(item); return }
        guard let outline = item.sidebarOutline, let cell = item.press else {
            Speech.speakMessage(String(localized: "could not select that sidebar item", comment: "Spoken message"), remember: false); return
        }
        let body = Self.bodySignature(shelves)
        pendingSidebarBody = body
        resolving = true
        // A newer key ends the wait for TV to show the selection, so the keys queued behind it aren't held (Codex).
        let count = keyCount
        let stillWanted: @Sendable () -> Bool = { count() == keys }
        read(.selectSidebar(row: item.element, outline: outline, cell: cell, label: item.label, allowAlreadyOpen: allowAlreadyOpen,
                            stillWanted: stillWanted), capturedWindow: window) { [weak self] result in
            guard let self else { return }
            resolving = false
            guard result?.sidebarSelected == true else {
                // No page is coming from this, so nothing waits for its body any more (Codex, 8 Nov 2026).
                pendingSidebarBody = nil
                if keyCount() == keys { Speech.speakMessage(String(localized: "could not select that sidebar item", comment: "Spoken message"), remember: false) }
                runQueued(); return
            }
            if result?.sidebarAlreadyOpen == true {
                pendingSidebarBody = nil
                runQueued(); return
            }
            // Selection is not page arrival. A sidebar-derived title cannot turn old Search items into Home.
            waitForNewPage(different: before, keys: keys, requiredBodyChange: body,
                           unchangedMessage: "could not open that sidebar item")
            runQueued()
        }
    }

    private func sayCannotOpen(_ item: Item) {
        Speech.speakMessage(String(localized: "\(item.label) can't be opened", comment: "Spoken message: Return on a sidebar item the app won't open, such as a heading; %@ is the item"), remember: false)
    }

    private static func bodySignature(_ shelves: [Shelf]) -> [String] {
        shelves.flatMap { $0.items.flatMap { [$0.key, $0.label] } }
    }

    private func playerControlName(_ item: Item) -> String {
        item.label.components(separatedBy: ",").first ?? ""
    }

    private func isPlaybackToggle(_ item: Item) -> Bool {
        ["Play", "Pause", "Stop", "play", "pause", "stop"].contains(playerControlName(item))
    }

    /// Space: play the item when it can be played; otherwise the app's own play and pause.
    public func playOrPause(_ g: KeyboardGesture) {
        guard rebuildOrQueue(retry: { [weak self] in self?.playOrPause(g) }) else { return }
        playbackRequest = UUID()
        // Something already playing: Space pauses it, whatever the cursor is on. On an episode row it pressed the
        // row's own Play again and said "playing" while nothing changed (Podcasts, 28 Oct 2026); the player's Pause
        // was only reached from the player pane.
        refreshPlayer()
        let playerPlaying = (playerRoot?.string(kAXIdentifierAttribute) ?? "").contains("isPlaying=true")
            || player.contains { ["pause", "stop"].contains(playerControlName($0).lowercased()) }
        if pane == .page, !playerPlaying, let item = currentItem(), item.play != nil {
            whenCurrent(item) { found in
                guard let play = found.play, self.acceptsWindow(self.modelWindow) else { return }
                _ = AXUIElementPerformAction(play, found.playAction as CFString)
                Speech.speakMessage(String(localized: "playing", comment: "Spoken message"), remember: false)
            }
            return
        }
        // (Live radio has Stop where other things have Pause.)
        if let toggle = player.first(where: isPlaybackToggle) {
            guard acceptsWindow(modelWindow) else { return }
            let r = AXUIElementPerformAction(toggle.element, kAXPressAction as CFString)
            Log.io("media: play/pause \(Log.words(toggle.label)) → \(r.rawValue)")
            // Say what was pressed: Music takes a moment to change its button, and reading it straight away said
            // "paused" as playback started (7 Oct 2026). Checked again after, and corrected only if it differs.
            let pressedPlay = playerControlName(toggle).lowercased() == "play"
            let pressedStop = playerControlName(toggle).lowercased() == "stop"
            Speech.speakMessage(pressedPlay ? String(localized: "playing", comment: "Spoken message") : pressedStop ? String(localized: "stopped", comment: "Spoken message") : String(localized: "paused", comment: "Spoken message"), remember: false)
            let session = currentSession
            let window = modelWindow
            let playback = playbackRequest
            delay(2.0) { [weak self] in
                guard let self, isCurrent(session), playbackRequest == playback, acceptsWindow(window) else { return }
                refreshPlayer()
                let now = player.first(where: isPlaybackToggle).map { playerControlName($0).lowercased() } ?? ""
                let playing = now == "pause" || now == "stop"
                if !now.isEmpty, playing != pressedPlay { Speech.speakMessage(playing ? String(localized: "playing", comment: "Spoken message") : String(localized: "paused", comment: "Spoken message"), remember: false) }
            }
            return
        }
        Log.io("media: no play/pause in the player (\(Log.words(String(describing: player.map(\.label).prefix(4))))); Space to the app")
        g.send()
    }

    /// Return in the app's search field: the search runs; when the results replace the page, read them, and the
    /// arrows are the page's again (Music and Podcasts said nothing, and the first Down read the old page).
    public func afterSearch(term: String = "") {
        guard synchronizedWindow() != nil else { return }
        beginPageIntent()
        let before = signature()
        pane = .page
        catalogSearch(term: term)
        waitForNewPage(different: before, tries: Self.searchPageTries, focusPage: true)
    }

    // MARK: The catalog (Catalog.swift; on for everyone from build 23, the developer switch `flatView` until then)

    /// The catalog's answers for the latest search: the page's host while its results are up, instead of the
    /// app's own results page.
    private var catalog: Catalog?
    private var catalogRequest = UUID()
    /// The catalog's list has the keys (the module gives it the arrows even while the search field has the focus).
    public private(set) var catalogDrives = false
    /// The term the catalog's list answers, while it has the keys.
    public var catalogTerm: String? { catalogDrives ? catalog?.term : nil }
    /// The page just asked for by name: its title is not said again when it comes.
    private var openingTitle = ""

    private func catalogSearch(term raw: String) {
        guard let kind = Catalog.kind(for: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) else { return }
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { Log.io("catalog: no term to search for"); return }
        catalog?.cancel()
        let request = UUID(); catalogRequest = request
        // The catalog survives opening an entry and Back; its own cancellation retires a search, while the
        // current media session still gates every callback/action after leaving the app.
        let c = Catalog(kind: kind, term: term, open: { [weak self] e in
                            guard let self, canUseResult, catalogRequest == request else { return }; openCatalogEntry(e)
                        },
                        fallBack: { [weak self] why in
                            guard let self, canUseResult, catalogRequest == request else { return }
                            if why != "nothing found" { Speech.speakMessage(String(localized: "The catalog did not answer: \(why). Reading the page.", comment: "Spoken message")) }
                            catalog = nil; catalogDrives = false
                            // The page may already be up and unspoken: read it now.
                            let flat = flatPage
                            if !flat.isEmpty { Speech.speakMessage(pageTitle.isEmpty ? Role.page.displayString : pageTitle); land(on: nil) }
                        })
        catalog = c; catalogDrives = true
        c.search()
    }
    private func openCatalogEntry(_ e: Catalog.Entry) {
        guard canUseResult, acceptsWindow(modelWindow) else { return }
        beginPageIntent()
        let before = signature()
        catalogDrives = false
        NSWorkspace.shared.open(e.url)
        Log.io("catalog: opening \"\(Log.words(e.name.prefix(40).description))\"")
        Speech.speakMessage(String(localized: "Opening \(e.name)", comment: "Spoken message"))
        openingTitle = e.name
        waitForNewPage(different: before, tries: Self.searchPageTries)
    }
    /// Escape from an opened entry lands on the results page again: the catalog's list is back.
    private func catalogBack() { if catalog != nil { catalogDrives = true } }

    /// Escape: back a page.
    public func back() {
        guard let window = synchronizedWindow() else { return }
        beginPageIntent()
        let before = signature()
        catalogBack()
        // Podcasts: a Back button in the toolbar. Music and TV: Controls > Back (Command+[), disabled at the top.
        if let backButton = window.elements(kAXChildrenAttribute).first(where: { $0.role == "AXToolbar" })?.elements(kAXChildrenAttribute)
               .first(where: { $0.string(kAXDescriptionAttribute) == "Back" || $0.string(kAXIdentifierAttribute) == "BackButton" }) {
            if (backButton.attr(kAXEnabledAttribute) as? Bool) == false { Speech.speakMessage(String(localized: "no previous page", comment: "Spoken message"), remember: false); return }
            guard acceptsWindow(window) else { return }
            _ = AXUIElementPerformAction(backButton, kAXPressAction as CFString)
        } else if let item = MenuPath.find(["Controls", "Back"], pid: pid) ?? MenuPath.find(["Go", "Back"], pid: pid) {
            if (item.attr(kAXEnabledAttribute) as? Bool) == false { Speech.speakMessage(String(localized: "no previous page", comment: "Spoken message"), remember: false); return }
            guard acceptsWindow(window) else { return }
            _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
        } else {
            guard acceptsWindow(window) else { return }
            KeyboardGesture(identifier: "kb:command+[")?.send()
        }
        waitForNewPage(different: before, tries: 5, goingBack: true)
    }

    /// After asking to play: make sure it did. A subscribers-only episode in Podcasts said "playing" and stayed
    /// silent (7 Oct 2026). The player says whether it plays (Podcasts' "…isPlaying=true", or a Pause button).
    private func confirmPlaying() {
        let session = currentSession
        let window = modelWindow
        let playback = UUID(); playbackRequest = playback
        delay(1.5) { [weak self] in
            guard let self, isCurrent(session), playbackRequest == playback, acceptsWindow(window) else { return }
            refreshPlayer()
            let playing = (playerRoot?.string(kAXIdentifierAttribute) ?? "").contains("isPlaying=true")
                || player.contains { playerControlName($0).lowercased() == "pause" }
            if !playing {
                Log.io("media: asked to play, but the player is not playing")
                Speech.speakMessage(String(localized: "not playing; it may need a subscription or a download", comment: "Spoken message"))
            }
        }
    }

    private var nowPlayingBefore = ""
    private var playbackRequest = UUID()
    /// What the player's information area says, or "" when nothing is playing.
    private func playingText() -> String {
        let t = player.first { $0.press == nil }?.label ?? ""
        return t == "Nothing playing" ? "" : t
    }

    public func nowPlaying() {
        guard synchronizedWindow() != nil else { return }
        if playerRoot == nil {
            refresh { [weak self] in self?.sayNowPlaying() }
        } else { refreshPlayer(); sayNowPlaying() }
    }

    private func sayNowPlaying() { Speech.speakText(player.first { $0.press == nil }?.label ?? String(localized: "nothing playing", comment: "Spoken message")) }

    /// Where the user was on each page, so Back lands on the item that was opened.
    /// (The item's key, not its place in the list: the page is read again from the top when it comes back, and the
    /// item may be further down than that first read reaches.)
    private var places: [String: String] = [:]
    private func pageKey() -> String { pageTitle + "|" + (shelves.first?.title ?? "") + "|" + (flatPage.first?.item.label.prefix(40).description ?? "") }

    private func signature() -> String { (shelves.first?.title ?? "") + "|" + (flatPage.first?.item.label ?? "") + "|" + pageTitle }
    private func signature(of b: Built) -> String { (b.shelves.first?.title ?? "") + "|" + (b.shelves.first?.items.first?.label ?? "") + "|" + b.pageTitle }

    /// On a page come back to: the item that was opened from it, reading further down the page until it is reached.
    private func land(on key: String?, rounds: Int = 12) {
        let flat = flatPage
        if let key, let i = flat.firstIndex(where: { $0.item.key == key }) {
            index[.page] = i
        } else if key != nil, rounds > 0, pageScroll != nil {
            loadMore(then: { [weak self] in self?.land(on: key, rounds: rounds - 1) },
                     nothing: { [weak self] in self?.land(on: nil) })
            return
        } else {
            index[.page] = 0
        }
        announce(crossedFrom: -1, forceShelf: true)
    }

    /// After a press: when the page has changed, read where it went (its title, first shelf and item).
    private func waitForNewPage(different before: String, tries: Int = 8, goingBack: Bool = false, focusPage: Bool = false,
                                generation: UUID? = nil, keys: Int? = nil, requiredBodyChange: [String]? = nil,
                                unchangedMessage: String? = nil) {
        let session = generation ?? currentSession
        let window = modelWindow
        let originalKeys = keys ?? keyCount()
        delay(0.35) { [weak self] in
            guard let self, isCurrent(session), acceptsWindow(window) else { return }
            read(.build(keepSidebar: false, detectVideo: !goingBack), capturedWindow: window) { [weak self] result in
            guard let self, isCurrent(session), let result else { return }
            if result.video {
                inVideo = true
                guard keyCount() == originalKeys else { return }
                Speech.speakMessage(String(localized: "video playing. Space plays and pauses; Escape leaves the video", comment: "Spoken message"))
                return
            }
            guard let built = result.built else { return }
            // A page still loading (no shelves yet, 7 Oct 2026): wait for it, rather than read an empty page.
            let bodyPending = requiredBodyChange.map { Self.bodySignature(built.shelves) == $0 || built.shelves.allSatisfy { $0.items.isEmpty } } ?? false
            if signature(of: built) == before || (built.shelves.isEmpty && tries > 0) || bodyPending {
                if tries > 0 { waitForNewPage(different: before, tries: tries - 1, goingBack: goingBack, focusPage: focusPage,
                                              generation: session, keys: originalKeys, requiredBodyChange: requiredBodyChange,
                                              unchangedMessage: unchangedMessage) }
                else if keyCount() != originalKeys {
                    // Newer keys took over: a sidebar wait (the only one with a required body) ends here (Codex).
                    if requiredBodyChange != nil { pendingSidebarBody = nil }
                    return
                }
                else if let unchangedMessage {
                    // Given up: the sidebar's wait for a new body ends too, or later refreshes stay held for it (Codex,
                    // 8 Nov 2026).
                    pendingSidebarBody = nil
                    Speech.speakMessage(unchangedMessage, remember: false)
                }
                else if goingBack { Speech.speakMessage(String(localized: "no previous page", comment: "Spoken message"), remember: false) }
                else {
                    // No new page: a song or episode that plays when opened. Say so, from the player.
                    refreshPlayer()
                    let now = playingText()
                    if !now.isEmpty, now != nowPlayingBefore { Speech.speakText(String(localized: "playing, \(now)", comment: "Something started playing: %@ is its title")) }
                }
                return   // nothing changed (an item that only plays): nothing to say
            }
            apply(built)
            // Later user navigation owns the pane/cursor. The new snapshot is still useful, but a slow page
            // result must not move focus or announce over a more recent key (including arrival retry chains).
            guard keyCount() == originalKeys else { return }
            pane = .page
            // After a search the keyboard is still in the search field, where the arrows are the field's: give it to
            // the results, so Down reads them.
            if focusPage, let first = flatPage.first?.item.element {
                guard acceptsWindow(window) else { return }
                if first.set(kAXFocusedAttribute, kCFBooleanTrue) != .success {
                    guard acceptsWindow(window) else { return }
                    _ = pageScroll?.set(kAXFocusedAttribute, kCFBooleanTrue)
                }
            }
            // The catalog's list answered this search and is being read: the app's own results page stays unspoken.
            if focusPage, catalogDrives { return }
            let announced = openingTitle; openingTitle = ""
            if pageTitle != announced { Speech.speakMessage(pageTitle.isEmpty ? Role.page.displayString : pageTitle) }
            land(on: places[pageKey()])
            }
        }
    }
}


// (For the tests: in an extension, so the memberwise initialisers above stay.)
public extension MediaView.Item {
    nonisolated init(label: String, element: AXUIElement, ident: String = "", desc: String = "") {
        self.init(label: label, element: element, press: nil, play: nil, ident: ident, desc: desc)
    }
}
public extension MediaView.Shelf {
    nonisolated init(title: String, items: [MediaView.Item]) { self.init(title: title, items: items, top: nil) }
}
