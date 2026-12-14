# What's coming to TurnOver

TurnOver is free and open source, made in spare time. This is what's being worked on and what people have asked
for. Requests are weighed, not queued, and there are no dates or promises: things arrive when they're solid, and
sooner if someone sends a fix. To ask for something, use the idea form on GitHub (Send feedback in the TurnOver menu
opens it).

## TurnOver alongside VoiceOver

The next release defaults to CoExist on new installations on macOS 14.2 or later. TurnOver handles reading
and navigation in ordinary apps using your VoiceOver voice and language settings. VoiceOver handles System Settings,
VoiceOver Utility, the login and lock screens, and macOS security prompts TurnOver recognizes. TurnOver can use its
own speech when VoiceOver speech is unavailable. Updating keeps your existing setup and app choices.
Command Control Slash switches the app in front between readers and remembers the choice.

## Keyboard styles

VoiceOver shortcuts are the default. NVDA Keys and JAWS Keys are optional plugins you can install offline.
Laptop and full-size keyboard layouts are part of TurnOver and work with all styles.

## App profiles and the plugin library

An app profile can supply reading rules, keys and labels as data. The public source includes a profile format,
developer tools and a TextEdit example. The installer supports a signed catalogue. Public submissions are paused
while the project works out how to review and distribute profiles.

The [recorded TextEdit exercise](https://github.com/TurnOver-For-Mac/turnover/blob/main/PLUGIN-GUIDE.md#try-an-app-profile-with-textedit)
walks through changing a label and testing it locally.
Sandboxed plugin scripts are an opt-in development feature. The separate
[plugin scripts proposal](https://github.com/TurnOver-For-Mac/turnover/pull/321) is under review.

## Next

- **Trackpad parity.** The trackpad already drives TurnOver in its apps. Next, every gesture behaving as it should for
  your keyboard style: VoiceOver's Trackpad Commander in the Mac style, NVDA's touch gestures in the Windows style.
- **Apple's own apps, one at a time.** Pages and Numbers first, then Preview, Photos, Calendar, Contacts, Reminders
  and Keynote, and on through the rest. Finder comes later. System Settings stays with VoiceOver.

## Soon

- **A key mapping manager**: every command by category with its keys; add, change or remove
  keys; clashes with VoiceOver's or NVDA's keys pointed out; hybrids of the styles, saved as profiles; a quick switch
  between profiles, or a profile that comes on by itself for an app, as VoiceOver's Activities do.
- **A verbosity manager**: the order in which an item's pieces are said, and which are said at all, set per app.
  In Mail, for example, subject first, then sender, then the time, or any order you like; the same for lists in
  other apps.
- **VoiceOver AppleScripts on keys.** Running existing VoiceOver AppleScripts from a shortcut is a separate
  request from the plugin scripts proposal.
- **Sounds one by one.** Each of TurnOver's sounds on or off, or your own; positional sound with an off switch.
- **The rotor in text:** moving by formatting (bold, italic), sentence, line and paragraph.
- **Tables in TextEdit:** moving cell by cell with the keys.
- **Finder's icon view:** each item's position ("3 of 12").
- **Safari:** landing on the page where VoiceOver does.
- **A backup braille translator.** TurnOver uses the braille tables that come with macOS. A translator built into
  TurnOver, liblouis (the one NVDA uses), will take over by itself if a macOS update ever changes them, so contracted
  braille and typing on the display keep working.

## Later, asked for

- **Reset, backup and restore:** reset keys, settings or everything; back up to a file and restore it.
- **Word:** arrows inside table cells with several lines.
- **Google Docs, Sheets and Slides:** the Windows style's cursor keys everywhere in them.
- **Image descriptions** on more web pages.
- **Arabic typing** read back in every browser and editor.
- **NVDA's** progress bar beeps, review modes, setting table headers by hand, maths, annotation
  details and magnifier.
- **VoiceOver's** interactive tutorial, caption and braille panels, and the keypad's last keys.
- **Steam's Windows games** under CrossOver, in TurnOver's Steam support.

## Asked for, suited to plugins one day

- **ChatGPT and Codex:** the apps read cleanly, quick keys both ways.
- **Microsoft Excel:** row and column announcements as you move.
- **iPhone Mirroring.**
- **Music, TV and Podcasts:** more beyond what TurnOver reads now.
