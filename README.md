# TurnOver

A free, open-source screen reader for the Mac, designed to work alongside VoiceOver.

TurnOver handles reading and navigation in your apps while VoiceOver can speak in your usual voice.
You can switch the reader for the app in front and TurnOver remembers your choice.

TurnOver started with writing in Microsoft Word. VoiceOver shortcuts are the default. NVDA Keys and JAWS Keys
are available as optional plugins. Laptop and full-size keyboards work with all three styles.

## The deal: a spare-time project

TurnOver is made by one blind developer, in spare time, and given away under the GPL. It works, and it's what I use
every day. But:

- **It's provided as-is.** No warranty, no support promise, no roadmap commitment.
- **Requests are welcome, and weighed, not queued.** Replies may take a week or two, or not come at all.
- **Fixes are the fastest way to get something changed.** See [CONTRIBUTING.md](CONTRIBUTING.md).

## Supporting TurnOver

If TurnOver is useful to you and you'd like to help cover its running costs, there's
[Ko-fi](https://ko-fi.com/oliverkennett), a one-off or monthly tip with no account needed; TurnOver's menu has Support
TurnOver, which opens it. GitHub Sponsors is coming once GitHub has approved the project's profile.

## Installing

Download the latest build from the [releases page](https://doll-eye.github.io/turnover-updates/). It runs on macOS 14
or later, on Apple silicon and Intel Macs. Move TurnOver to Applications and open it; a welcome explains the two
permissions macOS asks for (Accessibility and Input Monitoring). TurnOver updates itself. Every build is also on the
[releases page](../../releases), newest first, so you can go back to an earlier one if the newest breaks something:
download it, replace the app, and skip the newer one in TurnOver's menu, About and updates, Updates.

The [guides](https://doll-eye.github.io/turnover-updates/guide.html) cover getting started, the keys, reading, the
apps, the keyboard styles and troubleshooting.

The two keys to remember:

- Press **Command Control Comma**, then M for the menu, J for JAWS keys, V for VoiceOver keys, or N for NVDA keys.
  T switches the reader for this app, H opens the guides and C copies the last thing TurnOver said.
  Choose Settings in the menu to open the Settings window. Press Command Control Comma, then Down Arrow to browse the commands.
- **Command Control Period** turns TurnOver off and on, from anywhere.

## Reporting a problem

Use the [issue form](../../issues/new/choose). Say what you were doing, what happened and what you expected. TurnOver's
menu has Send feedback under Tools, where you can mark a problem or save a report to attach. The log never keeps what
you type, and you can choose whether the report includes what was read.

## Building it yourself

You need a Mac with Xcode 27 installed (the macOS 27 SDK; the command line tools alone aren't enough). The finished
app runs on macOS 14 or later.

```bash
git clone https://github.com/TurnOver-For-Mac/turnover.git
cd turnover
./build.sh --no-install
```

That compiles everything, runs the unit tests, and leaves TurnOver.app in ~/Library/Developer/TurnOver/build. Plain
`./build.sh` also installs it as /Applications/TurnOver.app and restarts it, replacing the TurnOver you have. Without a
signing certificate the app is signed ad hoc; macOS then asks for Accessibility and Input Monitoring again, because
the permissions belong to a signature.

The tests are a program of their own (`swift test` isn't used); `./build.sh --no-install` runs them, and so does:

```bash
~/Library/Developer/TurnOver/build/release/turnover-tests -v
```

A fork that publishes its own builds must change `SUFeedURL` and `SUPublicEDKey` in Resources/Info.plist: otherwise its
copies offer TurnOver's own updates.

## Developing

The loop is: edit, `./build.sh --no-install` (compiles everything and runs the unit tests, a minute or two; SwiftPM
rebuilds only what changed), then `./build.sh` to install the result as /Applications/TurnOver.app and restart it, and
read the newest log in ~/Library/Application Support/TurnOver/logs. The log is the main instrument: every key, what
was said (as lengths, never the words) and every event, with timings.

Don't run it with `swift run turnover`: TurnOver needs its app bundle (Info.plist, the helpers, the Settings app and
Key helper inside it, and a code signature the permissions are tied to), so a bare executable starts half-blind and
misbehaves. `turnover-coretest` (built with everything else) exercises the text and object layers against a running
app without speaking; TESTING.md has the rest.

## Where TurnOver stands

The next release uses **CoExist** by default for new installations on macOS 14.2 or later. TurnOver handles
ordinary apps. VoiceOver handles System Settings, VoiceOver Utility, the login and lock screens, and macOS
security prompts TurnOver recognizes. When TurnOver reads, it uses VoiceOver's speech and follows its voice and
language settings. TurnOver can speak on its own if VoiceOver speech is unavailable. Updating keeps your existing
setup and app choices.

Press Command Control M to open the TurnOver menu. Choose Tools, then Open VoiceOver Voice Settings to change
the voice. Press Command Control Slash to hand the app in front to VoiceOver or give it back to TurnOver.

The [roadmap](PUBLIC-ROADMAP.md) covers keyboard styles, the plugin library and planned work.
See the [project decisions](docs/DECISIONS.md) for the reader defaults and upgrade policy.

## Finding your way around the code

The [source map](Sources/README.md) groups shared Core code, reusable Views, Apps, System integration and investigation records.
The [app index](Sources/Apps/README.md) links app implementations and their support records. App modules live under
`Sources/Apps` and still compile in TurnOverCore. See [working with app folders](docs/APP-FOLDERS.md) for source,
record and test boundaries.

- [docs/HOW-A-KEY-BECOMES-SPEECH.md](docs/HOW-A-KEY-BECOMES-SPEECH.md): the story of one key press, from the event
  tap to the voice, with the log line for each step. Start here.
- [docs/HOW-FOCUS-BECOMES-AN-OBJECT.md](docs/HOW-FOCUS-BECOMES-AN-OBJECT.md): how an app's focus change becomes
  something spoken, and where a rule for one app goes.
- [docs/LOG.md](docs/LOG.md): how to read a TurnOver log, the main instrument.
- [docs/DECISIONS.md](docs/DECISIONS.md): what is settled, what is parked, what is open.
- [ARCHITECTURE.md](ARCHITECTURE.md): the map from each mechanism to its files and tests.
- [TESTING.md](TESTING.md): the unit tests, recorded windows (fixtures) and the key driver.
- [PATTERNS.md](PATTERNS.md): how Mac apps misbehave for screen readers, and TurnOver's answers.
- [AI-CONTRIBUTOR.md](AI-CONTRIBUTOR.md): give it to your AI assistant with an app's name, and it helps you make
  TurnOver work better with that app, from first look to pull request.
- [MODULE-GUIDE.md](MODULE-GUIDE.md): writing an app module, from claiming the app to a pull request; and asking for a
  building block when the module needs something from the core.
- [Plugin guide](PLUGIN-GUIDE.md) for app profiles written as data, including a recorded TextEdit exercise.

The design borrows NVDA's object model (objects, text ranges, app modules, global plugins) and VoiceOver's keys. It
contains no code from either; see [NOTICE.md](NOTICE.md).

## Licence

TurnOver is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License
as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.
See [LICENSE](LICENSE). Copyright 2026 Oliver Kennett and contributors.

The released builds are signed and notarised by the project. Copies built by others are theirs, not the project's.
