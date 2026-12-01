# Lane 13 — Android transcript and notes

Wave 4 · Risk: Medium · Depends on: lanes 06, 12

Code facts were re-read against `14104da` (lane 12's first step).

## Goal

Turn a recorded note's chunks into `transcript.json` and `notes.json`, with the same rules and the
same results as the Swift code.

## What exists today (re-read at `14104da`)

- `android/native/bridge.cpp` already has a timed entry point,
  `Java_dev_parla_android_WhisperJni_recognizeTimed`, beside the text-only `recognize`. Both share one
  native `recognize(…, timed)`. The timed call sets `no_timestamps = false` and returns a binary
  payload (`timedPayload`, little-endian): `u32` count, then per segment `i64 t0`, `i64 t1`,
  `u32` length and the raw UTF-8 bytes, at most 10,000 segments and 1 MiB of text. The text-only
  call also decodes with timestamps past 30 seconds (`bridge_policy.h` `decode_timestamps`, the F3
  fix) but still returns text only.
- The timed call refuses two cases before decoding: a model with two text layers whose vocabulary is
  not 51,866 ("Timestamps aren't available for this speech model."), and a multilingual model with
  language `auto` ("Choose a language to transcribe with timestamps.").
- Kotlin: `SpeechNative.recognizeTimed` and `WhisperJni.recognizeTimed`; `NativeSegments.parse`
  validates the payload (a timing refusal keeps the raw text and drops cues); `Cue(text, start, end)`
  in whisper 10 ms ticks; `TimedTranscript(text, sampleCount, cues)`;
  `LocalSpeech.transcribeTimed(samples: FloatArray, model, catalog, words, language, timing)`. File
  import (`AudioImport`, subtitle export) is its only caller. Tests:
  `SubtitleExportTest.nativeSegmentsAreValidatedAndATimingRefusalKeepsTheRawText` and
  `timedTranscriptionUsesTheTimedNativeCallAndTheSameAdmission`.
- `LocalSpeech.transcribe` parses a WAV (`WavInput.read`, ten-minute cap), calls
  `SpeechNative.recognize`, and returns a string. `NativeTasks` runs native work one at a time.
  `WavInput.admit` refuses audio under 6,400 samples or with RMS under `1e-4` before any native
  call; it throws (`require`) with a message, it does not return a "no speech" result. An empty
  native result throws "No speech recognized…".
- `ApiClient.generate` sends text to Anthropic `/v1/messages` or an OpenAI-compatible
  `/chat/completions`, with a 2 MiB response cap. It already takes `sendTimeoutMs`, but it always
  wraps the text in the cleanup prompt (`PromptBuilder`); the plain completion is the private
  `complete`. The client's connect, read and write timeouts are 15 seconds regardless; `execute`
  sets only the per-call timeout from `sendTimeoutMs`.
- Keys are stored per provider scope by `ProviderKeys` (encrypted files under `provider-keys`);
  `provider-key.enc` is the legacy file.
- Cancelling recognition signals at once, but the native call owns its resources until it really
  exits (`cancellationSignalsImmediatelyButNativeExitOwnsResourcesAndBlocksNextCall`).
- There is no on-device text model.

## Decisions

- **The existing timed entry point returns segments.** `recognizeTimed` and `NativeSegments` are
  reused as they are; the text-only call is untouched. No native change is needed.
- **Kotlin twins of the Swift rules, proven by shared fixtures.** `NoteTranscript`, the parser and
  validator of `NoteGenerator`, and the kinds table are ported, not bridged. `fixtures/notes-v1.json` is the
  contract.
- **Notes need the provider on Android, and the user must choose it.** `notesRoute` is `off` by
  default. Only `provider` sends transcript text. With `off`, the note is its transcript and the
  screen offers the setting.
- **A silent chunk is "no speech", not a failure,** as in lane 04. `transcribeTimed` reports it
  without calling native code.
- **Transcribe while recording**, one chunk at a time on `NativeTasks`, yielding when the device
  reports thermal status `THERMAL_STATUS_SEVERE` or higher, or battery saver is on.

## Constraints found in the code

- With a multilingual model and language `auto`, the timed call is refused before decoding. The
  lane 04 builder already accepts a chunk with text and `cues: null` (one line per chunk); which
  call a note chunk uses in that case is not settled by this lane.
- `transcribeTimed` takes decoded samples; a chunk is read with `WavInput.read(file, admitSpeech =
  false)` and checked against `WavInput.admit`'s rule before the call, so a silent chunk never
  reaches native code.

## Files owned

- `K/LocalSpeech.kt` (only if a chunk entry point beside `transcribeTimed` is needed)
- `K/NoteTranscript.kt`, `K/NoteGenerator.kt`, `K/NoteKinds.kt`, `K/NoteProcessor.kt` (new)
- `K/ApiClient.kt` (a public plain-completion call taking system text, user text and a deadline,
  with read and write timeouts that follow the deadline; `generate` unchanged)
- `android/app/src/test/java/dev/parla/android/NoteTranscriptTest.kt`, `NoteGeneratorTest.kt`,
  `NoteKindsTest.kt`, `NoteProcessorTest.kt` (new)

## Native contract

The existing one, unchanged: `recognizeTimed(...)` takes what `recognize` takes and returns the
binary payload described above, parsed by `NativeSegments.parse`. Cue times are 10 ms ticks.
Cancellation and resource ownership follow `recognize`.

## Behaviour

1. `LocalSpeech.transcribeTimed(samples, …): TimedTranscript` transcribes one 30-second chunk;
   `cues` may be null when native timing was refused, and the text is kept.
2. `NoteProcessor` transcribes sealed chunks in order during and after recording, marks each
   `transcribed` in `capture.json`, then builds `transcript.json` with lane 04's builder rules and
   `approximate: false` (chunk times come from the manifest's clock).
3. If the process dies, the next app start resumes with untranscribed chunks. Until then the note
   row says "Finishes when you open Parla."
4. Notes, only when `notesRoute` is `provider`: `NoteGenerator.generate` with
   `providerWindowBytes`, calling the new plain completion with a 90-second deadline and the lane 05
   prompt. `NoteProcessor.regenerate(id, kind)` serves a kind change. Parsing, validation, windows, retry-once and merge are
   identical to lane 05.
5. Failures use lane 07's wording and leave the transcript available.

## Tests first

`NoteTranscriptTest`, `NoteGeneratorTest`, `NoteKindsTest`: the `transcriptCases`, `parseCases` and
`kinds` of `fixtures/notes-v1.json`, each giving the expected result.

The timed payload is already covered by `SubtitleExportTest`; no new native or parser test.

`NoteProcessorTest`: `chunksTranscribedInOrder`, `pausesWhenThermalSevere`,
`resumesUntranscribedChunksAfterRestart`, `routeOffProducesTranscriptOnlyEvenWithAKey`,
`providerFailureKeepsTranscriptAndMarksFailed`, `silentChunkSkipsNativeAndIsNotAFailure`,
`cancelWaitsForNativeExitBeforeDeletingChunk`, `plainCompletionDoesNotUseCleanupPrompt`.

## Checks

`python3 android/evidence/desktop-replacement/check-with-jdk17.py`. The native checks
(`python3 android/native/check-compile.py`, `bridge_policy_test`) only if native code changes.

## Acceptance

The checks pass. Every shared fixture case gives equal results in Swift and Kotlin. Dictation's
recognition call and output are unchanged.
