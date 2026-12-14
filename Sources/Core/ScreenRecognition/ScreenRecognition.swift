// SPDX-License-Identifier: GPL-3.0-or-later
// Screen recognition (NVDA: NVDA+R, contentRecog and recogUi; VOCR on the Mac): TurnOver+R reads the front window's
// pixels with Apple's text recognition and opens what it found as a document to move through, as NVDA's result is.
// For what accessibility leaves out: an app that draws its own controls (games, Steam, Java and Qt apps, a video,
// a picture of text, a remote desktop).
//
// Keys while the result is open (TurnOver's own key handling has them, as its menu does; the app keeps its focus):
//   Up, Down                   rows of text, top to bottom (text side by side on screen is one row, left to right)
//   Left, Right                characters; with Option or Control, words
//   Home, End                  start and end of the row; with Command or Control, the top and the bottom
//   Tab, Shift Tab             the next and previous block: a column or section (the sidebar, the main text)
//   Return or Space            clicks the word at the cursor, then puts the mouse back (NVDA: activatePosition)
//   Shift Return               right-clicks it; Option Return double-clicks it
//   M                          moves the mouse there and leaves it (for a tooltip or a menu that opens on hover)
//   TurnOver Down, TurnOver A  reads from here to the end
//   TurnOver R                 recognises again, staying where you were
//   Escape                     closes the result
// A Command key closes it and goes to the app as usual. After a click the result closes; TurnOver R reads again.
//
// Reading order: Vision gives lines of text with their boxes; layout() puts them in the order a page is read,
// columns one after another, rows that line up (a list, a table) left to right, pieces two spaces apart. Each word keeps its box, so a click lands
// on the middle of the word, in screen points.
import Foundation
import AppKit
import ApplicationServices
import Vision
import ScreenCaptureKit

public final class ScreenRecognition {
    public static let shared = ScreenRecognition()
    /// Read on the keyboard thread as well; written here, on the main thread.
    private let _isOpen = Locked(false)
    public private(set) var isOpen: Bool { get { _isOpen.value } set { _isOpen.value = newValue } }
    /// Called once when the result closes, or when recognition ends with nothing to show (MenuAnywhere hands the
    /// lead back to VoiceOver then).
    public var onClose: (() -> Void)?
    private func finished() { let c = onClose; onClose = nil; c?() }

    // MARK: The result

    nonisolated public struct Word: @unchecked Sendable { public let range: NSRange; public let rect: CGRect }
    nonisolated public struct Item: @unchecked Sendable { public let range: NSRange; public let rect: CGRect; public let words: [Word] }
    nonisolated public struct Row: @unchecked Sendable { public let range: NSRange; public let items: [Item]; public let block: Int }
    nonisolated public struct Result: @unchecked Sendable {
        public let text: NSString
        public let rows: [Row]
        public let title: String
        public let pid: pid_t
        public let window: CGRect
        public var items: [Item] { rows.flatMap { $0.items } }
    }

    private var result: Result?
    private var actionSource: (target: Target, image: CGImage, version: UUID)?
    private var actionRequest: UUID?
    private var caret = 0
    private var working = false
    private var pass = 0   // each recognition's number: a pass overtaken by a second press is not shown
    private var refreshTimer: Timer?
    /// The last small picture of the window, while the result is open: the next is compared with it.
    private var glance: CGImage?

    // MARK: Opening

    /// The recognition key (VO-Shift-Y, TurnOver R), from its commands or from inside a result: pressed twice within the
    /// double-press time, the controls. Counted here, not by the script's repeat count: a text result opens within that
    /// time and takes the keys, so the second press came to `handle` and was lost (a review, 2 Nov 2026). A third press
    /// is left alone: the controls are on their way.
    public func keyPressed() {
        let now = Date()
        keyCount = now.timeIntervalSince(keyAt) * 1000 <= Double(config.keyboard.multiPressTimeoutMs) ? keyCount + 1 : 0
        keyAt = now
        if keyCount < 2 { recognize(twice: keyCount == 1) }
    }
    private var keyAt = Date.distantPast, keyCount = 0

    /// TurnOver+R: recognise the front window's text. While the result is open: recognise again, keeping the place.
    /// Pressed twice: the window's controls instead (2 Nov 2026: "if I do shift vo y and hit y twice"); again
    /// in a result of controls, its controls again. On macOS 26 and later, which their recognition needs.
    public func recognize(twice: Bool = false) {
        if #available(macOS 26.0, *), twice || (isOpen && showingInterface) {
            if twice { pass += 1; working = false }   // the first press's text is not shown
            recognizeInterface(fresh: twice)
            return
        }
        guard !working else { Speech.speakMessage(String(localized: "still recognising", comment: "Spoken message")); return }
        guard ScreenCapturePermission.ensure() else { finished(); return }
        let reopen = isOpen
        let keepRow = reopen ? currentRowText() : nil
        guard let target = Self.target() else { Speech.speakMessage(String(localized: "no window to recognise", comment: "Spoken message")); finished(); return }
        working = true
        pass += 1
        let id = pass
        let started = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            if self?.working == true, self?.pass == id { Speech.speakMessage(String(localized: "recognising", comment: "Spoken message")) }
        }
        Task.detached(priority: .userInitiated) {
            let (outcome, image) = await Self.read(target)
            await MainActor.run {
                guard id == self.pass else { return }   // pressed again for the controls
                self.working = false
                guard self.stillInFront(target) else { return }
                switch outcome {
                case .failure(let message):
                    Log.error("screen recognition: \(message)")
                    Speech.speakMessage(message)
                    if !self.isOpen { self.finished() }
                case .success(let r):
                    Log.io("screen recognition: \(r.rows.count) rows, \(r.items.count) pieces of text, \(r.text.length) characters in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                    self.show(r, reopen: reopen, keepRow: keepRow, controls: false)
                    if r.text.length > 0, let image { self.setActionSource(target, image) }
                }
            }
        }
    }

    /// The window's controls from its pixels (ScreenInterface), opened as a recognition result whose rows are the
    /// controls: "Save, button". Return clicks the control. The key pressed twice. `fresh`: the result the first press
    /// may have opened is replaced, not recognised again.
    public func recognizeInterface(fresh: Bool = false) {
        guard #available(macOS 26.0, *) else { Speech.speakMessage(String(localized: "the screen interface needs macOS 26 or later", comment: "Spoken message")); return }
        guard !working else { Speech.speakMessage(String(localized: "still recognising", comment: "Spoken message")); return }
        guard ScreenCapturePermission.ensure() else { finished(); return }
        guard let target = Self.target() else { Speech.speakMessage(String(localized: "no window to recognise", comment: "Spoken message")); finished(); return }
        // Again while a result is open: the place is kept and nothing is closed if nothing is found, as for text.
        let reopen = isOpen && !fresh
        let keepRow = reopen ? currentRowText() : nil
        working = true
        pass += 1
        let id = pass
        let started = Date()
        Speech.speakMessage(String(localized: "reading the screen's controls", comment: "Spoken message"))
        Task.detached(priority: .userInitiated) {
            let image: CGImage
            do { image = try await Self.capture(target) } catch {
                await MainActor.run {
                    guard id == self.pass else { return }
                    self.working = false; Speech.speakMessage(String(localized: "could not see the window", comment: "Spoken message")); if !self.isOpen { self.finished() }
                }
                return
            }
            let d = await ScreenInterface.detect(image, frame: target.frame)
            let r = Self.interfaceResult(d.elements, title: target.title, pid: target.pid, window: target.frame)
            let sourceVersion = UUID()
            await MainActor.run {
                guard id == self.pass else { return }
                self.working = false
                guard self.stillInFront(target) else { return }
                Log.io("screen interface: \(d.elements.count) elements in \(Int(Date().timeIntervalSince(started) * 1000)) ms (\(d.note))")
                for e in d.elements.prefix(60) { Log.io("screen interface:   \(e.kind.rawValue) \"\(Log.words(e.label.prefix(40).description))\" at \(Int(e.rect.midX)),\(Int(e.rect.midY)) (\(e.from))") }
                self.show(r, reopen: reopen, keepRow: keepRow, controls: true)
                if r.text.length > 0 { self.setActionSource(target, image, version: sourceVersion) }
            }
            // The model's kinds and icons, merged in quietly once they come (46 s and nothing on 3 Nov 2026, when the
            // result waited for them); not after another press, or once the result has closed.
            let refined = await ScreenInterface.refine(d.elements, image: image, frame: target.frame, within: 3)
            await MainActor.run {
                // Not over a refresh that has shown a newer screen meanwhile (a review, 3 Nov 2026).
                guard id == self.pass, self.isOpen, self.showingInterface, self.actionSource?.version == sourceVersion, self.stillInFront(target) else { return }
                Log.io("screen interface: \(refined.note)")
                guard refined.elements != d.elements else { return }
                for e in refined.elements where e.from == "model" { Log.io("screen interface:   \(e.kind.rawValue) \"\(Log.words(e.label.prefix(40).description))\" at \(Int(e.rect.midX)),\(Int(e.rect.midY)) (model)") }
                self.merge(Self.interfaceResult(refined.elements, title: target.title, pid: target.pid, window: target.frame))
                self.setActionSource(target, image)
            }
        }
    }

    /// The controls as rows: one each, "label, kind", the whole row clickable at the control's centre, in the order
    /// text is read (a sidebar before the pane beside it, cards as cards: `ordered`), each block Tab's stop.
    /// Each row ends where its words do, the line break between rows, as text results' rows are: a row that took in
    /// its line break ended where the next began, and Down stayed on the first row (2 Nov 2026).
    @available(macOS 26.0, *)
    package nonisolated static func interfaceResult(_ elements: [ScreenInterface.Element], title: String, pid: pid_t, window: CGRect) -> Result {
        let lines: [Line] = elements.map { e in
            let label = e.label.isEmpty ? e.kind.spoken : e.label
            return (e.kind.spoken.isEmpty || e.label.isEmpty ? label : "\(label), \(e.kind.spoken)", e.rect, [(label, e.rect)])
        }
        let text = NSMutableString()
        var rows: [Row] = []
        for (b, block) in ordered(lines).enumerated() {
            for line in block.flatMap({ $0 }) {
                if text.length > 0 { text.append("\n") }
                let start = text.length
                text.append(line.0)
                let word = Word(range: NSRange(location: start, length: (line.2[0].0 as NSString).length), rect: line.1)
                let item = Item(range: NSRange(location: start, length: (line.0 as NSString).length), rect: line.1, words: [word])
                rows.append(Row(range: item.range, items: [item], block: b))
            }
        }
        return Result(text: text, rows: rows, title: title, pid: pid, window: window)
    }

    /// A result that comes back once another app is in front is dropped: it opened over the wrong window (3 Nov 2026,
    /// 46 s after the key, over a different app).
    private func stillInFront(_ t: Target) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == t.pid else {
            Log.info("screen recognition: pid \(t.pid) is no longer in front; its result is dropped")
            if !isOpen { finished() }
            return false
        }
        return true
    }

    private func show(_ r: Result, reopen: Bool, keepRow: String?, controls: Bool) {
        guard r.text.length > 0 else {
            if !reopen {
                Speech.speakMessage(controls ? String(localized: "nothing found", comment: "Screen recognition found no controls or text") : String(localized: "no text found", comment: "Spoken message"))
                if !isOpen { finished() }   // pressed twice over an open text result: that stays
            } else { Speech.speakMessage(String(localized: "no text now", comment: "Spoken message")) }
            return
        }
        result = r
        isOpen = true
        glance = nil
        showingInterface = controls   // only once there is a result: nothing found keeps what was open as it was
        if let keepRow, let row = r.rows.first(where: { r.text.substring(with: $0.range) == keepRow }) {
            caret = row.range.location
            Speech.speakMessage(String(localized: "recognised again", comment: "Spoken message"))
        } else {
            caret = 0
            let rows = r.rows.count
            let count = rows == 1 ? String(localized: "1 row", comment: "A table's size") : String(localized: "\(rows) rows", comment: "A table's size")
            let found = showingInterface ? String(localized: "recognised controls, \(count)", comment: "Screen recognition of controls: how many rows") : String(localized: "recognised text, \(count)", comment: "Screen recognition: how many rows")
            Speech.speakMessage(reopen ? String(localized: "recognised again, \(count)", comment: "Screen recognition again: how many rows") : "\(r.title.isEmpty ? "" : r.title + ", ")" + found)
        }
        if config.recognition.autoSayAll, keepRow == nil { sayAll() } else { speakRow() }
        Braille.modalLine = { [weak self] in self?.brailleLine() }
        Braille.modalKey = { [weak self] key in self?.brailleKey(key) }
        Braille.refreshSoon()
        startRefreshing()
    }

    public func close(silently: Bool = false) {
        guard isOpen else { return }
        isOpen = false
        refreshTimer?.invalidate(); refreshTimer = nil
        glance = nil
        Braille.modalLine = nil; Braille.modalKey = nil
        Braille.refreshSoon()
        if !silently { Speech.speakMessage(String(localized: "closed recognition", comment: "Spoken message")) }
        finished()
        actionSource = nil
        actionRequest = nil
        result = nil   // the screen's text isn't kept once the view is closed (code review, 14 Oct 2026)
    }

    // MARK: Keys

    /// Every key while the result is open (InputManager routes them here, on the main thread).
    public func handle(_ g: KeyboardGesture) {
        guard let r = result else { close(silently: true); return }
        let m = g.modifiers
        let word = m.contains(.option) || m.contains(.control)
        let whole = m.contains(.command) || m.contains(.control)
        SayAll.stop(byGesture: true)
        switch g.keyName {
        case "escape":
            close()
        case "upArrow", "downArrow":
            let down = g.keyName == "downArrow"
            if whole { caret = down ? max(0, r.text.length - 1) : 0; speakRow(); break }
            guard let i = rowIndex(caret) else { return }
            let j = i + (down ? 1 : -1)
            guard r.rows.indices.contains(j) else { Tones.edge(); speakRow(); return }
            caret = r.rows[j].range.location
            speakRow()
        case "leftArrow", "rightArrow":
            let forward = g.keyName == "rightArrow"
            if word { moveWord(forward) } else { moveCharacter(forward) }
        case "home", "end":
            if whole { caret = g.keyName == "home" ? 0 : max(0, r.text.length - 1); speakRow(); break }
            guard let row = rowIndex(caret).map({ r.rows[$0] }) else { return }
            caret = g.keyName == "home" ? row.range.location : max(row.range.location, NSMaxRange(row.range) - 1)
            speakCharacter()
        case "tab":
            // The next or previous block: a column or section of the window (the sidebar, the main text).
            guard let i = rowIndex(caret) else { return }
            let back = m.contains(.shift)
            let block = r.rows[i].block
            let target: Int? = back
                ? (r.rows.firstIndex { $0.block == block } != i ? r.rows.firstIndex { $0.block == block } : r.rows.firstIndex { $0.block == block - 1 })
                : r.rows.firstIndex { $0.block > block }
            guard let j = target else { Tones.edge(); return }
            caret = r.rows[j].range.location
            speakRow()
        case "enter", "numpadEnter", "space":
            click(m.contains(.shift) ? .right : m.contains(.option) ? .double : .left)
        case "m" where m.isEmpty:
            click(.hover)
        case "a" where m.contains(.turnover), "downArrow" where m.contains(.turnover):
            sayAll()
        case "r" where m.contains(.turnover), "y" where m.contains(.turnover) && m.contains(.shift) && config.general.style == .voiceOver:
            keyPressed()
        default:
            if m.contains(.turnover) { return }   // TurnOver's other keys: nothing here
            Tones.edge()
        }
        Braille.refreshSoon()
    }

    // MARK: Moving

    private func rowIndex(_ offset: Int) -> Int? {
        guard let r = result else { return nil }
        return r.rows.firstIndex { offset >= $0.range.location && offset <= NSMaxRange($0.range) } ?? (r.rows.isEmpty ? nil : r.rows.count - 1)
    }

    private func currentRowText() -> String? {
        guard let r = result, let i = rowIndex(caret) else { return nil }
        return r.text.substring(with: r.rows[i].range)
    }

    private func speakRow() {
        guard let r = result, let i = rowIndex(caret) else { return }
        let t = r.text.substring(with: r.rows[i].range)
        Speech.speakText(t.trimmingCharacters(in: .whitespaces).isEmpty ? Phrases.blank : t)
    }

    private func speakCharacter() {
        guard let r = result else { return }
        guard caret < r.text.length else { Speech.speakMessage(String(localized: "blank", comment: "Spoken message")); return }
        let c = r.text.substring(with: r.text.rangeOfComposedCharacterSequence(at: caret))
        if c == "\n" { Speech.speakMessage(String(localized: "line break", comment: "Spoken message")) } else { Speech.speakSpelling(c) }
    }

    private func moveCharacter(_ forward: Bool) {
        guard let r = result else { return }
        if forward {
            let next = NSMaxRange(r.text.rangeOfComposedCharacterSequence(at: min(caret, r.text.length - 1)))
            guard next < r.text.length else { Tones.edge(); speakCharacter(); return }
            let crossed = rowIndex(next) != rowIndex(caret)
            caret = next
            if crossed { speakRow() } else { speakCharacter() }
        } else {
            guard caret > 0 else { Tones.edge(); speakCharacter(); return }
            let prev = r.text.rangeOfComposedCharacterSequence(at: caret - 1).location
            let crossed = rowIndex(prev) != rowIndex(caret)
            caret = prev
            if crossed { speakRow() } else { speakCharacter() }
        }
    }

    private func allWords() -> [Word] { result?.items.flatMap { $0.words } ?? [] }

    private func moveWord(_ forward: Bool) {
        guard let r = result else { return }
        let words = allWords()
        let j: Int?
        if forward { j = words.firstIndex { $0.range.location > caret } }
        else { j = words.lastIndex { $0.range.location < caret && !NSLocationInRange(caret, $0.range) } ?? words.lastIndex { $0.range.location < caret } }
        guard let j else { Tones.edge(); return }
        caret = words[j].range.location
        Speech.speakText(r.text.substring(with: words[j].range))
    }

    private func sayAll() {
        guard let r = result else { return }
        let rest = r.text.substring(from: min(caret, r.text.length))
        Speech.speakText(rest)
    }

    // MARK: Clicking

    enum Click { case left, right, double, hover }

    /// The word at the cursor (or its piece of text, or the nearest word), in screen points.
    private func targetRect() -> CGRect? {
        guard let r = result else { return nil }
        let words = allWords()
        if let w = words.first(where: { NSLocationInRange(caret, $0.range) }) { return w.rect }
        if let it = r.items.first(where: { NSLocationInRange(caret, $0.range) }) { return it.rect }
        // At a row's end (its line break) the nearest word was the next row's, one character on: this row's instead.
        let near = rowIndex(caret).map { r.rows[$0].items.flatMap(\.words) } ?? []
        return (near.isEmpty ? words : near).min { abs($0.range.location - caret) < abs($1.range.location - caret) }?.rect
    }

    private func setActionSource(_ target: Target, _ image: CGImage, version: UUID = UUID()) {
        actionSource = (target, image, version)
    }

    private func refreshChangedTarget() {
        Speech.speakMessage(String(localized: "the target has changed; recognising again", comment: "Screen recognition needs a fresh target before clicking"))
        if showingInterface { recognizeInterface() } else { recognize() }
    }

    private func click(_ kind: Click) {
        guard let rect = targetRect() else { Speech.speakMessage(String(localized: "nothing to click", comment: "Spoken message")); return }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        guard !working, let source = actionSource, Self.isCurrent(source.target, point: point) else {
            refreshChangedTarget()
            return
        }
        let request = UUID(), position = caret, keys = ScriptHandler.keysArrivedCount
        let deadline = Date().addingTimeInterval(1)
        actionRequest = request
        Task.detached(priority: .userInitiated) {
            let fresh = try? await Self.capture(source.target)
            let unchanged = fresh.map { Self.sameTargetPixels(source.image, $0, rect: rect, frame: source.target.frame) } ?? false
            await MainActor.run {
                guard self.actionRequest == request, self.actionSource?.version == source.version,
                      self.caret == position, ScriptHandler.keysArrivedCount == keys, !self.working else { return }
                self.actionRequest = nil
                guard unchanged, Date() < deadline, Self.isCurrent(source.target, point: point) else {
                    self.refreshChangedTarget()
                    return
                }
                self.performClick(kind, at: point, target: source.target)
            }
        }
    }

    private func performClick(_ kind: Click, at point: CGPoint, target: Target) {
        Log.io("screen recognition: \(kind) at \(Int(point.x)), \(Int(point.y))")
        let home = CGEvent(source: nil)?.location
        if kind == .hover {
            Mouse.move(to: point)
            Speech.speakMessage(String(localized: "mouse moved here", comment: "Spoken message"))
            return
        }
        let clicked = Mouse.click(at: point, button: kind == .right ? .right : .left, count: kind == .double ? 2 : 1) {
            Self.isCurrent(target, point: point)
        }
        guard clicked else { refreshChangedTarget(); return }
        // NVDA puts the mouse back after the click; a right-click's menu stays where it opened.
        if kind != .right, let home { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { Mouse.move(to: home) } }
        Speech.speakMessage(kind == .right ? String(localized: "right clicked", comment: "Spoken message") : kind == .double ? String(localized: "double clicked", comment: "Spoken message") : String(localized: "clicked", comment: "Spoken message"))
        // The screen changes after a click: the result is out of date. Recognised again after a moment (the setting;
        // the screen interface again where that was open), else TurnOver follows the app's focus from here.
        if config.recognition.refreshAfterClick, kind != .right {
            let interface = showingInterface
            close(silently: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self, !self.isOpen, !self.working else { return }
                if interface { self.recognizeInterface() } else { self.recognize() }
            }
            return
        }
        close(silently: true)
    }
    /// The result open is the screen interface's (controls), not plain text: recognised again the same way.
    private var showingInterface = false

    // MARK: Refreshing while open (NVDA: "periodically refresh recognized content")

    /// Each second while the result is open: a small picture of the window, compared with the last. Recognised again
    /// only when the window has changed (the old way read it again every 1.5 s, changed or not, and only for text).
    private func startRefreshing() {
        refreshTimer?.invalidate(); refreshTimer = nil
        guard config.recognition.autoRefresh else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.glanceForChange() } }
    }

    private func glanceForChange() {
        guard isOpen, !working, let old = result, NSWorkspace.shared.frontmostApplication?.processIdentifier == old.pid, let target = Self.target(pid: old.pid) else { return }
        let last = glance
        Task.detached(priority: .utility) {
            guard let small = try? await Self.capture(target, width: 160) else { return }
            let changed = last.map { Self.differs($0, small) } ?? false
            await MainActor.run {
                guard self.isOpen, !self.working else { return }
                self.glance = small
                if changed { self.refreshQuietly() }
            }
        }
    }

    package nonisolated static func sameTargetPixels(_ old: CGImage, _ new: CGImage, rect: CGRect, frame: CGRect) -> Bool {
        guard !frame.isEmpty, !rect.isEmpty, frame.contains(rect),
              old.width == new.width, old.height == new.height else { return false }
        let sx = CGFloat(old.width) / frame.width, sy = CGFloat(old.height) / frame.height
        let crop = CGRect(x: (rect.minX - frame.minX) * sx, y: (rect.minY - frame.minY) * sy,
                          width: rect.width * sx, height: rect.height * sy).integral
        func pixels(_ image: CGImage) -> Data? {
            guard let portion = image.cropping(to: crop),
                  let bitmap = CGContext(data: nil, width: portion.width, height: portion.height, bitsPerComponent: 8,
                                         bytesPerRow: portion.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let bytes = bitmap.data else { return nil }
            bitmap.setBlendMode(.copy)
            bitmap.draw(portion, in: CGRect(x: 0, y: 0, width: portion.width, height: portion.height))
            return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.height)
        }
        guard let before = pixels(old), let now = pixels(new) else { return false }
        return before == now
    }

    /// Whether two small pictures of the window differ: more than one part in five hundred by a visible amount. One
    /// new line of text in a big window is about one in three hundred; a caret or a clock's seconds far less.
    package nonisolated static func differs(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height, let x = a.dataProvider?.data, let y = b.dataProvider?.data,
              CFDataGetLength(x) == CFDataGetLength(y), let px = CFDataGetBytePtr(x), let py = CFDataGetBytePtr(y) else { return true }
        let n = CFDataGetLength(x)
        var changed = 0
        for i in 0..<n where abs(Int(px[i]) - Int(py[i])) > 40 { changed += 1 }
        return changed * 500 > n
    }

    /// Recognise again without a word; speak only the rows that are new. A controls result gives its controls again.
    private func refreshQuietly() {
        guard isOpen, !working, let old = result, let target = Self.target(pid: old.pid) else { return }
        working = true
        let id = pass
        let controls = showingInterface
        Task.detached(priority: .utility) {
            var outcome = Outcome.failure("")
            var actionImage: CGImage?
            if controls, #available(macOS 26.0, *) {
                if let image = try? await Self.capture(target) {
                    let d = await ScreenInterface.detect(image, frame: target.frame)
                    actionImage = image
                    outcome = .success(Self.interfaceResult(d.elements, title: target.title, pid: target.pid, window: target.frame))
                }
            } else {
                (outcome, actionImage) = await Self.read(target)
            }
            let image = actionImage
            await MainActor.run {
                guard id == self.pass else { return }   // pressed twice meanwhile: the controls have the result
                self.working = false
                guard self.isOpen, self.stillInFront(target), case .success(let r) = outcome, r.text.length > 0,
                      let image else { return }
                self.replaceQuietly(r, old: old)
                self.setActionSource(target, image)
            }
        }
    }

    /// The model's view in place of Vision's, in silence: rows have their kinds now ("Save, button"), so the place is
    /// kept by the control's box, not its words.
    private func merge(_ r: Result) {
        let here = result.flatMap { old in rowIndex(caret).map { old.rows[$0].items[0].rect } }
        result = r
        if let here, let row = r.rows.first(where: { $0.items.first?.rect == here }) { caret = row.range.location }
        else { caret = min(caret, max(0, r.text.length - 1)) }
        Braille.refreshSoon()
    }

    /// A newer result in place of the one open, the place kept; only the rows that are new are said.
    private func replaceQuietly(_ r: Result, old: Result) {
        let before = Set(old.rows.map { old.text.substring(with: $0.range) })
        // NVDA's live text: new rows only, and not a row that changed by one character (a clock's seconds).
        let fresh = r.rows.map { r.text.substring(with: $0.range) }.filter { row in
            !before.contains(row) && !row.trimmingCharacters(in: .whitespaces).isEmpty && !before.contains { Self.oneCharacterApart($0, row) }
        }
        let keep = currentRowText()
        result = r
        if let keep, let row = r.rows.first(where: { r.text.substring(with: $0.range) == keep }) { caret = row.range.location }
        else { caret = min(caret, max(0, r.text.length - 1)) }
        if !fresh.isEmpty, fresh.count <= 6 { Speech.speakNews(fresh.joined(separator: "\n")) }
        Braille.refreshSoon()
    }

    static func oneCharacterApart(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        if x.count == y.count { return zip(x, y).filter { $0 != $1 }.count <= 1 }
        guard abs(x.count - y.count) == 1 else { return false }
        let (long, short) = x.count > y.count ? (x, y) : (y, x)
        var i = 0
        while i < short.count, long[i] == short[i] { i += 1 }
        return Array(long[(i + 1)...]) == Array(short[i...])
    }

    // MARK: Braille

    private func brailleLine() -> (String, Int?)? {
        guard let r = result, let i = rowIndex(caret) else { return nil }
        let row = r.rows[i]
        return (r.text.substring(with: row.range), caret - row.range.location)
    }

    /// Display keys while open: lines move by row; a routing key moves the cursor there, and pressed again on the
    /// same place clicks it.
    private var lastRouting: (Int, Date)?
    private func brailleKey(_ key: String) {
        if key.hasPrefix("route:"), let cell = Int(key.dropFirst(6)), let r = result, let i = rowIndex(caret) {
            let row = r.rows[i]
            let at = min(row.range.location + cell, max(row.range.location, NSMaxRange(row.range) - 1))
            if let (last, when) = lastRouting, last == at, Date().timeIntervalSince(when) < 2 { lastRouting = nil; caret = at; click(.left); return }
            lastRouting = (at, Date())
            caret = at
            speakCharacter()
            Braille.refreshSoon()
            return
        }
        if let g = KeyboardGesture(identifier: "kb:\(key)") { handle(g) }
    }

    // MARK: Capture and recognition

    /// The first recognition in a new TurnOver takes Vision up to 40 s to get ready (measured 6 Oct 2026; after that,
    /// 0.2 to 0.4 s a window). Done once in the background soon after launch, on a picture with words in it.
    public static func warmUp() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) {
            let size = NSSize(width: 400, height: 80)
            let image = NSImage(size: size, flipped: false) { r in
                NSColor.white.setFill(); r.fill()
                ("TurnOver reads the screen" as NSString).draw(at: NSPoint(x: 10, y: 25), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
                return true
            }
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let start = Date()
            _ = try? recognizeLines(cg, frame: CGRect(origin: .zero, size: size))
            Log.info("screen recognition ready (\(Int(Date().timeIntervalSince(start) * 1000)) ms)")
        }
    }

    /// The captured AX window is an immutable identity handle. Workers use the copied
    /// geometry and window number. The live target is checked again before a click.
    nonisolated public struct Target: @unchecked Sendable {
        public let pid: pid_t
        public let frame: CGRect
        public let title: String
        let axWindow: AXUIElement?
        let windowID: CGWindowID?

        init(pid: pid_t, frame: CGRect, title: String, axWindow: AXUIElement? = nil, windowID: CGWindowID? = nil) {
            self.pid = pid
            self.frame = frame
            self.title = title
            self.axWindow = axWindow
            self.windowID = windowID
        }
    }

    nonisolated package struct Window: Equatable, Sendable {
        package let id: CGWindowID
        package let pid: pid_t
        package let bounds: CGRect

        package init(id: CGWindowID, pid: pid_t, bounds: CGRect) {
            self.id = id
            self.pid = pid
            self.bounds = bounds
        }
    }

    /// The front app's focused window, in screen points (top left origin, as accessibility and CGEvent use).
    public static func target(pid: pid_t? = nil) -> Target? {
        guard let pid = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let focused = app.element(kAXFocusedWindowAttribute)
        guard let w = focused ?? app.element(kAXMainWindowAttribute), let f = TurnOverObject.frame(w),
              f.width > 20, f.height > 20 else {
            // Parallels and full-screen games can be read from their visible pixels without a focused AX window.
            return Target(pid: pid, frame: shownWindowFrame(pid: pid) ?? CGDisplayBounds(CGMainDisplayID()), title: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "")
        }
        // A capture must be tied to one window. Identical owner and bounds alone are ambiguous.
        let matches = screenWindows().filter { $0.layer == 0 && $0.window.pid == pid && $0.window.bounds == f }
        let windowID = matches.count == 1 ? matches.first?.window.id : nil
        return Target(pid: pid, frame: f, title: w.string(kAXTitleAttribute) ?? "", axWindow: focused, windowID: windowID)
    }

    private static func isCurrent(_ captured: Target, point: CGPoint) -> Bool {
        guard let id = captured.windowID, let window = captured.axWindow,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == captured.pid,
              let now = target(pid: captured.pid), now.axWindow?.isSame(window) == true,
              let newID = now.windowID else { return false }
        let covering = screenWindows().first { $0.window.bounds.contains(point) }?.window
        return canPoint(at: point, captured: Window(id: id, pid: captured.pid, bounds: captured.frame),
                        focused: Window(id: newID, pid: now.pid, bounds: now.frame), covering: covering,
                        frontPid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    nonisolated package static func canPoint(at point: CGPoint, captured: Window, focused: Window?,
                                             covering: Window?, frontPid: pid_t?) -> Bool {
        frontPid == captured.pid && focused == captured && covering == captured && captured.bounds.contains(point)
    }

    nonisolated static func screenWindows() -> [(window: Window, layer: Int)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha > 0,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { return nil }
            return (Window(id: id, pid: pid, bounds: rect), layer)
        }
    }

    /// The app's front ordinary window on screen, from the window server, for an app whose windows accessibility
    /// doesn't report: the list runs front to back, and see-through windows (an overlay) are passed over. Owner, layer,
    /// alpha and bounds only, which need no Screen Recording.
    nonisolated static func shownWindowFrame(pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid, (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 100, r.height > 100 else { continue }
            return r
        }
        return nil
    }

    public enum Outcome { case success(Result), failure(String) }

    /// Off the main thread, whoever calls it: Vision's recognition can take seconds (14.7 s on 20 Oct 2026), and run on
    /// the main actor (the target's default isolation) it froze TurnOver until the watchdog restarted it, again with
    /// each auto-refresh. The capture and the layout are quick and stay on the main actor.
    @concurrent public nonisolated static func run(_ t: Target) async -> Outcome {
        await read(t).0
    }

    @concurrent private nonisolated static func read(_ t: Target) async -> (Outcome, CGImage?) {
        let image: CGImage
        do { image = try await capture(t) } catch { return (.failure("could not see the window: \(error.localizedDescription)"), nil) }
        let lines: [(String, CGRect, [(String, CGRect)])]
        let started = Date()
        do { lines = try recognizeLines(image, frame: t.frame) } catch { return (.failure("recognition failed: \(error.localizedDescription)"), nil) }
        Log.io("screen recognition: Vision took \(Int(Date().timeIntervalSince(started) * 1000)) ms, main thread \(Thread.isMainThread ? "BLOCKED" : "free")")
        return (.success(layout(lines, title: t.title, pid: t.pid, window: t.frame)), image)
    }

    /// The window's pixels at the screen's full resolution, through ScreenCaptureKit (the only way left on macOS 15
    /// and later). The window is found by its owner and frame; failing that, the region of the display it is on.
    /// `width`: a small picture instead, this many pixels wide (to see whether the window has changed).
    static func capture(_ t: Target, width: Int? = nil) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let scale = NSScreen.screens.first { $0.frame.intersects(Self.appKitRect(t.frame)) }?.backingScaleFactor ?? 2
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        func size(_ s: CGSize) {
            let k = width.map { CGFloat($0) / (s.width * scale) } ?? 1
            config.width = max(1, Int(s.width * scale * k)); config.height = max(1, Int(s.height * scale * k))
        }
        let windows = content.windows.filter { $0.owningApplication?.processID == t.pid && $0.isOnScreen && $0.windowLayer == 0 }
        if let id = t.windowID {
            guard let window = windows.first(where: { $0.windowID == id && $0.frame == t.frame }) else {
                throw NSError(domain: "TurnOver", code: 1, userInfo: [NSLocalizedDescriptionKey: "window changed"])
            }
            size(window.frame.size)
            return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        }
        if let w = windows.min(by: { distance($0.frame, t.frame) < distance($1.frame, t.frame) }), distance(w.frame, t.frame) < 40 {
            size(w.frame.size)
            return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: config)
        }
        // A window ScreenCaptureKit does not list on its own (a game's full-screen surface): that part of the display.
        guard let display = content.displays.first(where: { CGRect(x: CGFloat($0.frame.minX), y: CGFloat($0.frame.minY), width: CGFloat($0.width), height: CGFloat($0.height)).intersects(t.frame) }) ?? content.displays.first else {
            throw NSError(domain: "TurnOver", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display"])
        }
        let local = t.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY).intersection(CGRect(x: 0, y: 0, width: display.frame.width, height: display.frame.height))
        config.sourceRect = local
        size(local.size)
        // TurnOver's own windows (an alert, the update window) are left out of the picture.
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), configuration: config)
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat { abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) }

    /// Screen points with a top left origin to AppKit's bottom left.
    static func appKitRect(_ r: CGRect) -> CGRect {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    /// Vision's lines, each with its words, in screen points. Small text is read better larger: an image under two
    /// pixels a point is doubled first.
    nonisolated static func recognizeLines(_ image: CGImage, frame: CGRect) throws -> [(String, CGRect, [(String, CGRect)])] {
        var img = image
        if CGFloat(image.width) < frame.width * 1.9, let up = scaled(image, by: 2) { img = up }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = 0
        if #available(macOS 14, *) { request.revision = VNRecognizeTextRequestRevision3 }
        let handler = VNImageRequestHandler(cgImage: img, options: [:])
        try handler.perform([request])
        var out: [(String, CGRect, [(String, CGRect)])] = []
        for obs in request.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let s = cand.string
            guard !s.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let lineRect = toScreen(obs.boundingBox, frame)
            var words: [(String, CGRect)] = []
            s.enumerateSubstrings(in: s.startIndex..<s.endIndex, options: .byWords) { w, range, _, _ in
                guard let w else { return }
                if let box = try? cand.boundingBox(for: range) { words.append((w, toScreen(box.boundingBox, frame))) }
            }
            out.append((s, lineRect, words))
        }
        return out
    }

    /// Vision's normalised box (bottom left origin) to screen points in the window.
    nonisolated private static func toScreen(_ r: CGRect, _ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + r.minX * frame.width, y: frame.minY + (1 - r.maxY) * frame.height, width: r.width * frame.width, height: r.height * frame.height)
    }

    nonisolated private static func scaled(_ image: CGImage, by k: CGFloat) -> CGImage? {
        let w = Int(CGFloat(image.width) * k), h = Int(CGFloat(image.height) * k)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Lines into rows: a line joins a row when they share most of the smaller one's height; rows top to bottom,
    /// each left to right. The text: rows on their own lines, pieces in a row two spaces apart.
    public typealias Line = (String, CGRect, [(String, CGRect)])

    /// Lines into reading order, as a page is read: the window is cut where a gap runs right across it (top to
    /// bottom) or right down it (left to right), again and again (an XY cut). Side-by-side columns (a sidebar, a
    /// chat, a browser pane: VOCR's common complaint is these read as one line) become separate blocks, read one
    /// after the other. A cut down the middle of rows that line up (a list or table: sender and date) is not a column:
    /// those stay rows, read left to right, the pieces two spaces apart. Cards side by side (a name over a button,
    /// four across) are each a block of one row, read top to bottom. The blocks, each its rows, each row's lines left
    /// to right.
    nonisolated public static func ordered(_ lines: [Line]) -> [[[Line]]] {
        let heights = lines.map { $0.1.height }.sorted()
        let unit = heights.isEmpty ? 10 : max(6, heights[heights.count / 2])
        var blocks: [[[Line]]] = []
        let gutter = max(unit * 2, 14)
        func order(_ ls: [Line]) {
            guard ls.count > 1 else { if !ls.isEmpty { blocks.append(rows(ls)) }; return }
            // The gaps that run right across this region (between bands of text) and right down it (gutters).
            let byY = ls.sorted { $0.1.minY < $1.1.minY }
            var hCuts: [(Int, CGFloat)] = []; var bottom = byY[0].1.maxY
            for (i, l) in byY.enumerated().dropFirst() { if l.1.minY > bottom { hCuts.append((i, l.1.minY - bottom)) }; bottom = max(bottom, l.1.maxY) }
            let byX = ls.sorted { $0.1.minX < $1.1.minX }
            var vCuts: [(Int, CGFloat)] = []; var right = byX[0].1.maxX
            for (i, l) in byX.enumerated().dropFirst() { if l.1.minX > right { vCuts.append((i, l.1.minX - right)) }; right = max(right, l.1.maxX) }
            let bestH = hCuts.map { $0.1 }.max() ?? 0, bestV = vCuts.map { $0.1 }.max() ?? 0
            let cols = bestV >= gutter ? split(byX, at: vCuts.filter { $0.1 >= gutter }.map { $0.0 }) : [ls]
            // Cards side by side (Parallels' installation assistant, issue 73: four systems, a Download button over
            // each name, read "Download Download Download Download" then the names): three or more evenly spaced
            // columns of short lines, two or three deep, the rows well apart (a picture between). Each card is one
            // row, top to bottom, in a block of its own. A table's rows sit a line apart, and a form has two columns.
            if cols.count >= 3, bestH >= unit * 1.5, isCards(cols) {
                for col in cols { blocks.append([col.sorted { $0.1.minY < $1.1.minY }]) }
                return
            }
            // Columns first where a gutter runs the full height: a sidebar, the main text, a side pane.
            if bestV >= gutter, bestV >= bestH {
                // Neighbouring columns whose rows line up are one table (Finder's name, date, size and kind); the
                // others (its sidebar) are separate.
                var groups: [[[Line]]] = []
                for col in cols {
                    if let last = groups.last?.last, rowsLineUp([last, col]) { groups[groups.count - 1].append(col) } else { groups.append([col]) }
                }
                if groups.count > 1 {
                    for g in groups { if g.count > 1 { blocks.append(rows(g.flatMap { $0 })) } else { order(g[0]) } }
                    return
                }
                if cols.count > 1, bestH < unit * 0.9 { blocks.append(rows(ls)); return }   // a table: its rows
            }
            // Then sections: cut at the widest gap across the region, and at every gap near it, a line or more, and look
            // at each part again. Not every gap at once, so cards under a title are still seen together; not the widest
            // alone, or a grid of equal gaps would be peeled a row at a time until its last rows passed as cards.
            if bestH >= unit * 0.9 {
                split(byY, at: hCuts.filter { $0.1 >= bestH * 0.8 }.map { $0.0 }).forEach(order); return
            }
            blocks.append(rows(ls))
        }
        func isCards(_ cols: [[Line]]) -> Bool {
            let depth = rows(cols.flatMap { $0 }).count
            guard (2...3).contains(depth), cols.allSatisfy({ $0.count == depth && $0.allSatisfy { $0.0.split(separator: " ").count <= 5 } }) else { return false }
            let centres = cols.map { $0.reduce(CGRect.null) { $0.union($1.1) }.midX }
            let pitches = zip(centres, centres.dropFirst()).map { $1 - $0 }
            return (pitches.max() ?? 0) - (pitches.min() ?? 0) < (pitches.min() ?? 0) * 0.25
        }
        func split(_ sorted: [Line], at cuts: [Int]) -> [[Line]] {
            var out: [[Line]] = []; var from = 0
            for c in cuts.sorted() { out.append(Array(sorted[from..<c])); from = c }
            out.append(Array(sorted[from...]))
            return out.filter { !$0.isEmpty }
        }
        /// Columns whose lines sit level with each other, line for line, are a table's cells (sender and date), not
        /// columns: both sides about as many lines, and most lines on each side level with one on the other. A
        /// sidebar beside dense text is not: its few lines always meet some line of the text, but not the reverse.
        func rowsLineUp(_ cols: [[Line]]) -> Bool {
            func level(_ l: Line, _ o: Line) -> Bool { abs(l.1.midY - o.1.midY) < 0.35 * min(l.1.height, o.1.height) + 1 }
            var votes = 0, pairs = 0
            for (x, y) in zip(cols, cols.dropFirst()) {
                pairs += 1
                let (rx, ry) = (rows(x).count, rows(y).count)
                let ratio = Double(min(rx, ry)) / Double(max(rx, ry))
                let a = Double(x.filter { l in y.contains { level(l, $0) } }.count) / Double(x.count)
                let b = Double(y.filter { l in x.contains { level(l, $0) } }.count) / Double(y.count)
                if ratio >= 0.5, a >= 0.6, b >= 0.6 { votes += 1 }
            }
            return pairs > 0 && votes * 2 >= pairs
        }
        /// Lines level with each other are one row, left to right.
        func rows(_ ls: [Line]) -> [[Line]] {
            var out: [[Line]] = []
            for line in ls.sorted(by: { $0.1.midY < $1.1.midY }) {
                if let i = out.indices.last(where: { idx in
                    let band = out[idx].reduce(CGRect.null) { $0.union($1.1) }
                    let overlap = min(band.maxY, line.1.maxY) - max(band.minY, line.1.minY)
                    return overlap > 0.5 * min(band.height, line.1.height)
                }) { out[i].append(line) } else { out.append([line]) }
            }
            return out.map { $0.sorted { $0.1.minX < $1.1.minX } }
        }
        order(lines)
        return blocks
    }

    /// The lines as a result: the blocks' rows in order, the pieces of a row two spaces apart, each word keeping its box.
    nonisolated public static func layout(_ lines: [Line], title: String, pid: pid_t, window: CGRect) -> Result {
        let blocks = ordered(lines)
        let text = NSMutableString()
        var outRows: [Row] = []
        for (b, block) in blocks.enumerated() {
            for row in block {
                if text.length > 0 { text.append("\n") }
                let rowStart = text.length
                var items: [Item] = []
                for (k, line) in row.enumerated() {
                    if k > 0 { text.append("  ") }
                    let start = text.length
                    text.append(line.0)
                    let lineNS = line.0 as NSString
                    var words: [Word] = []
                    var from = 0
                    for (w, rect) in line.2 {
                        let r = lineNS.range(of: w, options: .literal, range: NSRange(location: from, length: lineNS.length - from))
                        guard r.location != NSNotFound else { continue }
                        words.append(Word(range: NSRange(location: start + r.location, length: r.length), rect: rect))
                        from = NSMaxRange(r)
                    }
                    items.append(Item(range: NSRange(location: start, length: lineNS.length), rect: line.1, words: words))
                }
                outRows.append(Row(range: NSRange(location: rowStart, length: text.length - rowStart), items: items, block: b))
            }
        }
        return Result(text: text, rows: outRows, title: title, pid: pid, window: window)
    }
}

// MARK: The mouse

public enum Mouse {
    public static func move(to p: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    /// As a hand clicks: the pointer there first and a moment to be noticed, then the button held for a moment. A
    /// 12 ms tap straight after the move was ignored by Bambu Studio's dialog (wxWidgets), while a click with 80 ms
    /// before it and 60 ms held pressed its OK (28 Oct 2026).
    @discardableResult
    public static func click(at p: CGPoint, button: CGMouseButton, count: Int, valid: () -> Bool = { true }) -> Bool {
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        move(to: p)
        usleep(80_000)
        for n in 1...max(1, count) {
            guard valid() else { return false }
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { continue }
                e.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                e.post(tap: .cghidEventTap)
                usleep(type == down ? 60_000 : 40_000)
            }
        }
        return true
    }
}

// MARK: Screen Recording

/// Seeing the screen needs Screen Recording. The first time, macOS lists TurnOver there; TurnOver says what to do
/// and opens the pane (it is the user's to switch on).
public enum ScreenCapturePermission {
    private static var asked = false
    public static func ensure() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if !asked { asked = true; _ = CGRequestScreenCaptureAccess() }
        Speech.speakMessage(String(localized: "TurnOver needs Screen Recording to read the screen. Opening Privacy and Security, Screen and System Audio Recording: switch on TurnOver, then quit and reopen TurnOver.", comment: "Spoken message"))
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSWorkspace.shared.open(url) }
        }
        return false
    }
}
