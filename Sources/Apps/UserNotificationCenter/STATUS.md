# UserNotificationCenter

- Bundle id: com.apple.UserNotificationCenter
- Support: Partial
- Effort: Module
- Being worked on: muamel1, [#558](https://github.com/TurnOver-For-Mac/turnover/issues/558)
- Checked: 30 December 2026; developer build of source a197b9c with this module, macOS 27.3.1, NVDA keyboard style, VoiceOver off, Keyboard navigation on. One "quit unexpectedly" alert, by a TurnOver user.

## Findings

This agent draws macOS's own alerts, such as the one shown when an app quits unexpectedly. Up and Down read the alert's text and buttons, but the keyboard focus stayed on the window, so Return on Ignore opened the app again. The module gives the focus to the button or checkbox the arrows reach. In a real alert the user went from Report to Ignore with Up Arrow and pressed Return: the alert closed and the app did not open again.

Not tested: Keyboard navigation off, which the first report may have had; privacy prompts; an alert behind another app; the Mac keyboard style. In the published build two presses of Return on a focused button that was probably Ignore left an alert open, and the cause is not known (see issue 352).

## Evidence

[30 December findings and scope](Experiments/2026-12-30-arrow-focus.md).

[App implementation](UserNotificationCenterAppModule.swift). [How to check it by hand](Tests/README.md).
