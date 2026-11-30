# Pages

- Bundle id: com.apple.Pages
- Support: Not assessed
- Effort: Module
- Being worked on: Unclaimed
- Checked: 30 October 2026; source inventory only; no recorded task assessment.

## Findings

The module also loads for the older iWork bundle ID, com.apple.iWork.Pages (Pages 14.5 is one), registered beside com.apple.Pages (25 Nov 2026). In Pages 14.5 on macOS 26.7.3 (27 Nov 2026, by ear, then the live AX tree): a table's line reads "Table 1, 5 rows, 4 columns". VO-Shift-Down there said "no items inside", because Down Arrow leaves the caret at the very end of the text, after the table's placeholder, and Pages gives that end an empty line of its own. The module now finds the line as the reading does (by the last character at the end). Going into the table with this change has not been heard yet.

The module handles body-text focus, headings and table navigation. Use a sample document to read across pages, jump between headings and navigate a table.

## Evidence

[App implementation](PagesAppModule.swift). Record the tested tasks and setup here when assessing support.
