// SPDX-License-Identifier: GPL-3.0-or-later
// Changing voice, from Settings' Voice list or the speech settings ring: each voice keeps its own rate, volume and EQ
// (Config.Speech.voiceTunings), a natural voice as a Mac one (2 Nov 2026: "it should be all the same settings
// wherever the voice comes from"; "rate, volume, and the eq should be specific to each voice").
import Foundation
import AVFoundation
import TurnOverSpeech

enum VoiceTunings {
    static var assistive: (id: String, name: String) {
        (AssistiveVoice.id, String(localized: "Siri", comment: "Voice using the Read & Speak Siri preference"))
    }

    static func name(for id: String) -> String? {
        AssistiveVoice.selectionID(id) == AssistiveVoice.id ? assistive.name : AVSpeechSynthesisVoice(identifier: id)?.name
    }

    static func switchTo(_ id: String) {
        let old = KokoroVoice.speechVoiceID
        let from = AssistiveVoice.selectionID(old)
        let to = AssistiveVoice.selectionID(id)
        let renderID = id == AssistiveVoice.id ? config.speech.siriRenderID : id
        if to == AssistiveVoice.id, config.speech.voiceTunings[to] == nil {
            config.speech.voiceTunings[to] = config.speech.voiceTunings[renderID]
        }
        config.speech.switchTuning(from: from, to: to)
        if from == AssistiveVoice.id && from != to {
            // Keep a profile or legacy Siri selection available after switching away.
            config.speech.siriPreference = config.speech.siriRenderID
        }
        config.speech.siriImportNeedsChoice = false
        KokoroVoice.choose(renderID)
        Speech.player.rate = config.speech.rate
        Speech.player.volume = Float(config.speech.volume) / 100
        Speech.player.eq = config.speech.eq
        config.save()
    }
}
