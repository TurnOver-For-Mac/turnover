// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// 10 Dec 2026, the CoExist audit review: the deadline thread and startup share a single progress snapshot.
nonisolated package final class StartupProgress: Sendable {
    private let progress = Locked((started: false, step: "not started"))

    package init() {}

    package var started: Bool {
        get { progress.value.started }
        set { progress.lock.withLock { progress.unsafeValue.started = newValue } }
    }

    package var step: String {
        get { progress.value.step }
        set { progress.lock.withLock { progress.unsafeValue.step = newValue } }
    }

    package var stalledStep: String? {
        let snapshot = progress.value
        return snapshot.started ? nil : snapshot.step
    }

    package static func recordStall(in history: String, at now: TimeInterval) -> [TimeInterval] {
        history.split(separator: "\n").compactMap { Double($0) }.filter { now - $0 < 300 } + [now]
    }
}
