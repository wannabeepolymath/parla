# Lane 11 — iPhone note screen

Wave 3 · Risk: Medium · Depends on: lanes 06, 10

Code facts come from `docs/research/notes-code-digest-2026-11-28/ios.md` and were checked against
the source at `a4e212d`.

## Goal

The finished note on the phone: sections for its kind, proof on every line, playback of the moment.

Design reference: `docs/design/parla-notes-mobile.html`, third phone. Use the app's existing SwiftUI
styling.

## What exists today (iOS map §5, §7)

- `TranscriptDetail` in `HistoryView.swift` plays a retained WAV with an `.playback` audio session,
  and offers copy, share, retry and delete.
- Navigation is a `NavigationStack` in `RootView`.

## Decisions

- **Same content rules as the Mac** (lane 07): item types, banners, kind menu, read-only generated
  text, Notes and Transcript tabs. This lane does not restate them; where the two differ it says so.
- **Proof opens inline**, under the tapped line, one at a time. No sheet.
- **Playback reads the chunk WAV directly** from the note's `audio/` folder at the line's offset.
  It is unavailable while a note is recording.

## Files owned

- `ios/Sources/App/NoteDetailView.swift`, `NoteDetailModel.swift` (new)
- `ios/Sources/App/NotesHomeView.swift` (navigation to the detail)
- `ios/Sources/App/SettingsView.swift` (a Notes group: "Write notes": On this iPhone / \<provider\> /
  Off, with "Sends the transcript text to \<provider\>. Audio stays on this iPhone."; the recording
  notice date with Reset)
- `ios/Scripts/parlacore.py` (`CORE_SWIFT`: `NoteExport`), `generate_project.py`, regenerated project
- `ios/Tests/ParlaTests.swift` (suite `NoteDetailTests`)

The proof's position strip follows lane 07.

## Differences from the Mac page

| Part | iPhone |
|---|---|
| Facts line | date and time, length, then "Notes written on this iPhone" or "Notes written by your AI provider" (from `notes.json` only) |
| Kind menu | a menu button under the title |
| Toolbar | Share (the Markdown text from `NoteExport.markdown`), and a menu with Keep audio, Restore previous, Delete |
| Speakers | none; a phone note has one track |
| Gap banner text | "Not captured, 14:02 to 14:40. A call or another app interrupted the recording." |
| Interrupted note | "Recording stopped when the app was closed." |
| Waiting note | "Finishes when you open Parla." with a progress line "Transcribing 14 of 62" |
| Large text | sections reflow; the time chip moves under the line at accessibility sizes |

Playing stops when the screen is left, when a recording starts, and on an audio interruption.

## Tests first

`NoteDetailTests`:

- `testSectionsFollowKindOrderAndHideEmpty`.
- `testProofResolvesLineToChunkFileAndOffset`.
- `testBannerTextForGapInterruptedExpiredAndIncomplete`.
- `testPlaybackUnavailableWhileRecording`.
- `testKindSwitchReplacesAndOffersRestore`.
- `testTaskTickPersists`.
- `testShareTextMatchesNoteExport`.
- `testSettingsRouteDefaultsAndProviderLabel`.

## Checks

`python3 Scripts/typecheck.py`, `python3 Scripts/validate_project.py`.

## Acceptance

Checks and `NoteDetailTests` pass. A recorded note opens, shows its sections, and every line opens
and plays its source.
