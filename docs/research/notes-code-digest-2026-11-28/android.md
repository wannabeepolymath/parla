# Android code digest — 2026-11-28

Read-only source inspection on `android/1.3.2`, HEAD `4c473f3`. No builds, tests, installations, devices or provider calls were run. Path abbreviations below expand exactly: `K/` = `android/app/src/main/java/dev/parla/android/`; `T/` = `android/app/src/test/java/dev/parla/android/`. Symbols, rather than reported line numbers, were used to locate behavior.

## 1. Audio capture

`K/WavRecorder.kt` — `WavRecorder.record(file: File, onLevel: (Float) -> Unit)` is the only current microphone recorder; `stop()` sets an atomic flag. It creates `AudioRecord` with `MediaRecorder.AudioSource.MIC`, mono PCM16 at `SAMPLE_RATE = 16_000`. Reusable memory buffers feed a disk `RandomAccessFile`; `WavHeader.create` supplies a 44-byte little-endian WAV header, finalized on exit. Constants: `MAX_SECONDS = 300`; `MAX_DATA_BYTES = SAMPLE_RATE.toLong() * 2 * MAX_SECONDS` = 9,600,000 payload bytes. Either elapsed-time or byte ceiling ends recording normally.

`K/ParlaService.kt` — `beginRecording()` owns the recorder, coroutine, `PendingOperation`, and `CaptureRecovery`. `K/BubbleWindow.kt` — `BubbleWindow` supplies tap-toggle and 350-ms hold/release controls. `K/MainActivity.kt` — `HomeScreen`/`PracticeScreen` use this same service; there is no independent in-app notes recorder. Capture requires consent, microphone permission, a downloaded model, and `ParlaAccessibilityService.captureAnchor(false, ...)` returning a safe editor. `K/ParlaAccessibilityService.kt` — `onCreateInputMethod()` is an accessibility `InputMethod` for insertion, not a second microphone path. A selectable `InputMethodService` was not found in current sources/manifest.

`K/WavRecorder.kt` — `record` rejects unavailable initialization, unsuccessful start, negative reads and empty capture; failed/canceled recordings are deleted in `finally`. Phone-call, audio-focus-loss, routed-device and framework-silencing handlers were not found in this class or `ParlaService`. Silence can instead fail later: `K/LocalSpeech.kt` — `WavInput.parse` requires at least 6,400 samples (0.4 seconds) and RMS ≥ `1e-4` for recognition, despite its “half a second” message.

`K/ParlaService.kt` — `onStartCommand` returns `START_NOT_STICKY`; Activity backgrounding alone does not stop its independent scope. Editor invalidation invokes `cancelSession`; `onDestroy` cancels work and removes the overlay/notification. OS process death cannot be assumed to execute that cleanup. `K/RecordingStore.kt` — `CaptureAudio.reserve` uses `cacheDir/audio/dictation-UUID.wav`; `ParlaService.onCreate` sweeps orphan captures there and in legacy `cacheDir/keyboard-audio`. Mid-capture cache files are not resumed. Completed recovery copies are described below; RAM results disappear on process death.

## 2. Service and permission setup

`android/app/src/main/AndroidManifest.xml` — `ParlaService` is non-exported, type `microphone|specialUse`, with a special-use description restricting capture to explicit tap/hold. Permissions: `INTERNET`, `RECORD_AUDIO`, `POST_NOTIFICATIONS`, `SYSTEM_ALERT_WINDOW`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_MICROPHONE`, `FOREGROUND_SERVICE_SPECIAL_USE`. `ParlaAccessibilityService` is protected by `BIND_ACCESSIBILITY_SERVICE`; `res/xml/accessibility_service.xml` enables interactive-window/editor access.

`K/ParlaService.kt` — `command` uses `startForegroundService` for `SHOW`/`TOGGLE`, otherwise `startService`. `activate` checks overlay/microphone permissions and calls `startForeground` with microphone plus special-use on API 34+. `HIDE` cancels and calls `stopSelf`; `CANCEL` cancels only; `STOP` finishes capture. `onCreate` creates low-importance channel `CHANNEL = "parla_dictation"`; `NOTIFICATION = 10`. `notification` is ongoing/silent, displays phase message and “parla is listening” during capture, opens MainActivity, offers Finish while recording/Cancel otherwise, plus Stop parla.

## 3. Recognition

`K/LocalSpeech.kt` — `LocalSpeech.transcribe(wav, model, catalog, words, language, validate): String` verifies the model, parses the WAV into `FloatArray`, calls `SpeechNative.recognize`, strips non-speech markers, and returns text. `WavInput.MAX_BYTES = 16000 * 300 * 2 + 65536`; parsing accepts only RIFF/WAVE PCM16 mono 16 kHz, with a separate five-minute payload cap.

`K/LocalSpeech.kt` — `WhisperJni` loads `parla-whisper`; its `recognize(...): ByteArray?` exchanges UTF-8. `android/native/bridge.cpp` — `Java_dev_parla_android_WhisperJni_recognize` runs CPU-only whisper.cpp, greedy decoding, concatenating segment text with `no_timestamps = true`. No Android segment/word result types exist. The vendor header `android/native/vendor/whisper/include/whisper.h` exposes `whisper_full_get_segment_t0/t1` and `whisper_token_data.t0/t1`, but this JNI path does not return them. `NativeTasks` serializes work; cancellation revokes delivery immediately while resources remain owned until native exit. Native initialization cannot abort.

`K/ModelCatalog.kt` — `ModelCatalog.all`: `base.en` (147,964,211 bytes), `small.en-q5_1` (190,098,681), `large-v3-turbo-q5_0` (574,041,195), with pinned SHA-256 and Hugging Face URLs. `K/ModelTransfer.kt` — `ModelManager.get` stores models/checkpoints in `noBackupFilesDir/speech-models`; downloads are explicit, resumable, verified and atomically installed. Restart discovers paused transfers without network or automatic selection. `K/SpeechLanguages.kt` — `SpeechLanguages.all` contains 100 named language codes. `SpeechLanguagePolicy.language` forces English for the first two models; multilingual supports auto/pinned codes, with native model-derived language bounds. `android/native/README.md` pins whisper.cpp v1.9.1.

## 4. Cleanup / LLM calls

`K/ApiClient.kt` — `ApiClient.generate` sends text JSON to Anthropic `/v1/messages` or an HTTPS OpenAI-compatible `/chat/completions`; no audio upload. It disables redirects, uses 15-second deadlines and `MAX_RESPONSE_BYTES = 2 * 1024 * 1024`. `K/Store.kt` — `saveBoundKey` encrypts endpoint-scoped credentials with AES-GCM into `noBackupFilesDir/provider-key.enc`, using AndroidKeyStore alias `KEY_ALIAS = "parla-provider-key-v1"`; `readKey` checks scope/readiness.

`K/Pipeline.kt` — `clean` supports raw, local snippets/replacements, ordinary cleanup, and selected transforms. `K/Models.kt` — `TransformPreset` kinds are `rewrite`/`translation`; `K/PromptBuilder.kt` requests text-only results and ordinary cleanup explicitly forbids summarizing. Dedicated summary models, schema-constrained structured outputs, tool calls or JSON response formats were not found in these paths. Arbitrary saved rewrite instructions remain possible.

## 5. Stored things users can revisit

`K/Models.kt` — `HistoryEntry(id, createdAt, raw, text, note, durationMs, revision)` has no audio reference. `LocalData` contains history, dictionary, snippets, replacements, presets and profiles. `K/Store.kt` — `LocalDataCodec` serializes schema 4 JSON to `filesDir/parla-data.json`. `K/LocalState.kt` — `update` writes before publishing and retains the first `historyLimit` rows: default 50, accepted 1–1000. New dictations prepend. Disabling history preserves existing text; updates still apply the count limit. No total JSON/text-byte cap was found in this storage path.

`K/MainActivity.kt` — `HomeScreen` groups history by date; `HistoryCard` offers Original/Cleaned, Copy, Retry and Delete; Clear removes all history. History search and manual text editing were not found. `HistoryRetry` in `K/PendingOperation.kt` creates an explicit current-settings cleanup/preset proposal; MainActivity saves accepted text with incremented revision, preserving raw text and rejecting stale/deleted sources. `K/CoreScreens.kt` — `HistoryExportControls` shares/exports plain text or Markdown; `K/HistoryExport.kt` limits sharing to `MAX_HISTORY_SHARE_BYTES = 100 * 1024`.

`K/PendingOperation.kt` — `RecoveryVault` holds one original/result/outcome in RAM, combined ≤64 KiB, for 300,000 ms or until replacement/dismissal. `K/DictationFlow.kt` — `DictationFlow.run` retains this and attempts history persistence before insertion, recording uncertain delivery before issuing the write.

`K/RecordingStore.kt` — `RecordingStore.get` uses `noBackupFilesDir/recordings`. `stash` validates completed source WAV/identity, synchronizes a `.partial` copy, then atomically publishes `recovery-TIMESTAMP-UUID.wav` before ASR. This is the validated audio recovery-copy mechanism; a separately named “verified recovery copy” feature was not found. `PrivateFiles.publish` in `K/PrivateFiles.kt` synchronizes directory publication. Defaults: `recoveryAudioEnabled = true`, seven days; accepted retention 1–30 days. Schema 1/2 migration disables retention. Admission caps are `maximumTotal = 128L*1024*1024` and fewer than 128 existing leaves; unknown/unfinished leaves count. Pruning occurs on store operations, not a scheduled background worker.

`K/AudioRecovery.kt` — `CaptureRecovery` retains completed failed-recognition audio, deletes ordinary successful raw recognition even if cleanup later fails, and marks canceled captures for purge after readers exit. Private-editor sessions never stash. History-off independently permits audio retention. `RecordingStore.descriptors/acquire/delete/clear` enforce validity, expiry and exclusive leases. `AudioRecoveryScreen` offers dates, duration, size, expiry, Play/Stop, Retranscribe/Cancel, Copy, explicit history Save, Delete/Clear. Retranscription uses frozen global settings, no provider or insertion, and keeps its source even after success/Save. Preview is screen-owned; navigation clears it, backgrounding stops playback.

Other saved lists share the JSON file: `DictionaryScreen` supports search/edit/delete/reorder, 1,000 words and 256 UTF-8 bytes per entered hint; `SnippetsScreen` supports search/CRUD, 250 snippets, 60-character trigger/4,000-character expansion UI limits (`K/MainActivity.kt`). `OutputScreen`/`ProfilesScreen` provide preset/profile CRUD and replacement add/delete (`K/CoreScreens.kt`); separate count limits/search were not found there. `K/Store.kt` — `Store.repair` and `K/DurableFile.kt` — `FileStateStorage.preserveOriginal` preserve `parla-data.pre-repair-TIMESTAMP.json`; unreadable data blocks writes/provider access. This data-repair backup is distinct from audio recovery. Manifest backup is disabled; `android/app/src/main/res/xml/data_extraction_rules.xml` excludes cloud backup/device transfer.

## 6. Audio file import

External audio import was not found in `MainActivity`, `CoreScreens`, manifest intent filters, or searches for `OpenDocument`, `ACTION_OPEN_DOCUMENT`, `MediaExtractor` and audio MIME types under current Android production sources. The only document picker is history export. `WavInput` is an internal capture/recovery parser, not an exposed import flow; MP3/M4A/video decoding is absent there. `android/docs/PARITY-1.3.2.md` lists file transcription, compressed import and saved-import ledger as planned work.

## 7. UI structure

`K/MainActivity.kt` — single `MainActivity`, Compose/Material3 `ParlaApp`, `rememberSaveable` string route, drawer and tabs: Home, Dictionary, Style, Snippets. Its route `when` also mounts Models, Profiles, Recovery audio, Data recovery, Settings, API connection, Languages, bubble controls, Account, support, Privacy and Practice. A top-level destination attaches through this route/tab structure; a persisted item type attaches through `LocalData`/`LocalDataCodec`. No Android `ViewModel` classes or Navigation component graph were found. State uses `Store`/service flows and remembered controllers. `BubbleWindow.Pill` is a custom Canvas View; Practice embeds an `EditText` through `AndroidView`.

## 8. Project mechanics and tests

`android/settings.gradle.kts` includes only `:app`; `android/app/build.gradle.kts` configures Compose plus `android/native/CMakeLists.txt`, min SDK 33, target/compile 36, Java 17, NDK 27.1.12297006, CMake 3.22.1, arm64-v8a/x86_64, version 1.3.1/code 5.

Documented commands, not executed: `python3 android/evidence/desktop-replacement/check-with-jdk17.py` invokes `./gradlew :app:testDebugUnitTest :app:lintDebug --offline --no-daemon --console=plain -Dorg.gradle.java.installations.auto-download=false -Dorg.gradle.java.installations.paths=/Library/Java/JavaVirtualMachines/temurin-17.jdk/Contents/Home` from Android. `android/docs/VERIFICATION.md` additionally records `:app:compileDebugAndroidTestKotlin`; no standalone Android typecheck command was found. `android/native/README.md` documents `python3 android/native/check-compile.py` (syntax-only, requires existing CMake configuration). `docs/specs/whisper-2026-11/08-android-language-range.md` documents `c++ -std=c++17 -Wall -Wextra -o "$TMPDIR/bridge_policy_test" android/native/bridge_policy_test.cpp && "$TMPDIR/bridge_policy_test"`.

JVM source set `T/`; each filename contains its same-named test class:

- `T/AudioRecoveryTest.kt` — `AudioRecoveryTest`: retention, quotas, privacy, leases, native drain, recovery navigation.
- `T/BubblePlacementTest.kt` — `BubblePlacementTest`: docking, safe insets, clamping, missing keyboard geometry.
- `T/DictationFlowTest.kt` — `DictationFlowTest`: persistence/delivery ordering, cancellation, transient recovery.
- `T/DurableFileTest.kt` — `DurableFileTest`: failed sync/rename and concurrent original-file reads.
- `T/HistoryExportTest.kt` — `HistoryExportTest`: missing export payload and bounded UTF-8 sharing.
- `T/InsertionLeaseTest.kt` — `InsertionLeaseTest`: invalidation, single-use consumption, release isolation.
- `T/InsertionPolicyTest.kt` — `InsertionPolicyTest`: editor identity, sensitive fields, selection/replacement/context.
- `T/LocalSpeechModelTest.kt` — `LocalSpeechModelTest`: WAV admission, languages, model verification, injected native cancellation/Unicode.
- `T/ModelTransferTest.kt` — `ModelTransferTest`: checkpoints, HTTP ranges/validators, pause/discard/install ownership.
- `T/PrivateFilesTest.kt` — `PrivateFilesTest`: filesystem aliases and directory identity changes.
- `T/ProductCoreTest.kt` — `ProductCoreTest`: shared desktop fixtures, prompts, rules, mocked provider validation.
- `T/StateOwnershipTest.kt` — `StateOwnershipTest`: consent/schema migration, persistence gates, history retry ownership.
- `T/WavRecorderTest.kt` — `WavRecorderTest`: WAV header, payload bounds and RIFF overflow.

`android/app/src/androidTest/java/dev/parla/android/DeviceSafetyTest.kt` — `DeviceSafetyTest`: synthetic encrypted-key corruption/recovery and stopping before microphone startup. `android/native/bridge_policy_test.cpp` — `main`: prompt budgets and model language-count arithmetic. These do not establish real-device recording/interruption behavior.

## 9. Relevant documents and branch changes

Policies/plans must be read with their vintage:

- `android/README.md`: “Recovery audio is separate from text history.” Also documents completed-capture retention and RAM expiry.
- `android/docs/API-CONTRACT.md`: “There is no cloud-ASR endpoint, multipart audio upload, transcription model setting, API-key recording prerequisite or cloud fallback.”
- `android/docs/DESKTOP-REPLACEMENT.md`: “Turning retention off stops new stashes without silently deleting old recovery files.”
- `android/docs/GBOARD-CONTROL.md`: “No automatic background microphone restart is attempted.” Its older transient-result/cloud-key descriptions are superseded by current code.
- `android/docs/KEYBOARD.md`: “Historical parla1.1.0 selectable-keyboard implementation.” Its IME lifetime rules are historical.
- `android/docs/PARITY-1.3.2.md`, Feature inventory: “The Android implementation notes are proposed work, distinguished from current behavior.” Check 4 proposes microphone-silencing callbacks; file import, timestamps, live preview and meeting workspace are not current features.
- `docs/superpowers/plans/2026-10-23-mobile-cross-app-dictation.md`, Product intent: “Cross-app use is the main product, not a standalone recording application.” Its older default-discard audio policy differs from current new-install recovery defaults.
- `android/docs/CONSUMER-COPY.md`, Limitations: “Live dictation, the live bubble/notification, audio playback/retranscription, populated history retry/export, and insertion were not exercised.”

Read-only `git log`/`git show --stat`: HEAD `4c473f3` adds only the 312-line parity spec; `0370a67` adds accessibility consent/schema handling, empty-field selection normalization, metadata diagnostics, tests and 1.3.1 release metadata. Earlier Android commits `c28dcfd` bound native language pin/probe to loaded-model vocabulary; `5e26b61` added token-budget dictionary selection; `2380750` set 1.3.0. Intervening `476445a` changes desktop updater files, not Android.

## Checked and found as described

- Capture, service/notification, editor cancellation and cache cleanup call paths.
- JNI text-only contract, model pins/download ownership, provider/key boundaries.
- JSON history, RAM recovery, completed-audio retention and explicit recovery UI.
- Current manifest/build configuration, test sources, documentation and commit statistics.

## Could not establish

- Phone-call/audio-focus/silencing-specific behavior: handlers not found in recorder/service.
- Recovery of a process killed mid-capture: no resume path found in cache/recovery ownership.
- External import, Android word/segment types, structured summaries or standalone notes: not found in the production paths above.
- Hardware/OEM background survival, real microphone/JNI quality, actual test pass state: static inspection only.
