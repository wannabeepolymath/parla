# Lane 12 — Android note recorder

Wave 4 · Risk: High · Depends on: a fresh read of the Android code

The Android code map (`docs/research/notes-code-digest-2026-11-28/android.md`) was written at
`4c473f3` and is stale. The code facts in lanes 12 to 14 were re-read against `14104da` (the Android
tree was last changed by `dc239a9`, the F3 timestamps and F5 session-gate merges).
`K/` means `android/app/src/main/java/dev/parla/android/`.

## Goal

Record a note inside the app for as long as needed, with the screen off, saving to disk as it goes.

## What exists today (re-read at `14104da`)

- `WavRecorder.record(file, onLevel)` is the dictation recorder. It writes one PCM16 mono 16 kHz
  WAV and stops at `MAX_SECONDS`, which is `WavInput.MAX_SECONDS = 600` (ten minutes; pinned by
  `AudioLimitsTest.tenMinuteCeilingIsTheSameInEveryLayer`). `MicrophoneTest.capture` and
  `recordTemplateField` (`K/GuidedTemplateScreen.kt`, voice templates) also open an `AudioRecord`.
  `WavHeader.create(dataBytes)` (in `K/WavRecorder.kt`) writes the 44-byte PCM16 mono header.
- `ParlaService` is a foreground service of type `microphone|specialUse`. Capture today requires a
  safe, anchored text editor from `ParlaAccessibilityService.captureAnchor`. There is no in-app
  recorder that works without an editor.
- The service is started only through `ParlaService.command(context, action)`. `SHOW` and `TOGGLE`
  use `startForegroundService` (and open Setup instead when accessibility consent is missing); every
  other action uses `startService`. `activate()` is the only `startForeground` call, with
  `MICROPHONE | SPECIAL_USE`, and it happens together with creating the `BubbleWindow`.
  `MainActivity` sends `SHOW` whenever setup is complete and the activity is in the foreground, and
  `declineAccessibility` sends `HIDE`. `HIDE` is `cancelSession()` then `stopSelf()`; `onDestroy`
  cancels the session and the service scope.
- One notification: id `NOTIFICATION = 10` on channel `parla_dictation` (importance low), built by
  `notification()` from `status` with Finish or Cancel and "Stop parla" (`HIDE`).
  `updateNotification()` posts only while the bubble exists.
- Dictation state is the companion `ParlaService.status: StateFlow<DictationStatus>` (`Phase`
  `IDLE`, `RECORDING`, `PROCESSING`, `ERROR`) and `ParlaService.armed`.
- `onStartCommand` returns `START_NOT_STICKY`. Audio captured before a process death is not resumed.
- `WavRecorder` already registers an `AudioManager.AudioRecordingCallback` and tracks
  `isClientSilenced` through `SilenceWatch`. That watch latches: once silenced, the dictation
  session fails (`WavRecorderTest.ownSessionSilencingFailsTheSessionAndLatches`). `MicrophoneTest`
  instead reads `activeRecordingConfiguration?.isClientSilenced` on every read. There is no
  dedicated handler for phone calls or audio focus.
- `RecordingStore` keeps completed recovery copies under `noBackupFilesDir/recordings` with atomic
  publication, and prunes expired files inside `stash` and `descriptors`. `HistoryEntry` has no audio
  reference. There is no note or session model.
- `Settings` (`K/Models.kt`) is saved field by field by `LocalDataCodec` (`K/Store.kt`, schema
  version 5). `decode` ignores unknown keys, so a new optional field needs no schema bump, but it
  must be added to both `encode` and `decode`.
- There is no `Application` subclass. Process-wide objects are `X.get(context)` singletons (`Store`,
  `RecordingStore`, `ModelManager`, `SafeStart`).

## Constraints found in the code

- `ParlaService.onStartCommand` calls `requireAccessibilityConsent()` for every command except HIDE
  and CANCEL, `ParlaService.command` refuses `SHOW` and `TOGGLE` without consent, and `activate`
  requires the overlay permission. Note commands need their own admission, before those gates.
- A process-wide microphone owner, `MicrophoneOwner` (in `K/MicrophoneTest.kt`), already exists and
  is exclusive until the holder has really released its recorder
  (`AudioLimitsTest.microphoneOwnerIsExclusiveUntilTheHolderFinallyHasReleasedItsRecorder`).
  `ParlaService.beginRecording`, `MicrophoneTest.start` and `recordTemplateField` use it, each with
  its own refusal text. The note recorder must take the same owner, not check a service field.
- `SilenceWatch` cannot be reused for pause-and-resume; it is built to fail the session. Notes need
  the callback with their own policy.
- `PrivateFiles` is a single-directory, leaf-file helper: names must match `[A-Za-z0-9._-]{1,120}`
  and each entry must be a regular, singly linked file. `NoteStore` needs one helper per note folder
  and per `audio/` folder. `names(maximum = 256)` throws past its maximum; four hours of 30-second
  chunks is 480 files, so listing `audio/` passes a larger maximum. `PrivateFiles.atomic(destination,
  bytes)` is the existing atomic write (temporary file, `force`, `publish`, directory sync).
- A service started with `startForegroundService` must call `startForeground` in time, and a
  `microphone` foreground service needs `RECORD_AUDIO` granted and the app visible when it starts.
  Admission is therefore checked before `RECORD_NOTE` starts the service, in `ParlaService.command`.
- When the bubble is armed, the service is already in the foreground (`microphone|specialUse`, id 10).
  A note shares that notification id.

## Decisions

- **A note recorder beside the dictation path, in the same service.** New service commands; no
  editor, overlay or accessibility requirement for notes.
- **30-second chunks and a manifest**, the same layout as iOS (lane 10), under
  `noBackupFilesDir/notes/<id>/`.
- **One recorder at a time,** through the existing microphone owner. Bubble dictation and the
  microphone test are refused while a note records, and the reverse.
- **Dictation's silencing rule is untouched.** Notes pause and resume; dictation still fails.
- **Limits, retention and "no pause":** as iOS lane 10 (four hours, 200 MB free floor, audio
  kept until deleted by default, per-note Keep off removes it after 7 days). At four hours the note
  is saved and recording continues in a linked part 2 (S4, `continues` = the first part's id).
- **A killed process loses at most the unsealed chunk.** The next launch finalises the note.

## Files owned

- `K/NoteRecorder.kt` (new) — chunked capture; reuses `WavHeader`
- `K/NoteStore.kt` (new) — note folders and JSON, the Kotlin twin of `NoteLibrary` (lane 01), using
  `PrivateFiles.atomic` for atomic writes
- `K/ParlaService.kt` (commands `RECORD_NOTE`, `STOP_NOTE`, admitted without accessibility consent
  or overlay; notification for note state)
- `K/Models.kt` (settings: `notesAcknowledgedAt`, `notesRoute` with values `provider` and `off`,
  default `off`) and `K/Store.kt` (`LocalDataCodec` encode and decode of those two fields)
- `android/app/src/main/AndroidManifest.xml` (only if the special-use description must mention
  notes; no new permission is expected)
- `android/app/src/test/java/dev/parla/android/NoteRecorderTest.kt`, `NoteStoreTest.kt` (new)
- `android/docs/VERIFICATION.md` (device checklist section)

## Behaviour

1. **Start** needs consent, `RECORD_AUDIO`, notification permission, a downloaded model and free
   space. First time only, the acknowledgement (S1).
2. `ParlaService` enters the foreground with type `microphone` (when the bubble is armed it is
   already in the foreground, and notification 10 is replaced). The ongoing notification reads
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
6. **Limits:** at four hours, seal, save the note and continue at once in a linked new note
   (S4), notice "Recording limit reached. Continuing in a new note." Under 200 MB free: refuse to
   start, or seal, stop and save with "Storage is almost full. Recording stopped. Saved."
   `HIDE` ("Stop parla", or declining accessibility) and the service being destroyed stop and save
   a recording note; it is never discarded.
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
- `fourHoursSavesAndContinuesInLinkedPart` (S4), `refusesStartUnderFreeSpaceFloor` (and the floor
  reached mid-recording stops and saves).
- `failedReadReopensTheMicrophoneAndRecordsAGap`, `microphoneUnavailableAtStartRemovesTheNote`.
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
