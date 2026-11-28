# Lane 14 — Android notes screens

Wave 4 · Risk: Medium · Depends on: lane 13

Code facts were corrected against `a4e212d` where the check found differences. Lane 12's first step
(a fresh read of the Android code) applies to this lane too.

## Goal

A Notes tab with the list and record button, a recording screen, and the note screen with proof.

Design reference: `docs/design/parla-notes-mobile.html`. Use the app's existing Compose and
Material 3 styling; the mockup shows layout and content.

## What exists today (Android map §5, §7)

- One `MainActivity` with Compose. A `rememberSaveable` string route, a drawer, and tabs: Home,
  Dictionary, Style, Snippets. No Navigation component and no `ViewModel` classes; state comes from
  `Store` and service flows.
- Home is the dictation history (`HomeScreen`, `HistoryCard`). There is no history search.
- `AudioRecoveryScreen` already plays a stored WAV under an exclusive lease, with Play and Stop.
  Its player, `RecoveryPlayback`, only accepts `RecordingStore` recovery files; note audio cannot be
  handed to it.

## Decisions

- **Notes becomes the first tab.** Home (history) stays as the second. Nothing is removed.
- **Same content rules as lanes 07 and 11.** This lane lists only what is Android-specific.
- **Playback follows `AudioRecoveryScreen`'s pattern** with a small player of its own:
  screen-owned, stops on navigation and when the app is backgrounded.
- **Export text is checked on its own,** not byte-for-byte against the Mac.

## Files owned

- `K/MainActivity.kt` (route and tab)
- `K/NotesScreens.kt` (new): `NotesScreen`, `NoteRecordingScreen`, `NoteScreen`
- `K/NoteExport.kt` (new; same shape as `NoteExport.swift`)
- the Settings screen (a Notes group: "Write notes": \<provider\> / Off, with "Sends the transcript
  text to \<provider\>. Audio stays on this phone."; the recording notice date with Reset)
- `android/app/src/test/java/dev/parla/android/NotesScreensTest.kt`, `NoteExportTest.kt` (new)

## Android-specific behaviour

| Part | Android |
|---|---|
| Record | a large button at the bottom of the Notes tab: "Tap to record". Hold-for-quick-thought is not in this lane. |
| Recording screen | elapsed time, level bars, last two lines, "Saved on this phone as you speak", Stop. The notification from lane 12 mirrors it. |
| Facts line | date and time, length, "Notes written by \<provider\>" or "Transcript only" |
| No provider | banner: "Add an AI provider in Settings to get notes. The transcript is below." |
| Share | system share sheet with the Markdown text; capped like history sharing (`MAX_HISTORY_SHARE_BYTES`), with "Too long to share. Export instead." beyond it |
| Back | from a proof closes the proof first, then leaves the note |
| TalkBack | each item reads its text, then "at 12 minutes 4 seconds, has source" |

## Tests first

`NotesScreensTest` (state mapping, no device):

- `listGroupsByDayNewestFirst`.
- `statusTextForEachStatus`.
- `bannerTextForGapInterruptedNoProviderAndIncomplete`.
- `proofResolvesItemToChunkFileAndOffset`.
- `playbackUnavailableWhileRecording`.
- `kindSwitchReplacesAndOffersRestore`.
- `shareOverCapOffersExport`.
- `settingsRouteDefaultsToOff`.

`NoteExportTest`: `markdownShape`, `tasksRenderCheckedState`, `emptySectionsOmitted`.

## Checks

`python3 android/evidence/desktop-replacement/check-with-jdk17.py`

## Acceptance

The check and both test classes pass. History, dictionary, style and snippets behave as before.
