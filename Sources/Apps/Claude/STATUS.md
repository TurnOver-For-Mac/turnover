# Claude

- Bundle id: com.anthropic.claudefordesktop
- Support: Not assessed
- Effort: Module
- Being worked on: Unclaimed
- Checked: 30 October 2026; source inventory only; no recorded task assessment.

## Findings

The module handles reply announcements and conversation reading. Since 11 December 2026, coming back from another app to a conversation left in browse mode keeps the reading place, though Claude puts the keyboard in its Prompt ([ReadingReturn](../../Core/BrowseMode/ReadingReturn.swift)); unit tests only, not yet tried live. Use a public sample conversation to check a completed reply, older messages and movement into the composer.

## Evidence

[App implementation](ClaudeAppModule.swift). Record the tested tasks and setup here when assessing support.
