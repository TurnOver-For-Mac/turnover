// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import TurnOverAX

package enum SystemVoiceChooser {
    nonisolated private static let settingsBundle = "com.apple.systempreferences"
    private static var navigation: Task<Void, Never>?

    nonisolated package enum PriorWindows {
        case appNotRunning, noWindows(pid_t), keepOpen

        package func canClose(in pid: pid_t) -> Bool {
            switch self {
            case .appNotRunning: true
            case .noWindows(let existingPID): existingPID == pid
            case .keepOpen: false
            }
        }
    }

    static func choose(_ id: String) {
        navigation?.cancel()
        guard let voice = SiriVoices.installed.first(where: { $0.id == id }) else {
            SiriVoices.refresh()
            Speech.speakMessage(String(localized: "Siri voice unavailable. Check Manage Siri voices."))
            return
        }
        if SiriVoice.selected(voice.language, in: SiriVoice.selections) == voice.identifier {
            confirm(voice)
            return
        }
        open(choosing: voice)
    }

    private static func confirm(_ voice: SiriVoice) {
        let before = config.speech.voice
        config.speech.rememberSiri(voice.id)
        if before != config.speech.voice {
            Speech.player.voiceIdentifier = config.speech.voice
            Speech.player.fallbackVoiceIdentifier = config.speech.voice
            Languages.forget()
        }
        config.save()
        SiriVoices.refresh()
        SettingsBridge.speechVoiceChanged()
        Speech.speakMessage(voice.name)
    }

    static func open(choosing target: SiriVoice? = nil) {
        navigation?.cancel()
        navigation = Task.detached(priority: .userInitiated) {
            let priorWindows = target == nil ? .keepOpen : windowsBeforeOpening()
            let didOpen = await MainActor.run {
                guard !Task.isCancelled else { return false }
                guard let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?TextToSpeech"),
                      NSWorkspace.shared.open(url) else {
                    Speech.speakMessage(String(localized: "Open System Settings, Accessibility, then Read & Speak to manage voices."))
                    return false
                }
                return true
            }
            guard didOpen else { return }
            var openedDetails = false
            var openedList = false
            var pressedVoice = false
            var finished = false
            var dismissalPolls = 0
            var settingsPID: pid_t?
            var temporaryWindow: (element: AXUIElement, title: String)?
            for _ in 0..<50 {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let front = NSWorkspace.shared.frontmostApplication,
                      front.bundleIdentifier == settingsBundle else {
                    if settingsPID != nil { return }
                    continue
                }
                if let pid = settingsPID, pid != front.processIdentifier { return }
                settingsPID = front.processIdentifier
                let app = AXUIElementCreateApplication(front.processIdentifier)
                AXUIElementSetMessagingTimeout(app, 0.3)
                func press(_ button: AXUIElement) -> Bool {
                    !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == front.processIdentifier &&
                        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                }
                if finished, let target {
                    guard SiriVoice.selected(target.language, in: SiriVoice.selections) == target.identifier else { continue }
                    // Done can update the preference before its sheet finishes sliding away.
                    if let temporaryWindow, dismissalPolls < 2,
                       temporaryWindow.element.elements(kAXChildrenAttribute).contains(where: { $0.role == "AXSheet" }) {
                        dismissalPolls += 1
                        continue
                    }
                    let closed: Bool
                    if let temporaryWindow,
                       let close = closeButton(in: app, for: temporaryWindow.element, paneTitle: temporaryWindow.title) {
                        closed = press(close)
                    } else {
                        closed = false
                    }
                    await MainActor.run {
                        guard !Task.isCancelled,
                              closed || NSWorkspace.shared.frontmostApplication?.processIdentifier == front.processIdentifier else { return }
                        SettingsBridge.openWindow()
                        confirm(target)
                    }
                    return
                }
                let windows = app.elements(kAXWindowsAttribute)
                guard let window = windows.first(where: { $0.role == "AXWindow" }) else { continue }
                if let owned = temporaryWindow,
                   windows.count != 1 || !CFEqual(owned.element, window) || window.string(kAXTitleAttribute) != owned.title {
                    temporaryWindow = nil
                }
                let sheet = window.elements(kAXChildrenAttribute).first { $0.role == "AXSheet" }
                if let sheet {
                    if openedList, let target {
                        if pressedVoice {
                            guard let selected = findButton("SELECTED_VOICE", in: sheet),
                                  selected.string(kAXDescriptionAttribute) == "Voice, Voice \(target.number)",
                                  let done = findButton(nil, in: sheet, label: "Done") else { continue }
                            guard press(done) else { break }
                            finished = true
                        } else {
                            guard let list = find(in: sheet, role: "AXOutline", label: "Voice List") else { continue }
                            let buttons = list.elements(kAXRowsAttribute).lazy.flatMap { $0.elements(kAXChildrenAttribute) }
                                .flatMap { $0.elements(kAXChildrenAttribute) }
                            guard let button = buttons.first(where: {
                                $0.role == "AXButton" && target.matches(identifier: $0.string(kAXIdentifierAttribute), label: $0.string(kAXDescriptionAttribute))
                            }) else { continue }
                            guard press(button) else { break }
                            pressedVoice = true
                        }
                    } else {
                        // Do not confirm or change a sheet the user already had open.
                        if target != nil && !openedDetails { break }
                        guard openedDetails || findButton("AX_SPOKEN_VOICE.infoButton", in: window) != nil,
                              let voice = findButton("SELECTED_VOICE", in: sheet) else { continue }
                        guard press(voice) else { break }
                        if target == nil { return }
                        openedList = true
                    }
                } else {
                    guard !openedDetails, let info = findButton("AX_SPOKEN_VOICE.infoButton", in: window) else { continue }
                    if priorWindows.canClose(in: front.processIdentifier), windows.count == 1,
                       let title = window.string(kAXTitleAttribute), !title.isEmpty,
                       app.element(kAXFocusedWindowAttribute).map({ CFEqual($0, window) }) == true {
                        temporaryWindow = (window, title)
                    }
                    guard press(info) else { break }
                    openedDetails = true
                }
            }
            if target != nil && !Task.isCancelled {
                await MainActor.run {
                    Speech.speakMessage(String(localized: "Couldn’t confirm the Siri voice. Check the voice and speech language in Read & Speak."))
                }
            }
        }
    }

    nonisolated private static func windowsBeforeOpening() -> PriorWindows {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundle)
        if running.isEmpty { return .appNotRunning }
        guard running.count == 1, let settings = running.first else { return .keepOpen }
        let app = AXUIElementCreateApplication(settings.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)
        // A failed AX read cannot establish that Settings had no window.
        guard let windows = app.attr(kAXWindowsAttribute) as? [AXUIElement], windows.isEmpty else { return .keepOpen }
        return .noWindows(settings.processIdentifier)
    }

    nonisolated package static func closeButton(in app: AXUIElement, for window: AXUIElement, paneTitle: String) -> AXUIElement? {
        guard !Task.isCancelled,
              let windows = app.attr(kAXWindowsAttribute) as? [AXUIElement], windows.count == 1, CFEqual(windows[0], window),
              let focused = app.element(kAXFocusedWindowAttribute), CFEqual(focused, window),
              window.string(kAXTitleAttribute) == paneTitle,
              let children = window.attr(kAXChildrenAttribute) as? [AXUIElement],
              children.allSatisfy({ $0.role != "AXSheet" && $0.role != "?" }),
              findButton("AX_SPOKEN_VOICE.infoButton", in: window) != nil,
              let close = window.element(kAXCloseButtonAttribute), close.role == "AXButton" else { return nil }
        return close
    }

    nonisolated private static func findButton(_ identifier: String?, in root: AXUIElement, label: String? = nil) -> AXUIElement? {
        find(in: root, role: "AXButton", identifier: identifier, label: label)
    }

    nonisolated private static func find(in root: AXUIElement, role: String, identifier: String? = nil, label: String? = nil) -> AXUIElement? {
        var stack = [root]
        for _ in 0..<250 {
            guard !Task.isCancelled, let item = stack.popLast() else { break }
            if item.role == role, identifier == nil || item.string(kAXIdentifierAttribute) == identifier,
               label == nil || item.string(kAXDescriptionAttribute) == label { return item }
            stack.append(contentsOf: item.elements(kAXChildrenAttribute))
        }
        return nil
    }
}
