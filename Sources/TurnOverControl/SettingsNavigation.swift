// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Settings and the reader share the Mac's monotonic clock. A sidebar selection supersedes requests already sent,
/// including ones still queued on the control socket.
nonisolated package struct SettingsNavigation {
    package struct Request: Equatable, Sendable {
        package let id: UInt64
        package let section: String

        package init(id: UInt64, section: String) {
            self.id = id
            self.section = section
        }

        package init?(_ fields: [String: Any]) {
            guard let raw = fields["request"] as? String, let id = UInt64(raw),
                  let section = fields["section"] as? String else { return nil }
            self.init(id: id, section: section)
        }

        package var fields: [String: Any] { ["request": String(id), "section": section] }
    }

    package init() {}

    private var lastSeen: UInt64 = 0
    private var lastManualSelection: UInt64 = 0

    package mutating func selected(at time: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lastManualSelection = time
    }

    package enum Decision: Equatable { case alreadySeen, superseded, open }

    package mutating func receive(_ request: Request) -> Decision {
        guard request.id > lastSeen else { return .alreadySeen }
        lastSeen = request.id
        return request.id > lastManualSelection ? .open : .superseded
    }

}
