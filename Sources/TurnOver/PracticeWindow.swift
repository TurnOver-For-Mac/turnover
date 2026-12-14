// SPDX-License-Identifier: GPL-3.0-or-later
// A modeless, VoiceOver-readable rehearsal. Only the key window claims shortcuts.
// The lists contain names, never executable commands or writable settings.
import AppKit
import Carbon.HIToolbox
import TurnOverCore

final class PracticeWindow: NSWindow, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static var current: PracticeWindow?
    private static var lastResigned: TimeInterval = 0

    // Carbon's time is shared with TurnOver Key. A queued practice chord must
    // never become a real command in the next app, even if this window closed.
    static func expired(_ time: TimeInterval) -> Bool { time > 0 && time <= lastResigned }

    // The helper saw TurnOver in front at key-down. If focus changed while
    // its request was in flight, consume the key without advancing the tour.
    static func captureFullStop(at time: TimeInterval) -> Bool {
        if expired(time) { return true }
        guard current != nil else { return false }
        if route(.period) { Log.info("shortcut practice: Full Stop captured") }
        return true
    }

    private var practice = ShortcutPractice()
    private var reachedSetup: @MainActor () -> Void = {}
    private let accessName: String
    private let completion: @MainActor () -> Void
    private let instructions = NSTextView()
    private let heading = NSTextField(labelWithString: "")
    private let list = NSTableView()
    private let listScroll = NSScrollView()
    private let back = NSButton(), repeatButton = NSButton(), leave = NSButton(), action = NSButton()
    private let settings = NSButton()
    private var rows: [String] = []
    private var menuRows: [MenuItem] = []
    private var parentRow: Int?
    private var prompt = ""
    private var announcement: DispatchWorkItem?
    private var awaitingPrompt = false
    private var lastEscape: TimeInterval?
    private var previousApp: NSRunningApplication?
    private var leftForSetup = false
    private var displayedSetup: Setup?

    static func show(accessName: String, resumeSetup: Bool, reachedSetup: @escaping @MainActor () -> Void,
                     completion: @escaping @MainActor () -> Void) {
        if bringForward() { return }
        let tour = PracticeWindow(accessName: accessName, completion: completion)
        tour.practice = ShortcutPractice(resumeSetup: resumeSetup)
        tour.reachedSetup = reachedSetup
        current = tour
        TurnOverSounds.preload()
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != getpid() { tour.previousApp = front }
        tour.render()
        Log.info("shortcut practice: opened")
    }

    @discardableResult
    static func bringForward() -> Bool {
        guard let tour = current else { return false }
        NSApp.activate(ignoringOtherApps: true)
        tour.makeKeyAndOrderFront(nil)
        return true
    }

    /// The period comes from the signed login helper, the other three normally from Carbon.
    /// Capture wrong shortcuts too. A premature Slash must never save a reader choice.
    static func route(_ key: ShortcutPractice.Key) -> Bool {
        guard let tour = current else { return false }
        if tour.leftForSetup, key == .menu,
           let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           bundle == "com.apple.systempreferences" || bundle == VoiceOverSettings.utilityBundleID {
            return bringForward()
        }
        guard tour.isKeyWindow, NSApp.isActive, NSApp.modalWindow == nil else { return false }
        return tour.press(key)
    }

    private init(accessName: String, completion: @escaping @MainActor () -> Void) {
        self.accessName = accessName
        self.completion = completion
        super.init(contentRect: NSRect(x: 0, y: 0, width: 660, height: 420),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        delegate = self
        isReleasedWhenClosed = false
        title = String(localized: "Practise the shortcuts", comment: "TurnOver tour window")
        contentMinSize = NSSize(width: 560, height: 370)
        heading.font = .preferredFont(forTextStyle: .title2)
        heading.maximumNumberOfLines = 0
        heading.lineBreakMode = .byWordWrapping
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        instructions.isEditable = false
        instructions.isSelectable = true
        instructions.drawsBackground = false
        instructions.font = .systemFont(ofSize: 17)
        instructions.textContainerInset = NSSize(width: 0, height: 6)
        instructions.isVerticallyResizable = true
        instructions.autoresizingMask = [.width]
        instructions.textContainer?.widthTracksTextView = true
        scroll.documentView = instructions
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("command"))
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.headerView = nil
        list.usesAlternatingRowBackgroundColors = true
        list.allowsEmptySelection = false
        list.dataSource = self
        list.delegate = self
        list.rowSizeStyle = .medium
        list.target = self
        list.doubleAction = #selector(openRow)
        listScroll.hasVerticalScroller = true
        listScroll.documentView = list

        for (button, selector) in [(back, #selector(goBack)), (repeatButton, #selector(repeatPrompt)),
                                   (leave, #selector(endTour)), (action, #selector(demonstrate)),
                                   (settings, #selector(openSettings))] {
            button.setButtonType(.momentaryPushIn)
            button.bezelStyle = .rounded
            button.setAccessibilityRole(.button)
            button.target = self
            button.action = selector
        }
        back.title = String(localized: "Back", comment: "Previous practice task")
        repeatButton.title = String(localized: "Repeat", comment: "Repeat the practice instruction")
        repeatButton.keyEquivalent = "r"
        repeatButton.keyEquivalentModifierMask = .command
        let buttons = NSStackView(views: [back, repeatButton, NSView(), leave, action])
        buttons.setContentHuggingPriority(.required, for: .vertical)
        buttons.spacing = 10
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [heading, scroll, listScroll, settings, buttons])
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        contentView = root
        root.addSubview(stack)
        let readingHeight = scroll.heightAnchor.constraint(equalToConstant: 136)
        readingHeight.priority = NSLayoutConstraint.Priority(200)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110), readingHeight,
            listScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            listScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        center()
    }

    // Local fallback when a system-wide key isn't registered. Never take a VO chord.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, isKeyWindow, handle(event) { return }
        super.sendEvent(event)
    }

    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let code = Int(event.keyCode)
        if modifiers == [.command, .control] {
            let key: ShortcutPractice.Key
            switch code {
            case kVK_ANSI_M: key = .menu
            case kVK_ANSI_Comma: key = .layer
            case kVK_ANSI_Period: key = .period
            case kVK_ANSI_Slash: key = .slash
            default: return false
            }
            return event.isARepeat || press(key)
        }
        if code == kVK_Tab, modifiers.isEmpty || modifiers == .shift {
            // Tab works even with macOS Keyboard navigation off, without changing it for other apps.
            let controls: [NSView] = [instructions, list, settings, back, repeatButton, leave, action]
                .filter { !$0.isHiddenOrHasHiddenAncestor }
            let i = controls.firstIndex { firstResponder === $0 } ?? 0
            return makeFirstResponder(controls[(i + (modifiers.isEmpty ? 1 : controls.count - 1)) % controls.count])
        }
        guard modifiers.isEmpty else { return false }
        switch code {
        case kVK_Escape:
            // A repeated Escape leaving a list mustn't also skip the next exercise.
            if event.isARepeat { return true }
            if let lastEscape, event.timestamp - lastEscape < 0.6 { return true }
            lastEscape = event.timestamp
            return press(.escape)
        case kVK_DownArrow, kVK_UpArrow:
            if practice.step == .layerPrompt { return press(code == kVK_DownArrow ? .down : .up) }
        case kVK_RightArrow where firstResponder === list: openRow(); return true
        case kVK_LeftArrow where firstResponder === list: closeRow(); return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if event.isARepeat { return true }
            if let button = firstResponder as? NSButton { button.performClick(nil) }
            else if firstResponder === list { openRow() }
            else { demonstrate() }
            return true
        default: break
        }
        return false
    }

    @discardableResult private func press(_ key: ShortcutPractice.Key) -> Bool {
        switch practice.press(key) {
        case .pass: return false
        case .close: endTour()
        case .hint: repeatPrompt()
        case .show:
            if practice.step == .finished { reachedSetup() }
            if key == .slash {
                if practice.step == .giveToTurnOver { Tones.handBack() }
                else { Tones.takeOver() }
            }
            render(afterSound: key == .slash)
        }
        return true
    }

    @objc private func demonstrate() {
        switch practice.step {
        case .menu: press(.menu)
        case .menuList, .layerList: press(.escape)
        case .layer: press(.layer)
        case .layerPrompt: press(.down)
        case .turnOff, .turnOn: press(.period)
        case .giveToVoiceOver, .giveToTurnOver: press(.slash)
        case .finished: endTour()
        }
    }

    @objc private func goBack() { practice.back(); render() }
    @objc private func repeatPrompt() { say(prompt) }
    @objc private func endTour() { close() }

    func windowWillClose(_ notification: Notification) {
        guard Self.current === self else { return }
        if isKeyWindow { Self.lastResigned = GetCurrentEventTime() }
        announcement?.cancel()
        Self.current = nil
        Log.info("shortcut practice: closed")
        if NSApp.isActive, NSApp.modalWindow == nil {
            if let previousApp, !previousApp.isTerminated { previousApp.activate() }
            else if !NSApp.windows.contains(where: { $0 !== self && $0.canBecomeKey && $0.isVisible }) { NSApp.hide(nil) }
        }
        completion()
    }

    func windowDidResignKey(_ notification: Notification) {
        Self.lastResigned = GetCurrentEventTime()
        announcement?.cancel()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if leftForSetup { leftForSetup = false; render() }
        else if awaitingPrompt { say(prompt, after: 0.16) }
    }

    private func say(_ words: String, after delay: Double = 0) {
        announcement?.cancel()
        awaitingPrompt = true
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isKeyWindow, NSApp.isActive, Self.current === self else { return }
            self.awaitingPrompt = false
            NSAccessibility.post(element: self, notification: .announcementRequested,
                                 userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        announcement = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func render(afterSound: Bool = false) {
        parentRow = nil
        rows.removeAll()
        menuRows.removeAll()
        displayedSetup = setup
        let page = pageForStep(setup: displayedSetup, afterSound: afterSound)
        heading.stringValue = page.title
        prompt = page.words
        instructions.string = prompt
        instructions.setAccessibilityLabel(page.title)
        instructions.setSelectedRange(NSRange(location: 0, length: 0))
        instructions.scrollRangeToVisible(NSRange(location: 0, length: 0))
        back.isHidden = practice.step == .menu
        action.title = page.action
        leave.title = String(localized: "Skip tour", comment: "Leave shortcut practice")
        leave.isHidden = practice.step == .finished
        settings.isHidden = displayedSetup == nil
        settings.title = displayedSetup?.title ?? ""
        if practice.step == .menuList {
            menuRows = TurnOverMenu.shared.rootItems(simpleReader: SettingsBridge.simpleReader, practice: true)
            rows = menuRows.map(\.title)
        } else if practice.step == .layerList {
            rows = MenuAnywhere.layerItems().map(\.title)
        }
        listScroll.isHidden = rows.isEmpty
        list.setAccessibilityLabel(page.title)
        recalculateKeyViewLoop()
        if !isKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
        }
        if rows.isEmpty { makeFirstResponder(instructions) }
        else { focusRow(0) }
        // Give VoiceOver a single prompt after focus settles, with room for the two notes.
        say(prompt, after: afterSound ? 0.38 : 0.16)
    }

    private func focusRow(_ index: Int) {
        list.reloadData()
        guard rows.indices.contains(index) else { return }
        list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        list.scrollRowToVisible(index)
        makeFirstResponder(list)
    }

    @objc private func openRow() {
        let i = list.selectedRow
        // Only expand a built-in top-level menu. Never run an item, including an async submenu.
        if parentRow == nil, menuRows.indices.contains(i), case let .submenu(contents) = menuRows[i].kind {
            let names = contents().map(\.title)
            if !names.isEmpty {
                parentRow = i
                rows = names
                list.setAccessibilityLabel(menuRows[i].title)
                focusRow(0)
                return
            }
        }
        say(String(localized: "This is a preview. Press Escape when you’re ready to move on.", comment: "A practice command never runs"))
    }

    private func closeRow() {
        guard let i = parentRow else { return }
        parentRow = nil
        rows = menuRows.map(\.title)
        list.setAccessibilityLabel(heading.stringValue)
        focusRow(i)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let label = NSTextField(labelWithString: rows[row])
        label.lineBreakMode = .byTruncatingTail
        return label
    }
}

extension PracticeWindow {
    private enum Setup {
        case access, input, scripting, unknown, voices
        var title: String {
            switch self {
            case .access, .input: String(localized: "Open System Settings", comment: "Open the missing privacy permission")
            case .scripting, .unknown: String(localized: "Open VoiceOver Utility", comment: "Check General in VoiceOver Utility")
            case .voices: String(localized: "Open VoiceOver Voice Settings", comment: "Open VoiceOver voice settings")
            }
        }
    }

    private var setup: Setup? {
        guard practice.step == .finished else { return nil }
        if !AXIsProcessTrusted() { return .access }
        if !InputAccess.granted { return .input }
        guard Coexist.on, config.speech.useVoiceOver else { return nil }
        guard let enabled = VoiceOverSettings.appleScriptEnabled() else { return .unknown }
        return enabled ? .voices : .scripting
    }

    @objc private func openSettings() {
        guard let request = displayedSetup, request == setup else { render(); return }
        leftForSetup = true
        switch request {
        case .access, .input:
            let pane: PermissionRecovery = request == .access ? .accessibility : .inputMonitoring
            if request == .access {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary)
            } else {
                _ = InputAccess.askOnce()
            }
            if let url = pane.settingsURL, NSWorkspace.shared.open(url) { return }
        case .scripting, .unknown:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: VoiceOverSettings.utilityBundleID),
               NSWorkspace.shared.open(url) { return }
        case .voices: VoiceOverSettings.openVoiceSettings(); return
        }
        leftForSetup = false
        say(String(localized: "Settings couldn’t open. You can try again or choose Done.", comment: "Practice setup recovery"))
    }

    private typealias Page = (title: String, words: String, action: String)
    private func pageForStep(setup: Setup?, afterSound: Bool) -> Page {
        let explore = String(localized: "Explore the menu", comment: "Practise the menu without the chord")
        let next = String(localized: "Continue", comment: "Leave a practice list")
        let direct = SettingsBridge.simpleReader
        switch practice.step {
        case .menu:
            return (String(localized: "1 of 4. The TurnOver menu", comment: "First practice task"),
                    String(localized: "Welcome to TurnOver. Let’s try four shortcuts. While you’re in this window, your reader stays on and your settings stay as they are.\nHold down Command and Control and tap M to open the menu.\nPress Command R to hear that again, or Escape to skip the tour.", comment: "Practice introduction"), explore)
        case .menuList:
            let tour: String
            if direct, Edition.includesPlugins {
                tour = String(localized: "Choose which apps TurnOver reads, explore Plugins, or send feedback under Tools. You’ll find the guide under Help.", comment: "Streamlined practice menu")
            } else if direct {
                tour = String(localized: "Choose which apps TurnOver reads, send feedback under Tools or find the guide under Help.", comment: "Practice menu without plugins")
            } else {
                tour = String(localized: "You’ll find Settings and Keys first, then Tools for feedback and Help for the guide.", comment: "Practice menu for older setups")
            }
            let keys = String(localized: "Have a poke around with Up and Down. Right opens a submenu and Left takes you back. Press Escape when you’re done.", comment: "Explore a read-only menu")
            return (String(localized: "TurnOver menu", comment: "Menu preview"),
                    String(localized: "This is the TurnOver menu.", comment: "Menu introduction") + " " + tour + "\n" + keys, next)
        case .layer:
            return (String(localized: "2 of 4. The TurnOver layer", comment: "Second practice task"),
                    String(localized: "There’s a quicker way to get to TurnOver’s commands.\nPress Command Control Comma, then let go.", comment: "Open the command layer"),
                    String(localized: "Try the layer", comment: "Demonstrate the layer"))
        case .layerPrompt:
            return (String(localized: "The TurnOver layer", comment: "The command overlay"),
                    String(localized: "This is the TurnOver layer. In your apps, you can follow it with a letter, like H for the guide.\nHere, press Down Arrow to explore the commands. Take your time.", comment: "Layer preview waits for an arrow"),
                    String(localized: "Browse commands", comment: "Show commands in the layer"))
        case .layerList:
            return (String(localized: "TurnOver commands", comment: "Layer list preview"),
                    String(localized: "Here are the commands and their keys. Have a look through with Up and Down. In your apps, Return runs a command.\nHere you can explore safely. Press Escape when you’re done.", comment: "How to use the practice list"), next)
        case .turnOff:
            return (String(localized: "3 of 4. Off and on", comment: "Third practice task"),
                    String(localized: "Command Control Full Stop turns TurnOver off everywhere. You might know that key as Period.\nHere it’s just practice, so you’ll still hear your reader. Press Command Control Full Stop.", comment: "Rehearse suspending the reader"),
                    String(localized: "Practise turning off", comment: "Simulate turning TurnOver off"))
        case .turnOn:
            return (String(localized: "TurnOver off, in practice", comment: "Simulated switch off"),
                    String(localized: "TurnOver off. VoiceOver would now read every app.\nPress Command Control Full Stop again to turn TurnOver back on.", comment: "Rehearse resuming the reader"),
                    String(localized: "Practise turning on", comment: "Simulate turning TurnOver on"))
        case .giveToVoiceOver:
            let sound = config.general.handOverChimes && !config.general.handOverNothing
                ? String(localized: "Listen for the falling sound.", comment: "Reader chimes enabled")
                : String(localized: "We’ll try the two sounds here, even though you don’t normally hear them.", comment: "Chime demonstration when reader chimes are disabled")
            return (String(localized: "4 of 4. Switch readers in one app", comment: "Fourth practice task"),
                    String(localized: "TurnOver on. Imagine you’re in Safari and you’d like VoiceOver to take over just there.", comment: "Reader handover demonstration") + "\n" + sound + " " + String(localized: "Press Command Control Slash.", comment: "Practise switching readers"),
                    String(localized: "Try VoiceOver", comment: "Demonstrate the falling sound"))
        case .giveToTurnOver:
            return (String(localized: "VoiceOver in Safari, in practice", comment: "Simulated handover to VoiceOver"),
                    String(localized: "The falling sound means VoiceOver has taken over. In a real app, TurnOver remembers your choice.\nPress Command Control Slash again to give Safari back to TurnOver. Listen for the rising sound.", comment: "Reader takeover demonstration"),
                    String(localized: "Try TurnOver", comment: "Demonstrate the rising sound"))
        case .finished:
            let end = afterSound ? String(localized: "The rising sound means TurnOver has taken over. That’s all four shortcuts.", comment: "Practice finished") : nil
            let replay = String(localized: "To do this again, open the TurnOver menu and choose Help, then Practise the shortcuts.", comment: "Replay shortcut practice")
            let returnHere = String(localized: "Press Command Control M to come back here, or open TurnOver again.", comment: "Return from permission setup")
            let details: String
            switch setup {
            case .access:
                details = String(localized: "Let’s give TurnOver access to your apps. Tab to Open System Settings and press Space. Under Privacy and Security, open \(accessName) and turn on TurnOver.", comment: "Missing Accessibility access") + "\n" + returnHere
            case .input:
                details = String(localized: "TurnOver needs Input Monitoring to hear your keys. Tab to Open System Settings and press Space. Under Privacy and Security, open Input Monitoring and turn on TurnOver.", comment: "Missing keyboard permission") + "\n" + returnHere
            case .scripting, .unknown:
                let reason = setup == .unknown
                    ? String(localized: "TurnOver couldn’t check your VoiceOver settings. If AppleScript is already on, choose Done.", comment: "VoiceOver settings could not be read")
                    : String(localized: "To use your VoiceOver voice, TurnOver needs permission to speak through VoiceOver.", comment: "VoiceOver scripting preference is off")
                details = reason + "\n" + String(localized: "Tab to Open VoiceOver Utility and press Space. In General, turn on Allow VoiceOver to be controlled with AppleScript.", comment: "How to enable VoiceOver scripting") + "\n" + returnHere
            case .voices:
                details = String(localized: "VoiceOver handles speech and braille. To choose a voice or try Detect languages, open VoiceOver Utility and choose Speech, then Voices. You can get there from Tools in the TurnOver menu.", comment: "Where to adjust voice and language detection") + "\n" + returnHere
            case nil:
                details = String(localized: "You can keep your current voice. To bring over your VoiceOver settings, choose Tools, then Copy VoiceOver settings.", comment: "Existing independent speech setup")
            }
            let ready = setup == .voices || setup == nil
            let finish = ready ? String(localized: "Press Return to finish.", comment: "Finish practice")
                : String(localized: "To finish for now, press Return.", comment: "Leave permissions for later")
            return (String(localized: "Your TurnOver setup", comment: "End of practice"),
                    [end, details, ready ? replay : nil, finish].compactMap { $0 }.joined(separator: "\n"),
                    String(localized: "Done", comment: "Finish practice"))
        }
    }
}
