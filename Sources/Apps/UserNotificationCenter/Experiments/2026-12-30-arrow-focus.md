# Arrow keys and the keyboard focus in alerts

- Being worked on: muamel1, [#558](https://github.com/TurnOver-For-Mac/turnover/issues/558)
- Contributors and tools: A TurnOver user's report; Claude Code read the log and wrote the module.
- Date and setup: 30 December 2026; TurnOver 2.0 (build 25.3), macOS 27.3.1 (26C91), NVDA keyboard style, VoiceOver off. Module written on source a197b9c.
- Review point: When someone tries it with Keyboard navigation off.
- Status: Worked in one real alert with Keyboard navigation on.

## Question

Why does pressing a button reached with the arrows in a "quit unexpectedly" alert do something else, and can a module fix it?

## Method

The user described the problem. TurnOver's log of their attempts was read beside the source. No key was pressed in the alert by a tool.

## Result

Observed in the log: Up and Down ran `dialog_line_downArrow` and `dialog_line_upArrow`. Return then logged "Return goes on as it is (the focus is on AXWindow)". Three times the last line read before Return was, by its length and place in the alert, Ignore, and the app was launched again within half a second.

Also observed: once, the arrows went on reading the alert while Right Arrow, Return and Space reached the application behind it.

From the source: `Dialog.moveLine` moves TurnOver's own place and not the focus. `SystemPrompts.returnGoesOn` sends Return as Space only when a button that is not the default has the focus.

Listening trial, the same day, in the installed developer build. The system setting AppleKeyboardUIMode was 1 when the problem was first looked at and 3 at the trial, so Tab moved between the buttons and each alert opened with the focus on Report.

- First alert: the user reached the button with Tab, and Return closed the alert. This does not test the module's focus.
- Second alert, arrows only: Down stayed on Report, the last line. Up said Ignore; the module's request for the focus returned 0 and macOS reported the button focused 6 ms later, which was not said again. Return went on as Space, the alert closed, and the app did not open again.
- Published build 25.3 in between: with a button focused, Up and Down said nothing. Return twice went on as Space on a button that was probably Ignore, and the alert stayed open. The cause is not known.

Not tested: Keyboard navigation off, privacy prompts, an alert behind another app, and the Mac keyboard style.

## Evidence

[The module](../UserNotificationCenterAppModule.swift) and `userNotificationCenterTests` in Sources/TurnOverTests. The log holds private content and is not included. Related: issue 352.

## What would justify another attempt

If an alert refuses the focus, the log line "alert: focus to the … the arrows reached" followed by "the focus is on AXWindow" on Return would show it. The next route is a building block.

## Decision

Offer the module for review, with the untested cases named.
