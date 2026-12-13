# Decisions

The choices that are settled, so they are not argued again in every issue, and the things that are parked, so nobody
fixes code that is not live. Each has a date and a reason. To reopen one, open a Discussion and say what has changed.

## Settled

- **Alongside VoiceOver by default** (10 Dec 2026, for build 26, replacing "One reader at a time" of 24 Oct 2026).
  CoExist is the normal setup: VoiceOver stays on and reads most of the Mac, and TurnOver reads the apps it does better
  (a new install starts with eleven; Command Control Comma, then T, switches the reader for the current app). Existing users choose
  once, on one page after updating. TurnOver alone, reading everything with VoiceOver off, stays available: CoExist off in
  Settings, Screen reader behaviour. TurnOver tries to restore VoiceOver if it quits or hangs. The reasons are in docs/coexist-review-2026-12-10.md; the README says the rest under Where TurnOver
  stands.
- **On or off, and that is all, with CoExist off** (22 Oct 2026; since 10 Dec 2026 it holds only with CoExist off,
  see the entry above). TurnOver is on or off; VoiceOver is on or off; TurnOver reads everywhere while it is on. No
  apps labelled for a reader, no switching as apps change, unless the readers-per-app switch is on (Command Control
  Shift T turns it on when it gives an app to VoiceOver, 7 Nov 2026; CoExist turns it on). The two things that relate the readers are in Settings, Screen reader behaviour:
  CoExist, and the swap (TurnOver on when VoiceOver goes off, and off when it comes on). Discussion 46 asked the
  community about the default behind this.
- **The keys follow the reader they are named after** (15 Oct 2026). VoiceOver keys do what VoiceOver's do; NVDA keys
  what NVDA's do; JAWS keys what JAWS's do. Where a key clashes with a Mac shortcut, the Mac shortcut wins. A change
  that alters what an existing key does needs a very good reason (CONTRIBUTING.md, Keep what works).
- **Settings live in the Settings window; the menu holds actions** (21 Oct 2026, NVDA's shape). The menu is This
  app, Settings, Keys, Tools, Help, Support TurnOver, Quit; Command Control M opens it. A new setting gets a control in
  the window, never a menu item.
- **TurnOver's own features live on one layer** (Command Control Comma, then a letter) in every style, so a user
  learns one new thing at a time; new direct keys are rare.
- **App rules go in app modules, not shared code** (PATTERNS.md). A rule that helps one app can silently break
  another; shared code (focus, the lookup, the hand-over, the watchdog, the buffer) changes only with a reason that
  names the apps it was checked in.
- **Larger pull requests for app modules** (28 Oct 2026, Discussion 141). Moving app logic out of the core into app
  modules can come in a few larger pull requests, one purpose each, after the plan is agreed in an issue or a
  Discussion; small related fixes can share a pull request. One change per pull request made that work impractical.
- **Design borrowed, code not** (NOTICE.md). The object model and app modules are NVDA's design; the keys are
  VoiceOver's and NVDA's; no code from either is in the tree.
- **App profiles are data** (20 Oct 2026). Reading rules, labels and keys are written as files.
  The developer build includes the profile tool and a separate, opt-in script host. Script distribution
  remains under discussion in [proposal 321](https://github.com/TurnOver-For-Mac/turnover/pull/321).
- **Feedback through GitHub** (20 Oct 2026): the issue forms, not email.
- **Anything found goes on the list** (22 Oct 2026). A problem or a shortcoming noticed anywhere, in a review, a
  thread, a log or a conversation, becomes a GitHub issue with its evidence, unless it is a small contained fix
  already in hand, which is just done. The list is where work is chosen from; nothing is carried in anyone's head.
  Private matters (a named person, a tester's content) go to the maintainer's own list, never a public issue.
- **Main takes pull requests only** (21 Oct 2026), the maintainer's included, with the build check green. The
  publish script opens one for each sync from the maintainer's tree, and refuses to run over a contributor's merged
  work until it has been ported.

- **In browse mode a letter is always a command** (23 Oct 2026, issue 82): NVDA's way in both styles. A
  field is typed into after Return or Tab has entered it, or after the switch by hand; TurnOver no longer types a
  letter into the field under the reading position, nor resumes typing into a page field that still has the keyboard.

## Parked

Kept in the tree, not live. Each file says so at the top.

- **Speech parity** (SpeechParity.swift): following VoiceOver's rate, volume and pitch. Off since 20 Oct 2026; not
  reliable. Kept for a better attempt.
- **Narrator keys** (Config.swift, Resources/keymaps/narrator.json): the style exists, its table is empty, and K does
  not offer it.
- **The public plugin library and submissions** are paused. Developers can try profiles locally with `turnover-plugin`.
- **An app explorer and fixture comparison** (docs/APP-RECIPES-PLAN.md): planned, not built.

## Open

Fair questions without a ruling yet; Discussions is the place.

- Whether TurnOver should ever aim to stand on its own without VoiceOver.
- Narrator keys: worth building, or two Windows styles are enough.
