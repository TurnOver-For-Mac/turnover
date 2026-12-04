// SPDX-License-Identifier: GPL-3.0-or-later
// turnover-tests: TurnOver's unit tests (8 Oct 2026, from the team review). No XCTest: a plain executable that
// build.sh runs before installing, so a failing test stops a build going out. Pure functions first; then the
// views against recorded accessibility trees (Tests/Fixtures) replayed through AXReplayShim.
//
//   turnover-tests [name-filter] [-v] [--parallel [copies]]
import Foundation

enum Harness {
    static var passed = 0
    static var failed = 0
    static var current = ""
    static var verbose = CommandLine.arguments.contains("-v")
    static var filter: String? = {
        var args = CommandLine.arguments.dropFirst()[...]
        while let a = args.first {
            args = args.dropFirst()
            if a == "--parallel" { if let n = args.first, Int(n) != nil { args = args.dropFirst() }; continue }
            if !a.hasPrefix("-") { return a }
        }
        return nil
    }()
    static var failures: [String] = []

    static var quiet = false
    static var passedOnSecondTry: [String] = []

    // 20 Nov 2026: on GitHub's shared machines a few tests, timed against a real clock or a Mac service, failed about
    // one run in six for no fault of TurnOver's. There (GITHUB_ACTIONS=true) a failing test gets one second try and
    // counts as failed only if it fails again; the pass is still listed. On a developer's Mac every test is strict, because
    // every test is run before an install. TURNOVER_TEST_SECOND_TRY=1 or 0 forces it on or off.
    static func secondTryAllowed(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        switch env["TURNOVER_TEST_SECOND_TRY"] {
        case "1": return true
        case "0": return false
        default: return env["GITHUB_ACTIONS"] == "true"
        }
    }
    enum Outcome: Equatable { case passed, passedOnSecondTry, failed }

    /// Runs one body, with one more try if allowed. Leaves `failed` and `failures` holding only the last try's failures.
    static func attempt(_ name: String, secondTry: Bool, _ body: () throws -> Void) -> Outcome {
        current = name
        let before = failed, linesBefore = failures.count
        do { try body() } catch { fail("threw \(error)") }
        if failed == before { return .passed }
        guard secondTry else { return .failed }
        if !quiet { print("AGAIN \(name)") }
        failed = before
        failures.removeSubrange(linesBefore...)
        current = name
        do { try body() } catch { fail("threw \(error)") }
        return failed == before ? .passedOnSecondTry : .failed
    }

    // --parallel (2 Dec 2026): the run took 199 s, nearly all of it waiting on a clock (51 tests over a second
    // took 111 s), with the processor idle. Copies of this program share the test files: each copy, reaching a file
    // no copy has taken, takes it (a file made in the claims folder, which only one copy can create) and runs its
    // tests, in their order; the rest skip them. A file's tests always run together and in order, as they were
    // written; what they need from before is set up in main.swift for every copy. 34 s with ten copies.
    static let claims = ProcessInfo.processInfo.environment["TURNOVER_TEST_CLAIMS"]
    static var mine: [String: Bool] = [:]
    static func runsHere(_ file: String) -> Bool {
        guard let claims else { return true }
        if let known = mine[file] { return known }
        let path = claims + "/" + file.replacingOccurrences(of: "/", with: "_")
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        let why = errno
        if fd >= 0 { close(fd); mine[file] = true; return true }
        if why == EEXIST { mine[file] = false; return false }   // another copy has it
        // Any other failure (the folder gone, the disk full) is no claim at all: had it counted as taken, every copy would
        // skip every test and the run would pass with none run (review, 3 Dec 2026). This copy ends without its
        // summary, which fails the run.
        print("could not claim \(file) in \(claims): \(String(cString: strerror(why)))")
        exit(1)
    }

    /// A copy ends when the run that started it is gone (build.sh stopped, or Control-C), instead of running on alone.
    static func watchParent() {
        let parent = getppid()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 1, repeating: 1)
        let check: @Sendable () -> Void = { if getppid() != parent { exit(1) } }   // on the timer's queue, not main
        timer.setEventHandler(handler: check)
        timer.resume()
        parentWatch = timer
    }
    static var parentWatch: DispatchSourceTimer?   // keeps the timer alive

    /// In a copy, a crash writes the crashing thread's call stack to the copy's output, which the run prints, then ends
    /// the copy by the same signal. A crash seen only on the build machines (4 Dec 2026, signal 11, not met here in 18
    /// runs of 2 to 4 copies or 48 random sets of test files) then says where it was.
    /// Not on the main actor: the handler runs on whichever thread crashed (the build machines, 4 Dec 2026: a background
    /// queue, and the runtime warned that a main-actor function was called off the main thread).
    nonisolated static func reportCrashes() {
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] {
            signal(sig, { sig in
                // Only calls that are safe in a signal handler, and nothing allocated on the heap: write, backtrace,
                // backtrace_symbols_fd, signal, raise, with the frames on the stack.
                let said: StaticString = "\ncrashed; the call stack (the run names the signal):\n"
                write(STDERR_FILENO, said.utf8Start, said.utf8CodeUnitCount)
                withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: 64) { frames in
                    backtrace_symbols_fd(frames.baseAddress, backtrace(frames.baseAddress, 64), STDERR_FILENO)
                }
                signal(sig, SIG_DFL)
                raise(sig)
            })
        }
    }
    static var signalSources: [DispatchSourceSignal] = []   // keeps the parallel run's signal handlers alive

    // A copy that crashes takes its unwritten output with it, so each copy also writes the file and test it is about
    // to run to its own trail in the claims folder, unbuffered; the run names the last one for a copy that died
    // (review, 4 Dec 2026: a crash seen only side by side does not show in a run of one copy).
    static let trail: Int32 = claims.map { open($0 + "/trail-\(getpid())", O_CREAT | O_WRONLY | O_APPEND, 0o600) } ?? -1
    static func leaveTrail(_ file: String, _ name: String) {
        guard trail >= 0 else { return }
        let line = Array("\(file)\t\(name)\n".utf8)
        _ = line.withUnsafeBytes { write(trail, $0.baseAddress, $0.count) }
    }

    static func test(_ name: String, file: String = #fileID, _ body: () throws -> Void) {
        if let f = filter, !name.localizedCaseInsensitiveContains(f) { return }
        guard runsHere(file) else { return }
        leaveTrail(file, name)
        switch attempt(name, secondTry: secondTryAllowed(), body) {
        case .passed: passed += 1; if verbose { print("ok   \(name)") }
        case .passedOnSecondTry: passed += 1; passedOnSecondTry.append(name); print("ok   \(name) (on the second try)")
        case .failed: print("FAIL \(name)")
        }
    }
    static func fail(_ what: String, file: String = #fileID, line: Int = #line) {
        failed += 1
        failures.append("\(current): \(what) (\(file):\(line))")
        if !quiet { print("     \(what) (\(file):\(line))") }
    }
    /// `--parallel [n]`: runs n copies (the processor count by default) and reports them as one run. Each copy's lines
    /// are printed together once it ends; the summary is the sum. A copy that ends without its summary line (a crash)
    /// fails the run.
    static func runParallel() -> Never {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let i = args.firstIndex(of: "--parallel") else { fatalError("runParallel without --parallel") }
        let count = (i + 1 < args.count ? Int(args[i + 1]) : nil) ?? ProcessInfo.processInfo.activeProcessorCount
        var passOn = args; passOn.remove(at: i); if i < passOn.count, Int(passOn[i]) != nil { passOn.remove(at: i) }
        let claims = FileManager.default.temporaryDirectory.appendingPathComponent("turnover-test-claims-\(UUID().uuidString)")
        // exit() runs no defer: every way out goes through end, so a run leaves no folder behind.
        func end(_ status: Int32) -> Never { try? FileManager.default.removeItem(at: claims); exit(status) }
        do { try FileManager.default.createDirectory(at: claims, withIntermediateDirectories: true) }
        catch { print("could not make the claims folder \(claims.path): \(error.localizedDescription)"); exit(1) }
        // Stopped from outside (Control-C, or build.sh stopping): the folder goes too, and the copies end by themselves.
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            let stop: @Sendable () -> Void = { try? FileManager.default.removeItem(at: claims); exit(1) }
            source.setEventHandler(handler: stop)
            source.resume()
            signalSources.append(source)
        }
        var env = ProcessInfo.processInfo.environment
        env["TURNOVER_TEST_CLAIMS"] = claims.path
        env.removeValue(forKey: "TURNOVER_TESTS_RELAUNCHED")
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var runs: [(Process, URL)] = []
        for n in 0..<max(1, count) {
            let p = Process(), out = claims.appendingPathComponent("copy-\(n).txt")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: out) else { print("could not open \(out.path)"); end(1) }
            p.executableURL = exe; p.arguments = passOn; p.environment = env
            p.standardOutput = h; p.standardError = h
            do { try p.run() } catch { print("could not start a copy: \(error)"); end(1) }
            runs.append((p, out))
        }
        var total = (passed: 0, failed: 0), lost = 0
        for (n, (p, out)) in runs.enumerated() {
            p.waitUntilExit()
            let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            while lines.last == "" { lines.removeLast() }
            let parts = lines.last?.split(separator: " ") ?? []
            if parts.count == 4, parts[1] == "passed,", parts[3] == "failed", let a = Int(parts[0]), let b = Int(parts[2]) {
                total.passed += a; total.failed += b; lines.removeLast()
            } else {
                lost += 1
                lines.append(lostCopy(n, p, trail: claims.appendingPathComponent("trail-\(p.processIdentifier)")))
            }
            if !lines.isEmpty { print(lines.joined(separator: "\n")) }
        }
        // A run in which no test ran passes nothing: with a filter that matches no test name, or copies that all skipped.
        let none = total.passed + total.failed == 0
        if none { print("no test ran") }
        print("\(total.passed) passed, \(total.failed + lost + (none ? 1 : 0)) failed")
        end(total.failed == 0 && lost == 0 && !none ? 0 : 1)
    }

    /// What the run says of a copy that ended without its summary: how it ended, and the file and test it was in.
    static func lostCopy(_ n: Int, _ p: Process, trail: URL) -> String {
        let how = p.terminationReason == .uncaughtSignal
            ? "signal \(p.terminationStatus), \(String(cString: strsignal(p.terminationStatus)))"
            : "status \(p.terminationStatus)"
        let last = ((try? String(contentsOf: trail, encoding: .utf8)) ?? "")
            .split(separator: "\n").last?.split(separator: "\t", maxSplits: 1).map(String.init)
        guard let last, last.count == 2 else {
            return "copy \(n) ended without its summary (\(how)) before it began a test"
        }
        return "copy \(n) ended without its summary (\(how)) in \(last[0]), "
            + "during or after \"\(last[1])\""
    }

    static func finish() -> Never {
        if !passedOnSecondTry.isEmpty {
            print("\(passedOnSecondTry.count) passed only on a second try: \(passedOnSecondTry.joined(separator: ", "))")
        }
        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

func check(_ condition: @autoclosure () -> Bool, _ what: String, file: String = #fileID, line: Int = #line) {
    if !condition() { Harness.fail(what, file: file, line: line) }
}
func expect<T: Equatable>(_ got: T, _ want: T, _ what: String = "", file: String = #fileID, line: Int = #line) {
    if got != want { Harness.fail("\(what)\(what.isEmpty ? "" : ": ")got \(String(reflecting: got)), wanted \(String(reflecting: want))", file: file, line: line) }
}
func test(_ name: String, file: String = #fileID, _ body: () throws -> Void) { Harness.test(name, file: file, body) }

/// A fixture by name, from Tests/Fixtures beside the sources.
func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/\(name).json")
}
