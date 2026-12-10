# TurnOver and VoiceOver

TurnOver is a second screen reader for the Mac, a choice beside VoiceOver. One reader speaks at a time, as on every
other computer: while TurnOver is on, it reads everything and VoiceOver is off; turn TurnOver off and VoiceOver is
back. You choose which you use, and how often you switch.

## What to expect

- **Command Control Period** turns TurnOver off and on, from anywhere. TurnOver turns VoiceOver off as it starts and
  back on as it quits, so you are never without speech.
- TurnOver reads password fields and macOS's own prompts (passwords, Touch ID, "Allow" questions) itself. What you
  type into a password field is never spoken or logged: you hear a click or "star" for each
  character, never the character itself. [Privacy and security](privacy-and-security.html) says more.
- If TurnOver stops or gets stuck for more than a few seconds, VoiceOver comes on, and TurnOver starts again.
- Nothing of VoiceOver's is changed: its settings, voices and Activities stay as they are.

## Keeping some apps with VoiceOver

If VoiceOver reads an app better for you, it can keep that app while TurnOver reads the rest. In the app, press
**Command Control Shift T**: VoiceOver takes it over, and TurnOver remembers your choice next time. The same key gives
it back to TurnOver. The first press turns on **Readers per app**, in Settings, Screen reader behaviour, where you can
turn it off again.

The list of VoiceOver's apps is under Tools in the TurnOver menu, where you can also remove one. With Readers per app
on you can also choose a mode: TurnOver everywhere except your VoiceOver apps (the usual one), TurnOver only in its
own apps, or VoiceOver everywhere.

## The swap

Settings, Screen reader behaviour, **TurnOver and VoiceOver swap** is on unless you turn it off. On, one reader comes
on as the other goes off. Off, each has its own switch and neither turns the other on or off, which is for VoiceOver
reading inside a virtual machine such as Parallels. Either way, while VoiceOver is on, TurnOver is quiet.

## CoExist (experimental)

CoExist is an older way of working, kept as an experiment and off unless you turn it on (Settings, Screen reader
behaviour, Experimental). Changing it restarts TurnOver. It needs macOS 14.2 or later; on earlier versions TurnOver works
the usual way.

### Who reads what

With CoExist on, VoiceOver stays on all the time. TurnOver reads the apps given to it, and VoiceOver reads the rest.
In an app TurnOver reads, VoiceOver is silenced at the sound level so you hear one voice; in every other app VoiceOver
speaks as it always does. Which apps TurnOver reads depends on the mode you choose (see Keeping some apps with
VoiceOver). Command Control Shift T changes the reader for the app in front.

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

### The TurnOver menu

Where VoiceOver reads, press **Command Control Comma** and then **M** to open TurnOver's menu. The same layer has S
for settings, T for the reader, D for Direct and A for the reading mode; any other key reads you the list. Some of
its commands, such as the menu, borrow TurnOver for a moment and then hand back. An app's own plugin commands are not
in the list where VoiceOver reads.

### NVDA and JAWS keys where VoiceOver reads

With the NVDA or JAWS keyboard style, TurnOver still turns those keys into VoiceOver's own where VoiceOver reads. It
covers the NVDA key (Caps Lock or Insert) with the commands that have a VoiceOver twin, the reading keys, browse
mode's single letters as Quick Nav, and the Windows key's chords: Option R for Spotlight, a lone Command for the menu
bar, and keys for Notification Centre, Control Centre and Force Quit. The NVDA key with N opens TurnOver's menu. A chord with
no VoiceOver twin is swallowed and may do nothing, without a word. VoiceOver does all the reading, and TurnOver's own
review keys, buffers and app commands need TurnOver to be the reader.

A macOS or VoiceOver update could change how CoExist behaves. Please report anything odd.
