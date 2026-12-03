# Finish report in the chat: decision

Demo: `docs/demos/finish-report.html` (round 1; scenarios Typical, Clean finish, Failed, Three at once).

## Picked: C, "One-line row"

Picked by the project owner, round 1, 2026-12-02.

Why: the full session summary in every chat message is too noisy. A finish should be one line people can scan, with the detail one click away.

```
[*] Oak bark and leaf…        +4,812 −903  ✓  2 notes  3:32 PM  ⌄
[*] Fix flaky wind sway test        +42 −17  ✓          3:41 PM  ⌄
[*] Couldn't finish · Migra…  +610 −288   ✕  1 note   3:55 PM  ⌄
```

Clicking a row opens, attached underneath: the result sentence, the notes (caveats), the file bars, "Claude Code · folder · N min" with Open, and the source line ("From Claude Code · folder. Based on its report; not independently verified.").

## Rejected

- Today (three posts per finish): every caveat and source line always on screen; three finishes fill the window.
- A, "One card, folds open": calmer, and keeps the result sentence visible, but still about five lines per finish.
- B, "Headline, show more": smallest change, but still three posts per finish.

## Build

- One post per finish instead of three. Today the finish arrives as the `ReportReelCard` (`Sources/Serein/ReportReelCard.swift`), the `SessionFinishesCard` row (`Sources/Serein/SessionStatusViews.swift`), and the text from `CompletionExplanation.text` (`Sources/SereinCore/CompletionExplanation.swift`), posted from `Sources/Serein/SessionStatusTexts.swift`.
- `CompletionExplanation.text` joins outcome, caveats and source into one string. Keep them apart (outcome, caveats, source) so the row can count notes and the fold can lay them out.
- New row view: Claude Code icon, title (one line, tail truncation), `+added −removed`, a tests mark (✓ / ✕), an "N notes" chip when there are caveats, the time, and a chevron. A failed finish puts "Couldn't finish" in the danger colour before the title.
- Fold state per message, kept when the chat re-renders or scrolls.
- States to cover: clean finish (no notes chip), caveats, failed, no tests, no file changes (hide the figures), several finishes in a row, light and dark.
- Row height about 38, radius 12, 430 wide like the other posts; the fold is attached under the row with the same border.

## Built (2026-12-02)

- `Sources/Serein/FinishReportRow.swift`: the row and its fold; open rows kept in `FinishReportFolds` (not saved across launches).
- `CompletionExplanation.Parts` splits the report into outcome, notes and source; the message keeps the whole text for copying and search, and `AgentMessage.report` (`FinishReport`) carries the parts.
- `ReportReelCard(bare: true)` draws the figures, bars and media inside the fold.
- Width is the reply width (560), not 430: at 414 the titles cut off after a dozen letters.
- Not built: the red "Couldn't finish" word. No signal says a turn failed as a whole; the row shows failed tests (✕) and the notes count instead.
- Unchanged: the "Session finished" card for finishes with no report (already one row each), and older saved reports, which keep their bubble.
- Preview: `--ui-preview serein --ui-finish-rows [open]`.

## Open questions

- Should a failed finish, or one with caveats, start open? The rule in `CompletionExplanation` is never to drop a failure silently; the row only flags it with the red word and chip.
- Keyboard: the row is a button that toggles; Open lives in the fold. Is Open needed on the row itself (for example on hover)?
- Does the narrated text still go to speech or notifications in full? Only the chat display changes here.
- Should several finishes close together group under one "3 sessions finished" line?

Not proven by the demo: real data volume, speed, native SwiftUI controls, VoiceOver, very narrow chat widths.
