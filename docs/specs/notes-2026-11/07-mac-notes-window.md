# Lane 07 — Mac notes window

Wave 1 · Risk: Medium · Depends on: lanes 03, 04, 05, 06 (same file as 02 and 04:
`MeetingHubController.swift`)

## Goal

The Hub's Meetings page becomes Notes: a list of notes on the left, the selected note on the right,
with proof on every line. This lane also wires note writing into processing.

Design reference: `docs/design/parla-notes-desktop.html`, second section. Use the Hub's existing
components and `Theme.swift`; the mockup shows layout and content, not new styling.

## What exists today (re-read)

- `HubPage.meetings = "Meetings"` in `Hub/HubWindow.swift`; the page is `HubMeetingView` with
  `HubMeetingModel`.
- The store has `readAccepted(session:chunk:result:authorized:)` for text and
  `borrow(_:authorized:)` for recognition attempts. There is no call that reads a chunk's audio for
  playback.
- `setKeep(_:authorized:)` keeps audio past its expiry. It cannot bring back audio already removed.
- The picker that chooses which app to record lives in `HubMeetingView.swift`
  (`controller.acceptSourceChoice(.selectedApplication(app))`, `refreshApplications`). Deleting that
  view deletes the only way to choose a source, unless this lane rebuilds it.
- Shortcut rows are hard-coded in `GeneralPage` in `Hub/HubPages.swift` (`shortcutRow(…, \.pasteLast)`).
- `readAccepted` marks the store unavailable if anything fails inside its read, including an
  authorization that turns false midway. `openAcceptedText` avoids that by capturing the
  authorization once before the read ("An entered, bounded hash read retains its captured admission
  through actual return"). An audio read must do the same.
- The controller tests build `HubMeetingModel` values (`hubModel`, `HubApplicationRig.state`).

## Decisions

- **Replace the view, keep the model.** `HubMeetingView.swift` is deleted once this page covers
  what it did (source choice, start, stop, keep, delete, recovery messages). `HubMeetingModel`
  stays as the controller's capture state.
- **The source is chosen on the Notes page.** A menu beside Record: "Mic only" or "Mic and \<app\>",
  listing running apps. The choice is remembered and is what ⌃⌘R uses.
- **Settings for notes live in one group** on the Hub's General page.
- **Two tabs: Notes and Transcript.** No Audio tab; transcript lines play.
- **Play, Keep audio and Delete need the store, so they wait while any note is recording or being
  processed** (`controller.busy`, lane 02). They show "Available when the current note finishes."
  Reading, proof text, copying, exporting and switching kind never wait.
- **Playback stays inside one audio chunk.** It plays from the line's offset to the end of the last
  cited line in that chunk.
- **Generated text is read-only.** The user can rename the note, tick tasks, change kind, copy,
  export and delete.

## Files owned

- `Sources/Parla/Hub/HubWindow.swift` (`HubPage`: rename the case to `notes = "Notes"`)
- `Sources/Parla/Hub/HubNotesView.swift`, `HubNotesModel.swift` (new)
- `Sources/Parla/Hub/HubMeetingView.swift` (delete)
- `Sources/Parla/Hub/HubPages.swift` (`GeneralPage`: the Notes group)
- `Sources/ParlaCore/MeetingSessionStore.swift` (one added read, below)
- `Sources/Parla/MeetingSessionOwner.swift` (its wrapper)
- `Sources/Parla/MeetingHubController.swift` (the notes step; play; lane 04 lands first)
- `Sources/ParlaCore/NoteExport.swift` (new)
- `Tests/ParlaTests/HubNotesModelTests.swift`, `Tests/ParlaCoreTests/NoteExportTests.swift` (new),
  `Tests/ParlaCoreTests/MeetingSessionStoreTests.swift`

## Processing step

After lane 04 writes the transcript: if `notesRoute != "off"` and the transcript has lines, set
`status = .writing`, call `NoteGenerator.generate` with
`NoteKind.all` (or the note's `kindChosen` as `fixedKind`), write `notes.json`, set
`kind`, set `title` unless `titleEdited`, then `status = .ready`. On `Failure.noNotes` or a thrown
model error: `status = .failed`, `failedStep = "notes"`, `failure = "Notes couldn't be written."`;
the transcript stays available.

Retry, wherever it appears:

| Where | What runs |
|---|---|
| failed note, `failedStep == "transcript"` | transcribe the chunks without a result, rebuild the transcript, then write notes |
| failed note, `failedStep == "notes"` | write notes again from the existing transcript |
| ready note with transcript gaps from failed chunks | the same as the first row |
| ready note with `incompleteWindows` | write all notes again (not only the missing windows) |

No Retry replaces `notes.previous.json`. Add to the controller:
`func regenerateNote(_ id: UUID, kind: String?)` — nil means Auto. It needs no store.

A note with no title after processing is titled from its date: "Note, 28 Nov, 3:10 PM".

## Audio read

```swift
extension MeetingSessionStore {
    /// Verified bytes of one sealed chunk's WAV. Throws .unavailable when audioRemoved.
    public func readSource(session: UUID, chunk: UUID, authorized: () -> Bool) throws -> Data
}
```

Same checks as `readAccepted` (identity, hash, size cap `MeetingSession.sourceBytes`). The owner
wraps it like `openAcceptedText` does: authorization is captured once before the read is entered,
so a page change during the read cannot fail the store.

Playing a proof: read the chunk, play from `line.offset` to the end of the last cited line in that
chunk with `AVAudioPlayer`. One player at a time. Playback stops, and the bytes are released, when
the page is left, a recording starts, the note is deleted, its audio is removed or its keep setting
changes, and at quit.

## The page

**List (left).** Search field. Notes grouped by day: Today, Yesterday, then the weekday within the
last week, then the date. Each row: title, start time, length. Parts of a long recording
(`continues`) sit together, the later ones indented, labelled "Part 2".

Row status text replaces the time and length when the note is not ready:

| `status` | Row text |
|---|---|
| `recording` | "Recording" with the live mark |
| `saved` | "Waiting" |
| `transcribing` | "Transcribing" |
| `writing` | "Writing notes" |
| `failed` | the note's `failure` text |

Empty library: "No notes yet. Press ⌃⌘R to record one." with a Record button.

**Note (right).** Title (click to rename). A line of facts: date and time, length, sources ("Mic and
Zoom"), and where the shown notes were written, read from `notes.json` only: "Notes written on this Mac" or
"Notes written by your AI provider" (nothing when there are no notes). A kind
menu ("Meeting"; lists the ten kinds and Auto). Tabs. Toolbar: Copy, Export, the source menu, Record
a note.

**Notes tab.** Sections in kind order, drawn by item type (lane 06). Every item ends with a time
chip, `12:04`, the start of its first cited line. Clicking the item opens its proof below it: the
cited lines, each with speaker label and time, in the serif face, and a play control with a strip
showing where in the recording the moment sits. One proof is open at a time.

**Transcript tab.** Lines in order: time, speaker label, text. Clicking a line plays from it.

**Banners, above the sections, in this order:**

| Condition | Text |
|---|---|
| `transcript.gaps` has a gap with an end | "Not captured, 14:02 to 14:40." plus the track: "The other side's audio stopped and came back." or "Your microphone stopped and came back." |
| a gap with no end, or the store reports `unknownCoverage` | "Part of this recording may be missing." |
| `incompleteWindows` not empty | "Notes are missing for 12:00 to 18:00." with Retry |
| `dropped > 0` | no banner; shown in the note's details as "3 lines left out because they had no source." |
| `transcript.approximate` | no banner; times are prefixed "about" in the proof only |
| audio expired or removed | "Audio is no longer kept. The words are still here." Play controls are hidden. |
| `notesRoute == "off"` and no notes | "Notes are off. Turn on notes in Settings to get a summary." |
| no lines | "Nothing was heard in this recording." |

**Settings, General page, a "Notes" group:** the Record a note shortcut row (`\.recordNote`); "Write
notes": On this Mac / \<provider\> / Off, with the provider line reading "Sends the transcript text
to \<provider\>. Audio stays on this Mac."; "Recording notice accepted on \<date\>" with Reset.

**Details and actions (a small menu):** Keep audio (toggle; calls the existing keep), audio expiry
date, who wrote the notes ("on this Mac" or the provider), Restore previous (when present, single use), Delete note (asks once: "Delete this note and
its recording? This can't be undone.").

## Export

`NoteExport.markdown(record:document:transcript:) -> String`: title as `#`, the facts line, each
section as `##`, items as `- ` or `- [ ]`/`- [x]` for tasks with owner and due in parentheses, each
followed by its time in brackets. Then `## Transcript` with `NoteTranscript.plainText`. Copy puts
the notes part on the clipboard through `HubModel.writeExplicitCopy`. Export saves a `.md` file
through a save panel.

## Accessibility and keyboard

Every state above has text; colour is never the only signal. VoiceOver reads an item as its text,
then "at 12 minutes 4 seconds, has source". Up and down move in the list; Return opens a proof;
Space plays or stops. Recording state changes are announced once, not every second.

## Tests first

`HubNotesModelTests`:

- `testGroupsByDayNewestFirst`.
- `testPartsOfLongRecordingStayTogether`.
- `testStatusTextForEachStatus`.
- `testProofResolvesItemToLinesChunkAndOffset`.
- `testBannerOrderAndText` — one case per row of the banner table.
- `testPlayKeepAndDeleteWaitWhileBusy`.
- `testKindSwitchAllowedWhileBusy`.
- `testSourceMenuListsRunningAppsAndRemembersChoice`.
- `testRetryTableRows` — one case per row of the Retry table.
- `testRetryDoesNotReplacePreviousNotes`.
- `testKindSwitchKeepsOldNotesOnFailure`.
- `testTickingTaskPersistsAndSurvivesReloadWhenItemIdUnchanged`.
- `testTitleFromNotesUnlessUserEdited`.
- `testSearchMatchesTitleNotesAndTranscript`.

`NoteExportTests`: `testMarkdownShape`, `testTasksRenderCheckedState`, `testEmptySectionsOmitted`.

`MeetingSessionStoreTests`: `testReadSourceReturnsVerifiedBytes`,
`testReadSourceRefusesRemovedAudio`, `testReadSourceRefusesWhenUnauthorized`,
`testAuthorizationRevokedDuringSourceReadDoesNotFailStore`.

`MeetingHubControllerTests`: `testProcessingWritesNotesAfterTranscript`,
`testNotesFailureKeepsTranscriptAndMarksFailed`, `testRouteOffSkipsNotes`,
`testRetryRunsOnlyFailedStep`.

## Acceptance

The suites pass. Recording a short conversation produces a note whose every line opens the words it
came from and plays them. `HubMeetingView.swift` is gone, and the app to record can still be chosen.
