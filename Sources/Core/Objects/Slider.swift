// SPDX-License-Identifier: GPL-3.0-or-later
// Sliders: the arrows change the value and the new value is read.
// Behaviours (NVDA: NVDAObjects.behaviors): the object classes every application shares; app modules subclass them.
import Foundation
import ApplicationServices
import AppKit
import TurnOverAX

/// A slider: the arrows and Page keys change it, and the new value is said even when the app announces nothing
/// (SwiftUI's sliders post no value change: TurnOver Settings' Pitch moved in silence, 18 Oct 2026).
open class Slider: TurnOverObject {
    open override func initOverlay() {
        super.initOverlay()
        script("slider_change", String(localized: "Changes the slider and says its new value", comment: "A command, as the key list and keyboard help say it"), gestures: ["kb:leftArrow", "kb:rightArrow", "kb:upArrow", "kb:downArrow", "kb:pageUp", "kb:pageDown", "kb:home", "kb:end"], category: "Sliders") { [weak self] g in
            guard let self else { g.send(); return }
            let before = self.element.attr(kAXValueAttribute).map { "\($0)" }
            let spokenBefore = Speech.lastSpoken
            // At the end of its range the value can never change, so the wait below would only delay the tone
            // (a web slider at its minimum, Down arrow: 565 ms a press, and the keys pressed meanwhile waited up
            // to 923 ms; seen in the log of 1 Dec 2026). The key is still sent, because the app may do something
            // with it. When the limits are missing or not numbers the answer is false and nothing changes.
            let atLimit = Slider.keyPushesPastLimit(keyCode: g.keyCode, value: self.element.attr(kAXValueAttribute) as? NSNumber,
                                                    minimum: self.element.attr(kAXMinValueAttribute) as? NSNumber,
                                                    maximum: self.element.attr(kAXMaxValueAttribute) as? NSNumber)
            g.send()
            if atLimit { Tones.edge(); return }
            _ = Poll.pumping(every: 0.02, limit: 0.4) { self.element.attr(kAXValueAttribute).map { "\($0)" } != before }
            let now = self.element.string(kAXValueDescriptionAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? self.element.attr(kAXValueAttribute).map { v -> String in
                if let n = v as? NSNumber { let d = n.doubleValue; return d == d.rounded() ? String(Int(d)) : String(format: "%.1f", d) }
                return "\(v)"
            }
            guard let now else { return }
            if now == before { Tones.edge(); return }
            // The app may say it itself (a value change it posts, read as "67 percent"): a moment for that, then
            // only if nothing was said.
            _ = Poll.pumping(every: 0.02, limit: 0.15) { Speech.lastSpoken != spokenBefore }
            if Speech.lastSpoken != spokenBefore { return }
            Speech.cancel()
            Speech.speakMessage(now)
        }
    }

    /// True when the key can only push the slider further than its minimum or maximum, so its value cannot change.
    /// Left, Down, Page Down and Home go towards the minimum; Right, Up, Page Up and End towards the maximum.
    public nonisolated static func keyPushesPastLimit(keyCode: Int64, value: NSNumber?, minimum: NSNumber?, maximum: NSNumber?) -> Bool {
        guard let value = value?.doubleValue else { return false }
        switch keyCode {
        case 123, 125, 121, 115: if let m = minimum?.doubleValue { return value <= m }
        case 124, 126, 116, 119: if let m = maximum?.doubleValue { return value >= m }
        default: break
        }
        return false
    }
}
