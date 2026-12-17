# Lane 08 — Capture clock and gaps (Mac)

Wave 2 · Risk: High · Depends on: lane 04 · May follow version 1

## Goal

Know, from the moment of capture, when each stretch of audio happened, so the two tracks line up
exactly and a dropout inside a living source shows as "Not captured, 14:02 to 14:40."

Version 1 works without this lane: lane 04 orders lines approximately, and a lost source ends the
note and starts a linked one (README decision 9), so the loss is visible as the boundary between two
notes. This lane covers what that leaves: drift between the two tracks, and silent dropouts where a
source stays alive but delivers nothing for a while.

## What exists today (checked against the source)

- Every production `MeetingSession.Timing` is `pts: 0, denominator: 1, sample: 0, rate: 16_000,
  mapping: .unknown` (`MeetingHubController` at start, `MeetingSessionOwner` at chunk submit).
- The model supports real timing: `Timing`, `Segment(timing, canonicalStart)`,
  `Gap(kind: .measured | .unknown, …)`, `MeetingSessionStore.boundary(session:source:segment:gap:evidence:authorized:)`,
  and the owner's `reserveEvent` and `boundary`. No production code calls them.
- `MeetingAudioIngress.receive(_:canonical:input:)` takes samples with no timestamp. A track's
  position only counts accepted frames, so a silent hiatus is not measured.

## Constraints found in the code

Each of these blocks the obvious implementation. All were confirmed in the source.

1. **Validated starts are refused.** `MeetingSessionOwner.startSingleSource` and `startSources`
   require `segment.timing.mapping == .unknown`, zero `pts` and `sample`, and denominator 1. Pinned
   by `testSingleSourceInvalidDeclarationsRefuseBeforeValidationStartOrStoreIO` and
   `testDurableEdgesKeepExistingTooShortRuleAndUnknownTiming`.
2. **The boundary path is closed to streaming.** `reserveEvent` begins
   `guard streamIngress == nil else { throw … .stale }`, and production capture always streams. A
   stream's chunk `sequence` is also counted separately from the ledger sequence that gaps consume.
3. **A gap must belong to the current segment and start at or after that segment's anchor**
   (`MeetingSessionStore.boundary`, `Ledger.validate`). One call that both opens a new segment at
   the arrival time and records a gap starting earlier cannot pass. A validated gap also needs
   matching `evidence`. See `testGapDomainsAcrossSegmentsEpochsAndIndependentSources`.
4. **Timing failures surface as `Failure.schema`.** `Ledger.validateTiming` uses `require`; the
   named reasons (`.overlap`, `.reordered`, `.invalidPTS`, `.crossEpoch`) are vocabulary, not what a
   caller receives. A refused chunk is lost audio.
5. **The host timestamp is thrown away before any of this code sees it.**
   `AudioRecorder`'s `MeetingTransport.start` installs the microphone tap as
   `{ buffer, _ in gate.receive(buffer) }`; its `NativeMeetingConverter` owns the conversion delay.
   The app-audio path carries `ApplicationBorrowedPCM`, which has no timestamp field.
6. **A source cannot restart inside a recording** (`MeetingSelectedApplicationCapture`: "no retry or
   successor"; `testSourceChangeRefusalAndObservedLossNeverRetarget`). This lane does not change
   that.
7. **Timing tests are their own suite:** `MeetingSessionTimingTests`, in `MeetingSessionTests.swift`.
   A filter of `MeetingSessionTests` does not run it.
8. `Timing.validate()` requires `denominator` in `1...1_000_000`.

## Decisions

- **Anchor once per segment; derive chunk times from sample counts.** A segment's `pts` is the host
  time of its first frame. Each chunk's `pts` is computed exactly from that anchor and the chunk's
  sample position. Per-callback host times only *detect* a dropout; they are never stored per
  chunk, so jitter cannot make two chunks overlap.
- **A dropout is two ledger steps, in this order:** first a measured gap on the *current* segment
  (it starts where the samples say the audio should have continued), with the arrival timing as
  evidence; then a new segment anchored at the arrival.
- **Units:** `pts` in microseconds, `denominator` `1_000_000`, on one continuous host clock used by
  both sources, so validated times on the two tracks are comparable.
- **When in doubt, stay unknown.** A source that cannot give a trustworthy host time keeps
  `.unknown`, exactly as today, and lane 04's approximate ordering applies to the whole note.
- **Dropout threshold: 500 ms** later than the sample count predicts.

## Files owned

- `Sources/ParlaCore/AudioRecorder.swift` (`MeetingTransport.start`: pass the tap's time on)
- `Sources/ParlaCore/MeetingAudioIngress.swift` (`receive` gains `hostMicros: Int64?`; `Delivery`
  gains the dropout it observed, if any)
- `Sources/ParlaCore/MicrophoneCapture.swift`, `Sources/Parla/MeetingMicrophoneCapture.swift`
- `Sources/ParlaCore/MeetingApplicationAudioCapture.swift` (`ApplicationBorrowedPCM` carries the
  IO callback's host time), `Sources/Parla/MeetingSelectedApplicationCapture.swift`
- `Sources/Parla/MeetingSessionOwner.swift` (accept validated starts; a streaming path for
  boundaries; chunk `Timing`)
- `Sources/Parla/MeetingHubController.swift` (segment `Timing` at start)
- `Sources/ParlaCore/MeetingSessionStore.swift` (`Metadata` exposes `segments`, `gaps`, and each
  chunk's `segment` index and `timing`)
- `Sources/Parla/NoteTimeline.swift` (new; turns store metadata into `NoteTranscript.Chunk` values
  and gaps. It lives in the app target because the shared `NoteTranscript.swift` must not import
  the meeting store: iOS compiles it without the meeting modules.)
- the matching test files, and `docs/qualification/macos/2026-12-capture-clock.md` (new checklist)

## Behaviour

1. Each source passes the host time of the first frame of every buffer it delivers, adjusted for
   the converter's delay. If the timestamp's host-time flag is not valid, it passes nil.
2. A source declares at start whether it will supply host times. If so, its first segment is
   admitted `.validated` with the anchor taken from its first buffer; otherwise `.unknown`. The
   owner's start checks accept either, and nothing else changes for `.unknown`.
3. Expected host time for frame `n` in a segment is `anchor + (n - canonicalStart) * 1_000_000 / 16_000`.
   If a buffer arrives more than `500_000` µs later than that, the ingress closes the current buffer
   at that frame and reports the dropout with the next `Delivery`.
4. For a reported dropout the owner publishes, before the chunk that follows it: a boundary with
   `Gap(kind: .measured, start: expected, extent: arrival - expected)` on the current segment and
   the arrival `Timing` as evidence; then a boundary opening a new `Segment` anchored at the arrival.
   Both use one ledger sequence shared with chunks.
5. `NoteTimeline` places chunks:
   `start = (segment.pts - earliestAnchor) / 1000 + (chunk.canonicalStart - segment.canonicalStart) / 16`,
   passes ledger gaps as `measuredGaps`, and sets `approximate: false`. If any segment of the note is
   `.unknown`, the whole note uses lane 04's rules and `approximate: true`.

## Tests first

`MeetingAudioIngressTests`:

- `testSteadyHostTimesProduceNoDropout` — ±20 ms jitter over 240 buffers.
- `testLateBufferBeyondThresholdReportsDropoutAtExactFrame`.
- `testNilHostTimeNeverReportsDropout`.

`MeetingSessionTimingTests` and `MeetingSessionStoreTests`:

- `testDerivedChunkTimingNeverOverlapsUnderJitter` — the ledger accepts 120 chunks whose callbacks
  jittered ±50 ms.
- `testGapOnCurrentSegmentThenNewSegmentIsAccepted`.
- `testGapStartingBeforeItsSegmentAnchorIsStillRefused` — the existing rule is intact.
- `testUnknownSegmentStillAcceptedAsToday`.

`MeetingSessionLifecycleTests`:

- `testValidatedSingleSourceStartIsAdmitted` — and the two existing tests in constraint 1 are
  updated on purpose, named in the commit message.
- `testStreamingDropoutPublishesGapThenSegmentBeforeNextChunk`.
- `testSourceLossStillEndsRecordingAndNeverRestarts`.

`NoteTimelineTests` (`Tests/ParlaTests`):

- `testValidatedSegmentsPlaceTracksOnOneClock` — the app track anchored 180 ms after the mic sorts
  its first line 180 ms later.
- `testMeasuredLedgerGapAppearsInTranscript`.
- `testAnyUnknownSegmentKeepsApproximate`.

Run with `swift test --filter MeetingSessionTimingTests` as well as the suites above.

## Hardware checklist (a person, on a Mac; record results in the qualification file)

No result may be written by an agent. Each row: what was done, what the note showed, pass or fail.

- Mute and unmute the call app's output device for 30 seconds mid-recording.
- Switch from the built-in microphone to AirPods mid-recording.
- Close the lid for 30 seconds and reopen.
- Record 55 minutes on both tracks; compare a clap heard on both tracks at the start and the end.
- Quit the call app mid-recording: the note ends and a linked microphone-only note begins.

## Acceptance

The suites pass. Existing recordings still open (their segments are `.unknown`). No chunk is refused
in the jitter tests. The hardware checklist exists and is unfilled until a person runs it.
