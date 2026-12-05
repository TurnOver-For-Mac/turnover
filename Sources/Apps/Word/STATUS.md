# Microsoft Word

- Bundle id: com.microsoft.Word
- Support: Partial
- Effort: Module
- Being worked on: Unclaimed
- Checked: 30 October 2026; developer build of 22.4 source 0ed2ab4; Mac and Windows keyboard styles. Setup limits are in the evidence.

## Findings

Crossing pages, checked in Word on macOS 27.2 with the VoiceOver keyboard style (2 and 4 Dec 2026, an eight-page sample document, through the plugin tool's key trial; the owner by ear with the VoiceOver, NVDA and JAWS styles): the page is said once and before the reading, by line, character and word, forwards and back, with TurnOver's Go to page and Word's own Command-Page Up and Down (which said nothing before), and when selecting with Shift and the arrows by character and line, growing and shrinking. Right over the paragraph mark ending a page says "new line" and the next Right "page 5, P", as VoiceOver does. A selection across pages is read whole: each page's area gives only its own part of it.

The scenario sent sample typing keys in a scratch document, then verified character/review-command dispatch. A separate Windows-style scenario verified previous-sentence dispatch with nonempty speech, next-sentence dispatch and a comment response. This grade covers the stated document-navigation checks. Exact spoken text, page-boundary reading, reflow, selection and the boundary-sound change were not validated by these assertions.

## Evidence

[30 October regression results and scope](Experiments/2026-10-30-regression.md).

[App implementation](WordAppModule.swift).

[Module responsibilities and verification](../../../docs/WORD-MODULE-ISOLATION.md). The module, document,
spelling, tables, text ranges and scripting bridge have separate source files; this does not change the dated
support evidence above.
