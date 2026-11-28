# Lane 04 — Timeline and transcript (core + Mac)

Wave 1 · Risk: Medium · Depends on: lane 02 (same file, `MeetingHubController.swift`)

## Goal

After a note stops recording, transcribe it without being asked and write `transcript.json`: every
line numbered, timed, and tied to the audio chunk it came from.

## What exists today (re-read)

- `MeetingHubController.transcribeRemaining()` is an explicit action. It walks sealed chunks with no
  accepted result and transcribes them one at a time.
- `MeetingRecognitionExecution.execute` calls `FileRecognitionBatch.runResult(rawOnly: true,
  timed: false, …)`. `runResult` returns `FileRecognitionBatch.Result` with `raw: String` and
  `segments: RecognitionSegments?`. `timed: true` is admitted only when
  `rawOnly && request.selection.engine == .whisper`.
- `RecognitionSegments.Cue` has `text`, `start`, `end` in 10 ms units from the start of the samples.
- `MeetingSessionStore.ChunkMetadata` gives `track`, `sequence`, `canonicalStart`, `frames`
  (16 kHz frames) and `accepted`.
- `MeetingSessionOwner.openAcceptedText` joins accepted text by track, then sequence. It is not a
  conversation in time order.
- Production `Timing` values are `pts: 0, mapping: .unknown`. There is no shared clock between the
  two tracks yet (lane 08).

## Constraints found in the code

- **Silence is an error today.** `FileRecognitionBatch.runResult` throws "No speech found — the file
  is too short or silent." before loading a model, and throws again on empty recognised text.
  `MeetingSessionOwner.RawResult.init` rejects empty text. `transcribeRemaining` catches outside
  its loop, so the first silent chunk stops everything after it. The no-model property is pinned by
  `testEmptyTooShortAndSilentSavedAudioNeverConstructRecognizer` and must be kept.
- `openAcceptedText` returns one joined string. Rebuilding a transcript after a restart needs each
  chunk's accepted text separately; only `MeetingSessionStore.readAccepted` gives that.
- `transcribeRemaining` requires the page to be open (`admits`). Lane 02 separates that.
- Accepted text is bounded at 65,536 bytes a chunk and 1,048,576 bytes a session
  (`resultBytes`, `resultAggregate`). The transcript file cap of lane 01 does not raise that.
- Manual transcription is pinned by `testProductionDualSourcesDrainBothAndTranscribeOnlyOnRequest`.
  Notes change it on purpose.

## Decisions

- **A silent or too-short chunk is "no speech", not a failure.** `FileRecognitionBatch` throws a
  typed `NoSpeech` error (same message as today for its other callers) for its two silence cases.
  The notes loop records the chunk as silent and goes on to the next one. Nothing is written to the
  ledger for it, and no model is built for it.
- **One failed chunk does not stop the rest.** A chunk that fails for any other reason becomes a gap
  in the transcript, and the loop continues.
- **The accepted result stays raw text.** The ledger contract is unchanged. Cues travel beside it,
  in memory, to the transcript builder.
- **Approximate ordering now.** A line's time is its chunk's `canonicalStart` plus the cue offset.
  Both tracks are taken to start together. `transcript.json` records `approximate: true`.
- **No cues, no problem.** Apple Speech and Parakeet give text only. Their chunk becomes one line
  spanning the chunk (30 seconds at most). Proof still works, more coarsely.
- **Transcription is automatic for notes.** The user never presses "Transcribe".

## Files owned

- `Sources/ParlaCore/NoteTranscript.swift` (new)
- `Tests/ParlaCoreTests/NoteTranscriptTests.swift` (new)
- `Sources/Parla/MeetingRecognitionExecution.swift` (`execute`, `Job.put`/`take`)
- `Sources/Parla/FileRecognitionBatch.swift` (`NoSpeech`)
- `Sources/Parla/MeetingSessionOwner.swift` (`acceptedTexts`, below)
- `fixtures/notes-v1.json` (add `transcriptCases`: builder inputs and expected transcripts)
- `Sources/Parla/MeetingHubController.swift` (processing step after stop; lane 02 lands first)
- `Tests/ParlaTests/MeetingRecognitionExecutionTests.swift`, `MeetingHubControllerTests.swift`

## Interface

```swift
public struct NoteTranscript: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        public let id: Int          // 1-based, in time order
        public let track: Int       // 0 = microphone, 1 = application
        public let start: Int64     // ms from the start of the recording
        public let end: Int64
        public let text: String
        public let audio: String    // what the line plays from: chunk id (Mac) or chunk file name (phones)
        public let offset: Int64    // ms into that audio piece
    }
    public struct Gap: Codable, Equatable, Sendable { public let track: Int; public let start: Int64; public let end: Int64? }
    public struct Cue: Equatable, Sendable { public let start: Int64; public let end: Int64; public let text: String } // 10 ms units
    public struct Chunk: Equatable, Sendable {
        public let audio: String, track: Int
        public let start: Int64, duration: Int64   // ms; on the Mac canonicalStart / 16 and frames / 16
        public let text: String?    // nil: silent, or no result
        public let cues: [Cue]?     // nil: engine gave no timing
        public let lost: Bool       // capture lost it (stage .unavailable or .interrupted) or recognition failed
    }
    public static let maximumLines = 20_000
    public let lines: [Line], gaps: [Gap], approximate: Bool, speakers: [String]
    public static func build(chunks: [Chunk], speakers: [String], measuredGaps: [Gap], approximate: Bool) -> NoteTranscript
    public var plainText: String { get }       // "[12:04] You: text" per line, for copy and export
}
```

## Builder rules

1. A chunk with cues yields one line per non-empty cue: `start = chunk.start + cue.start * 10`,
   `offset = cue.start * 10`.
2. A chunk with text and no cues yields one line: `start = chunk.start`,
   `end = start + chunk.duration`, `offset = 0`.
3. A chunk with no text and `lost == false` yields nothing (silence or too short).
4. A chunk with `lost == true` yields `Gap(track, start, end)` for its span. A `lost` chunk with
   zero duration yields `Gap(track, start, nil)`: something is missing and its length is unknown.
5. Sort lines by `(start, track)`, then number them from 1. Whitespace-only text is dropped. Text is
   trimmed. Past `maximumLines` the builder stops and adds `Gap(0, lastEnd, nil)`.
6. `gaps` is the builder's gaps plus `measuredGaps`, sorted by start.
7. `speakers` is empty for a single-track note and `["You", "Others"]` with an app track.
   `plainText` omits the speaker when `speakers` is empty: `"[0:32] hello"`.

## App changes

- `MeetingRecognitionExecution.execute` passes `timed: job.context.configuration.request.selection.engine == .whisper`.
  `Job` carries `RecognitionSegments?` beside the bytes. The bytes written as the accepted result
  must be the same text the untimed call produced; a test pins this.
- `MeetingSessionOwner.acceptedTexts(authorized:) async throws -> [(chunk: UUID, text: String)]`
  reads each accepted result through `store.readAccepted`, with the same state checks and the same
  entered-read rule as `openAcceptedText`.
- After `finishStopSaving` succeeds for a note: set `status = .transcribing`; for each sealed chunk
  without a result, transcribe it (the per-chunk body of `transcribeRemaining`), treating `NoSpeech`
  as silent and any other error as lost; collect cues per chunk id; then read `acceptedTexts`,
  build, `writeTranscript`, and set `status = .ready`. (Lane 07 inserts the notes step before
  `.ready`.)
- If every chunk that had speech failed: `status = .failed`, `failedStep = "transcript"`,
  `failure = "This recording couldn't be transcribed."`. If only some failed, the note still becomes
  ready; lane 07 shows the gaps with Retry.
- A recording where no chunk has text: `status = .ready`, empty transcript; lane 07 shows
  "Nothing was heard in this recording."
- Cues exist only in memory. If the app quits between a chunk's result being accepted and the
  transcript being written, that chunk falls back to rule 2 on the next run. That is acceptable.

## Tests first

`NoteTranscriptTests`:

- `testCuesBecomeLinesWithChunkOffsets` — one chunk, `start: 30_000`, cue
  `(start: 250, end: 400, "hello")` → line `start == 32_500`, `offset == 2_500`.
- `testTextWithoutCuesSpansTheChunk`.
- `testTwoTracksInterleaveByStartThenTrack` — equal starts put track 0 first; ids are 1, 2, 3.
- `testLostChunkBecomesGapAndNoLine`.
- `testLostChunkWithoutFramesHasOpenEndedGap`.
- `testSilentChunkYieldsNothing`.
- `testWhitespaceCuesDropped`.
- `testLineCapAddsOpenGap`.
- `testPlainTextFormat` — `"[0:32] You: hello"` with two speakers, `"[0:32] hello"` with none.
- `testFixtureTranscriptCases` — every case in the fixture builds to its expected transcript.
- `testCodableRoundTrip`.

`MeetingRecognitionExecutionTests`:

- `testWhisperRequestsTimedAndKeepsRawBytesIdentical`.
- `testAppleSpeechRequestsUntimedAndReturnsNoCues`.

`MeetingHubControllerTests`:

- `testStopTranscribesAutomaticallyAndWritesTranscript`.
- `testSilentChunkIsSkippedWithoutModelAndLaterChunksStillTranscribed`.
- `testOneFailedChunkBecomesGapAndNoteIsReady`.
- `testAllSpeechChunksFailingMarksFailedWithTranscriptStep`.
- `testTranscriptRebuildsFromAcceptedTextsAfterRestart`.
- `testSilentRecordingBecomesReadyWithEmptyTranscript`.

## Acceptance

The suites pass. Stopping a note produces `transcript.json` with numbered, time-ordered lines and no
user action. With Whisper selected, lines are sentence-sized; with another engine, chunk-sized.
