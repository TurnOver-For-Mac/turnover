// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func sliderEdgeTests() {
    test("Slider: a key towards the limit the value already sits at is an edge at once") {
        func edge(_ key: Int64, _ v: Double?, _ lo: Double?, _ hi: Double?) -> Bool {
            Slider.keyPushesPastLimit(keyCode: key, value: v.map { NSNumber(value: $0) }, minimum: lo.map { NSNumber(value: $0) }, maximum: hi.map { NSNumber(value: $0) })
        }
        expect(edge(125, 10, 10, 1000), true, "Down at the minimum")
        expect(edge(123, 10, 10, 1000), true, "Left at the minimum")
        expect(edge(121, 10, 10, 1000), true, "Page Down at the minimum")
        expect(edge(126, 1000, 10, 1000), true, "Up at the maximum")
        expect(edge(124, 1000, 10, 1000), true, "Right at the maximum")
        expect(edge(116, 1000, 10, 1000), true, "Page Up at the maximum")
        expect(edge(126, 10, 10, 1000), false, "Up at the minimum moves")
        expect(edge(125, 1000, 10, 1000), false, "Down at the maximum moves")
        expect(edge(125, 500, 10, 1000), false, "Down in the middle moves")
        expect(edge(125, 10, nil, 1000), false, "no minimum: as before")
        expect(edge(125, nil, 10, 1000), false, "no value: as before")
        expect(edge(36, 10, 10, 1000), false, "another key is left alone")
    }
}
