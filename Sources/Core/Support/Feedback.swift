// SPDX-License-Identifier: GPL-3.0-or-later
// A report for the developers (beta feedback). TurnOver's logs record everything it says (the text of
// emails and web pages) and every key; a report leaves that out unless the tester chooses to include
// it. The report is a zip in TurnOver's reports folder; TurnOver then opens a new email to the developers with it attached,
// for the tester to write in and send (TurnOver never sends anything itself).
import Foundation
import AppKit

public enum Feedback {
    // MARK: Marked moments ("that was wrong", 6 Oct 2026)
    //
    // One key press when something goes wrong: the moment is marked in the log (when, and in which application; not
    // what was on screen), and the marks wait. Send feedback then sends them all in one report, so a tester never
    // has to stop and write an email in the middle of what they were doing.

    public struct Mark: Codable { public let time: Date; public let app: String }
    private static var marksFile: URL { AppPaths.file("marked moments.json") }

    public static var marks: [Mark] {
        guard let d = try? Data(contentsOf: marksFile), let m = try? JSONDecoder().decode([Mark].self, from: d) else { return [] }
        return m
    }

    /// Mark now. Returns how many marks are waiting.
    @discardableResult
    public static func mark() -> Int {
        let app = API.focusPid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
        var all = marks
        all.append(Mark(time: Date(), app: app))
        if let d = try? JSONEncoder().encode(all) { try? d.write(to: marksFile) }
        // The line a developer looks for. The focus's kind only, never its text.
        Log.info("MARK \(all.count): the tester marked a problem here, in \(app) (focus \(API.focusObject?.axRole ?? "none"))")
        return all.count
    }

    public static func clearMarks() { try? FileManager.default.removeItem(at: marksFile) }

    static func describe(_ marks: [Mark]) -> String {
        let f = DateFormatter(); f.dateFormat = "d MMM, HH:mm"
        return marks.enumerated().map { "\($0.offset + 1). \(f.string(from: $0.element.time)), in \($0.element.app)" }.joined(separator: "\n")
    }

    /// Save a report; returns the zip.
    public static func save(includeSpeech: Bool) throws -> URL {
        let fm = FileManager.default
        let stamp: String = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"; return f.string(from: Date()) }()
        let name = "TurnOver \(Edition.fullName.dropFirst("TurnOver ".count)) feedback, \(stamp)"
        let waiting = marks
        let logs = AppPaths.file("logs")
        let newest = ((try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("turnover-") && $0.pathExtension == "log" }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        let earliest = waiting.map(\.time).min()
        let wanted = newest.enumerated().filter { i, url in
            i < 3 || earliest.map { e in ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >= e } ?? false
        }.map(\.element).prefix(8)
        let keyLog = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/TurnOver Key.log")
        // In TurnOver's own folder, not on the Desktop: a synced Desktop sent every report to the cloud, and they piled
        // up (a tester, 10 Oct 2026). The newest ten are kept; the email carries the one that matters.
        let reports = AppPaths.file("reports")
        try? fm.createDirectory(at: reports, withIntermediateDirectories: true)
        let old = ((try? fm.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "zip" }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for f in old.dropFirst(9) { try? fm.removeItem(at: f) }
        let zip = reports.appendingPathComponent(name + ".zip")
        try? fm.removeItem(at: zip)
        try writeArchive(to: zip, logs: Array(wanted), keyLog: keyLog, settings: config, marks: waiting,
                         speech: includeSpeech ? Speech.history.value : nil)
        Log.info("feedback saved: \(zip.path) (speech \(includeSpeech ? "included" : "left out"))")
        return zip
    }

    /// The same archive path is used by the app and by tests with synthetic inputs.
    package static func writeArchive(to zip: URL, logs: [URL], keyLog: URL, settings: Config, marks: [Mark],
                                     speech: [(at: Date, text: String)]?, now: Date = Date()) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let work = staging.appendingPathComponent(zip.deletingPathExtension().lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        func write(_ name: String, _ text: String) throws {
            try text.write(to: work.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        for (index, log) in logs.enumerated() {
            guard let text = try? String(contentsOf: log, encoding: .utf8) else { continue }
            try write("turnover-\(index + 1).log", redact(text))
        }
        if let text = try? String(contentsOf: keyLog, encoding: .utf8) {
            try write("turnover-key.log", redact(text))
        }
        if let speech {
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            let windows = [(now.addingTimeInterval(-15 * 60), now)] + marks.map { ($0.time.addingTimeInterval(-5 * 60), $0.time.addingTimeInterval(5 * 60)) }
            let kept = speech.filter { entry in windows.contains { entry.at >= $0.0 && entry.at <= $0.1 } }
            let said = "What TurnOver said in the 15 minutes before the report, and 5 minutes around each marked moment.\n"
            try write("what TurnOver said.txt", said + kept.map { "\(f.string(from: $0.at))  \($0.text)" }.joined(separator: "\n"))
        }
        let turnOverKey = ["caps", "controlOption", "both", "insert"].contains(settings.general.turnOverKey) ? settings.general.turnOverKey : "unknown"
        let safeSettings: [String: Any] = [
            "general": ["keyboardStyle": settings.general.style.rawValue, "turnOverKey": turnOverKey],
            "speech": ["useVoiceOver": settings.speech.useVoiceOver, "rate": settings.speech.rate, "volume": settings.speech.volume,
                       "symbolLevel": settings.speech.symbolLevel.rawValue, "autoLanguageSwitching": settings.speech.autoLanguageSwitching],
            "keyboard": ["speakTypedCharacters": settings.keyboard.speakTypedCharacters.rawValue,
                         "speakTypedWords": settings.keyboard.speakTypedWords.rawValue, "speakCommandKeys": settings.keyboard.speakCommandKeys,
                         "optionCommander": settings.keyboard.optionCommander, "numpadCommander": settings.keyboard.numpadCommander],
            "braille": ["contractedInput": settings.braille.contractedInput, "showCursor": settings.braille.showCursor],
        ]
        let data = try JSONSerialization.data(withJSONObject: safeSettings, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: work.appendingPathComponent("settings.json"), options: .atomic)
        let info = """
        \(Edition.fullName)
        Mac: \(macModel)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        VoiceOver on: \(NSWorkspace.shared.isVoiceOverEnabled)
        Keyboard style: \(settings.general.style.rawValue); TurnOver key: \(turnOverKey)
        Karabiner-Elements running: \(NSWorkspace.shared.runningApplications.contains { ($0.bundleIdentifier ?? "").contains("pqrs") })
        What TurnOver said is \(speech != nil ? "included" : "left out").
        """
        try write("about.txt", info)
        if !marks.isEmpty {
            let f = DateFormatter(); f.dateFormat = "d MMM, HH:mm:ss"
            let described = marks.enumerated().map { "\($0.offset + 1). \(f.string(from: $0.element.time))" }
            try write("marked moments.txt", "Marked moments (search the logs for MARK):\n" + described.joined(separator: "\n") + "\n")
        }
        try write("what happened.txt", "What happened, and what you expected (write here, or in your message):\n")

        let stagedZip = staging.appendingPathComponent("report.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", work.path, stagedZip.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw NSError(domain: "TurnOver", code: 4, userInfo: [NSLocalizedDescriptionKey: "could not make the zip"]) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagedZip.path)
        try fm.moveItem(at: stagedZip, to: zip)
    }

    /// TurnOver's problem form opens in the browser with the build, the Mac and macOS filled in; the person describes
    /// what happened and may drag the report in. Issues are public, so the report is attached by hand, never sent. A
    /// report without what TurnOver said goes on the Desktop; one with it (which may hold what was read, and the
    /// echo of typing) stays in TurnOver's reports folder, shown in Finder, off the Desktop that iCloud may sync
    /// (a code review on 20 Oct 2026). False if the form could not be opened.
    @discardableResult
    public static func compose(with zip: URL, includesSpeech: Bool) -> Bool {
        if includesSpeech {
            NSWorkspace.shared.activateFileViewerSelecting([zip])
        } else {
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].appendingPathComponent(zip.lastPathComponent)
            try? FileManager.default.removeItem(at: desktop); try? FileManager.default.copyItem(at: zip, to: desktop)
        }
        var c = URLComponents(string: Edition.issuesURL + "/new")!
        c.queryItems = [URLQueryItem(name: "template", value: "problem.yml"),
                        URLQueryItem(name: "versions", value: "\(Edition.fullName), \(macModel), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")]
        guard let url = c.url else { return false }
        return NSWorkspace.shared.open(url)
    }

    /// The Mac's model identifier ("Mac15,12").
    static var macModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Historical diagnostics can interpolate arbitrary text. Export only recognized records, rebuilding
    /// them from fixed labels and allowlisted fields. Wrapped text and records from unknown producers are discarded.
    nonisolated public static func redact(_ log: String) -> String {
        let records = #/^((?:\[\s*-?\d+\.\d+\] |\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2}) )(?:(?:D|IO|WARN|ERROR) )?)(.*)$/#
        let events = #/^event (gainFocus|loseFocus|focusEntered|focusExited|foreground|valueChange|nameChange|stateChange|descriptionChange|caret|selection|textChange|alert|menuStart|menuEnd|appModuleGainFocus|appModuleLoseFocus|liveRegionChange): (AXTextArea|AXTextField|AXSlider|AXWindow|AXButton|AXGroup|AXMenu|AXMenuItem|AXWebArea|AXStaticText|AXCheckBox|AXComboBox|AXLink|AXRow|AXTable|AXList|AXScrollArea)(?: |$)/#
        let delayedKeys = #/^keyboard: (kb:\S+|\(a typed key\)) answered after (\d+) ms: (sent on to the application now|its script runs now)(?:;|$)/#
        let inputKeys = #/^input (kb:\S+)(?: (passed through))?$/#
        let anyCommand = #/^input kb:\S+ → /#
        let watchdog = #/^keyboard: the main thread is not beating; kb:\S+ goes through$/#
        let brailleReport = #/^braille: .* report (?:command (0x[0-9a-fA-F]{2}), (\d+) bytes|[0-9a-fA-F]{2}(?: [0-9a-fA-F]{2})*)$/#
        let brailleSize = #/^braille: (\d+) cells$/#
        let marked = #/^MARK (\d+): /#
        let brailleInput = #/^braille(?: input:| key |: no command for )/#
        let speechLabel = #/^(say(?: \[.*?\])?:|live region:|notification banner:|announcement during say all; skipped:|app module suppressed a native announcement:|Word's own formatting announcement; TurnOver says it:|braille shows \(|copied the last spoken:|typed word:)/#
        let helperLabel = #/^(steam speech|trackpad-gestures)(?: \(errors\))?:/#
        let keyStatus = #/^(started; TurnOver (?:not running|running)|Command\+Control\+Period registered|TurnOver stopped with VoiceOver off; starting it again|TurnOver toggled by Command\+Control\+Period \(still running\))$/#
        let omitted = "[diagnostic omitted]"

        return log.split(separator: "\n").compactMap { line in
            guard let record = line.wholeMatch(of: records) else { return nil }
            let body = record.2
            let summary: String
            if let m = body.prefixMatch(of: events) {
                summary = "event \(m.1): \(m.2)"
            } else if let m = body.prefixMatch(of: delayedKeys) {
                let key = ["kb:leftArrow", "kb:rightArrow", "kb:upArrow", "kb:downArrow"].contains(String(m.1)) ? String(m.1) : "kb:[a key]"
                summary = "keyboard: \(key) answered after \(m.2) ms: \(m.3)"
            } else if body.prefixMatch(of: anyCommand) != nil {
                summary = "input [a command]"
            } else if let m = body.wholeMatch(of: inputKeys) {
                summary = m.2 == nil ? "input kb:[a key]" : "input kb:[a key] passed through"
            } else if body.wholeMatch(of: watchdog) != nil {
                summary = "keyboard: the main thread is not beating; kb:[a key] goes through"
            } else if let m = body.wholeMatch(of: brailleReport) {
                if let command = m.1, let count = m.2 { summary = "braille: report command \(command), \(count) bytes" }
                else { summary = "braille: report [input omitted]" }
            } else if let m = body.wholeMatch(of: brailleSize) {
                summary = "braille: \(m.1) cells"
            } else if let m = body.prefixMatch(of: marked) {
                summary = "MARK \(m.1)"
            } else if body.prefixMatch(of: brailleInput) != nil {
                summary = "braille input: [input omitted]"
            } else if let m = body.prefixMatch(of: speechLabel) {
                summary = m.1.hasPrefix("say") ? "say: \(omitted)" : "\(m.1) \(omitted)"
            } else if let m = body.prefixMatch(of: helperLabel) {
                summary = "\(m.1): \(omitted)"
            } else if let m = body.wholeMatch(of: keyStatus) {
                summary = String(m.1)
            } else {
                summary = omitted
            }
            return String(record.1) + summary
        }.joined(separator: "\n")
    }
}
