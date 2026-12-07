// SPDX-License-Identifier: GPL-3.0-or-later
// The status menus (Windows: the notification area, Windows+B), as a spoken list.
// Option+B gathers every application's menu bar extras (Control Center's Wi-Fi,
// battery and clock, other apps' items, TurnOver's own) in screen order, left to
// right. Enter presses the item and its menu is read as any menu is. TurnOver's
// own item opens the spoken TurnOver menu: TurnOver never makes accessibility calls
// into its own process, which would block its main thread.
//
// The system's Control-F8 ("move focus to status menus") moved nothing when
// measured on 1 Oct 2026, which is why TurnOver lists them itself.
import Foundation
import AppKit
import ApplicationServices
import IOKit.ps

public enum StatusMenus {
    /// The status item just opened from the list: its menu carries no name of its own ("a VPN app's menu").
    public static var lastOpened: (String, Date)?
    nonisolated struct Extra: @unchecked Sendable {
        let element: AXUIElement
        /// The host that published the item, also used to track it across overflow refreshes.
        let pid: pid_t
        let name: String
        let x: Double
        /// The system's own items carry one ("com.apple.menuextra.clock"); most apps' items carry none.
        let identifier: String?
        let overflow: Overflow?
        var fromAgentWindow = false
        var sourcePID: pid_t? = nil
    }

    nonisolated enum Overflow: Sendable {
        case show, hide

        private static let labels: (show: Set<String>, hide: Set<String>) = {
            // MenuBarAgent publishes localized descriptions for this toggle. Only use
            // them for that process, since an ordinary app may name its item anything.
            let url = URL(fileURLWithPath: "/System/Library/CoreServices/MenuBarAgent.app/Contents/Resources/MenuBarCore.loctable")
            let table = (try? Data(contentsOf: url)).flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil)
            } as? [String: [String: String]]
            let locales = (table ?? [:]).values
            return (
                Set(locales.compactMap { $0["menuBar.showOverflowItemsAccessibilityLabel"] } + ["Show Hidden Menu Bar Items"]),
                Set(locales.compactMap { $0["menuBar.hideOverflowItemsAccessibilityLabel"] } + ["Hide Menu Bar Items"])
            )
        }()

        static func matching(_ label: String) -> Self? {
            if labels.show.contains(label) { return .show }
            if labels.hide.contains(label) { return .hide }
            return nil
        }
    }

    /// The item currently selected in the old row, or the first revealed item
    /// when the cursor is still on the control that opened the overflow.
    static func refreshedSelection(old: [Extra], new: [Extra], selected: Int, toggle: Extra) -> Int {
        if selected == old.count { return new.count }  // TurnOver's own item
        guard old.indices.contains(selected) else { return 0 }
        let current = old[selected]
        if sameItem(current, toggle), toggle.overflow == .show,
           let first = firstRevealed(old: old, new: new) { return first }
        return new.firstIndex { sameItem($0, current) } ?? min(selected, new.count)
    }

    private static func firstRevealed(old: [Extra], new: [Extra]) -> Int? {
        new.firstIndex { item in item.overflow == nil && !old.contains { sameItem($0, item) } }
    }

    private static func sameRow(_ previous: [Extra], _ new: [Extra]) -> Bool {
        previous.count == new.count && zip(previous, new).allSatisfy { sameItem($0.0, $0.1) }
    }

    private static func sameItem(_ first: Extra, _ second: Extra) -> Bool {
        guard first.pid == second.pid else { return false }
        if first.overflow != nil, second.overflow != nil { return true }
        if let id = first.identifier, id == second.identifier { return true }
        return CFEqual(first.element, second.element)
    }

    private final class OverflowRequest {
        let toggle: Extra
        let old: [Extra]
        let direction: Overflow
        let deadline = ContinuousClock.now + .seconds(4)
        var candidate: [Extra]?
        let isCurrent: @MainActor () -> Bool
        let refreshed: @MainActor ([Extra]) -> Void

        init(toggle: Extra, old: [Extra], direction: Overflow, isCurrent: @escaping @MainActor () -> Bool,
             refreshed: @escaping @MainActor ([Extra]) -> Void) {
            self.toggle = toggle
            self.old = old
            self.direction = direction
            self.isCurrent = isCurrent
            self.refreshed = refreshed
        }
    }

    private static var pendingOverflow: OverflowRequest?

    /// Press and reread outside the keyboard decision. The agent can take about a
    /// second to reveal the row. Apply the result only to the menu that issued the press.
    static func toggleOverflow(
        _ toggle: Extra, from old: [Extra], isCurrent: @escaping @MainActor () -> Bool,
        refreshed: @escaping @MainActor ([Extra]) -> Void
    ) {
        guard let direction = toggle.overflow else { return }
        if let pendingOverflow, accepts(pendingOverflow) { return }
        let request = OverflowRequest(toggle: toggle, old: old, direction: direction, isCurrent: isCurrent, refreshed: refreshed)
        pendingOverflow = request
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if pendingOverflow === request {
                pendingOverflow = nil
                Log.io("status menus: overflow refresh expired")
            }
        }
        prepareOverflow(request)
    }

    private static func prepareOverflow(_ request: OverflowRequest) {
        guard accepts(request) else { return }
        let pid = request.toggle.pid
        // Read the current toggle before pressing. If an earlier request
        // revealed the items late, another press would hide them again.
        DispatchQueue.global(qos: .userInitiated).async {
            let liveToggle = NSRunningApplication(processIdentifier: pid)
                .flatMap { extras(of: $0).first { $0.overflow != nil } }
            DispatchQueue.main.async {
                guard accepts(request) else { return }
                guard let liveToggle else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { prepareOverflow(request) }
                    return
                }
                guard liveToggle.overflow == request.direction else {
                    readOverflow(request)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = AXUIElementPerformAction(liveToggle.element, kAXPressAction as CFString)
                    DispatchQueue.main.async {
                        Log.io("status menus: overflow press returned \(result.rawValue)")
                        readOverflow(request)
                    }
                }
            }
        }
    }

    private static func accepts(_ request: OverflowRequest) -> Bool {
        guard pendingOverflow === request else { return false }
        if request.isCurrent(), ContinuousClock.now < request.deadline { return true }
        pendingOverflow = nil
        return false
    }

    private static func readOverflow(_ request: OverflowRequest) {
        guard accepts(request) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let row = gather()
            DispatchQueue.main.async {
                guard accepts(request) else { return }
                let stateChanged = row.contains {
                    $0.pid == request.toggle.pid && $0.overflow != nil && $0.overflow != request.direction
                }
                if stateChanged, request.direction == .hide || firstRevealed(old: request.old, new: row) != nil {
                    let stable = request.candidate.map { sameRow($0, row) } ?? false
                    let keptVisibleItems = request.direction == .show && request.old.allSatisfy { oldItem in
                        row.contains { sameItem(oldItem, $0) }
                    }
                    if keptVisibleItems || stable {
                        pendingOverflow = nil
                        Log.io("status menus: overflow refreshed from \(request.old.count) to \(row.count) items")
                        request.refreshed(row)
                        return
                    }
                    request.candidate = row
                } else {
                    request.candidate = nil
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { readOverflow(request) }
            }
        }
    }

    /// The names, in order, for tests.
    public static func names() -> [String] { gather().map(\.name) }

    /// The processes that host the system's own items (the clock, Control Centre, battery, Wi-Fi): MenuBarAgent on
    /// macOS 27.2 (measured 23 Oct 2026), Control Centre and SystemUIServer on earlier systems.
    nonisolated static let systemHosts = ["com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"]

    /// One of the system's items by its identifier ("com.apple.menuextra.clock"). Only the system hosts are asked,
    /// each with the quarter-second timeout, so a slow third-party app cannot hold the key up: until 23 Oct 2026
    /// only Control Centre's own process was asked, and on macOS 27.2 it answers no value for its extras bar.
    static func find(identifier: String) -> Extra? {
        for bundle in systemHosts {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) {
                if let extra = extras(of: app).first(where: { $0.identifier == identifier }) { return extra }
            }
        }
        return nil
    }

    nonisolated static func gather() -> [Extra] {
        let me = getpid()
        // Web content processes never own status items and answer slowly; everything else is asked at once.
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != me && !($0.bundleIdentifier ?? "").hasPrefix("com.apple.WebKit")
        }
        let found = Locked([[Extra]](repeating: [], count: apps.count))
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let items = extras(of: apps[i])
            // Store this app's result in one lock acquisition so parallel reads cannot lose another app's items.
            found.lock.withLock { found.unsafeValue[i] = items }
        }
        let sorted = found.value.flatMap { $0 }.sorted { $0.x < $1.x }
        // The same accessibility object may also have been exposed by the app's own extras bar.
        return sorted.filter { item in
            !item.fromAgentWindow || !sorted.contains { !$0.fromAgentWindow && CFEqual($0.element, item.element) }
        }
    }

    /// One application's items in its extras bar, each call given a quarter of a second.
    nonisolated static func extras(of app: NSRunningApplication) -> [Extra] {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        let isAgent = app.bundleIdentifier == "com.apple.MenuBarAgent"
        var mine: [Extra] = []
        if let bar = ax.element("AXExtrasMenuBar") {
            // Each element keeps the timeout it was given: the bar and its items too, or a hung app costs 2 s apiece.
            AXUIElementSetMessagingTimeout(bar, 0.25)
            for outer in bar.elements(kAXChildrenAttribute) where outer.pid != getpid() {
                AXUIElementSetMessagingTimeout(outer, 0.25)
                let item = statusItem(in: outer)
                guard item.pid != getpid() else { continue }
                var x = 0.0
                if let v = item.attr(kAXPositionAttribute), CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() {
                    var p = CGPoint.zero
                    axValue(v, .cgPoint, &p)
                    x = p.x
                }
                let identifier = item.string(kAXIdentifierAttribute) ?? outer.string(kAXIdentifierAttribute)
                let overflow = isAgent
                    ? [kAXDescriptionAttribute, kAXTitleAttribute].lazy.compactMap { item.string($0) }.compactMap(Overflow.matching).first
                    : nil
                let source = isAgent ? AXApplicationOwner(pid: item.pid, agentPID: app.processIdentifier) : nil
                let name = name(of: item, app: app, companionName: source?.name)
                mine.append(Extra(element: item, pid: app.processIdentifier, name: name, x: x,
                                  identifier: identifier, overflow: overflow, sourcePID: source?.pid))
            }
        }
        if isAgent { mine += agentItems(of: ax, app: app, existing: mine) }
        return mine
    }

    /// MenuBarAgent can expose an unlabelled holder with a labelled child.
    package nonisolated static func statusItem(in outer: AXUIElement) -> AXUIElement {
        func hasLabel(_ item: AXUIElement) -> Bool {
            !((item.string(kAXDescriptionAttribute) ?? "").isEmpty && (item.string(kAXTitleAttribute) ?? "").isEmpty)
        }
        guard !hasLabel(outer) else { return outer }
        return outer.elements(kAXChildrenAttribute).first { $0.pid != getpid() && hasLabel($0) } ?? outer
    }

    package nonisolated struct AgentSlot {
        package let element: AXUIElement
        package let frame: CGRect
    }

    private nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        let attrs = element.attrs([kAXPositionAttribute, kAXSizeAttribute])
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard axValue(attrs[kAXPositionAttribute], .cgPoint, &origin),
              axValue(attrs[kAXSizeAttribute], .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    // The agent exposes pressable app buttons and application placeholders inside slot groups.
    // Discover both roles in every dialog. Window order is not part of the AX API.
    package nonisolated static func agentSlots(in ax: AXUIElement)
        -> (buttons: [AgentSlot], placeholders: [AgentSlot]) {
        var buttons: [AgentSlot] = []
        var placeholders: [AgentSlot] = []
        for window in ax.elements(kAXWindowsAttribute) {
            AXUIElementSetMessagingTimeout(window, 0.25)
            guard window.string(kAXSubroleAttribute) == kAXDialogSubrole else { continue }
            for slot in window.elements(kAXChildrenAttribute) {
                AXUIElementSetMessagingTimeout(slot, 0.25)
                let children = slot.elements(kAXChildrenAttribute)
                guard let bounds = frame(of: slot) else { continue }
                for child in children {
                    // The agent can return an element served by another application.
                    guard child.pid != getpid() else { continue }
                    AXUIElementSetMessagingTimeout(child, 0.25)
                    let role = child.role
                    let candidate = AgentSlot(element: child, frame: bounds)
                    switch role {
                    case kAXButtonRole:
                        if !buttons.contains(where: { $0.frame == bounds && CFEqual($0.element, child) }) { buttons.append(candidate) }
                    case kAXApplicationRole:
                        if !placeholders.contains(where: { $0.frame == bounds && CFEqual($0.element, child) }) { placeholders.append(candidate) }
                    default: break
                    }
                }
            }
        }
        return (buttons, placeholders)
    }

    /// Distinct slots can share a left edge or overlap during overflow. An owner must be the
    /// only candidate for this button and this button must be the only candidate for that owner.
    package nonisolated static func companionIndex(for buttonIndex: Int, buttons: [CGRect], placeholders: [CGRect]) -> Int? {
        func sameSlot(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 1 && abs(a.maxX - b.maxX) <= 1
                && abs(a.minY - b.minY) <= 1 && abs(a.maxY - b.maxY) <= 1
        }
        let matches = placeholders.indices.filter { sameSlot(buttons[buttonIndex], placeholders[$0]) }
        guard matches.count == 1, let match = matches.first,
              buttons.filter({ sameSlot($0, placeholders[match]) }).count == 1 else { return nil }
        return match
    }

    nonisolated static func agentItems(of ax: AXUIElement, app: NSRunningApplication, existing: [Extra]) -> [Extra] {
        let slots = agentSlots(in: ax)
        let buttonFrames = slots.buttons.map(\.frame)
        let placeholderFrames = slots.placeholders.map(\.frame)
        let toggle = existing.first { $0.overflow != nil }
        let toggleFrame = toggle.flatMap { frame(of: $0.element) }
        var found: [Extra] = []
        for (index, slot) in slots.buttons.enumerated() {
            let button = slot.element
            if toggle?.overflow == .show, let toggleFrame, slot.frame.minX < toggleFrame.maxX { continue }
            if found.contains(where: { CFEqual($0.element, button) }) { continue }

            // On macOS 27.2 an AXButton can carry the source application's PID even when
            // accessed through MenuBarAgent (stablebox/StableBar#372, 28 Oct 2026).
            let source = AXApplicationOwner(pid: button.pid, agentPID: app.processIdentifier)
            let companion = companionIndex(for: index, buttons: buttonFrames, placeholders: placeholderFrames)
                .map { slots.placeholders[$0].element }
            let companionSource = companion.flatMap { AXApplicationOwner(pid: $0.pid, agentPID: app.processIdentifier) }
            // A foreign button with an unresolved PID must not be assigned to a different registered app.
            let usesCompanion = button.pid <= 0 || button.pid == app.processIdentifier
            let ownerName = source?.name ?? (usesCompanion
                ? companionSource?.name ?? cleanLabel(companion?.string(kAXTitleAttribute)) : nil)
            let name = name(of: button, app: app, companionName: ownerName)
            // TurnOver separately supplies its own menu. An agent-hosted copy can still be
            // exposed with the agent's PID; skip it when the owner name identifies our item.
            if source == nil, let me = NSRunningApplication.current.localizedName,
               ownerName == me || name == me || name.hasPrefix(me + ",") {
                continue
            }
            found.append(Extra(element: button, pid: app.processIdentifier, name: name, x: slot.frame.minX,
                               identifier: nil, overflow: nil, fromAgentWindow: true, sourcePID: source?.pid))
        }
        return found
    }

    private nonisolated struct AXApplicationOwner {
        let pid: pid_t
        let name: String

        init?(pid: pid_t, agentPID: pid_t) {
            guard pid > 0, pid != agentPID,
                  let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier,
                  !systemHosts.contains(bundle), let name = cleanLabel(app.localizedName) else { return nil }
            self.pid = pid
            self.name = name
        }
    }

    /// A spoken name: the item's label, else its owner's name, with the tooltip when it says more ("a Bluetooth device, Disconnected").
    /// 22 Nov 2026, issue 298: the item's value follows its name, as VoiceOver says it ("Battery, 100%, charging"); the
    /// battery item said no level because only the label was read. With no value, the battery says what the power
    /// source says (GlobalCommands.batteryText).
    public nonisolated static func name(of item: AXUIElement, app: NSRunningApplication) -> String {
        name(of: item, app: app, companionName: nil)
    }

    package nonisolated static func name(of item: AXUIElement, app: NSRunningApplication, companionName: String?) -> String {
        let base = labelName(of: item, app: app, companionName: companionName)
        // Words only: a bare number (a third-party item's 0 or 1) would be said as a meaningless "Name, 1".
        var value = (item.attr(kAXValueAttribute) as? String) ?? ""
        value = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: ", ")
        // 25 Nov 2026, issue 298: measured on macOS 27.2 with the battery at 100 percent on mains power, and `pmset -g batt`
        // saying "100%; charged": the menu bar's battery item still gave the value "100%, charging". So its own state
        // word is not trusted when the power source says the battery is charged and on power; the level is kept and
        // the shared "charged, on power" words replace the state.
        if (item.string(kAXIdentifierAttribute) ?? "").hasSuffix(".battery") {
            let power = batteryPowerState()
            value = batteryItemValue(raw: value, chargedOnPower: power.chargedOnPower,
                                     chargedWords: String(localized: "charged, on power", comment: "The battery"))
        }
        if value.isEmpty, (item.string(kAXIdentifierAttribute) ?? "").hasSuffix(".battery") { value = GlobalCommands.batteryText() }
        guard !value.isEmpty, !base.localizedCaseInsensitiveContains(value) else { return base }
        return "\(base), \(value)"
    }

    /// The battery item's spoken value: the item's own text, unless the power source says the battery is charged and
    /// on mains power, when the item's level is followed by `chargedWords` instead of the item's own state word. An
    /// item with no level of its own is left alone: an empty one falls back to the power source's words in `name`.
    public nonisolated static func batteryItemValue(raw: String, chargedOnPower: Bool, chargedWords: String) -> String {
        guard chargedOnPower else { return raw }
        let first = raw.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let level = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard level.contains(where: { $0.isNumber }) else { return raw }
        return "\(level), \(chargedWords)"
    }

    /// The power source's percent, and whether it says charged while on mains power.
    public nonisolated static func batteryPowerState() -> (percent: Int?, chargedOnPower: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
              let first = list.first,
              let desc = IOPSGetPowerSourceDescription(info, first)?.takeUnretainedValue() as? [String: Any] else { return (nil, false) }
        let current = desc[kIOPSCurrentCapacityKey] as? Int
        let max = desc[kIOPSMaxCapacityKey] as? Int ?? 100
        var percent: Int? = nil
        if let current, max > 0 { percent = current * 100 / max }
        let charged = desc[kIOPSIsChargedKey] as? Bool ?? false
        let onPower = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
        return (percent, charged && onPower)
    }

    private nonisolated static func cleanLabel(_ label: String?) -> String? {
        let text = (label ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–")))
        return text.isEmpty || text.lowercased() == "menu" ? nil : text
    }

    private nonisolated static func labelName(of item: AXUIElement, app: NSRunningApplication, companionName: String?) -> String {
        let help = cleanLabel(item.string(kAXHelpAttribute))?.replacingOccurrences(of: "\n", with: ", ")
        if let label = cleanLabel(item.string(kAXDescriptionAttribute)) ?? cleanLabel(item.string(kAXTitleAttribute)) {
            if let help, !help.hasPrefix(label) { return "\(label), \(help)" }
            return label
        }
        // No label at all (Control Center's items on macOS 26.5: every one was "Control Center", a tester, 8 Oct 2026):
        // the identifier's last part, as words ("com.apple.menuextra.battery" → "battery").
        if let id = item.string(kAXIdentifierAttribute) ?? item.element(kAXParentAttribute)?.string(kAXIdentifierAttribute),
           let last = id.split(separator: ".").last, !last.isEmpty, last.count < 40 {
            var words = ""
            for c in last { if c.isUppercase, !words.isEmpty { words += " " }; words.append(c == "_" || c == "-" ? " " : c) }
            let w = words.lowercased()
            if let help { return "\(w), \(help)" }
            return w
        }
        if let companionName {
            if let help, !help.hasPrefix(companionName) { return "\(companionName), \(help)" }
            return companionName
        }
        let owner: String
        switch app.bundleIdentifier ?? "" {
        case "com.apple.TextInputMenuAgent": owner = "Input menu"
        case "com.apple.MenuBarAgent": owner = "System item"
        default: owner = app.localizedName ?? "Item"
        }
        return help.map { "\(owner), \($0)" } ?? owner
    }

    /// An unsuccessful AX reply is only a failure if no menu opened during the attempt.
    public static func shouldReportOpenFailure(menuStartBeforePress: Date, latestMenuStart: Date,
                                              isMenuOpen: Bool) -> Bool {
        latestMenuStart == menuStartBeforePress && !isMenuOpen
    }

    static func press(_ item: Extra) {
        // The agent can publish a button owned by another process. Keep observing the host
        // as before and also listen to the button's verified owner for menu notifications.
        AXHandler.shared.observe(item.pid)
        if let source = item.sourcePID { AXHandler.shared.observe(source) }
        let name = item.name
        lastOpened = (name, Date())
        let menuStartBeforePress = AXHandler.shared.lastMenuStart
        let result = AXUIElementPerformAction(item.element, kAXPressAction as CFString)
        Log.io("status menus: press \"\(Log.words(name))\" → \(result.rawValue)")
        guard result != .success else { return }
        // macOS 27.2, 15 Nov 2026: AXPress returned cannotComplete, then the status menu
        // opened 2 ms later and closed before this check. Remember the opening, not just
        // whether a menu is still open; capture before AXPress, which can deliver callbacks.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if shouldReportOpenFailure(menuStartBeforePress: menuStartBeforePress,
                                       latestMenuStart: AXHandler.shared.lastMenuStart,
                                       isMenuOpen: AXHandler.shared.isMenuOpen) {
                Speech.speakMessage(String(localized: "could not open \(name)", comment: "A menu could not be opened: %@ is its name"))
            }
        }
    }

    public static func openList() {
        let extras = gather()
        let fromWindows = extras.filter(\.fromAgentWindow).count
        Log.io("status menus: \(extras.count) items, \(fromWindows) from the menu bar agent's windows")
        TurnOverMenu.shared.openList("Status menus", items: listItems(extras))
    }

    private static func listItems(_ extras: [Extra]) -> [MenuItem] {
        var items = extras.map { e in
            if e.overflow != nil {
                return MenuItem(verbatim: e.name, .select {
                    let menu = TurnOverMenu.shared
                    let generation = menu.listGeneration
                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    toggleOverflow(e, from: extras, isCurrent: {
                        menu.isOpen && menu.listGeneration == generation
                            && NSWorkspace.shared.frontmostApplication?.processIdentifier == front
                    }, refreshed: { row in
                        menu.refreshList(generation: generation, items: listItems(row)) { selected in
                            refreshedSelection(old: extras, new: row, selected: selected, toggle: e)
                        }
                    })
                })
            }
            return MenuItem(verbatim: e.name, .action {
                press(e)
            })
        }
        // TurnOver's own item, at the right of the others it sits beside.
        items.append(MenuItem("TurnOver", .action { DispatchQueue.main.async { TurnOverMenu.shared.open() } }))
        return items
    }
}
