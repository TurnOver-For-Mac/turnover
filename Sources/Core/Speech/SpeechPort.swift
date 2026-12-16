// SPDX-License-Identifier: GPL-3.0-or-later
// The speech port (18 Oct 2026: "can we make it so apps can request to use TurnOver as output, and TurnOver
// alerts the user, then it's their choice: do you trust this app?"). Any app on this Mac can ask TurnOver to speak for
// it: a game of its own (SubCities, in Godot), a Windows game through SpeechBridge's stand-in speech files in
// CrossOver. It connects to 127.0.0.1:52134 (this Mac only) and sends lines: "S <text>" to say something, "X" to stop.
//
// Who is asking is found out by TurnOver, not taken from the app: the connection's port is looked up among the Mac's
// processes (the kernel's own record), and the process's code signature (or, unsigned, its file) names it. The first
// time an app asks, while it is the app in front, TurnOver asks the user, by name: allow, don't allow, or not now.
// The answer is kept (speech-apps.json) and can be changed in Settings, Apps that speak through TurnOver.
// TurnOver tells the app where it stands, a line at a time: "unknown" (not asked yet: it may send its words, which
// are not said, and the first one asks), "asking", "allowed" or "not allowed". An app keeps its own voice until it
// hears "allowed" (SubCities does).
//
// An allowed app is heard only while it is the app in front (a game's words while you read Mail are not wanted, and
// a program in the background mustn't speak, or stop TurnOver speaking, unseen). It can do nothing else: no settings,
// no keys. TurnOver's own programs use the control channel instead (TurnOverControl).
//
// A program that starts the app in front counts as in front too (30 Nov 2026: the game access scripts mk8-speak and
// acnh-speak are Python scripts that start a game, nxnative, whose child dmhost owns the window; the script is never
// in front, so every line was dropped). The app in front's parent processes are walked up to launchd. A script run by
// an interpreter (python3, perl, a shell...) is known by its script's path, not the interpreter's, so allowing one
// Python script doesn't allow every Python script.
//
// A line "R" asks for a reply to each later line: "ok" (said or stopped) or "dropped: <why>" (not in front,
// TurnOver is off, not allowed, asking, unknown, unidentified, not understood). It is answered "replies on". Without
// it nothing is sent but the standing words above, as before, so older apps are unchanged.
import Foundation
import AppKit
import Network
import Security

final class SpeechPort {
    static let shared = SpeechPort()

    /// Who is on the other end of a connection.
    struct Speaker: Sendable {
        let id: String      // "team:<team>/<identifier>" for a signed program, "path:<executable>" otherwise
        let name: String    // what the user is asked about
        let pid: pid_t
        let isWine: Bool
    }

    private var listener: NWListener?
    private var port: UInt16 = 52134
    private var failed = ""
    private(set) var connections = 0
    private(set) var lines = 0
    private var retried = false
    /// The decisions, by the speaker's id.
    private var decisions: [String: (name: String, allowed: Bool)] = [:]
    /// A question being asked, so it is asked once.
    private var asking = Set<String>()
    private var droppedBackground = 0
    /// The open connections, by speaker, to tell of a decision.
    private var open: [String: [NWConnection]] = [:]

    private func standing(of id: String) -> String {
        if asking.contains(id) { return "asking" }
        switch decisions[id]?.allowed { case true?: return "allowed"; case false?: return "not allowed"; case nil: return "unknown" }
    }
    private func tell(_ conn: NWConnection, _ word: String) {
        conn.send(content: Data((word + "\n").utf8), completion: .contentProcessed { _ in })
    }
    private func tellAll(_ id: String) { for c in open[id] ?? [] { tell(c, standing(of: id)) } }

    var status: String {
        if !failed.isEmpty { return String(localized: "The speech port could not listen: \(String(describing: failed)).", comment: "The speech port's status: %@ is why (in English)") }
        return connections == 0 ? String(localized: "Listening for apps on port \(String(describing: port)); none connected.", comment: "The speech port's status: %@ is the port")
            : connections == 1 ? String(localized: "1 app connection, \(String(lines)) lines heard.", comment: "The speech port's status")
            : String(localized: "\(String(connections)) app connections, \(String(lines)) lines heard.", comment: "The speech port's status")
    }

    // MARK: Listening

    func start(port: Int) {
        guard listener == nil else { return }
        load()
        self.port = UInt16(clamping: port)
        let params = NWParameters.tcp
        guard let p = NWEndpoint.Port(rawValue: self.port) else { return }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: p)   // this Mac only
        params.allowLocalEndpointReuse = true
        do { listener = try NWListener(using: params) } catch {
            failed = error.localizedDescription
            Log.error("speech port: could not listen on \(self.port): \(error)")
            return
        }
        listener?.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.serve(c) } }
        listener?.stateUpdateHandler = { [weak self] state in MainActor.assumeIsolated {
            switch state {
            case .ready: Log.info("speech port: listening on 127.0.0.1:\(self?.port ?? 0)")
            case .failed(let e):
                // A restart: the old TurnOver still holds the port for a moment. Once more after 2 s.
                if "\(e)".contains("48"), self?.retried == false {
                    self?.retried = true
                    self?.listener?.cancel(); self?.listener = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.start(port: Int(self?.port ?? 52134)) }
                    return
                }
                self?.failed = "\(e)"
                Log.error("speech port: failed on \(self?.port ?? 0): \(e). Is the old SpeechBridge Listener still running?")
            default: break
            }
        } }
        listener?.start(queue: .main)
    }

    private func serve(_ conn: NWConnection) {
        connections += 1
        let buffer = DataBox()
        let box = SpeakerBox()
        // Who it is, off the main thread (a look through the Mac's processes), before any line is acted on.
        let ourPort = port
        if case .hostPort(_, let remote) = conn.endpoint {
            let remotePort = remote.rawValue
            DispatchQueue.global(qos: .userInitiated).async {
                let speaker = Self.identify(remotePort: remotePort, ourPort: ourPort)
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    box.speaker = speaker
                    box.identified = true
                    if let speaker { self.tell(conn, self.standing(of: speaker.id)); self.open[speaker.id, default: []].append(conn) }
                    Log.info("speech port: \(speaker.map { "\($0.name) (\($0.id)) connected" } ?? "a program connected that couldn't be identified; it won't be heard")")
                    for line in box.held { self.handle(line, box, conn) }
                    box.held.removeAll()
                } }
            }
        }
        conn.start(queue: .main)
        receive(conn, buffer, box)
    }

    nonisolated private func receive(_ conn: NWConnection, _ buffer: DataBox, _ box: SpeakerBox) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in MainActor.assumeIsolated {
            guard let self else { return }
            if let data { buffer.data.append(data) }
            if buffer.data.count > 1_000_000 { buffer.data.removeAll() }   // no line end in a megabyte: not a speaker
            while let nl = buffer.data.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer.data[buffer.data.startIndex..<nl], as: UTF8.self)
                buffer.data.removeSubrange(buffer.data.startIndex...nl)
                if !box.identified { box.held = Array((box.held + [line]).suffix(5)) } else { self.handle(line, box, conn) }
            }
            if done || error != nil {
                self.connections = max(0, self.connections - 1)
                if let id = box.speaker?.id { self.open[id]?.removeAll { $0 === conn } }
                conn.cancel()
            } else {
                self.receive(conn, buffer, box)
            }
        } }
    }

    // MARK: A line

    private func handle(_ line: String, _ box: SpeakerBox, _ conn: NWConnection) {
        lines += 1
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        if trimmed == "R" { box.replies = true; tell(conn, "replies on"); return }
        let command = Games.bridgeCommand(line)
        // The reply asked for with "R": nothing for an empty line, as nothing was asked.
        let reply: (String) -> Void = { word in if box.replies, !trimmed.isEmpty { self.tell(conn, word) } }
        if case .ignored = command { reply("dropped: not understood") }
        guard let speaker = box.speaker else { if command != .ignored { reply("dropped: unidentified") }; return }
        let front = inFront(speaker)
        switch decisions[speaker.id]?.allowed {
        case false?:
            if command != .ignored { reply("dropped: not allowed") }
            return
        case nil:
            // Asked only while the app is in front and TurnOver is reading, so the user knows which app it is.
            if front, Core.active, case .speak = command { ask(speaker, then: line) }
            guard command != .ignored else { return }
            reply(asking.contains(speaker.id) ? "dropped: asking" : !Core.active ? "dropped: TurnOver is off" : !front ? "dropped: not in front" : "dropped: unknown")
            return
        case true?:
            switch Games.bridgeAction(line, speakerInFront: front && Core.active) {
            case .stop: Speech.cancel(); reply("ok")
            case .speak(let text): say(text, from: speaker); reply("ok")
            case .dropped:
                reply(Core.active ? "dropped: not in front" : "dropped: TurnOver is off")
                droppedBackground += 1
                if droppedBackground == 1 || droppedBackground % 50 == 0 { Log.io("speech port: \(speaker.name) isn't in front; not said (\(droppedBackground) so far)") }
            case .ignored: if !line.isEmpty { Log.io("speech port: a line that isn't S or X from \(speaker.name)") }
            }
        }
    }

    /// Whether the speaker is the app in front, or started it (a script that starts a game, whose child owns the
    /// window), or (a Wine game) any game is in front, as CrossOver's processes come and go.
    private func inFront(_ speaker: Speaker) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let pid = front.processIdentifier
        return pid == speaker.pid || (speaker.isWine && Games.isGame(front))
            || SpeechPortSender.descends(pid, from: speaker.pid, parent: SpeechPortSender.parent(of:))
    }

    private func say(_ text: String, from speaker: Speaker) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if Speech.logsWords { Log.io("speech port (\(speaker.name)): \(t.prefix(160))") } else { Log.io("speech port (\(speaker.name)): [\(t.count) characters]") }
        Speech.speakNews(t)
    }

    // MARK: Asking the user

    private func ask(_ found: Speaker, then line: String) {
        guard !asking.contains(found.id), !TurnOverMenu.shared.isOpen else { return }
        // A program's own name can say little ("godot" for every Godot game): its window's title too ("godot,
        // SubCities"), asked briefly.
        // A program in front only because it started the app in front (a script that starts a game): that app's name.
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != found.pid, !found.isWine {
            let what = front.localizedName ?? front.executableURL?.lastPathComponent ?? ""
            let titled = Speaker(id: found.id, name: what.isEmpty || what == found.name ? found.name : "\(found.name), for \(what)", pid: found.pid, isWine: false)
            return askNamed(titled, then: line)
        }
        let app = AXUIElementCreateApplication(found.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let title = app.element(kAXFocusedWindowAttribute)?.string(kAXTitleAttribute).map { $0.replacingOccurrences(of: " (DEBUG)", with: "") }
        askNamed(Speaker(id: found.id, name: title.map { $0.isEmpty || $0 == found.name ? found.name : "\(found.name), \($0)" } ?? found.name, pid: found.pid, isWine: found.isWine), then: line)
    }

    private func askNamed(_ speaker: Speaker, then line: String) {
        asking.insert(speaker.id)
        tellAll(speaker.id)
        Log.info("speech port: asking whether \(speaker.name) may speak through TurnOver")
        let decide: (Bool?) -> Void = { [weak self] allowed in
            guard let self else { return }
            self.asking.remove(speaker.id)
            guard let allowed else { self.tellAll(speaker.id); Log.info("speech port: \(speaker.name): not now"); return }
            self.decisions[speaker.id] = (speaker.name, allowed)
            self.save()
            self.tellAll(speaker.id)
            Log.info("speech port: \(speaker.name) \(allowed ? "allowed" : "not allowed")")
            Speech.speakMessage(allowed ? String(localized: "\(speaker.name) can speak through TurnOver.", comment: "An app allowed to speak: its name") : String(localized: "\(speaker.name) won't be heard.", comment: "An app not allowed to speak: its name"))
            // The line that asked, said after the answer: only if the app is still in front (issue 56: it could speak
            // once after the user had switched away).
            if allowed, case .speak(let text) = Games.bridgeCommand(line) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard Core.active, self.inFront(speaker) else { Log.io("speech port: \(speaker.name) isn't in front; its first line is not said"); return }
                    self.say(text, from: speaker)
                }
            }
        }
        // A chosen item runs as close(); run(), so look a turn later: only a question closed with no choice is "not now".
        TurnOverMenu.shared.onClose = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { if self?.asking.contains(speaker.id) == true { self?.asking.remove(speaker.id); self?.tellAll(speaker.id) } } } }
        TurnOverMenu.shared.openList(verbatim: String(localized: "\(speaker.name) wants TurnOver to speak for it. Do you trust it?", comment: "An app asking to speak through TurnOver: its name"), items: [
            MenuItem("Don't allow", .action { decide(false) }, hint: "\(speaker.name) won't be heard; you can change this in Settings, Apps that speak through TurnOver"),
            MenuItem("Allow", .action { decide(true) }, hint: "\(speaker.name) can make TurnOver say anything while it is the app in front, and nothing else"),
            MenuItem("Not now", .action { decide(nil) }, hint: "Asked again the next time it wants to speak"),
        ])
    }

    // MARK: The decisions, kept

    private var file: URL { AppPaths.file("speech-apps.json") }

    private func load() {
        guard let data = try? Data(contentsOf: file), let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: Any]] else { return }
        for (id, v) in d { if let name = v["name"] as? String, let allowed = v["allowed"] as? Bool { decisions[id] = (name, allowed) } }
    }

    private func save() {
        var d: [String: [String: Any]] = [:]
        for (id, v) in decisions { d[id] = ["name": v.name, "allowed": v.allowed] }
        guard let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]) else { return }
        FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    /// Settings, Apps that speak through TurnOver: each app asked about, allowed or not, Right Arrow to change.
    /// The apps that have asked to speak through TurnOver, for the Settings window: id, name, allowed.
    public var appDecisions: [(id: String, name: String, allowed: Bool)] {
        decisions.sorted { $0.value.name.lowercased() < $1.value.name.lowercased() }.map { ($0.key, $0.value.name, $0.value.allowed) }
    }
    public func setAllowed(_ id: String, _ on: Bool) {
        guard decisions[id] != nil else { return }
        decisions[id]?.allowed = on; save(); tellAll(id)
    }

    func menuItems() -> [MenuItem] {
        guard !decisions.isEmpty else { return [MenuItem("No app has asked yet", .action {})] }
        return decisions.sorted { $0.value.name.lowercased() < $1.value.name.lowercased() }.map { id, v in
            MenuItem(verbatim: v.name, .toggle(get: { [weak self] in self?.decisions[id]?.allowed ?? false },
                                     set: { [weak self] on in self?.decisions[id]?.allowed = on; self?.save(); self?.tellAll(id) }),
                     hint: "Allowed: it can make TurnOver speak while it is the app in front")
        }
    }

    // MARK: Who it is (off the main thread)

    /// The program at the other end of a connection to this Mac's port: the process holding the other end, found in
    /// the kernel's own list of each process's sockets, then named by its code signature.
    nonisolated static func identify(remotePort: UInt16, ourPort: UInt16) -> Speaker? {
        guard let pid = pid(holdingLocalPort: remotePort, connectedTo: ourPort) else { return nil }
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        let path = length > 0 ? String(decoding: pathBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        let exe = URL(fileURLWithPath: path).lastPathComponent
        // A script: known by its own path (allowing one Python script mustn't allow them all).
        if SpeechPortSender.isInterpreter(exe),
           let script = SpeechPortSender.script(arguments: SpeechPortSender.arguments(of: pid), workingFolder: SpeechPortSender.workingFolder(of: pid)) {
            let scriptName = script.hasPrefix("module:") ? String(script.dropFirst(7)) : URL(fileURLWithPath: script).lastPathComponent
            return Speaker(id: "script:\(script)", name: scriptName, pid: pid, isWine: false)
        }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? (exe.isEmpty ? String(localized: "a program", comment: "A program with no name") : exe)
        var id = "path:\(path)"
        var code: SecCode?
        if SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code) == errSecSuccess, let code {
            var staticCode: SecStaticCode?
            var info: CFDictionary?
            if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
               SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
               let d = info as? [String: Any], let team = d[kSecCodeInfoTeamIdentifier as String] as? String,
               let identifier = d[kSecCodeInfoIdentifier as String] as? String {
                id = "team:\(team)/\(identifier)"
            }
        }
        return Speaker(id: id, name: name, pid: pid, isWine: Games.isWineProcess(name: name, path: path))
    }

    /// The process with a TCP socket from `localPort` to `ourPort` on this Mac.
    nonisolated static func pid(holdingLocalPort localPort: UInt16, connectedTo ourPort: UInt16) -> pid_t? {
        let me = getpid()
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        for pid in pids.prefix(Int(max(0, got))) where pid > 0 && pid != me {
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.size)
            let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bytes)
            guard filled > 0 else { continue }
            for fd in fds.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.size) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size, info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
                let l = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
                let f = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
                if l == localPort, f == ourPort { return pid }
            }
        }
        return nil
    }
}

/// A connection's speaker, once known, and the lines that came before it was.
final class SpeakerBox {
    var speaker: SpeechPort.Speaker?
    /// The look-up has finished, found or not (lines before it are held).
    var identified = false
    /// The app asked for a reply to each line ("R").
    var replies = false
    var held: [String] = []
}

/// The pure parts of telling who is speaking, for the tests.
nonisolated public enum SpeechPortSender {
    /// Programs that run a script named in their arguments; the script, not the interpreter, is who speaks.
    public static func isInterpreter(_ executable: String) -> Bool {
        let e = executable.lowercased()
        return e.hasPrefix("python") || e.hasPrefix("perl") || e.hasPrefix("ruby")
            || ["node", "bash", "sh", "zsh", "dash", "fish", "osascript", "php", "lua", "tclsh"].contains(e)
    }

    /// The script an interpreter runs, from its arguments (the first is the interpreter): the first argument that is not
    /// an option, made absolute against the working folder. Nil when it runs code given inline ("-c", "-e") or none.
    public static func script(arguments: [String], workingFolder: String?) -> String? {
        var i = 1
        while i < arguments.count {
            let a = arguments[i]
            if a == "-c" || a == "-e" || a == "--eval" || a == "-" { return nil }
            if a == "-m" { return i + 1 < arguments.count ? "module:" + arguments[i + 1] : nil }
            if a == "-W" || a == "-X" { i += 2; continue }   // Python's options that take a value
            if a == "--" { i += 1; continue }
            if a.hasPrefix("-") { i += 1; continue }
            if a.hasPrefix("/") { return URL(fileURLWithPath: a).standardizedFileURL.path }
            guard let workingFolder, !workingFolder.isEmpty else { return a }
            return URL(fileURLWithPath: a, relativeTo: URL(fileURLWithPath: workingFolder, isDirectory: true)).standardizedFileURL.path
        }
        return nil
    }

    /// Whether `pid` is `ancestor` or one of its descendants, following `parent` up to launchd (at most 64 steps).
    public static func descends(_ pid: pid_t, from ancestor: pid_t, parent: (pid_t) -> pid_t?) -> Bool {
        guard ancestor > 1 else { return false }
        var p = pid
        for _ in 0..<64 {
            if p == ancestor { return true }
            guard p > 1, let up = parent(p), up != p else { return false }
            p = up
        }
        return false
    }

    /// A process's parent, from the kernel.
    public static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// A process's arguments (KERN_PROCARGS2: the argument count, the executable's path, then the arguments).
    public static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size, buffer[i] != 0 { i += 1 }        // the executable's path
        while i < size, buffer[i] == 0 { i += 1 }        // its padding
        var args: [String] = []
        while i < size, args.count < Int(argc) {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            args.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    /// A process's working folder.
    public static func workingFolder(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
