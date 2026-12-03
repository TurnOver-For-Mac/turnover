// SPDX-License-Identifier: GPL-3.0-or-later
// SpeechPlayer — the reader's own speech path.
//
// Why not let AVSpeechSynthesizer play: measured 30 Sep 2026, synthesis through
// write() runs far faster than real time (100 short utterances rendered in
// 1.2 s; Eloquence to first buffer in 2–4 ms warm), and stopSpeaking() neither
// reports a cancel nor stops already-rendered buffers arriving. So the
// synthesizer is used only as a renderer. Its PCM is converted to the output
// device's rate and scheduled on one AVAudioPlayerNode with a small hardware
// buffer; cancelling is player.stop(), which is immediate and sub-buffer, and a
// generation counter drops any buffers still arriving for the cancelled text.
// Earcons will be mixed on the same engine.
//
// All state lives on one serial queue. write() delivers its buffers on an
// arbitrary thread; they are hopped onto the queue before anything is touched.
import Foundation
import TurnOverObjC
@preconcurrency import AVFoundation   // AVAudioPCMBuffer and AVSpeechUtterance cross to the speech queue, never back
import AudioToolbox
import CoreAudio
import os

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

/// Playback state is the speech queue's (`queue`). For standalone clients, during an output warm-up it lends the nodes to outputStartQueue,
/// deferring node access, route changes and teardown until the probe returns. Framework callbacks hop back. Swift 6
/// cannot express that queue ownership, so the class says so here (10 Oct 2026). Shared settings, the current-player
/// snapshot and recovery claims/callbacks use their explicit locks instead of the playback queue.
/// On a managed handoff the route queue can mute the old mixer's speech input through a real-time Core Audio parameter.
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
            if previous !== newValue {
                previous?.queueWatch.retire()
                if let p = newValue, p.onQueueStuck != nil {
                    p.routeQueue.async { p.followOutputChoice() }
                }
            }
        }
    }
    public static let machToNs: Double = {
        var info = mach_timebase_info(numer: 0, denom: 0)
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    public enum Error: Swift.Error { case noOutputFormat, bufferSize(OSStatus) }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let toneNode = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "turnover.speech", qos: .userInteractive)
    // Device notices must reach the watchdog even while a node call has blocked the speech queue.
    private let routeQueue = DispatchQueue(label: "turnover.speech.route", qos: .userInteractive)
    private let outputStartQueue = DispatchQueue(label: "turnover.speech.output-start", qos: .userInteractive)
    private let muteSpeechInput: (() -> Bool)?
    private enum ReplacementSilence: Sendable { case notStarted, muting, confirmed }
    private let replacementSilence = OSAllocatedUnfairLock(initialState: ReplacementSilence.notStarted)
    private let silenceChanged = DispatchSemaphore(value: 0)
    private var replacementSilenceConfirmed: Bool { replacementSilence.withLock { $0 == .confirmed } }
    private let playbackTestHooks: PlaybackTestHooks?
    private var synth = AVSpeechSynthesizer()   // the speech queue's; replaced when it stops giving sound (freshSynth)
    /// Every call into a synthesizer runs on that synthesizer's own queue, never on the speech queue: its write and its
    /// stop could both stick for good (19 Oct 2026, say all and arrows: "synthesizer stop", then "synthesizer write"),
    /// and the speech queue, then the main thread, stuck with them. Their queued teardown keeps them alive until they drain.
    private var synthQueue = DispatchQueue(label: "turnover.synth")
    private let finishWatch = FinishWatch()
    private let format: AVAudioFormat
    package struct OutputRoute: Equatable, Sendable {
        package let device: AudioDeviceID
        let sampleRate: Double
        let channels: UInt32

        package init(device: AudioDeviceID, sampleRate: Double, channels: UInt32) {
            self.device = device
            self.sampleRate = sampleRate
            self.channels = channels
        }
    }

    private let startingRoute: OutputRoute
    private let selectedOutputForTesting: (@Sendable () -> OutputRoute?)?
    // Core Audio can block routeQueue during a property read. Record subsequent HAL notices independently.
    private let notificationQueue = DispatchQueue(label: "turnover.speech.output-notices")
    private var quietRecheck: DispatchWorkItem?   // routeQueue only
    private let outputReplacements: OutputReplacementBudget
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
    /// Speech volume, 0.1 to 2. 1 is the voice as the synthesiser renders it, which is what VoiceOver plays: the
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
    private func applyVolume(_ b: AVAudioPCMBuffer) {
        let gain = volume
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
    public func monitorRequiredOutput(_ required: Bool) {
        outputHealth.setEnabled(required)
    }

    /// Hardware buffer size in frames, as requested; see `outputLatencySeconds`.
    public let bufferFrames: UInt32
    public var sampleRate: Double { format.sampleRate }
    /// The device's reported presentation latency plus one hardware buffer: the
    /// time between a buffer being scheduled and its first sample leaving.
    public var outputLatencySeconds: Double { presentationLatency.value + Double(bufferFrames) / format.sampleRate }
    private let presentationLatency = Guarded<TimeInterval>(0)   // main can read this while a route starts

    package struct PlaybackTestHooks: Sendable {
        let silenceSpeech: (@Sendable () -> Bool)?
        let stopSpeech: (@Sendable () -> Bool)?
        let prepareTone: (@Sendable () -> Void)?
        let scheduleTone: (@Sendable () -> Void)?
        // Tests substitute only the node. The ordinary render, route checks and completions still run.
        let playBuffer: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
        let engineIsRunning: (@Sendable () -> Bool)?
        let sampleTime: (@Sendable () -> AVAudioFramePosition?)?

        package init(silenceSpeech: (@Sendable () -> Bool)? = nil, stopSpeech: (@Sendable () -> Bool)? = nil,
                     prepareTone: (@Sendable () -> Void)? = nil,
                     scheduleTone: (@Sendable () -> Void)? = nil,
                     playBuffer: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
                     engineIsRunning: (@Sendable () -> Bool)? = nil,
                     sampleTime: (@Sendable () -> AVAudioFramePosition?)? = nil) {
            self.silenceSpeech = silenceSpeech
            self.stopSpeech = stopSpeech
            self.prepareTone = prepareTone
            self.scheduleTone = scheduleTone
            self.playBuffer = playBuffer
            self.engineIsRunning = engineIsRunning
            self.sampleTime = sampleTime
        }
    }

    /// 14 Nov 2026: exercise clients' connection to the real locked busy count without starting audio,
    /// changing the device buffer size or registering device listeners. Recovery tests can supply an owner.
    package init(pendingSpeechForTesting: Bool, outputDeviceForTesting: AudioDeviceID = 0,
                 boundOutputForTesting: AudioDeviceID? = nil, outputChannelsForTesting: UInt32 = 1,
                 selectedOutputForTesting: (@Sendable () -> OutputRoute?)? = nil,
                 configurationObserverForTesting: NSObjectProtocol? = nil,
                 pendingSourceForTesting: String? = nil, playbackForTesting: PlaybackTestHooks = PlaybackTestHooks(),
                 budgetForTesting: OutputReplacementBudget = OutputReplacementBudget(),
                 onQueueStuck: (@Sendable (QueueStall) -> Bool)? = nil) {
        _voiceIdentifier = ""
        _rate = 0.55
        bufferFrames = 128
        format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let device = boundOutputForTesting ?? outputDeviceForTesting
        startingRoute = OutputRoute(device: device, sampleRate: format.sampleRate, channels: outputChannelsForTesting)
        self.selectedOutputForTesting = selectedOutputForTesting
        playbackTestHooks = playbackForTesting
        muteSpeechInput = playbackForTesting.silenceSpeech ?? { true }
        outputReplacements = budgetForTesting
        engineDevice.value = device
        configObserver = configurationObserverForTesting
        if pendingSpeechForTesting {
            let speech = UtteranceState(completion: nil)
            speech.source = pendingSourceForTesting
            pending.append(speech)
        }
        noteBusy()
        if playbackForTesting.sampleTime != nil { watchOutput() }
        if let onQueueStuck {
            self.onQueueStuck = onQueueStuck
            watchQueue()
        }
    }

    public convenience init(voice: String, rate: Float = 0.55, bufferFrames: UInt32 = 128, outputDeviceUID: String? = nil,
                            onQueueStuck: (@Sendable (QueueStall) -> Bool)? = nil) throws {
        try self.init(voice: voice, rate: rate, bufferFrames: bufferFrames, outputDeviceUID: outputDeviceUID,
                      onQueueStuck: onQueueStuck, outputReplacements: OutputReplacementBudget())
    }

    /// Core Audio startup can wait on a driver. Give the call its own thread, as with output replacement.
    package static func startOffMain(make: @escaping @Sendable () throws -> SpeechPlayer) async throws -> SpeechPlayer {
        try await withCheckedThrowingContinuation { answer in
            let builder = Thread { answer.resume(with: Result(catching: make)) }
            builder.name = "turnover.speech.start"
            builder.qualityOfService = .userInitiated
            builder.start()
        }
    }

    private init(voice: String, rate: Float, bufferFrames: UInt32, outputDeviceUID: String?,
                 onQueueStuck: (@Sendable (QueueStall) -> Bool)?, outputReplacements: OutputReplacementBudget) throws {
        self._voiceIdentifier = voice
        self._rate = rate
        self.bufferFrames = bufferFrames
        self.outputReplacements = outputReplacements
        selectedOutputForTesting = nil
        playbackTestHooks = nil
        _outputDeviceUID = outputDeviceUID
        // The previous player's device list may still include the headset that just disconnected.
        let chosen = outputDeviceUID.flatMap(Self.presentDeviceForStart)
        let outputUnit = engine.outputNode.audioUnit
        engineDevice.value = Self.defaultOutputDevice()
        var bindingFailed = false
        // Bind a pinned output before asking for its format or starting either node. Starting on the
        // default and then moving to the chosen device would immediately wedge the replacement too.
        if let chosen {
            let status = outputUnit.map { Self.bind($0, to: chosen) } ?? kAudio_ParamError
            if status == noErr {
                engineDevice.value = chosen
            } else {
                bindingFailed = true
                NSLog("speech: could not bind the chosen output (%d); using the default until the next device notice", status)
            }
        }
        let configuredDevice = outputUnit.flatMap(Self.boundOutput) ?? engineDevice.value
        let nominalRate = Self.outputRate(of: configuredDevice)
        let channels = Self.outputChannels(of: configuredDevice)
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        guard hardware.sampleRate.isFinite, hardware.sampleRate > 0, hardware.channelCount > 0,
              let f = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1) else { throw Error.noOutputFormat }
        format = f
        let mixer = engine.mainMixerNode
        let speechBus = mixer.nextAvailableInputBus
        engine.attach(player)
        engine.connect(player, to: mixer, fromBus: 0, toBus: speechBus, format: format)
        engine.attach(toneNode)
        engine.connect(toneNode, to: mixer, format: format)
        muteSpeechInput = onQueueStuck == nil ? nil : Self.makeSpeechSilencer(mixer: mixer, bus: speechBus)
        if let unit = engine.outputNode.audioUnit {
            var frames = bufferFrames
            let status = AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
            if status != noErr { throw Error.bufferSize(status) }
        }
        try engine.start()
        let actual = engine.outputNode.audioUnit.flatMap(Self.boundOutput)
        // The default can move while start is blocked. Keep the engine's binding, and only use
        // the pre-start HAL format when it describes that same device (2 Dec 2026 review).
        let bound = actual ?? configuredDevice
        let startingRate = bound == configuredDevice ? nominalRate : Self.outputRate(of: bound)
        let startingChannels = bound == configuredDevice ? channels : Self.outputChannels(of: bound)
        let boundFormat = bound == configuredDevice ? hardware : engine.outputNode.outputFormat(forBus: 0)
        startingRoute = OutputRoute(device: bound, sampleRate: startingRate ?? boundFormat.sampleRate,
                                    channels: startingChannels ?? boundFormat.channelCount)
        engineDevice.value = bound
        presentationLatency.value = engine.outputNode.presentationLatency
        play(player)
        play(toneNode)
        self.onQueueStuck = onQueueStuck
        finishWatch.finished = { [weak self] u in
            guard let self else { return }
            nonisolated(unsafe) let u = u   // handed to the speech queue; the synthesizer is done with it
            self.queue.async { self.synthFinished(u) }
        }
        synth.delegate = finishWatch
        watchDefaultOutput()
        // A configuration notice also covers a format change on the same physical device.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.noteOutputNotice { [self] _ in configurationChanged() }
        }
        // Catch a default-device change between choosing the initial format and registering the listeners.
        if !bindingFailed {
            routeQueue.async { [self] in followOutputChoice() }
        }
        watchQueue()
        watchOutput()
    }

    // MARK: Following the Mac's output device

    /// The engine's output unit is bound to the device that was the default when the engine started, and macOS does
    /// not always post a configuration change when the default moves (headphones became the default and TurnOver
    /// stayed on the speakers; 9 Oct 2026). So the default output is watched through CoreAudio itself, and on
    /// a change the owner starts a fresh player on the new device.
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
            settingsLock.lock(); _outputDeviceUID = newValue; settingsLock.unlock()
            noteOutputNotice { [self] _ in followOutputChoice() }
        }
    }
    private var _outputDeviceUID: String?   // under settingsLock: read from main and the speech queue
    private var chosenUID: String? { settingsLock.lock(); defer { settingsLock.unlock() }; return _outputDeviceUID }
    private let engineDevice = Guarded<AudioDeviceID>(0)   // read on both the route and speech queues
    /// Where speech plays now, for a spoken confirmation: "the built-in speakers (the Mac's default)".
    public var outputDescription: String {
        // Read the last enumerated name for the *bound* output. The Settings confirmation must not wait on HAL.
        let id = engineDevice.value
        guard let device = Self.scanned.value?.first(where: { $0.id == id }) else { return "the current output" }
        return "\(device.name)\(device.uid == chosenUID ? "" : " (the Mac's default)")"
    }
    /// A line for the reader's log each time the engine moves to another device (which, and why).
    private let outputChangeLogger = Guarded<(@Sendable (String) -> Void)?>(nil)
    public var onOutputChange: (@Sendable (String) -> Void)? {
        get { outputChangeLogger.value }
        set { outputChangeLogger.value = newValue }
    }

    /// One output device the Mac has, for a settings list.
    public struct OutputDevice: Sendable, Equatable { public let uid: String; public let name: String }

    /// Every real device with an output stream, in CoreAudio's order. Virtual devices (Microsoft Teams Audio,
    /// BlackHole, Loopback) are left out: Teams' driver hung CoreAudio's call for ever while Teams was not
    /// running, and the stuck thread stopped every sound in the process, the synthesizer included (10 Oct 2026).
    public static func outputDevices() -> [OutputDevice] { outputDeviceIDs().map { OutputDevice(uid: $0.uid, name: $0.name) } }

    package static var cachedOutputDevices: [OutputDevice]? {
        scanned.value?.map { OutputDevice(uid: $0.uid, name: $0.name) }
    }

    package static func refreshOutputDevices(then: @escaping @Sendable () -> Void) {
        beginDeviceScan().done.notify(queue: scanQueue, execute: then)
    }

    /// The device list is read on a queue of its own and kept: a driver that hangs (Teams', 10 Oct 2026) then hangs
    /// only that queue, never the speech queue or the main thread (20 Oct 2026). The first ask waits briefly for a
    /// scan; after that the kept list is answered at once and refreshed whenever the Mac's device list changes.
    private typealias DeviceEntry = (id: AudioDeviceID, uid: String, name: String)
    private static let scanQueue = DispatchQueue(label: "turnover.speech.devices", qos: .utility)
    private static let scanned = Guarded<[DeviceEntry]?>(nil)
    private final class DeviceScan: Sendable {
        let started = ContinuousClock.now
        let done = DispatchGroup()
        let result = Guarded<[DeviceEntry]?>(nil)

        init() { done.enter() }
    }
    private struct DeviceScans: Sendable {
        var active: DeviceScan?
        var lastSuccessful: DeviceScan?
    }
    private static let deviceScans = OSAllocatedUnfairLock(initialState: DeviceScans())

    private static func outputDeviceIDs() -> [DeviceEntry] {
        if let list = scanned.value { return list }
        return freshOutputDeviceIDs() ?? []
    }

    private static func freshOutputDeviceIDs(since: ContinuousClock.Instant? = nil,
                                             whileWaiting: () -> Bool = { false }) -> [DeviceEntry]? {
        repeat {
            let scan = beginDeviceScan(since: since)
            // The live player retries on its route queue. A candidate can wait on its builder while
            // this check is current, so a slow driver does not look like repeated failed builds.
            while scan.done.wait(timeout: .now() + 0.5) == .timedOut {
                guard whileWaiting() else { return nil }
            }
            if let since, scan.started < since { continue }
            return scan.result.value
        } while whileWaiting()
        return nil
    }

    private static func beginDeviceScan(since: ContinuousClock.Instant? = nil) -> DeviceScan {
        let (scan, needsRead) = deviceScans.withLock { state in
            if let since, let last = state.lastSuccessful, last.started >= since { return (last, false) }
            if let active = state.active { return (active, false) }
            let scan = DeviceScan()
            state.active = scan
            return (scan, true)
        }
        if needsRead {
            scanQueue.async {
                let list = scanDevices()
                scan.result.value = list
                if let list { scanned.value = list }
                deviceScans.withLock { state in
                    if list != nil { state.lastSuccessful = scan }
                    state.active = nil
                }
                scan.done.leave()
            }
        }
        return scan
    }
    private static func scanDevices() -> [DeviceEntry]? {
        var size = UInt32(0); var address = devicesAddress
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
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
    /// TranslateUIDToDevice's qualifier call answered nothing for a present device (10 Oct 2026).
    private static func presentDeviceForStart(_ uid: String) -> AudioDeviceID? {
        freshOutputDeviceIDs()?.first { $0.uid == uid }?.id
    }

    private func watchDefaultOutput() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.recordOutputNotice { [self] _ in
                self.followOutputChoice()
                if self.chosenUID == nil { _ = Self.beginDeviceScan() }
            }
        }
        var defaultAddress = Self.defaultOutputAddress, devicesAddress = Self.devicesAddress
        let r = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, notificationQueue, block)
        if r == noErr { outputListener = block } else { NSLog("speech: could not watch the default output device (%d)", r) }
        // The chosen device arriving (headphones switched on) or leaving: the same check.
        let r2 = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, notificationQueue, block)
        if r2 == noErr { devicesListener = block } else { NSLog("speech: could not watch the device list (%d)", r2) }
    }
    private static func defaultOutputDevice() -> AudioDeviceID {
        var dev = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size); var address = defaultOutputAddress
        let r = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &dev)
        return r == noErr ? dev : 0
    }
    private static func outputRate(of device: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0), size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        guard status == noErr, rate.isFinite, rate > 0 else { return nil }
        return rate
    }
    private static func outputChannels(of device: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return nil }
        let firstBufferSize = AudioBufferList.sizeInBytes(maximumBuffers: 1)
        guard Int(size) >= firstBufferSize else { return nil }
        let capacity = 1 + (Int(size) - firstBufferSize) / MemoryLayout<AudioBuffer>.stride
        guard AudioBufferList.sizeInBytes(maximumBuffers: capacity) == Int(size) else { return nil }
        let buffers = AudioBufferList.allocate(maximumBuffers: capacity)
        defer { buffers.unsafeMutablePointer.deallocate() }
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffers.unsafeMutablePointer)
        guard status == noErr else { return nil }
        guard buffers.count > 0 else { return nil }
        guard buffers.count <= capacity else { return nil }
        guard AudioBufferList.sizeInBytes(maximumBuffers: buffers.count) <= Int(size) else { return nil }
        let channels = buffers.reduce(UInt64(0)) { $0 + UInt64($1.mNumberChannels) }
        return channels == 0 ? nil : UInt32(exactly: channels)
    }
    private static func bind(_ unit: AudioUnit, to device: AudioDeviceID) -> OSStatus {
        var device = device
        return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                    &device, UInt32(MemoryLayout<AudioDeviceID>.size))
    }
    private static func boundOutput(_ unit: AudioUnit) -> AudioDeviceID? {
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size)
        guard status == noErr, device != 0 else { return nil }
        return device
    }

    private struct OutputValidation: Sendable {
        var notice: UInt64 = 0
        var noticedAt = ContinuousClock.now
        var settled: UInt64 = 0
        enum FirstBuffer { case admitted, awaiting, discarded }
        var firstBuffer = FirstBuffer.admitted
        var checkedChoice: (notice: UInt64, previousNotice: UInt64, uid: String?)?

        func matches(previousNotice: UInt64, uid: String?) -> Bool {
            guard let checkedChoice else { return false }
            return checkedChoice.notice == notice && checkedChoice.previousNotice == previousNotice && checkedChoice.uid == uid
        }
    }
    private let outputValidation = OSAllocatedUnfairLock(initialState: OutputValidation())

    private typealias OutputNotice = @Sendable (UInt64) -> Void
    private var notice: UInt64 { outputValidation.withLock { $0.notice } }

    private func noteOutputNotice(then follow: @escaping OutputNotice) {
        notificationQueue.async { [self] in recordOutputNotice(then: follow) }
    }

    // HAL listeners already run on notificationQueue. Stamp the notice before the next submission.
    private func recordOutputNotice(then follow: @escaping OutputNotice) {
        let checked = outputValidation.withLock {
            $0.notice &+= 1
            $0.noticedAt = .now
            if onQueueStuck != nil, !queueWatch.awaitingNewOutput { outputHealth.setRouteChecking(true) }
            return $0.notice
        }
        routeQueue.async { follow(checked) }
    }

    /// Serialize just the first node submission with route notices. If another notice won, discard
    /// the buffer. The original words remain on the unheard list for the checked output to replay.
    private func submitToOutput(_ schedule: () -> Void) {
        guard !playbackDisabled else { return }
        switch outputValidation.withLock({ $0.firstBuffer }) {
        case .admitted: schedule()
        case .discarded: break
        case .awaiting:
            notificationQueue.sync {
                let ready = outputValidation.withLock { state in
                    guard !playbackDisabled else { return false }
                    state.firstBuffer = state.settled == state.notice ? .admitted : .discarded
                    return state.firstBuffer == .admitted
                }
                if ready { schedule() }
            }
        }
    }

    private func confirmOutput(_ checked: UInt64) {
        let replay = outputValidation.withLock {
            guard $0.notice == checked else { return false }
            $0.settled = checked
            outputHealth.setRouteChecking(false)
            return $0.firstBuffer == .discarded
        }
        if replay { requestNewOutput(because: "the first speech buffer was interrupted by an output notice", checked: checked) }
    }

    /// The builder verifies the device the engine actually opened, against the old player's latest choice.
    /// Core Audio calls here can block. The watchdog bounds the wait without putting these calls on main.
    package func validateOutputForReplacement(of old: SpeechPlayer, whileCurrent: () -> Bool = { true }) -> Bool {
        let notice = outputValidation.withLock {
            $0.checkedChoice = nil
            return $0.notice
        }
        let (previousNotice, previousNoticeAt) = old.outputValidation.withLock { ($0.notice, $0.noticedAt) }
        let uid = old.chosenUID
        let live: OutputRoute?
        if let selectedOutputForTesting {
            live = selectedOutputForTesting()
        } else {
            live = liveOutputRoute(chosenUID: uid, since: previousNoticeAt) {
                whileCurrent() && !old.isRetired && old.notice == previousNotice && old.chosenUID == uid && self.notice == notice && !self.isRetired
            }
        }
        guard live == startingRoute else {
            let line = "speech: replacement route changed or could not be verified (started on \(startingRoute), current \(String(describing: live)))"
            if let log = old.onOutputChange { log(line) } else { NSLog("%@", line) }
            return false
        }
        guard old.chosenUID == uid, previousNotice == old.notice else { return false }
        return outputValidation.withLock {
            guard $0.notice == notice else { return false }
            $0.checkedChoice = (notice, previousNotice, uid)
            return true
        }
    }

    /// Read the same validation stamps as installation without consuming its claim, for diagnostics.
    package func outputValidationIsCurrent(for old: SpeechPlayer) -> Bool {
        let uid = old.chosenUID
        let previousNotice = old.notice
        return outputValidation.withLock { $0.matches(previousNotice: previousNotice, uid: uid) }
    }

    private func liveOutputRoute(chosenUID: String?, since: ContinuousClock.Instant, whileWaiting: () -> Bool) -> OutputRoute? {
        let chosen: AudioDeviceID?
        if let chosenUID {
            // A failed scan cannot distinguish an absent pinned device from a present one.
            guard let devices = Self.freshOutputDeviceIDs(since: since, whileWaiting: whileWaiting) else { return nil }
            chosen = devices.first { $0.uid == chosenUID }?.id
        } else {
            chosen = nil
        }
        let selected = chosen ?? Self.defaultOutputDevice()
        guard selected != 0 else { return nil }
        guard let unit = engine.outputNode.audioUnit, let bound = Self.boundOutput(unit) else { return nil }
        guard selected == bound else { return nil }
        guard engine.isRunning else { return nil }
        // The bound, running engine already opened a usable format. An unreadable property
        // contributes no evidence of a change. Compare every property the HAL can report.
        return OutputRoute(device: bound, sampleRate: Self.outputRate(of: bound) ?? startingRoute.sampleRate,
                           channels: Self.outputChannels(of: bound) ?? startingRoute.channels)
    }

    private func followOutputChoice(configurationNotice: Bool = false) {
        // 2 Dec 2026 review: startup can post notices before a candidate is published. Check its actual
        // route when it becomes current, once the preceding replacement has recorded its installation.
        if onQueueStuck != nil, Self.current !== self { return }
        checkSelectedOutput(configurationNotice: configurationNotice)
    }

    private func checkSelectedOutput(configurationNotice: Bool) {
        guard !isRetired, !queueWatch.awaitingNewOutput else { return }
        // Publication and the burst timer can start a HAL read without a device notice.
        if onQueueStuck != nil { outputHealth.setRouteChecking(true) }
        let (checked, noticedAt) = outputValidation.withLock { ($0.notice, $0.noticedAt) }
        if let selectedOutputForTesting {
            let route = selectedOutputForTesting()
            checkManagedOutput(route?.device ?? 0, sampleRate: route?.sampleRate, channels: route?.channels,
                               configurationNotice: configurationNotice, checked: checked)
            return
        }
        // The cached device list can still contain a pinned device that just left, or omit one
        // that just returned. Resolve it before releasing buffered speech on a managed notice.
        let chosen: AudioDeviceID?
        if let uid = chosenUID {
            guard let devices = Self.freshOutputDeviceIDs(since: noticedAt) else {
                retryOutputCheck(after: min(1, outputReplacements.quietPeriod))
                return
            }
            chosen = devices.first { $0.uid == uid }?.id
            if chosen == nil { onOutputChange?("speech: the chosen output \(uid) is not present (or virtual); the Mac's default output for now") }
        } else {
            chosen = nil
        }
        followOutput(chosen ?? Self.defaultOutputDevice(), chosen: chosen != nil,
                     configurationNotice: configurationNotice, checked: checked)
    }

    private func followOutput(_ dev: AudioDeviceID, chosen: Bool, configurationNotice: Bool = false, checked: UInt64) {
        guard !isRetired, !queueWatch.awaitingNewOutput else { return }
        if onQueueStuck != nil {
            // Read the HAL's format so an engine call blocked on the speech queue cannot stop the notice.
            let sameDevice = dev == startingRoute.device
            checkManagedOutput(dev, sampleRate: sameDevice ? Self.outputRate(of: dev) : nil,
                               channels: sameDevice ? Self.outputChannels(of: dev) : nil,
                               configurationNotice: configurationNotice, checked: checked)
        } else {
            queue.async { [self] in moveStandaloneOutput(dev, chosen: chosen) }
        }
    }

    private func moveStandaloneOutput(_ dev: AudioDeviceID, chosen: Bool) {
        guard !playbackDisabled, dev != 0 else { return }
        if startingOutput { warmup?.pendingDevice = (dev, chosen); return }
        guard dev != engineDevice.value else { return }
        engineDevice.value = dev
        doing("engine stop for a new output")
        engine.stop()
        var r: OSStatus = -1
        if let unit = engine.outputNode.audioUnit {
            r = Self.bind(unit, to: dev)
            var frames = bufferFrames
            _ = AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
        }
        let name = Self.stringProperty(dev, kAudioObjectPropertyName) ?? "device \(dev)"
        let line = "speech: output now \(name)\(chosen ? " (chosen)" : " (the Mac's default)")\(r == noErr ? "" : ", error \(r)")"
        NSLog("%@", line); onOutputChange?(line)
        // The output's format may differ (a Bluetooth device's sample rate): the mixer is connected again for it.
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        beginOutputWarmup(because: "the output device changed")
    }

    private func configurationChanged() {
        guard !isRetired, !queueWatch.awaitingNewOutput else { return }
        if onQueueStuck != nil {
            followOutputChoice(configurationNotice: true)
        } else {
            queue.async { [self] in beginOutputWarmup(because: "the audio configuration changed") }
        }
    }

    private func checkManagedOutput(_ device: AudioDeviceID, sampleRate: Double?, channels: UInt32?,
                                    configurationNotice: Bool, checked: UInt64) {
        guard !isRetired, !queueWatch.awaitingNewOutput, !queueWatch.isRetired, checked == notice else { return }
        guard device != 0 else {
            // HAL may have no default yet while Bluetooth is settling. Re-read even without a further notice.
            retryOutputCheck(after: min(1, outputReplacements.quietPeriod))
            return
        }
        if device != startingRoute.device {
            requestNewOutput(because: "the output device changed to \(device)", checked: checked)
            return
        }
        // AVAudioEngine stops on either hardware format change, even when the device ID stays the same.
        let rateChanged = sampleRate.map { $0 != startingRoute.sampleRate } ?? false
        let channelsChanged = channels.map { $0 != startingRoute.channels } ?? false
        let checkRunning = configurationNotice || outputValidation.withLock { $0.settled != checked }
        var engineStopped = false
        if checkRunning && !queueWatch.holdingPlayback {
            engineStopped = !(playbackTestHooks.map { $0.engineIsRunning?() ?? true } ?? engine.isRunning)
        }
        guard checked == notice else { return }
        if rateChanged || channelsChanged || engineStopped {
            requestNewOutput(because: "the audio configuration changed", checked: checked)
        } else {
            confirmOutput(checked)
        }
    }

    // routeQueue only. At most one settled-route check is pending per player.
    private func retryOutputCheck(after delay: TimeInterval) {
        quietRecheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.followOutputChoice(configurationNotice: true) }
        quietRecheck = check
        routeQueue.asyncAfter(deadline: .now() + delay, execute: check)
    }

    /// 2 Dec 2026, AirPods Max: a silent buffer completed, then the old node's play blocked for
    /// 5001 ms. A fresh engine spoke on the same device while that call was still blocked.
    /// Keep accepting/cancelling requests here and wake the watchdog's existing replacement path.
    private func requestNewOutput(because reason: String, checked: UInt64) {
        let notBefore: ContinuousClock.Instant?
        let decision = outputReplacements.request()
        switch decision {
        case let .allow(earliest):
            notBefore = earliest
        case .capReached, .suppressed:
            outputValidation.withLock {
                if $0.notice == checked { outputHealth.setRouteChecking(false) }
            }
            if decision == .capReached {
                onOutputChange?("speech: four rapid output changes; checking the selected output again after it settles")
            }
            retryOutputCheck(after: outputReplacements.quietPeriod)
            return
        }
        let accepted = outputValidation.withLock {
            guard $0.notice == checked else { return false }
            let accepted = queueWatch.outputChanged(reason, notBefore: notBefore) { [unheard] in unheard.beginOutputHandoff() }
            outputHealth.setRouteChecking(false)
            return accepted
        }
        guard accepted else { return }
        silenceSpeechForReplacement()
        if notBefore == nil {
            wakeQueueWatch.signal()
        } else {
            routeQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.wakeQueueWatch.signal() }
        }
        onOutputChange?("speech: \(reason); holding speech for a fresh player")
    }

    /// The old player may still have audible buffers when stop is pressed during the handoff (2 Dec 2026 review).
    /// Mute that input at the start of the hold. This real-time setter goes straight to the already-open mixer
    /// unit, independent of the old speech queue and AVAudioEngine's player calls. The tone input stays live.
    /// Returns whether the gain was set synchronously. A manual-rendering test checks that path without a device.
    package static func makeSpeechSilencer(mixer: AVAudioMixerNode, bus: AVAudioNodeBus) -> () -> Bool {
        let bridge = mixer.auAudioUnit as? AUAudioUnitV2Bridge
        let unit = bridge?.audioUnit
        return {
            if let unit {
                // The bridge owns the raw Audio Unit. Keep it alive for the real-time parameter call.
                let status = withExtendedLifetime(bridge) {
                    AudioUnitSetParameter(unit, kMultiChannelMixerParam_Volume, kAudioUnitScope_Input, AudioUnitElement(bus), 0, 0)
                }
                if status == noErr { return true }
                NSLog("speech: the old speech input could not be muted at handoff (%d)", status)
            } else {
                NSLog("speech: the old mixer's real-time mute was unavailable at handoff")
            }
            return false
        }
    }

    /// Run the mixer setter on the route queue. If it cannot confirm silence, serialize a stop
    /// behind the old speech queue's current node call. Only the builder waits for confirmation.
    private func silenceSpeechForReplacement() {
        let first = replacementSilence.withLock {
            guard $0 == .notStarted else { return false }
            $0 = .muting
            return true
        }
        guard first, !isRetired else { return }
        if muteSpeechInput?() == true {
            confirmReplacementSilence()
            return
        }
        queue.async { [self] in
            guard !isRetired else { return }
            if let playbackTestHooks {
                if playbackTestHooks.stopSpeech?() == true { confirmReplacementSilence() }
                return
            }
            var reason: NSString?
            doing("handoff: old speech node stop")
            if TOCatch({ player.stop() }, &reason) {
                confirmReplacementSilence()
                return
            }
            NSLog("speech: the old speech node could not be stopped at handoff (%@)", (reason ?? "") as String)
            doing("handoff: old audio engine stop")
            if TOCatch({ engine.stop() }, &reason) {
                confirmReplacementSilence()
            } else {
                NSLog("speech: the old audio engine could not be stopped at handoff (%@)", (reason ?? "") as String)
            }
        }
    }

    private func confirmReplacementSilence() {
        replacementSilence.withLock { $0 = .confirmed }
        silenceChanged.signal()
        wakeQueueWatch.signal()
    }

    /// Main has checked the reader choice, wake grace and outstanding failure. Silence is
    /// irreversible for this graph, so the watchdog also replaces it if Stop wins before hand-back.
    package func prepareForHandBack() -> Bool {
        if replacementSilenceConfirmed { return true }
        if queueWatch.requireSilence() {
            routeQueue.async { [self] in silenceSpeechForReplacement() }
            wakeQueueWatch.signal()
        }
        return false
    }

    /// The old driver can stick forever. A retired or superseded claim releases its builder;
    /// replacement and hand-back both wait until old speech is silent.
    private func waitForReplacementSilence(for stall: SpeechQueueWatch.Stall) -> Bool {
        while queueWatch.isCurrent(stall) {
            if replacementSilenceConfirmed { return true }
            _ = silenceChanged.wait(timeout: .now() + 0.25)
        }
        return false
    }

    /// A new synthesizer in place of the one in use. Switching to AirPods, the Mac's synthesizer spoke once more and
    /// then gave no sound at all, and later held up the speech queue (a tester, ; headphones here too, 19 Oct
    /// 2026: TurnOver's own engine was running; the synthesizer's writes simply never answered). A fresh one is a new
    /// connection to the Mac's speech service. The old one is stopped off this queue, in case that call is what sticks.
    /// Whatever was being said is cut, as a cancel would (not when called from a cancel or the end of an utterance).
    private func freshSynth(because reason: String, cut: Bool = true) {
        guard !playbackDisabled else { return }
        let old = synth, oldQueue = synthQueue
        synth = AVSpeechSynthesizer()
        synth.delegate = finishWatch
        synthQueue = DispatchQueue(label: "turnover.synth")
        synthGeneration &+= 1
        idleSynths.removeAll()   // a fresh start: the idle ones may share whatever went wrong
        stopSynth(old, on: oldQueue)
        onOutputChange?("speech: a fresh synthesizer (\(reason))")
        if cut { unheard.paused = false; cancelOnQueue() }
    }

    /// Stopping the synthesizer is done off this queue, on one that's then put aside: its stop call sometimes never
    /// returned (a tester, build 20, 19 Oct 2026: say all, then an arrow; five times in a few hours, each with this
    /// queue and then the main thread stuck, and TurnOver restarted by the watch: "synthesizer stop" was the last call).
    /// A synthesizer that was speaking is swapped for an idle one at once, and stopped elsewhere; it rejoins the idle
    /// ones when its stop returns, and is simply left behind if it never does. Nothing here waits on it.
    private var idleSynths: [(AVSpeechSynthesizer, DispatchQueue)] = []
    // The lock keeps failed stops alive. No code accesses the synthesizers stored here again.
    private static let failedSynthTeardowns = OSAllocatedUnfairLock<[(SpeechPlayer, AVSpeechSynthesizer)]>(uncheckedState: [])
    private var synthGeneration: UInt64 = 0   // speech queue; invalidates renderers being stopped before a fresh start
    private func retireSynth() {
        guard !playbackDisabled else { return }
        guard current != nil || rendering else { return }
        let old = synth, oldQueue = synthQueue
        if let (s, q) = idleSynths.popLast() { synth = s; synthQueue = q }
        else { synth = AVSpeechSynthesizer(); synthQueue = DispatchQueue(label: "turnover.synth") }
        synth.delegate = finishWatch
        stopSynth(old, on: oldQueue, reuseIn: synthGeneration)
    }

    private func stopSynth(_ old: AVSpeechSynthesizer, on oldQueue: DispatchQueue, reuseIn generation: UInt64? = nil) {
        // Its write and stop are serialized on oldQueue. Only after stop returns can the speech queue own it again.
        nonisolated(unsafe) let stopping = old
        oldQueue.async { [self] in
            // Apple's speech framework crashed when the player was freed during a write (22 Nov 2026).
            // This block retains the player and synthesizer even if a preceding write or this stop wedges.
            defer { withExtendedLifetime(self) {} }
            var drained = false
            var reason: NSString?
            let returned = TOCatch({
                stopping.delegate = nil
                drained = stopping.stopSpeaking(at: .immediate) || !stopping.isSpeaking
            }, &reason)
            guard returned, drained else {
                Self.failedSynthTeardowns.withLockUnchecked { $0.append((self, stopping)) }
                onOutputChange?("speech: retained a renderer after its stop failed (\(reason ?? "still speaking"))")
                return
            }
            guard let generation else { return }
            queue.async { [self] in
                guard !isRetired, generation == synthGeneration, idleSynths.count < 2 else { return }
                idleSynths.append((stopping, oldQueue))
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
        guard !playbackDisabled else { return }
        guard let c = current, c.utterance === u else { return }
        endRender(c.state, gen: c.gen)
    }

    private func endRender(_ state: UtteranceState, gen: UInt64) {
        guard !playbackDisabled, !state.renderFinished else { return }
        state.renderFinished = true
        if state.hasWords, gen == generation {
            if state.frames == 0 {
                silentRuns += 1
                if silentRuns >= 2 { silentRuns = 0; freshSynth(because: "two requests gave no sound", cut: false); onVoiceSilent?(state.voice) }
            } else { silentRuns = 0 }
        }
        if current?.state === state { current = nil }
        finishIfDone(state)
        if gen == generation, !state.hasWords || state.frames > 0 { renderNext() }
    }

    /// A short tone, mixed with speech rather than queued behind it (NVDA: tones.beep). 5 ms fades.
    /// A small bell: each note struck and left to fade (a quick attack, an exponential decay, a soft octave above for
    /// warmth), the next note starting while the last still rings. One buffer, so the notes never stutter.
    public func playBell(frequencies: [Double], spacingMs: Int, ringMs: Int, volume: Float = 0.12) {
        queueTone { player in
            let sr = player.format.sampleRate
            let spacing = Int(sr * Double(spacingMs) / 1000), ring = Int(sr * Double(ringMs) / 1000)
            let total = spacing * max(0, frequencies.count - 1) + ring
            guard total > 0, let buf = AVAudioPCMBuffer(pcmFormat: player.format, frameCapacity: AVAudioFrameCount(total)), let data = buf.floatChannelData?[0] else { return nil }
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
            return buf
        }
    }

    public func playTone(frequency: Double, durationMs: Int, volume: Float = 0.25) {
        queueTone { player in
            let format = player.format
            let frames = AVAudioFrameCount(format.sampleRate * Double(durationMs) / 1000)
            guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let data = buf.floatChannelData?[0] else { return nil }
            buf.frameLength = frames
            let fade = min(Int(format.sampleRate * 0.005), Int(frames) / 2)
            for i in 0..<Int(frames) {
                var a = volume
                if i < fade { a *= Float(i) / Float(fade) }
                if i > Int(frames) - fade { a *= Float(Int(frames) - i) / Float(fade) }
                data[i] = a * Float(sin(2 * Double.pi * frequency * Double(i) / format.sampleRate))
            }
            return buf
        }
    }

    /// A tone belongs to this player. A switch may interrupt it before the node starts.
    private func queueTone(_ makeBuffer: @escaping ToneRequest) {
        guard !isRetired else { return }
        queue.async { [self] in
            guard !playbackDisabled else { return }
            let buffer = makeBuffer(self)
            playbackTestHooks?.prepareTone?()
            guard let buffer else { return }
            let schedule = { [self] in
                // A transient tone belongs only to its original output. Leave first admission to speech.
                guard !playbackDisabled, !outputValidation.withLock({ $0.firstBuffer != .admitted && $0.notice != $0.settled }) else { return }
                playbackTestHooks?.scheduleTone?()
                guard !AudioOutput.muted, playbackTestHooks == nil else { return }
                toneNode.scheduleBuffer(buffer)
                play(toneNode)
            }
            if !holdWhileOutputStarts(schedule, speech: nil, keepOnCancel: true) { schedule() }
        }
    }

    /// Speak `text`. With `interrupt`, whatever is playing or queued is dropped
    /// first. `requestedAt` lets the caller pass the originating event's time.
    /// `voice`: this utterance only (another language's voice); nil is the current voice.
    public func speak(_ text: String, interrupt: Bool = true, requestedAt: UInt64 = mach_absolute_time(), voice: String? = nil, rate rateOverride: Float? = nil,
                      pitch: Float? = nil, source: String? = nil,
                      onStart: (@Sendable () -> Void)? = nil,
                      completion asked: (@Sendable (_ finished: Bool) -> Void)? = nil) {
        let request = UnheardRequest(text: text, voice: voice, rate: rateOverride, pitch: pitch, source: source)
        let callbacks = PlaybackCallbacks(onStart: onStart, completion: asked)
        speak(request, interrupt: interrupt, requestedAt: requestedAt, callbacks: callbacks, owner: 0)
    }

    private func speak(_ request: UnheardRequest, interrupt: Bool, requestedAt: UInt64, callbacks: PlaybackCallbacks?,
                       owner: UInt64, carryingSince: SuspendingClock.Instant? = nil) {
        let id = unheard.note(request, interrupt: interrupt, callbacks: callbacks, owner: owner)
        outputHealth.submit(id, hasWords: request.hasWords, interrupting: interrupt, source: request.source, carryingSince: carryingSince)
        let completion: @Sendable (Bool) -> Void = { [unheard, outputHealth] finished in
            unheard.done(id)
            outputHealth.finished(id, heard: finished)
            callbacks?.finish(finished, owner: owner)
        }
        let onStart = callbacks?.startCallback(owner: owner)
        queue.async { [self] in
            guard !isRetired else { completion(false); return }
            let go = { [self] in
                if interrupt { cancelOnQueue() }
                let job = { [self] in
                    render(request.text, requestID: id, requestedAt: requestedAt, voice: request.voice, rate: request.rate,
                           pitch: request.pitch, source: request.source, onStart: onStart, completion: completion)
                }
                waiting.append((job, completion, request.source))
                if !rendering { renderNext() }
            }
            if holdWhileOutputStarts(go, speech: (completion, request.source, interrupt)) { return }
            go()
        }
    }

    // MARK: Speech asked for while a new output comes up

    // A managed player holds speech for transfer. Only a standalone client probes its own nodes on the
    // start queue. Both keep accepting, superseding and cancelling requests on the speech queue.
    private struct OutputWarmup {
        let since = SpeechPlayer.outputClock
        var pendingDevice: (id: AudioDeviceID, chosen: Bool)?
        var configurationNotice = false
        var held: [(run: () -> Void, speech: (completion: @Sendable (Bool) -> Void, source: String?)?, keepOnCancel: Bool)] = []
    }
    private var warmup: OutputWarmup?   // the speech queue's
    private var startingOutput = false
    private static let warmupLimit: TimeInterval = 1.5

    package enum OutputProbeResult: String, Sendable {
        case played = "the speech node played the silent buffer"
        case muted = "audio is muted for testing"
        case timedOut = "silent buffer playback timed out"
        case unavailable = "the speech node could not play the silent buffer"

        package var ready: Bool { self == .played || self == .muted }
    }

    private func beginOutputWarmup(because reason: String, probe: (@Sendable () -> OutputProbeResult)? = nil) {
        guard !playbackDisabled else { return }
        if startingOutput { warmup?.configurationNotice = true; return }
        if warmup == nil { queueWatch.heartbeat() }
        warmup = OutputWarmup(held: warmup?.held ?? [])
        onOutputChange?("speech: holding requests while the speech node starts (\(reason))")
        ensureRunning(reason: reason)
        freshSynth(because: reason)
        startingOutput = true
        outputStartQueue.async { [self] in
            let result = probe?() ?? probeOutput()
            queue.async { [self] in finishOutputProbe(result) }
        }
    }

    private func finishOutputProbe(_ result: OutputProbeResult) {
        startingOutput = false
        guard !playbackDisabled, let w = warmup else { return }
        let ms = Int((Self.outputClock - w.since) * 1000)
        onOutputChange?("speech: output warm-up after \(ms) ms: \(result.rawValue); \(w.held.count) held request(s)")
        if let device = w.pendingDevice { moveStandaloneOutput(device.id, chosen: device.chosen) }
        if startingOutput || playbackDisabled { return }   // another output inherited these requests
        if w.configurationNotice { beginOutputWarmup(because: "the audio configuration changed"); return }
        if result.ready {
            if queueWatch.heartbeat() { endOutputWarmup() }
            return
        }
        if result == .timedOut, engine.isRunning, player.isPlaying {
            // A standalone client has no replacement. At the deadline it can use the node that returned from play.
            endOutputWarmup()
        } else {
            _ = dropHeldSpeech(source: nil)
            warmup = nil
        }
    }

    /// Only the start queue calls this. A stalled framework call is covered by the same watchdog as the
    /// speech queue. Once play returns, even a missing buffer callback has a bounded wait.
    private func probeOutput() -> OutputProbeResult {
        if AudioOutput.muted { return .muted }
        play(player)
        play(toneNode)
        guard !playbackDisabled, engine.isRunning, player.isPlaying,
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(1, bufferFrames)),
              let samples = silence.floatChannelData?[0] else { return .unavailable }
        silence.frameLength = silence.frameCapacity
        samples.update(repeating: 0, count: Int(silence.frameLength))
        let played = DispatchSemaphore(value: 0)
        doing("waiting for the speech node's silent buffer")
        player.scheduleBuffer(silence, completionCallbackType: .dataPlayedBack) { _ in played.signal() }
        guard played.wait(timeout: .now() + Self.warmupLimit) == .success else { return .timedOut }
        // AVAudioPlayerNode also calls its completion when the engine stops and the buffer is unscheduled.
        guard engine.isRunning, player.isPlaying else { return .unavailable }
        presentationLatency.value = engine.outputNode.presentationLatency
        return .played
    }

    private func endOutputWarmup() {
        guard let w = warmup else { return }
        warmup = nil
        for item in w.held {
            if playbackDisabled { item.speech?.completion(false) } else { item.run() }
        }
    }
    /// True when `run` was held for the new output (speech queue). `speech` marks a speech request, which a later
    /// interruption or cancel may drop; tones, pauses and resumes keep their place.
    private func holdWhileOutputStarts(_ run: @escaping () -> Void, speech: (completion: @Sendable (Bool) -> Void, source: String?, interrupt: Bool)?, keepOnCancel: Bool = false) -> Bool {
        if warmup == nil {
            guard queueWatch.holdingPlayback else { return false }
            warmup = OutputWarmup()
        }
        if let s = speech, s.interrupt { _ = dropHeldSpeech(source: nil) }
        warmup?.held.append((run, speech.map { ($0.completion, $0.source) }, keepOnCancel))
        return true
    }
    /// Drops held speech (all of it, or one source's) with completion false; false when nothing is being held for a new output.
    private func dropHeldSpeech(source: String?) -> Bool {
        guard var w = warmup else { return queueWatch.holdingPlayback }
        var dropped: [@Sendable (Bool) -> Void] = []
        w.held.removeAll { item in
            guard let s = item.speech else { return source == nil && !item.keepOnCancel }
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
        var hasWords: Bool { text.contains { $0.isLetter || $0.isNumber } }
    }

    /// 2 Dec 2026 review: Say All stops on a cut completion and advances when a chunk starts. Transfer
    /// both callbacks with the words. A chunk that had already started must advance Say All only once.
    fileprivate final class PlaybackCallbacks: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (owner: UInt64(0), started: false, finished: false))
        private let onStart: (@Sendable () -> Void)?
        private let completion: (@Sendable (Bool) -> Void)?

        init?(onStart: (@Sendable () -> Void)?, completion: (@Sendable (Bool) -> Void)?) {
            guard onStart != nil || completion != nil else { return nil }
            self.onStart = onStart
            self.completion = completion
        }

        func transfer() -> UInt64 { state.withLock { $0.owner &+= 1; return $0.owner } }

        func startCallback(owner: UInt64) -> (@Sendable () -> Void)? {
            guard let onStart else { return nil }
            return { [state] in
                let accepted = state.withLock {
                    guard $0.owner == owner, !$0.started, !$0.finished else { return false }
                    $0.started = true
                    return true
                }
                if accepted { onStart() }
            }
        }

        func finish(_ finished: Bool, owner: UInt64) {
            guard let completion else { return }
            let accepted = state.withLock {
                guard $0.owner == owner, !$0.finished else { return false }
                $0.finished = true
                return true
            }
            if accepted { completion(finished) }
        }
    }

    fileprivate typealias ToneRequest = @Sendable (SpeechPlayer) -> AVAudioPCMBuffer?

    package final class UnheardList: Sendable {
        private static let ordinaryLimit = 8

        fileprivate struct Entry: Sendable {
            let id: UInt64
            let request: UnheardRequest
            let callbacks: PlaybackCallbacks?
            var owner: UInt64
        }

        private struct State: Sendable {
            var next: UInt64 = 0
            var items: [Entry] = []
            var handingOffOutput = false
            var paused = false
            var pauseRevision: UInt64 = 0
            var spokenProgress: (id: UInt64, fraction: Double)?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        fileprivate func note(_ request: UnheardRequest, interrupt: Bool, callbacks: PlaybackCallbacks?,
                              owner: UInt64) -> UInt64 {
            state.withLock { s in
                if interrupt {
                    s.items.removeAll()
                    s.paused = false
                    s.pauseRevision &+= 1
                }
                s.next &+= 1
                s.items.append(Entry(id: s.next, request: request, callbacks: callbacks, owner: owner))
                return s.next
            }
        }
        func done(_ id: UInt64) {
            state.withLock {
                $0.items.removeAll { $0.id == id }
            }
        }
        fileprivate func noteProgress(_ fraction: Double, id: UInt64) {
            state.withLock { s in
                guard !s.handingOffOutput, s.items.contains(where: { $0.id == id }) else { return }
                if let previous = s.spokenProgress, previous.id == id, previous.fraction > fraction { return }
                s.spokenProgress = (id, fraction)
            }
        }
        fileprivate var spokenProgress: Double? {
            state.withLock { s in
                guard let progress = s.spokenProgress, s.items.contains(where: { $0.id == progress.id }) else { return nil }
                return progress.fraction
            }
        }
        @discardableResult
        func clear(source: String? = nil) -> UInt64 {
            state.withLock {
                $0.items.removeAll { source == nil || $0.request.source == source }
                if source == nil {
                    $0.paused = false
                    $0.pauseRevision &+= 1
                }
                return $0.pauseRevision
            }
        }
        func beginOutputHandoff() { state.withLock { $0.handingOffOutput = true } }
        var paused: Bool {
            get { state.withLock { $0.paused } }
            set {
                state.withLock {
                    $0.paused = newValue
                    $0.pauseRevision &+= 1
                }
            }
        }
        func endPause(ifUnchangedSince revision: UInt64) {
            state.withLock {
                guard $0.pauseRevision == revision else { return }
                $0.paused = false
            }
        }
        var hasSpeech: Bool { state.withLock { !$0.items.isEmpty } }

        fileprivate func take() -> (speech: [Entry], paused: Bool, output: Bool) {
            state.withLock { s in
                // An output change replays the whole queue, including speech already playing before the notice.
                // Only recovery from an ordinary stalled queue limits how much old speech to replay.
                let entries = s.handingOffOutput ? s.items[...] : s.items.suffix(Self.ordinaryLimit)
                let speech = entries.map { entry -> Entry in
                    var entry = entry
                    if s.handingOffOutput, let callbacks = entry.callbacks { entry.owner = callbacks.transfer() }
                    return entry
                }
                let transfer = (speech, s.paused, s.handingOffOutput)
                s.items.removeAll()
                s.paused = false
                return transfer
            }
        }
        package var requests: [UnheardRequest] { state.withLock { $0.items.map(\.request) } }
    }
    package let unheard = UnheardList()

    package var silenceSince: SuspendingClock.Instant? { outputHealth.silenceSince }

    /// Each unfinished request restarts from its original text. Its start and finish callbacks follow it once.
    public func carryUnheard(from old: SpeechPlayer, since: SuspendingClock.Instant? = nil) {
        let since = since ?? old.silenceSince
        let carried = old.unheard.take()
        if carried.output, carried.paused { pause() }
        if !carried.speech.isEmpty {
            onOutputChange?("speech: \(carried.speech.count) request(s) the previous player did not finish, said by the fresh one")
        }
        for (n, entry) in carried.speech.enumerated() {
            speak(entry.request, interrupt: !carried.output && n == 0, requestedAt: mach_absolute_time(),
                  callbacks: carried.output ? entry.callbacks : nil, owner: entry.owner, carryingSince: since)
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
        guard !playbackDisabled, !waiting.isEmpty else { return }
        waiting.removeFirst().job()
    }

    private func render(_ text: String, requestID: UInt64, requestedAt: UInt64, voice: String?, rate rateOverride: Float? = nil, pitch: Float? = nil, source: String? = nil, onStart: (@Sendable () -> Void)?, completion: (@Sendable (Bool) -> Void)?) {
        guard !isRetired else { completion?(false); return }
        // The notice can reach the independent route queue after this request passed the hold in speak().
        if queueWatch.holdingPlayback {
            _ = holdWhileOutputStarts({}, speech: ({ completion?($0) }, source, false))
            return
        }
        do {
            let state = UtteranceState(completion: completion)
            state.requestID = requestID
            state.tracksProgress = onStart != nil
            state.source = source
            state.hasWords = text.contains { $0.isLetter || $0.isNumber }
            ensureRunning(reason: "before a render")   // an utterance with no cancel before it waited on a stopped engine (the code review, 17 Oct 2026)
            rendering = true
            // Only a cancel moves the generation on. Moving it for every utterance dropped the buffers of one still
            // rendering when the next was queued: "there," was heard as "comma" alone.
            let gen = generation
            var made = SpeechTiming(requestedAt: requestedAt, firstBufferAt: nil, text: text)
            made.voice = voice ?? voiceIdentifier
            let timing = TimingBox(made)   // the speech queue's
            state.startedAt = Date()
            pending.append(state); noteBusy()
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = voice.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? AVSpeechSynthesisVoice(identifier: voiceIdentifier) ?? AVSpeechSynthesisVoice(language: nil) ?? AVSpeechSynthesisVoice(language: "en-GB")   // (language nil: the system language's voice; a Spanish tester heard English: code review, 16 Oct 2026)
            let wanted = voice ?? voiceIdentifier
            // An external voice's silence is its own: counted as the Mac voice's, two slow starts of the natural voice
            // could swap the Mac voice for Reed (a review, 2 Nov 2026).
            state.voice = wanted.hasPrefix("external:") ? wanted : utterance.voice?.identifier ?? ""
            // A voice that never answers would hold every utterance behind it: after 3 s with nothing, it is done. Not
            // an external voice: it has its own wait, then the Mac voice says it (this ended it first, unsaid).
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.playbackDisabled, state.buffers == 0, !state.renderFinished, !wanted.hasPrefix("external:") else { return }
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
                        guard !self.playbackDisabled, gen == self.generation, state.buffers == 0, !state.renderFinished else { return }
                        self.onExternalFallback?()
                        state.renderFinished = true
                        self.pending.removeAll { $0 === state }; self.noteBusy()
                        self.rendering = false
                        let mac = self.fallbackVoiceIdentifier.isEmpty ? nil : self.fallbackVoiceIdentifier
                        self.render(text, requestID: requestID, requestedAt: requestedAt, voice: mac ?? AVSpeechSynthesisVoice(language: nil)?.identifier ?? "com.apple.voice.compact.en-GB.Daniel", rate: rateOverride, pitch: pitch, source: source, onStart: onStart, completion: completion)
                    }
                }
                doing("external voice render")
                let cancel = external(text, String(wanted.dropFirst("external:".count)), rateOverride ?? rate) { [weak self] pcm in
                    guard let self else { return }
                    guard !self.playbackDisabled else { return }
                    guard let pcm else { self.queue.async { guard !self.playbackDisabled else { return }; if state.buffers == 0 { fallback() } else { self.endRender(state, gen: gen) } }; return }
                    self.deliver(pcm, state: state, gen: gen, timing: timing, onStart: onStart)
                }
                guard let cancel else { fallback(); return }
                externalCancel = cancel
                // A second to start when nothing else is playing; while reading goes on ahead of it, longer, so a long
                // paragraph isn't said in the Mac's voice in the middle of the natural one (18 Oct 2026).
                let ahead = pending.contains { $0 !== state && !$0.done && $0.scheduled > $0.played }
                queue.asyncAfter(deadline: .now() + (ahead ? 8.0 : 1.0)) { [weak self] in
                    guard let self, !self.playbackDisabled, state.buffers == 0, !state.renderFinished else { return }
                    cancel(); fallback()   // the external voice's own cancel, then the Mac voice
                }
                return
            }
            let started = Flag(), onQueue = synthQueue, writingSynth = ObjectIdentifier(synth)
            nonisolated(unsafe) let writer = synth
            nonisolated(unsafe) let toWrite = utterance
            queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.playbackDisabled, !started.isSet,
                      gen == self.generation, ObjectIdentifier(self.synth) == writingSynth else { return }
                self.onOutputChange?("speech: a synthesizer didn't start writing in 1.5 s; left behind")
                self.freshSynth(because: "a write didn't start", cut: false)
                self.endRender(state, gen: gen)
            }
            onQueue.async { [weak self] in
                started.set()
                guard let self, !self.playbackDisabled else { return }   // a write queued before retiring is not started
                self.audioCalls.withLock { $0 += 1 }; writer.write(toWrite) { [weak self] buffer in
                guard let self, !self.playbackDisabled, let pcm = buffer as? AVAudioPCMBuffer else { return }   // retired: the buffer is dropped
                self.queue.async {
                    guard !self.playbackDisabled, gen == self.generation else { return }
                    state.buffers += 1
                    if pcm.frameLength == 0 {
                        // An empty buffer ends a part, not always the utterance: the delegate says when it is done.
                        // Should a voice never say, nothing more arriving within 2 s ends it.
                        let seen = state.buffers
                        self.queue.asyncAfter(deadline: .now() + 2) {
                            guard !self.playbackDisabled, state.buffers == seen else { return }
                            self.endRender(state, gen: gen)
                        }
                        return
                    }
                    guard let out = self.convert(pcm), out.frameLength > 0 else { return }
                    self.applyVolume(out)
                    self.scheduleSpeechBuffer(out, state: state, gen: gen, timing: timing, onStart: onStart)
                }
            } }
        }
    }

    private var externalCancel: (@Sendable () -> Void)?

    /// An external voice's buffer, on its way through the same steps as the Mac voice's: converted, volume, scheduled.
    private func deliver(_ pcm: AVAudioPCMBuffer, state: UtteranceState, gen: UInt64, timing: TimingBox, onStart: (@Sendable () -> Void)?) {
        queue.async {
            guard !self.playbackDisabled, gen == self.generation, !state.renderFinished || state.buffers > 0 else { return }
            state.buffers += 1
            guard pcm.frameLength > 0, let out = self.convert(pcm), out.frameLength > 0 else { return }
            if state.eq == nil { state.eq = SpeechEQ(self.eq, sampleRate: out.format.sampleRate) }
            state.eq?.run(out)
            self.applyVolume(out)
            self.scheduleSpeechBuffer(out, state: state, gen: gen, timing: timing, onStart: onStart)
        }
    }

    private func scheduleSpeechBuffer(_ buffer: AVAudioPCMBuffer, state: UtteranceState, gen: UInt64,
                                      timing: TimingBox, onStart: (@Sendable () -> Void)?) {
        guard !state.done, gen == generation else { return }
        let length = AVAudioFramePosition(buffer.frameLength)
        let first = state.frames == 0
        state.frames += length
        let played: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            queue.async { [self] in
                // A stopped graph returns its queued buffers before its configuration notice arrives.
                guard !playbackDisabled, gen == generation, !state.done, speechNodeIsRunning else { return }
                if first {
                    if state.tracksProgress {
                        unheard.noteProgress(0, id: state.requestID)
                        state.startSample = outputSampleTime().map { max(0, $0 - length) }
                    }
                    onStart?()
                }
                outputHealth.playbackProgress(for: state.requestID)
                state.played += 1
                finishIfDone(state)
            }
        }
        doing("schedule a buffer")
        submitToOutput { [self] in
            if let hooks = playbackTestHooks {
                if let schedule = hooks.playBuffer { schedule(played) } else { played() }
            } else {
                player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in played() }
            }
            state.scheduled += 1
            outputHealth.scheduledFrames(for: state.requestID)
            if first {
                timing.value.firstBufferAt = mach_absolute_time()
            }
        }
        if first, timing.value.firstBufferAt != nil, !playbackDisabled { onFirstAudio?(timing.value) }
    }

    private var speechNodeIsRunning: Bool {
        if let hooks = playbackTestHooks { return hooks.engineIsRunning?() ?? true }
        return engine.isRunning && player.isPlaying
    }

    /// The last measured position in the original reading request, for Say All's stop gesture on main.
    public func progressOfCurrent() -> Double? {
        isRetired ? nil : unheard.spokenProgress
    }

    private func noteProgress(_ state: UtteranceState, sample: AVAudioFramePosition) {
        guard let start = state.startSample, state.renderFinished else { return }
        let elapsed = sample - start
        guard elapsed >= 0, elapsed < state.frames else { return }
        unheard.noteProgress(Double(elapsed) / Double(state.frames), id: state.requestID)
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
        var requestID: UInt64 = 0
        /// The EQ as the utterance's first buffer came, its filters carried from buffer to buffer.
        var eq: SpeechEQ?
        /// For where the reading has got to (say all stopping on a word): the frames scheduled, and the player's
        /// sample time as the first of them started.
        var frames: AVAudioFramePosition = 0
        var startSample: AVAudioFramePosition?
        var tracksProgress = false
        let completion: (@Sendable (Bool) -> Void)?
        init(completion: (@Sendable (Bool) -> Void)?) { self.completion = completion }
    }
    private var pending: [UtteranceState] = []

    private func finishIfDone(_ state: UtteranceState) {
        guard !state.done, state.renderFinished, state.played == state.scheduled, !playbackDisabled else { return }
        // A silent renderer has not delivered these words. Keep the request for recovery or Stop.
        guard state.played > 0 || (!state.hasWords && state.frames == 0) else { return }
        state.done = true
        pending.removeAll { $0 === state }; noteBusy()
        state.completion?(true)
    }

    /// Pause where it is, and carry on from there (VoiceOver's Control; 6 Oct 2026). A cancel ends the pause.
    public var isPaused: Bool {
        if onQueueStuck != nil { return unheard.paused }
        busyLock.lock(); defer { busyLock.unlock() }; return paused
    }
    private var paused = false
    public func pause() {
        guard !isRetired else { return }
        unheard.paused = true
        outputHealth.setPaused(true)
        queue.async { [self] in
            guard !playbackDisabled else { return }
            let go = { [self] in
                if !AudioOutput.muted, playbackTestHooks == nil { player.pause() }
                busyLock.lock(); paused = true; busyLock.unlock()
            }
            if holdWhileOutputStarts(go, speech: nil) { return }
            go()
        }
    }
    public func resume() {
        guard !isRetired else { return }
        unheard.paused = false
        outputHealth.setPaused(false)
        queue.async { [self] in
            guard !playbackDisabled else { return }
            let go = { [self] in
                busyLock.lock(); paused = false; busyLock.unlock()
                ensureRunning(reason: "resuming"); play(player)
            }
            if holdWhileOutputStarts(go, speech: nil) { return }
            go()
        }
    }

    /// Stop now. Sub-buffer: the player node drops what it holds.
    public func cancel() { cancel(preservingProgress: false) }

    package func cancelForKey() { cancel(preservingProgress: true) }

    private func cancel(preservingProgress: Bool) {
        outputHealth.cancel(preservingProgress: preservingProgress)
        unheard.clear()
        queue.async { [self] in if !isRetired, dropHeldSpeech(source: nil) { return }; cancelOnQueue() }
    }

    /// Stop only what `source` said (the pointer's reading), leaving other speech (a notification, typing echo)
    /// alone. Waiting utterances from the source are dropped. What is already rendering or playing can only be
    /// stopped by stopping the player, which drops everything: so it is stopped only when all of it is the source's,
    /// and the other sources' waiting utterances are queued again. If another source's utterance is already playing
    /// or rendering, the source's current utterance finishes (a limitation).
    public func cancel(source: String) {
        outputHealth.cancel(source: source)
        let pauseRevision = unheard.clear(source: source)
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
            // The source is known only on this queue. A later pause/resume may already
            // have published its intent for the replacement while we waited here.
            unheard.endPause(ifUnchangedSince: pauseRevision)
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
        guard !playbackDisabled else { return }
        audioCalls.withLock { $0 += 1 }
        if AudioOutput.muted || playbackTestHooks != nil { return }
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
            let engineDevice = self.engineDevice.value
            let name = Self.stringProperty(engineDevice, kAudioObjectPropertyName) ?? "device \(engineDevice)"
            onOutputChange?("speech: starting playback took \(ms) ms (output \(name); engine running \(engine.isRunning); player rate \(Int(format.sampleRate)) Hz)")
        }
    }

    // MARK: Retirement

    // 22 Nov 2026, issue 350: a player the watchdog replaced was simply dropped, its queue still holding a backlog of 5-second
    // node.play() calls on a wedged engine (twice on 21 Nov, after moving the sound to AirPods Max). When the last of
    // them ended nothing held the player, it was freed while a synthesizer of its own was still writing, and Apple's
    // TextToSpeech framework then retained a freed object (objc_retain, segmentation fault on main). Each stage of
    // teardown retains the player through its last framework call. A blocked call keeps the player alive until it drains.
    // Playback entry points check playbackDisabled before they touch the engine, nodes or synthesizer. A player
    // awaiting replacement also stops playing while speak() and cancel() continue to update its unheard requests.
    // (A flag of its own, not queueWatch's: SpeechPlayer.current retires only the watch of a replaced player, and
    // tests put a swapped-out player back.)
    private static let failedEngineTeardowns = OSAllocatedUnfairLock<[SpeechPlayer]>(initialState: [])
    private let retiredFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var isRetired: Bool { retiredFlag.withLock { $0 } }
    private var playbackDisabled: Bool { isRetired || queueWatch.holdingPlayback }
    /// True once `retire()` has been called (readable from any thread, without the speech queue).
    package var isRetiredPlayer: Bool { isRetired }
    /// Tests only: how many writes, engine starts and node plays this player began (all stay 0 once retired).
    package let audioCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
    /// Tests only: holds the speech queue until `release` is signalled.
    package func blockQueueForTesting(until release: DispatchSemaphore) { queue.async { release.wait() } }
    /// Occupy the current renderer's queue so its real teardown must wait for the work in front of it.
    package func blockSynthForTesting(until release: DispatchSemaphore) {
        queue.async { [self] in synthQueue.async { release.wait() } }
    }
    /// Tests only: runs on the speech queue; the callback is told when it has run.
    package func afterQueueForTesting(_ done: @escaping @Sendable () -> Void) { queue.async { done() } }
    /// Deliver route and configuration notices on the same queue as their system callbacks.
    package func outputChangedForTesting(to device: AudioDeviceID) {
        noteOutputNotice { [self] checked in followOutput(device, chosen: false, checked: checked) }
    }
    package func configurationChangedForTesting(device: AudioDeviceID, sampleRate: Double?, channels: UInt32? = 1) {
        noteOutputNotice { [self] checked in
            checkManagedOutput(device, sampleRate: sampleRate, channels: channels, configurationNotice: true, checked: checked)
        }
    }
    package func blockRouteForTesting(until released: DispatchSemaphore) { routeQueue.async { released.wait() } }
    package func afterRouteForTesting(_ done: @escaping @Sendable () -> Void) {
        notificationQueue.async { [self] in routeQueue.async { done() } }
    }
    package var isAwaitingNewOutputForTesting: Bool { queueWatch.awaitingNewOutput }

    /// A controllable output start on the real queues; tests never require a device switch.
    package func beginOutputWarmupForTesting(probe: @escaping @Sendable () -> OutputProbeResult) {
        queue.async { [self] in beginOutputWarmup(because: "test", probe: probe) }
    }

    /// Called when the owner has put another player in this one's place and will never use this one again (the
    /// watchdog, speechStuck). Idempotent, returns at once and never waits on the speech queue, which may be blocked.
    public func retire() {
        retire(wasPublished: true)
    }

    /// A rejected build owns live device observers, but never rendered speech. Release it after teardown.
    package func discardUnpublishedReplacement() {
        retire(wasPublished: false)
    }

    private func retire(wasPublished: Bool) {
        let first = retiredFlag.withLock { retired in
            guard !retired else { return false }
            retired = true
            return true
        }
        guard first else { return }
        if wasPublished {
            onOutputChange?("speech: this speech player is retired; its audio is being shut down")
        }
        outputHealth.cancel()
        queueWatch.retire()
        wakeQueueWatch.signal()
        queue.async { [self] in shutDown(wasPublished: wasPublished) }
    }

    /// Stop admitting work, remove the listeners and send each engine and synthesizer to its own teardown.
    private func shutDown(wasPublished: Bool) {
        if let w = warmup {
            warmup = nil
            onOutputChange?("speech: output hold ended at retirement after \(Int((Self.outputClock - w.since) * 1000)) ms")
            for item in w.held { item.speech?.completion(false) }
        }
        if startingOutput {
            outputStartQueue.async { [self] in queue.async { [self] in shutDown(wasPublished: wasPublished) } }
            return
        }
        doing("retire: removing listeners")
        let system = AudioObjectID(kAudioObjectSystemObject)
        var defaultAddress = Self.defaultOutputAddress, devicesAddress = Self.devicesAddress
        if let l = outputListener { AudioObjectRemovePropertyListenerBlock(system, &defaultAddress, notificationQueue, l); outputListener = nil }
        if let l = devicesListener { AudioObjectRemovePropertyListenerBlock(system, &devicesAddress, notificationQueue, l); devicesListener = nil }
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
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
        if wasPublished {
            stopSynth(synth, on: synthQueue)
        }
        idleSynths.removeAll()   // pooled synthesizers have already stopped and have no delegate
        // A route callback may already be using the mixer. Wait for that queue to drain before stopping its engine.
        routeQueue.async { [self] in
            quietRecheck?.cancel(); quietRecheck = nil
            queue.async { [self] in stopRetiredEngine() }
        }
    }

    private func stopRetiredEngine() {
        var reason: NSString?
        for (name, stop) in [("player", { [player] in player.stop() }), ("tone node", { [toneNode] in toneNode.stop() })] as [(String, () -> Void)] {
            doing("retire: \(name) stop")
            _ = TOCatch({ stop() }, &reason)
        }
        doing("retire: engine stop")
        if !TOCatch({ engine.stop() }, &reason) {
            Self.failedEngineTeardowns.withLock { $0.append(self) }
            onOutputChange?("speech: retained an engine after its stop failed (\(reason ?? "unknown error"))")
            return
        }
        doing("retired")
    }

    /// A new player with this one's voice, settings and callbacks, for when this one's queue is stuck in Apple's audio
    /// code (its stop or play calls, 19 Oct 2026): TurnOver carries on with the new one and leaves this one behind,
    /// instead of restarting. Reads nothing through the stuck queue.
    public func freshCopy() throws -> SpeechPlayer {
        let fresh = try makeReplacement()
        fresh.inheritSettings(from: self)
        return fresh
    }

    /// Only the audio setup runs on the builder thread. The owner applies its latest settings on main.
    package func makeReplacement() throws -> SpeechPlayer {
        try SpeechPlayer(voice: voiceIdentifier, rate: rate, bufferFrames: bufferFrames,
                         outputDeviceUID: chosenUID, onQueueStuck: onQueueStuck, outputReplacements: outputReplacements)
    }

    /// Apply the current settings and callbacks on main just before publishing, including changes made while building.
    package func inheritSettings(from old: SpeechPlayer) {
        voiceIdentifier = old.voiceIdentifier; rate = old.rate
        volume = old.volume; pitch = old.pitch; eq = old.eq
        fallbackVoiceIdentifier = old.fallbackVoiceIdentifier
        externalRenderer = old.externalRenderer; onExternalFallback = old.onExternalFallback
        onFirstAudio = old.onFirstAudio; onVoiceSilent = old.onVoiceSilent
        onOutputChange = old.onOutputChange; onOutputUnavailable = old.onOutputUnavailable
        let chosen = old.outputDeviceUID
        if chosen != outputDeviceUID { outputDeviceUID = chosen }
    }

    /// A claim on one stalled heartbeat generation. Recovery checks it again after building a replacement, so
    /// a resumed queue, a newer claim or an installed player cannot accept an obsolete result (#155, 28 Oct 2026).
    public struct QueueStall: Sendable {
        public let player: SpeechPlayer
        private let stall: SpeechQueueWatch.Stall
        public var seconds: TimeInterval { stall.seconds }
        package var replacement: SpeechOutputFailure.Replacement { stall.replacement }
        public var outputChange: String? { stall.outputChange }
        public var isStillStalled: Bool { player.queueWatch.isCurrent(stall) }
        /// One thread owns startup and the HAL check. Main admits the candidate before it receives any words.
        package func rebuild(make: @escaping @Sendable (SpeechPlayer) throws -> SpeechPlayer = { try $0.makeReplacement() },
                             mayInstall: @escaping @MainActor @Sendable () -> Bool,
                             install: @escaping @MainActor @Sendable (SpeechPlayer) -> Void) -> Bool {
            guard player.queueWatch.beginBuilding(stall) else { return false }
            let builder = Thread {
                do {
                    if outputChange != nil, !player.waitForReplacementSilence(for: stall) {
                        player.queueWatch.rejectBuild(stall)
                        return
                    }
                    let fresh = try make(player)
                    player.outputHealth.setRouteChecking(true, for: .candidate)
                    let routeMatches = fresh.validateOutputForReplacement(of: player) { isStillStalled }
                    player.outputHealth.setRouteChecking(false, for: .candidate)
                    guard routeMatches else {
                        reject(fresh)
                        return
                    }
                    if outputChange == nil {
                        // A recovered heartbeat should still win until a usable candidate is ready.
                        guard player.queueWatch.beginSilencing(for: stall) else {
                            reject(fresh)
                            return
                        }
                        player.routeQueue.async { player.silenceSpeechForReplacement() }
                        guard player.waitForReplacementSilence(for: stall) else {
                            reject(fresh)
                            return
                        }
                    }
                    // Keep ownership on the builder until main decides. Rejection and final disposal
                    // of a candidate can then never block main in Core Audio teardown.
                    let installed = DispatchQueue.main.sync {
                        guard mayInstall(), takeReplacement(fresh) else { return false }
                        install(fresh)
                        fresh.routeQueue.async {
                            if fresh.outputValidation.withLock({ $0.settled != $0.notice }) {
                                fresh.checkSelectedOutput(configurationNotice: true)
                            }
                        }
                        return true
                    }
                    if !installed { reject(fresh) }
                } catch {
                    let message = "speech: could not start a replacement output (\(error))"
                    if let log = player.onOutputChange { log(message) } else { NSLog("%@", message) }
                    player.queueWatch.rejectBuild(stall)
                }
            }
            builder.name = "turnover.speech.rebuild"
            builder.start()
            return true
        }

        private func reject(_ fresh: SpeechPlayer) {
            fresh.discardUnpublishedReplacement()
            player.queueWatch.rejectBuild(stall)
        }

        package func takeReplacement(_ fresh: SpeechPlayer) -> Bool {
            guard player.replacementSilenceConfirmed else { return false }
            let uid = player.chosenUID
            // Lock only the claim and its validation stamps. No HAL, app callbacks or replay under either lock.
            // The validated route admits the first buffer unless another notice arrives.
            return player.outputValidation.withLock { previous in
                let previousNotice = previous.notice
                return fresh.outputValidation.withLock { output in
                    guard output.matches(previousNotice: previousNotice, uid: uid),
                          player.queueWatch.takeReplacement(for: stall) else { return false }
                    output.settled = output.notice
                    output.firstBuffer = .awaiting
                    fresh.outputHealth.setRouteChecking(false)
                    player.outputReplacements.installed()
                    return true
                }
            }
        }

        fileprivate init(player: SpeechPlayer, stall: SpeechQueueWatch.Stall) {
            self.player = player
            self.stall = stall
        }
    }

    /// Called from the watch thread on an output change or when the speech queue has missed its heartbeat for 4 s. Return true once recovery accepts
    /// the claim; false defers it to the next poll (for example during sleep/wake grace). A tester switched to AirPods
    /// and TurnOver stopped speaking without crashing, until he quit and started it (19 Oct 2026): the log's
    /// last speech line was the switch to the AirPods, then words asked for and no audio, and not even the 4-second
    /// silence check, which runs on the same queue. The likeliest cause is a CoreAudio call on that queue stuck on a
    /// Bluetooth device still connecting (a stuck driver call has stopped every sound before: Teams, 10 Oct 2026).
    /// Nothing can unstick the call; the owner replaces the player or hands reading back to VoiceOver.
    private let queueStuckCallback = OSAllocatedUnfairLock<(@Sendable (QueueStall) -> Bool)?>(initialState: nil)
    public var onQueueStuck: (@Sendable (QueueStall) -> Bool)? {
        get { queueStuckCallback.withLock { $0 } }
        set { queueStuckCallback.withLock { $0 = newValue } }
    }
    private let queueWatch = SpeechQueueWatch()
    private func doing(_ what: String) { queueWatch.noteDoing(what) }
    private let wakeQueueWatch = DispatchSemaphore(value: 0)
    private func outputFailure(at now: SuspendingClock.Instant = .now) -> SpeechOutputFailure? {
        outputHealth.failure(at: now, replacement: queueWatch.replacement)
    }

    package func outputFailureForTesting(at now: SuspendingClock.Instant) -> SpeechOutputFailure? {
        outputFailure(at: now)
    }

    private func watchQueue() {
        let watch = queueWatch, health = outputHealth, queue = queue, wake = wakeQueueWatch
        let t = Thread { [weak self] in
            while true {
                _ = wake.wait(timeout: .now() + (health.isWaiting ? 0.25 : 2))
                guard let self, !watch.isRetired else { return }
                // A managed output change keeps its claim even while the speech queue accepts more requests.
                if !watch.holdingPlayback {
                    queue.async { if self.warmup == nil { watch.heartbeat() } }
                }
                if let failure = self.outputFailure() { self.onOutputUnavailable?(self, failure) }
                guard let stall = watch.claim() else { continue }
                let request = QueueStall(player: self, stall: stall)
                guard let callback = self.onQueueStuck else {
                    watch.complete(stall, accepted: false)
                    continue
                }
                guard request.isStillStalled else { continue }
                if stall.outputChange == nil {
                    self.onOutputChange?("speech: the speech queue missed its heartbeat for \(Int(stall.seconds)) s; last system call: \(stall.doing)")
                }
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
        guard !playbackDisabled else { return }
        guard playbackTestHooks == nil else { return }
        if engine.isRunning { return }
        if onQueueStuck != nil {
            // A managed graph that stopped must stay stopped. Restarting it could make old,
            // discarded buffer callbacks look like playback before its configuration notice arrives.
            routeQueue.async { [self] in followOutputChoice(configurationNotice: true) }
            return
        }
        audioCalls.withLock { $0 += 1 }
        doing("engine start (\(reason))")
        do {
            try engine.start()
            if warmup == nil {
                if !paused { play(player) }
                play(toneNode)
            }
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
        guard !playbackDisabled else { return nil }
        if let sampleTime = playbackTestHooks?.sampleTime { return sampleTime() }
        guard engine.isRunning, player.isPlaying, let time = player.lastRenderTime else { return nil }
        return player.playerTime(forNodeTime: time)?.sampleTime
    }

    /// Kept independent of the renderer's shorter finish/timeout paths: an empty completed utterance must still
    /// reach the four-second deadline. A stuck queue is handled separately by watchQueue.
    private func watchOutput() {
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.isRetired else { return }
            if !self.playbackDisabled, self.warmup == nil {
                let waiting = self.outputHealth.isWaiting
                let reading = self.pending.last { !$0.done && $0.startSample != nil }
                if waiting || reading != nil {
                    let queued = self.pending.contains { !$0.done && $0.scheduled > $0.played }
                    let sample = queued ? self.outputSampleTime() : nil
                    if let reading, let sample { self.noteProgress(reading, sample: sample) }
                    if waiting {
                        self.outputHealth.observePlayback(sampleTime: sample, hasQueuedAudio: queued)
                    }
                }
            }
            self.watchOutput()
        }
    }

    package static func needsNodeStop(changingOutput: Bool, hasScheduledSpeech: Bool) -> Bool {
        changingOutput || hasScheduledSpeech
    }

    private func cancelOnQueue() {
        if isRetired {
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
        guard !queueWatch.holdingPlayback else { return }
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
        // Preserve the running node proven by the silent buffer. An interrupt with no outstanding speech
        // has nothing to flush. Stopping it here used to make the first request pay for a second cold play.
        // While the start queue probes the new output it owns the nodes: a cancel then must not stop the node under
        // it (that would unschedule the silent buffer and fail the probe). Nothing of speech is on the node by then:
        // beginOutputWarmup's fresh synthesizer already cut it (review, 2 Dec 2026).
        if !playbackDisabled, !startingOutput, Self.needsNodeStop(changingOutput: warmup != nil, hasScheduledSpeech: pending.contains { $0.scheduled > 0 }) {
            doing("player stop")
            player.stop()
        }
        if warmup == nil { play(player) }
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
    public var isBusy: Bool {
        if queueWatch.holdingPlayback, unheard.hasSpeech { return true }
        busyLock.lock(); defer { busyLock.unlock() }; return busyCount > 0
    }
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
