// SPDX-License-Identifier: GPL-3.0-or-later

/// The settings wire format uses an empty voice list to include every available voice.
package enum VoiceRotorSelection {
    package static func includes(_ id: String, saved: [String]) -> Bool {
        saved.isEmpty || saved.contains(id)
    }

    package static func setting(_ id: String, included: Bool, saved: [String], available: [String]) -> [String] {
        guard available.contains(id), included != includes(id, saved: saved) else { return saved }

        var updated = saved.isEmpty ? available : saved
        updated.removeAll { $0 == id }
        if included { updated.append(id) }

        // Clearing the last checked voice would turn every voice back on. Keep the unchecked voice out.
        if updated.isEmpty { return available.filter { $0 != id } }
        if Set(updated) == Set(available) { return [] }
        return updated
    }
}
