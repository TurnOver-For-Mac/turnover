// SPDX-License-Identifier: GPL-3.0-or-later
// The welcome pages as little pages you read with the arrows (7 Nov 2026, the owner: "you should be able to move up and
// down them with cursor keys, more like little web pages"). They were alerts: each page's text was one block, read
// once as the alert opened and hard to go back over. Now each page is a window with its text in a read-only text area
// that has the keyboard, one point a line: Up and Down read it a line at a time, under VoiceOver (which reads the
// welcome, before TurnOver takes over) or TurnOver. Tab reaches the buttons; Return runs the default action.
import AppKit
import TurnOverCore

@MainActor
final class WelcomeWindow: NSObject, NSWindowDelegate {
    typealias Work = @MainActor (@escaping @MainActor () -> Void) -> Void

    struct Page {
        let title: String
        let body: String
        var primary: Button? = nil
        var secondary: Button? = nil
        var allowsBack = true
    }

    struct Button {
        enum Action {
            case advance
            case close
            case advanceAfter(Work)
        }

        let title: String
        let action: Action
        var onPress: (@MainActor () -> Void)? = nil
    }

    private final class Window: NSWindow {
        var escapeCloses = false

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if escapeCloses, event.keyCode == 53,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                NSApp.stopModal()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private let pages: [Page]
    private var index = 0
    private let window: Window
    private let text = NSTextView()
    private let next = NSButton(), back = NSButton(), skip = NSButton()
    private var pendingWork: Work?
    private var openGuide = false
    /// What the last page's second button opens instead of the guide (Help make TurnOver's: TurnOver on GitHub).
    private let lastLink: (title: String, url: URL)?
    private var openLink = false

    /// Shows the pages in the same window. Completion runs when the pages are dismissed.
    /// `lastLink`: the last page's second button opens this instead of reading the guide.
    static func run(_ pages: [Page], lastLink: (title: String, url: URL)? = nil,
                    completion: @escaping @MainActor () -> Void = {}) {
        guard !pages.isEmpty else { completion(); return }
        WelcomeWindow(pages: pages, lastLink: lastLink).runModal(at: 0, completion: completion)
    }

    private func runModal(at page: Int, completion: @escaping @MainActor () -> Void) {
        show(page)
        NSApp.runModal(for: window)
        window.orderOut(nil)
        // VoiceOver Utility gets focus outside the welcome's modal session (10 Dec 2026, build 26).
        if let work = pendingWork {
            pendingWork = nil
            let nextPage = index + 1
            work { self.runModal(at: nextPage, completion: completion) }
            return
        }
        if openLink, let link = lastLink { NSWorkspace.shared.open(link.url) }
        else if openGuide, let guide = Bundle.main.url(forResource: Edition.guideName, withExtension: "txt") { NSWorkspace.shared.open(guide) }
        completion()
    }

    private init(pages: [Page], lastLink: (title: String, url: URL)?) {
        self.pages = pages
        self.lastLink = lastLink
        window = Window(contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.isReleasedWhenClosed = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        text.isEditable = false
        text.isSelectable = true   // the caret, so the arrows move and the reader reads each line
        text.font = .systemFont(ofSize: 16)
        text.textContainerInset = NSSize(width: 16, height: 16)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text

        for (b, sel) in [(next, #selector(nextPressed)), (back, #selector(backPressed)), (skip, #selector(skipPressed))] {
            b.bezelStyle = .rounded; b.target = self; b.action = sel
        }
        next.keyEquivalent = "\r"
        skip.keyEquivalent = "\u{1b}"
        back.title = String(localized: "Back", comment: "A welcome page's button")

        let buttons = NSStackView(views: [back, skip, next])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        let column = NSStackView(views: [scroll, buttons])
        column.orientation = .vertical
        column.alignment = .trailing
        column.spacing = 12
        column.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 16, right: 16)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = column
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalTo: column.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        window.center()
    }

    /// Page `i`: its title as the window's and the text's first line, the points one a line beneath, the caret at
    /// the start, and the reader told the page changed.
    private func show(_ i: Int) {
        index = i
        let page = pages[i]
        let last = i == pages.count - 1
        let heading = page.title + " (" + Phrases.position(i + 1, of: pages.count) + ")"
        window.title = heading
        text.string = heading + "\n\n" + page.body
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        text.setAccessibilityLabel(page.title)
        if let primary = page.primary {
            next.title = primary.title
            skip.title = page.secondary?.title ?? ""
            skip.isHidden = page.secondary == nil
        } else {
            next.title = last && lastLink != nil ? String(localized: "Done", comment: "A welcome page's button") : String(localized: "Continue", comment: "A welcome page's button")
            skip.title = last ? (lastLink?.title ?? String(localized: "Read the guide", comment: "A welcome page's button")) : String(localized: "Skip", comment: "A welcome page's button")
            skip.isHidden = false
        }
        // Escape dismisses the choices without choosing either or opening a link (10 Dec 2026, build 26).
        window.escapeCloses = page.primary != nil || (last && lastLink != nil)
        skip.keyEquivalent = window.escapeCloses ? "" : "\u{1b}"
        back.isHidden = i == 0 || !page.allowsBack
        window.recalculateKeyViewLoop()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(text)
        // A new page in the same window: say its title, as a new web page's would be.
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: heading, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    @objc private func nextPressed() {
        if let button = pages[index].primary { perform(button); return }
        advance()
    }

    private func advance() {
        if index == pages.count - 1 { NSApp.stopModal(); return }
        show(index + 1)
    }

    private func perform(_ button: Button) {
        button.onPress?()
        switch button.action {
        case .advance:
            advance()
        case .close:
            NSApp.stopModal()
        case .advanceAfter(let work):
            guard index < pages.count - 1 else { NSApp.stopModal(); return }
            pendingWork = work
            NSApp.stopModal()
        }
    }

    @objc private func backPressed() {
        if index > 0, pages[index].allowsBack { show(index - 1) }
    }
    @objc private func skipPressed() {
        if let button = pages[index].secondary { perform(button); return }
        // On the last page this button reads the guide (by its place, as before), or opens the page's own link.
        let last = index == pages.count - 1
        if last, lastLink != nil { openLink = true } else { openGuide = last }
        NSApp.stopModal()
    }
    // Escape's fallback, if it reaches the text view before the window's key equivalent (the review, 10 Dec 2026).
    @objc func cancelOperation(_ sender: Any?) { if window.escapeCloses { NSApp.stopModal() } }
    func windowWillClose(_ notification: Notification) { NSApp.stopModal() }
}
