// SPDX-License-Identifier: GPL-3.0-or-later
// voiceover-quiet: keeps VoiceOver's sound from the speakers while TurnOver reads.
//
// How: macOS (14.2 and later) lets a program "tap" another program's audio. A tap can be set to mute that program's
// sound for as long as the tap runs. This helper taps one program, VoiceOver (com.apple.VoiceOver), sets the tap to
// mute, and runs it through a private audio device. The callback signals that the device is running
// and leaves the audio buffers untouched.
//
// 10 Dec 2026: start the tap unmuted so VoiceOver can read a recording permission prompt. TurnOver sends
// "prepare <generation>", waits for "prepared <generation>" after the first audio callback, then sends
// "on <generation>" to commit the mute. The helper reads back the live tap's mute behavior before acknowledging it.
// TurnOver sends "still <generation>" every second to renew the three-second lease. Expiry or a change in VoiceOver's
// process discards the tap. "off", "quit" and pipe closure also discard the tap. A bare "off" reply acknowledges
// "off"; TurnOver ends a helper that does not acknowledge in time (10 Dec 2026, the CoExist audit).
//
// voiceover-quiet --self-test checks it can find its way round Core Audio, without silencing anything.
//
// MIT licence. Copyright (c) 2026 Oliver Kennett.
import Foundation
import CoreAudio
import AudioToolbox
import AppKit

let voiceOverID = "com.apple.VoiceOver"

private func aggregateSettings(tapUID: String) -> [String: Any] {
    [
        kAudioAggregateDeviceNameKey: "TurnOver: VoiceOver quiet",
        kAudioAggregateDeviceUIDKey: "com.turnover.voiceover-quiet." + UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        // With true, an idle tapped process gave no callbacks in four seconds on macOS 27.2.1
        // (11 Dec 2026, #511). Start the device clock even while VoiceOver is silent.
        kAudioAggregateDeviceTapAutoStartKey: false,
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
    ]
}

final class Quiet {
    private enum Phase {
        case waiting(DispatchSourceUserDataOr)
        case prepared
        case muted
    }

    private struct Session {
        let generation: UInt64
        let pid: pid_t
        let description: CATapDescription
        let tap: AudioObjectID
        let device: AudioObjectID
        let proc: AudioDeviceIOProcID
        var phase: Phase
        var renewedAt = ContinuousClock.now
    }

    private var session: Session?
    private var latestGeneration: UInt64?
    private let leaseDuration = Duration.seconds(3)

    func still(_ generation: UInt64) {
        checkLease()
        guard session?.generation == generation, case .muted = session?.phase else { return }
        session?.renewedAt = .now
    }

    func checkLease() {
        guard session != nil else { return }
        checkLease(voiceOverPid())
    }

    private func checkLease(_ pid: pid_t) {
        guard let session else { return }
        let expired = ContinuousClock.now - session.renewedAt >= leaseDuration
        guard pid != session.pid || expired else { return }
        stop()
        if pid == session.pid, case .waiting = session.phase {
            say("failed \(session.generation) no audio callback")
        } else {
            say("off \(session.generation)")
        }
    }

    func status(_ token: String) -> String {
        let pid = voiceOverPid()
        checkLease(pid)
        if case .muted = session?.phase { return "status \(pid) on \(token)" }
        return "status \(pid) off \(token)"
    }

    func mute(_ generation: UInt64) -> String? {
        guard let session, session.generation == generation, case .prepared = session.phase else {
            return "failed \(generation) no matching prepared tap"
        }
        checkLease()
        guard self.session?.generation == generation else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        // Keep the original, unmuted creation description untouched, even if the HAL retained it.
        var description = CATapDescription(stereoMixdownOfProcesses: session.description.processes)
        description.uuid = session.description.uuid
        description.name = session.description.name
        description.isPrivate = session.description.isPrivate
        description.muteBehavior = .mutedWhenTapped
        let status = withUnsafePointer(to: &description) {
            AudioObjectSetPropertyData(session.tap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
        guard status == noErr else {
            stop()
            return captureFailure(generation, "mute", status)
        }

        // A successful write doesn't establish that the running tap took the change.
        // Core Audio returns a retained description, independent of our request.
        var liveDescription: Unmanaged<CATapDescription>?
        let descriptionSize = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        var size = descriptionSize
        let readStatus = withUnsafeMutablePointer(to: &liveDescription) {
            AudioObjectGetPropertyData(session.tap, &address, 0, nil, &size, $0)
        }
        guard readStatus == noErr else {
            stop()
            return captureFailure(generation, "read mute", readStatus)
        }
        let appliedDescription = liveDescription?.takeRetainedValue()
        guard size == descriptionSize, appliedDescription?.muteBehavior == .mutedWhenTapped else {
            stop()
            return "failed \(generation) tap did not confirm mute"
        }
        checkLease()
        guard self.session?.generation == generation else { return nil }
        self.session?.phase = .muted
        self.session?.renewedAt = .now
        return "on \(generation)"
    }

    private func captureFailure(_ generation: UInt64, _ stage: String, _ status: OSStatus) -> String {
        // The HAL documents !hog as lack of permission. Generic errors and
        // timeouts cannot distinguish a refusal from a problem with the device.
        let outcome = status == kAudioDevicePermissionsError ? "denied" : "failed"
        return "\(outcome) \(generation) \(stage) \(status)"
    }

    private func voiceOverPid() -> pid_t {
        NSRunningApplication.runningApplications(withBundleIdentifier: voiceOverID).first?.processIdentifier ?? 0
    }

    func prepare(_ generation: UInt64) -> String? {
        if let latestGeneration, generation <= latestGeneration {
            return "failed \(generation) stale preparation"
        }
        latestGeneration = generation
        stop()
        let pid = voiceOverPid()
        guard pid != 0 else { return "failed \(generation) VoiceOver isn't running" }
        guard let process = audioProcess(pid) else { return "failed \(generation) VoiceOver has no sound yet" }
        let description = CATapDescription(stereoMixdownOfProcesses: [process])
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "TurnOver: VoiceOver quiet"
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        defer { if session == nil, tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) } }
        guard status == noErr else { return captureFailure(generation, "tap", status) }
        guard tap != kAudioObjectUnknown else { return "failed \(generation) tap ID missing" }
        var uidAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        status = withUnsafeMutablePointer(to: &uid) { AudioObjectGetPropertyData(tap, &uidAddress, 0, nil, &size, $0) }
        guard status == noErr else { return captureFailure(generation, "tap UID", status) }
        var device = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregateSettings(tapUID: uid as String) as CFDictionary, &device)
        defer { if session == nil, device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) } }
        guard status == noErr else { return captureFailure(generation, "device", status) }
        guard device != kAudioObjectUnknown else { return "failed \(generation) device ID missing" }

        // 10 Dec 2026: AudioDeviceStart can return before the device delivers audio. Use the callback
        // as the readiness signal and let the main queue continue to handle cancellation and expiry.
        let readiness = DispatchSource.makeUserDataOrSource(queue: .main)
        readiness.setEventHandler { [weak self] in self?.becameReady(generation) }
        readiness.activate()
        defer { if session == nil { readiness.cancel() } }
        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { _, _, _, _, _ in
            if !readiness.isCancelled { readiness.or(data: 1) }
        }
        defer { if session == nil, let procID { AudioDeviceDestroyIOProcID(device, procID) } }
        guard status == noErr else { return captureFailure(generation, "IO proc", status) }
        guard let procID else { return "failed \(generation) IO proc missing" }
        status = AudioDeviceStart(device, procID)
        defer { if session == nil { AudioDeviceStop(device, procID) } }
        guard status == noErr else { return captureFailure(generation, "start", status) }
        guard voiceOverPid() == pid else { return "failed \(generation) VoiceOver changed" }
        session = Session(generation: generation, pid: pid, description: description, tap: tap,
                          device: device, proc: procID, phase: .waiting(readiness))
        return nil
    }

    private func becameReady(_ generation: UInt64) {
        guard session?.generation == generation else { return }
        checkLease()
        guard case .waiting(let readiness) = session?.phase else { return }
        readiness.cancel()
        self.session?.phase = .prepared
        self.session?.renewedAt = .now
        say("prepared \(generation)")
    }

    func stop() {
        guard let session else { return }
        self.session = nil
        if case .waiting(let readiness) = session.phase { readiness.cancel() }
        AudioDeviceStop(session.device, session.proc)
        AudioDeviceDestroyIOProcID(session.device, session.proc)
        AudioHardwareDestroyAggregateDevice(session.device)
        AudioHardwareDestroyProcessTap(session.tap)
    }

    /// VoiceOver's Core Audio process, by its process id.
    private func audioProcess(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var p = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let r = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &p, &size, &object)
        return r == noErr && object != kAudioObjectUnknown ? object : nil
    }
}

func say(_ s: String) { try? FileHandle.standardOutput.write(contentsOf: Data((s + "\n").utf8)) }   // never the raising write: TurnOver may have gone

if CommandLine.arguments.contains("--self-test") {
    // Check the production settings without starting recording or asking for audio permission.
    let settings = aggregateSettings(tapUID: "self-test")
    guard settings[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false else {
        print("voiceover-quiet self-test: the aggregate must start while VoiceOver is silent")
        exit(1)
    }
    // Core Audio answers, and a process lookup works (this helper's own), without silencing anything.
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var p = getpid(); var object = AudioObjectID(kAudioObjectUnknown); var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let r = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &p, &size, &object)
    print(r == noErr ? "voiceover-quiet self-test: all passed" : "voiceover-quiet self-test: Core Audio said \(r)")
    exit(r == noErr ? 0 : 1)
}

let quiet = Quiet()
// Commands from TurnOver, read off the main thread and acted on on it.
Thread.detachNewThread {
    while let line = readLine() {
        let fields = line.split(whereSeparator: \.isWhitespace)
        DispatchQueue.main.async {
            let command = fields.first?.lowercased()
            switch (command, fields.count) {
            case ("still", 2): if let generation = UInt64(fields[1]) { quiet.still(generation) }
            case ("off", 1): quiet.stop(); say("off")
            case ("quit", 1): quiet.stop(); say("off"); exit(0)
            case ("status", 2): say(quiet.status(String(fields[1])))
            case ("prepare", 2), ("on", 2):
                guard let generation = UInt64(fields[1]) else { say("error invalid generation"); return }
                if command == "prepare" {
                    if let reply = quiet.prepare(generation) { say(reply) }
                } else if let reply = quiet.mute(generation) {
                    say(reply)
                }
            default: say("error unknown \(line)")
            }
        }
    }
    // TurnOver has gone (its end of the pipe closed): VoiceOver heard, and the helper ends.
    // 10 Dec 2026, the CoExist audit: the main thread may be held inside a Core Audio call (the mute readback), and
    // then a cleanup queued behind it never runs. Give it two seconds, then end the process from here: the tap
    // and its private device belong to this process and go with it.
    let stopped = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { quiet.stop(); stopped.signal() }
    if stopped.wait(timeout: .now() + 2) == .timedOut { _exit(0) }
    exit(0)
}
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in quiet.checkLease() }
RunLoop.main.run()
