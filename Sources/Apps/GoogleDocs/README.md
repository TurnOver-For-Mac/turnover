# Google browser editors

[GoogleDocs.swift](GoogleDocs.swift) supports Google Docs, Sheets and Slides hosted in a browser. It recognizes editor URLs and typing targets, checks for the service's screen reader support, and speaks what Google adds to its live region, without Google's echo of each typed key: Safari posts each addition as an announcement, and Chrome reports a change with no text, so TurnOver reads the region's new children. It plugs in as a web integration ([docs/BUILDING-BLOCKS.md](../../../docs/BUILDING-BLOCKS.md)), which also makes Chrome's and Firefox's typing target, a group to accessibility, echo typing like a text field. Dated source comments describe the observations behind this route.

## Browser records

Record support as browser tasks under [Safari](../Safari/STATUS.md) or [Chrome](../Chrome/STATUS.md). This website integration has no native Mac app bundle identifier.

## Checks

Use a public sample document. Record the browser and version, which Google editor, its screen reader support setting, TurnOver's keyboard style and focus mode, and what typing, caret movement and selection announce. Check each editor separately. Keep private document text out of fixtures and logs.
