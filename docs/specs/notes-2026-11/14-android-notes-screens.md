# Lane 14 — Android notes screens

Wave 4 · Risk: Medium · Depends on: lane 13

Code facts were re-read against `14104da` (lane 12's first step).

## Goal

A Notes tab with the list and record button, a recording screen, and the note screen with proof.

Design reference: `docs/design/parla-notes-mobile.html`. Use the app's existing Compose and
Material 3 styling; the mockup shows layout and content.

## What exists today (re-read at `14104da`)

- One `MainActivity` with Compose (`ParlaApp` in `K/MainActivity.kt`). A `rememberSaveable` string
  route (default "Home"), a `ModalNavigationDrawer`, and tabs from `val tabs = listOf("Home",
  "Dictionary", "Style", "Snippets")`. `when (route)` has no `else`: an unknown route draws an empty
  page. Other code opens a route through `MainActivity.requestedRoute` or the activity's `route`
  intent extra. No Navigation component and no `ViewModel` classes; state comes from `Store` and
  service flows.
- Home is the dictation history (`HomeScreen`, `HistoryCard`, both private in `K/MainActivity.kt`),
  grouped by day. Search and export live on a separate History page (`HistoryScreen` in
  `K/HistoryScreen.kt`, route "History"), reached from Settings → Tools and from Home's
  `HistoryExportControls` ("Search history").
- `AudioRecoveryScreen` (`K/CoreScreens.kt`) already plays a stored WAV under an exclusive lease,
  with Play and Stop, and stops playback on `ON_STOP`. `RecoveryPlayback` (`K/AudioRecovery.kt`)
  only accepts `RecordingStore` recovery files; note audio cannot be handed to it. The player
  underneath, `RecoveryPlayer` / `AndroidRecoveryPlayer` (`MediaPlayer`), takes any `File`.
- The Settings screen is `SettingsScreen` (private in `K/MainActivity.kt`), built from
  `SettingsSection` and `SettingsRow`.
- Sharing text: `shareHistory` and `MAX_HISTORY_SHARE_BYTES = 100 * 1024` in `K/HistoryExport.kt`.
- `NoteExport.swift` (lane 07) does not exist yet at `14104da`.

## Decisions

- **Notes becomes the first tab.** Home (history) stays as the second. Nothing is removed.
- **Same content rules as lanes 07 and 11.** This lane lists only what is Android-specific.
- **Playback follows `AudioRecoveryScreen`'s pattern** with a small player of its own:
  screen-owned, stops on navigation and when the app is backgrounded. It may reuse
  `AndroidRecoveryPlayer`, which is not tied to `RecordingStore`.
- **Export text is checked on its own,** not byte-for-byte against the Mac.

## Files owned

- `K/MainActivity.kt` (route, tab, and the Settings screen's Notes group)
- `K/NotesScreens.kt` (new): `NotesScreen`, `NoteRecordingScreen`, `NoteScreen`
- `K/NoteExport.kt` (new; same shape as `NoteExport.swift`)
- the Settings screen, `SettingsScreen` in `K/MainActivity.kt` (a Notes group: "Write notes":
  \<provider\> / Off, with "Sends the transcript text to \<provider\>. Audio stays on this phone.";
  the recording notice date with Reset)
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
