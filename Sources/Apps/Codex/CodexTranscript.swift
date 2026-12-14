// SPDX-License-Identifier: GPL-3.0-or-later
import ApplicationServices
import Foundation
import TurnOverAX

/// Codex desktop 26.1201.41126 puts a screen-reader heading before each speaker's content.
/// Read only the siblings belonging to the assistant. The sidebar and the editor can contain chat text too.
nonisolated package enum CodexTranscript {
    package struct Page: Equatable, Sendable {
        package var window: ElementKey
        package var address: String
        package var title: String
        var anchor: ElementKey? = nil

        var identified: Bool { !address.isEmpty || !title.isEmpty || anchor != nil }

        package func sameChat(as other: Self) -> Bool {
            guard window == other.window else { return false }
            if !address.isEmpty || !other.address.isEmpty { return address == other.address }
            if !title.isEmpty || !other.title.isEmpty { return title == other.title }
            return anchor != nil && anchor == other.anchor
        }
    }

    package struct Reading: Sendable {
        package var page: Page
        package var speaker: ElementKey?
        package var reply: String
        package var responding: Bool
        var web: AXUIElement?
        var selection: AXUIElement?
        var documentTitle = ""
        var composer: ElementKey?
        var focus: ElementKey?
        var focusedByEvent = false
        var firstTurn: ElementKey?
        var firstTurnContent: Int?
    }

    struct FocusedTitle: Equatable, Sendable {
        let web: ElementKey
        let name: String
        let fromDocument: Bool
        let reportedFocus: ElementKey?
    }

    struct SwitchFocusEvidence: Sendable {
        let window: ElementKey
        let previousFocus: ElementKey?
        let caretWebAreas: Set<ElementKey>
        let reportedFocus: ElementKey?
        let reportedWeb: ElementKey?
    }

    private struct SwitchFocus {
        let web: AXUIElement
        let focus: AXUIElement
        let reported: Bool
    }

    static func name(_ element: AXUIElement) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let text = element.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return ""
    }

    static func chatTitle(_ value: String) -> String {
        var title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" – ChatGPT", " — ChatGPT", " - ChatGPT", " – Codex", " — Codex", " - Codex"] where title.hasSuffix(suffix) {
            title.removeLast(suffix.count)
            break
        }
        return ["chatgpt", "codex", "openai codex"].contains(title.lowercased()) ? "" : title
    }

    static func chatAddress(_ area: AXUIElement) -> String {
        let raw = area.attr(kAXURLAttribute)
        guard let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:)) else { return "" }
        // The shell URL can be identical in every chat. Only a conversation route identifies a chat.
        let components = (url.path + "/" + (url.fragment ?? "")).split(separator: "/")
        for (route, id) in zip(components, components.dropFirst()) where ["c", "thread", "threads", "conversation", "conversations", "local"].contains(route) {
            return String(route) + "/" + String(id)
        }
        return ""
    }

    private struct ReadingReturnAnchor: Hashable {
        let title: String
        let firstTurn: ElementKey
    }

    package static func readingReturnIdentity(in web: AXUIElement) -> AnyHashable? {
        let budget = AXWalkBudget(request: AXWalkRequest(), duration: 75_000_000, maxVisits: 70, maxAXQueries: 120)
        return AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
            let route = chatAddress(web)
            if !route.isEmpty, budget.check() { return route }
            // Codex sometimes exposes the same shell URL in every chat. Require its titled transcript and first turn.
            let title = chatTitle(name(web))
            guard !title.isEmpty, let first = boundarySpeaker(in: web, budget: budget), budget.check() else { return nil }
            return ReadingReturnAnchor(title: title, firstTurn: first)
        }
    }

    private enum Speaker { case user, assistant }

    private static func speaker(_ element: AXUIElement) -> Speaker? {
        guard element.role == "AXHeading" else { return nil }
        let classes = element.attr("AXDOMClassList") as? [String] ?? []
        guard classes.contains("sr-only") || (classes.isEmpty && (element.int("AXHeadingLevel") ?? element.int(kAXValueAttribute)) == 4) else { return nil }
        // The two role headings have the same classes. If the provider leaves a heading unnamed,
        // Chromium gives its accessible text to its static-text child.
        let own = name(element)
        let title = own.isEmpty ? element.elements(kAXChildrenAttribute).map(name).joined(separator: " ") : own
        switch title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "chatgpt said:", "chatgpt said", "codex said:", "codex said": return .assistant
        case "you said:", "you said": return .user
        default: return nil
        }
    }

    private static func isStopButton(_ element: AXUIElement) -> Bool {
        ["stop", "stop response", "stop generation", "stop generating", "stop current turn"].contains(name(element).lowercased())
    }

    private static let excluded = Set(["AXTextArea", "AXTextField", "AXComboBox", "AXToolbar", "AXMenu", "AXMenuBar",
                                       "AXTabGroup", "AXScrollBar", "AXCheckBox", "AXPopUpButton", "AXDisclosureTriangle"])
    private static let excludedGroups = Set(["AXLandmarkNavigation", "AXLandmarkComplementary", "AXLandmarkBanner",
                                             "AXLandmarkContentInfo", "AXApplicationLog", "AXApplicationStatus", "AXApplicationAlert"])

    private static func outsideReply(_ element: AXUIElement, role: String) -> Bool {
        excluded.contains(role) || (role == "AXGroup" && excludedGroups.contains(element.string(kAXSubroleAttribute) ?? ""))
    }

    /// Read a bounded set of sibling subtrees, in document order. Never climb out into the surrounding window.
    private static func reply(after heading: AXUIElement, budget: AXWalkBudget) -> String {
        var successors: ArraySlice<AXUIElement> = []
        var branch = heading
        for _ in 0..<5 {
            guard let parent = branch.element(kAXParentAttribute), budget.check() else { return "" }
            let siblings = parent.elements(kAXChildrenAttribute)
            guard let index = siblings.firstIndex(where: { $0.isSame(branch) }) else { return "" }
            successors = siblings.dropFirst(index + 1)
            if !successors.isEmpty { break }
            // Some providers preserve a wrapper around just the role heading. Never leave a message
            // that already has other content before that heading, or the document that owns it.
            guard siblings.count == 1, parent.role == "AXGroup", (parent.string(kAXSubroleAttribute) ?? "").isEmpty else { return "" }
            branch = parent
        }
        var parts: [String] = [], markdown: [String] = []
        var foundMarkdown = false
        var reachedBoundary = false
        var visited = Set<ElementKey>()
        func append(_ element: AXUIElement, depth: Int, inMarkdown: Bool = false) {
            guard !reachedBoundary, budget.visit(), budget.depth(depth), visited.insert(ElementKey(element)).inserted else { return }
            let role = element.role
            if (role == "AXHeading" && speaker(element) != nil) || role == "AXTextArea" || role == "AXTextField" { reachedBoundary = true; return }
            if outsideReply(element, role: role) && !(inMarkdown && element.string(kAXSubroleAttribute) == "AXApplicationLog") { return }
            if role == "AXButton" || role == "AXWebArea" { return }
            // These classes come from the desktop renderer. Chromium can flatten the group, in
            // which case the speaker heading and its accessible text remain the fallback.
            var prose = inMarkdown
            if role == "AXGroup" || role == "AXParagraph" {
                let classes = element.attr("AXDOMClassList") as? [String] ?? []
                if classes.contains("content-oxuumP") || classes.contains("paragraph-gJJthE") || classes.contains(where: { $0.hasPrefix("activeCommentary-") }) { return }
                if classes.contains(where: { $0.hasPrefix("MarkdownRoot-") }) { prose = true; foundMarkdown = true }
            }
            let value: String
            if role == "AXStaticText" {
                value = element.string(kAXValueAttribute) ?? name(element)
            } else {
                let children = element.elements(kAXChildrenAttribute)
                if !children.isEmpty {
                    for child in children { append(child, depth: depth + 1, inMarkdown: prose) }
                    return
                }
                guard ["AXHeading", "AXLink", "AXImage"].contains(role) else { return }
                value = name(element)
            }
            guard !value.isEmpty else { return }
            if prose { markdown.append(value) } else { parts.append(value) }
        }
        for sibling in successors {
            let role = sibling.role
            if outsideReply(sibling, role: role) || role == "AXWebArea" { break }
            append(sibling, depth: 0)
            if reachedBoundary || !budget.check() { break }
        }
        return (foundMarkdown ? markdown : parts).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCurrent(_ element: AXUIElement) -> Bool {
        element.attr(kAXSelectedAttribute) as? Bool == true ||
        [element.string("AXARIACurrent"), element.string("AXCurrent")].contains("page") ||
        ((element.role == "AXTab" || element.string(kAXSubroleAttribute) == "AXTabButton") && element.int(kAXValueAttribute) == 1)
    }

    /// The active content tab list uses its active item's title as its own accessible label.
    /// A sidebar link must be explicitly current with a matching conversation route.
    private static func currentSelection(in area: AXUIElement, address: String, budget: AXWalkBudget) -> AXUIElement? {
        var queue = [(area, false)], next = 0
        while next < queue.count, next < 300, budget.visit() {
            let (node, inSidebar) = queue[next]
            next += 1
            let role = node.role
            if inSidebar && (role == "AXLink" || role == "AXRow" || role == "AXButton") && isCurrent(node) {
                let link = chatAddress(node)
                if !link.isEmpty && (address.isEmpty || address == link) { return node }
            }
            if role == "AXTabGroup", !inSidebar {
                let title = chatTitle(name(node))
                if !title.isEmpty, let active = node.elements(kAXChildrenAttribute).first(where: {
                        ($0.role == "AXTab" || $0.string(kAXSubroleAttribute) == "AXTabButton") && isCurrent($0) && name($0) == title
                }) { return active }
                continue
            }
            let subrole = role == "AXGroup" ? node.string(kAXSubroleAttribute) : nil
            if subrole == "AXLandmarkMain" || role == "AXTextArea" || role == "AXStaticText" { continue }
            let nav = inSidebar || subrole == "AXLandmarkNavigation" || role == "AXOutline"
            if role != "AXLink" && role != "AXButton" {
                queue.append(contentsOf: node.elements(kAXChildrenAttribute).map { ($0, nav) })
            }
        }
        return nil
    }

    /// Some versions expose only the app name. The first speaker remains in the same chat
    /// as later turns arrive, and is replaced when that window loads a different transcript.
    static func boundarySpeaker(in web: AXUIElement, budget: AXWalkBudget, fromEnd: Bool = false) -> ElementKey? {
        var stack = [web], seen = Set<ElementKey>()
        while let element = stack.popLast(), budget.visit() {
            let key = ElementKey(element)
            guard seen.insert(key).inserted else { continue }
            let role = element.role
            if role == "AXHeading", speaker(element) != nil { return key }
            if outsideReply(element, role: role) || (role == "AXWebArea" && !element.isSame(web)) { continue }
            if !["AXStaticText", "AXLink", "AXButton", "AXImage"].contains(role) {
                let children = element.elements(kAXChildrenAttribute)
                stack.append(contentsOf: fromEnd ? children : Array(children.reversed()))
            }
        }
        return nil
    }

    // Keep only an in-process hash of the transcript content.
    static func turnContent(_ heading: ElementKey?, budget: AXWalkBudget) -> Int? {
        guard let heading else { return nil }
        let text = reply(after: heading.element, budget: budget)
        return text.isEmpty ? nil : text.hashValue
    }

    static func present(_ reading: Reading, window: AXUIElement) -> Bool {
        guard reading.page.window == ElementKey(window) else { return false }
        if let web = reading.web, web.role != "AXWebArea" { return false }
        if let anchor = reading.page.anchor, anchor.element.role == "?" { return false }
        if let link = reading.selection, !isCurrent(link) { return false }
        let address = reading.web.map(chatAddress) ?? ""
        if !address.isEmpty && reading.page.address != address { return false }
        let native = chatTitle(name(window))
        if !native.isEmpty { return native == reading.page.title }
        let document = reading.web.map { chatTitle(name($0)) } ?? ""
        return document.isEmpty || reading.page.title == document
    }

    /// A numbered switch can expose the destination title before its transcript is ready to walk.
    static func focusedTitle(pid: pid_t, evidence: SwitchFocusEvidence, request: AXWalkRequest) -> FocusedTitle? {
        let budget = AXWalkBudget(request: request, duration: 300_000_000, maxVisits: 140, maxAXQueries: 360)
        return AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
            let app = AXUIElementCreateApplication(pid)
            guard app.element(kAXFocusedWindowAttribute).map(ElementKey.init) == evidence.window,
                  let selected = switchFocus(in: app, evidence: evidence, budget: budget) else { return nil }
            let document = chatTitle(name(selected.web))
            let title = document.isEmpty ? chatTitle(name(evidence.window.element)) : document
            guard !title.isEmpty,
                  selected.reported || app.element(kAXFocusedUIElementAttribute)?.isSame(selected.focus) == true,
                  app.element(kAXFocusedWindowAttribute).map(ElementKey.init) == evidence.window, budget.check() else { return nil }
            return FocusedTitle(web: ElementKey(selected.web), name: title, fromDocument: !document.isEmpty,
                                reportedFocus: selected.reported ? ElementKey(selected.focus) : nil)
        }
    }

    private static func switchFocus(in app: AXUIElement, evidence: SwitchFocusEvidence, budget: AXWalkBudget) -> SwitchFocus? {
        let native = app.element(kAXFocusedUIElementAttribute)
        if let focus = evidence.reportedFocus,
           let web = reportedWebArea(for: focus, evidence: evidence, budget: budget) {
            guard nativeSupportsReportedFocus(native, focus: focus, web: ElementKey(web), evidence: evidence, budget: budget) else { return nil }
            return SwitchFocus(web: web, focus: focus.element, reported: true)
        }
        guard let native else { return nil }
        let focusedWeb = containingWebArea(native, budget: budget)
        guard let web = focusedWeb ?? caretWebArea(in: native, matching: evidence.caretWebAreas, budget: budget) else { return nil }
        if let owner = web.element(kAXWindowAttribute) {
            guard ElementKey(owner) == evidence.window else { return nil }
        } else if focusedWeb == nil {
            guard windowAncestor(of: native, budget: budget) == evidence.window else { return nil }
        }
        return SwitchFocus(web: web, focus: native, reported: false)
    }

    // Codex reports the editor as focused even when that editor's AXParent chain does not reach its WebArea.
    // The actual caret event names the WebArea; its descendants must contain the exact editor TurnOver received.
    private static func reportedWebArea(for focus: ElementKey, evidence: SwitchFocusEvidence,
                                        budget: AXWalkBudget) -> AXUIElement? {
        var selected: AXUIElement?
        let candidates = evidence.reportedWeb.map { [$0] } ?? Array(evidence.caretWebAreas)
        for root in candidates where evidence.caretWebAreas.contains(root) {
            let web = root.element
            guard web.role == "AXWebArea" else { continue }
            if let owner = web.element(kAXWindowAttribute) {
                guard ElementKey(owner) == evidence.window else { continue }
            } else {
                guard contains(root, in: evidence.window.element, transcript: false, budget: budget) else { continue }
            }
            guard root == evidence.reportedWeb || contains(focus, in: web, transcript: true, budget: budget) else { continue }
            guard selected == nil else { return nil }
            selected = web
        }
        return budget.check() ? selected : nil
    }

    private static func nativeSupportsReportedFocus(_ native: AXUIElement?, focus: ElementKey, web: ElementKey,
                                                   evidence: SwitchFocusEvidence, budget: AXWalkBudget) -> Bool {
        guard let native else { return true }
        let key = ElementKey(native)
        if key == focus || key == web || key == evidence.previousFocus || key == evidence.window { return true }
        if native.role == "AXApplication" { return true }
        if let nativeWeb = containingWebArea(native, budget: budget) { return ElementKey(nativeWeb) == web }
        return caretWebArea(in: native, matching: [web], budget: budget).map(ElementKey.init) == web
    }

    private static func contains(_ target: ElementKey, in root: AXUIElement, transcript: Bool, budget: AXWalkBudget) -> Bool {
        var pending = [root]
        var seen = Set<ElementKey>()
        while let element = pending.popLast(), budget.visit() {
            let key = ElementKey(element)
            if key == target { return true }
            guard seen.insert(key).inserted else { continue }
            let role = element.role
            if role == "AXWebArea" && !element.isSame(root) { continue }
            if transcript, outsideReply(element, role: role) { continue }
            if !["AXStaticText", "AXLink", "AXButton", "AXImage"].contains(role) {
                pending.append(contentsOf: element.elements(kAXChildrenAttribute))
            }
        }
        return false
    }

    private static func caretWebArea(in host: AXUIElement, matching notified: Set<ElementKey>,
                                    budget: AXWalkBudget) -> AXUIElement? {
        var pending = [host]
        var seen = Set<ElementKey>()
        var web: AXUIElement?
        guard !notified.isEmpty, ["AXGroup", "AXScrollArea"].contains(host.role) else { return nil }
        while let element = pending.popLast() {
            guard budget.visit() else { return nil }
            guard seen.insert(ElementKey(element)).inserted else { continue }
            switch element.role {
            case "AXWebArea":
                guard web == nil, notified.contains(ElementKey(element)) else { return nil }
                web = element
            case "AXWindow", "AXApplication": return nil
            default: pending.append(contentsOf: element.elements(kAXChildrenAttribute))
            }
        }
        return web
    }

    private static func windowAncestor(of element: AXUIElement, budget: AXWalkBudget) -> ElementKey? {
        var node: AXUIElement? = element
        while let current = node, budget.visit() {
            if current.role == "AXWindow" { return ElementKey(current) }
            if current.role == "AXApplication" { break }
            node = current.element(kAXParentAttribute)
        }
        return nil
    }

    static func collect(pid: pid_t, request: AXWalkRequest, latest: Bool = false,
                        switchEvidence: SwitchFocusEvidence? = nil, manualWeb: ElementKey? = nil) -> Reading? {
        let budget = AXWalkBudget(request: request, duration: latest ? 3_000_000_000 : 1_500_000_000, maxVisits: 7500, maxAXQueries: 20000)
        return AXReadScope.with(while: { budget.check() }, onQuery: { budget.admitAXQuery() }, onResult: { budget.record($0) }) {
            let app = AXUIElementCreateApplication(pid)
            guard let window = app.element(kAXFocusedWindowAttribute) else { return nil }
            var reading: Reading?
            if let switchEvidence {
                guard switchEvidence.window == ElementKey(window),
                      let selected = switchFocus(in: app, evidence: switchEvidence, budget: budget) else { return nil }
                reading = read(window: window, web: selected.web, budget: budget, latest: latest, switching: true)
                reading?.focus = ElementKey(selected.focus)
                reading?.focusedByEvent = selected.reported
            } else if let web = manualWeb?.element {
                // A held read-latest command belongs to the document that released it, even in a multi-pane window.
                guard web.role == "AXWebArea" else { return nil }
                if let owner = web.element(kAXWindowAttribute), !owner.isSame(window) { return nil }
                reading = read(window: window, web: web, budget: budget, latest: true)
            } else if let web = window.firstDescendant(role: "AXWebArea", maxVisited: 110) {
                reading = read(window: window, web: web, budget: budget, latest: latest)
            } else {
                reading = Reading(page: Page(window: ElementKey(window), address: "", title: chatTitle(name(window))),
                                  speaker: nil, reply: "", responding: false)
            }
            // A reply from a window that left the front during the read must never reach speech.
            guard budget.check(), app.element(kAXFocusedWindowAttribute)?.isSame(window) == true else { return nil }
            return reading
        }
    }

    private static func containingWebArea(_ focus: AXUIElement, budget: AXWalkBudget) -> AXUIElement? {
        var node: AXUIElement? = focus
        for _ in 0..<50 {
            guard let current = node, budget.visit() else { break }
            switch current.role {
            case "AXWebArea": return current
            case "AXWindow", "AXApplication": return nil
            default: node = current.element(kAXParentAttribute)
            }
        }
        return nil
    }

    static func inside(_ element: AXUIElement, web: AXUIElement, budget: AXWalkBudget) -> Bool {
        var node: AXUIElement? = element
        for _ in 0..<50 {
            guard let current = node, budget.visit() else { return false }
            if current.isSame(web) { return true }
            if ["AXWebArea", "AXWindow", "AXApplication"].contains(current.role) { return false }
            node = current.element(kAXParentAttribute)
        }
        return false
    }

    package static func read(window: AXUIElement, web: AXUIElement, budget: AXWalkBudget, latest: Bool = false,
                             switching: Bool = false) -> Reading? {
        let native = chatTitle(name(window)), document = chatTitle(name(web))
        var page = Page(window: ElementKey(window), address: chatAddress(web), title: native.isEmpty ? document : native)
        var reading = Reading(page: page, speaker: nil, reply: "", responding: false, web: web, documentTitle: document)
        if switching {
            reading.firstTurn = boundarySpeaker(in: web, budget: budget)
            reading.firstTurnContent = turnContent(reading.firstTurn, budget: budget)
        }
        if (page.title.isEmpty || switching), let link = currentSelection(in: web, address: page.address, budget: budget) {
            if page.title.isEmpty { page.title = chatTitle(name(link)) }
            if page.address.isEmpty { page.address = chatAddress(link) }
            reading.page = page
            reading.selection = link
        }
        if !reading.page.identified {
            reading.page.anchor = boundarySpeaker(in: web, budget: budget) ?? ElementKey(web)
        }
        // Start at the end: even in an old conversation, the editor and the newest turn are nearby.
        var stack = [web], seen = Set<ElementKey>()
        while let element = stack.popLast() {
            guard budget.visit() else { return nil }
            guard seen.insert(ElementKey(element)).inserted else { continue }
            let role = element.role
            if switching, role == "AXTextArea", name(element) == "Work with Codex" {
                reading.composer = ElementKey(element)
            }
            if role == "AXButton" {
                if isStopButton(element) { reading.responding = true }
                continue
            }
            if role == "AXToolbar" {
                // The composer can put its Stop button in a toolbar. Inspect controls only.
                var controls = Array(element.elements(kAXChildrenAttribute).reversed())
                var count = 0
                while let control = controls.popLast(), count < 48, budget.visit() {
                    count += 1
                    if control.role == "AXButton" {
                        if isStopButton(control) { reading.responding = true; break }
                    } else if control.role == "AXGroup" { controls += control.elements(kAXChildrenAttribute) }
                }
                continue
            }
            if outsideReply(element, role: role) || (role == "AXWebArea" && !element.isSame(web)) { continue }
            if role == "AXHeading", let kind = speaker(element) {
                if kind == .user && latest { continue }
                reading.speaker = ElementKey(element)
                if kind == .assistant { reading.reply = reply(after: element, budget: budget) }
                return budget.check() ? reading : nil
            }
            if !["AXStaticText", "AXLink", "AXImage"].contains(role) { stack.append(contentsOf: element.elements(kAXChildrenAttribute)) }
        }
        return budget.check() ? reading : nil
    }
}
