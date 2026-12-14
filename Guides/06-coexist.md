# TurnOver and VoiceOver

## When VoiceOver speaks

On a new setup from macOS 14.2, VoiceOver stays on. Press **Command Control M** and choose **Apps TurnOver reads** to choose where TurnOver adds navigation.
Switch an app off there to give it back to VoiceOver. **Command Control Slash** does the same thing in the current app.
To choose a voice, open the TurnOver menu, then choose **Tools** and **Open VoiceOver Voice Settings**. VoiceOver Utility also has Detect Languages. TurnOver sends plain text to VoiceOver, so a page’s language
tag cannot force a voice change. Short words and mixed languages can sound different from reading with VoiceOver alone.

For continuous reading in Safari, TurnOver sends text from the browse position. In other apps VoiceOver starts
at its own cursor. Press Control to stop. A braille display follows VoiceOver and may differ from TurnOver’s review position.

If you lose speech, press **Command Control Period** to quit TurnOver. If VoiceOver is off, start it with **Command F5**.
Check that VoiceOver can speak on its own before restarting TurnOver.

## Earlier setups with separate speech

- **Command Control Period** turns TurnOver off and on, from anywhere. TurnOver turns VoiceOver off as it starts and
  back on as it quits, so you are never without speech.
- TurnOver reads password fields and macOS's own prompts (passwords, Touch ID, "Allow" questions) itself. What you
  type into a password field is never spoken or logged: you hear a click or "star" for each
  character, never the character itself. [Privacy and security](privacy-and-security.html) says more.
- If TurnOver stops or gets stuck for more than a few seconds, VoiceOver comes on, and TurnOver starts again.
- Nothing of VoiceOver's is changed: its settings, voices and Activities stay as they are.

## Keeping some apps with VoiceOver

If VoiceOver reads an app better for you, it can keep that app while TurnOver reads the rest. In the app, press
**Command Control Slash**: VoiceOver takes it over, and TurnOver remembers your choice next time. The same key gives
it back to TurnOver. On older setups, the first press turns on **Readers per app**. You can turn it off again under **Settings**, **Screen reader behaviour**.

On older setups, the app list is under **Tools**. With Readers per app on, press **Command Control Comma**, then **A** to cycle through TurnOver in its apps, TurnOver everywhere, and VoiceOver everywhere.

## The swap

Settings, Screen reader behaviour, **TurnOver and VoiceOver swap** is on unless you turn it off. On, one reader comes
on as the other goes off. Off, each has its own switch and neither turns the other on or off, which is for VoiceOver
reading inside a virtual machine such as Parallels. Either way, while VoiceOver is on, TurnOver is quiet.

## CoExist with TurnOver’s own voice

Older settings can keep both readers running with separate voices. In that mode, TurnOver needs permission to quiet
VoiceOver in the apps it reads. Standard VoiceOver speech skips this step. Direct Input can still need audio access.

### Braille

VoiceOver keeps your braille display for as long as CoExist is on, in every app. TurnOver does not drive the display
at all in that time, so there is no TurnOver braille, even in the apps it reads. If you need TurnOver's braille, turn
CoExist off and use the swap above.

### Alerts, passwords and prompts

In an app TurnOver reads, TurnOver reads that app's own alerts and its password fields. What you type into a password
field is never spoken or logged. In an app VoiceOver reads, VoiceOver reads them. TurnOver's watcher for macOS's own
prompts (passwords, Touch ID, "Allow" questions) keeps running while it has stepped back, so for a prompt of that
kind you may hear TurnOver as well as VoiceOver, and a prompt that needs a real key press may need one. If macOS asks
for audio permission while VoiceOver is muted, you may hear nothing.

## The TurnOver menu

Where VoiceOver reads, press **Command Control M** to open TurnOver’s menu. Press **Command Control Comma**, then **S** for Apps TurnOver reads or, on earlier setups with separate speech, the Settings window. Press **Command Control Comma**, then **Down Arrow** to browse the commands. TurnOver hands control back when the menu closes.

### NVDA and JAWS keys where VoiceOver reads

On setups with the Settings window, open **Keyboard** and turn on **NVDA and JAWS keys where VoiceOver reads too**. Use the reader key with N in NVDA style, or with Control Shift J in JAWS style, to open TurnOver’s menu. VoiceOver continues to speak in the app.

- **Switch apps.** Option Tab opens the application chooser. With VoiceOver leading, choose an app in VoiceOver’s Application Chooser. For the Mac app switcher, hold Command, press Tab until you reach the app you want, then release Command. Add Shift while holding Command to go backwards.
- **Edit text.** Control C copies, Control X cuts, Control V pastes, Control Z undoes, and Control A selects all in ordinary editors. Control with Left or Right moves by word. Your usual Command shortcuts also work. Terminal keeps its Control keys. Browsers and Excel keep their own Home and End behaviour.
- **Use Windows shortcuts.** Left Option acts as the Windows key. Option-letter actions work only when TurnOver knows that focus is on a non-editable item; Option E opens Finder, Option R opens Spotlight, Option B reaches the status menus, and Option T reaches the Dock. Control Shift Escape opens Force Quit. Shift F10 and the Application key open a shortcut menu.
- **Browse a web page.** Use H for the next heading, K for the next link, and Shift with either letter to go backwards. Ordinary letters type in an edit field. The reader key with Space switches between browse and focus mode. Escape returns to browsing when the document itself has focus. In JAWS style, the reader key with Z does this too. The reader key with Shift Space toggles single-letter navigation separately.
- **Use browser shortcuts.** Use Control L for the address bar. The Windows Alt D shortcut for the address bar has been removed. While browsing, or when TurnOver confirms focus is on a noneditable control in the browser, F6 also goes to the address bar, F5 reloads, Control D bookmarks the page and Control H opens history. Command D is the browser’s usual bookmark shortcut.
- **Use VoiceOver menus.** When a VoiceOver menu, the rotor or the application chooser opens, use the arrow keys, Return, Escape and letters in that menu. VoiceOver’s own shortcuts, including VO M, VO D and VO Shift M, still work.
- **Recognise an unavailable command.** A low tone means the requested action is unavailable there. Some searches use VoiceOver’s AppleScript control setting. For example, with AppleScript control off, a numbered heading search goes to a heading of any level. Commands that need TurnOver’s own review position or document buffer work when TurnOver reads the app.

With the NVDA Desktop layout, the NVDA key with Up Arrow reads the current line and Down Arrow reads from the
VoiceOver cursor onwards. Add Shift to Up Arrow to hear selected text. Hold Control with the NVDA key and use the
arrows to change VoiceOver’s current speech setting or choose another setting. The NVDA key with End reports the
application’s status bar.

With NVDA Desktop, press keypad Clear to switch between commands and numbers. In command mode, use 7, 8 and 9
for lines, 4, 5 and 6 for words, and 1, 2 and 3 for characters. Hold keypad 0 as the reader key if Insert is
unconfigured. The JAWS Desktop keypad uses its own layout. JAWS with keypad 7 or 9 reads from the start of the
line to the caret or from the caret to the end. JAWS with Shift J or Shift L does the same in a supported editor.
Press the same command again quickly to spell up to 500 characters while the editor and caret stay in place.

In either Laptop layout the keypad starts by typing numbers. If Insert is configured as a reader key, press
keypad Clear until you hear “keypad commands” to enable the NVDA keypad layout for this CoExist session.
Clear switches back to numbers. Physical Control and Option together still invoke VoiceOver’s own commands.

VoiceOver AppleScript control is needed for previous and next character, laptop speech rate changes, page
review, mouse tracking, speech mute and audio ducking.
