// SPDX-License-Identifier: GPL-3.0-or-later
// Menus (NVDA reads menus by their focus events; macOS menus need more help).
//
// Measured on Word, 1 Oct 2026: menu items chosen through AXPress report success
// and do nothing; Return and Escape re-posted by TurnOver are ignored by menu-bar
// menus, while the real keys work; pressing a menu-bar title through AXPress
// opens its menu; an open menu has a size, a closed one is 0 × 0; the
// highlighted item is reported through AXSelectedChildrenChanged.
//
// So: Control-F2 opens the application menu itself (no keyboard mode to guess
// at), arrows and letters are scripts that re-post the key and speak the
// highlighted item, Return, Space and Escape go through untouched and the menu
// is watched until it closes, when the real focus is read again.
import Foundation
import AppKit
import ApplicationServices
import TurnOverAX

/// Whose menu bar the menu-bar keys take (Control-F2, VO-M, Command alone), and what leaving the held bar says: the
/// plugin's decisions, kept apart from it so the tests can ask them.
public enum MenuBarOwner {
    /// The application whose menus the menu bar shows (NSWorkspace's menuBarOwningApplication); a test puts in its own.
    public static var current: () -> pid_t? = { NSWorkspace.shared.menuBarOwningApplication?.processIdentifier }

    /// The app whose bar is opened or held: the bar's owner, not that of whatever app TurnOver's focus is in.
    /// Spotlight's hidden panel (Siri AI) had reported the focus, and Command alone pressed Siri AI's Apple menu: a menu
    /// in an app with nothing on screen, never shown, which kept the keyboard until a restart, every key a beep (macOS
    /// 27.2, 31 Oct 2026; WindowServer's log had Siri AI as the key thief from that press on). With no owner there is
    /// no bar: the key goes on, or the edge sound plays. The focus's app is no stand-in, as that was the app whose
    /// menu was pressed (a review, 6 Nov 2026).
    public static var pid: pid_t? { current() }

    /// What leaving the held bar without a choice says (Escape, or VO-M again).
    public enum Leaving: Equatable { case focus, window, app, browse }

    /// Whether an event is a real move of the focus, which lets go of the held bar (22 Nov 2026, issue 353): an app
    /// activated or a new foreground window, or the focus gained by anything but the element the bar was taken
    /// from. Holding the bar moves no system focus, so the hold itself never counts, and a focus event for the
    /// element it came from (an app saying its focus again) is not a move. VoiceOver's cursor leaves the bar the same way.
    public static func letsGoOfBar(_ kind: EventKind, isWhereItCameFrom: Bool) -> Bool {
        switch kind {
        case .foreground: return true
        case .gainFocus: return !isWhereItCameFrom
        default: return false
        }
    }

    /// The held bar never moves the keys, so the focus TurnOver had when the bar was taken is said again when it is
    /// still the focus and in another app than the bar's: in the Dock (its list has no name), Escape read the front
    /// app's window instead of the Dock item (a review, 6 Nov 2026). In the bar's own app, as before: a named focus,
    /// else the window's name, else the app is asked (refocus alone was silent when nothing had changed, 8 Oct 2026).
    public static func leaving(focusPid: pid_t?, focusNamed: Bool, focusIsWhereItCameFrom: Bool, barPid: pid_t, windowNamed: Bool, browseCursorInFocusApp: Bool = false) -> Leaving {
        // TurnOver's cursor is on the page in browse mode while the keyboard focus sits elsewhere in the same app (the
        // Claude app's Prompt field with the conversation read in browse mode): say the browse cursor, not the focus.
        if focusPid != nil, browseCursorInFocusApp { return .browse }
        if let p = focusPid, focusIsWhereItCameFrom, p != barPid { return .focus }
        if let p = focusPid, p == barPid, focusNamed { return .focus }
        return windowNamed ? .window : .app
    }

    /// Whose focus is read once a menu has closed after `key` went to it. A status menu belongs to its own process
    /// (Karabiner's, say), which has no focus of its own: after Escape that process was asked, gave nothing, and
    /// nothing was said, though the keys had gone back to the front app (16 Nov 2026, the status menus held with
    /// VO M M). So after Escape the front app is asked instead. After Return or Space the menu's own app, as before:
    /// the chosen item's effect speaks for itself, and asking the front app too would say it twice.
    public static func focusOwnerAfterMenu(menuPid: pid_t, frontPid: pid_t, key: String) -> pid_t {
        let closedWithEscape = key == "escape"
        let frontKnown = frontPid != 0
        let menuIsAnotherApps = menuPid != frontPid
        if closedWithEscape, frontKnown, menuIsAnotherApps { return frontPid }
        return menuPid
    }

    /// What leaving a menu TurnOver opened from the bar does (Control-F2, Command alone, F10, VO-M then Down).
    public enum AfterMenu: Equatable { case backToDock, inDock, app }

    /// Left without a choice (Escape, or the menu key again), the keys go back where they were before the menu
    /// opened, in all three styles, as the held bar already does (`leaving`): on Windows, Escape from a menu always
    /// returns you there (a review, 8 Nov 2026). In the bar's own app the closing menu gives them back itself, and
    /// that app's focus is read, as before. The Dock lets go of them as the menu opens (7 Nov 2026, JAWS keys: within
    /// 60 ms of Command alone its list had nothing selected, and still nothing 10 s after Escape), so TurnOver presses
    /// Control-F3, and the Dock comes back on the item it was left on (six times in the logs, 27 Oct to 13 Nov 2026,
    /// going by the names' lengths). If the Dock still has them, Control-F3 would take them out: it is read instead.
    /// After Return or Space, the chosen item's effect speaks for itself.
    public static func afterMenu(fromDock: Bool, choseItem: Bool, dockHasKeys: Bool) -> AfterMenu {
        guard fromDock, !choseItem else { return .app }
        return dockHasKeys ? .inDock : .backToDock
    }

    /// The item the keys are on when `element` is the Dock's list (TurnOver's focus in the Dock): the Dock selects an
    /// item only while it has them ("left with nothing selected" is its leaving, DockAppModule). nil anywhere else.
    public static func dockItemWithKeys(_ element: AXUIElement) -> AXUIElement? {
        guard DockAppModule.isDockList(element) else { return nil }
        return element.elements(kAXChildrenAttribute).first { ($0.attr(kAXSelectedAttribute) as? Bool) == true }
    }
}

final class MenuNavigationPlugin: GlobalPlugin {
    static var menuBarPid: pid_t = 0
    private var lastItem: AXUIElement?
    private var lastSpoken: (AXUIElement, Date)?
    private var typed = "", typedAt = Date.distantPast

    required init() {
        super.init()
        let cat = "Menus"
        for key in ["upArrow", "downArrow", "leftArrow", "rightArrow", "home", "end", "pageUp", "pageDown"] {
            script("menu_\(key)", String(localized: "Moves in the open menu and reads the item", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:\(key)"], category: cat) { [weak self] g in self?.move(g) }
        }
        for letter in "abcdefghijklmnopqrstuvwxyz" {
            script("menu_type_\(letter)", String(localized: "Jumps to the item starting with the letter", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:\(letter)"], category: cat) { [weak self] g in self?.move(g) }
        }
        for key in ["upArrow", "downArrow", "home", "end", "rightArrow", "enter", "space"] {
            script("webMenu_\(key)", String(localized: "In a page's own menu: moves through its items or presses one", comment: "A command, as the key list and keyboard help say it"), gestures: [], category: cat) { [weak self] g in self?.webMenu(g) }
        }
        // The menu bar as VoiceOver has it (Mac style, 8 Oct 2026): VO M lands on the Apple menu's title, Left
        // and Right go along the bar, Down (or VO Space, Return) opens the menu, Escape leaves. The Windows style
        // opens the Apple menu straight away, and Up and Down move through it as a list, as NVDA.
        for key in ["leftArrow", "rightArrow", "turnover+leftArrow", "turnover+rightArrow", "home", "end", "downArrow", "turnover+space", "enter", "space", "escape", "turnover+downArrow"] {
            script("menuBar_\(key)", String(localized: "On the menu bar: Left and Right move along it, Down opens the menu, Escape leaves", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:\(key)"], category: cat) { g in
                Self.barKey(g)
            }.isAvailable = { Self.heldBar != nil }
        }
        script("menuBar_activate", String(localized: "Opens the application's menus", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:control+f2", "kb:control+function+f2"], category: cat) { [weak self] g in self?.openMenuBar(g) }
        InputManager.onPassThrough = { [weak self] g in self?.passedThrough(g) }
    }

    override func script(for gesture: KeyboardGesture) -> Script? {
        // On the menu bar's titles (Mac style): the bar's own keys, by the usual lookup.
        if Self.heldBar != nil, let s = super.script(for: gesture), s.name.hasPrefix("menuBar_") { return s }
        let key = gesture.keyName
        if key == "f2", gesture.modifiers.contains(.control), !gesture.modifiers.contains(.turnover) { return script(named: "menuBar_activate") }
        guard AXHandler.shared.isMenuOpen, gesture.modifiers.subtracting(.shift).isEmpty else { return nil }
        // A page's own menu (a web page's role="menu"): TurnOver moves through it itself (see webMenu).
        if AXHandler.shared.topMenuIsWeb, gesture.modifiers.isEmpty,
           let s = script(named: "webMenu_\(key == "numpadEnter" ? "enter" : key)") { return s }
        if key == "enter" || key == "numpadEnter" || key == "space" || key == "escape" { return nil }   // the real key, untouched
        if key.count == 1, key.first!.isLetter { return script(named: "menu_type_\(key)") }
        return script(named: "menu_\(key)")
    }

    // MARK: A page's own menu
    //
    // Claude's model picker in Safari (3 Oct 2026): a web menu whose items Safari shows to accessibility, but the
    // arrows did nothing on the page (VoiceOver could not move in it either). So in a menu that belongs to a web page
    // TurnOver walks the items itself, as VoiceOver's VO-arrows do: Up and Down read them, Enter, Space or Right
    // press the one it is on (Right only where it opens more). Escape still goes to the page.

    /// By its parents, or by the DOM attributes a page's elements carry (27 Nov 2026: a search box's suggestion
    /// list was taken for an application's menu, and held the page's focus back, `AXUIElement.isWebContent`).
    static func isWebMenu(_ menu: AXUIElement) -> Bool { menu.isWebContent }

    /// The menu's items in order, through the groups that hold them; separators left out.
    static func webMenuItems(_ menu: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            for c in e.elements(kAXChildrenAttribute) {
                let r = c.role
                if r == "AXMenuItem" { out.append(c) }
                else if r != "AXSplitter", r != "AXMenu", depth < 4 { walk(c, depth + 1) }
            }
        }
        walk(menu, 0)
        return out
    }
    private var webMenu: AXUIElement?
    private var webIndex = 0

    private func webMenu(_ g: KeyboardGesture) {
        guard let menu = AXHandler.shared.openMenus.last else { g.send(); return }
        let items = Self.webMenuItems(menu)
        guard !items.isEmpty else { g.send(); return }
        if webMenu.map({ !$0.isSame(menu) }) ?? true {
            // A menu new to us: start on the item the page has focused or checked, else before the first.
            webMenu = menu
            let focused = AXUIElementCreateApplication(menu.pid).element(kAXFocusedUIElementAttribute)
            webIndex = items.firstIndex { i in focused.map { i.isSame($0) } ?? false } ?? -1
        }
        let n = items.count
        switch g.keyName {
        case "downArrow": webIndex = (webIndex + 1) % n
        case "upArrow": webIndex = webIndex <= 0 ? n - 1 : webIndex - 1
        case "home": webIndex = 0
        case "end": webIndex = n - 1
        default:
            let i = max(0, min(webIndex, n - 1))
            let item = items[i]
            if g.keyName == "rightArrow", item.elements(kAXChildrenAttribute).first(where: { $0.role == "AXMenu" }) == nil,
               (item.attr("AXHasPopup") as? Bool) != true, item.string("AXPopupValue") == nil {
                Tones.edge(); return
            }
            let r = AXUIElementPerformAction(item, kAXPressAction as CFString)
            Log.io("web menu: press \"\(Log.words(item.string(kAXTitleAttribute) ?? ""))\" → \(describeError(r))")
            if r == .success { Tones.press(); webMenu = nil } else { g.send() }
            return
        }
        let item = items[webIndex]
        _ = item.set(kAXFocusedAttribute, kCFBooleanTrue)   // the page's own highlight follows, where it can
        let obj = ObjectFactory.make(item)
        API.setFocusObject(obj, ancestors: API.focusAncestors)
        lastSpoken = (item, Date())
        // Its place among all the items: the groups made every item "1 of 1".
        var parts = Speech.objectPropertiesSpeech(obj, reason: .focus).filter { !Phrases.isPosition($0) }
        parts.append(Phrases.position(webIndex + 1, of: n))
        Speech.cancel()
        Speech.speakMessage(Speech.joined(parts))
    }

    /// Control-F2, VO-M, Command alone: open the Apple menu through accessibility, as macOS and VoiceOver land there
    /// (8 Oct 2026: the application menu is what the Mac does NOT do).
    private func openMenuBar(_ g: KeyboardGesture) {
        guard let pid = MenuBarOwner.pid, let bar = AXUIElementCreateApplication(pid).element(kAXMenuBarAttribute) else { g.send(); return }
        let titles = bar.elements(kAXChildrenAttribute)
        guard titles.count > 1 else { g.send(); return }
        Self.menuBarPid = pid
        Self.noteDock(menuPid: pid)
        // The application hands focus back to its window as its menu opens (Safari's page, Mail's message body): that
        // focus is held back as in the gap between two menus, and dropped when the menu opens (a tester, 7 Oct 2026).
        AXHandler.shared.menuAboutToOpen(pid: pid)
        let r = AXUIElementPerformAction(titles[0], kAXPressAction as CFString)
        Log.io("menu bar: open \"\(titles[0].string(kAXTitleAttribute).map(Log.words) ?? "Apple")\" in pid \(pid) → \(describeError(r))")
        if r != .success { Self.dockBeforeMenu = nil; g.send() }
    }

    /// Return, Space or Escape went to the application: watch for the menu to close, then read the focus.
    private func passedThrough(_ g: KeyboardGesture) {
        guard AXHandler.shared.isMenuOpen, ["enter", "numpadEnter", "space", "escape"].contains(g.keyName) else { return }
        let menuPid = AXHandler.shared.openMenus.last?.pid ?? Self.menuBarPid
        let pid = MenuBarOwner.focusOwnerAfterMenu(menuPid: menuPid, frontPid: AXHandler.shared.activePid, key: g.keyName)
        let dock = Self.dockBefore(menuPid: menuPid)
        watchToken += 1
        let token = watchToken
        var done = false
        for delay in [0.25, 0.6, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, token == watchToken, !done, !AXHandler.shared.isMenuOpen else { return }
                done = true
                lastItem = nil; lastSpoken = nil
                Log.io("menu closed after \(g.keyName)")
                Self.backFromMenu(dock: dock, chose: g.keyName != "escape", pid: pid)
            }
        }
    }
    private var watchToken = 0

    // MARK: Back from a menu opened from the bar (all styles)

    /// The Dock, when the keys were in it as TurnOver opened a menu of the bar: TurnOver's focus there (the Dock's
    /// list), the item selected, and whose menu it was (MenuBarOwner.afterMenu).
    static var dockBeforeMenu: (list: TurnOverObject, item: AXUIElement, menuPid: pid_t)?
    /// The Dock the keys went back to after a menu, and when (see `keysBackInDock`).
    private static var dockAfterMenu: (list: TurnOverObject, item: AXUIElement, at: Date)?

    /// The menu of `menuPid` is about to open: the Dock is remembered if the keys are in it, else nothing. (Asked of
    /// the Dock's own list only: any other list would have every row asked whether it is a Dock item.)
    static func noteDock(menuPid: pid_t) {
        dockBeforeMenu = nil
        guard let f = API.focusObject, f is DockList, let item = MenuBarOwner.dockItemWithKeys(f.element) else { return }
        dockBeforeMenu = (f, item, menuPid)
    }

    /// The Dock the keys were in when the menu of `menuPid` was opened from the bar; nil for any other menu.
    static func dockBefore(menuPid: pid_t?) -> (list: TurnOverObject, item: AXUIElement)? {
        guard let d = dockBeforeMenu, d.menuPid == menuPid else { return nil }
        return (d.list, d.item)
    }

    /// A menu opened from the bar has closed, after Escape or the menu key again, or after Return or Space (`chose`):
    /// the keys go back to the Dock they came from, or `pid`'s focus is read, as before (MenuBarOwner.afterMenu).
    static func backFromMenu(dock: (list: TurnOverObject, item: AXUIElement)?, chose: Bool, pid: pid_t) {
        dockBeforeMenu = nil
        let dockHasKeys = dock.map { MenuBarOwner.dockItemWithKeys($0.list.element) != nil } ?? false
        switch MenuBarOwner.afterMenu(fromDock: dock != nil, choseItem: chose, dockHasKeys: dockHasKeys) {
        case .app:
            AXHandler.shared.refocus(pid: pid)
        case .inDock:
            guard let d = dock else { return }
            dockAfterMenu = (d.list, d.item, Date())
            AXHandler.shared.refocus(pid: d.list.pid)
        case .backToDock:
            guard let d = dock else { return }
            dockAfterMenu = (d.list, d.item, Date())
            Log.io("menu: the keys back to the Dock they came from (Control F3)")
            KeyboardGesture(identifier: "kb:control+f3")?.send()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let item = MenuBarOwner.dockItemWithKeys(d.list.element) else {
                    // The Dock did not take them, or has been left again: the application has them, as before.
                    Log.io("menu: no Dock item selected half a second after Control F3; the application's focus read")
                    dockAfterMenu = nil
                    AXHandler.shared.refocus(pid: pid)
                    return
                }
                Log.io("menu: the keys back in the Dock, on \(item.isSame(d.item) ? "the item they left" : "another item than the one they left")")
            }
        }
    }

    /// Whether reading `pid`'s focus now would read the application where the keys have just gone back to the Dock:
    /// the closing menu handed that application its focus, and its reading can come a moment later (the menu gap,
    /// the menu's end), over the Dock's item. Only while the Dock still has the keys: Escape there reads the
    /// application, as ever.
    static func keysBackInDock(refocusing pid: pid_t) -> Bool {
        guard let d = dockAfterMenu, pid != d.list.pid, Date().timeIntervalSince(d.at) < 2 else { return false }
        return MenuBarOwner.dockItemWithKeys(d.list.element) != nil
    }

    /// A menu closed some other way (a click, Command-Tab): the Dock it was opened from is forgotten once no menu
    /// has opened again (Left and Right along the bar close one menu before opening the next).
    private static func forgetDockSoon() {
        guard dockBeforeMenu != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if !AXHandler.shared.isMenuOpen { dockBeforeMenu = nil } }
    }

    // MARK: The menu bar held across (Mac style)

    /// The bar's titles while TurnOver's cursor is on them (no menu open yet), and which one.
    static var heldBar: (pid: pid_t, titles: [AXUIElement], index: Int)?
    /// Holding the status items instead (VO M M): their names and owning processes, by index.
    static var heldStatus: [StatusMenus.Extra]?
    private static var statusSession = 0
    /// TurnOver's focus when the bar was taken, said again on leaving it (MenuBarOwner.leaving).
    static var cameFrom: TurnOverObject?

    /// The status menus as VoiceOver has them (Mac style, VO M M): along the right of the menu bar with Left and
    /// Right, Down opens one (a vertical list, with the arrows bumping, was the NVDA way: a tester, 8 Oct 2026).
    static func holdStatusItems() {
        let extras = StatusMenus.gather()
        guard let pid = MenuBarOwner.pid else { Tones.edge(); return }
        // TurnOver's own item last, as in the list on Windows+B; it was missing here (9 Oct 2026).
        let me = getpid()
        if heldBar == nil { cameFrom = API.focusObject }   // (VO M M: the first M held the bar, from that focus)
        heldBar = (pid, extras.map(\.element) + [AXUIElementCreateApplication(me)], 0)
        statusSession += 1
        heldStatus = extras
        Speech.speakMessage(String(localized: "status menus, \(String(extras.count + 1))", comment: "The status menus list opened: how many"))
        sayBarTitle()
        Hints.schedule(String(localized: "Left and Right move along the status menus. Down opens one; Escape leaves.", comment: "Spoken message"))
    }

    static func holdMenuBar() {
        guard let pid = MenuBarOwner.pid, let bar = AXUIElementCreateApplication(pid).element(kAXMenuBarAttribute) else { Tones.edge(); return }
        let titles = bar.elements(kAXChildrenAttribute)
        guard !titles.isEmpty else { Tones.edge(); return }
        if heldBar == nil { cameFrom = API.focusObject }
        heldBar = (pid, titles, 0)
        Speech.speakMessage(String(localized: "menu bar", comment: "Spoken message"))
        sayBarTitle()
        Hints.schedule(String(localized: "Left and Right move along the menu bar. Down opens the menu; Escape leaves.", comment: "Spoken message"))
    }

    static func releaseBar() { heldBar = nil; heldStatus = nil }

    /// The focus moved for real while the bar was held: the bar goes, with nothing said, and the new focus is read as usual.
    static func letGoOfBar() {
        heldBar = nil; heldStatus = nil; cameFrom = nil
        Braille.releaseItem()
    }

    /// Leaving the bar of the app `pid`: where the keyboard still is, said (MenuBarOwner.leaving).
    static func backFromBar(pid: pid_t) {
        let f = API.focusObject, from = cameFrom
        cameFrom = nil
        switch MenuBarOwner.leaving(focusPid: f?.pid, focusNamed: !(f?.name.isEmpty ?? true), focusIsWhereItCameFrom: f?.isSameElement(as: from) ?? false,
                                    barPid: pid, windowNamed: !(API.foregroundObject?.name.isEmpty ?? true),
                                    browseCursorInFocusApp: browseCursorIsInFocusApp(focusPid: f?.pid)) {
        case .browse: GlobalCommands.sayBrowseCursor()
        case .focus: if let f { Speech.speakObject(f, reason: .focus) }
        case .window: if let w = API.foregroundObject { Speech.speakMessage(w.name + ", " + Role.window.displayString) }
        case .app: AXHandler.shared.refocus(pid: pid)
        }
    }

    /// TurnOver is in browse mode (not focus mode) on the document of the app that has the focus.
    private static func browseCursorIsInFocusApp(focusPid: pid_t?) -> Bool {
        guard let p = focusPid, let d = API.focusTreeInterceptor, !d.passThrough else { return false }
        return d.webArea.pid == p
    }

    private static func sayBarTitle() {
        guard let h = heldBar else { return }
        if let st = heldStatus {
            let name = st.indices.contains(h.index) ? st[h.index].name : "TurnOver"
            Speech.speakItem("\(name), \(Phrases.position(h.index + 1, of: h.titles.count))")
            return
        }
        let t = h.titles[h.index]
        let name = t.string(kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? (h.index == 0 ? "Apple" : Role.menu.displayString)
        Speech.speakItem(String(localized: "\(name) menu", comment: "A menu bar item: %@ is its name (View menu)") + ", " + Phrases.position(h.index + 1, of: h.titles.count))
    }

    private static func barKey(_ g: KeyboardGesture) {
        guard var h = heldBar else { g.send(); return }
        guard MenuBarOwner.pid == h.pid else { releaseBar(); g.send(); return }
        switch g.keyName {
        case "leftArrow", "rightArrow":
            let j = h.index + (g.keyName == "rightArrow" ? 1 : -1)
            guard h.titles.indices.contains(j) else { Tones.edge(); return }
            h.index = j; heldBar = h; sayBarTitle()
        case "home", "end":
            h.index = g.keyName == "home" ? 0 : h.titles.count - 1; heldBar = h; sayBarTitle()
        case "downArrow", "space", "enter":
            let title = h.titles[h.index]
            Braille.releaseItem()   // (the bar's title came back on the display after the menu closed, 8 Oct 2026)
            if let status = heldStatus {
                guard status.indices.contains(h.index) else {
                    releaseBar()
                    DispatchQueue.main.async { TurnOverMenu.shared.open() }
                    return
                }
                let item = status[h.index]
                if item.overflow != nil {
                    let session = statusSession, owner = h.pid
                    StatusMenus.toggleOverflow(item, from: status, isCurrent: {
                        statusSession == session && heldStatus != nil && heldBar?.pid == owner && MenuBarOwner.pid == owner
                    }, refreshed: { row in
                        guard let bar = heldBar else { return }
                        let selection = StatusMenus.refreshedSelection(old: status, new: row, selected: bar.index, toggle: item)
                        heldBar = (bar.pid, row.map(\.element) + [AXUIElementCreateApplication(getpid())], selection)
                        heldStatus = row
                        sayBarTitle()
                    })
                } else {
                    releaseBar()
                    noteDock(menuPid: item.pid)
                    StatusMenus.press(title, owner: item.pid, name: item.name)
                }
                return
            }
            heldBar = nil
            menuBarPid = h.pid
            noteDock(menuPid: h.pid)
            AXHandler.shared.menuAboutToOpen(pid: h.pid)
            let r = AXUIElementPerformAction(title, kAXPressAction as CFString)
            Log.io("menu bar: open \"\(title.string(kAXTitleAttribute).map(Log.words) ?? "Apple")\" in pid \(h.pid) → \(describeError(r))")
            if r != .success { dockBeforeMenu = nil; Tones.edge() }
        case "escape":
            heldBar = nil; heldStatus = nil
            Braille.releaseItem()
            Self.backFromBar(pid: h.pid)
        default:
            g.send()
        }
    }

    /// A search box in the menu (Mail's "Ask Siri", a few levels down inside its first item).
    static func searchBox(in menu: AXUIElement) -> AXUIElement? {
        var queue = [(menu, 0)], n = 0
        while !queue.isEmpty, n < 60 {
            let (e, d) = queue.removeFirst(); n += 1
            if e.role == "AXTextField" { return e }
            if d < 4 { queue.append(contentsOf: e.elements(kAXChildrenAttribute).prefix(6).map { ($0, d + 1) }) }
        }
        return nil
    }

    /// An item the filter has left showing (a filtered-out one has no size).
    static func isShowing(_ e: AXUIElement) -> Bool {
        guard let v = e.attr(kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return true }
        var size = CGSize.zero
        return axValue(v, .cgSize, &size) && size.height > 0
    }

    /// Two references to the same menu item (some apps hand out a new reference each time they are asked).
    static func sameItem(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        if a.isSame(b) { return true }
        return a.string(kAXTitleAttribute) == b.string(kAXTitleAttribute)
            && (a.element(kAXParentAttribute).map { p in b.element(kAXParentAttribute).map { p.isSame($0) } ?? false } ?? false)
    }

    private func move(_ gesture: KeyboardGesture) {
        // A held Up or Down that has reached the end of the menu has had its boundary sound: the repeats still to come
        // (they queue up behind one another) do nothing, so the sound is heard once and not again and again after
        // the key is let go (19 Nov 2026: it sounded several times over, as if buffering).
        if !gesture.isRepeat { heldAtEnd = false }
        else if heldAtEnd, ["upArrow", "downArrow"].contains(gesture.keyName) { return }
        let menusBefore = AXHandler.shared.openMenus.count
        // What is highlighted now, asked before the key goes: the new item is whatever differs from it. (Comparing
        // with what TurnOver last said fell one behind in a VPN app's menus, and Right then opened the wrong submenu.)
        let before = AXHandler.shared.highlightedMenuItem()
        // A letter in a menu with a search box at the top (Mail's context menu, "Ask Siri"): the menu's own type-ahead
        // finds items by prefix ("m", "mo"), but a letter that matches nothing goes into the box and filters the menu
        // down to nothing, and the arrows then move the box's caret (8 Oct 2026). Such a letter is taken
        // back out, with a bump.
        let isLetter = gesture.keyName.count == 1 && (gesture.keyName.first?.isLetter ?? false)
        if isLetter, let menu = AXHandler.shared.openMenus.last, let box = Self.searchBox(in: menu) {
            // The menu's own search: letters filter its items. Say what the box holds and how many items are left,
            // so a filter that matches nothing isn't silence (8 Oct 2026); Up and Down then move through
            // the items left.
            gesture.send()
            Poll.pumping(every: 0.01, limit: 0.25) { false }   // let the menu filter
            let text = box.string(kAXValueAttribute) ?? ""
            let left = menu.elements(kAXChildrenAttribute).filter { $0.role == "AXMenuItem" && !($0.string(kAXTitleAttribute) ?? "").isEmpty && Self.isShowing($0) }
            // (The count isn't reliable while the menu filters; only "nothing left" is worth saying.)
            Speech.speakMessage(text.isEmpty ? Role.searchField.displayString : (left.count <= 1 ? String(localized: "\(text), no matches", comment: "Typing in a menu found nothing: %@ is what was typed") : text))
            if left.count <= 1 { Tones.edge() }
            return
        }
        // Right on an item with no submenu, in a menu that isn't the menu bar's: macOS does nothing, so nothing is sent
        // and nothing waited for; the edge sound says so. Each Right waited nearly a second for a submenu that never
        // came, the keys queued up behind, and the watchdog took TurnOver as stuck (a tester, 19 Oct 2026, a web
        // page's context menu).
        if gesture.keyName == "rightArrow", gesture.modifiers.isEmpty, let b = before, !Self.hasSubmenu(b), !Self.inMenuBar(b) {
            Tones.edge()
            return
        }
        // The letters typed in the last second, as the menu's own type-ahead runs them together.
        if isLetter {
            if Date().timeIntervalSince(typedAt) > 1 { typed = "" }
            typed += gesture.keyName.lowercased(); typedAt = Date()
        }
        // Menus found by looking (a process that sends no menu notices: the Dock): what Right, Return and Left mean there.
        let ax = AXHandler.shared
        var lookedSub: AXUIElement?       // the submenu Right or Return should open, in a menu found by looking
        var lookedRight = false           // Right or Return on an item with a submenu, in a menu found by looking
        var lookedLeftSub: AXUIElement?   // the submenu found by looking that Left should close
        if ax.hasLookedMenus, let b = before, let bm = b.element(kAXParentAttribute), ax.isLookedMenu(bm), gesture.modifiers.isEmpty {
            if ["rightArrow", "enter"].contains(gesture.keyName), Self.hasSubmenu(b) {
                lookedRight = true
                lookedSub = b.elements(kAXChildrenAttribute).first { $0.role == "AXMenu" }
            }
            if gesture.keyName == "leftArrow", (ax.openIndex(of: bm) ?? 0) > 0 { lookedLeftSub = bm }
        }
        // Up or Down at the end of a menu wraps round (below): at the end already, the native move that would have
        // come is not waited for as long.
        let isUpDown = (gesture.keyName == "upArrow" || gesture.keyName == "downArrow") && gesture.modifiers.isEmpty
        let down = gesture.keyName == "downArrow"
        var atEnd = false
        if isUpDown, let b = before, Self.isEndItem(b, down: down), !Self.inMenuBar(b) { atEnd = true }
        gesture.send()
        let start = Date()
        var item: AXUIElement?
        // The menu marks the new item within a few milliseconds; poll briefly rather than guess a delay. Right into
        // a submenu waits longer: Mail's Move To list takes half a second to appear, and Right said nothing (5 Oct 2026).
        let limit = gesture.keyName == "rightArrow" || lookedRight ? 0.9 : (atEnd ? 0.08 : 0.2)
        _ = start
        var closed = false
        // Left in a submenu found by looking: the submenu closes, and its entry leaves the open menus at once (its
        // highlight would otherwise stay "the highlighted item" and nothing would ever change).
        if let sub = lookedLeftSub {
            let gone = Poll.pumping(every: 0.01, limit: 0.2) { !AXHandler.hasSize(sub) || sub.elements(kAXChildrenAttribute).isEmpty }
            Log.io("menu: Left in a submenu found by looking; it \(gone ? "reports closed" : "still reports a size and children; treated as closed, as Left closes a submenu")")
            ax.endLookedMenu(sub, why: "Left")
        }
        var subRegistered = false
        Poll.pumping(limit: limit) {
            if !AXHandler.shared.isMenuOpen { closed = true; return true }
            if let i = AXHandler.shared.highlightedMenuItem(), !Self.sameItem(i, before) { item = i; return true }
            // The submenu of a menu found by looking is not in the open menus: look straight at it.
            if lookedRight, !subRegistered, let sub = lookedSub, AXHandler.hasSize(sub), let h = AXHandler.highlightedChild(of: sub) {
                subRegistered = true
                Log.io("menu: submenu found by looking, \(sub.elements(kAXChildrenAttribute).count) children, after \(Int(Date().timeIntervalSince(start) * 1000)) ms")
                ax.registerLookedMenu(sub, submenu: true, announce: true)
                item = h
                return true
            }
            return false
        }
        if closed { return }
        // Right on an item with a submenu that the app ignored (Mail's context menu, once letters have gone into its
        // "Ask Siri" box, moves that box's caret instead): open the submenu by accessibility, and step into it.
        if item == nil, gesture.keyName == "rightArrow", let b = before, Self.hasSubmenu(b) {
            var mayBeOpen = false
            if lookedRight {
                // The Right key may have opened the submenu without any notice: pressing the item could shut it. The
                // facts first; the press only when the submenu shows no sign of being open.
                if let sub = lookedSub {
                    let kids = sub.elements(kAXChildrenAttribute)
                    let selected = (sub.attr(kAXSelectedChildrenAttribute) as? [AXUIElement])?.count ?? -1
                    let focused = kids.filter { ($0.attr(kAXFocusedAttribute) as? Bool) == true }.count
                    let reportSelected = kids.filter { ($0.attr(kAXSelectedAttribute) as? Bool) == true }.count
                    mayBeOpen = AXHandler.hasSize(sub) && !kids.isEmpty
                    Log.io("menu: Right in a menu found by looking; submenu found yes, has size \(AXHandler.hasSize(sub)), \(kids.count) children, selected-children \(selected), \(focused) focused, \(reportSelected) report selected; \(mayBeOpen ? "may be open, not pressing" : "no sign of being open")")
                } else {
                    Log.io("menu: Right in a menu found by looking; submenu found no (the item has no menu child to look at); no sign of being open")
                }
            }
            if !mayBeOpen {
                Log.io("menu: Right did not open the submenu; opening it by accessibility")
                AXUIElementPerformAction(b, kAXPressAction as CFString)
                Poll.pumping(every: 0.01, limit: 0.8) {
                    if lookedRight, AXHandler.shared.openMenus.count <= menusBefore, let sub = b.elements(kAXChildrenAttribute).first(where: { $0.role == "AXMenu" }),
                       AXHandler.hasSize(sub), !sub.elements(kAXChildrenAttribute).isEmpty {
                        Log.io("menu: submenu found by looking after the press")
                        ax.registerLookedMenu(sub, submenu: true, announce: false)
                    }
                    return AXHandler.shared.openMenus.count > menusBefore
                }
                if AXHandler.shared.openMenus.count > menusBefore {
                    KeyboardGesture(keyCode: 125, modifiers: [], characters: "", timestamp: 0, isRepeat: false, flags: []).send()   // to its first item
                    Poll.pumping(limit: 0.4) {
                        if let i = AXHandler.shared.highlightedMenuItem(), !Self.sameItem(i, b) { item = i; return true }
                        return false
                    }
                    if let i = item {   // said here, with the submenu's name: its opening was news before this item was known
                        lastItem = i; lastSpoken = (i, Date())
                        let obj = ObjectFactory.make(i)
                        API.setFocusObject(obj, ancestors: API.focusAncestors)
                        Speech.speakMessage(String(localized: "\(b.string(kAXTitleAttribute) ?? "") submenu", comment: "A submenu opened: its name"))
                        speak(i, obj)
                        return
                    }
                }
            }
        }
        // Up or Down in the middle of a menu and no new highlight yet: the menu has not reported it (a long menu such as
        // Safari's History scrolls at the screen's edge, and its dated groups open as submenus). That is not the end, so
        // wait for it as long as it takes, rather than say "end" and lose the move (30 Nov 2026: edge sounds and a
        // stalled arrow in Safari's History menu). The sound is for the real end only.
        if item == nil, isUpDown, !atEnd, let b = before {
            let waited = Poll.pumping(every: 0.02, limit: 0.6) {
                if !AXHandler.shared.isMenuOpen { closed = true; return true }
                if let i = AXHandler.shared.highlightedMenuItem(), !Self.sameItem(i, b) { item = i; return true }
                return false
            }
            Log.io("menu: \(gesture.keyName) mid-menu: the new highlight \(item != nil ? "came late" : (closed ? "never came, the menu closed" : "never came; no edge sound, not the end")) (waited \(waited ? "less than" : "all of") 0.6 s)")
            if closed { return }
        }
        guard let item else {
            // A letter that leaves the same item highlighted: that item again when it starts with what has been typed
            // (r, then u, for Russell), the edge sound when it doesn't (a letter nothing starts with). It said nothing
            // (2 Nov 2026, "the menu and selection isn't great").
            if isLetter, let same = AXHandler.shared.highlightedMenuItem() {
                if (same.string(kAXTitleAttribute) ?? "").range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil {
                    lastSpoken = (same, Date())
                    speak(same, ObjectFactory.make(same))
                } else { Tones.edge() }
                return
            }
            Log.io("menu: no highlighted item found after \(gesture.identifier)")
            if ["upArrow", "downArrow"].contains(gesture.keyName) {
                // The key left the same item highlighted: the end of the menu. Plain Up or Down wraps round.
                if isUpDown, !gesture.isRepeat, let b = before, Self.sameItem(AXHandler.shared.highlightedMenuItem(), b),
                   let landed = wrapRound(down: down, before: b) {
                    lastItem = landed
                    let obj = ObjectFactory.make(landed)
                    API.setFocusObject(obj, ancestors: API.focusAncestors)
                    lastSpoken = (landed, Date())
                    speak(landed, obj)
                    return
                }
                // The sound is for the real end of the menu only: a missed highlight in the middle of one is not an end,
                // and a held key must not be dropped behind it.
                guard MenuWrap.mayPlayEdge(startedAtEnd: atEnd, highlightFound: false) else { return }
                Tones.edge()   // the end of the menu, not silence
                if gesture.isRepeat { heldAtEnd = true }
            }
            return
        }
        // The highlight is back in a menu that has a submenu found by looking after it: that submenu has closed.
        if ax.hasLookedMenus, let m = item.element(kAXParentAttribute) { ax.closeLookedSubmenus(after: m) }
        lastItem = item
        let obj = ObjectFactory.make(item)
        API.setFocusObject(obj, ancestors: API.focusAncestors)
        // The key opened a submenu: its opening says the menu's name, then this item, in that order.
        if gesture.keyName == "rightArrow" || gesture.keyName == "enter", AXHandler.shared.openMenus.count > menusBefore { pendingSubmenuItem = item; return }
        lastSpoken = (item, Date())
        speak(item, obj)
    }

    /// Whether an item is the last (Down) or first (Up) one in its menu that can be stopped on: an AXMenuItem that is
    /// enabled and showing. Looks from the end only as far as the first such item.
    static func isEndItem(_ item: AXUIElement, down: Bool) -> Bool {
        guard let menu = item.element(kAXParentAttribute) else { return false }
        let kids = menu.elements(kAXChildrenAttribute)
        for k in down ? Array(kids.reversed()) : kids {
            guard k.role == "AXMenuItem", (k.attr(kAXEnabledAttribute) as? Bool) ?? true, isShowing(k) else { continue }
            return sameItem(k, item)
        }
        return false
    }

    /// While the arrows are stepped through a menu to wrap round, the selection reports of the items passed are not
    /// spoken (until this time).
    private var quietUntil = Date.distantPast
    /// A held Up or Down has run into the end of the menu and its boundary sound has played (see `move`).
    private var heldAtEnd = false

    /// Up or Down at the end of a menu: on to the other end. Tried in turn, each checked by looking for a different
    /// highlighted item: Home or End, setting the target's selected attribute, stepping with the opposite arrow. Returns
    /// the item landed on, nil when none worked (the caller plays the edge sound).
    private func wrapRound(down: Bool, before: AXUIElement) -> AXUIElement? {
        guard !Self.inMenuBar(before), let menu = before.element(kAXParentAttribute) else { return nil }
        let items = menu.elements(kAXChildrenAttribute).filter { $0.role == "AXMenuItem" }
        let flags = items.map { ((($0.attr(kAXEnabledAttribute) as? Bool) ?? true) && Self.isShowing($0)) }
        let stoppable = flags.filter { $0 }.count
        guard MenuWrap.shouldWrap(isRepeat: false, hasBefore: true, inMenuBar: false, stoppableCount: stoppable),
              let ti = MenuWrap.target(enabledShowing: flags, down: down) else {
            Log.io("menu: no wrap; \(items.count) items, \(stoppable) can be stopped on")
            return nil
        }
        let target = items[ti]
        func landed(_ limit: Double) -> AXUIElement? {
            var found: AXUIElement?
            Poll.pumping(every: 0.01, limit: limit) {
                if let i = AXHandler.shared.highlightedMenuItem(), !Self.sameItem(i, before) { found = i; return true }
                return false
            }
            return found
        }
        func key(_ code: Int64) { KeyboardGesture(keyCode: code, modifiers: [], characters: "", timestamp: 0, isRepeat: false, flags: []).send() }
        quietUntil = Date().addingTimeInterval(0.4)
        // 1. Home (Down wraps to the first) or End (Up wraps to the last).
        key(down ? 115 : 119)
        if let i = landed(0.15) { Log.io("menu: wrapped by \(down ? "Home" : "End") key"); return i }
        // 2. The target's selected attribute, when it can be set.
        var settable: DarwinBoolean = false
        let canSet = AXUIElementIsAttributeSettable(target, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue
        if canSet {
            let r = AXUIElementSetAttributeValue(target, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            if let i = landed(0.15) { Log.io("menu: wrapped by setting the selected attribute"); return i }
            Log.io("menu: setting the selected attribute (result \(r.rawValue)) moved nothing")
        } else {
            Log.io("menu: the selected attribute cannot be set on the target")
        }
        // 3. Step with the opposite arrow until the highlight stops changing, saying nothing on the way.
        var cur = before, steps = 0
        let cap = min(items.count, 60)
        quietUntil = Date().addingTimeInterval(0.4)
        while steps < cap {
            key(down ? 126 : 125)
            var next: AXUIElement?
            Poll.pumping(every: 0.005, limit: 0.03) {
                if let i = AXHandler.shared.highlightedMenuItem(), !Self.sameItem(i, cur) { next = i; return true }
                return false
            }
            guard let n = next else { break }
            cur = n; steps += 1
            quietUntil = Date().addingTimeInterval(0.4)
        }
        if steps > 0, !Self.sameItem(cur, before) { Log.io("menu: wrapped by stepping, \(steps) steps"); return cur }
        Log.io("menu: wrap failed (Home/End, selected attribute, stepping all moved nothing); edge sound")
        return nil
    }

    /// Whether an item opens a submenu: a menu among its children. (Any child counted: Mail's and TextEdit's "Ask
    /// Siri" item holds a text field, Right "opened" it by pressing, and the menu closed: 19 Oct 2026.)
    static func hasSubmenu(_ item: AXUIElement) -> Bool { item.elements(kAXChildrenAttribute).contains { $0.role == "AXMenu" } }

    /// Whether an item belongs to the menu bar (Right there moves to the next menu) rather than a context menu.
    static func inMenuBar(_ item: AXUIElement) -> Bool {
        var p = item.element(kAXParentAttribute)
        for _ in 0..<8 {
            guard let x = p else { return false }
            if x.role == "AXMenuBar" || x.role == "AXMenuBarItem" { return true }
            p = x.element(kAXParentAttribute)
        }
        return false
    }

    /// An item, with its section heading when it starts a new section (Mail's Move To list groups mailboxes under
    /// each account; the headings can't be highlighted, so the arrows skip them and they were never heard), and a
    /// name from inside it when it has none of its own (Mail's "Ask Siri" box at the top of its context menu).
    private var lastHeading: String?
    private func speak(_ item: AXUIElement, _ obj: TurnOverObject) {
        var parts: [String] = []
        // Sometimes the highlight lands on a heading itself (Mail's, opened from the keyboard): say it as one, once.
        if Self.isHeading(item) {
            lastHeading = item.string(kAXTitleAttribute)
            Speech.speakMessage("\(lastHeading ?? ""), \(Role.heading.displayString)")
            return
        }
        let heading = Self.heading(of: item)
        if let h = heading, h != lastHeading { parts.append(h) }
        lastHeading = heading
        if obj.name.isEmpty, let inner = Self.innerName(item) {
            parts.append(inner)
            Speech.speakMessage(Speech.joined(parts))
            return
        }
        if !parts.isEmpty { Speech.speakMessage(Speech.joined(parts)) }
        Speech.speakObject(obj, reason: .focus)
        // On the display too, as the item TurnOver's cursor is on (a held "Mail menu" message hid the items, 8 Oct 2026).
        Braille.item(Speech.objectPropertiesSpeech(obj, reason: .focus).joined(separator: ", "))
    }

    /// The heading above an item: the nearest item before it that is dimmed, has a title, no shortcut and no submenu,
    /// and starts its section (first in the menu, or just after a separator). Not every dimmed item: an unavailable
    /// command is not a heading.
    static func isHeading(_ item: AXUIElement) -> Bool {
        guard (item.attr(kAXEnabledAttribute) as? Bool) == false, !(item.string(kAXTitleAttribute) ?? "").isEmpty,
              item.elements(kAXChildrenAttribute).isEmpty, let menu = item.element(kAXParentAttribute) else { return false }
        let kids = menu.elements(kAXChildrenAttribute)
        guard let i = kids.firstIndex(where: { $0.isSame(item) }) else { return false }
        let afterSeparator = i == 0 || (kids[i - 1].string(kAXTitleAttribute) ?? "").isEmpty
        let sameKindNext = i + 1 < kids.count && (kids[i + 1].string(kAXIdentifierAttribute) ?? "") == (item.string(kAXIdentifierAttribute) ?? "")
        return afterSeparator && sameKindNext
    }

    static func heading(of item: AXUIElement) -> String? {
        guard let menu = item.element(kAXParentAttribute) else { return nil }
        let kids = menu.elements(kAXChildrenAttribute)
        guard let i = kids.firstIndex(where: { $0.isSame(item) }) else { return nil }
        var j = i - 1
        while j >= 0 {
            let k = kids[j]
            let title = k.string(kAXTitleAttribute) ?? ""
            if title.isEmpty { return nil }   // a separator: this section has no heading
            let enabled = (k.attr(kAXEnabledAttribute) as? Bool) ?? true
            // ...and is the same kind of item as those under it (Mail gives its account headings its mailbox items'
            // identifier). Typing in Mail's context menu dims every command that doesn't match, and "Mark as
            // Unread" was read as a heading (5 Oct 2026).
            if !enabled, (k.string("AXMenuItemCmdChar") ?? "").isEmpty, k.elements(kAXChildrenAttribute).isEmpty,
               j == 0 || (kids[j - 1].string(kAXTitleAttribute) ?? "").isEmpty,
               (k.string(kAXIdentifierAttribute) ?? "") == (item.string(kAXIdentifierAttribute) ?? "") {
                return title
            }
            j -= 1
        }
        return nil
    }

    /// A name for an item with none: a field's placeholder or description, or a text inside it.
    static func innerName(_ item: AXUIElement) -> String? {
        var queue = item.elements(kAXChildrenAttribute); var seen = 0
        while !queue.isEmpty, seen < 20 {
            let e = queue.removeFirst(); seen += 1
            for a in [kAXPlaceholderValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
                if let s = e.string(a)?.trimmingCharacters(in: .whitespaces), !s.isEmpty {
                    return e.role == "AXTextField" ? "\(s), edit" : s
                }
            }
            queue.append(contentsOf: e.elements(kAXChildrenAttribute))
        }
        return nil
    }
    /// The highlighted item of a submenu just opened by a key, spoken after the submenu's name.
    private var pendingSubmenuItem: AXUIElement?
    private var lastMenuStart = Date.distantPast
    private var settlingSelection: AXUIElement?
    private var settleScheduled = false

    override func handleEvent(_ event: Event, next: () -> Void) {
        // A real move of the focus lets go of the held bar, silently; the event is then handled as always (issue 353).
        if Self.heldBar != nil,
           MenuBarOwner.letsGoOfBar(event.kind, isWhereItCameFrom: event.kind == .gainFocus && event.obj.isSameElement(as: Self.cameFrom)) {
            Self.letGoOfBar()
        }
        // The arrows stepping round a menu to wrap: the items passed are not spoken, only the one landed on.
        if event.kind == .selection, Date() < quietUntil { return }
        if event.kind == .menuEnd {
            // Only when the whole menu has gone: a submenu closing as the arrows move on (Mail opens each one it
            // passes) cleared this, and the item it had just said was said again.
            guard !AXHandler.shared.isMenuOpen else { return }
            lastItem = nil; lastSpoken = nil; lastHeading = nil
            Self.forgetDockSoon()
            if API.focusObject?.role == .menuItem || API.focusObject?.role == .menu {
                let pid = event.obj.pid
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if !AXHandler.shared.isMenuOpen { AXHandler.shared.refocus(pid: pid) } }
            }
        }
        if event.kind == .selection || event.kind == .gainFocus, let (el, at) = lastSpoken, Self.sameItem(event.obj.element, el), Date().timeIntervalSince(at) < 1 {
            return   // the menu reported what the arrow script already spoke
        }
        if event.kind == .selection, [.menuItem, .checkMenuItem, .radioMenuItem].contains(event.obj.role) {
            // Just after a menu opens, the highlight can be reported twice in quick succession (a VPN app's
            // "My Devices", then its search field): wait a moment and read only the last report.
            if Date().timeIntervalSince(lastMenuStart) < 0.3 {
                settlingSelection = event.obj.element
                if !settleScheduled {
                    settleScheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
                        guard let self else { return }
                        self.settleScheduled = false
                        guard let i = self.settlingSelection, AXHandler.shared.isMenuOpen else { return }
                        self.settlingSelection = nil
                        if self.lastSpoken.map({ Self.sameItem($0.0, i) && Date().timeIntervalSince($0.1) < 1 }) ?? false { return }
                        self.lastItem = i; self.lastSpoken = (i, Date())
                        Speech.speakObject(ObjectFactory.make(i), reason: .focus)
                    }
                }
                return
            }
            // The menu's own report of its highlight is the truth: remember it, and say it once.
            lastItem = event.obj.element
            lastSpoken = (event.obj.element, Date())
        }
        if event.kind == .menuStart {
            // A submenu the app opened by itself as Up or Down passed its item (Mail does, for each one): not news,
            // and saying "All Junk submenu" at every step buried the list. Right or Return still announce it.
            if AXHandler.shared.openMenus.count > 1, ["upArrow", "downArrow"].contains(where: { InputManager.lastKeyIdentifier.hasSuffix($0) }),
               Date().timeIntervalSince(InputManager.lastKeyDownAt) < 0.8 {
                lastMenuStart = Date()
                return
            }
            lastMenuStart = Date()
            lastItem = nil
            next()
            // Only an item of the menu that just opened (a VPN app's menu reported a stale "Forum" from elsewhere),
            // and not one already spoken.
            let pending = pendingSubmenuItem
            pendingSubmenuItem = nil
            let menu = event.obj.element
            // A submenu's highlight can settle a moment after it opens (a VPN app's search field takes it from the
            // first device); read where it settles, once.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, AXHandler.shared.isMenuOpen, self.settlingSelection == nil, !self.settleScheduled else { return }
                guard let i = AXHandler.shared.highlightedMenuItem() ?? pending, i.element(kAXParentAttribute)?.isSame(menu) ?? false,
                      !(self.lastSpoken.map { Self.sameItem($0.0, i) && Date().timeIntervalSince($0.1) < 1 } ?? false) else { return }
                self.lastItem = i; self.lastSpoken = (i, Date())
                Speech.speakObject(ObjectFactory.make(i), reason: .focus)
            }
            return
        }
        next()
    }
}
