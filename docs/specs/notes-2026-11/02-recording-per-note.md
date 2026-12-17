# Lane 02 — One recording per note, app-level lifetime (Mac)

Wave 1 · Risk: High · Depends on: lane 01

## Goal

Every recording lands in its own note folder, more than one can be kept, and a recording no longer
stops because the user left a page or closed the Hub window.

## What exists today (re-read)

- `MeetingHubController.Dependencies.makeStore` builds one `MeetingSessionStore` rooted at
  `Application Support/Parla/meeting-session` (`configureMeetingHub` in `main.swift`).
- A second recording is refused while that slot holds a session: `startAndSave` and
  `startMicrophoneConsented` both require `owner?.metadata == nil` ("Delete the saved meeting before
  recording another.").
- `leavePage()` and `windowClosed()` call `stopAndSave()` and `cancelTranscription()`. `openPage()`
  stops an active capture. Authority fences compare `pageLifetime`.
- `CaptureAdmission.Owner.meeting` holds the single capture lease while a meeting records.

## Constraints found in the code

- `MeetingHubController.admits` begins with `page &&`. Start, and every step of transcription,
  test it. Capture and processing admission must be separated from page admission, not just the
  `pageLifetime` comparisons.
- `cancelTranscription()` does not release the owner. The recognition task, its borrow and the
  output hold must actually finish (`MeetingRecognitionExecution.settled()`, the owner's
  `committedDetach`) before another owner is built on a different root. Pinned by
  `testActualAcquisitionAndConsumerIntervalsHoldEnteredLifecycleDrain` and
  `testConsumerExitDuringHeldDeletionIntentRetiresBorrowOnSuccessAndFailure`.
- Expiry has two levels. Raw audio goes at `rawDeadline` (`sweepRawAudio`; text and metadata stay,
  chunks report `audioRemoved`). The whole store goes at `RecordingPolicy.transcriptRetention`
  (30 days), when `evaluateExpiry` deletes it. `metadata.expired` means the second, not the first.
- Existing exports are guarded against writing into the one current store root
  (`withExportProtection`; `testActualCallerGuardKeepsIncumbentProtectionUnionAndSavedMemberIdentity`).
  With many roots, that guard must cover every note's `recording/`.
- These tests pin behaviour this lane changes on purpose: `testSourceChangeAndPageExitRevokeConsent`,
  `testPageAndWindowRevocationRequireFreshApplicationConsent`,
  `testFrozenUIDFocusAndPageStopUseSameBinder`.

## Decisions

- **Keep `MeetingHubController` and `MeetingSessionOwner`.** No second capture controller.
- **`HubMeetingModel` stays** as the controller's published capture state; `main.swift` and the
  controller tests depend on it.
- **One owner at a time.** The controller holds the owner for the note that is recording or being
  processed. Other notes are shown from their derived files and need no store.
- **A queue, derived not stored.** Notes waiting for transcript or notes are the library records
  whose `status` is `saved`, `transcribing` or `writing`, oldest first. No queue file.
- **Recording beats processing.** Starting a recording while another note is processing cancels
  that processing, waits for it to settle and detach, sets that note back to `saved`, and resumes
  the queue after the recording stops. The pill shows "Starting" during the wait.
- **Audio housekeeping.** At launch and once a day, when nothing is recording or processing: for
  each note whose `audioExpires` has passed and that is not kept, open its store, run the existing
  expiry, close it. One note at a time.
- **Audio retention (S2).** `RecordingPolicy.successfulAudioRetention` becomes
  `604_800_000_000_000` (7 days), equal to `failedAudioRetention`. Keep stays as it is, but **every
  note is kept by default** (README S2): after a successful stop, once the store is idle, call
  `setKeep(true)` and record `audioKept: true`, `audioExpires: nil`. Housekeeping never opens a kept
  note. If whole-store expiry (`transcriptRetention`) would still remove a kept store's audio, notes
  skip it: the library runs expiry only for notes with Keep off. Test
  `testNewNoteIsKeptByDefault`.

## Files owned

- `Sources/Parla/MeetingHubController.swift`
- `Sources/Parla/main.swift` (`configureMeetingHub`, and the startup call to `maintainSavedMeeting`)
- `Sources/ParlaCore/MeetingSession.swift` (`RecordingPolicy` constant only)
- `Tests/ParlaTests/MeetingHubControllerTests.swift`, `MeetingHubCompositionTests.swift`,
  `MeetingSessionLifecycleTests.swift`, `B43MeetingReleaseBlockerTests.swift`,
  `MeetingRecordingPolicyTests.swift` (both targets)
- `docs/features/meeting-workspace.md` (add a dated section; do not rewrite history)

## Changes

1. `Dependencies.makeStore` becomes `makeStore: (URL) -> MeetingSessionStore`. `Dependencies` gains
   `library: NoteLibrary`.
2. Start: create the `NoteRecord` (`status: .recording`, sources from the selection), then build the
   owner on `library.recordingRoot(id)`. If start fails before any audio is admitted, remove the
   note. The `owner?.metadata == nil` guards go; the guard that remains is "no capture is active".
3. Stop: on `finishStopSaving` success set `status = .saved`, `durationMs` from the longest
   track's `captured` frames (`frames / 16`), and `audioExpires` from the store's raw-audio
   deadline. Then run the queue. `audioExpires` and `audioKept` are refreshed whenever the store
   reports a change.
4. Lifetime: `leavePage`, `windowClosed` and `openPage` no longer stop capture or cancel
   processing. Split `admits` into a page part (text reads, copy) and an app part (capture,
   processing). They still revoke text reads (`owner?.revokeTextReads()`), because open text is a
   page concern. Replace the `pageLifetime` comparison in capture fences with an app-lifetime token
   that changes only when the app quits. Quit and update keep stopping and saving through the
   existing coordinator.
5. Legacy slot: at startup, if the legacy root holds a session and no note has
   `legacyRecording == true`, create that note with `status: .saved`.
6. Deleting a note: run the existing delete flow on that note's owner, then `library.remove(id)`.
   When a store's whole-session expiry deletes it, the note folder and its derived files stay.
   Export protection covers every note's `recording/` root.
7. Expose to lanes 03, 04 and 07:

```swift
extension MeetingHubController {
    enum NoteEvent: Equatable {
        case started(UUID, sources: String)
        case stopped(UUID, reason: MeetingSession.Reason)   // .normalStop, .frameCeiling, .slotExhaustion, .ioRefusal, …
        case sourceLost(UUID, label: String)                // the app's audio ended; the note was stopped and saved
        case sourceRefused(label: String)                   // app audio could not start
    }
    var activeNote: UUID? { get }                       // recording or processing
    var busy: Bool { get }                              // true while any note records or is processed
    func startNote(source: SourceChoice, continuing: UUID?) -> UUID?   // nil when refused; the reason is in model.message
    func stopNote()
    func deleteNote(_ id: UUID) async throws            // throws .held while busy
    func setKeepAudio(_ id: UUID, _ keep: Bool) async throws   // throws .held while busy
    func retryNote(_ id: UUID)                          // re-queues from note.json failedStep
    var onNoteChanged: ((UUID) -> Void)? { get set }    // fired after any note.json change
    var onNoteEvent: ((NoteEvent) -> Void)? { get set }
}
```

## Tests first

Existing tests that pin the old policy must be changed on purpose, one commit, with each changed
assertion named in the commit message. `B43MeetingReleaseBlockerTests` is a release gate: change
only the assertions about the single slot and page lifetime.

New or changed, in `MeetingHubControllerTests` unless noted:

- `testSecondRecordingStartsWhileFirstIsSaved` — after one stop, `startNote` returns a new id and
  two notes exist in the library.
- `testLeavingPageDoesNotStopRecording` — `leavePage()` during capture leaves `activeNote` set and
  the owner state `.recording`.
- `testWindowCloseDoesNotStopRecording`.
- `testQuitStillStopsAndSaves` (`MeetingSessionLifecycleTests`) — unchanged behaviour, re-asserted.
- `testStartFailureBeforeAudioRemovesNote`.
- `testStartDuringProcessingCancelsAndRequeues` — note A `transcribing`; `startNote` makes A
  `saved`; after stop, A is processed before B.
- `testLegacySlotAdoptedOnce` (`MeetingHubCompositionTests`) — two launches create one note.
- `testDeleteRunsStoreDeleteBeforeLibraryRemove` — if the store delete throws, the note folder
  still exists.
- `testSuccessfulAudioRetentionIsSevenDays` (`MeetingRecordingPolicyTests`).
- `testStartWaitsForProcessingToSettleBeforeNewOwner`.
- `testOffPageStartAndProcessingAreAdmitted` — both work with `page == false`.
- `testExportDestinationInsideAnyNoteRecordingIsRefused` (`MeetingHubCompositionTests`).
- `testHousekeepingExpiresAudioOnlyWhenIdle`.
- `testFrameCeilingStopEmitsStoppedEventWithReason`.
- `testAppSourceLossEmitsSourceLostAndSavesNote`.

## Review focus for this lane

- App quit or crash mid-recording: on next launch the note is listed, `status` becomes `saved`,
  and its sealed audio is intact (existing `bootstrap()` recovery, now per note root).
- A note folder whose `recording/` is missing or unreadable must not block the library or a new
  recording.

## Acceptance

The listed suites pass. Recording twice in a row produces two notes without deleting anything.
Closing the Hub during a recording does not end it. The old slot's meeting appears as a note.
