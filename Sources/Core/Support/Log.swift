// SPDX-License-Identifier: GPL-3.0-or-later
// The log is the primary diagnostic (NVDA: logHandler). TurnOver narrates its
// startup, every permission answer, every event it acts on, every gesture and
// the script it resolved to, and everything it says.
import Foundation
import AppKit
import Carbon.HIToolbox

nonisolated public enum Log {
    public enum Level: Int, Comparable { case debug = 0, io, info, warning, error
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
    nonisolated(unsafe) private static var handle: FileHandle?
    private static let started = Date()
    private static let lock = NSLock()
    nonisolated(unsafe) public private(set) static var path = ""
    /// Lines below this level are dropped. `io` logs every gesture and event.
    nonisolated(unsafe) public static var level: Level = .io

    @MainActor package static func openInTextEdit() -> Bool {
        guard !path.isEmpty else { return false }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)],
                                withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    public static func open(name: String = "turnover") {
        let dir = AppPaths.file("logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // TurnOver's own logs older than 30 days go (they record what was said on screen; no need to keep them).
        let old = Date().addingTimeInterval(-30 * 24 * 3600)
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where f.pathExtension == "log" && ((try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()) < old {
            try? FileManager.default.removeItem(at: f)
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let url = dir.appendingPathComponent("\(name)-\(stamp).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        path = url.path
        info("TurnOver pid \(getpid()), log \(url.path)")
    }

    /// Echo to stderr only when it is a terminal: a pipe nobody reads fills, and then every log line (the keyboard
    /// thread's among them) would block (E6 audit, 4 Oct 2026).
    private static let toTerminal = isatty(STDERR_FILENO) != 0

    /// Tests: each line as it is written, to check what the log says and what it never names (16 Nov 2026, review).
    nonisolated(unsafe) package static var observer: ((String) -> Void)?

    public static func line(_ rawText: String, level: Level = .info) {
        guard level >= self.level else { return }
        // The one place text reaches the log file or the terminal echo: key-like text is masked here, for every app.
        let text = LogRedactor.mask(rawText)
        observer?(text)
        let t = String(format: "%9.3f", Date().timeIntervalSince(started))
        let tag: String
        switch level { case .debug: tag = "D "; case .io: tag = "IO "; case .info: tag = ""; case .warning: tag = "WARN "; case .error: tag = "ERROR " }
        let out = "[\(t)] \(tag)\(text)\n"
        lock.lock(); defer { lock.unlock() }
        // The throwing write: the old one raises an Objective-C exception when the disk is full, and that ended
        // TurnOver (12 Oct 2026, the Mac's disk filled by a voice model; VoiceOver couldn't start either). A line
        // that can't be written is lost, counted, and noted once writing works again.
        if let handle {
            do {
                if lost > 0 { try handle.write(contentsOf: Data("[\(t)] WARN \(lost) log lines lost (the disk was full)\n".utf8)); lost = 0 }
                try handle.write(contentsOf: Data(out.utf8))
            } catch { lost += 1 }
        }
        if toTerminal { try? FileHandle.standardError.write(contentsOf: Data(out.utf8)) }
    }
    nonisolated(unsafe) private static var lost = 0

    public static func debug(_ t: @autoclosure () -> String) { if level <= .debug { line(t(), level: .debug) } }
    /// Words from the screen (a control's name, a page's address, a title) as the log may keep them: the words on a
    /// developer's Mac (`logSpeech`), their length everywhere else, so a log never holds what someone was reading.
    nonisolated public static func words(_ s: String) -> String {
        if Edition.devDefault("logSpeech") { return s }
        return s.isEmpty ? "" : "(\(s.count) characters)"
    }
    public static func io(_ t: @autoclosure () -> String) { if level <= .io { line(t(), level: .io) } }
    public static func info(_ t: String) { line(t, level: .info) }
    public static func warning(_ t: String) { line(t, level: .warning) }
    public static func error(_ t: String) { line(t, level: .error) }

    private struct NVDAClassification: Equatable {
        let bundle: String
        let result: String
        let stale: Bool
    }

    private struct NVDADispatch: Hashable {
        let physicalCode: Int64
        let route: String
        let destination: String
    }

    @MainActor private static var lastClassification: (key: NVDAClassification, next: ContinuousClock.Instant)?
    private static let nvdaDispatches = Locked([NVDADispatch: ContinuousClock.Instant]())
    private static let nvdaLogQueue = DispatchQueue(label: "turnover.log.nvda")

    @MainActor package static func nvdaBrowseClassification(bundle: String, result: String, elapsedMilliseconds: Int,
                                                            attempt: Int, stale: Bool) {
        guard level <= .io else { return }
        let key = NVDAClassification(bundle: bundle, result: result, stale: stale)
        let now = ContinuousClock.now
        if let lastClassification, lastClassification.key == key, now < lastClassification.next { return }
        // 11 Dec 2026: a provider without notifications can give the same result on successive retries.
        lastClassification = (key, now.advanced(by: attempt < 4 ? .seconds(1) : .seconds(10)))
        nvdaLogQueue.async {
            io("NVDA browse: \(bundle) \(result) \(elapsedMilliseconds)ms attempt=\(attempt)\(stale ? " stale" : "")")
        }
    }

    package static func nvdaBrowseMode(bundle: String, mode: String, reason: String) {
        nvdaLogQueue.async { info("NVDA browse mode: \(bundle) \(mode) \(reason)") }
    }

    package static func nvdaVoiceOverDispatch(physicalCode: Int64?, route: String, destination: String, isRepeat: Bool) {
        guard level <= .io, let physicalCode, !IsSecureEventInputEnabled() else { return }
        let key = NVDADispatch(physicalCode: physicalCode, route: route, destination: destination)
        let permitted = nvdaDispatches.lock.withLock {
            let now = ContinuousClock.now
            let previous = nvdaDispatches.unsafeValue[key]
            if isRepeat, let previous, now - previous < .seconds(1) { return false }
            if previous == nil, nvdaDispatches.unsafeValue.count >= 64,
               let oldest = nvdaDispatches.unsafeValue.min(by: { $0.value < $1.value })?.key {
                nvdaDispatches.unsafeValue.removeValue(forKey: oldest)
            }
            nvdaDispatches.unsafeValue[key] = now
            return true
        }
        guard permitted else { return }
        nvdaLogQueue.async {
            guard !IsSecureEventInputEnabled() else { return }
            io("NVDA VoiceOver dispatch: physicalCode=\(physicalCode) \(route)=\(destination)")
        }
    }

    /// NVDA+Control+Shift+F1: the first press marks where the log is; the second copies the log from there to the
    /// clipboard (NVDA's "copy part of the log").
    nonisolated(unsafe) private static var markedAt: UInt64?   // main thread only
    @MainActor public static func markOrCopy(announce: (String) -> Void = { Speech.speakMessage($0) }) {
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
        guard let from = markedAt else {
            markedAt = size
            announce(String(localized: "log start marked; press again to copy from here", comment: "Spoken message"))
            return
        }
        markedAt = nil
        guard let h = FileHandle(forReadingAtPath: path) else { announce(String(localized: "the log can't be read", comment: "Spoken message")); return }
        defer { try? h.close() }
        try? h.seek(toOffset: min(from, size))
        let text = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        announce(String(localized: "copied \(String(text.split(separator: "\n").count)) lines of the log", comment: "Part of the log copied: how many lines"))
    }
}
