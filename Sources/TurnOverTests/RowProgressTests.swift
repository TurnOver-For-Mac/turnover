// SPDX-License-Identifier: GPL-3.0-or-later
// 30 Nov 2026: a row in Safari's Downloads said only the file's name. Its cell describes itself with the name, so the
// progress bar and the status line inside it were never read.
import Foundation
import AXFixtures
import TurnOverCore

func rowProgressTests() {
    test("Row progress: a progress bar's value is spoken as a percentage") {
        expect(TurnOverObject.progressSpeech(NSNumber(value: 0.5485675480189236)), "55 percent")
        expect(TurnOverObject.progressSpeech(NSNumber(value: 1.0)), "100 percent")
        expect(TurnOverObject.progressSpeech(NSNumber(value: 40.0)), "40 percent", "a bar that counts in percent")
        expect(TurnOverObject.progressSpeech(nil), nil)
        expect(TurnOverObject.progressSpeech("x" as NSString), nil)
    }
    test("Row progress: unusable numeric values cannot stop speech") {
        for value in [Double.nan, Double.infinity, -Double.infinity, 1.0e30] {
            expect(TurnOverObject.progressSpeech(NSNumber(value: value)), nil)
        }

        @MainActor func spoken(role: String, value: Double, min: Double, max: Double) -> String? {
            AXReplay.load(.init(app: "Public numeric control", bundle: "test.numeric-control",
                                recorded: "synthetic", root: 1, application: nil, focus: 1, nodes: [
                .init(id: 1, attrs: ["AXRole": .string(role), "AXValue": .number(value),
                                     "AXMinValue": .number(min), "AXMaxValue": .number(max)]),
            ]))
            defer { AXReplay.unload() }
            return ObjectFactory.make(AXReplay.element(1)).value
        }

        expect(spoken(role: "AXSlider", value: 0.62, min: 0, max: 1), "62 percent")
        expect(spoken(role: "AXProgressIndicator", value: 60, min: 20, max: 100), "50 percent")
        expect(spoken(role: "AXSlider", value: .infinity, min: 0, max: 1), nil)
        expect(spoken(role: "AXProgressIndicator", value: .nan, min: 0, max: 100), nil)
        expect(spoken(role: "AXProgressIndicator", value: 40, min: 0, max: .infinity), "40")
    }
    test("Row progress: a described cell adds only the text its description lacks") {
        let name = "Mario Kart World.rar"
        let got = TurnOverObject.filterExtras(description: name, texts: [name, "43 percent", "10.30 GB of 23.65 GB", "43 percent", ""])
        expect(got, ["43 percent", "10.30 GB of 23.65 GB"])
        expect(TurnOverObject.filterExtras(description: "Boson, en.wikipedia.org", texts: ["Boson", "en.wikipedia.org"]), [], "a Reading List cell says it once")
    }
}
