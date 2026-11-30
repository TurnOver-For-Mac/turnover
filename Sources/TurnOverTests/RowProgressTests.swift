// SPDX-License-Identifier: GPL-3.0-or-later
// 30 Nov 2026: a row in Safari's Downloads said only the file's name. Its cell describes itself with the name, so the
// progress bar and the status line inside it were never read.
import Foundation
import TurnOverCore

func rowProgressTests() {
    test("Row progress: a progress bar's value is spoken as a percentage") {
        expect(TurnOverObject.progressSpeech(NSNumber(value: 0.5485675480189236)), "55 percent")
        expect(TurnOverObject.progressSpeech(NSNumber(value: 1.0)), "100 percent")
        expect(TurnOverObject.progressSpeech(NSNumber(value: 40.0)), "40 percent", "a bar that counts in percent")
        expect(TurnOverObject.progressSpeech(nil), nil)
        expect(TurnOverObject.progressSpeech("x" as NSString), nil)
    }
    test("Row progress: a described cell adds only the text its description lacks") {
        let name = "Mario Kart World.rar"
        let got = TurnOverObject.filterExtras(description: name, texts: [name, "43 percent", "10.30 GB of 23.65 GB", "43 percent", ""])
        expect(got, ["43 percent", "10.30 GB of 23.65 GB"])
        expect(TurnOverObject.filterExtras(description: "Boson, en.wikipedia.org", texts: ["Boson", "en.wikipedia.org"]), [], "a Reading List cell says it once")
    }
}
