// SPDX-License-Identifier: GPL-3.0-or-later
// SpeechPlayer — the reader's own speech path.
//
// Why not let AVSpeechSynthesizer play: measured 30 Sep 2026, synthesis through
// write() runs far faster than real time (100 short utterances rendered in
// 1.2 s; Eloquence to first buffer in 2–4 ms warm), and stopSpeaking() neither
// reports a cancel nor stops already-rendered buffers arriving. So the
// synthesizer is used only as a renderer. Its PCM is converted to the output
// device's rate and scheduled on one AVAudioPlayerNode with a small hardware
// buffer. Cancellation stops the node (after a short fade for Siri), and a
// generation counter drops any buffers still arriving for the cancelled text.
// Earcons will be mixed on the same engine.
//
// All state lives on one serial queue. write() delivers its buffers on an
// arbitrary thread; they are hopped onto the queue before anything is touched.
import Foundation
import TurnOverObjC
@preconcurrency import AVFoundation   // AVAudioPCMBuffer and AVSpeechUtterance cross to the speech queue, never back
import AudioToolbox
import os

/// A preference, not an installed voice identifier. Keep its tuning and silence
/// detection separate from the system voice used to specify the language.
package enum AssistiveVoice {
    package static let id = "assistive:en-US"

    package static func language(_ identifier: String) -> String? {
        if identifier == id { return "en-US" }
        guard identifier.hasPrefix("siri:") else { return nil }
        let parts = identifier.split(separator: ":")
        guard parts.count == 3, parts[2].hasPrefix("com.apple.siri.natural.") else { return nil }
        // Read & Speak shares one selection across all accents of a language.
        return parts[1].hasPrefix("en-") ? "en-US" : String(parts[1])
    }

    static func isAssistive(_ identifier: String) -> Bool { language(identifier) != nil }

    /// Regional IDs still route speech to the correct language. The voice list and rotor use one ID.
    package static func selectionID(_ identifier: String) -> String {
        isAssistive(identifier) ? id : identifier
    }

    /// Siri reads an isolated I as Roman numeral one. A comma gives the letter
    /// pronunciation without changing the text sent to history or braille.
    package static func renderText(_ text: String, voice: String) -> String {
        text == "I" && language(voice) == "en-US" ? "I," : text
    }

    package static func resolve(_ identifier: String) -> AVSpeechSynthesisVoice? {
        if let code = language(identifier) { return AVSpeechSynthesisVoice(language: code) }
        return AVSpeechSynthesisVoice(identifier: identifier)
    }

    /// UK Siri Voice 1 through the assistive setting matched Alex at 2.56×
    /// (both -19.1 LUFS over 13 prompts and sentences at rate 0.7).
    /// Limit the correction to that measured source format. The ordinary US
    /// fallback rendered at 22.05 kHz and was already louder than Daniel.
    /// Use the source rate before device conversion, never the output device's rate.
    package static func levelCorrection(voice: String, sourceRate: Double) -> Float {
        sourceRate == 48_000 && language(voice) == "en-US" ? 2.56 : 1
    }

    package static func configure(_ utterance: AVSpeechUtterance, requested: String?, primary: String) -> String {
        let override = requested.flatMap(resolve)
        let selected = override == nil ? primary : (requested ?? primary)
        utterance.voice = override ?? resolve(primary) ?? AVSpeechSynthesisVoice(language: nil) ?? AVSpeechSynthesisVoice(language: "en-GB")
        // A language override must keep its own voice even when the primary follows VoiceOver.
        let assistive = language(selected).map { code in
            utterance.voice?.language.split(separator: "-").first == code.split(separator: "-").first
        } ?? false
        utterance.prefersAssistiveTechnologySettings = assistive
        let wanted = requested ?? primary
        if wanted.hasPrefix("external:") { return wanted }
        return assistive ? selected : (utterance.voice?.identifier ?? "")
    }
}

public struct SpeechTiming: Sendable {
    /// mach_absolute_time when speak() was called (or the caller's earlier stamp,
    /// e.g. the key event's, so the whole path can be measured).
    public var requestedAt: UInt64
    /// mach_absolute_time when the first non-empty buffer was scheduled.
    public var firstBufferAt: UInt64?
    public var text: String
    /// The voice that made the sound ("external:…" for Kokoro), so the main voice is only counted when it spoke.
    public var voice: String = ""

    public var requestToFirstBufferMs: Double? {
        guard let f = firstBufferAt else { return nil }
        return Double(f &- requestedAt) * SpeechPlayer.machToNs / 1_000_000
    }
}

/// Playback state is the speech queue's (`queue`): playback calls and framework callbacks hop onto it. Swift 6
/// cannot express that queue ownership, so the class says so here (10 Oct 2026). Shared settings, the current-player
/// snapshot and recovery claims/callbacks use their explicit locks instead of the playback queue.
public final class SpeechPlayer: @unchecked Sendable {
    /// The watchdog cannot ask main for the current player: main may be stuck too. The slot is locked for setup,
    /// replacement and off-main recovery checks; retiring a replaced watch never calls the old audio queue (#155).
    private static let currentSlot = OSAllocatedUnfairLock<SpeechPlayer?>(initialState: nil)
    public static var current: SpeechPlayer? {
        get { currentSlot.withLock { $0 } }
        set {
            let previous = currentSlot.withLock { current -> SpeechPlayer? in
                let previous = current
                current = newValue
                return previous
            }
            if previous !== newValue { previous?.queueWatch.retire() }
        }
    }
    public static let machToNs: Double = {
        var info = mach_timebase_info(numer: 0, denom: 0)
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    public enum Error: Swift.Error { case noOutputFormat, bufferSize(OSStatus) }

    private lazy var engine = AVAudioEngine()
    private lazy var player = AVAudioPlayerNode()
    private lazy var toneNode = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "turnover.speech", qos: .userInteractive)
    private lazy var synth = AVSpeechSynthesizer()   // the speech queue's; replaced when it stops giving sound (freshSynth)
    /// Every call into a synthesizer runs on that synthesizer's own queue, never on the speech queue: its write and its
    /// stop could both stick for good (19 Oct 2026, say all and arrows: "synthesizer stop", then "synthesizer write"),
    /// and the speech queue, then the main thread, stuck with them. A stuck synthesizer and its queue are left behind.
    private var synthQueue = DispatchQueue(label: "turnover.synth")
    private let finishWatch = FinishWatch()
    private lazy var format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private let outputInfo = Guarded<(sampleRate: Double, latency: Double)?>(nil)
    private var outputPrepared = false
    private var retryOutputAfter: TimeInterval = 0
    // Cancellation can arrive while the playback queue is inside the first CoreAudio call.
    private let coldSpeech = OSAllocatedUnfairLock<[String?: Flag]>(initialState: [:])
    private let outputStartupForTesting: (@Sendable () throws -> Void)?
    private var converters: [String: AVAudioConverter] = [:]
    private var generation: UInt64 = 0

    // Set on the main thread, read on the speech queue as each utterance is made: kept behind a lock (a voice name
    // is a heap string; a torn read could crash, E6 audit, 4 Oct 2026).
    private let settingsLock = NSLock()
    private var _voiceIdentifier: String
    private var _rate: Float
    public var voiceIdentifier: String {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _voiceIdentifier }
        set { settingsLock.lock(); _voiceIdentifier = newValue; settingsLock.unlock() }
    }
    public var rate: Float {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _rate }
        set { settingsLock.lock(); _rate = newValue; settingsLock.unlock() }
    }
    /// The voice's pitch, as a multiplier (1 is the voice's own; 0.5 to 2). A capital's raise multiplies it.
    private var _pitch: Float = 1
    public var pitch: Float {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _pitch }
        set { settingsLock.lock(); _pitch = max(0.5, min(2, newValue)); settingsLock.unlock() }
    }
    /// Speech volume, 0.1 to 2, relative to each voice’s reference level. The
    /// engine's mixer sends mono to both sides at full level (measured offline, 15 Oct 2026: a 0.5 sine comes out
    /// at 0.5 on each side), so the √2 make-up added on 5 Oct made every voice 3 dB louder than VoiceOver and
    /// pushed Alex into the soft knee (15 Oct: Alex quite a bit louder on TurnOver). Samples are held
    /// within ±1 for settings above 1.
    private var _volume: Float = 1
    public var volume: Float {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _volume }
        set { settingsLock.lock(); _volume = max(0.1, min(2, newValue)); settingsLock.unlock() }
    }
    /// Bass, middle and treble in decibels, -12 to 12, for every voice (SpeechEQ); each utterance takes them as it starts.
    private var _eq: [Float] = [0, 0, 0]
    public var eq: [Float] {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _eq }
        set { settingsLock.lock(); _eq = newValue.map { max(-12, min(12, $0)) }; settingsLock.unlock() }
    }
    private func applyVolume(_ b: AVAudioPCMBuffer, correction: Float = 1) {
        let gain = volume * correction
        guard abs(gain - 1) > 0.01, let data = b.floatChannelData else { return }
        for ch in 0..<Int(b.format.channelCount) {
            let p = data[ch]
            for i in 0..<Int(b.frameLength) {
                // A soft knee above 0.9 instead of a hard clip: Alex and Reed peak at about 0.75, so settings above
                // 120% round the peaks off rather than crackle.
                let y = p[i] * gain, a = abs(y)
                p[i] = a <= 0.9 ? y : (y < 0 ? -1 : 1) * (0.9 + 0.1 * tanhf((a - 0.9) / 0.1))
            }
        }
    }
    /// Called on the speech queue when an utterance's first audio is scheduled.
    public var onFirstAudio: ((SpeechTiming) -> Void)?
    /// The voice gave no sound for two utterances running (a voice that can't render to TurnOver's audio: a tester
    /// chose one and TurnOver went silent, with no way back to the menu, 7 Oct 2026). Called on the speech queue with
    /// the voice's identifier; the owner picks a voice that works.
    public var onVoiceSilent: ((String) -> Void)?
    private var silentRuns = 0
    /// Called on the speech queue until the owner claims or invalidates this failure. The owner checks its current
    /// player, reader choice and wake grace on main before handing back. This does not measure physical audibility.
    private var _onOutputUnavailable: (@Sendable (SpeechPlayer, SpeechOutputFailure) -> Void)?
    public var onOutputUnavailable: (@Sendable (SpeechPlayer, SpeechOutputFailure) -> Void)? {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _onOutputUnavailable }
        set { settingsLock.lock(); _onOutputUnavailable = newValue; settingsLock.unlock() }
    }
    private let outputHealth = SpeechOutputHealth()

    /// Off and beeps are deliberate silence. Invalidated immediately, so a delivery already queued on main is stale.
    public func monitorRequiredOutput(_ required: Bool) { outputHealth.setEnabled(required) }

    /// Hardware buffer size in frames, as requested; see `outputLatencySeconds`.
    public let bufferFrames: UInt32
    /// Local output sample rate in Hz, or zero before a deferred output has started.
    public var sampleRate: Double { outputInfo.value?.sampleRate ?? 0 }
    /// The device's reported presentation latency plus one hardware buffer: the
    /// time between a buffer being scheduled and its first sample leaving. Zero while deferred.
    public var outputLatencySeconds: Double { outputInfo.value?.latency ?? 0 }

    /// 14 Nov 2026: exercise clients' connection to the real locked busy count without starting audio,
    /// changing the device buffer size or registering watches. Seed the queue-owned state before this
    /// instance is shared; tests only read isBusy and replace the instance to model completion.
    package init(pendingSpeechForTesting: Bool) {
        _voiceIdentifier = ""
        _rate = 0.55
        bufferFrames = 128
        outputStartupForTesting = nil
        if pendingSpeechForTesting { pending.append(UtteranceState(completion: nil)) }
        noteBusy()
    }

    public convenience init(voice: String, rate: Float = 0.55, bufferFrames: UInt32 = 128, startOnDemand: Bool = false) throws {
        try self.init(voice: voice, rate: rate, bufferFrames: bufferFrames, startOnDemand: startOnDemand, outputStartupForTesting: nil)
    }

    package convenience init(outputStartupForTesting: @escaping @Sendable () throws -> Void) throws {
        try self.init(voice: "", rate: 0.55, bufferFrames: 128, startOnDemand: true, outputStartupForTesting: outputStartupForTesting)
    }

    private init(voice: String, rate: Float, bufferFrames: UInt32, startOnDemand: Bool,
                 outputStartupForTesting: (@Sendable () throws -> Void)?) throws {
        self._voiceIdentifier = voice
        self._rate = rate
        self.bufferFrames = bufferFrames
        self.outputStartupForTesting = outputStartupForTesting
        if !startOnDemand { try prepareOutput() }
        watchQueue()
        watchOutput()
    }

    // For a deferred player, only the playback queue starts the local graph. Construct it
    // before publishing it so a failed attempt can try again without reattaching nodes.
    private func prepareOutput() throws {
        doing("starting local audio")
        try outputStartupForTesting?()
        let engine = AVAudioEngine()
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1) else { throw Error.noOutputFormat }
        let player = AVAudioPlayerNode(), toneNode = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.attach(toneNode)
        engine.connect(toneNode, to: engine.mainMixerNode, format: format)
        if let unit = engine.outputNode.audioUnit {
            var frames = bufferFrames
            let status = AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
            if status != noErr { throw Error.bufferSize(status) }
        }
        try engine.start()
        self.engine = engine
        self.player = player
        self.toneNode = toneNode
        self.format = format
        outputPrepared = true
        play(player)
        play(toneNode)
        engineDevice = currentOutputDevice() ?? 0
        synth.delegate = finishWatch
        finishWatch.finished = { [weak self] u in
            guard let self else { return }
            nonisolated(unsafe) let u = u   // handed to the speech queue; the synthesizer is done with it
            self.queue.async { self.synthFinished(u) }
        }
        watchDefaultOutput()
        // The engine stops itself when the output changes (AirPods or a USB headset connect, a sample-rate change).
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard !self.isRetired else { return }
                self.ensureRunning(reason: "the output changed")
                self.freshSynth(because: "the audio configuration changed")
                self.beginOutputWarmup()
            }
        }
        outputInfo.value = (format.sampleRate, engine.outputNode.presentationLatency + Double(bufferFrames) / format.sampleRate)
    }

    // Queue only. Saving a device or cancelling native speech is never a reason to start local audio.
    private func startOutputIfNeeded(applySavedChoice: Bool = true) -> Bool {
        guard !isRetired else { return false }
        if outputPrepared { return true }
        guard Self.outputClock >= retryOutputAfter else { return false }
        do {
            try prepareOutput()
        } catch {
            retryOutputAfter = Self.outputClock + 1
            onOutputChange?("speech: could not start local audio (\(error))")
            return false
        }
        guard !isRetired else { return false }
        onOutputChange?("speech: local audio started at \(Int(sampleRate)) Hz")
        if applySavedChoice, chosenUID != nil { followOutputChoice() }
        return true
    }

    // MARK: Following the Mac's output device

    /// The engine's output unit is bound to the device that was the default when the engine started, and macOS does
    /// not always post a configuration change when the default moves (headphones became the default and TurnOver
    /// stayed on the speakers; 9 Oct 2026). So the default output is watched through CoreAudio itself, and on
    /// a change the engine is stopped, pointed at the new device, reconnected for its format, and started again.
    private var outputListener: AudioObjectPropertyListenerBlock?
    private static let defaultOutputAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                                         mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static let devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                                   mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var devicesListener: AudioObjectPropertyListenerBlock?
    /// A device chosen for speech (VoiceOver Utility's Sound, NVDA's output device), by CoreAudio UID; nil follows
    /// the Mac's default output. A chosen device that is not present falls back to the default until it appears.
    public var outputDeviceUID: String? {
        get { chosenUID }
        set {
            _ = recordOutputChoice(newValue)
            queue.async { [self] in followOutputChoice() }
        }
    }
    private var _outputDeviceUID: String?
    private var outputChoiceRevision: UInt64 = 0
    private var chosenUID: String? { settingsLock.lock(); defer { settingsLock.unlock() }; return _outputDeviceUID }

    private func recordOutputChoice(_ uid: String?) -> UInt64 {
        settingsLock.lock(); defer { settingsLock.unlock() }
        _outputDeviceUID = uid.flatMap { $0.isEmpty ? nil : $0 }
        outputChoiceRevision &+= 1
        return outputChoiceRevision
    }

    /// An explicit selection from Settings. Reports only the route the running engine confirmed.
    public func selectOutputDevice(_ uid: String?, previousUID: String?, completion: @escaping @Sendable (String?) -> Void) {
        let revision = recordOutputChoice(uid)
        queue.async { [self] in
            settingsLock.lock()
            let current = outputChoiceRevision == revision
            settingsLock.unlock()
            guard current, !isRetired else { return }
            let wasCold = !outputPrepared
            let confirmed = startOutputIfNeeded(applySavedChoice: false)
                ? followOutputChoice(uid: uid, requireChosenDevice: true) : nil
            settingsLock.lock()
            let stillCurrent = outputChoiceRevision == revision
            if stillCurrent, confirmed == nil { _outputDeviceUID = previousUID }
            settingsLock.unlock()
            guard stillCurrent else { return }
            if wasCold, confirmed == nil, previousUID != nil { followOutputChoice() }
            completion(confirmed)
        }
    }

    private var engineDevice: AudioDeviceID = 0

    /// A description of the last output the running engine confirmed.
    public var outputDescription: String {
        let answer = Guarded<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            defer { done.signal() }
            guard !isRetired, engineDevice != 0 else { return }
            doing("output description")
            answer.value = outputName(engineDevice, isDefault: chosenUID.flatMap(Self.device(withUID:)) != engineDevice)
        }
        guard done.wait(timeout: .now() + 0.3) == .success else {
            return "the current output (the audio system is slow to answer)"
        }
        return answer.value ?? "the current output"
    }

    /// A line for the reader's log each time the engine moves to another device (which, and why).
    public var onOutputChange: (@Sendable (String) -> Void)?

    /// One output device the Mac has, for a settings list.
    public struct OutputDevice: Sendable, Equatable { public let uid: String; public let name: String }

    /// Every real device with an output stream, in CoreAudio's order. Virtual devices (Microsoft Teams Audio,
    /// BlackHole, Loopback) are left out: Teams' driver hung CoreAudio's call for ever while Teams was not
    /// running, and the stuck thread stopped every sound in the process, the synthesizer included (10 Oct 2026).
    public static func outputDevices() -> [OutputDevice] { outputDeviceIDs().map { OutputDevice(uid: $0.uid, name: $0.name) } }

    /// The device list is read on a queue of its own and kept: a driver that hangs (Teams', 10 Oct 2026) then hangs
    /// only that queue, never the speech queue or the main thread (20 Oct 2026). The first ask waits briefly for a
    /// scan; after that the kept list is answered at once and refreshed whenever the Mac's device list changes.
    private static let scanQueue = DispatchQueue(label: "turnover.speech.devices", qos: .utility)
    private static let scanned = Guarded<[(id: AudioDeviceID, uid: String, name: String)]?>(nil)
    private static func outputDeviceIDs() -> [(id: AudioDeviceID, uid: String, name: String)] {
        if let list = scanned.value { return list }
        let done = DispatchSemaphore(value: 0)
        refreshDevices { done.signal() }
        _ = done.wait(timeout: .now() + 0.5)
        return scanned.value ?? []
    }
    static func refreshDevices(then: (@Sendable () -> Void)? = nil) {
        scanQueue.async {
            let list = scanDevices()
            scanned.value = list
            then?()
        }
    }
    private static func scanDevices() -> [(id: AudioDeviceID, uid: String, name: String)] {
        var size = UInt32(0); var address = devicesAddress
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            // Virtual devices first and by the cheapest question, before anything is asked of their driver.
            var transportAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var transport = UInt32(0); var tSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &transportAddress, 0, nil, &tSize, &transport) == noErr, transport == kAudioDeviceTransportTypeVirtual { return nil }
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var n = UInt32(0)
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &n) == noErr, n > 0 else { return nil }
            guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID), let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
            return (id, uid, name)
        }
    }
    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>? = nil; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }
    /// The output device with this UID, if it is present (a scan of the list: TranslateUIDToDevice's qualifier call
    /// answered nothing for a present device, 10 Oct 2026).
    private static func device(withUID uid: String) -> AudioDeviceID? { outputDeviceIDs().first { $0.uid == uid }?.id }

    private func watchDefaultOutput() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.queue.async { self.followOutputChoice() }
            // The kept device list refreshed on its own queue; the choice looked at again once it has (a chosen
            // device that just arrived is then found).
            Self.refreshDevices { [weak self] in self?.queue.async { [weak self] in self?.followOutputChoice() } }
        }
        var defaultAddress = Self.defaultOutputAddress, devicesAddress = Self.devicesAddress
        let r = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue, block)
        if r == noErr { outputListener = block } else { NSLog("speech: could not watch the default output device (%d)", r) }
        // The chosen device arriving (headphones switched on) or leaving: the same check.
        let r2 = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, queue, block)
        if r2 == noErr { devicesListener = block } else { NSLog("speech: could not watch the device list (%d)", r2) }
    }
    private static func defaultOutputDevice() -> AudioDeviceID {
        var dev = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size); var address = defaultOutputAddress
        let r = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &dev)
        return r == noErr ? dev : 0
    }
    private func currentOutputDevice() -> AudioDeviceID? {
        guard let unit = engine.outputNode.audioUnit else { return nil }
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &size)
        return status == noErr && id != 0 ? id : nil
    }

    /// Preserve the previous running route if the desired route cannot be verified.
    package static func applyOutputRoute(_ requested: AudioDeviceID, previous: AudioDeviceID?, attempt: (AudioDeviceID) -> Bool) -> AudioDeviceID? {
        if attempt(requested) { return requested }
        if let previous, previous != requested, attempt(previous) { return previous }
        return nil
    }

    private func startOutput(on device: AudioDeviceID) -> Bool {
        guard let unit = engine.outputNode.audioUnit else { return false }
        if engine.isRunning, currentOutputDevice() == device { return true }
        doing("engine stop for a new output")
        engine.stop()
        if currentOutputDevice() != device {
            var id = device
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr, currentOutputDevice() == device else {
                onOutputChange?("speech: output device \(device) could not be selected (status \(status))")
                return false
            }
        }
        // A Bluetooth device's sample rate may differ from that of the previous output.
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        ensureRunning(reason: "the output device changed")
        return engine.isRunning && currentOutputDevice() == device
    }

    /// A saved choice that is absent uses the Mac's default until the device appears again.
    private func followOutputChoice() {
        _ = followOutputChoice(uid: chosenUID, requireChosenDevice: false)
    }

    private func followOutputChoice(uid uidChoice: String?, requireChosenDevice: Bool) -> String? {
        guard outputPrepared, !isRetired else { return nil }
        doing("reading the output devices")
        let chosen = uidChoice.flatMap(Self.device(withUID:))
        if let uid = uidChoice, chosen == nil {
            if requireChosenDevice { return nil }
            onOutputChange?("speech: the chosen output \(uid) is not present (or virtual); the Mac's default output for now")
        }
        let desired = chosen ?? Self.defaultOutputDevice()
        guard desired != 0 else { return nil }
        let oldRoute = currentOutputDevice()
        if engineDevice != desired || oldRoute != desired || !engine.isRunning {
            let previous = engineDevice == 0 ? oldRoute : engineDevice
            let applied = Self.applyOutputRoute(desired, previous: previous, attempt: startOutput)
            engineDevice = applied ?? 0
            if let applied {
                freshSynth(because: "the output device changed")
                beginOutputWarmup()
                if applied == desired {
                    let name = outputName(desired, isDefault: chosen == nil)
                    let line = "speech: output now \(name)"
                    NSLog("%@", line); onOutputChange?(line)
                    return name
                } else {
                    onOutputChange?("speech: output change failed; restored device \(applied)")
                }
            } else {
                onOutputChange?("speech: output change failed and the previous route did not restart")
            }
            guard applied == desired else { return nil }
        }
        return outputName(desired, isDefault: chosen == nil)
    }

    private func outputName(_ device: AudioDeviceID, isDefault: Bool) -> String {
        let name = Self.stringProperty(device, kAudioObjectPropertyName) ?? "device \(device)"
        return "\(name)\(isDefault ? " (the Mac's default)" : "")"
    }

    /// A new synthesizer in place of the one in use. Switching to AirPods, the Mac's synthesizer spoke once more and
    /// then gave no sound at all, and later held up the speech queue (a tester, ; headphones here too, 19 Oct
    /// 2026: TurnOver's own engine was running; the synthesizer's writes simply never answered). A fresh one is a new
    /// connection to the Mac's speech service. The old one is stopped off this queue, in case that call is what sticks.
    /// Whatever was being said is cut, as a cancel would (not when called from a cancel or the end of an utterance).
    private func freshSynth(because reason: String, cut: Bool = true) {
        guard !isRetired else { return }
        let old = synth, oldQueue = synthQueue
        synth = AVSpeechSynthesizer()
        synth.delegate = finishWatch
        synthQueue = DispatchQueue(label: "turnover.synth")
        idleSynths.removeAll()   // a fresh start: the idle ones may share whatever went wrong
        nonisolated(unsafe) let stale = old
        oldQueue.async { stale.delegate = nil; stale.stopSpeaking(at: .immediate) }
        onOutputChange?("speech: a fresh synthesizer (\(reason))")
        if cut { cancelOnQueue() }
    }

    /// Stopping the synthesizer is done off this queue, on one that's then put aside: its stop call sometimes never
    /// returned (a tester, build 20, 19 Oct 2026: say all, then an arrow; five times in a few hours, each with this
    /// queue and then the main thread stuck, and TurnOver restarted by the watch: "synthesizer stop" was the last call).
    /// A synthesizer that was speaking is swapped for an idle one at once, and stopped elsewhere; it rejoins the idle
    /// ones when its stop returns, and is simply left behind if it never does. Nothing here waits on it.
    private var idleSynths: [(AVSpeechSynthesizer, DispatchQueue)] = []
    private func retireSynth() {
        guard !isRetired else { return }
        guard current != nil || rendering else { return }
        let old = synth, oldQueue = synthQueue
        if let (s, q) = idleSynths.popLast() { synth = s; synthQueue = q }
        else { synth = AVSpeechSynthesizer(); synth.delegate = finishWatch; synthQueue = DispatchQueue(label: "turnover.synth") }
        nonisolated(unsafe) let stopping = old
        oldQueue.async { [weak self] in
            stopping.stopSpeaking(at: .immediate)
            self?.queue.async { [weak self] in
                guard let self, self.idleSynths.count < 2, stopping !== self.synth else { return }
                self.idleSynths.append((stopping, oldQueue))
            }
        }
    }

    /// The synthesizer's own word that an utterance is done. write() also sends an empty buffer between the parts it
    /// renders a long text in (after the first sentence or so, every voice, measured 6 Oct 2026): taken as the end,
    /// the next paragraph's write cut the rest off, and Say All skipped most of each long paragraph ().
    private final class FinishWatch: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        var finished: (@Sendable (AVSpeechUtterance) -> Void)?   // set once, before the first utterance
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finished?(utterance) }
    }
    private var current: (utterance: AVSpeechUtterance, state: UtteranceState, gen: UInt64)?

    private func synthFinished(_ u: AVSpeechUtterance) {
        guard !isRetired else { return }
        guard let c = current, c.utterance === u else { return }
        endRender(c.state, gen: c.gen)
    }

    private func endRender(_ state: UtteranceState, gen: UInt64) {
        guard !isRetired, !state.renderFinished else { return }
        state.renderFinished = true
        if state.hasWords, gen == generation {
            if state.scheduled == 0 {
                silentRuns += 1
                if silentRuns >= 2 { silentRuns = 0; freshSynth(because: "two requests gave no sound", cut: false); onVoiceSilent?(state.voice) }
            } else { silentRuns = 0 }
        }
        if current?.state === state { current = nil }
        finishIfDone(state)
        if gen == generation { renderNext() }
    }

    /// A short tone, mixed with speech rather than queued behind it (NVDA: tones.beep). 5 ms fades.
    /// A small bell: each note struck and left to fade (a quick attack, an exponential decay, a soft octave above for
    /// warmth), the next note starting while the last still rings. One buffer, so the notes never stutter.
    public func playBell(frequencies: [Double], spacingMs: Int, ringMs: Int, volume: Float = 0.12) {
        queue.async { [self] in
            guard !AudioOutput.muted, startOutputIfNeeded() else { return }
            let sr = format.sampleRate
            let spacing = Int(sr * Double(spacingMs) / 1000), ring = Int(sr * Double(ringMs) / 1000)
            let total = spacing * max(0, frequencies.count - 1) + ring
            guard total > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)), let data = buf.floatChannelData?[0] else { return }
            buf.frameLength = AVAudioFrameCount(total)
            for i in 0..<total { data[i] = 0 }
            let attack = Int(sr * 0.004)
            let tau = Double(ring) / 4.5   // decays to about 1% by the end of the ring
            for (n, f) in frequencies.enumerated() {
                let start = n * spacing
                for j in 0..<ring where start + j < total {
                    let t = Double(j) / sr
                    var env = exp(-Double(j) / tau)
                    if j < attack { env *= Double(j) / Double(attack) }
                    let wave = sin(2 * Double.pi * f * t) + 0.25 * sin(4 * Double.pi * f * t) * exp(-Double(j) / (tau / 2))
                    data[start + j] += Float(env * wave / 1.25) * volume
                }
            }
            doing("tone buffer")
            if AudioOutput.muted { return }   // tests are silent (AudioOutput)
            toneNode.scheduleBuffer(buf, completionHandler: nil)
            play(toneNode)
        }
    }

    public func playTone(frequency: Double, durationMs: Int, volume: Float = 0.25) {
        queue.async { [self] in
            guard !AudioOutput.muted, startOutputIfNeeded() else { return }
            let frames = AVAudioFrameCount(format.sampleRate * Double(durationMs) / 1000)
            guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let data = buf.floatChannelData?[0] else { return }
            buf.frameLength = frames
            let fade = min(Int(format.sampleRate * 0.005), Int(frames) / 2)
            for i in 0..<Int(frames) {
                var a = volume
                if i < fade { a *= Float(i) / Float(fade) }
                if i > Int(frames) - fade { a *= Float(Int(frames) - i) / Float(fade) }
                data[i] = a * Float(sin(2 * Double.pi * frequency * Double(i) / format.sampleRate))
            }
            if AudioOutput.muted { return }   // tests are silent (AudioOutput)
            toneNode.scheduleBuffer(buf, completionHandler: nil)
            play(toneNode)
        }
    }

    /// Speak `text`. With `interrupt`, whatever is playing or queued is dropped
    /// first. `requestedAt` lets the caller pass the originating event's time.
    /// `voice`: this utterance only (another language's voice); nil is the current voice.
    public func speak(_ text: String, interrupt: Bool = true, requestedAt: UInt64 = mach_absolute_time(), voice: String? = nil, rate rateOverride: Float? = nil,
                      pitch: Float? = nil, source: String? = nil,
                      onStart: (@Sendable () -> Void)? = nil,
                      completion asked: (@Sendable (_ finished: Bool) -> Void)? = nil) {
        if interrupt { outputHealth.cancel(); cancelColdSpeech() }
        let coldCancellation: Flag? = outputInfo.value == nil ? coldSpeech.withLock { requests in
            if let existing = requests[source] { return existing }
            let flag = Flag()
            requests[source] = flag
            return flag
        } : nil
        let id = unheard.note(UnheardRequest(text: text, voice: voice, rate: rateOverride, pitch: pitch, source: source), interrupt: interrupt)
        let list = unheard
        let completion: @Sendable (Bool) -> Void = { finished in list.done(id); asked?(finished) }
        queue.async { [self] in
            guard !isRetired, coldCancellation?.isSet != true else { completion(false); return }
            let ready = startOutputIfNeeded()
            guard !isRetired, coldCancellation?.isSet != true else { completion(false); return }
            guard ready else {
                _ = outputHealth.request(hasWords: text.contains { $0.isLetter || $0.isNumber }, now: Self.outputClock)
                completion(false)
                return
            }
            let go = { [self] in
                guard coldCancellation?.isSet != true else { completion(false); return }
                if interrupt { cancelOnQueue() }
                // One utterance renders at a time, in order: a second write while the first was rendering played their
                // buffers interleaved (a typed word and its punctuation queued together).
                let job = { [self] in render(text, requestedAt: requestedAt, voice: voice, rate: rateOverride, pitch: pitch, source: source, onStart: onStart, completion: completion) }
                if rendering { waiting.append((job, completion, source)) } else { job() }
            }
            if holdWhileOutputStarts(go, speech: (completion, source, interrupt)) { return }
            go()
        }
    }

    // MARK: Speech asked for while a new output comes up

    /// 27 Nov 2026: Oliver chose AirPods Max from the menu bar. The engine moved to them and spoke the first play at
    /// once, but the next utterance's cancel (player stop, then play) sat in AVAudioPlayerNode.play() for 5001 ms while
    /// the Bluetooth link came up; the watchdog replaced the player after 4 s and the two utterances asked meanwhile
    /// ("Prompt, edit", "Chat mode") were never heard. So after a device change nothing touches the player node until
    /// the new output has rendered (its sample time moves on): what is asked meanwhile is held here, in order, and said
    /// as soon as the device plays. An interrupting request drops held speech as it would cut spoken speech; a cancel
    /// drops it. If the device has not rendered within `warmupLimit`, the held requests go ahead as before.
    private struct OutputWarmup {
        var since: TimeInterval
        var firstSample: Int64?
        var held: [(run: () -> Void, speech: (completion: @Sendable (Bool) -> Void, source: String?)?)] = []
    }
    private var warmup: OutputWarmup?   // the speech queue's
    private static let warmupLimit: TimeInterval = 1.5

    /// The engine has just been started on another device (speech queue): hold speech until it renders.
    private func beginOutputWarmup() {
        guard !isRetired else { return }
        let held = warmup?.held ?? []
        warmup = OutputWarmup(since: Self.outputClock, held: held)
        pollOutputWarmup()
    }
    private func pollOutputWarmup() {
        queue.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self, !self.isRetired, var w = self.warmup else { return }
            self.doing("output warm-up check")
            let t = self.engine.isRunning ? self.engine.outputNode.lastRenderTime : nil
            let sample = (t?.isSampleTimeValid ?? false) ? t?.sampleTime : nil
            let waited = Self.outputClock - w.since
            if let sample, let first = w.firstSample, sample != first {
                self.endOutputWarmup("the new output is playing after \(Int(waited * 1000)) ms")
            } else if waited >= Self.warmupLimit {
                self.endOutputWarmup("the new output had not played after \(Int(waited * 1000)) ms; going ahead")
            } else {
                if w.firstSample == nil { w.firstSample = sample }
                self.warmup = w
                self.pollOutputWarmup()
            }
        }
    }
    private func endOutputWarmup(_ why: String) {
        guard let w = warmup else { return }
        warmup = nil
        if !w.held.isEmpty { onOutputChange?("speech: \(why); \(w.held.count) held request(s) now said") }
        for item in w.held {
            if isRetired { item.speech?.completion(false) } else { item.run() }
        }
    }
    /// True when `run` was held for the new output (speech queue). `speech` marks a speech request, which a later
    /// interruption or cancel may drop; nil marks a pause or resume, kept in its place.
    private func holdWhileOutputStarts(_ run: @escaping () -> Void, speech: (completion: @Sendable (Bool) -> Void, source: String?, interrupt: Bool)?) -> Bool {
        guard warmup != nil else { return false }
        if let s = speech, s.interrupt { _ = dropHeldSpeech(source: nil) }
        warmup?.held.append((run, speech.map { ($0.completion, $0.source) }))
        return true
    }
    /// Completes dropped speech with false and clears held controls for a full cancel.
    private func dropHeldSpeech(source: String?, includingControls: Bool = false) -> Bool {
        guard var w = warmup else { return false }
        var dropped: [@Sendable (Bool) -> Void] = []
        w.held.removeAll { item in
            guard let s = item.speech else { return includingControls }
            guard source == nil || s.source == source else { return false }
            dropped.append(s.completion); return true
        }
        warmup = w
        for c in dropped { c(false) }
        return true
    }

    /// What was asked to be said and has not finished or been cut, for a player put in this one's place after a stall:
    /// without it, the words asked while the old queue was stuck were lost (27 Nov 2026, above). Locked: speak() is
    /// called from main and the list is read by the watchdog's thread.
    package struct UnheardRequest: Sendable {
        package let text: String, voice: String?, rate: Float?, pitch: Float?, source: String?
    }
    package final class UnheardList: Sendable {
        private let state = OSAllocatedUnfairLock<(next: UInt64, items: [(id: UInt64, request: UnheardRequest)])>(initialState: (0, []))
        func note(_ r: UnheardRequest, interrupt: Bool) -> UInt64 {
            state.withLock { s in
                if interrupt { s.items.removeAll() }
                s.next &+= 1
                s.items.append((s.next, r))
                if s.items.count > 8 { s.items.removeFirst(s.items.count - 8) }
                return s.next
            }
        }
        func done(_ id: UInt64) { state.withLock { $0.items.removeAll { $0.id == id } } }
        func clear(source: String? = nil) { state.withLock { $0.items.removeAll { source == nil || $0.request.source == source } } }
        var hasRequests: Bool { state.withLock { !$0.items.isEmpty } }
        package var requests: [UnheardRequest] { state.withLock { $0.items.map(\.request) } }
    }
    package let unheard = UnheardList()

    /// Says, on this player, what `old` was asked to say and never finished (the watchdog, after putting this player
    /// in place of a stuck one). Completions stay with the old player, which reports them cut when it shuts down.
    public func carryUnheard(from old: SpeechPlayer) {
        let carried = old.unheard.requests
        old.unheard.clear()
        guard !carried.isEmpty else { return }
        onOutputChange?("speech: \(carried.count) request(s) the stuck player never said, said by the fresh one")
        for (n, r) in carried.enumerated() {
            speak(r.text, interrupt: n == 0, voice: r.voice, rate: r.rate, pitch: r.pitch, source: r.source)
        }
    }

    private var rendering = false
    private var waiting: [(job: () -> Void, completion: (@Sendable (Bool) -> Void)?, source: String?)] = []

    /// A voice from outside the Mac's speech (Kokoro, on the maintainer's Mac, 12 Oct 2026): a voice identifier starting
    /// "external:" is rendered by this, which delivers its audio buffers and then nil, and returns a way to cancel; nil
    /// when it can't take the utterance now. Anything that fails, or gives nothing within a second, is said with the
    /// Mac's own voice instead, so speech never stops.
    /// `rate` is the speech rate the utterance would have in a Mac voice (0.1 to 1), which the external voice follows.
    public typealias ExternalRenderer = (_ text: String, _ voice: String, _ rate: Float, _ deliver: @escaping @Sendable (AVAudioPCMBuffer?) -> Void) -> (@Sendable () -> Void)?
    public var externalRenderer: ExternalRenderer?
    /// The external voice gave nothing in time and the Mac voice said it instead (on the speech queue).
    public var onExternalFallback: (@Sendable () -> Void)?
    /// The Mac voice used when the external voice can't speak.
    public var fallbackVoiceIdentifier = ""

    /// Start the next utterance waiting to render (queue).
    private func renderNext() {
        rendering = false
        guard !isRetired, !waiting.isEmpty else { return }
        waiting.removeFirst().job()
    }

    private func render(_ text: String, requestedAt: UInt64, voice: String?, rate rateOverride: Float? = nil, pitch: Float? = nil, source: String? = nil, onStart: (@Sendable () -> Void)?, completion: (@Sendable (Bool) -> Void)?) {
        guard !isRetired else { completion?(false); return }   // never starts a write
        do {
            let state = UtteranceState(completion: completion)
            state.source = source
            state.hasWords = text.contains { $0.isLetter || $0.isNumber }
            state.outputIncident = outputHealth.request(hasWords: state.hasWords, now: Self.outputClock)
            ensureRunning(reason: "before a render")   // an utterance with no cancel before it waited on a stopped engine (the code review, 17 Oct 2026)
            rendering = true
            // Only a cancel moves the generation on. Moving it for every utterance dropped the buffers of one still
            // rendering when the next was queued: "there," was heard as "comma" alone.
            let gen = generation
            var made = SpeechTiming(requestedAt: requestedAt, firstBufferAt: nil, text: text)
            let primary = voiceIdentifier, wanted = voice ?? primary
            made.voice = wanted
            let timing = TimingBox(made)   // the speech queue's
            state.startedAt = Date()
            pending.append(state); noteBusy()
            let utterance = AVSpeechUtterance(string: AssistiveVoice.renderText(text, voice: wanted))
            state.voice = AssistiveVoice.configure(utterance, requested: voice, primary: primary)
            // A voice that never answers would hold every utterance behind it: after 3 s with nothing, it is done. Not
            // an external voice: it has its own wait, then the Mac voice says it (this ended it first, unsaid).
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.isRetired, state.buffers == 0, !state.renderFinished, !wanted.hasPrefix("external:") else { return }
                self.endRender(state, gen: gen)
            }
            utterance.rate = rateOverride ?? rate
            let base = self.pitch
            if let pitch { utterance.pitchMultiplier = max(0.5, min(2, pitch * base)) }   // a capital letter, raised (NVDA)
            else if abs(base - 1) > 0.001 { utterance.pitchMultiplier = base }
            current = (utterance, state, gen)
            // An external voice (Kokoro): its buffers go through the same path; if it can't, or is silent for a second,
            // the Mac's voice says it.
            if wanted.hasPrefix("external:"), let external = externalRenderer {
                let fallback: @Sendable () -> Void = { [weak self] in
                    guard let self else { return }
                    self.queue.async {
                        guard !self.isRetired, gen == self.generation, state.buffers == 0, !state.renderFinished else { return }
                        self.onExternalFallback?()
                        state.renderFinished = true
                        self.pending.removeAll { $0 === state }; self.noteBusy()
                        self.rendering = false
                        let mac = self.fallbackVoiceIdentifier.isEmpty ? nil : self.fallbackVoiceIdentifier
                        self.render(text, requestedAt: requestedAt, voice: mac ?? AVSpeechSynthesisVoice(language: nil)?.identifier ?? "com.apple.voice.compact.en-GB.Daniel", rate: rateOverride, pitch: pitch, source: source, onStart: onStart, completion: completion)
                    }
                }
                doing("external voice render")
                let cancel = external(text, String(wanted.dropFirst("external:".count)), rateOverride ?? rate) { [weak self] pcm in
                    guard let self else { return }
                    guard !self.isRetired else { return }
                    guard let pcm else { self.queue.async { guard !self.isRetired else { return }; if state.buffers == 0 { fallback() } else { self.endRender(state, gen: gen) } }; return }
                    self.deliver(pcm, state: state, gen: gen, timing: timing, onStart: onStart)
                }
                guard let cancel else { fallback(); return }
                externalCancel = cancel
                // A second to start when nothing else is playing; while reading goes on ahead of it, longer, so a long
                // paragraph isn't said in the Mac's voice in the middle of the natural one (18 Oct 2026).
                let ahead = pending.contains { $0 !== state && !$0.done && $0.scheduled > $0.played }
                queue.asyncAfter(deadline: .now() + (ahead ? 8.0 : 1.0)) { [weak self] in
                    guard let self, !self.isRetired, state.buffers == 0, !state.renderFinished else { return }
                    cancel(); fallback()   // the external voice's own cancel, then the Mac voice
                }
                return
            }
            let started = Flag(), onQueue = synthQueue
            nonisolated(unsafe) let writer = synth
            nonisolated(unsafe) let toWrite = utterance
            queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.isRetired, !started.isSet, gen == self.generation, self.synth === writer else { return }
                self.onOutputChange?("speech: a synthesizer didn't start writing in 1.5 s; left behind")
                self.freshSynth(because: "a write didn't start", cut: false)
                self.endRender(state, gen: gen)
            }
            onQueue.async { [weak self] in started.set(); if self?.isRetired == true { return }   // a write queued before retiring is not started
                self?.audioCalls.withLock { $0 += 1 }; writer.write(toWrite) { [weak self] buffer in
                guard let self, !self.isRetired, let pcm = buffer as? AVAudioPCMBuffer else { return }   // retired: the buffer is dropped
                self.queue.async {
                    guard !self.isRetired, gen == self.generation else { return }
                    state.buffers += 1
                    if pcm.frameLength == 0 {
                        // An empty buffer ends a part, not always the utterance: the delegate says when it is done.
                        // Should a voice never say, nothing more arriving within 2 s ends it.
                        let seen = state.buffers
                        self.queue.asyncAfter(deadline: .now() + 2) {
                            guard !self.isRetired, state.buffers == seen else { return }
                            self.endRender(state, gen: gen)
                        }
                        return
                    }
                    guard let out = self.convert(pcm), out.frameLength > 0 else { return }
                    self.finishFade()
                    self.applyVolume(out, correction: AssistiveVoice.levelCorrection(voice: state.voice, sourceRate: pcm.format.sampleRate))
                    self.outputHealth.scheduledFrames(for: state.outputIncident, sampleTime: self.outputSampleTime())
                    if timing.value.firstBufferAt == nil {
                        timing.value.firstBufferAt = mach_absolute_time()
                        self.onFirstAudio?(timing.value)
                    }
                    state.scheduled += 1
                    state.frames += AVAudioFramePosition(out.frameLength)
                    if state.scheduled == 1, let onStart {
                        // The utterance's first buffer: report when it is rendered (about to leave), so
                        // Say All can move the caret to the chunk as it starts, NVDA's lineReached.
                        let length = AVAudioFramePosition(out.frameLength)
                        self.player.scheduleBuffer(out, completionCallbackType: .dataRendered) { _ in
                            self.noteStart(state, length: length)
                            onStart()
                            self.queue.async {
                                self.outputHealth.playbackProgress(for: state.outputIncident)
                                state.played += 1
                                self.finishIfDone(state)
                            }
                        }
                    } else {
                        self.player.scheduleBuffer(out, completionCallbackType: .dataPlayedBack) { _ in
                            self.queue.async {
                                self.outputHealth.playbackProgress(for: state.outputIncident)
                                state.played += 1
                                self.finishIfDone(state)
                            }
                        }
                    }
                }
            } }
        }
    }

    private var externalCancel: (@Sendable () -> Void)?

    /// An external voice's buffer, on its way through the same steps as the Mac voice's: converted, volume, scheduled.
    private func deliver(_ pcm: AVAudioPCMBuffer, state: UtteranceState, gen: UInt64, timing: TimingBox, onStart: (@Sendable () -> Void)?) {
        queue.async {
            guard !self.isRetired, gen == self.generation, !state.renderFinished || state.buffers > 0 else { return }
            state.buffers += 1
            guard pcm.frameLength > 0, let out = self.convert(pcm), out.frameLength > 0 else { return }
            if state.eq == nil { state.eq = SpeechEQ(self.eq, sampleRate: out.format.sampleRate) }
            state.eq?.run(out)
            self.finishFade()
            self.applyVolume(out)
            self.outputHealth.scheduledFrames(for: state.outputIncident, sampleTime: self.outputSampleTime())
            if timing.value.firstBufferAt == nil {
                timing.value.firstBufferAt = mach_absolute_time()
                self.onFirstAudio?(timing.value)
            }
            state.scheduled += 1
            state.frames += AVAudioFramePosition(out.frameLength)
            let first = state.scheduled == 1 && onStart != nil
            let length = AVAudioFramePosition(out.frameLength)
            self.doing("schedule a buffer")
            self.player.scheduleBuffer(out, completionCallbackType: first ? .dataRendered : .dataPlayedBack) { _ in
                if first { self.noteStart(state, length: length); onStart?() }
                self.queue.async {
                    self.outputHealth.playbackProgress(for: state.outputIncident)
                    state.played += 1
                    self.finishIfDone(state)
                }
            }
        }
    }

    /// The player's sample time as an utterance's first buffer finished rendering: where that utterance began.
    /// Called from the player's own completion callback: it must not touch the player there. AVAudioPlayerNode.stop()
    /// waits for its callbacks to finish while holding the node, and this callback asked the node for its time:
    /// each waited for the other for ever (19 Oct 2026: the stress test of say all and arrows, "player stop" the
    /// speech queue's last call; a tester's five restarts on build 20). The player is asked on the speech queue.
    private func noteStart(_ state: UtteranceState, length: AVAudioFramePosition) {
        queue.async { [self] in
            guard !isRetired else { return }
            doing("render time (start)")
            guard let t = player.lastRenderTime, let p = player.playerTime(forNodeTime: t) else { return }
            state.startSample = max(0, p.sampleTime - length)
        }
    }

    /// How far through the utterance now playing the reading is, 0 to 1 (nil if nothing is): asked before a cancel,
    /// so say all can leave the caret on the word it stopped at.
    public func progressOfCurrent() -> Double? {
        // Asked on the main thread: never waits more than a fifth of a second for this queue (it waited for ever behind
        // a synthesizer that didn't stop, and took the main thread with it: 19 Oct 2026).
        final class Answer: @unchecked Sendable { var value: Double? }
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        queue.async { [self] in answer.value = progressOnQueue(); done.signal() }
        return done.wait(timeout: .now() + 0.2) == .success ? answer.value : nil
    }
    private func progressOnQueue() -> Double? {
        guard outputPrepared, !isRetired else { return nil }
        do {
            doing("render time (progress)")
            guard let t = player.lastRenderTime, let p = player.playerTime(forNodeTime: t) else { return nil }
            let now = p.sampleTime
            let playing = pending.filter { !$0.done && $0.startSample != nil && $0.frames > 0 }
                .last { now >= ($0.startSample ?? 0) }
            guard let u = playing, let start = u.startSample else { return nil }
            return min(1, max(0, Double(now - start) / Double(u.frames)))
        }
    }

    private final class UtteranceState: @unchecked Sendable {   // the speech queue's
        var startedAt: Date?
        var scheduled = 0
        var played = 0
        var buffers = 0
        var renderFinished = false
        var done = false
        var voice = ""
        var hasWords = false
        var source: String?
        var outputIncident: SpeechOutputIncident?
        /// The EQ as the utterance's first buffer came, its filters carried from buffer to buffer.
        var eq: SpeechEQ?
        /// For where the reading has got to (say all stopping on a word): the frames scheduled, and the player's
        /// sample time as the first of them started.
        var frames: AVAudioFramePosition = 0
        var startSample: AVAudioFramePosition?
        let completion: (@Sendable (Bool) -> Void)?
        init(completion: (@Sendable (Bool) -> Void)?) { self.completion = completion }
    }
    private var pending: [UtteranceState] = []

    private func finishIfDone(_ state: UtteranceState) {
        guard !isRetired, !state.done, state.renderFinished, state.played >= state.scheduled else { return }
        state.done = true
        pending.removeAll { $0 === state }; noteBusy()
        state.completion?(true)
    }

    /// Pause where it is, and carry on from there (VoiceOver's Control; 6 Oct 2026). A cancel ends the pause.
    public var isPaused: Bool { busyLock.lock(); defer { busyLock.unlock() }; return paused }
    private var paused = false
    public func pause() {
        outputHealth.setPaused(true)
        queue.async { [self] in
            guard outputPrepared, !isRetired else { return }
            let go = { [self] in finishFade(); outputHealth.setPaused(true); player.pause(); busyLock.lock(); paused = true; busyLock.unlock() }
            if holdWhileOutputStarts(go, speech: nil) { return }
            go()
        }
    }
    public func resume() {
        queue.async { [self] in
            guard outputPrepared, !isRetired else { return }
            let go = { [self] in
                outputHealth.setPaused(false)
                for state in pending where !state.done {
                    state.outputIncident = outputHealth.request(hasWords: state.hasWords, now: Self.outputClock)
                    if state.frames > 0 { outputHealth.scheduledFrames(for: state.outputIncident, sampleTime: outputSampleTime()) }
                }
                ensureRunning(reason: "resuming"); play(player); busyLock.lock(); paused = false; busyLock.unlock()
            }
            if holdWhileOutputStarts(go, speech: nil) { return }
            go()
        }
    }

    private func cancelColdSpeech() {
        coldSpeech.withLock { requests in
            requests.values.forEach { $0.set() }
            requests.removeAll()
        }
    }

    /// Cancel immediately. The mixer can fade the last few milliseconds of Siri.
    public func cancel() {
        cancelColdSpeech()
        outputHealth.cancel()
        unheard.clear()
        queue.async { [self] in
            if !isRetired, dropHeldSpeech(source: nil, includingControls: true) {
                outputHealth.setPaused(false)
                if isPaused || !pending.isEmpty || rendering {
                    warmup?.held.append(({ [self] in cancelOnQueue() }, nil))
                }
                return
            }
            cancelOnQueue()
        }
    }

    /// Stop only what `source` said (the pointer's reading), leaving other speech (a notification, typing echo)
    /// alone. Waiting utterances from the source are dropped. What is already rendering or playing can only be
    /// stopped by stopping the player, which drops everything: so it is stopped only when all of it is the source's,
    /// and the other sources' waiting utterances are queued again. If another source's utterance is already playing
    /// or rendering, the source's current utterance finishes (a limitation).
    public func cancel(source: String) {
        coldSpeech.withLock { $0.removeValue(forKey: source)?.set() }
        unheard.clear(source: source)
        queue.async { [self] in
            guard !isRetired else { return }   // the shut-down block has completed everything
            if dropHeldSpeech(source: source) { return }   // nothing plays while a new output comes up: only held speech
            let dropped = waiting.filter { $0.source == source }
            waiting = SpeechSourceFilter.keeping(waiting, notFrom: source) { $0.source }
            for d in dropped { d.completion?(false) }
            let playing = pending.filter { !$0.done }
            let others = playing.contains { $0.source != source }
            guard !others, playing.contains(where: { $0.source == source }) || (current?.state.source == source) else { return }
            // Taken out before the stop, which tells every waiting utterance it was cut off: these are not cut off,
            // they are said next, so their completion must be called once, as finished.
            let kept = waiting
            waiting.removeAll()
            cancelOnQueue()
            waiting = kept
            renderNext()
        }
    }

    /// How long the last cancel took (stopping the synthesizer mid-render can be slow): read for the timing log.
    public private(set) var lastCancelMs: Double = 0

    private var configObserver: NSObjectProtocol?

    /// A node set playing, only while the engine runs: AVAudioPlayerNode.play() on a stopped engine raises an
    /// Objective-C exception Swift can't catch, and TurnOver ended. It did, the Mac locking and sleeping on 18 Oct
    /// 2026: the engine stopped with the audio device, a cancel played the node, and TurnOver was gone until restarted by hand. The next
    /// speech starts the engine again (ensureRunning) and plays it then.
    /// The check alone wasn't enough: the engine said it was running and the device went a moment later (the lid closed,
    /// 19 Oct 2026, the same crash): the play is also run inside TOCatch, which catches the exception.
    private func play(_ node: AVAudioPlayerNode) {
        guard !isRetired else { return }
        audioCalls.withLock { $0 += 1 }
        if AudioOutput.muted { return }   // tests are silent (AudioOutput): nothing is rendered to the speakers
        guard engine.isRunning, node.engine != nil else { NSLog("speech: not playing a node while the audio engine is stopped"); return }
        guard !node.isPlaying else { return }
        var reason: NSString?
        doing("node play")
        let started = Self.outputClock
        if !TOCatch({ node.play() }, &reason) { NSLog("speech: the audio device went as a node was played (%@); the next speech starts it again", (reason ?? "") as String) }
        // The play that held the speech queue for 13 s after the sound moved to AirPods Max (14 Nov 2026, cause not
        // known): how long a slow one took, and on which output, so the next one shows where the time goes.
        let ms = Int((Self.outputClock - started) * 1000)
        if ms >= 200 {
            let name = Self.stringProperty(engineDevice, kAudioObjectPropertyName) ?? "device \(engineDevice)"
            onOutputChange?("speech: starting playback took \(ms) ms (output \(name); engine running \(engine.isRunning); player rate \(Int(format.sampleRate)) Hz)")
        }
    }

    // MARK: Retirement

    // 22 Nov 2026, issue 350: a player the watchdog replaced was simply dropped, its queue still holding a backlog of 5-second
    // node.play() calls on a wedged engine (twice on 21 Nov, after moving the sound to AirPods Max). When the last of
    // them ended nothing held the player, it was freed while a synthesizer of its own was still writing, and Apple's
    // TextToSpeech framework then retained a freed object (objc_retain, segmentation fault on main). So a retired
    // player is kept for the life of the process: a stall is rare and the leak is small.
    // The rule after retirement: only the shut-down block may touch the engine, the nodes or a synthesizer; every
    // other entry point, including blocks queued before retiring, checks `isRetired` when it runs and gives up.
    // (A flag of its own, not queueWatch's: SpeechPlayer.current retires only the watch of a replaced player, and
    // tests put a swapped-out player back.)
    private static let retiredPlayers = OSAllocatedUnfairLock<[SpeechPlayer]>(initialState: [])
    private let retiredFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var isRetired: Bool { retiredFlag.withLock { $0 } }
    /// True once `retire()` has been called (readable from any thread, without the speech queue).
    package var isRetiredPlayer: Bool { isRetired }
    /// Tests only: how many writes, engine starts and node plays this player began (all stay 0 once retired).
    package let audioCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
    /// Tests only: holds the speech queue until `release` is signalled.
    package func blockQueueForTesting(until release: DispatchSemaphore) { queue.async { release.wait() } }
    /// Tests only: runs on the speech queue; the callback is told when it has run.
    package func afterQueueForTesting(_ done: @escaping @Sendable () -> Void) { queue.async { done() } }
    /// Tests only: holds speech as a device change does (released by `endOutputWarmupForTesting`, not by the device).
    package func beginOutputWarmupForTesting() { queue.async { [self] in warmup = OutputWarmup(since: .infinity) } }
    package func endOutputWarmupForTesting() { queue.async { [self] in endOutputWarmup("test") } }

    /// Called when the owner has put another player in this one's place and will never use this one again (the
    /// watchdog, speechStuck). Idempotent, returns at once and never waits on the speech queue, which may be blocked.
    public func retire() {
        let first = retiredFlag.withLock { was -> Bool in let first = !was; was = true; return first }
        guard first else { return }
        Self.retiredPlayers.withLock { $0.append(self) }   // never deallocated, see above
        onOutputChange?("speech: this speech player is retired (replaced after a stall); its audio is being shut down")
        queueWatch.retire()
        queue.async { [self] in shutDown() }
    }

    /// The only code that touches the engine, nodes and synthesizers of a retired player. Speech queue.
    private func shutDown() {
        doing("retire: removing listeners")
        let system = AudioObjectID(kAudioObjectSystemObject)
        var defaultAddress = Self.defaultOutputAddress, devicesAddress = Self.devicesAddress
        if let l = outputListener { AudioObjectRemovePropertyListenerBlock(system, &defaultAddress, queue, l); outputListener = nil }
        if let l = devicesListener { AudioObjectRemovePropertyListenerBlock(system, &devicesAddress, queue, l); devicesListener = nil }
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        outputHealth.cancel()
        if let w = warmup { warmup = nil; for item in w.held { item.speech?.completion(false) } }
        generation &+= 1
        current = nil
        let dropped = waiting
        waiting.removeAll()
        rendering = false
        for item in dropped { item.completion?(false) }
        let cancelled = pending
        pending.removeAll(); noteBusy()
        for s in cancelled where !s.done { s.done = true; s.completion?(false) }
        externalCancel?(); externalCancel = nil
        guard outputPrepared else { return }
        // Delegate cleared first, then stopped, each on the synthesizer's own queue. The references stay (here and in
        // the idle list), so the objects live as long as the player does.
        for (s, q) in [(synth, synthQueue)] + idleSynths {
            nonisolated(unsafe) let s = s
            q.async { s.delegate = nil; s.stopSpeaking(at: .immediate) }
        }
        var reason: NSString?
        for (name, stop) in [("player", { [player] in player.stop() }), ("tone node", { [toneNode] in toneNode.stop() }), ("engine", { [engine] in engine.stop() })] as [(String, () -> Void)] {
            doing("retire: \(name) stop")
            _ = TOCatch({ stop() }, &reason)
        }
        doing("retired")
    }

    /// A new player with this one's voice, settings and callbacks, for when this one's queue is stuck in Apple's audio
    /// code (its stop or play calls, 19 Oct 2026): TurnOver carries on with the new one and leaves this one behind,
    /// instead of restarting. Reads nothing through the stuck queue.
    public func freshCopy() throws -> SpeechPlayer {
        let p = try SpeechPlayer(voice: voiceIdentifier, rate: rate, bufferFrames: bufferFrames)
        p.volume = volume; p.pitch = pitch; p.eq = eq; p.fallbackVoiceIdentifier = fallbackVoiceIdentifier
        p.onFirstAudio = onFirstAudio; p.onVoiceSilent = onVoiceSilent; p.onOutputChange = onOutputChange
        p.onOutputUnavailable = onOutputUnavailable
        p.onQueueStuck = onQueueStuck; p.externalRenderer = externalRenderer
        if let uid = chosenUID { p.outputDeviceUID = uid }
        return p
    }

    /// A claim on one stalled heartbeat generation. Recovery checks it again after building a replacement, so
    /// a resumed queue, a newer claim or an installed player cannot accept an obsolete result (#155, 28 Oct 2026).
    public struct QueueStall: Sendable {
        public let player: SpeechPlayer
        private let stall: SpeechQueueWatch.Stall
        public var seconds: TimeInterval { stall.seconds }
        public var isStillStalled: Bool { player.queueWatch.isCurrent(stall) }

        fileprivate init(player: SpeechPlayer, stall: SpeechQueueWatch.Stall) {
            self.player = player
            self.stall = stall
        }
    }

    /// Called from the watch thread when the speech queue hasn't run for 4 s. Return true once recovery accepts
    /// the claim; false defers it to the next poll (for example during sleep/wake grace). A tester switched to AirPods
    /// and TurnOver stopped speaking without crashing, until he quit and started it (19 Oct 2026): the log's
    /// last speech line was the switch to the AirPods, then words asked for and no audio, and not even the 4-second
    /// silence check, which runs on the same queue. The likeliest cause is a CoreAudio call on that queue stuck on a
    /// Bluetooth device still connecting (a stuck driver call has stopped every sound before: Teams, 10 Oct 2026).
    /// Nothing can unstick the call; the owner replaces the player or restarts TurnOver.
    private let queueStuckCallback = OSAllocatedUnfairLock<(@Sendable (QueueStall) -> Bool)?>(initialState: nil)
    public var onQueueStuck: (@Sendable (QueueStall) -> Bool)? {
        get { queueStuckCallback.withLock { $0 } }
        set { queueStuckCallback.withLock { $0 = newValue } }
    }
    private let queueWatch = SpeechQueueWatch()
    private func doing(_ what: String) { queueWatch.noteDoing(what) }
    private func watchQueue() {
        let watch = queueWatch, queue = queue
        let t = Thread { [weak self] in
            while true {
                Thread.sleep(forTimeInterval: 2)
                guard let self, !watch.isRetired else { return }
                queue.async { watch.heartbeat() }
                // A startup stuck on an optional tone must not restart native speech.
                // If local speech is requested meanwhile, the normal recovery applies.
                guard self.outputInfo.value != nil || self.unheard.hasRequests else { continue }
                guard let stall = watch.claim() else { continue }
                let request = QueueStall(player: self, stall: stall)
                guard let callback = self.onQueueStuck else {
                    watch.complete(stall, accepted: false)
                    continue
                }
                guard request.isStillStalled else { continue }
                self.onOutputChange?("speech: the speech queue has not run for \(Int(stall.seconds)) s; its last call that waits on the system: \(stall.doing)")
                let accepted = callback(request)
                watch.complete(stall, accepted: accepted)
            }
        }
        t.name = "turnover.speech.watch"
        t.qualityOfService = .utility
        t.start()
    }

    /// The engine running, started again if it stopped (speech queue).
    private func ensureRunning(reason: String) {
        guard !isRetired else { return }
        if engine.isRunning { return }
        audioCalls.withLock { $0 += 1 }
        doing("engine start (\(reason))")
        do {
            try engine.start()
            play(player)
            play(toneNode)
            NSLog("speech: audio engine restarted (%@)", reason)
        } catch {
            NSLog("speech: audio engine would not restart (%@): %@", reason, "\(error)")
            // Once in 30 s: every key restarts the engine, and a Mac whose only output device went got two alerts a
            // keystroke (a code review, 14 Oct 2026).
            guard Date().timeIntervalSince(lastAlertAt) > 30 else { return }
            lastAlertAt = Date()
            // No speech to say it with: the system alert sound, twice, so the silence is at least explained as a
            // fault (the team review: failures that leave the user without speech are told, 8 Oct 2026).
            if AudioOutput.muted { return }   // tests are silent (AudioOutput)
            AudioServicesPlaySystemSound(kSystemSoundID_UserPreferredAlert)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { AudioServicesPlaySystemSound(kSystemSoundID_UserPreferredAlert) }
        }
    }

    private var lastAlertAt = Date.distantPast
    private static var outputClock: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    private func outputSampleTime() -> Int64? {
        guard outputPrepared, !isRetired, engine.isRunning, player.isPlaying, let time = player.lastRenderTime else { return nil }
        return player.playerTime(forNodeTime: time)?.sampleTime
    }

    /// Kept independent of the renderer's shorter finish/timeout paths: an empty completed utterance must still
    /// reach the four-second deadline. A stuck queue is handled separately by watchQueue.
    private func watchOutput() {
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.isRetired else { return }   // a retired player's health check ends here
            if self.outputHealth.isWaiting {
                let queued = self.pending.contains { !$0.done && $0.scheduled > $0.played }
                if let failure = self.outputHealth.poll(now: Self.outputClock, sampleTime: self.outputSampleTime(), hasQueuedAudio: queued) {
                    self.onOutputUnavailable?(self, failure)
                }
            }
            self.watchOutput()
        }
    }

    private var fadingGeneration: UInt64?

    /// Called on the speech queue before either renderer schedules new audio.
    private func finishFade() {
        guard fadingGeneration != nil else { return }
        fadingGeneration = nil
        restartNode()
        player.volume = 1
    }

    private func restartNode() {
        doing("player stop")
        player.stop()
        doing("player play")
        play(player)
    }

    private func cancelOnQueue() {
        outputHealth.cancel()
        outputHealth.setPaused(false)
        if isRetired || !outputPrepared {
            // Bookkeeping and completions only: no engine, node or synthesizer call, no voice-silent report.
            generation &+= 1
            current = nil
            let dropped = waiting
            waiting.removeAll()
            rendering = false
            for item in dropped { item.completion?(false) }
            let cancelled = pending
            pending.removeAll(); noteBusy()
            for s in cancelled where !s.done { s.done = true; s.completion?(false) }
            return
        }
        ensureRunning(reason: "before a cancel")
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { lastCancelMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000 }
        // A run with words that produced no buffer in a third of a second before being cut counts as silent: a user
        // hearing nothing presses keys, and each key cancelled the count (the code review, 17 Oct 2026).
        if let c = current, c.state.hasWords, c.state.scheduled == 0, let at = c.state.startedAt, Date().timeIntervalSince(at) > 0.33 {
            silentRuns += 1
            if silentRuns >= 2 { silentRuns = 0; freshSynth(because: "two requests gave no sound", cut: false); onVoiceSilent?(c.state.voice) }
        }
        retireSynth()   // while `current` still says whether something was being rendered
        generation &+= 1
        current = nil
        let dropped = waiting
        waiting.removeAll()
        rendering = false
        for item in dropped { item.completion?(false) }
        doing("external voice cancel")
        externalCancel?(); externalCancel = nil   // the external voice stops making what won't be heard
        if fadingGeneration == nil {
            let audible = pending.first { !$0.done && $0.scheduled > $0.played }
            if let voice = audible?.voice, AssistiveVoice.isAssistive(voice) && !isPaused && player.isPlaying {
                // The Mac mixer ramps node volume to zero over 25 ms. Let it
                // finish while the next utterance renders. A second key must
                // neither restart this fade nor stop the replacement speech.
                let token = generation
                fadingGeneration = token
                player.volume = 0
                queue.asyncAfter(deadline: .now() + .milliseconds(26)) { [weak self] in
                    guard let self, !self.isRetired, self.fadingGeneration == token else { return }
                    self.finishFade()
                }
            } else {
                restartNode()
            }
        }
        doing("converter reset")
        converters.values.forEach { $0.reset() }
        doing("cancel done")   // the resampler's held frames from the cut utterance (code review, 16 Oct 2026)
        busyLock.lock(); paused = false; busyLock.unlock()
        let cancelled = pending
        pending.removeAll(); noteBusy()
        for s in cancelled where !s.done { s.done = true; s.completion?(false) }
    }

    /// True while anything is rendering or playing.
    /// Read on the main thread for every typed word: a locked count, not a hop onto the speech queue (which waited
    /// behind the synthesizer: E6 audit, 4 Oct 2026).
    public var isBusy: Bool { busyLock.lock(); defer { busyLock.unlock() }; return busyCount > 0 }
    private let busyLock = NSLock()
    private var busyCount = 0
    private func noteBusy() { busyLock.lock(); busyCount = pending.count; busyLock.unlock() }

    private func convert(_ pcm: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let inFormat = pcm.format
        if inFormat.sampleRate == format.sampleRate && inFormat.channelCount == 1 && inFormat.commonFormat == .pcmFormatFloat32 && !inFormat.isInterleaved {
            return pcm
        }
        let key = "\(inFormat.sampleRate)/\(inFormat.channelCount)/\(inFormat.commonFormat.rawValue)"
        let converter: AVAudioConverter
        if let c = converters[key] { converter = c } else {
            guard let c = AVAudioConverter(from: inFormat, to: format) else { return nil }
            converters[key] = c
            converter = c
        }
        let ratio = format.sampleRate / inFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return pcm
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }
}

/// A value the speech queue changes from inside its own callbacks.
private final class TimingBox: @unchecked Sendable {
    var value: SpeechTiming
    init(_ value: SpeechTiming) { self.value = value }
}

/// A yes/no set on one queue and read on another.
/// A value shared between threads, behind a lock (TurnOverCore's Locked, which this target can't see).
final class Guarded<T>: @unchecked Sendable {
    private let lock = NSLock(); private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// The waiting list with one source's entries taken out, order kept.
public enum SpeechSourceFilter {
    public static func keeping<T>(_ items: [T], notFrom source: String, key: (T) -> String?) -> [T] {
        items.filter { key($0) != source }
    }
}
