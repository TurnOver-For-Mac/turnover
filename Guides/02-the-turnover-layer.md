# The TurnOver layer

TurnOver keeps its own commands behind one key, so it never takes a shortcut away from your apps: press
**Command Control Comma**, hear "TurnOver", then press a letter. It works in every app, including ones VoiceOver reads.

## The letters

| Letter | What it does |
|---|---|
| M | The TurnOver menu |
| S | Apps TurnOver reads, or the Settings window on older setups |
| T | Switches the app in front between TurnOver and VoiceOver, and remembers it (also straight away: Command Control Slash) |
| D | Direct: every key goes straight to the app in front and neither TurnOver nor VoiceOver says anything there, for a game or app that speaks for itself. Command shortcuts (Command Tab, Command Q) still work. D again to leave; remembered |
| A | Who reads: TurnOver in its apps, TurnOver everywhere, or VoiceOver everywhere |
| W | Requests TurnOver support for the app in front |
| J | Switches to JAWS keys when the JAWS Keys plugin is installed |
| V | Switches to VoiceOver keys |
| N | Switches to NVDA keys when the NVDA Keys plugin is installed |
| H | This guide |
| I | Describes the picture under TurnOver's cursor |
| C | Copies the last thing TurnOver said to the clipboard |
| G | Trackpad gesture control on or off (experimental) |
| R | Screen recognition: reads a window from the screen itself |
| Slash | Every shortcut that works where you are, in a list; Return runs one |

Press Command Control Comma, then Down Arrow to browse the commands. Press Return to run one. Escape, or three seconds with no letter, cancels.

## Practise the shortcuts

Command Control M opens the TurnOver menu. Choose **Help**, then **Practise the shortcuts**. TurnOver offers this guided practice once to new and upgrading users. You can replay it from the same menu. VoiceOver reads the tour. Practising leaves your app and keyboard choices alone.

In the practice, press **Command Control M** to browse a safe menu with Up and Down Arrow. Press Escape to move on. Press **Command Control Comma** to open the TurnOver layer, then Down Arrow to explore its list. Press Escape to continue.

Press **Command Control Full Stop** (Period) twice to practise turning TurnOver off and back on everywhere. Press **Command Control Slash** twice to practise giving one app to VoiceOver, then back to TurnOver. The examples include falling and rising sounds.

Outside a practice list or overlay, Escape leaves the tour. Outside practice, Command Control Slash switches the current app's reader and remembers your choice.

## Command Control Period

A single press turns TurnOver off or on everywhere. A small helper called TurnOver Key listens for it from login.

## The TurnOver menu

- **This app** controls who reads the app in front and lists that app’s commands.
- **Apps TurnOver reads** chooses which apps use TurnOver. On older setups, look for **Settings** and the app list under **Tools**.
- **Plugins** opens the library and the controls for installed plugins.
- **Tools** opens VoiceOver’s voice settings, lets you choose a keyboard layout and controls whether TurnOver opens at login. Send feedback and force quit are also here. Older setups have Copy VoiceOver settings here and a separate **Keys** menu.
- **Help** opens the guides and includes About TurnOver, updates, and **Privacy and permissions** on setups that use VoiceOver speech and switch readers by app.

In the menu, Right or Return opens a submenu or changes a setting; on a number (rate, volume) Left turns it down.
Settings that restart TurnOver change only with Return.

## Sounds

On older setups that have the Settings window, **Sounds** includes **Whose sounds** and lets you add sounds of your own.

A sound set is a folder with one audio file for each thing TurnOver can sound, such as a boundary, pressing an item, a menu opening or a page finishing loading. The file's name, without its ending, says which event it is for, for example `boundary.wav`. Wav, aiff, aif, caf, m4a and mp3 files all work.

- **Open the sound sets folder:** a button beside the choice. It shows the folder, in Application Support, TurnOver, Sound Sets, and makes it if it is not there yet.
- **Make a starter set:** a button beside the choice. It makes a new folder, "My sounds" (then "My sounds 2" and so on), holding TurnOver's own sounds as wav files under the right names, and a "Read me.txt" that lists every event's file with a line about what it is.
- **Choosing a set:** every folder in the Sound Sets folder is listed in "Whose sounds" by its name, after VoiceOver's and TurnOver's. The list is read again each time the Sounds pane opens.

Replace any file with your own, keeping the name. Delete a file to get TurnOver's own sound for that event. A file with nothing in it means silence for that event. A file TurnOver cannot play counts as missing. To share a set, zip its folder; whoever you send it to unzips it into their Sound Sets folder. If a chosen set's folder is removed, TurnOver's own sounds play.
