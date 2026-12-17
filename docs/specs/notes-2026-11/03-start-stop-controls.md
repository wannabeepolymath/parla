# Lane 03 — Start and stop controls (Mac)

Wave 1 · Risk: Medium · Depends on: lane 02 (`startNote`, `stopNote`, `activeNote`, `onNoteEvent`)

## Goal

Start and stop a note from anywhere: the menu bar, a shortcut, or the Notes page. While it records,
a pill and the red menu bar icon stay visible.

## What exists today (re-read)

- `HotkeyBindings` holds `pushToTalk` (fn), `handsFree` (fn+Space), `pasteLast` (⌃⌘V),
  `runSelectedPreset`, `openScratchpad` (⌃⌘S). `HotkeyMonitor.Edge` carries one case per action.
- A fn press shorter than `shortTapThreshold` (0.2 s) is reported as `.up(short: true)` and treated
  as an accidental tap.
- `main.swift` shows a red recording indicator through `showMeetingIndicator()` whenever
  `meetingHub.$model` reports `stoppingAvailable`.
- Start asks for the acknowledgement on every start (`RecordingChallenge`,
  `confirmRecordingStart(id:affirmed:)`), bound to the page.

## Constraints found in the code

- `HUD.State` is a typealias. The enum is `HUDState` in `Sources/ParlaCore/DictationSession.swift`;
  the new cases go there.
- When the selected app's audio is lost or refused, the controller stops the whole recording,
  microphone included (`applicationSourceInvalidated` calls `stopAndSave`; pinned by
  `testApplicationRefusalStopsMicrophoneAndExplainsPermissions`). A source is never retried or
  replaced (`MeetingSelectedApplicationCapture`: "no retry or successor";
  `testSourceChangeRefusalAndObservedLossNeverRetarget`). This lane keeps both rules.
- A store can end before a full hour: the 240 chunk slots are shared by both tracks and partial
  chunks use them up (`.slotExhaustion`).
- Per-start acknowledgement is pinned by `testConsentIsSingleUseAndRequiredBeforeAnyPermissionOrCapture`.
  Changing it is decision S1.

## Decisions

- **Shortcut, not a bare tap.** New binding `recordNote = KeyChord(15, [.ctrl, .cmd])` (⌃⌘R),
  rebindable like the others. It toggles: start when idle, stop when a note is recording. A
  double-tap of fn is a possible later binding; it is not in this lane.
- **Acknowledge once (S1).** A new setting `notesAcknowledgedAt: Date?`. The first start shows the
  existing sentence, "Everyone in this meeting knows it's being recorded", with Record and Cancel.
  Accepting stores the date. Later starts skip the sheet. Clearing the date makes the next start ask
  again.
- **Source is remembered, never guessed.** Setting `notesSource`: microphone only, or microphone
  plus one app (stored as bundle id and label). If the remembered app is not running, record the
  microphone alone and say so in the pill. No meeting detection.
- **No pause.** Stop, then start again, makes two notes.
- **Dictation is refused while a note records (S3)** with the notice "Dictation is off while a note
  is recording." Nothing else about dictation changes.
- **One hour (S4).** On `NoteEvent.stopped` with `.frameCeiling` or `.slotExhaustion`, call
  `startNote(source:continuing:)` with the same sources and the finished note's id. No new
  acknowledgement. If that start fails, show "Recording stopped at its limit. Saved."
- **App audio lost mid-recording.** On `NoteEvent.sourceLost`, the note is already saved. Continue
  at once with `startNote(source: .microphone, continuing:)`. The remembered source setting is not
  changed.

## Files owned

- `Sources/ParlaCore/Hotkey.swift` (`HotkeyBindings.recordNote`, `HotkeyMonitor.Edge.toggleNote`)
- `Sources/ParlaCore/Settings.swift` (`notesAcknowledgedAt`, `notesSource`)
- `Sources/ParlaCore/DictationSession.swift` (`HUDState`: three cases)
- `Sources/Parla/HUD.swift` (drawing them)
- `Sources/Parla/StatusMenu.swift` (one item)
- `Sources/Parla/main.swift` (edge handling, indicator, continuation)
- `Tests/ParlaCoreTests/HotkeyTests.swift`, `Tests/ParlaCoreTests/SettingsTests.swift`,
  `Tests/ParlaTests/NoteControlsTests.swift` (new)

Lane 02 owns `MeetingHubController.swift`. This lane calls its interface and adds nothing to it. The
shortcut's row in Settings, the source menu, and the acknowledgement's date and Reset are drawn by
lane 07; this lane adds the stored values and behaviour only.

## Pill states

Add to `HUDState`:

| State | Shows | Controls |
|---|---|---|
| `.noteRecording(elapsed: TimeInterval, sources: String)` | red dot, live mark, `12:04`, "Mic and Zoom" | Stop |
| `.noteNotice(String)` | amber dot, two lines | — (returns to `.noteRecording` after 6 s) |
| `.noteSaved(title: String)` | green dot, "Note saved" | Open (opens the Hub on that note) |

Exact notice text:

- App audio lost: "Zoom audio stopped. Continuing with your mic in a new note."
- Remembered app not running: "Zoom isn't running. Recording your mic only."
- App audio permission refused: "Parla can't record Zoom's audio. Recording your mic only."
- Continuation: "Recording limit reached. Continuing in a new note."
- Waiting for an earlier note's processing to let go: "Starting" with the live mark.
- Disk nearly full (store refuses a chunk for space): "Disk is full. Recording stopped. Saved."

The app's name in these strings is the selection label. Elapsed time updates once a second from a
monotonic clock; it is display only.

A dictation pill must never replace `.noteRecording`; dictation is refused first.

## Menu bar

One item above the existing ones: "Record a note  ⌃⌘R" when idle, "Stop and save  ⌃⌘R" while
recording. The shortcut text follows the binding.

## Tests first

`HotkeyTests`:

- `testRecordNoteChordEmitsToggleNoteWhenIdle`.
- `testRecordNoteChordEmitsToggleNoteWhileNoteRecording` — the chord still reaches the app when the
  capture lease is held by `.meeting`.
- `testRecordNoteChordIgnoredWhileDictating` — during a held push-to-talk the chord passes through
  as an ordinary key, as other chords do.
- `testBindingsDecodeWithoutRecordNoteUsesDefault` — an old `settings.json` gets ⌃⌘R.

`SettingsTests`: `testNotesFieldsRoundTripAndDefault` — both fields default to nil / microphone only.

`NoteControlsTests` (controller faked through lane 02's interface):

- `testFirstStartAsksAcknowledgementThenStoresDate`.
- `testLaterStartSkipsAcknowledgement`.
- `testDecliningAcknowledgementStartsNothing`.
- `testRememberedAppNotRunningFallsBackToMicrophoneWithNotice`.
- `testToggleWhileRecordingStops`.
- `testDictationRefusedWhileNoteRecordingShowsNotice`.
- `testFrameCeilingStartsContinuationLinkedToPrevious` — the new note's `continues` equals the old id.
- `testSlotExhaustionAlsoContinues`.
- `testContinuationFailureShowsStoppedNotice`.
- `testSourceLostContinuesWithMicrophoneOnlyAndKeepsSetting`.
- `testClearingAcknowledgementAsksAgain`.

## Acceptance

The suites pass. From any app, ⌃⌘R starts a note, the pill and red icon appear, ⌃⌘R again saves it
and the pill offers Open. The first start, and only the first, asks the acknowledgement.
