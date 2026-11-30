// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import TurnOverAX

/// A menu item that is not in a real menu (the ChatGPT app's Codex "Power" item, a Chromium menu item) and changes its
/// level on Left and Right: the app sends no value-changed news for the focus, so the change was silent (Oliver, 30 Nov
/// 2026: the effort settings were "not reading again"). After a Left or Right key, the item's words (name, value,
/// description and the text inside it) are read again a moment later, and what is new is said. Items of native menus
/// are left alone: Left and Right there open and close submenus.
public enum SilentArrowWatch {
    private static let roles: Set<String> = ["AXMenuItem", "AXMenuItemCheckbox", "AXMenuItemRadio"]
    private static var baseline: (element: AXUIElement, words: Words)?
    private static var keyAt = Date.distantPast
    private static var eventAt = Date.distantPast
    private static var generation = 0

    package struct Words: Equatable {
        var title = ""
        var extras: [String] = []   // value, value description, description and inner text, without the title
        package init(title: String = "", extras: [String] = []) { self.title = title; self.extras = extras }
    }

    /// What the item says about its level, without ever holding more than a few elements.
    package static func words(of element: AXUIElement) -> Words {
        var w = Words()
        w.title = element.string(kAXTitleAttribute) ?? ""
        var found: [String] = []
        func add(_ s: String?) {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, s != w.title, !found.contains(s) else { return }
            found.append(s)
        }
        if let v = element.attr(kAXValueAttribute) {
            if let s = v as? String { add(s) }
        }
        add(element.string("AXValueDescription"))
        add(element.string(kAXDescriptionAttribute))
        var budget = 8
        func walk(_ e: AXUIElement, depth: Int) {
            guard depth < 3 else { return }
            for child in e.elements(kAXChildrenAttribute) {
                guard budget > 0 else { return }
                budget -= 1
                add(child.string(kAXTitleAttribute)); add(child.string(kAXValueAttribute)); add(child.string(kAXDescriptionAttribute))
                walk(child, depth: depth + 1)
            }
        }
        walk(element, depth: 0)
        w.extras = found
        return w
    }

    /// What is new between two readings, as one phrase, or nil when nothing is.
    package static func news(from before: Words, to after: Words) -> String? {
        guard before != after else { return nil }
        let fresh = after.extras.filter { !before.extras.contains($0) }
        if !fresh.isEmpty { return fresh.joined(separator: ", ") }
        if after.title != before.title, !after.title.isEmpty { return after.title }
        return nil
    }

    /// True for an item of a kind this watches: a menu item whose parent is not a real menu.
    package static func watches(_ element: AXUIElement) -> Bool {
        guard roles.contains(element.role) else { return false }
        return element.element(kAXParentAttribute)?.role != "AXMenu"
    }

    /// The focus came to an item: remember its words. Nothing more is said here: in web menus the item's focus speech
    /// already gives its description, and saying the extras again doubled it (30 Nov 2026 review).
    public static func focusEntered(_ element: AXUIElement) {
        guard watches(element) else { baseline = nil; return }
        let w = words(of: element)
        baseline = (element, w)
    }

    /// News of a changed value on the focus came through the usual route: that is the news, not this.
    public static func noteEvent() { eventAt = Date() }

    /// Called for every key down, on the keyboard thread.
    public static func keyDown(_ identifier: String) {
        guard identifier == "kb:leftArrow" || identifier == "kb:rightArrow" else { return }
        let at = Date()
        DispatchQueue.main.async { keyArrived(at: at) }
    }

    package static func keyArrived(at: Date, delays: [TimeInterval] = [0.12, 0.3, 0.6]) {
        guard let focus = API.focusObject?.element, watches(focus) else { return }
        keyAt = at
        generation += 1
        let mine = generation
        let before: Words
        if let b = baseline, b.element.isSame(focus) { before = b.words } else { before = words(of: focus); baseline = (focus, before) }
        var last = before
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard mine == generation, API.focusObject?.element.isSame(focus) == true else { return }
                let now = words(of: focus)
                guard now != last else { return }
                last = now
                baseline = (focus, now)
                if eventAt > keyAt { return }
                if let said = news(from: before, to: now) { Speech.speakMessage(said); generation += 1 }
            }
        }
    }
}
