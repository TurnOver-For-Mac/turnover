// SPDX-License-Identifier: GPL-3.0-or-later
// Mail. The message list says which messages are unread (Mail shows it only as a dot; its row offers
// the action "Read" while unread and "Unread" once read), Shift+Command+U says which way it went, and
// the compose body has a name.
import Foundation
import ApplicationServices
import AppKit

package final class MailAppModule: AppModule {
    static let bundleID = "com.apple.mail"

    required init(pid: pid_t, bundleIdentifier: String, appName: String) {
        super.init(pid: pid, bundleIdentifier: bundleIdentifier, appName: appName)
        script("mail_composeNext", String(localized: "Writing a message: the next field, including the Priority, From and Signature pop-ups", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:tab"], category: "Mail") { [weak self] g in
            guard let self, let f = API.focusObject?.element else { g.send(); return }
            self.composeMove(forward: true, from: f, g)
        }.isAvailable = { Self.place.hasPrefix("compose:") && Self.place != "compose:body" }   // Tab in the message is the message's
        script("mail_composePrevious", String(localized: "Writing a message: the previous field, including the pop-ups", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+tab"], category: "Mail") { [weak self] g in
            guard let self, let f = API.focusObject?.element else { g.send(); return }
            self.composeMove(forward: false, from: f, g)
        }.isAvailable = { Self.place.hasPrefix("compose:") }
        // Up and Down in the message list: TurnOver can read ahead when it supplies the row announcement.
        script("mail_readAhead", "In the message list: moves to and reads the next or previous message",
               gestures: ["kb:downArrow", "kb:upArrow"], category: "Mail") { [weak self] g in
            guard let self else { g.send(); return }
            self.readAhead(g)
        }.isAvailable = { Self.place == "messages" && (Self.readsAhead || KeySettings.current.useVoiceOverSpeech) }
        script("mail_toMailboxes", String(localized: "From the message list: the mailbox list (Shift Tab)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:shift+tab"], category: "Mail") { [weak self] g in
            guard let self, let f = API.focusObject?.element else { g.send(); return }
            self.focusList("mailboxes", from: f)
        }.isAvailable = { Self.place == "messages" }
        // Return in the search field: Mail searches and says nothing; the keys stayed in the field and Tab went to the
        // toolbar (8 Oct 2026). Say how many results, and go to them.
        script("mail_submitSearch", String(localized: "Searching: Return searches, says how many results, and goes to them", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:enter"], category: "Mail") { [weak self] g in
            guard let self else { g.send(); return }
            self.submitSearch(g)
        }.isAvailable = {
            // Not the Open and Save panel's own search field (17 Nov 2026): Return there is the panel's.
            guard Self.isInMailsOwnContent else { return false }
            return API.focusObject?.role == .searchField
        }
        // Command Shift D sends: say so once the compose window has gone (nothing confirmed it; a tester, 8 Oct 2026).
        script("mail_send", String(localized: "Writing a message: Command Shift D sends it, and says so", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+shift+d"], category: "Mail") { g in
            g.send()
            // Said as the compose window goes, before the window behind it is read: said 1.2 s later, it queued behind
            // that window and its message list, and the next key cut it off (12 Oct 2026: "it's not saying sent").
            Self.sending = API.focusObject.flatMap { SettingsPanePlugin.windowOf($0.element) }.map { ($0, Date()) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Self.saySentIfGone() }
        }.isAvailable = { Self.place.hasPrefix("compose:") }
        // Command ' and Command Option ' change the quote level of what is being written: say the level it is now
        // (nothing was said; a tester, 12 Oct 2026).
        for (name, desc, key) in [("mail_quoteMore", "Writing a message: increases the quote level, and says it", "kb:command+'"),
                                  ("mail_quoteLess", "Writing a message: decreases the quote level, and says it", "kb:command+option+'")] {
            script(name, desc, gestures: [key], category: "Mail") { g in
                g.send()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    guard let f = API.focusObject, let info = try? f.makeTextInfo(.caret) as? WebTextInfo else { return }
                    let lvl = (info.elementsAtStart().first?.attr("AXBlockQuoteLevel") as? NSNumber)?.intValue ?? 0
                    BufferTextInfo.lastQuoteLevel = lvl
                    Speech.speakMessage(lvl > 0 ? String(localized: "quote level \(String(lvl))", comment: "How deep a quote is in a Mail message") : String(localized: "no quote", comment: "Spoken message"))
                }
            }.isAvailable = { Self.place.hasPrefix("compose:") }
        }
        script("mail_toMessages", String(localized: "From the mailbox list: the message list (Tab)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:tab"], category: "Mail") { [weak self] g in
            guard let self, let f = API.focusObject?.element else { g.send(); return }
            self.focusList("messages", from: f)
        }.isAvailable = { Self.place == "mailboxes" }
        // Escape leaves the message being read, as in Outlook on Windows (7 Oct 2026): a message in its own
        // window closes, and the keys go back to the message list; in the main window, the list takes the keys.
        // Only while reading (browse mode): in focus mode Escape first goes back to browse mode, and in a message
        // being written it is Mail's own.
        script("mail_leaveMessage", String(localized: "Reading a message: back to the message list (closes the message's own window)", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:escape"], category: "Mail") { [weak self] g in
            guard let self, let d = API.focusTreeInterceptor else { g.send(); return }
            self.leaveMessage(from: d.webArea, g)
        }.isAvailable = {
            guard let d = API.focusTreeInterceptor, !d.passThrough, d.webArea.pid == pid else { return false }
            guard Self.isInMailsOwnContent else { return false }
            return !Self.place.hasPrefix("compose:") && !AXHandler.shared.isMenuOpen
        }
        script("mail_getNewMail", String(localized: "Checks for new mail and says so", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+shift+n"], category: "Mail") { g in
            g.send()
            Speech.speakMessage(String(localized: "checking for new mail", comment: "Spoken message"))
        }.isAvailable = { Self.isInMailsOwnContent }   // Command Shift N in a Save panel is New Folder (17 Nov 2026)
        script("mail_toggleRead", String(localized: "Marks the message read or unread, and says which", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:command+shift+u"], category: "Mail") { g in
            g.send()
            // The focus is the message list (its rows are read as its selection) or, rarely, a row.
            guard let f = API.focusObject else { return }
            let rows = f.element.string(kAXDescriptionAttribute) == "messages" ? f.element.elements(kAXSelectedRowsAttribute) : MailMessageRow.isMessageRow(f.element) ? [f.element] : []
            guard !rows.isEmpty else { return }
            // Mail changes the rows' action a moment after the key.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let unread = rows.filter(MailMessageRow.isUnread).count
                let said = rows.count == 1 ? (unread == 1 ? String(localized: "unread", comment: "A Mail message not yet read") : String(localized: "read", comment: "A Mail message marked read"))
                    : unread == rows.count ? String(localized: "\(String(rows.count)) messages marked unread", comment: "Mail messages marked unread: how many") : String(localized: "\(String(rows.count)) messages marked read", comment: "Mail messages marked read: how many")
                Speech.speakMessage(said)
            }
        }.isAvailable = { Self.isInMailsOwnContent }
    }

    // Tab between the mailbox list and the message list. Mail puts its mailbox list in the Tab order only while
    // VoiceOver runs: with TurnOver, Shift Tab from the messages went to the favourites bar and the toolbar, and the
    // mailboxes could not be reached (5 Oct 2026). Worked out as the focus moves; read by the keyboard thread.
    private static let placeLock = NSLock()
    private static var _place = ""   // "messages", "mailboxes", "reading", "compose:…", "panel" (a sheet, dialog or Open and Save panel) or ""
    /// Not in a sheet, a dialog or the Open and Save panel (17 Nov 2026): Mail's keys that are not tied to a place.
    static var isInMailsOwnContent: Bool { place != "panel" }
    static var place: String { placeLock.lock(); defer { placeLock.unlock() }; return _place }

    /// A message being written: its header in the order a person expects. Mail's own Tab skips the three pop-ups
    /// (Priority, From, Signature), so the From address could not be changed from the keyboard (5 Oct 2026).
    static let composeOrder = ["Mail.toField", "Mail.ccField", "Mail.bccField", "Mail.replyToField", "Mail.subjectField",
                               "popup_priority", "popup_from", "popup_signature", "body"]

    /// `defaults write com.turnover.reader mailReadAhead -bool false` turns TurnOver's reading ahead off: it then
    /// reads when Mail reports its selection, as it did until 10 Nov 2026.
    nonisolated static var readsAhead: Bool { UserDefaults.standard.object(forKey: "mailReadAhead") as? Bool ?? true }
    private var ahead = MailReadAhead()
    private var voiceOverRows = MailVoiceOverRows()

    /// 30 Nov 2026 (issue 412, a JAWS user's "Messages Automatically Read" switched off): whether a message starts being
    /// read when it opens, in its own window or in the viewer. On unless the person turns it off in Mail's section of the
    /// TurnOver menu. Off, the window or subject is said as a window change says it, the reading position waits at the
    /// top of the message, and the arrows or say-all read from there.
    static var readsOnOpen: Bool { readsOnOpen(setting: config.appSetting(bundleID, "readOnOpen", default: "on")) }
    nonisolated package static func readsOnOpen(setting: String) -> Bool { setting != "off" }

    /// 30 Nov 2026 (issue 412): whether a page arriving in this process is a Mail message that must not be read as it
    /// opens: Mail's own page (by the owning app, as the web area's events come from the WebContent process), not an
    /// editable compose body, with reading on open off. Browse mode asks this where it says a page's first line.
    @MainActor static func silencesOpening(pid: pid_t, isEditable: Bool) -> Bool {
        silencesOpening(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                        setting: config.appSetting(Self.bundleID, "readOnOpen", default: "on"), isEditable: isEditable)
    }
    nonisolated package static func silencesOpening(bundleID: String?, setting: String, isEditable: Bool) -> Bool {
        bundleID == "com.apple.mail" && !isEditable && !readsOnOpen(setting: setting)
    }

    package override func menuItems() -> [MenuItem] {
        [MenuItem("Read a message when it opens", .toggle(get: { MailAppModule.readsOnOpen },
            set: { config.setAppSetting(MailAppModule.bundleID, "readOnOpen", $0 ? "on" : "off"); config.save() }),
            hint: "Off: opening a message says only where you are, and the arrows or say all read it from the top")]
    }

    /// Puts the reading position at the top of a message without saying anything.
    private func placeAtTop(of web: AXUIElement) {
        let obj = ObjectFactory.make(web)
        let ancestors = obj.ancestors
        guard let document = BrowseModeHandler.shared.document(for: obj, ancestors: ancestors) else { return }
        document.position = 0
        document.announcedURL = document.lastURL
        API.setFocusObject(obj, ancestors: ancestors, interceptor: document)
        ObjectNavigator.shared.focusMoved(to: web, pid: pid)
        Log.io("mail: a message opened with reading on open off; the position is at its top")
    }

    private func openMessage(_ web: AXUIElement) {
        if Self.readsOnOpen { AXHandler.shared.focusChanged(web, pid: pid) } else { placeAtTop(of: web) }
    }

    /// The list's own script for this key: the edges, an empty list, several rows selected, anything not plain.
    private func listsOwn(_ g: KeyboardGesture) {
        if let script = API.focusObject?.script(named: "list_\(g.keyName)") { script.handler(g) } else { g.send() }
    }

    private func readAhead(_ g: KeyboardGesture) {
        guard g.modifiers.isEmpty, let focus = API.focusObject?.element else { listsOwn(g); return }
        let table = focus.string(kAXDescriptionAttribute) == "messages" ? focus : focus.element(kAXParentAttribute)
        guard let table, table.string(kAXDescriptionAttribute) == "messages" else { listsOwn(g); return }
        let selected = table.elements(kAXSelectedRowsAttribute)
        let now = ProcessInfo.processInfo.systemUptime
        let voiceOverReady = Self.isMessageArrow(g.identifier) && Speech.voiceOverReady
        if !voiceOverReady { voiceOverRows.clear() }
        // Nothing selected, or several: the list's own rules. At the top or bottom there is no next row: its edge.
        guard let current = selected.first, selected.count == 1 else {
            ahead.clear(); voiceOverRows.clear(); listsOwn(g); return
        }
        let from = voiceOverReady ? voiceOverRows.base(selected: current, now: now) : ahead.base(selected: current, now: now) ?? current
        guard voiceOverReady || Self.readsAhead,
              let next = ObjectNavigator.neighbourRow(of: from, in: table, offset: g.keyName == "downArrow" ? 1 : -1) else {
            ahead.clear(); listsOwn(g); return
        }
        // 13 Dec 2026: TurnOver spoke through VoiceOver a median of 97 ms before Mail confirmed each row. VoiceOver
        // could then announce Mail's move itself and cut into that reading. Let it handle the row from the start.
        if voiceOverReady {
            ahead.clear()
            voiceOverRows.expect(next, now: now)
            Log.io("mail: leaving the message list arrow announcement to VoiceOver")
            g.send()
            return
        }
        let serial = ahead.readingAhead(next, now: now)
        Log.io("mail: reading the \(g.keyName == "downArrow" ? "next" : "previous") row ahead of Mail")
        // Read in full before the key goes on, not queued: once Mail has the key it is busy moving its selection and
        // loading the message, and every question about the row waits behind that. Queued, the row's words came 43 ms
        // after the key and nothing was gained (39 presses in the owner's trial, 10 Nov 2026: 77 ms to the first sound,
        // against 76 before). Asked first, they cost the 2 ms they always did.
        EventHandler.execute(Event(.selection, ObjectFactory.make(next)))
        g.send()
        // If Mail never lands there (it was busy, the list changed under the key), say where it is.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.ahead.serial == serial, let expected = self.ahead.row else { return }
            guard let actual = table.elements(kAXSelectedRowsAttribute).first, !CFEqual(actual, expected) else { return }
            Log.io("mail: Mail did not move to the row read ahead; reading the row it is on")
            self.ahead.clear()
            EventHandler.queue(Event(.selection, ObjectFactory.make(actual)))
        }
    }

    private static func isMessageArrow(_ key: String) -> Bool {
        key == "kb:upArrow" || key == "kb:downArrow"
    }

    /// The bundle of the system service that draws every app's Open and Save panels.
    nonisolated package static let panelServiceBundle = "com.apple.appkit.xpc.openAndSavePanelService"

    /// 17 Nov 2026: inside Save Attachments the panel's file list (an outline drawn by the panel service) was taken for
    /// Mail's mailbox list, and every Tab ran the Tab to the message list, searched Mail's window, found nothing and was
    /// lost. A sheet, a dialog or anything the panel service draws is not Mail's own window content: none of Mail's
    /// keys apply there, and Tab and Shift Tab go to the panel. No question to Mail: the focus's ancestors are known.
    package nonisolated static func isOutsideMailsOwnContent(ancestorRoles: [Role], ownerBundle: String?) -> Bool {
        let drawnByThePanelService = ownerBundle == panelServiceBundle
        let inASheet = ancestorRoles.contains(.sheet)
        let inADialog = ancestorRoles.contains(.dialog)
        return drawnByThePanelService || inASheet || inADialog
    }

    /// Whether the focus `e` is in a sheet, a dialog or the Open and Save panel, from the ancestors already known.
    private func isInPanelOrSheet(_ e: AXUIElement) -> Bool {
        guard let focus = API.focusObject else { return false }
        guard focus.element.isSame(e) else { return false }
        let ancestors = API.focusAncestors
        var ownerBundle: String?
        if let top = ancestors.last, top.axRole == "AXApplication" {
            ownerBundle = NSRunningApplication(processIdentifier: top.pid)?.bundleIdentifier
        }
        let outside = Self.isOutsideMailsOwnContent(ancestorRoles: ancestors.map(\.role), ownerBundle: ownerBundle)
        if outside, Self.place != "panel" {
            Log.io("mail: the focus is in a sheet, dialog or Open and Save panel (owner \(ownerBundle ?? "Mail")); Mail's own keys are off there")
        }
        return outside
    }

    private func notePlace(_ e: AXUIElement) {
        var p = ""
        let id = e.string(kAXIdentifierAttribute) ?? ""
        if isInPanelOrSheet(e) { p = "panel" }   // "panel": none of the places below, whatever the element looks like
        else if Self.composeOrder.contains(id) { p = "compose:" + id }
        // Mail names the body "message body" both when writing and when reading: only an editable one is writing.
        else if e.role == "AXWebArea", e.string(kAXDescriptionAttribute) == "message body", EditableWebArea.isEditable(e) { p = "compose:body" }
        else if e.role == "AXWebArea" { p = "reading" }
        else if e.string(kAXDescriptionAttribute) == "messages" || MailMessageRow.isMessageRow(e) { p = "messages" }
        else if e.role == "AXOutline" || e.element(kAXParentAttribute)?.role == "AXOutline" { p = "mailboxes" }
        Self.placeLock.lock(); Self._place = p; Self.placeLock.unlock()
    }

    private func composeMove(forward: Bool, from: AXUIElement, _ g: KeyboardGesture) {
        guard let w = SettingsPanePlugin.windowOf(from) else { g.send(); return }
        var byId: [String: AXUIElement] = [:]
        var queue = [w]; var seen = 0
        while !queue.isEmpty, seen < 300 {
            let e = queue.removeFirst(); seen += 1
            if let id = e.string(kAXIdentifierAttribute), Self.composeOrder.contains(id), byId[id] == nil { byId[id] = e }
            if e.role == "AXWebArea", e.string(kAXDescriptionAttribute) == "message body" { byId["body"] = e; continue }
            if e.role == "AXToolbar" { continue }
            queue.append(contentsOf: e.elements(kAXChildrenAttribute))
        }
        // Only what is showing (Cc, Bcc, Reply To and Priority come and go with View, Header Fields).
        let present = Self.composeOrder.filter { id in
            guard let e = byId[id] else { return false }
            return id == "body" || ((e.attr(kAXSizeAttribute)).map { v -> Bool in var z = CGSize.zero; axValue(v, .cgSize, &z); return z.height > 1 } ?? false)
        }
        let here = String(Self.place.dropFirst("compose:".count))
        guard let i = present.firstIndex(of: here) else { g.send(); return }
        let n = forward ? i + 1 : i - 1
        guard present.indices.contains(n), let target = byId[present[n]] else { g.send(); return }   // the ends: Mail's own
        Log.io("mail: \(forward ? "Tab" : "Shift+Tab") from \(here) to \(present[n])")
        SettingsPanePlugin.focus(target)
    }

    /// The message being read inside a scroll area: the first web area that isn't being written in. Mail's "message
    /// content" holds it four levels down (group, scroll area, web area; measured 13 Oct 2026); the message list's
    /// scroll area holds none.
    package static func messageIn(_ scroll: AXUIElement,
                                  isEditable: @MainActor (AXUIElement) -> Bool = EditableWebArea.isEditable) -> AXUIElement? {
        var level = scroll.elements(kAXChildrenAttribute)
        for _ in 0..<6 {
            guard level.count <= 200 else { return nil }
            // An editable web area beside the message is a compose body, not the end of the search. Never
            // descend into it and mistake one of its nested web areas for received mail (issue 179, 29 Oct 2026).
            if let web = level.first(where: { $0.role == "AXWebArea" && !isEditable($0) }) { return web }
            level = level.filter { !["AXTable", "AXOutline", "AXScrollBar", "AXWebArea"].contains($0.role) }.flatMap { $0.elements(kAXChildrenAttribute) }
            if level.isEmpty || level.count > 200 { return nil }
        }
        return nil
    }

    private func landInMessage(_ window: AXUIElement) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, API.focusPid == self.pid else { return }
            // Already reading a page, or typing: leave it.
            if API.focusTreeInterceptor != nil || Self.place.hasPrefix("compose:") { return }
            var queue = [window]; var seen = 0; var hasList = false; var web: AXUIElement?
            while !queue.isEmpty, seen < 400 {
                let e = queue.removeFirst(); seen += 1
                if e.role == "AXTable", e.string(kAXDescriptionAttribute) == "messages" { hasList = true; break }
                if e.role == "AXWebArea" { if web == nil, !EditableWebArea.isEditable(e) { web = e }; continue }
                if e.role == "AXToolbar" { continue }
                queue.append(contentsOf: e.elements(kAXChildrenAttribute))
            }
            guard !hasList, let web else { return }
            Log.io("mail: a message in its own window; reading starts in the message")
            self.openMessage(web)
        }
    }

    private func leaveMessage(from: AXUIElement, _ g: KeyboardGesture) {
        guard let w = SettingsPanePlugin.windowOf(from) else { g.send(); return }
        // The main viewer has the message list; a message opened on its own (Return with the preview hidden) does not.
        var queue = [w]; var seen = 0; var hasList = false
        while !queue.isEmpty, seen < 400, !hasList {
            let e = queue.removeFirst(); seen += 1
            if e.role == "AXTable", e.string(kAXDescriptionAttribute) == "messages" { hasList = true }
            if e.role == "AXToolbar" || e.role == "AXWebArea" { continue }
            queue.append(contentsOf: e.elements(kAXChildrenAttribute))
        }
        if hasList {
            Log.io("mail: Escape from the message to the list")
            focusList("messages", from: from)
        } else {
            Log.io("mail: Escape closes the message window")
            KeyboardGesture(identifier: "kb:command+w")?.send()
            // Mail brings the main window back; read the list where it is.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                let app = AXUIElementCreateApplication(self.pid)
                if let main = app.element(kAXFocusedWindowAttribute) ?? app.element(kAXMainWindowAttribute) { self.focusList("messages", from: main) }
            }
        }
    }

    nonisolated package struct SearchRequest: Sendable {
        let keyCount: Int
        let priorTitle: String
        let deadline: TimeInterval

        package init(keyCount: Int, priorTitle: String, deadline: TimeInterval) {
            self.keyCount = keyCount
            self.priorTitle = priorTitle
            self.deadline = deadline
        }

        package func canContinue(keyCount: Int, sameOrigin: Bool, now: TimeInterval) -> Bool {
            sameOrigin && self.keyCount == keyCount && now < deadline
        }

        package func result(in title: String) -> String? {
            guard title != priorTitle,
                  let match = title.range(of: #"\b\d[\d,]* results?\b"#, options: .regularExpression) else { return nil }
            return String(title[match])
        }
    }

    private var searchOrigin: (id: UUID, field: AXUIElement)?

    private func submitSearch(_ gesture: KeyboardGesture) {
        searchOrigin = nil
        let app = AXUIElementCreateApplication(pid)
        guard let field = API.focusObject?.element,
              let query = field.string(kAXValueAttribute),
              let viewer = SettingsPanePlugin.windowOf(field),
              let title = viewer.string(kAXTitleAttribute) else { gesture.send(); return }
        let request = SearchRequest(keyCount: ScriptHandler.keysArrivedCount, priorTitle: title,
                                    deadline: ProcessInfo.processInfo.systemUptime + 4)
        let id = UUID()
        let keyDown = InputManager.lastKeyDownAt
        searchOrigin = (id, field)
        gesture.send()
        @MainActor func originIsCurrent() -> Bool {
            guard self.searchOrigin?.id == id, InputManager.lastKeyDownAt == keyDown,
                  request.canContinue(keyCount: ScriptHandler.keysArrivedCount, sameOrigin: true,
                                      now: ProcessInfo.processInfo.systemUptime) else { return false }
            let sameOrigin = NSWorkspace.shared.frontmostApplication?.processIdentifier == self.pid
                && app.element(kAXFocusedWindowAttribute)?.isSame(viewer) == true
                && app.element(kAXFocusedUIElementAttribute)?.isSame(field) == true
                && API.focusObject?.element.isSame(field) == true
                && field.string(kAXValueAttribute) == query
            return request.canContinue(keyCount: ScriptHandler.keysArrivedCount, sameOrigin: sameOrigin,
                                       now: ProcessInfo.processInfo.systemUptime)
        }
        @MainActor func poll(previousTitle: String?) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard originIsCurrent() else {
                    if self.searchOrigin?.id == id { self.searchOrigin = nil }
                    return
                }
                let title = viewer.string(kAXTitleAttribute)
                if let title, title == previousTitle, let count = request.result(in: title) {
                    self.focusList("messages", from: viewer, searchResult: count, stillCurrent: originIsCurrent)
                    if self.searchOrigin?.id == id { self.searchOrigin = nil }
                    return
                }
                poll(previousTitle: title)
            }
        }
        poll(previousTitle: nil)
    }

    private func focusList(_ wanted: String, from: AXUIElement, searchResult: String? = nil, stillCurrent: @MainActor () -> Bool = { true }) {
        guard let w = from.role == "AXWindow" ? from : SettingsPanePlugin.windowOf(from) else { return }
        var queue = [w]; var seen = 0; var target: AXUIElement?
        while !queue.isEmpty, seen < 400, target == nil {
            let e = queue.removeFirst(); seen += 1
            if wanted == "mailboxes", e.role == "AXOutline" { target = e }
            if wanted == "messages", e.role == "AXTable", e.string(kAXDescriptionAttribute) == "messages" { target = e }
            if e.role == "AXToolbar" { continue }
            queue.append(contentsOf: e.elements(kAXChildrenAttribute))
        }
        guard stillCurrent() else { return }
        if let searchResult { Speech.speakMessage(searchResult) }
        guard let t = target else {
            if searchResult == nil { Tones.edge() }
            return
        }
        guard stillCurrent() else { return }
        _ = t.set(kAXFocusedAttribute, kCFBooleanTrue)
        // An observed search speaks and moves only while the original field has focus.
        guard searchResult == nil else { return }
        // Mail reports the move itself, and that is read; only if it stays quiet does TurnOver read the list.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, let f = API.focusObject?.element else { return }
            var p: AXUIElement? = f; var hops = 0; var inside = false
            while let x = p, hops < 4 { if x.isSame(t) { inside = true; break }; p = x.element(kAXParentAttribute); hops += 1 }
            if !inside { AXHandler.shared.focusChanged(t.elements(kAXSelectedRowsAttribute).first ?? t, pid: self.pid) }
        }
    }

    /// The window a message was being written in when Command Shift D was pressed, and when, until "sent" is said.
    static var sending: (window: AXUIElement, at: Date)?
    /// "Sent" once that window has gone (Mail closes it as the message goes; a missing address leaves it open with
    /// an alert, and nothing is said).
    static func saySentIfGone() {
        guard let s = sending else { return }
        guard Date().timeIntervalSince(s.at) < 3 else { sending = nil; return }
        let windows = AXUIElementCreateApplication(s.window.pid).elements(kAXWindowsAttribute)
        guard !windows.contains(where: { $0.isSame(s.window) }) else { return }
        sending = nil
        Speech.speakMessage(String(localized: "sent", comment: "Spoken message"))
    }

    package override func handleEvent(_ event: Event, next: () -> Void) {
        if let origin = searchOrigin,
           event.kind == .foreground || (event.kind == .gainFocus && !event.obj.element.isSame(origin.field)) {
            searchOrigin = nil
        }
        // After Command Shift D: "sent" before the window and focus behind the compose window are read.
        if Self.sending != nil, [.foreground, .gainFocus].contains(event.kind) { Self.saySentIfGone() }
        if event.kind == .gainFocus { notePlace(event.obj.element) }
        if event.kind == .gainFocus { ahead.clear(); voiceOverRows.clear() }
        if event.kind == .selection,
           voiceOverRows.defersSelection(event.obj.element, now: ProcessInfo.processInfo.systemUptime,
                                         allowsNativeSpeech: Speech.voiceOverReady
                                             && Self.place == "messages"
                                             && Self.isMessageArrow(InputManager.lastKeyIdentifier)
                                             && TurnOverObject.selectionNote == nil) {
            Log.io("mail: Mail confirmed a row left to VoiceOver")
            if let table = event.obj.element.element(kAXParentAttribute) { MailUnread.snapshot(table) }
            return
        }
        // Mail's own news of a row already read ahead: not read again. Its unread note is still taken.
        if event.kind == .selection, ahead.row != nil, !ahead.admits(event.obj.element, now: ProcessInfo.processInfo.systemUptime) {
            Log.io("mail: Mail confirmed the row read ahead")
            if let table = event.obj.element.element(kAXParentAttribute) { MailUnread.snapshot(table) }
            return
        }
        // The focus on the scroll area around a message (Mail can come back to it after Command Tab; nothing in it is
        // TurnOver's to read, and the arrows only scrolled, 13 Oct 2026): reading starts in the message, as
        // when a message opens in its own window.
        if event.kind == .gainFocus, Self.isInMailsOwnContent, event.obj.element.role == "AXScrollArea", let web = Self.messageIn(event.obj.element) {
            Log.io("mail: focus on the message's scroll area; reading starts in the message")
            DispatchQueue.main.async { [weak self] in self?.openMessage(web) }
            return
        }
        // Another mailbox by Command and a number: the list takes the focus before Mail has filled it with the new
        // mailbox, and its old row was read under the new mailbox's name ("Amazon.co.uk, Delivered…", then "Junk –
        // Personal", three times in twelve on 13 Nov 2026). The list is read a moment later, as it then is.
        if event.kind == .gainFocus, event.obj.element.role == "AXTable", event.obj.element.string(kAXDescriptionAttribute) == "messages",
           Self.switchedMailboxRecently {
            let table = event.obj.element
            // This branch delays the announcement and consumes gainFocus. Retire Settings' Tab bindings now
            // when Command+1 brings the message list forward from Accounts (7 Dec 2026).
            SettingsPanePlugin.focusMoved(to: event.obj)
            notePlace(table)
            MailUnread.snapshot(table)   // as for any focus on the list, before Mail marks a row read
            Log.io("mail: another mailbox; its list is read once Mail shows it")
            let window = table.element(kAXWindowAttribute)
            let titleThen = window?.string(kAXTitleAttribute) ?? ""
            let keys = ScriptHandler.keysArrivedCount
            // The mailbox this key chose last time is the one shown now (17 Nov 2026: Command 1 on the Inbox waited the whole
            // second and a half for a title that could not change, 1.7 s in all). Learned from earlier switches, so a key
            // not yet seen takes the wait below. A short look first, in case Mail changed the title before the rows.
            let mailboxKey = InputManager.lastKeyIdentifier
            if Self.mailboxKeys.isShown(key: mailboxKey, title: titleThen) {
                Log.io("mail: the mailbox this key chooses is already shown; its list is read without waiting for a new title")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    guard API.focusObject?.element.isSame(table) == true, ScriptHandler.keysArrivedCount == keys else { return }
                    Speech.speakObject(ObjectFactory.make(table), reason: .focus)
                }
                return
            }
            // The window's title names the new mailbox once Mail has switched ("Junk – Personal"): looked at every tenth of
            // a second for a second and a half, then the list is read as it is (Codex's review, 14 Nov 2026: a fixed
            // wait could read the old list on a slow switch). Not after another key, nor once the focus has moved.
            func readWhenShown(_ tries: Int) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    guard API.focusObject?.element.isSame(table) == true, ScriptHandler.keysArrivedCount == keys else { return }
                    let titleNow = window?.string(kAXTitleAttribute) ?? ""
                    guard titleNow != titleThen || tries >= 15 else { readWhenShown(tries + 1); return }
                    Self.mailboxKeys.learn(key: mailboxKey, title: titleNow)
                    // (No snapshot again here: by now Mail may have marked the row read, and a fresh snapshot would lose
                    // its "unread"; Codex's second review, 14 Nov 2026.)
                    Speech.speakObject(ObjectFactory.make(table), reason: .focus)
                }
            }
            readWhenShown(0)
            return
        }
        next()
        // A message opened in its own window (Return with the preview pane hidden, a tester): the reading starts in
        // the message, not on the window's toolbar.
        if event.kind == .foreground, event.obj.element.role == "AXWindow" { landInMessage(event.obj.element) }
        // Mail marks a message read the moment it is selected, before TurnOver can ask: note which of the rows
        // the next key can reach are unread, while they still are.
        if event.kind == .selection || event.kind == .gainFocus {
            let el = event.obj.element
            let table = MailMessageRow.isMessageRow(el) ? el.element(kAXParentAttribute) : (el.string(kAXDescriptionAttribute) == "messages" ? el : nil)
            if let table { MailUnread.snapshot(table) }
        }
    }

    /// The window title each mailbox key led to, as last seen (17 Nov 2026). Main thread.
    static var mailboxKeys = MailboxKeys()
    package struct MailboxKeys {
        package init() {}
        private var titles: [String: String] = [:]
        package mutating func learn(key: String, title: String) { if !title.isEmpty { titles[key] = title } }
        /// This key chose the mailbox whose title the window has now.
        package func isShown(key: String, title: String) -> Bool { !title.isEmpty && titles[key] == title }
    }

    /// The last key, a moment ago, was Command and a number: Mail's keys for its mailboxes.
    static var switchedMailboxRecently: Bool {
        guard Date().timeIntervalSince(InputManager.lastKeyDownAt) < 1 else { return false }
        let key = InputManager.lastKeyIdentifier
        guard key.hasPrefix("kb:command+"), let last = key.last, last.isNumber else { return false }
        return key.count == "kb:command+1".count
    }

    package override func objectClass(for element: AXUIElement, role: Role, subrole: String?) -> TurnOverObject.Type? {
        if role == .tableRow, MailMessageRow.isMessageRow(element) { return MailMessageRow.self }
        if role == .webArea, EditableWebArea.isEditable(element) { return MailMessageBody.self }
        if element.string(kAXIdentifierAttribute) == "popup_priority" { return MailPriorityPopup.self }
        // Only for the rare dialog subrole: the two questions below are never asked of an ordinary window.
        if role == .dialog {
            let axRole = element.role
            let title = element.string(kAXTitleAttribute)
            if Self.isViewerSaidToBeDialog(axRole: axRole, role: role, title: title) {
                Log.io("mail: the viewer window \(axRole) reported subrole \(subrole ?? "none") (role \(role)); read as a window, not a dialog (cause unknown)")
                return MailViewerWindow.self
            } else if axRole == "AXWindow" {
                Log.io("mail: Mail reported an AXWindow as a dialog (subrole \(subrole ?? "none"), title empty: \(title?.isEmpty ?? true)); left a dialog, not taken for the viewer")
            }
        }
        return nil
    }

    /// 17 Nov 2026, a symptom fix (cause unknown): about once in sixteen activations Mail reports its main viewer
    /// window ("Inbox – Personal – 495 messages") with a dialog subrole. As a Dialog its opening walked the whole window
    /// on the main thread, and with Mail slow that froze TurnOver until the watchdog acted. The viewer's title ends in
    /// its message count after an en dash, in any language; Mail's real dialogs (Settings, an account prompt, an
    /// alert) are not titled so and keep their dialog reading.
    package nonisolated static func isViewerSaidToBeDialog(axRole: String, role: Role, title: String?) -> Bool {
        guard axRole == "AXWindow" else { return false }   // a sheet is a real dialog
        guard role == .dialog else { return false }
        guard let parts = title?.components(separatedBy: " – "), parts.count >= 2 else { return false }
        guard let count = parts.last?.first, count.isNumber else { return false }
        return true
    }
}

/// Mail's viewer window when Mail has called it a dialog: read as the window it is.
final class MailViewerWindow: TurnOverObject {
    override var role: Role { .window }
}

/// The message window's priority pop-up, which Mail describes by its icon ("Exclamation mark").
final class MailPriorityPopup: TurnOverObject {
    override var name: String { "Priority" }
}

public enum MailRowWords {
    /// Whether a message row's own words already start with unread. Which rows are unread comes from Mail itself (its
    /// Read action); only this check reads words, and they are Mail's, in Mail's language: English "unread" and
    /// TurnOver's word both count, so a Turkish TurnOver over an English Mail doesn't say it twice.
    public static func saysUnread(_ name: String, word: String) -> Bool {
        ["unread", word].contains { !$0.isEmpty && name.range(of: $0, options: [.anchored, .caseInsensitive]) != nil }
    }
}

final class MailMessageRow: TurnOverObject {
    override var name: String {
        let n = super.name
        let unread = String(localized: "unread", comment: "A Mail message not yet read")
        if MailRowWords.saysUnread(n, word: unread) { return n }
        return Self.isUnread(element) || MailUnread.wasUnread(element) ? "\(unread), \(n)" : n
    }


    static func isMessageRow(_ e: AXUIElement) -> Bool {
        e.element(kAXParentAttribute)?.string(kAXDescriptionAttribute) == "messages"
    }

    nonisolated static func isUnread(_ e: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(e, &names) == .success, let list = names as? [String] else { return false }
        return list.contains { $0.components(separatedBy: "\n").first == "Name:Read" }
    }
}

final class MailMessageBody: EditableWebArea {
    override var name: String { let n = super.name; return n.isEmpty ? String(localized: "message body", comment: "A Mail message's text, when it has no name") : n }

    /// Mail corrects a word as you finish it ("teh" becomes "the"); VoiceOver says so, and so does TurnOver now:
    /// the word as typed is compared with the word in the message a moment later (a tester, ; wishlist 5).
    override func event_typedCharacter(_ ch: Character) {
        let typed = Speech.typedWordSoFar
        // After a Backspace in the word, TurnOver holds only the letters typed since: no comparison is possible.
        let edited = Speech.typedWordWasEdited
        // A key held back while the word before waits for the field comes here again when it is echoed.
        let held = TurnOverObject.waitingForField
        super.event_typedCharacter(ch)
        guard !held, typed.count >= 2, !edited, ch == " " || ".,;:!?".contains(ch) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, API.focusObject?.isSameElement(as: self) == true,
                  let caret = try? self.makeTextInfo(.caret), caret.start > 1 else { return }
            // The word just before the character that ended it.
            let before = caret.copy(); before.start = max(0, caret.start - typed.count - 12); before.end = caret.start
            // Still just after the character that ended the word: a key typed since moves on, and the word being
            // typed now would be mistaken for a correction.
            guard before.text.last == ch || (ch == " " && before.text.last == "\u{a0}") else { return }
            let words = before.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" })
            // Smart quotes aren't corrections: don't and don’t are the same word.
            func plain(_ w: String) -> String { w.lowercased().replacingOccurrences(of: "’", with: "'") }
            guard let now = words.last.map(String.init), !now.isEmpty, plain(now) != plain(typed),
                  !plain(now).hasPrefix(plain(typed)) else { return }
            // The typed word was read from the field after Mail had corrected it: already said as corrected.
            if let said = Speech.lastTypedWordSpoken, plain(said) == plain(now) { return }
            Log.io("autocorrect: a word was changed (\(typed.count) to \(now.count) characters)")
            Speech.speakMessage(String(localized: "corrected to \(now)", comment: "Mail corrected a typed word: %@ is the new word"))
        }
    }
}

/// Which messages near the selection were unread, by sender, subject and time.
package enum MailUnread {
    nonisolated(unsafe) private static var unread = Set<String>()   // under `lock`
    nonisolated private static let lock = NSLock()
    private static let queue = DispatchQueue(label: "turnover.mail.unread")

    nonisolated static func key(_ row: AXUIElement) -> String {
        let cell = row.elements(kAXChildrenAttribute).first ?? row
        // The texts (sender, subject, time); the images before them come and go (unread, replied).
        return textKey(cell.elements(kAXChildrenAttribute)) { $0.string(kAXValueAttribute) }
    }

    // Mail can change a value between two AX reads. On 11 Dec 2026 lazy compactMap followed
    // by prefix trapped while computing its indices. Read each child at most once.
    nonisolated package static func textKey<Child>(_ children: [Child], value: (Child) -> String?) -> String {
        var fields: [String] = []
        for child in children {
            if let text = value(child) {
                fields.append(text)
                if fields.count == 3 { break }
            }
        }
        return fields.joined(separator: "|")
    }

    static func wasUnread(_ row: AXUIElement) -> Bool {
        let k = key(row)
        lock.lock(); defer { lock.unlock() }
        return !k.isEmpty && unread.contains(k)
    }

    /// The first row and the rows either side of the selection.
    static func snapshot(_ table: AXUIElement) {
        queue.async {
            let rows = table.elements(kAXRowsAttribute)
            guard !rows.isEmpty else { return }
            let selected = table.elements(kAXSelectedRowsAttribute).first.flatMap { s in rows.firstIndex(where: { $0.isSame(s) }) }
            var indices: Set<Int> = [0]
            if let i = selected { indices.formUnion([i - 1, i + 1].filter { rows.indices.contains($0) }) }
            for i in indices {
                let k = key(rows[i])
                guard !k.isEmpty else { continue }
                let isUnread = MailMessageRow.isUnread(rows[i])
                lock.lock(); if isUnread { unread.insert(k) } else if i != selected { unread.remove(k) }; lock.unlock()
                if isUnread { Log.io("mail: row \(i) is unread") }
            }
            // The row just read is read now.
            if let i = selected, !MailMessageRow.isUnread(rows[i]) {
                let k = key(rows[i]); lock.lock(); unread.remove(k); lock.unlock()
            }
        }
    }
}
