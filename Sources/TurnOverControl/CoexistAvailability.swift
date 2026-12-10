// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// The audio process tap CoExist needs arrived in macOS 14.2. The reader and its helpers use the same
/// requirement so the Key sends a toggle only where the reader supports it (the CoExist audit, 10 Dec 2026).
public enum CoexistAvailability {
    public static let isSupported = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)
    )
}
