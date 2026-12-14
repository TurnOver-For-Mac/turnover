// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Security

/// After an update a login item can still be running the old executable
/// even when the bundle path and version are unchanged.
package enum KeyHelperImage {
    package static func matches(pid: pid_t, installed: URL) -> Bool {
        var guest: SecCode?
        var origin, file: SecStaticCode?
        // Check that the process still matches its files. A replaced executable
        // fails this same validation on the signed control channel.
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(guest, SecCSFlags(rawValue: kSecCSUseAllArchitectures), &origin) == errSecSuccess, let origin,
              SecStaticCodeCreateWithPath(installed as CFURL, [], &file) == errSecSuccess, let file else { return false }
        // Compare whole binaries, so running another slice of a universal
        // executable is not mistaken for a stale helper.
        return CFEqual(origin, file)
    }
}
