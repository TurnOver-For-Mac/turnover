// SPDX-License-Identifier: GPL-3.0-or-later
// App modules (NVDA: appModuleHandler.AppModule). One per running application,
// keyed by bundle identifier: it can choose object classes for the app's
// controls, redirect a misreported focus, handle the app's events before the
// objects do, and carry scripts that work anywhere in that app. An app with no
// module of its own gets the base class.
import Foundation
import AppKit
import ApplicationServices

open class AppModule: ScriptableObject {
    public let pid: pid_t
    public let bundleIdentifier: String
    public let appName: String

    public required init(pid: pid_t, bundleIdentifier: String, appName: String) {
        self.pid = pid; self.bundleIdentifier = bundleIdentifier; self.appName = appName
        super.init()
    }

    /// NVDA: chooseNVDAObjectOverlayClasses — a class for this element, or nil for the default.
    open func objectClass(for element: AXUIElement, role: Role, subrole: String?) -> TurnOverObject.Type? { nil }

    /// Supplement the app's spelling marks with macOS's checker. With no marks, the checker is always a fallback.
    open var supplementsSpellingMarks: Bool { true }

    /// TurnOver's extra boundary sound after a native caret movement key was sent to this app. Apps that
    /// already sound that boundary can opt out; TurnOver-owned review and structural navigation keep theirs.
    open var playsNativeCaretBoundarySound: Bool { true }

    /// Return in an editable field sent its text rather than making a new line (the text got shorter). `fieldName` is
    /// the field's name. Nothing by default; an app that wants "sent" said overrides it (19 Nov 2026).
    open func returnSentText(inField fieldName: String) {}

    /// The app supplies its own spelling corrections and dictionary through its native context menu.
    open var usesNativeSpellingMenu: Bool { false }

    /// Group-based popups remain app-owned; they must not enter native menu tracking.
    open var handlesGroupMenus: Bool { false }

    /// The app owns formatting-shortcut feedback, including when a shortcut passes through without a script.
    open var handlesNativeFormattingShortcuts: Bool { false }

    /// Text in a cell whose app-specific ancestry is not covered by the ordinary table/row walk.
    open func isTableCellText(_ element: AXUIElement) -> Bool { false }

    /// 7 Dec 2026, Codex (#446): a repeated foreground announcement can signal a new reply.
    open func receivedForegroundAnnouncement(_ text: String) {}

    /// Codex can learn the same chat title from the document before this window announces it.
    /// Return true only when the module has already spoken this title for this window.
    open func alreadyAnnouncedWindowTitle(_ title: String, in window: AXUIElement) -> Bool { false }

    /// Suppress native news already reported by the module. The key and elapsed time are captured at arrival.
    open func ignoresAnnouncement(_ text: String, after key: String, elapsed: TimeInterval) -> Bool { false }

    /// An app-specific hint, or nil to use the ordinary control hint. An empty string suppresses the hint.
    open func hint(for object: TurnOverObject) -> String? { nil }

    /// Supplement a detailed format report when accessibility supplies no paragraph alignment.
    /// Implementations return on main; an app with no additional information returns an empty string.
    open func paragraphFormatting(_ completion: @escaping @MainActor (String) -> Void) { completion("") }

    /// A grid's selection changed while the focus is in it (AXSelectedCellsChanged; `count` cells now selected). True
    /// if the module has said what is needed; false for TurnOver's own handling (one cell selected: it is the focus).
    open func gridSelectionChanged(_ table: AXUIElement, count: Int) -> Bool { false }

    /// An element the module reads as a document in browse mode though it isn't a web area (Preview's pages), or nil.
    open func browseRoot(for element: AXUIElement, ancestors: [TurnOverObject]) -> AXUIElement? { nil }

    /// The module's document in a window now, for a page that was replaced (Kindle's next sign-in step), or nil.
    open func browseRoot(inWindow window: AXUIElement) -> AXUIElement? { nil }

    /// Pages whose controls can't be given the keyboard by accessibility (Kindle's iOS web view): Tab in browse mode
    /// moves the reading position to the next control and reads it, rather than sending Tab nowhere.
    open var browseTabMovesReadingPosition: Bool { false }

    /// Say all reached the end of `obj`'s text: the module may carry on (Kindle turns the page) and call `resume` with
    /// where to read next. True when it will; say all then waits rather than saying "end of document".
    open func sayAllReachedEnd(_ obj: TurnOverObject, resume: @escaping (TextInfo) -> Void) -> Bool { false }

    /// A field whose focus can't be set by accessibility: the module may put the keyboard there itself (a click).
    /// True when it did.
    open func takeFocus(_ element: AXUIElement) -> Bool { false }

    /// The roles this app's pages answer by the keyboard and not by accessibility's press: browse mode puts the
    /// keyboard on such a control and sends Return, where it would have pressed it. Empty: the press, as everywhere.
    open var rolesPressedByKeyboard: Set<String> { [] }

    /// Adopt the destination of a linked-item or window-spot jump. Return the element the reader can continue
    /// from, or nil when the destination is outside this reader. The caller places and announces the review cursor.
    open func adoptReading(_ element: AXUIElement, within region: AXUIElement?) -> AXUIElement? { nil }

    /// Where this module's own reader is reading, and when it last moved, when it keeps a position of its own that its
    /// arrows move (the media reader's pane and item): a linked-item jump starts there if it moved after the review
    /// cursor. Nil when the review cursor and the focus say it, or when the reader doesn't have the keys.
    open func readingPosition() -> (element: AXUIElement, movedAt: Date)? { nil }

    /// Where Escape from a toolbar control goes in this window (ToolbarKeys): the window's main content as this app
    /// knows it, or nil for the general rule (the place the keyboard was before the toolbar, else the first control
    /// outside the toolbar).
    open func toolbarEscapeTarget(in window: AXUIElement) -> AXUIElement? { nil }

    /// Where the app misreports its focus, the element that really has it.
    open func redirectFocus(_ element: AXUIElement) -> AXUIElement? { nil }

    /// A focus event the module will ignore, asked before anything acts on it: the speech for the focus before
    /// is not dropped for it (Word's page blipping between a dialog's fields cut each field to its first letter;
    /// A tester, 16 Oct 2026).
    open func ignoresFocus(_ event: Event) -> Bool { false }

    /// A module may use a typing key the resolver would otherwise give to the browse mode trap.
    open func scriptForBrowseModeTrap(_ gesture: KeyboardGesture, in document: BrowseModeDocument) -> Script? { nil }

    /// Whether the focused field should keep focus mode across a new address in this document.
    open func keepsFocusModeOnPageChange(in document: BrowseModeDocument) -> Bool { false }

    /// What to say when this window comes to the front, in place of "<app>, <title>, window" (17 Nov 2026: Finder's Quick
    /// Look says the selected file's name). Nil: the announcement exactly as the reader makes it. An empty string: nothing.
    open func windowAnnouncement(for window: AXUIElement, title: String) -> String? { nil }

    /// Events for every object in the app pass here first (NVDA: event_* with nextHandler).
    open func handleEvent(_ event: Event, next: () -> Void) {
        switch event.kind {
        case .appModuleGainFocus: event_appModuleGainFocus()
        case .appModuleLoseFocus: event_appModuleLoseFocus()
        default: break
        }
        next()
    }
    open func event_appModuleGainFocus() {}
    open func event_appModuleLoseFocus() {}

    /// The app quit or TurnOver is stopping.
    open func terminate() {}

    /// This application's own section of the TurnOver menu (NVDA: an add-on's settings panel): empty by default.
    open func menuItems() -> [MenuItem] { [] }

    open var isAlive: Bool { NSRunningApplication(processIdentifier: pid) != nil }
}

public final class AppModuleHandler {
    public static let shared = AppModuleHandler()
    private var registry: [String: AppModule.Type] = [:]
    private var recipes: [String: AppModule.Type] = [:]
    private var modules: [pid_t: AppModule] = [:]
    private let lock = NSLock()

    private func resolvedType(for bundle: String) -> AppModule.Type? { recipes[bundle] ?? registry[bundle] }

    /// The module class registered for an app, if any (the plugin checker's clash check).
    public func moduleType(for bundleIdentifier: String) -> AppModule.Type? {
        lock.lock(); defer { lock.unlock() }
        return resolvedType(for: bundleIdentifier)
    }

    public func register(_ type: AppModule.Type, for bundleIdentifier: String) {
        lock.lock()
        registry[bundleIdentifier] = type
        let resolved = resolvedType(for: bundleIdentifier) ?? AppModule.self
        let gone = evict { $0.bundleIdentifier == bundleIdentifier && Swift.type(of: $0) != resolved }
        lock.unlock()
        gone.forEach { $0.terminate() }
    }

    public func unregister(bundleIdentifier: String) {
        lock.lock()
        registry.removeValue(forKey: bundleIdentifier)
        let resolved = resolvedType(for: bundleIdentifier) ?? AppModule.self
        let gone = evict { $0.bundleIdentifier == bundleIdentifier && Swift.type(of: $0) != resolved }
        lock.unlock()
        gone.forEach { $0.terminate() }
    }

    /// Recipe modules may cache the recipe in their instance, even when the new recipe uses the same class.
    package func replaceRecipeModules(_ replacement: [String: AppModule.Type]) {
        lock.lock()
        let affected = Set(recipes.keys).union(replacement.keys)
        recipes = replacement
        let gone = evict { affected.contains($0.bundleIdentifier) }
        lock.unlock()
        gone.forEach { $0.terminate() }
    }

    private func evict(where matches: (AppModule) -> Bool) -> [AppModule] {
        let gone = modules.filter { matches($0.value) }
        for pid in gone.keys { modules.removeValue(forKey: pid) }
        return Array(gone.values)
    }

    /// The module for a process, created on first use (NVDA: getAppModuleFromProcessID).
    public func appModule(for pid: pid_t) -> AppModule {
        lock.lock()
        if let m = modules[pid] { lock.unlock(); return m }
        let app = NSRunningApplication(processIdentifier: pid)
        let bundle = app?.bundleIdentifier ?? "pid.\(pid)"
        let name = app?.localizedName ?? bundle
        let type = resolvedType(for: bundle) ?? AppModule.self
        lock.unlock()
        // Made outside the lock: a module whose init makes an object asks for its module again, and the lock isn't
        // recursive (a code review, 14 Oct 2026; latent until a plugin module does it).
        let m = type.init(pid: pid, bundleIdentifier: bundle, appName: name)
        lock.lock()
        if let raced = modules[pid] { lock.unlock(); return raced }
        modules[pid] = m
        lock.unlock()
        Log.info("app module \(String(describing: type)) for \(name) (\(bundle), pid \(pid))")
        return m
    }

    public func remove(pid: pid_t) {
        lock.lock(); let m = modules.removeValue(forKey: pid); lock.unlock()
        m?.terminate()
    }

    public func terminateAll() {
        lock.lock(); let all = modules.values; modules.removeAll(); lock.unlock()
        all.forEach { $0.terminate() }
    }

    public var registeredBundleIdentifiers: [String] { lock.lock(); defer { lock.unlock() }; return Array(Set(registry.keys).union(recipes.keys)) }
}
