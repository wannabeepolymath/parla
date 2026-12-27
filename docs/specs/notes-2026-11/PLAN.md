# Parla Notes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development
> (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use
> checkbox (`- [ ]`) syntax for tracking.

**Goal:** One recording becomes one note whose every line can show and play the words it came from,
on Mac first, then iPhone, then Android.

**Architecture:** Each note is a folder holding an unchanged capture store plus three derived JSON
files (record, transcript, notes). A pure core turns timed transcript lines into cited note items
and drops anything it cannot verify. Each platform adds its own recorder and screens on top of that
core.

**Tech Stack:** Swift 5.9 / SwiftPM (`ParlaCore`, `Parla`), whisper.cpp 1.9.1, SwiftUI and AppKit on
macOS; the generated Xcode project under `ios/`; Kotlin, Compose and JNI under `android/`. No new
dependencies.

**Spec:** [README.md](README.md) and the lane files beside this plan. Each task below is one lane.
The lane file holds the interfaces, exact values, copy and test names; this plan holds the order,
the commands and the gates. Read both.

## Global Constraints

- Locate code by symbol, never by line number.
- No build commands. Only the check commands in this file.
- No new dependency, on any platform.
- Dictation behaviour does not change. A note is never typed into the focused app.
- No audio or transcript leaves the device unless `notesRoute` is `"provider"`.
- A note item is shown only if every line it cites exists in the transcript.
- Never fabricate recordings, transcripts, device results or scores. Device and quality checklists
  are filled by a person.
- A lane edits only the files it owns; otherwise stop and report.
- Commit per lane on its own branch. Do not merge, push or open a pull request unless asked.
- `docs/HANDOFF-*.md` are the user's files. Do not touch or commit them.
- The ledger format `parla.meeting.1` and the constants `maximumChunks = 240`,
  `maximumFrames = 480_000`, `maximumTrackFrames = 57_600_000` do not change.
- Decisions S1 to S5 are signed off in the README (2026-11-29). A lane that implements one states which.

## Check commands

Mac (from the repository root):

```sh
export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
export PARLA_TEST_FIXTURE_MANIFEST="$(mktemp)"
swift test --filter <SuiteName>
```

These fail on the development machine for reasons unrelated to this work
(`docs/HANDOFF-2026-11-28.md`); do not chase them: `ActivityShadowIntegration`,
`RecognitionPreviewCapture`, `CleanupFailoverIntegration` B21, and
`MeetingSessionStoreTests.testSmallOwnedRealMeetingWrite…`.

iOS (from `ios/`): `python3 Scripts/typecheck.py` and `python3 Scripts/validate_project.py`. After
adding a file: `python3 Scripts/generate_project.py` first. Simulator tests only when a lane's suite
cannot run otherwise; shut the simulator down afterwards.

Android: `python3 android/evidence/desktop-replacement/check-with-jdk17.py`. Native:
`python3 android/native/check-compile.py`.

## Review Focus

The inputs most likely to hurt a real user that no single happy-path test covers. Each has its test
in the lane named.

1. **The app quits, crashes or is killed mid-recording.** The note must be listed afterwards with
   every sealed chunk intact. Lane 02 (`testQuitStillStopsAndSaves`, recovery per note root),
   lane 10 (`testRecoveryKeepsSealedChunksAndMarksInterrupted`), lane 12
   (`recoveryMarksInterruptedAndKeepsSealedChunks`).
2. **The model returns something other than the requested JSON, or cites lines that do not exist.**
   No line may appear with invented proof. Lane 05 (`testParseRejectsNonJSON`,
   `testParseDropsItemCitingUnknownLine`, `testFailedWindowIsRetriedOnceThenRecordedAsIncomplete`).
3. **A source disappears while recording** (the call app quits, the microphone is unplugged, a phone
   call arrives). What was recorded is saved, recording carries on with what is left, and the user
   is told. Lane 02 (`testAppSourceLossEmitsSourceLostAndSavesNote`), lane 03
   (`testSourceLostContinuesWithMicrophoneOnlyAndKeepsSetting`,
   `testRememberedAppNotRunningFallsBackToMicrophoneWithNotice`), lane 10
   (`testInterruptionSealsPartialChunkAndRecordsGap`), lane 12
   (`silencedMicrophoneOpensGapAndSavesNoZeroAudio`).
4. **Nothing was said, or almost nothing.** No model call, no invented summary. Lane 04
   (`testSilentRecordingBecomesReadyWithEmptyTranscript`,
   `testSilentChunkIsSkippedWithoutModelAndLaterChunksStillTranscribed`), lane 05
   (`testShortTranscriptSkipsModel`).
5. **The disk fills, or a write fails, during recording.** Earlier audio survives and the user is
   told. Lane 03 (disk-full notice), lane 10
   (`testManifestWriteFailureStopsRecordingAndKeepsEarlierChunks`), lane 12
   (`manifestPublishFailureStopsAndKeepsEarlierChunks`).

---

Implementation merged for lanes 01–07 and 09–15; lane 08 and the human/device gates remain open.

## Wave 1 — Mac: a note from a recording

Order: 01 → 02 → 03 and 04 (either order; 04 touches `MeetingHubController.swift` after 02) →
05 → 06 → 07.

### Task 1: Note library — [01-note-library.md](01-note-library.md)

- [ ] Create `fixtures/notes-v1.json` with `"version": 1` and `record`. Write `NoteLibraryTests` exactly as listed in the lane; run `swift test --filter NoteLibraryTests`; expect failures (type not found).
- [ ] Implement `NoteRecord` and `NoteLibrary` with the lane's signatures and caps.
- [ ] Run the suite; expect all pass.
- [ ] Commit: `feat(notes): folder-per-note library`.

### Task 2: One recording per note — [02-recording-per-note.md](02-recording-per-note.md)

- [ ] Read `MeetingHubController.swift`, `MeetingSessionOwner.swift` and `MeetingRecognitionExecution.swift` in full, and the lane's "Constraints found in the code", before editing. List in the commit body every existing assertion that will change.
- [ ] Add the new tests named in the lane; update the listed existing assertions; run `MeetingHubControllerTests`, `MeetingHubCompositionTests`, `MeetingSessionLifecycleTests`, `B43MeetingReleaseBlockerTests`, `MeetingRecordingPolicyTests`; expect the new ones to fail.
- [ ] Implement changes 1 to 7 of the lane, including the split of `admits`, the settle-then-replace rule, housekeeping and `NoteEvent`.
- [ ] Run the five suites plus `MeetingSessionStoreTests`; expect all pass (bar the known machine-only failure).
- [ ] Add the dated section to `docs/features/meeting-workspace.md`.
- [ ] Commit: `feat(notes): one recording per note, app-level lifetime`.

### Task 3: Start and stop controls — [03-start-stop-controls.md](03-start-stop-controls.md)

- [ ] Write the `HotkeyTests`, `SettingsTests` and `NoteControlsTests` cases; run; expect failures.
- [ ] Add `recordNote`, `Edge.toggleNote`, the two settings, the three `HUDState` cases with the exact strings, the menu item, and both continuations (limit reached, app audio lost).
- [ ] Run `HotkeyTests`, `SettingsTests`, `NoteControlsTests`; expect all pass.
- [ ] Commit: `feat(notes): shortcut, pill and menu bar controls`.

### Task 4: Timeline and transcript — [04-timeline-and-transcript.md](04-timeline-and-transcript.md)

- [ ] Add `transcriptCases` to the fixture. Write `NoteTranscriptTests`; run; expect failures.
- [ ] Implement `NoteTranscript` and `build` with rules 1 to 7.
- [ ] Run `NoteTranscriptTests`; expect all pass. Commit: `feat(notes): transcript builder`.
- [ ] Write the `MeetingRecognitionExecutionTests` and `MeetingHubControllerTests` cases of the lane; run; expect failures.
- [ ] Add `NoSpeech` and `acceptedTexts`; carry cues through `Job`; add the automatic processing loop that skips silent chunks and survives a failed one.
- [ ] Run both suites; expect all pass. Commit: `feat(notes): automatic timed transcription`.

### Task 5: Note generation — [05-note-generation.md](05-note-generation.md)

- [ ] Add `parseCases` to the fixture; write `NoteGeneratorTests`; run; expect failures.
- [ ] Implement `NoteDocument`, then `windows`, `prompt`, `parse` (rules 1 to 8), `generate`.
- [ ] Run `NoteGeneratorTests`; expect all pass. Commit: `feat(notes): cited note generation`.
- [ ] Write `NoteModelsTests`; add `complete(system:user:maxTokens:timeout:)` to both clients with the shared redaction, the two makers, and `notesRoute`. Leave `clean`'s 15-second default alone.
- [ ] Run `NoteModelsTests`, `SettingsTests`, and the existing cleanup client suites; expect all pass. Commit: `feat(notes): on-device and provider note models`.

### Task 6: Note kinds — [06-note-kinds.md](06-note-kinds.md)

- [ ] Add `kinds` to `fixtures/notes-v1.json`; write `NoteKindsTests`; run; expect failures.
- [ ] Implement the table; remove the placeholder kind from `NoteGenerator.swift`.
- [ ] Run `NoteKindsTests` and `NoteGeneratorTests`; expect all pass.
- [ ] Commit: `feat(notes): ten note kinds`.

### Task 7: Mac notes window — [07-mac-notes-window.md](07-mac-notes-window.md)

- [ ] Write the three `MeetingSessionStoreTests` cases for `readSource`; implement it and the owner wrapper; run; commit: `feat(notes): verified chunk audio read`.
- [ ] Write `NoteExportTests`; implement `NoteExport`; run; commit: `feat(notes): Markdown export`.
- [ ] Write the four `MeetingHubControllerTests` cases; add the notes step, the Retry table and `regenerateNote`; run; commit: `feat(notes): write notes after transcript`.
- [ ] Write `HubNotesModelTests`; implement `HubNotesModel`, then `HubNotesView` against `docs/design/parla-notes-desktop.html` and `parla-notes-kinds.html`, with the source menu; add the Notes group to `GeneralPage`; rename the `HubPage` case; delete `HubMeetingView.swift` (keep `HubMeetingModel`).
- [ ] Run `HubNotesModelTests` and every suite touched in this wave; expect all pass.
- [ ] Commit: `feat(notes): notes page replaces meetings`.

### Gate A — a person, on a Mac

- [ ] Choose "Mic and \<call app\>" in the source menu. Record a ten-minute call with ⌃⌘R. Stop.
- [ ] A note appears with a title, sections, and a time on every line.
- [ ] Open five lines; each shows words that support it and plays them.
- [ ] Quit Parla during a second recording; reopen; the note is there with its audio.
- [ ] Quit the call app during a third recording; the note is saved and a linked microphone-only note continues.
- [ ] Dictate with fn while no note records; behaviour is as before.

Do not start wave 2 or 3 until gate A passes and S1 to S4 are signed off.

## Wave 2 — Trust

Tasks 8 and 15 are independent of each other. Task 15 is needed before release. Task 8 may follow
version 1: decide at gate A.

### Task 8: Capture clock and gaps — [08-capture-clock-and-gaps.md](08-capture-clock-and-gaps.md)

- [ ] Read the lane's eight constraints and the code each names before editing.
- [ ] Write the ingress, ledger, lifecycle and timeline tests named in the lane; run; expect failures.
- [ ] Implement behaviour 1 to 5. Keep `.unknown` wherever a host time is not trustworthy.
- [ ] Run `MeetingAudioIngressTests`, `MeetingSessionTimingTests`, `MeetingSessionTests`, `MeetingSessionStoreTests`, `MeetingSessionLifecycleTests`, `NoteTimelineTests`; expect all pass.
- [ ] Create `docs/qualification/macos/2026-12-capture-clock.md` with the hardware checklist, unfilled.
- [ ] Commit: `feat(notes): capture clock anchors and measured gaps`.

### Task 15: Evaluation — [15-evaluation.md](15-evaluation.md)

- [ ] Write `NoteEvalTests`; run; expect failures.
- [ ] Implement `NoteEval` and the `parla-eval notes` subcommand.
- [ ] Run `NoteEvalTests` and the existing `EvalCorpus*` suites; expect all pass.
- [ ] Create `docs/qualification/notes/README.md` with the run steps and an empty results table.
- [ ] Commit: `feat(eval): note review sheets and scoring`.

### Gate B — the user

- [ ] Hardware checklist of lane 08 run and recorded, if lane 08 was built.
- [ ] Ten or more consented recordings scored; the gates in lane 15 met, or the numbers changed on purpose (S5).
- [ ] Decide the default route from the on-device results.

## Wave 3 — iPhone

Order: 09 → 10 → 11. Needs wave 1's core (lanes 01, 04, 05, 06).

### Task 9: iPhone notes home — [09-ios-notes-home.md](09-ios-notes-home.md)

- [ ] Write `NotesHomeTests`; add `NoteLibrary` to `CORE_SWIFT`; regenerate the project; run the two checks; expect test failures only.
- [ ] Implement `NotesHomeView` and the route change.
- [ ] Run both checks; expect clean. Commit: `feat(ios): notes home with record button`.

### Task 10: iPhone long recording — [10-ios-long-recording.md](10-ios-long-recording.md)

- [ ] Write `NoteRecorderTests`; extract the shared session and tap setup from `AudioCapture`; add the `note` session kind and route the Stop and Cancel intents; implement `NoteRecorder` (behaviour 1 to 7, 10, 11). Run checks. Commit: `feat(ios): chunked note recorder`.
- [ ] Write `NoteProcessorTests`; add the core files to `CORE_SWIFT`; add `NotesHTTP`; implement `NoteProcessor` (behaviour 8 to 9). Run checks. Commit: `feat(ios): rolling transcription and notes`.
- [ ] Extend the Live Activity and add the recording screen. Run checks. Commit: `feat(ios): recording screen and live activity`.
- [ ] Add the device checklist to `ios/docs/VERIFICATION.md`, unfilled.

### Task 11: iPhone note screen — [11-ios-note-screen.md](11-ios-note-screen.md)

- [ ] Write `NoteDetailTests`; implement `NoteDetailModel`, then `NoteDetailView` against the mockups; add the Notes group to Settings.
- [ ] Run both checks; expect clean. Commit: `feat(ios): note screen with proof`.

### Gate C — a person, on an iPhone

- [ ] The device checklist of lane 10, run and recorded.
- [ ] A 30-minute recording with the phone locked yields a note with working proof.

## Wave 4 — Android

Order: 12 → 13 → 14. Needs `fixtures/notes-v1.json` from wave 1. The Android lanes were written from
a code map that three later merges have overtaken.

### Task 12: Android note recorder — [12-android-note-recorder.md](12-android-note-recorder.md)

- [ ] Read the current Android code (capture, service, storage, provider calls, screens) and correct lanes 12 to 14 where they no longer match. Commit that as `docs(notes): Android lanes re-read` before any code.
- [ ] Write `NoteStoreTest` and `NoteRecorderTest`; implement `NoteStore`, `NoteRecorder`, the service commands and notification.
- [ ] Run the Android check; expect clean. Add the device checklist, unfilled.
- [ ] Commit: `feat(android): chunked note recorder`.

### Task 13: Android transcript and notes — [13-android-transcript-and-notes.md](13-android-transcript-and-notes.md)

- `recognizeTimed` already exists in the bridge and `LocalSpeech` (lane 13, re-read at `14104da`); there is no native step.
- [ ] Port `NoteTranscript`, `NoteGenerator` parsing and `NoteKinds`; run them against `fixtures/notes-v1.json`. Commit: `feat(android): note core, fixture-checked`.
- [ ] Add the plain completion to `ApiClient`. Implement `NoteProcessor` with its tests. Run the Android check. Commit: `feat(android): rolling transcription and notes`.

### Task 14: Android notes screens — [14-android-notes-screens.md](14-android-notes-screens.md)

- [ ] Write `NotesScreensTest` and `NoteExportTest`; implement the three screens, the tab and the Notes settings group.
- [ ] Run the Android check; expect clean. Commit: `feat(android): notes tab and note screen`.

### Gate D — a person, on an Android phone

- [ ] The device checklist of lane 12, run and recorded.

## After version 1 (not planned here)

Pause; editing generated text; sharing the microphone between a note and dictation; a single long
recording instead of linked parts; keeping the microphone running in the same note when the call
app's audio is lost; playing or deleting one note while another is processed; speaker naming; custom kinds; a double-tap fn binding; an Audio
tab; AAC storage; Linux.
