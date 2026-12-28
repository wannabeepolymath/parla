# Optional Apple Speech batch recognition (partial source qualification)

Whisper remains the default. To use Apple Speech, select it under **General → Speech recognition** or in a profile. Choose a regional **Dictation language**, such as French (Canada). A profile can also use **Same as global**. Apple Speech can’t auto-detect. With **Auto-detect**, Parla uses **English (United States)** and shows that choice before setup. Previously saved regional choices keep their exact locale.

Use **Set Up** to prepare the chosen language and **Check Again** to check availability. An unsupported locale or missing reservation blocks recognition. Choose a supported locale or another engine to continue.

Save profile edits before setup. **Set Up** allows macOS to download language assets and reserves the language for Parla. **Cancel** stops setup. **Remove** releases a reservation that Parla no longer uses. Choosing a language, starting the app or dictating never installs assets. Even preinstalled assets require setup. Parla checks the exact locale, module, device eligibility and reservation again before recognition.

The app stores a private atomic bounded record in the new `Parla-apple-speech-reservations/v1` Application Support namespace (32 locales, 16 KiB). Durable intent precedes reservation mutation. Ownership is separate from prepared state. An already-present reservation or a false reserve result does not grant release authority. Corrupt records, ambiguous interrupted intent and persistence failure preserve reservations and refuse tracking authority. Restart reconciliation never installs/reserves automatically. Global, enabled profile and live handle/pass references protect shared locales. Release applies only to a known owned, unused reservation after actual work exits; it does not delete shared disk assets. The system's reservation capacity is queried at Prepare; there is no eviction policy.

The conditional macOS-26 bottom uses SpeechTranscriber and SpeechAnalyzer, with a fresh module, analyzer and AVAudioConverter per actual pass. Framework/compiler/OS guards and runtime device availability are separate checks. It negotiates the actual format and fails conversion as a whole on error, without original-buffer fallback. Input is the existing finite 16 kHz mono Float capture (maximum 9,600,000 samples), source chunks are at most 16,000 frames, each output buffer at most 1 MiB, with a pull sequence and one app-pending output. Transcript acceptance is bounded to 1 MiB UTF-8 and 10,000 events. Rational analysis time and declared converter priming uncertainty are accounting evidence, not forced alignment or word timing.

Only final batch results are authoritative. Collector, conversion, input-accounting and finalization failure discard all fragments. Phrase spacing is preserved, exact duplicates are idempotent, and invalid/retrograde/conflicting/volatile results refuse the whole operation. Completed empty remains distinct from failure. Requested/resolved locale is separate from detected language; no detected language or confidence is fabricated. System asset revision is unknown, identity is session-fresh, and no Apple analyzer becomes a reusable Whisper resident.

Words apply to cleanup only. Apple passes never build/send Whisper vocabulary prompts or confirmed-prefix context. Explicitly required initial prompts refuse. Apple shadow streaming, progressive preview, window shortcuts and synthetic silence warmup are unsupported; final recognition uses the full original PCM. Undo Canceled Capture (B57) refuses Apple before offer/audio retention. Ordinary, command, dictated preset, result-only automation, tryout and recovery use the existing factory and output/security/storage boundaries. Text-only operations and existing offline eval branches do not gain ASR.

Recognition has a 60-second monotonic logical acceptance limit and Prepare a 180-second observation limit from actual admission; equality expires. Limit/cancel revokes publication and requests cancellation, then the queue retains native work, collector, cancellation task, observers and leases until actual exit. These are not hard-return or instant-stop guarantees. Cancel cannot prove OS download/network activity stopped; macOS may retry its initial attempt later. Progress is a bounded measured/indeterminate scalar at at most four publications per second, never fabricated bytes or readiness evidence. Rendering uses cached Apple state.

Apple admission/drain participates in actual quit and restart independently of catalog Whisper Safe Start (B53) and local cleanup (B22). Restart rejection/failure releases only restart reservations, preserving independent quit intent. A canceled quit reopens Apple admission only for deliberate new work. Safe Start remains saved and applies only to its catalog Whisper construction/explicit warmup contract.

## When the chosen engine fails

If the chosen on-device engine can't start, or its final pass fails without any text, an ordinary dictation makes one attempt with one other on-device engine:

| Chosen | Second engine |
|---|---|
| Apple Speech | The saved Whisper model |
| Parakeet | The saved Whisper model |
| Whisper | Apple Speech, only for a fixed language that is already set up |

The second engine uses the same recording, words and language. With **Auto-detect**, Apple Speech listens in US English, so Whisper is asked for English. If the second engine can't use the language, there is no second attempt. Parla never installs or reserves a language for it, and never sends the recording to Cloud.

After delivery the pill says, for example, **Apple Speech didn't work — used Whisper**. History names the model that wrote the text. Diagnostics keep the chosen engine and add `fallbackEngine`. If both engines fail, Parla shows what it would have shown without the second attempt and keeps the recording.

After a failed pass, the second attempt starts only if less than 30 seconds have passed since Parla began processing the recording. Text that arrives 90 seconds or more after that point is refused. If the chosen engine never started, there is no limit. Silence, very short audio, an empty result, a discard, a quit and password fields never cause a second attempt. Commands, Shortcuts, Undo Canceled Capture, notes, file import, templates and manual retry use only the chosen engine.

No Speech authorization prompt, entitlement, usage key, packaging resource, deployment or dependency change is introduced. Existing microphone permission remains. Native Speech/audio, real assets, device eligibility, offline behavior, download retries, cancellation latency, format/priming behavior, human quality and performance, old-OS/Intel launch/link/weak-import and old-SDK/compiler packaging remain unqualified. B23/B31 remain PARTIAL; the source-reviewed count stays 22. This work makes no quality, performance, completion or default-engine recommendation.
