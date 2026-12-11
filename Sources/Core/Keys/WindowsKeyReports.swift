// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Carbon.HIToolbox
import TurnOverAX

// 11 Dec 2026: both readers use the same wording and limits without putting clipboard text in TurnOver's speech history.
public enum WindowsKeyReports {
    public static func revertSettings() {
        config = Config.load()
        Speech.player.rate = config.speech.rate
        Speech.player.volume = Float(config.speech.volume) / 100
        Speech.player.voiceIdentifier = config.speech.voice
    }

    public static func module(for pid: pid_t?) -> String {
        guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return String(localized: "no application", comment: "Spoken message") }
        // 11 Dec 2026: looking up the registered class avoids starting an app module while VoiceOver owns the app.
        let module = String(describing: AppModuleHandler.shared.moduleType(for: app.bundleIdentifier ?? "") ?? AppModule.self)
        let version = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String } ?? "unknown"
        return String(localized: "\(module) module, \(app.localizedName ?? String(localized: "this application", comment: "An application with no name")), \(app.bundleIdentifier ?? ""), version \(String(describing: version))", comment: "NVDA+Control+F1: the module, the app, its identifier and version")
    }

    nonisolated public static func statusBar(pid: pid_t) -> String {
        let missing = String(localized: "no status bar found", comment: "NVDA+End found no status bar")
        guard pid > 0 else { return missing }
        let app = AXUIElementCreateApplication(pid)
        guard app.attr(kAXFrontmostAttribute) as? Bool == true, let window = app.element(kAXFocusedWindowAttribute) else { return missing }
        let roles = ["AXStaticText", "AXButton", "AXPopUpButton", "AXSlider", "AXValueIndicator"]
        let snapshot = AXWindowSnapshotCapture.capture(window, limits: .init(maxNodes: 120, maxDepth: 3, seconds: 0.18),
            names: [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute])
        guard let frame = snapshot.nodes.first?.frame else { return missing }
        let texts = snapshot.nodes.compactMap { item -> String? in
            guard roles.contains(item.role), let box = item.frame, box.height < 60,
                  abs(frame.maxY - box.maxY) < 8, box.minY > frame.midY else { return nil }
            // 11 Dec 2026: only a status item needs its value. Other controls can contain private text.
            if let name = [item.title, item.label].compactMap({ $0 }).first(where: { !$0.isEmpty }) { return name }
            let value = item.element.attr(kAXValueAttribute)
            if let text = value as? String { return text.isEmpty ? nil : text }
            return (value as? NSNumber)?.stringValue
        }
        return texts.isEmpty ? missing : texts.joined(separator: ", ")
    }

    nonisolated public static func focusedShortcut(pid: pid_t) -> String? {
        let missing = String(localized: "no shortcut key", comment: "Spoken message")
        guard pid > 0 else { return missing }
        let app = AXUIElementCreateApplication(pid)
        guard app.attr(kAXFrontmostAttribute) as? Bool == true,
              let item = app.element(kAXFocusedUIElementAttribute) else { return missing }
        let shortcut = TurnOverObject.keyboardShortcut(for: item)
        guard let focused = app.element(kAXFocusedUIElementAttribute), focused.isSame(item) else { return nil }
        return shortcut ?? missing
    }

    private nonisolated static func selectionEnd(_ selection: CFRange, characterCount: Int) -> Int? {
        guard selection.location >= 0, selection.location <= characterCount, selection.length >= 0,
              selection.length <= characterCount - selection.location else { return nil }
        return selection.location + selection.length
    }

    nonisolated public static func partialLineRange(selection: CFRange, line: CFRange, characterCount: Int,
                                                   toCursor: Bool) -> CFRange? {
        guard let caret = selectionEnd(selection, characterCount: characterCount),
              line.location >= 0, line.location <= caret, line.length >= 0,
              line.length <= characterCount - line.location else { return nil }
        let end = line.location + line.length
        guard caret <= end else { return nil }
        let start = toCursor ? line.location : caret
        let length = (toCursor ? caret : end) - start
        guard length <= 4096 else { return nil }
        return CFRange(location: start, length: length)
    }

    // 11 Dec 2026: a failed protection query must not be mistaken for an ordinary text field.
    nonisolated private static func canReadText(_ editor: AXUIElement) -> Bool {
        let protected = NSAccessibility.Attribute.containsProtectedContent.rawValue
        let attrs = editor.attributesResult([kAXRoleAttribute, kAXSubroleAttribute, protected])
        guard attrs.isAligned, let role = attrs.attributes[kAXRoleAttribute]?.value as? String,
              ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role),
              let subrole = attrs.attributes[kAXSubroleAttribute], let protection = attrs.attributes[protected] else { return false }
        func absent(_ attribute: AXQueryResult<CFTypeRef>) -> Bool {
            attribute.status == .batchNull || attribute.error == .noValue || attribute.error == .attributeUnsupported
        }
        guard absent(subrole) || (subrole.value as? String).map({ $0 != kAXSecureTextFieldSubrole }) == true else { return false }
        return absent(protection) || protection.value as? Bool == false
    }

    // 11 Dec 2026: read the keyboard caret through the focused editor, without selecting text or reading AXValue.
    nonisolated package static func partialLine(pid: pid_t, toCursor: Bool)
        -> (text: String, blank: Bool, editor: AXUIElement, selection: CFRange)? {
        guard pid > 0, !IsSecureEventInputEnabled() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.05) == .success else { return nil }
        defer { AXUIElementSetMessagingTimeout(app, 0) }
        guard app.attr(kAXFrontmostAttribute) as? Bool == true,
              let editor = app.element(kAXFocusedUIElementAttribute) else { return nil }
        guard AXUIElementSetMessagingTimeout(editor, 0.05) == .success else { return nil }
        defer { _ = AXUIElementSetMessagingTimeout(editor, 0) }
        guard canReadText(editor),
              let count = editor.int(kAXNumberOfCharactersAttribute),
              let selected = cfRange(editor.attr(kAXSelectedTextRangeAttribute)),
              let caret = selectionEnd(selected, characterCount: count) else { return nil }
        func read(_ range: CFRange) -> String? {
            guard !IsSecureEventInputEnabled() else { return nil }
            guard range.length > 0 else { return "" }
            guard let text = editor.param(kAXStringForRangeParameterizedAttribute,
                                          axRangeValue(range.location, range.length)) as? String,
                  text.utf16.count <= range.length else { return nil }
            return text
        }
        let text: String
        if count == 0 {
            text = ""
        } else if caret == count, let last = read(CFRange(location: count - 1, length: 1)),
                  let scalar = last.unicodeScalars.first, CharacterSet.newlines.contains(scalar) {
            text = ""
        } else {
            let probe = min(caret, count - 1)
            guard let line = (editor.param(kAXLineForIndexParameterizedAttribute, probe as CFNumber) as? NSNumber)?.intValue,
                  line >= 0, let bounds = cfRange(editor.param(kAXRangeForLineParameterizedAttribute, line as CFNumber)),
                  let range = partialLineRange(selection: selected, line: bounds, characterCount: count, toCursor: toCursor),
                  let part = read(range) else { return nil }
            text = part.trimmingCharacters(in: .newlines)
        }
        guard let focused = app.element(kAXFocusedUIElementAttribute), focused.isSame(editor),
              let current = cfRange(editor.attr(kAXSelectedTextRangeAttribute)),
              current.location == selected.location, current.length == selected.length, canReadText(editor),
              !IsSecureEventInputEnabled() else { return nil }
        return (text, text.trimmingCharacters(in: .whitespaces).isEmpty, editor, selected)
    }

    public static func clipboard(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return String(localized: "There is no text on the clipboard", comment: "Spoken message") }
        let count = text.count
        if count > 1024 {
            return String(localized: "The clipboard contains a large amount of text. It is \(String(count)) characters long", comment: "NVDA+C on a long clipboard")
        }
        return text
    }

    public static func time(seconds: Bool, repeated: Bool, at date: Date = Date()) -> String {
        if seconds && repeated {
            return String(localized: "week \(String(Calendar(identifier: .iso8601).component(.weekOfYear, from: date)))", comment: "The week of the year: week 43")
        }
        let format = DateFormatter()
        format.dateStyle = repeated ? .full : .none
        format.timeStyle = repeated ? .none : (seconds ? .medium : .short)
        return format.string(from: date)
    }

    public static func version(of app: NSRunningApplication?) -> String {
        guard let app else { return String(localized: "no app", comment: "No application in front") }
        let b = app.bundleURL.flatMap { Bundle(url: $0) }
        let v = b?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let n = b?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let words = [app.localizedName ?? String(localized: "this app", comment: "An application with no name"),
                 v.isEmpty ? String(localized: "version unknown", comment: "An application's version") : String(localized: "version \(v)", comment: "An application's version: %@ is the version"),
                 n.isEmpty || n == v ? "" : String(localized: "build \(n)", comment: "An application's build number: %@ is the build")]
        return words.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
