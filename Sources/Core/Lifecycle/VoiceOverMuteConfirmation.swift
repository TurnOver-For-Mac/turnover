// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// 14 Nov 2026: helper stdout is a stream, not one reply per read. No requested
// state is accepted as evidence; missing, stale or mismatched status fails closed.
public struct VoiceOverMuteConfirmation {
    private var buffer = Data()
    private var request: String?
    public mutating func expect(_ token: String) { request = token; status = nil }
    private var status: (pid: Int32, silent: Bool, time: Double)?
    public init() {}
    public mutating func reset() { buffer.removeAll(); status = nil; request = nil }
    public mutating func consume(_ data: Data, now: Double) -> [String] {
        buffer.append(data)
        guard buffer.count <= 4096 else { reset(); return [] }
        var lines: [String] = []
        while let end = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<end], as: UTF8.self)
            buffer.removeSubrange(...end)
            lines.append(line)
            let fields = line.split(separator: " ")
            if fields.count == 4,
               let request,
               fields[3] == request,
               fields[0] == "status",
               let pid = Int32(fields[1]),
               fields[2] == "on" || fields[2] == "off" {
                status = (pid, fields[2] == "on", now)
            } else if let kind = fields.first, ["off", "failed", "denied", "error"].contains(kind) { status = nil }
        }
        return lines
    }
    public func value(pid: Int32, wanted: Bool, now: Double) -> Bool? {
        guard let status, status.pid == pid, status.silent == wanted,
              now >= status.time, now - status.time <= 0.75 else { return nil }
        return status.silent
    }
}

/// 10 Dec 2026, the CoExist audit: "off" is a request, not a release. The helper answers each one with a bare
/// "off" once its main thread has removed the tap, in the order the requests were sent; a helper held inside a
/// Core Audio call never answers, so each release gets its own deadline and the helper is ended past it.
package struct CoexistReleaseAcks {
    private var sent: UInt64 = 0
    private var acknowledged: UInt64 = 0
    package init() {}
    /// Records one "off" sent; the acknowledgement count its release waits for.
    package mutating func send() -> UInt64 { sent &+= 1; return sent }
    package mutating func receive(_ reply: String) {
        // "off <generation>" is a lease expiry, not an answer to a request.
        if reply == "off", acknowledged < sent { acknowledged += 1 }
    }
    package func isAcknowledged(_ ticket: UInt64) -> Bool { acknowledged >= ticket }
}

/// 10 Dec 2026: permission can take longer than the app stays in front. Only the
/// current attempt may commit its prepared tap and then take the keys.
package struct CoexistMuteLease {
    package enum Loss: Equatable { case unavailable, permissionDenied }
    package enum Action: Equatable { case mute, takeKeys, release(Loss) }
    private enum Phase { case preparing, committing, muted, released }
    private var phase = Phase.preparing
    private var lastRequest: ContinuousClock.Instant?
    package let generation: UInt64
    package init(_ generation: UInt64) { self.generation = generation }
    package var wantedSilent: Bool { phase == .committing || phase == .muted }
    package var canRenew: Bool { isCurrent(at: .now) }
    package func isCurrent(at now: ContinuousClock.Instant) -> Bool {
        phase == .muted && withinLease(at: now)
    }

    private func withinLease(at now: ContinuousClock.Instant) -> Bool {
        guard let lastRequest else { return false }
        return now - lastRequest < .seconds(3)
    }

    package mutating func renew(at now: ContinuousClock.Instant = .now) -> Bool {
        guard isCurrent(at: now) else { return false }
        lastRequest = now
        return true
    }

    package mutating func receive(_ reply: String, at now: ContinuousClock.Instant = .now) -> Action? {
        let words = reply.split(separator: " ")
        guard phase != .released, words.count >= 2, UInt64(words[1]) == generation else { return nil }
        switch words[0] {
        case "prepared" where words.count == 2 && phase == .preparing:
            phase = .committing
            lastRequest = now
            return .mute
        case "on" where words.count == 2 && phase == .committing:
            // 10 Dec 2026: main can be stuck while the helper expires an earlier reply.
            guard withinLease(at: now) else { phase = .released; return .release(.unavailable) }
            phase = .muted
            return .takeKeys
        case "off", "failed":
            phase = .released
            return .release(.unavailable)
        case "denied":
            phase = .released
            // A denial includes the operation and its Core Audio status. An incomplete reply is retryable.
            guard words.count >= 4, let raw = words.last, let status = Int32(raw), status != 0 else {
                return .release(.unavailable)
            }
            return .release(.permissionDenied)
        default: return nil
        }
    }
}
