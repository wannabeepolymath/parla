# Lane 12 — Android note recorder

Wave 4 · Risk: High · Depends on: a fresh read of the Android code

The Android code map (`docs/research/notes-code-digest-2026-11-28/android.md`) was written at
`4c473f3`. Three Android merges landed after it (`4d5eb8c`, `aacf46c`, `a4e212d`). The facts below
were corrected against `a4e212d` where the check found differences, but the map as a whole is
stale: **the first step of this lane is to read the current code and correct this file.**
`K/` means `android/app/src/main/java/dev/parla/android/`.

## Goal

Record a note inside the app for as long as needed, with the screen off, saving to disk as it goes.

## What exists today (Android map §1, §2, §5)

- `WavRecorder.record(file, onLevel)` is the dictation recorder. It writes one PCM16 mono 16 kHz
  WAV and stops at `MAX_SECONDS`, which is `WavInput.MAX_SECONDS = 600` (ten minutes; pinned by
  `AudioLimitsTest.tenMinuteCeilingIsTheSameInEveryLayer`). `MicrophoneTest` also opens an
  `AudioRecord`.
- `ParlaService` is a foreground service of type `microphone|specialUse`. Capture today requires a
  safe, anchored text editor from `ParlaAccessibilityService.captureAnchor`. There is no in-app
  recorder that works without an editor.
- `onStartCommand` returns `START_NOT_STICKY`. Audio captured before a process death is not resumed.
- `WavRecorder` already registers an `AudioManager.AudioRecordingCallback` and tracks
  `isClientSilenced` through `SilenceWatch`. That watch latches: once silenced, the dictation
  session fails (`WavRecorderTest.ownSessionSilencingFailsTheSessionAndLatches`). There is no
  dedicated handler for phone calls or audio focus.
- `RecordingStore` keeps completed recovery copies under `noBackupFilesDir/recordings` with atomic
  publication. `HistoryEntry` has no audio reference. There is no note or session model.

## Constraints found in the code

- `ParlaService.onStartCommand` calls `requireAccessibilityConsent()` for every command except HIDE
  and CANCEL, and `activate` requires the overlay permission. Note commands need their own
  admission, before that gate.
- A process-wide microphone owner already exists and is exclusive until the holder has really
  released its recorder (`AudioLimitsTest.microphoneOwnerIsExclusiveUntilTheHolderFinallyHasReleasedItsRecorder`).
  `ParlaService.beginRecording` and `MicrophoneTest` both use it. The note recorder must take the
  same owner, not check a service field.
- `SilenceWatch` cannot be reused for pause-and-resume; it is built to fail the session. Notes need
  the callback with their own policy.
- `PrivateFiles` is a single-directory, leaf-file helper: names may not contain a slash and each
  entry must be a regular file. `NoteStore` needs one helper per note folder and per `audio/` folder.

## Decisions

- **A note recorder beside the dictation path, in the same service.** New service commands; no
  editor, overlay or accessibility requirement for notes.
- **30-second chunks and a manifest**, the same layout as iOS (lane 10), under
  `noBackupFilesDir/notes/<id>/`.
- **One recorder at a time,** through the existing microphone owner. Bubble dictation and the
  microphone test are refused while a note records, and the reverse.
- **Dictation's silencing rule is untouched.** Notes pause and resume; dictation still fails.
- **Limits, retention and "no pause":** as iOS lane 10 (four hours, 200 MB free floor, audio
  kept until deleted by default, per-note Keep off removes it after 7 days).
- **A killed process loses at most the unsealed chunk.** The next launch finalises the note.

## Files owned

- `K/NoteRecorder.kt` (new) — chunked capture; reuses `WavHeader`
- `K/NoteStore.kt` (new) — note folders and JSON, the Kotlin twin of `NoteLibrary` (lane 01), using
  `PrivateFiles.publish` for atomic writes
- `K/ParlaService.kt` (commands `RECORD_NOTE`, `STOP_NOTE`, admitted without accessibility consent
  or overlay; notification for note state)
- `K/Models.kt` (settings: `notesAcknowledgedAt`, `notesRoute` with values `provider` and `off`,
  default `off`)
- `android/app/src/main/AndroidManifest.xml` (only if the special-use description must mention
  notes; no new permission is expected)
- `android/app/src/test/java/dev/parla/android/NoteRecorderTest.kt`, `NoteStoreTest.kt` (new)
- `android/docs/VERIFICATION.md` (device checklist section)

## Behaviour

1. **Start** needs consent, `RECORD_AUDIO`, notification permission, a downloaded model and free
   space. First time only, the acknowledgement (S1).
2. `ParlaService` enters the foreground with type `microphone`. The ongoing notification reads
   "Recording a note", shows elapsed time, and offers **Stop**. Tapping it opens the note.
3. Every 30 seconds the recorder seals `audio/NNNNN.wav` and rewrites `capture.json`
   (`state`, `chunks`, `gaps`; times from `SystemClock.elapsedRealtime()`).
4. **Microphone taken or silenced** (the recording callback reporting this client silenced, or
   `AudioRecord.read` returning an error): seal the partial chunk, open a gap, update
   the notification to "Paused. Another app is using the microphone." When recording is possible
   again, continue in a new chunk and close the gap. Zero-filled audio must never be saved as if it
   were a recording.
5. **Stop:** seal, `state: stopped`, hand off to lane 13, leave the foreground when processing ends
   or cannot continue.
6. **Limits:** four hours, or under 200 MB free: stop and save with a notice.
7. **Launch recovery:** a `capture.json` in `recording` becomes `interrupted`; sealed chunks are
   kept and processed; the note says "Recording stopped when the app was closed."
8. **Storage hygiene:** note audio is deleted at its expiry on the next store operation, as
   `RecordingStore` prunes, unless the note is kept. Deleting a note removes its folder.
9. Private-editor rules for dictation are untouched; notes never read or write another app's text.

## Tests first

`NoteRecorderTest` (audio source and clock injected):

- `chunkSealsAtThirtySecondsAndManifestListsIt`.
- `silencedMicrophoneOpensGapAndSavesNoZeroAudio`.
- `resumeAfterSilenceClosesGapInNewChunk`.
- `recoveryMarksInterruptedAndKeepsSealedChunks`.
- `stopsAtFourHours`, `refusesStartUnderFreeSpaceFloor`.
- `dictationAndMicrophoneTestRefusedWhileNoteRecordsAndReverse`.
- `noteCommandsAdmittedWithoutAccessibilityConsentOrOverlay`.
- `dictationSilencingStillLatchesAndFails`.
- `manifestPublishFailureStopsAndKeepsEarlierChunks`.

`NoteStoreTest`: the cases of lane 01's `NoteLibraryTests`, plus `jsonMatchesSwiftFixture` — reading
the `record` value of `fixtures/notes-v1.json` and writing it back gives an equal JSON value.

## Device checklist (a person, on a phone; results go in `android/docs/VERIFICATION.md`)

No result may be written by an agent.

- 60 minutes with the screen off: battery used, whether the system stopped the service.
- A phone call arrives mid-recording; another recorder app starts.
- The app is swiped away from recents mid-recording.
- Battery saver on. A second manufacturer's phone, if available.

## Checks

`python3 android/evidence/desktop-replacement/check-with-jdk17.py`

## Acceptance

The check and both test classes pass. The ten-minute dictation limit and its behaviour are
unchanged. The device checklist is present and unfilled until a person runs it.
