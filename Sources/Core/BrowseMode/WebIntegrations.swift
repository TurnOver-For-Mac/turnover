// SPDX-License-Identifier: GPL-3.0-or-later
// Websites TurnOver reads in a way of their own, in any browser. An app module belongs to one app by its bundle
// identifier; a website runs in Safari, Chrome or Firefox alike, so it registers here instead. A site can own
// live regions, taking their additions before TurnOver's general live region reader, and can name elements that
// take typing though accessibility reports them as something else. 8 Dec 2026: Google's editors needed both
// (issue #444): Safari 27 posts their live region's additions as announcements with the text, Chrome and Firefox
// post AXLiveRegionChanged with none, and Chrome and Firefox report the typing target as a group.
import Foundation
import ApplicationServices

/// A website's own reading of its live regions and typing targets. Every requirement has a default that leaves
/// the element to TurnOver's general rules.
public protocol WebIntegration {
    /// Whether this live region is the site's own: its additions go to the site, not to the general reader.
    static func ownsLiveRegion(_ region: AXUIElement) -> Bool
    /// What was added to an owned region since its last change, read from the region, for a browser that reports a
    /// change without its text (Chrome, Firefox). Asked on every change of the browser in front, spoken or not.
    static func addedPieces(in region: AXUIElement) -> [String]
    /// Told when the app with this pid becomes the active app. Changes went unread while it was not, so
    /// `addedPieces` should next count from the region as it is now.
    static func appCameToFront(pid: pid_t)
    /// Speaks an addition to an owned region: Safari's announced text as one piece, or what `addedPieces` read.
    /// Asked only while live region speech is allowed (the browser in front, not asleep, not direct, no say all);
    /// whether the dynamic content setting applies is the site's choice.
    static func speakAddition(_ pieces: [String])
    /// Whether typing into this element is echoed as into an edit control.
    static func isTypingTarget(_ element: AXUIElement) -> Bool
}

public extension WebIntegration {
    static func ownsLiveRegion(_ region: AXUIElement) -> Bool { false }
    static func addedPieces(in region: AXUIElement) -> [String] { [] }
    static func appCameToFront(pid: pid_t) {}
    static func speakAddition(_ pieces: [String]) {}
    static func isTypingTarget(_ element: AXUIElement) -> Bool { false }
}

/// The registered web integrations, asked in the order they were registered.
public enum WebIntegrations {
    private static var registered: [any WebIntegration.Type] = []

    /// Adds a site; a second registration of the same site changes nothing.
    public static func register(_ site: any WebIntegration.Type) {
        guard !registered.contains(where: { ObjectIdentifier($0) == ObjectIdentifier(site) }) else { return }
        registered.append(site)
    }

    /// The site that owns this live region, or nil for the general reader.
    public static func liveRegionOwner(_ region: AXUIElement) -> (any WebIntegration.Type)? {
        registered.first { $0.ownsLiveRegion(region) }
    }

    /// Tells every site that the app with this pid is now the active app.
    public static func appCameToFront(pid: pid_t) {
        registered.forEach { $0.appCameToFront(pid: pid) }
    }

    /// Whether some site takes typing into this element as typing into an edit control.
    public static func isTypingTarget(_ element: AXUIElement) -> Bool {
        registered.contains { $0.isTypingTarget(element) }
    }
}
