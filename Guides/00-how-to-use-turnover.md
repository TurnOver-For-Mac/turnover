# How to use TurnOver

On a new setup with macOS 14.2 or later, VoiceOver speaks and handles braille. TurnOver adds navigation in selected apps.
Your VoiceOver voice stays with you as you move between apps. Existing setups can keep their earlier reader and keyboard choices.

This page is the short tour. Each section links to the guide that goes into detail.

## Three things to remember

1. Press **Command Control Comma**, then M for the TurnOver menu or H for these guides. Press Command Control Comma, then Down Arrow to browse the commands.
   **Command Control M** also opens the menu.
2. **Command Control Period** turns TurnOver off and on, from anywhere. Off, VoiceOver reads as usual.
3. Press **Command Control Slash** to change who navigates the current app. TurnOver remembers your choice.

Everything else is the keys of the screen reader you already know. See [The TurnOver layer](the-turnover-layer.html).

## Keeping some apps with VoiceOver

If VoiceOver reads an app better for you, it can keep that app while TurnOver reads the rest. In the app, press
**Command Control Slash**: VoiceOver takes it over, and TurnOver remembers your choice. The same key gives it back
to TurnOver.

Choose **Apps TurnOver reads** in the TurnOver menu to review your choices.
On older setups, look under **Tools**. See [TurnOver and VoiceOver](coexist.html).

## Choose your keys

VoiceOver keys are built in. Find **NVDA Keys** and **JAWS Keys** under **Plugins**, then **Plugin library**.
See [Keyboard styles](keyboard-styles.html) for how to install one. Press **Command Control Comma**, then **V** to return to VoiceOver keys.

- **VoiceOver keys** (the Mac style). [Every key](keys-voiceover.html). VO is Control and Option together (or Caps
  Lock); VO arrows move, VO Space presses, VO Shift Down goes into things, VO U is the rotor.
- **NVDA keys** (the Windows style). [Every key](keys-nvda.html). Caps Lock is the NVDA key; Caps Lock L reads
  the line, Caps Lock A reads to the end, Caps Lock F7 lists the links and headings, H and K jump by heading and link
  on a web page.
- **JAWS keys**. [Every key](keys-jaws.html). JAWS's laptop layout: Caps Lock U, I and O for lines, J, K and L for
  words, Caps Lock Z for the virtual cursor, Caps Lock F6 and F7 for the lists.

The style changes which keys you press, never what TurnOver can do. [Keyboard styles](keyboard-styles.html) explains the
differences and how the three fit on a Mac keyboard.

## Reading

Arrow through text, documents, web pages and messages; say all reads to the end and stops where you were. In a web
page or a message, single letters jump by heading, link, button or form field, and Return or Space presses. See
[Reading and say all](reading-and-say-all.html).

## The apps

TurnOver reads every app. For the ones people use most, it adds keys and reading of its own: Mail, Messages and
WhatsApp, Word and Excel, Safari, Music, Podcasts, Calendar, Pages, Numbers, Keynote, Terminal, Steam and more.
Each app's own keys are listed at the end of the key pages, and described in [The apps](the-apps.html). An app that
VoiceOver does better can stay VoiceOver's: Command Control Slash.

## When something isn't read well

- **Screen recognition** (Command Control Comma, then R) reads a window from the screen itself, for apps that tell the
  Mac nothing about their windows.
- **Plugins** teach TurnOver an app: its names for things, its keys, what to read. Anyone can write one, as data, no
  programming needed, and share it. See [Plugins](plugins.html).
- **Give the app to VoiceOver** with Command Control Slash.

## Help and problems

- **Keyboard help** reads what each key does. With VoiceOver keys, press **VO K**.
- **Commands Help** lists the keys that work where you are. With VoiceOver keys, hold **VO** and press **H** twice. In any style, press **Command Control Comma**, then **Slash**.
- **Something wrong:** [Troubleshooting and feedback](troubleshooting-and-feedback.html). Reports go through GitHub,
  where everyone can see and help with them.
- **What TurnOver does with your data:** [Privacy and security](privacy-and-security.html).

TurnOver is free and open source, made in spare time. The code, the plugins and the ways to help are at
github.com/TurnOver-For-Mac/turnover.
