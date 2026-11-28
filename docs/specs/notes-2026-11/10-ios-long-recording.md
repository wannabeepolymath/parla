# Lane 10 — iPhone long recording

Wave 3 · Risk: High · Depends on: lanes 05, 09

Code facts come from `docs/research/notes-code-digest-2026-11-28/ios.md` and were checked against
the source at `a4e212d`.

## Goal

Record for as long as a meeting or lecture lasts, with the phone locked and in a pocket, saving to
disk as it goes, and end with a transcript and notes.

Design reference: `docs/design/parla-notes-mobile.html`, second and fourth phones.

## What exists today (iOS map §1 to §4)

- `AudioCapture` records through an `AVAudioEngine` input tap into memory (`SampleSink`), capped at
  300 seconds. Audio reaches disk only at completion (`RecordingStore.writeWAV`). A terminated
  capture leaves nothing to recover.
- Audio session: `.playAndRecord`, mode `.measurement`, options `[.defaultToSpeaker,
  .allowBluetoothHFP]`. `UIBackgroundModes` already contains `audio`.
- Interruption, route change and media reset all end the take and process what was captured. There
  is no resume. Starts require an active app and are refused during a call.
- A Live Activity exists (`RecordingActivity`, `ParlaLiveActivity`) with stop and cancel.
- Recognition: Whisper (whisper.cpp, CPU) or Apple Speech. `WhisperTranscriber.recognizeTimed`
  exists in shared core (`Transcriber.swift`) and iOS never calls it. Apple Speech has a 60-second deadline per request.
- No iOS code uses the Mac meeting store; `CORE_SWIFT` excludes the meeting modules.

## Constraints found in the code

- `StopRecordingIntent` and `CancelRecordingIntent` act only on the shared dictation session: they
  require `SessionStore` to be in its recording phase and call `DictationCoordinator`. A recorder
  that only writes its own manifest cannot be stopped from the lock screen.
- The keyboard extension is a separate process. It asks `SessionStore.request`, which refuses while
  a session is active. A flag inside the app does not reach it.
- `SessionStore` sessions expire: 330 seconds for recording, 600 for processing.
- `CleanupHTTP.post` clamps every request to 15 seconds.
- Starting during a call is refused on purpose ("a non-mixable session must not grab audio from a
  call").

## Decisions

- **A note recording is a session in `SessionStore`,** with a new owner kind `note` that has no
  recording expiry. That is how the keyboard is refused and how the Stop intent finds it.
- **A notes transport without the 15-second clamp.** `NotesHTTP` beside `CleanupHTTP`: 90 seconds,
  the same refusal of redirects, cookies and caches, the same 256 KiB response cap.
- **A small recorder of its own, not the Mac meeting store.** `NoteRecorder` writes 30-second WAV
  chunks and a manifest. The Mac store's tap, lease and ledger machinery has no iOS port, and
  porting it is not needed for one microphone track.
- **Memory holds one chunk.** 480,000 samples.
- **Transcribe while recording.** Sealed chunks are transcribed one at a time during the recording,
  because the app is alive then and may be suspended soon after stop. It yields to heat and Low
  Power Mode.
- **Interruptions pause; they do not end.** A call or Siri seals the current chunk and records a
  gap. If iOS says the session may resume, recording resumes in a new chunk. If the app is
  suspended or killed instead, the next launch finalises the note with what was saved.
- **Limits (my call):** four hours per note; refuse to start, or stop and save, when free space is
  under 200 MB. PCM WAV, about 115 MB an hour. `// ponytail:` move to AAC if storage complaints
  arrive.
- **Audio kept until the note is deleted (S2)**: Keep audio is on by default; turning it off removes
  the audio 7 days after the recording. Separate from the History retention preference.
- **No pause button.** Stop only.

## Files owned

- `ios/Sources/App/NoteRecorder.swift` (new) — capture, chunks, manifest, interruption handling
- `ios/Sources/App/NoteProcessor.swift` (new) — rolling transcription, transcript, notes
- `ios/Sources/App/AudioCapture.swift` (extract the session setup and tap install so both recorders
  share them; no behaviour change for dictation)
- `ios/Sources/App/DictationCoordinator.swift` (refuse dictation while a note records; launch
  recovery of interrupted notes)
- `ios/Sources/Shared/Session.swift` (owner kind `note`), `ios/Sources/Shared/SystemIntents.swift`
  (Stop and Cancel route to the note recorder when the session is a note)
- `ios/Sources/App/DictationEngine.swift` (`NotesHTTP`)
- `ios/Sources/Shared/RecordingActivity.swift`, `ios/Sources/Widgets/ParlaWidgets.swift` (note
  phase and elapsed time)
- `ios/Sources/App/NotesHomeView.swift` (tap starts `NoteRecorder`; the recording screen)
- `ios/Scripts/parlacore.py` (`CORE_SWIFT`: `NoteTranscript`, `NoteDocument`, `NoteGenerator`,
  `NoteKinds`, `NoteModels`), `generate_project.py`, regenerated project
- `ios/Tests/ParlaTests.swift` (suites `NoteRecorderTests`, `NoteProcessorTests`)
- `ios/docs/VERIFICATION.md` (device checklist section)

## On disk

```
Application Support/Parla/notes/<id>/
  note.json                    lane 01
  audio/00001.wav …            16 kHz mono PCM16, at most 480,000 frames each
  capture.json                 rewritten atomically after every sealed chunk
  transcript.json, notes.json  lanes 04, 05
```

`capture.json`: `state` (`recording`, `stopped`, `interrupted`), `chunks[{index, startMs, frames,
transcribed}]`, `gaps[{startMs, endMs}]`. `startMs` is from a continuous clock since the recording
began, so gaps are measured, and `transcript.json` is written with `approximate: false`. The folder
uses the same backup exclusion and file protection as `LibraryStore`.

## Behaviour

1. **Start** (tap, app active): check microphone permission, no active call, free space; first time
   only, show the acknowledgement (S1). Create the note, start the session and tap, start the Live
   Activity, show the recording screen.
2. **Recording screen:** "Recording", elapsed time, live level bars, the last two transcribed lines
   in the serif face, "Saved on this iPhone as you speak", and Stop. A bookmark control is out of
   version 1.
3. **Every 30 seconds:** seal the chunk (write WAV, then rewrite `capture.json`), queue it for
   transcription.
4. **Interruption began:** seal the partial chunk, record the gap start, show "Paused by a call" on
   the screen and Live Activity. **Interruption ended with resume allowed:** reactivate the session,
   reinstall the tap, close the gap, continue. **Route change or media reset:** reinstall the tap on
   the new input; a gap is recorded only if samples were actually lost.
5. **Stop** (screen, Live Activity, or `StopRecordingIntent`): seal, set `state: stopped`, end the
   session, finish remaining transcription under `beginBackgroundTask`, then write the transcript
   and notes. If time runs out, the note stays `transcribing`, and work resumes when the app is next
   active. The row says "Finishes when you open Parla."
6. **Limits:** at four hours or under 200 MB free: stop and save, with a notice saying which.
7. **Launch recovery:** a note whose `capture.json` says `recording` becomes `interrupted`; its
   sealed chunks are processed; the note shows "Recording stopped when the app was closed." A
   partial chunk that was never sealed is lost, and the note's gap list says so with an open end.
8. **Rolling transcription:** one chunk at a time at utility priority. Whisper uses
   `recognizeTimed` (cues); Apple Speech returns text only (one line per chunk). Stop transcribing,
   but keep recording, while `ProcessInfo.thermalState` is `.serious` or `.critical`, or Low Power
   Mode is on. The recognition handle is held for the recording and released at stop.
9. **Notes:** `NoteGenerator` with `notesRoute` from Settings, exactly as on the Mac: `onDevice`
   (needs Apple Intelligence on this iPhone), `provider` (only if the user chose it), or `off`.
   There is no automatic move from one to another. `transcript.json` lines name their audio by
   chunk file name (`"00001.wav"`). A kind change calls `NoteProcessor.regenerate(id:kind:)`.
10. **Dictation** (app or keyboard) is refused while a note records, with "A note is recording."
    The keyboard learns this from the shared session.
11. **Cancel** from the Live Activity asks nothing and discards nothing: for a note it behaves as
    Stop. A note is never thrown away from the lock screen.

## Tests first

`NoteRecorderTests` (audio source and clock injected):

- `testChunkSealsAtThirtySecondsAndManifestListsIt`.
- `testMemoryNeverHoldsMoreThanOneChunk`.
- `testInterruptionSealsPartialChunkAndRecordsGap`.
- `testResumeAfterInterruptionClosesGapAndStartsNewChunk`.
- `testNoResumeLeavesOpenGapAndStateInterruptedOnRecovery`.
- `testRecoveryKeepsSealedChunksAndMarksInterrupted`.
- `testStopsAtFourHours`.
- `testRefusesStartUnderFreeSpaceFloor`.
- `testManifestWriteFailureStopsRecordingAndKeepsEarlierChunks`.
- `testDictationRefusedWhileNoteRecording`.
- `testKeyboardRequestRefusedWhileNoteSessionActive`.
- `testNoteSessionDoesNotExpireAtRecordingLifetime`.
- `testStopIntentStopsNoteRecorderAndCancelIntentAlsoSaves`.

`NoteProcessorTests`:

- `testChunksTranscribedInOrderOneAtATime`.
- `testTranscriptionPausesWhenThermalStateSerious`.
- `testStopFinishesRemainingChunksThenWritesTranscriptAndNotes`.
- `testBackgroundExpiryLeavesNoteTranscribingAndResumesLater`.
- `testAppleSpeechChunkBecomesOneLine`.
- `testProviderRouteUsedOnlyWhenChosen`.
- `testNotesTransportAllowsNinetySeconds`.
- `testRegenerateWithKindKeepsPreviousNotes`.

## Device checklist (a person, on an iPhone; results go in `ios/docs/VERIFICATION.md`)

No result may be written by an agent.

- 60 minutes locked in a pocket: battery used, device temperature, time from Stop to notes.
- An incoming call at minute 5, declined; then one answered for two minutes.
- AirPods connected mid-recording, then removed.
- Another app starts playing audio. Siri is invoked.
- The app is force-quit mid-recording, then reopened.
- Storage nearly full at start.
- Stop from the lock screen.

## Checks

`python3 Scripts/typecheck.py`, `python3 Scripts/validate_project.py`.

## Acceptance

Checks and both suites pass. The device checklist is present and unfilled until a person runs it.
Dictation behaves as before when no note is recording.
