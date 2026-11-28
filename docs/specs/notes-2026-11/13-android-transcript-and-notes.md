# Lane 13 — Android transcript and notes

Wave 4 · Risk: Medium · Depends on: lanes 06, 12

Code facts were corrected against `a4e212d` where the check found differences. Lane 12's first step
(a fresh read of the Android code) applies to this lane too.

## Goal

Turn a recorded note's chunks into `transcript.json` and `notes.json`, with the same rules and the
same results as the Swift code.

## What exists today (Android map §3, §4)

- `android/native/bridge.cpp` runs whisper.cpp with `no_timestamps = true` and returns text only.
  The vendored header exposes `whisper_full_get_segment_t0/t1`; the bridge does not return them.
- `LocalSpeech.transcribe` parses a WAV (`WavInput`, ten-minute cap), calls
  `SpeechNative.recognize`, and returns a string. `NativeTasks` runs native work one at a time.
  `WavInput.admit` refuses audio under 6,400 samples or with RMS under `1e-4` before any native
  call.
- `ApiClient.generate` sends text to Anthropic `/v1/messages` or an OpenAI-compatible
  `/chat/completions`, with a 2 MiB response cap. It already takes `sendTimeoutMs`, but it always
  wraps the text in the cleanup prompt (`PromptBuilder`); the plain completion is the private
  `complete`. Read and write timeouts are 15 seconds regardless.
- Keys are stored per provider scope by `ProviderKeys` (encrypted files under `provider-keys`);
  `provider-key.enc` is the legacy file.
- Cancelling recognition signals at once, but the native call owns its resources until it really
  exits (`cancellationSignalsImmediatelyButNativeExitOwnsResourcesAndBlocksNextCall`).
- There is no on-device text model.

## Decisions

- **A second native entry point returns segments.** The existing text-only call is untouched.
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

## Files owned

- `android/native/bridge.cpp` (new `recognizeTimed`), `android/native/bridge_policy_test.cpp`
- `K/LocalSpeech.kt` (`WhisperJni.recognizeTimed`, `LocalSpeech.transcribeTimed`)
- `K/NoteTranscript.kt`, `K/NoteGenerator.kt`, `K/NoteKinds.kt`, `K/NoteProcessor.kt` (new)
- `K/ApiClient.kt` (a public plain-completion call taking system text, user text and a deadline,
  with read and write timeouts that follow the deadline; `generate` unchanged)
- `android/app/src/test/java/dev/parla/android/NoteTranscriptTest.kt`, `NoteGeneratorTest.kt`,
  `NoteKindsTest.kt`, `NoteProcessorTest.kt` (new), `LocalSpeechModelTest.kt`

## Native contract

`recognizeTimed(...)` takes what `recognize` takes and returns UTF-8 bytes: one segment per line,
`<t0>\t<t1>\t<text>\n`, with `t0` and `t1` in 10 ms units, tabs and newlines in text replaced by
spaces. Empty result is zero bytes. It sets `no_timestamps = false` and changes nothing else about
decoding. Cancellation and resource ownership follow `recognize`.

## Behaviour

1. `LocalSpeech.transcribeTimed(wav, …): List<Cue>` reads one 30-second chunk and returns cues.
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

`LocalSpeechModelTest`: `timedOutputParsesTabSeparatedSegments`,
`timedOutputWithTabsInTextStaysThreeFields`, `emptyTimedOutputIsNoCues`.

`NoteProcessorTest`: `chunksTranscribedInOrder`, `pausesWhenThermalSevere`,
`resumesUntranscribedChunksAfterRestart`, `routeOffProducesTranscriptOnlyEvenWithAKey`,
`providerFailureKeepsTranscriptAndMarksFailed`, `silentChunkSkipsNativeAndIsNotAFailure`,
`cancelWaitsForNativeExitBeforeDeletingChunk`, `plainCompletionDoesNotUseCleanupPrompt`.

`bridge_policy_test.cpp`: the timed output formatter escapes tabs and newlines.

## Checks

`python3 android/evidence/desktop-replacement/check-with-jdk17.py`,
`python3 android/native/check-compile.py`, and the `bridge_policy_test` command documented in
`docs/specs/whisper-2026-11/08-android-language-range.md`.

## Acceptance

The checks pass. Every shared fixture case gives equal results in Swift and Kotlin. Dictation's
recognition call and output are unchanged.
