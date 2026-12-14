// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Submit a public announcement to the running screen reader without launching it or prompting.
package enum VoiceOverOutput {
    package static func send(_ text: String, to voice: pid_t) -> Bool {
        guard NSRunningApplication(processIdentifier: voice)?.bundleIdentifier == "com.apple.VoiceOver" else {
            return false
        }
        let event = NSAppleEventDescriptor(eventClass: 0x564F4153, eventID: 0x6F757470,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: voice),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: text), forKeyword: AEKeyword(keyDirectObject))
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: 0.45) else {
            return false
        }
        return (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0
    }

    @discardableResult package static func announce(_ text: String) -> Bool {
        let voices = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver")
        guard voices.count == 1, let voice = voices.first else { return false }
        return send(text, to: voice.processIdentifier)
    }
}
