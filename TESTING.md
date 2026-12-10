# Testing TurnOver

## Source membership and app records

`build.sh` runs `python3 Tools/check-migration.py --membership-only` and
`python3 Tools/build-app-index.py --check`. Shared Core source files are discovered from their folder; app Swift files
are individually listed in `Package.swift`. The checker rejects missing or duplicate sources, wrong-target membership
and compiled app Tests, Fixtures or Experiments. Other target roots and the custom test runner are unchanged.

`python3 Tools/check-migration.py --self-test` checks these rejection paths and automatic discovery of new Core files.
Direct checker calls select full Xcode when the default command line tools cannot evaluate the manifest. The index
check validates record categories, links and generated output. See [app folders](docs/APP-FOLDERS.md).

For a pure file move, compare source bytes and modes, resolved memberships and named test results; no listening trial
is needed. Keep batch inventories and logs with the review material, rather than adding frozen snapshots to main.
For behavior changes, retain the installed-app and listening checks described below. Verbose test names come from
`turnover-tests -v`, not from the build summary alone.

## Unit tests (every build)

`turnover-tests` (Sources/TurnOverTests) is a plain executable: no XCTest, so it runs with the command line tools alone.
build.sh runs it after compiling and refuses to install if a test fails (`TURNOVER_SKIP_TESTS=1 ./build.sh` to skip).

```bash
swift build -c release --scratch-path ~/Library/Developer/TurnOver/build --product turnover-tests && ~/Library/Developer/TurnOver/build/release/turnover-tests -v
```

`turnover-tests --parallel` runs copies side by side, one per processor (`--parallel 4` for four), as build.sh
does: each copy takes the next test file no copy has taken and runs its tests in order. A test file must not rely on
another file having run first; what several need is set up at the top of main.swift. A copy that crashes prints
its call stack, and the run names the signal, the file and the last test that copy began.

`turnover-tests <word>` runs only the tests whose name contains the word. The files: PureTests.swift (functions
with no application behind them), FixtureTests.swift (objects and views against recorded windows, and the scale
tests on a generated 1,000-row window with call budgets), PolicyTests.swift (the decisions that can leave a blind
user with no reader: who leads, what the speech queue drops, the VoiceOver Activity's archive against a real export;
and every recorded fixture read within a budget), GamesTests.swift (the Steam helper's
line protocol), ControlChannelTests.swift (partial socket writes, slow readers, queued-output limits, concurrent-send deadlines,
disconnects and descriptor reuse),
PluginTests.swift (the parked plugin format, still tested so it does not rot), and
PluginArchiveTests.swift (real ZIPs: entry and expansion limits, misleading size fields, corrupt data, encryption,
outside-file sentinels for malicious paths and links, and cleanup). `turnover-tests archive:` runs the archive
checks without installing a plugin.

The control-channel tests use private socket pairs and package-internal connection setup; they do not connect to
the running reader or bypass its public peer-authentication path. Tiny socket buffers force partial writes and
backpressure. The write-buffer test also supplies interrupted, would-block, zero and fatal write results.

With Insert selected, Input Monitoring is required at startup while Caps Lock is the recovery
modifier: without the physical HID watch TurnOver takes the existing input-unavailable path
and leaves reading to VoiceOver. This permission gate is intentional; an event tap alone
cannot safely implement Caps Lock recovery.

## Keyboard adapter regressions

This is a manual check. Neither build.sh nor GitHub Actions runs these adapters automatically.
After a matching no-install build, run the production keyboard adapters with:

```bash
export TURNOVER_BUILD="$HOME/Library/Developer/TurnOver/build"
python3 Tools/tests/keyboard-adapter-tests.py
```

The harness compiles the actual keyboard callback bodies and replaces OS event posting,
reader output and hardware inputs with recording boundaries. It never starts a tap or reader.
A failure returns nonzero. For Thread Sanitizer, use the same build directory:

```bash
swift build -c debug --sanitize thread --scratch-path "$TURNOVER_BUILD"
TSAN_OPTIONS=halt_on_error=1 python3 Tools/tests/keyboard-adapter-tests.py --tsan
```

For an installed trial, check a known keyboard reconnect, an unidentified keyboard's first
Insert press, Bluetooth sleep or power-off, and ordinary Caps Lock in a direct app before
fallback takes over. Verify number-pad 0 in both keypad modes. Record the keyboard models
and build, without recording device identifiers.

Remembered proof requires the system's physical device ID. Keyboards that supply only a
serial or no ID start with Caps recovery until Insert or usable keypad 0 is observed. TurnOver
stores a SHA-256 digest and observed capability in local app preferences. Duplicate identities
are excluded from reuse. The previous raw-identifier cache is removed instead of imported.
The cache is not logged, spoken or sent.

## Speech recovery (every build)

`turnover-tests 'speech recovery' -v` drives the production queue-watch state with synthetic time: repeated grace
deferrals, resumed heartbeats, stale completions, single recovery ownership and replacement retirement. The
replacement-attempt tests verify that deadline expiry and cancellation reject late builders and main callbacks.
Warning tests run silent system tools, including an explicitly ready child which ignores SIGTERM, to verify the
two-second production wait has a deadline and kills only the owned warning. A separate test backstop prevents a
broken wait from hanging the harness. These tests neither start an audio engine nor interrupt the running reader.

A live listening check remains required before release: normal speech, sleep/wake, and recovery after a simulated
player stall. Name macOS, the voice/output device, keyboard style and reader mode. Passing these tests does not
establish how a real CoreAudio stall or a device handover sounds.

## Privacy regressions (every build)

`turnover-tests privacy -v` exercises typed-key diagnostic masking, braille input and feedback redaction using
synthetic text. Braille tests replay ordinary and password fields, intercept every text/key post, and supply a
test translator; they never type into another app, open the user's logs or disable VoiceOver. The speech sink
checks the private flag on actual typing/deletion echo, rather than relying on empty history with speech off.
The Steam helper's `--self-test` checks its page/element diagnostic formatters too.

Feedback always redacts diagnostic logs, even when speech is included. Consented speech comes from the current
session's history; private typing is excluded there. This also prevents old unmarked braille echo in disk logs
from being exported as speech. Existing logs on disk are not rewritten or deleted by this fix.

Before releasing, check on a real braille display: contracted and uncontracted typing, late-space chords, word
and character echo, and dot-7 deletion of a pending cell in a disposable password field. Use synthetic text;
verify the cell is removed silently and ordinary echo still sounds right. Name the display, USB/Bluetooth,
macOS version and keyboard style. The automated tests do not establish driver delivery during Secure Input or
how speech sounds on hardware.

## Accessibility window search

`turnover-tests "AX window search"` exercises the production reading-order traversal and serial worker with fake
providers: forward/backward order, indexed row neighbours, delayed and cancelled matches, cycle/depth/work limits,
coalesced repeated keys, and completed results cancelled before main can publish them. No live app or reader is changed.
`turnover-tests "AX read scope"` uses replayed public sample elements to check nested/throw cleanup, thread confinement,
typed and legacy cancellation, nested profile action reads, and separate provider-operation/AX-query budgets.
Known transport failures and client backoff must produce incomplete search results; unsupported optional attributes
retain their existing fallbacks.
The deadline is cooperative: an AX call already in flight cannot be preempted, and retains the existing messaging
timeout. The large search stays off main; these tests do not establish live speech, focus-following or app coverage.
Landing on a result, speech presentation and focus-following still perform accessibility work on main; this change
bounds search collection rather than all object navigation or action presentation.

## Braille driver thread (every build)

`bash Tools/tests/braille-thread-test.sh` compiles the real Objective-C bridge with a fake driver which runs its
run loop while waiting. Explicit gates hold a poll, write, blank or unload; main must remain responsive, release
must stay pending, and repeated close requests must share one attempt. Successful release completes on main
only after unload returns YES. An unload NO reports failure and retains the display and driver without retrying.
The test also checks non-nesting, the latest pending frame, idle deallocation and no calls after unload. No real
display, permissions or private frameworks are needed. The test has a fifteen-second failure deadline, removes
its executable on exit, and runs from `build.sh` alongside the unit tests. This tests the additive asynchronous
bridge API; production callers still use the synchronous close while the hand-over policy in issue 160 is reviewed.

## App Store structural diagnostics (issue 166)

`turnover-probe appstore-ax` samples an already-running App Store without activating it, opening a page, performing
an action, changing an accessibility flag or toggling VoiceOver. It emits structural roles, standard action names,
counts, timings and typed query outcomes. It never emits titles, values, identifiers or custom action strings.
There is no labels option. The probe's own log is identified at startup; do not substitute an unrestricted tree dump.
The header distinguishes the VoiceOver enabled flag from process presence. App Store version/build and whether it
is frontmost are metadata; the reader's active state and mute lease are reported as unobserved, never inferred.
The probe reports its own `AXIsProcessTrusted()` result without requesting a permission prompt. An actual
apiDisabled reply stops further queries and reports accessibilityDenied, rather than an empty or completed tree.

Discovery, retained-reference reads and freshly reacquired references share 96 query/configuration admissions,
12 inspected nodes, depth 6, eight elements per array prefix and a 1.5-second cooperative deadline. Depth-first
discovery follows natural container order and skips children of sidebar outlines and terminal controls; skipped
and unvisited branches are reported. Fresh-reference path replay asks for one known child index without recounting
the full array. Each exact
reference gets a 50 ms client messaging timeout; an equal but newly obtained reference needs its own timeout.
The single 250 ms sample gap spends the same deadline. The first provider cannotComplete, apiDisabled or client deferral stops
further queries. Unsupported and noValue remain provider replies, not proof of an empty application tree.

`--direct` explicitly bypasses only this probe process's AXHealth rest, still recording its actual outcome and
spending the same limits. It is diagnostic only. The probe cannot observe the running reader's AXHealth state;
`AppStoreFlatAdapter.diagnose` records typed, structural results in that process, respecting its rest. A shared
CFEqual reference or an unchanged child-index path does not prove stable item identity in a recycled collection.
The in-process sample runs at most once per two seconds, with five query/configuration admissions and a 100 ms
cooperative allowance; it never performs a direct diagnostic bypass. Its sampled child gets its own client timeout.

The deadline cannot preempt an individual accessibility API call, and Apple offers no paginated name-enumeration
API. Name enumeration is one timed call; only its first 64 names are examined directly from the CF array. Names
longer than 128 UTF-16 units are counted and omitted before bridging to Swift. Redacted output records the returned
count. Every summary states that the complete provider tree
has not been established. Run a live probe under a separate process deadline as well; no install is required.
`turnover-tests 'AX diagnostics' -v` checks shared budgets, deadlines and structural output with synthetic data.

## Recorded windows (fixtures)

A fixture is a window's accessibility tree as JSON (Tests/Fixtures/*.json): every element's attributes, the
elements it refers to, the root's ancestors up to the application, and which element had the focus. Record one
from a running application, with the window you want in front:

```bash
~/Library/Developer/TurnOver/build/release/turnover-coretest --record com.apple.TextEdit Tests/Fixtures/textedit-guide.json --limit 3000

The worked example to copy is the Finder test in Sources/TurnOverTests/FixtureTests.swift: /Applications in list
view was recorded as Tests/Fixtures/finder-applications.json (Apple's own content, nothing private), and the test
says what TurnOver should say of it (the view's name, the selected row and its position). Record a window of the
app you are working on the same way, write what you expect, and the test runs on every pull request.
```

In a test, `AXReplay.load(fixture)` serves it: `AXReplay.root`, `AXReplay.focus` and `AXReplay.application` are
`AXUIElement`s that answer like the real ones, and so does every element reached from them, so `ObjectFactory.make`,
`Speech.objectPropertiesSpeech`, the views and the browse mode buffer can be exercised without the application.
Actions and set attributes are recorded (`AXReplay.actions`, `AXReplay.sets`); text questions (string for range, line
for index) are answered from the recorded value.

How it works: Sources/AXReplayShim is a C library that interposes the HIServices functions (dyld's `__interpose`
section); elements whose pid is 900000 or more are answered from the recording, anything else goes to the real
function. dyld honours interposing only in a library loaded at launch, so turnover-tests starts itself again with
`DYLD_INSERT_LIBRARIES` pointing at libAXReplayShim.dylib beside it, and finds the shim's install function by name.

Keep fixtures free of private content: record Apple's own content (Music's Browse page, the App Store, the beta
guide in TextEdit), not mail, chats or documents.

## The key reference in the guides

Guides/09 to 11 (every key, one page per keyboard style) are generated from the command tables, not written:

```bash
~/Library/Developer/TurnOver/build/release/turnover-coretest --keys-reference Guides
```

Run it after any key or style-table change, then `python3 make-guides.py --text "Resources/TurnOver Guide.txt"`, and
commit the result. Keys that belong to a document object (Word's, a web page's) aren't in it; they are described in
Guides/03 and 04.

## Driving the real thing

> The scenarios and the regression pass described below drive a real Mac with your own apps. Read
> [testing/scenarios/README.md](testing/scenarios/README.md) before running them. The unit tests and fixtures above
> need none of this.

The key driver and probes run from ~/Library/Developer/TurnOver/tools (sources: Tools/drivers; t.sh, bt.sh, axshape and
the rest). Browsers are never driven: they're checked by hand.

## The regression pass (before every release)

`testing/scenarios/regression/run.sh` runs every part, or the parts named (`run.sh core layer`). Since 17 Oct 2026 the
parts that matter are the seventeen apps (core, day1, day2, days45), decisions, layer and keys; plugins, the Windows
style and the keypad are parked and their parts are kept only so they still run. Its
live copy is `~/Library/Developer/TurnOver/scenarios/regression/run.sh`; the tools it drives are built into
`~/Library/Developer/TurnOver/tools` from `Tools/drivers`.

Preconditions: the build under test installed as /Applications/TurnOver.app; its welcome closed (the runner refuses
otherwise); the Mac idle for five minutes at the start (then 90 s before each part); the display awake; VoiceOver on
with the Activity in (coexist is the product). The runner turns the `logSpeech` default on for the run (the
scenarios read what was said from the log, which keeps lengths otherwise) and puts it back, quits every app it
opened, and restores the front app on exit, however it ends.

What a stop means (scenario.py's exit codes): 3, the owner is at the keyboard (an idle reset not explained by the
test's own keys or TurnOver's logged hand-over); 4, the app under test is not in front (a cold start over 16 s, a
dialog); 5, a style switch failed; 6, a key was passed through. The log names the part; run that part again.

Every miss is read in TurnOver's log before it is called a regression: most are the test or the app. The known ones:
Xcode's and Script Editor's last row, and Excel's cold-start first key.

## Scenarios (the daily pass as files)

`testing/scenarios/<part>/*.txt` (live copy `~/Library/Developer/TurnOver/scenarios`) describe a run of keys in an app
and what TurnOver must say or which script must run; `tools/scenario.py <file>` runs one with the key driver and
reports each expectation (spoken words masked). The format is at the top of scenario.py. They refuse to run while the
user is at the keyboard.

`tools/privacy-check.sh <feedback.zip> <words>` looks for private words in a feedback report.

## Keyboard readiness and activation

`KeyboardSessionTests` exercises the production lifecycle and main-actor admission without opening real taps or
changing either reader. It covers denied setup, cancellation before run-loop publication, rapid restart waiting for
teardown, stale/duplicate callbacks, failed re-enable, VoiceOver taking over during pending setup with the swap off,
loss of input while core setup is in progress, and bounded ownership of automatic permission-recovery notifications
without suppressing later manual choices. These are state/ownership checks, not real event-delivery tests.

Live checks still need Accessibility denied/granted, Input Monitoring denied/granted, Caps Lock and Control+Option,
swap on/off, Coexist on/off, app changes, rapid toggles and a real failed/re-enabled tap. A valid enabled tap plus
granted input permission does not prove physical HID/Caps Lock delivery (including Karabiner). Non-Coexist and game
handover can still turn VoiceOver off before this activation acknowledgement; issue161 tracks that preflight.

## Accessibility query outcomes

`AXQueryResultTests` checks actual wrapper reads through the replay shim, bounded array slices, enumeration and
embedded batch errors. Synthetic elapsed times exercise the production health admission without delaying an app:
returned AX errors, timeout versus slow-response backoff, skipped provider calls, explicit diagnostic bypass and
legacy optional/error compatibility. A CFNull batch slot has no known AX error; a missing slot is a client decoding
failure. Neither is reported as an invented provider noValue. No live app is read by these tests.

Typed results time and classify a single query; they do not impose a walk deadline or interrupt an in-flight call.
Diagnostic callers must provide their own work limits. Health state belongs to the calling process: a fresh probe
cannot establish whether the separately running reader deferred a read. App Store probe work is tracked in #166.

## Public navigation children prototype (issue 174)

`AXNavigationChildrenTests` compares ordinary and semantic children, provider order, deduplication, authoritative
empty, unsupported count/slice value fallback, transport/backoff, malformed data, cycles and budget cancellation.
`AppStoreNavigationModelTests` drives the actual default builder/model owner with semantic-only public fixtures;
it verifies committed labels/order and refusal to replace a useful page after a cycle or final metadata failure.

The builder allows 2 s for page/sidebar/metadata, 6 s for more/carousel/resolve and 30 s for End's deliberate shelf
loading. End remains long, cancellable worker work. Navigation queries/decoding have finite caps; legacy role,
identity and action helpers outside the charged seam retain their existing limits and cooperative checks. This
prototype does not establish universal responsiveness, VoiceOver-off parity, purchase access or safe live actions.

`AppStoreFirstContentTests` verifies that an initial readable prefix is published before a later empty shelf is
scrolled/materialized. The exact deferred shelf remains next for more/End; provisional screenshot identities,
carousel tails and shelf slots are rolled back. Recorded-provider tests recover following content in order once
and preserve eager materialization when there is no readable prefix. Scroll actions in these tests hit only the shim.

## Bounded application capabilities and overnight regressions (29 Oct 2026)

`turnover-probe capabilities --bundle <bundle>` is metadata-only. The default profile allows 128 admissions,
16 inspected nodes and depth 6. `--system-settings` uses 256/32/depth 9 to sample known Settings structure;
`--extended` uses 512/64/depth 12 with focus ancestry and toolbar/list pruning to reach browser/document content.
All use eight-element prefixes, exact-reference 50 ms timeouts and a two-second cooperative deadline. Run under
a separate parent-process deadline (five seconds in the local trials). Clipping, skipped branches and returned
errors remain explicit; no result claims the complete provider tree. No text, labels or arbitrary identifiers
are emitted, no application is activated and no accessibility flag or action is written by this command.

`turnover-probe tv-structure` takes no arguments and inspects only an already-running TV app. It shares the
extended profile's limits and additionally compares focused/main/focus-owner window references, Sidebar
selection membership, Home/Search row and first-cell roles/actions, and settable selection/focus attributes.
Only the exact public names Sidebar, Home and Search are recognized; arbitrary labels, identifiers and custom
action strings are suppressed. Selection membership is definitive only for a complete sampled selection array.
No selection/focus/action/flag write is attempted. Use a separate five-second process deadline. This helps
distinguish an ineffective activation from stale extraction; advertised settable support does not prove a change.

The nine TV sidebar cases in `MediaWorkTests` exercise actual Enter/selection, unchanged and empty content,
ordinary-refresh publication, newer-key ownership, idempotent verified selection, wrong/malformed membership,
reparented/reused rows, native window changes and the unchanged default cell-press strategy. The fixture bridge
accepts bounded replay-only element-array writes so selected rows read back through the real provider protocol.
The installed trial still needs native Home/Search selection and audible content checks. A cached already-open
page whose native selection no longer agrees is conservatively refused; it is not permission to accept a new
sidebar title with an unverified old body.

`MediaWorkTests` also exercises effective global/per-app item-detail verbosity and ordering through actual media
announcements. `MediaShelfReadinessTests` exercises the TV-only optional early shelf read (150 ms scheduling,
250 ms cooperative work allowance), unchanged/expired early replies retaining the original same-position
500 ms settling point, overlap retirement, one completion, queued navigation and newer immediate input,
page/window/session changes, and the unchanged default media policy. The normal settled read retains its
existing work allowance. The optional budget is not a provider-loading timeout or proof of end of content.
Cold/slower-provider errors and general slow-network completion still need live evidence; AXHealth is honored.

## iPhone Mirroring route diagnostic (29 Oct 2026, issue 191)

`turnover-probe iphone-mirroring` takes no arguments and requires an already-running Mirroring app and the
probe's own Accessibility trust. It does not request a grant. It compares actual focus, focused/main windows,
focus ancestry, ordinary/visible/navigation child routes, and five public hit tests per focus/window frame.
The shared allowance is 512 queries including exact-reference timeout setup, 64 nodes, depth 12, eight-element
prefixes and a two-second cooperative deadline. Use a separate six-second process deadline. Geometry is used
only for reads, never logged or used to send input. The command reads no images, labels or identifiers, writes
no flags and performs no UI actions. Rejected arguments are not logged.

The focused element also receives five public text-parameter probes at index zero or range `(0, 1)` when it is
not explicitly protected or a secure text field. Those reads can return text; only its stored length and type
are reported. An unavailable protection attribute means unknown protection. No text content, selections or
coordinates enter the report. Empty children, unsupported reads, provider errors and client limits stay distinct.

On Mirroring 2.1 / macOS 27.2 (26B118), a user-confirmed connected session returned an AXUnknown focus, zero
children on all three routes, an empty native group at all ten hit points, and noValue from the five advertised
text parameters. The probe was trusted, Mac VoiceOver was off, and the sample completed without clipping.
An earlier VoiceOver-on inspection also lacked phone controls. These are sampled-state observations, not proof
of every possible Mirroring state or a working adapter. Separate paired-device developer diagnostics are not
part of this command, and a readable tree alone would not establish successful activation or audible reading.

## Word module ownership

`WordModuleIsolationTests` exercises registered Word policies, announcement timing, hint precedence, native
spelling-menu delegation and the actual repeated formatting-report command with another app's provider.
`FormattingFeedbackTests` checks that shortcut ownership follows the module, not a bundle-name comparison.
The existing page-reading tests remain registered; the caret-boundary tests below are also registered in main.swift.

`python3 Tools/check-app-boundaries.py` runs in every build and rejects Word implementation dependencies and
bundle-based behavior selection in Core/Views. `--self-test` checks rejected dependencies, allowed inventory and
hook calls, and comments/string handling. This supplements Swift's checks while Apps still share TurnOverCore.
See [Word module ownership](docs/WORD-MODULE-ISOLATION.md) for the installed-app listening checklist.

## Word native boundaries (29 Oct 2026)

`WordCaretBoundaryTests` intercepts keys/audio and exercises the actual inherited caret paths and registered
Word policy. It verifies sound-only suppression, retained haptics/key retries, other-app defaults, and owned
table/review edges. It never opens Word or a private document. The native system sound still needs a listening
trial with the actual key and Word/macOS version recorded.

The registered overnight suites exercise real owners/providers through public or synthetic fixtures:
`WordPageReadingTests` (current page ranges and window changes), `MailMessageReadingTests` (editable siblings),
`TerminalUnicodeTests` (complete graphemes), `SafariReplyTests` (late Find/tab replies), `MediaWorkTests`
(serial ownership, unique selection and actual native windows), and `SystemSettingsModuleTests` (part resolution,
fresh focus/dialog guards, verified fallback and typed bounded labels). These do not establish audible speech
quality, physical keyboard delivery, every live app page or VoiceOver-on parity. Record those checks separately.
