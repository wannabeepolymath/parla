# iOS code digest — 2026-11-28

Static source reading only; no builds, tests, simulator, installation, or source changes. Paths are repository-relative. Documentation statements are distinguished from executable behavior.

## 1. Audio capture

`ios/Sources/App/AudioCapture.swift`: `AudioCapture.start(microphoneID:feedback:) async throws` requests permission, requires an active app, refuses active CallKit calls, activates audio, optionally plays a cue, and installs an `AVAudioEngine.inputNode` tap (`bufferSize: 1024`). `SampleSink.append(_:)` serializes conversion and accumulates `[Float]` in memory; `finish()` drains once. `AudioCapture.stop(feedback:) -> [Float]` removes the tap, stops the engine and returns samples. `AVAudioPlayer` plays cues, not recordings.

`ios/Sources/Core/ParlaCoreIOS.swift`: `Resampler.convert(_:) -> [Float]?` preserves `AVAudioConverter` state across buffers; `flush()` drains it. The iOS `AudioRecorder` is a format/RMS/conversion shim, not the desktop microphone recorder: `targetFormat` is 16,000 Hz, mono Float32.

`ios/Sources/App/DictationEngine.swift`: `maximumSamples = 300 * 16_000` bounds capture to 4,800,000 samples (19,200,000 sample bytes). `SampleSink.take(_:)` truncates to remaining capacity. `ios/Sources/App/DictationCoordinator.swift`, `tick()`, additionally stops after the literal `300` seconds; polling interval is `0.4`. Conversion failure cancels.

`ios/Sources/App/AudioCapture.swift`, `start`, observes interruption, route-change and media-services-reset notifications without distinguishing notification subtypes. `ios/Sources/App/DictationCoordinator.swift`, `init`, installs `onInvalidated`: an established recording calls `stop(warning:)`, processing the captured prefix and retaining an interruption warning. No automatic resume exists. Start failures call `stop` and fail the session.

`DictationCoordinator.save` writes audio only during completion, through `Sources/ParlaCore/RecordingStore.swift`, `writeWAV(_:to:)`: 16 kHz mono PCM16, in 16,384-frame chunks. No capture-time disk journal or termination save was found in these types. On launch, `DictationCoordinator.init` reloads retained data, sweeps orphan audio, marks stale recording/processing sessions failed, and ends stale activities; it does not reconstruct their in-memory samples.

## 2. Audio session and background behavior

`ios/Sources/App/AudioCapture.swift`, `start`, sets `.playAndRecord`, mode `.measurement`, options `[.defaultToSpeaker, .allowBluetoothHFP]`; `stop` deactivates with `.notifyOthersOnDeactivation` after the optional stop cue. `ios/Sources/App/HistoryView.swift`, `TranscriptDetail`, separately uses `.playback` for retained WAVs.

`ios/Configuration/App-Info.plist`: `UIBackgroundModes = [audio]`, `NSSupportsLiveActivities = true`, `NSMicrophoneUsageDescription`, `parla` URL scheme, single scene, portrait iPhone. App/Keyboard/Widgets entitlements contain `com.apple.security.application-groups`; no keychain-sharing entitlement is present. The app privacy manifest declares optional user-content processing, no tracking, file-timestamp and boot-time API reasons.

`ios/Sources/App/ParlaApp.swift`, `scenePhase`, only handles becoming active; no background-triggered recording stop was found. `DictationCoordinator.process` starts `ProcessingBackgroundTime`, using `UIApplication.beginBackgroundTask("Finish dictation")`, for Stop and Retry. Expiration saves a failed transcript/WAV when retention permits and ownership remains valid; otherwise it cancels. Completion/cancellation ends the task. No fixed OS background allowance or BGTaskScheduler job is established by this code.

`ios/Sources/Shared/RecordingActivity.swift`, `RecordingActivity`, carries phase/start/words and session identity. `DictationCoordinator.beginActivity` requires activity authorization for intent-started recording; ordinary starts tolerate activity failure. Dismissal/end cancels active capture. `ios/Sources/Widgets/ParlaWidgets.swift` contains `ParlaWidget`, `ParlaLiveActivity` (lock-screen/Dynamic Island stop/cancel), and `ParlaRecordingControl`.

`ios/Sources/Shared/SystemIntents.swift` defines Start/Stop/Cancel/Toggle recording, DictateToClipboard/Notes, OpenNotes, TextToNote and SaveNote intents plus `ParlaShortcuts`. Starting intents open the app; `startFromIntent` requires foreground activity. Deep links alone never start capture (`ParlaApp.onOpenURL`).

## 3. Recognition

`ios/Sources/App/DictationEngine.swift`: `recognize(_:acquire:)` checks `Pipeline.recognitionSkip`, acquires `localRecognizer`, and projects `RecognitionNativeOutcome.completed` to text. `Sources/ParlaCore/TextRules.swift`, `audioWorthTranscribing`, defaults to `minSamples = 6400` (0.4 seconds), `minRMS = 1e-4`. `RecognitionRequest` freezes settings; `RecognitionFactory.acquire` creates a handle; `localRecognizer` calls `RecognitionHandle.recognize(... pass: .fullFinal)`. Handles are per dictation, with no idle model owner.

Whisper uses vendored whisper.cpp 1.9.1 CPU/Accelerate code (`ios/Scripts/parlacore.py`, `WHISPER_SOURCES`/`DEFINES`). Apple Speech uses `SpeechTranscriber`/`SpeechAnalyzer` (`Sources/ParlaCore/AppleSpeechNative.swift`, `NativeAppleSpeechSession`), gated by availability and explicitly prepared/reserved locale. `AppleSpeechRecognition.recognize` has a `deadline = admitted + 60`, 9,600,000-sample admission ceiling and bounded final events. Parakeet is refused by iOS recognition selection and shim `ParakeetTrust.admit`.

Timestamps do not survive this iOS path. `Sources/ParlaCore/RecognitionIdentity.swift`, `RecognitionPayload`, can carry `RecognitionSegments` and `RecognitionWords` (defined in their same-named core files); `Sources/ParlaCore/Transcriber.swift`, ordinary `recognize`, uses untimed decoding. Explicit `recognizeTimed` supports segments and opt-in heuristic words, but iOS never calls it. `Sources/ParlaCore/AppleSpeechRecognition.swift`, `AppleSpeechEvent`, contains start/end/finalization times; `AppleSpeechResults.completed` joins text and returns no timings. `Transcript` stores none.

`Sources/ParlaCore/ModelCatalog.swift`, `all`/`directory`: base.en (147,964,211 bytes), small.en-q5_1 (190,098,681), large-v3-turbo-q5_0 (574,041,195), under Application Support/Parla/models. `ios/Sources/App/ModelsView.swift`, `ModelDownloads`, downloads to staging, checks exact size/SHA-256 via `ModelCatalog.install`, then installs; explicit Use selects. Downloads use ephemeral sessions, no resume. `AppleSpeechSetup.prepare` uses system `AssetInventory`; its private storage path is not exposed here.

## 4. Cleanup and LLM calls

`ios/Sources/App/DictationEngine.swift`, `pipeline`, builds `Pipeline(outputSettings:bundleID:nil,failureLogging:.contentFree)` and injects `makeCleanupClient`, `CredentialStore.shared`, empty environment overrides and `CleanupHTTP`. First-run cleanup is disabled by `AppSettings.reset`. `Sources/ParlaCore/CleanupFactory.swift`, `makeCleanupClient`, selects `CleanupClient` (Anthropic Messages), `OpenAICompatClient` (chat completions, optional models discovery), or `AppleIntelligenceCleanup` (`LanguageModelSession`), defined in their same-named core files. `DictationEngine.finish` preserves text on cleanup failure; `Sources/ParlaCore/Pipeline.swift`, `clean`, handles raw output, local snippets/replacements and selected presets.

`Sources/ParlaCore/Credentials.swift`, `SecurityCredentialBackend`, uses generic-password Keychain service `com.parla.provider-credentials.v1` (also an owned replacement service), provider/endpoint scopes, `kSecAttrSynchronizable = false`, `WhenUnlockedThisDeviceOnly`. Secrets are excluded from settings serialization and extension sharing. `CleanupHTTP.maximumResponseBytes = 256 * 1024`; request/resource timeouts are at most 15 seconds, with redirects/cookies/cache/ambient credentials refused.

`Sources/ParlaCore/AppleIntelligenceCleanup.swift`, `prepare`/`clean`, imposes 8,192 transcript UTF-8 bytes, 12 KiB aggregate user material, 16 KiB assembled prompt and 32 KiB output limits; its 15-second logical deadline still waits for the owned worker. Language validation requires at least 24 letters/four words per checked fragment and high-confidence same-language evidence. Translation is refused; saved rewrites require explicit same-language confirmation (`Sources/ParlaCore/Transforms.swift`, `IntentionalTransform.run`).

Dedicated note summarization or structured model-output schemas: not found in iOS sources or included cleanup clients. `Sources/ParlaCore/Transforms.swift`, `TransformPreset.Kind`, offers rewrite/translation with free-text instructions and string results. `Sources/ParlaCore/Cleanup.swift`, `PromptBuilder.system`, explicitly says “Do not add, summarize, or answer.” `ios/Sources/App/SettingsView.swift`, `CleanupView.summary`, is only a settings label.

## 5. Saved user items

`ios/Sources/Shared/Domain.swift`: `Library` contains `Preferences`, `[Transcript]`, `[Note]`. `Transcript` has ID/date/raw/cleaned/final/duration/audioName/error; `text` selects final, then cleaned, then raw. `Note` has only ID/date/text, with no audio association.

`ios/Sources/App/LibraryStore.swift`, `root`/`file`/`audioDirectory`: app-private Application Support/Parla/library-v1.json, settings.json, and audio/UUID.wav. `ProtectedFile.transaction` uses flock, sorted-key JSON and atomic writes with complete-until-first-authentication protection; root/audio are excluded from backup. No library byte/count ceiling was found.

`ios/Sources/Shared/Domain.swift`, `Preferences.retention`, defaults to `.keep`; `RetentionPolicy.day` retains dates newer than `now - 86_400`; `.never` removes transcripts. `LibraryStore.mutate` removes associated WAVs; `sweepAudio` deletes unreferenced files. Sweeps run at launch/foreground and every 150 coordinator ticks. Notes are exempt. `DictationCoordinator.save` inserts History only with retention enabled; explicit `.note` delivery saves a note even with `.never`.

`ios/Sources/App/HistoryView.swift`, `filtered`/`groups`, searches final/display and raw text case-insensitively, grouping newest days first. `TranscriptDetail` shows final/as-spoken, playback, copy/share, Retry and delete; text editing is not implemented. `DictationCoordinator.retry` creates a new item using retained audio/current recognition settings, or raw-text cleanup if audio is absent.

`ios/Sources/App/NotesAndLexicon.swift`, `NotesView`, searches note text and sorts descending dates. `NoteEditor` explicitly saves a coordinator-owned `NoteEditorDraft`, appends completed dictation text, and clears the draft on cancellation/dismissal. Notes support create/edit/share/delete; no editor size cap was found. `TextToNoteIntent` alone enforces the literal 1,000,000-byte limit. `LocalAccountView` exports text/settings JSON, excluding audio/keys, and can clear data; model downloads remain.

## 6. Keyboard and shared data

`ios/Sources/Keyboard/KeyboardViewController.swift`, `request`/`poll`/`insertReviewed`: Full Access enables a session request, 0.4-second polling, stop/cancel and explicit review/insertion. No microphone or provider runs in the extension; it reads document identity/traits, not surrounding/selected text, and rejects sensitive fields.

`ios/Sources/Shared/ProtectedFile.swift`, `SharedContainer.file`, opens App Group session-v1.json. `SessionStore` serializes one session, with request/generation/document/keyboard identity and ownership checks. `DeliveryGuard.canConsume` requires explicit review, matching identity and unexpired/unspent result; `consume` durably clears it before insertion. Request/result lifetimes are 120 seconds, recording 330, processing 600. `SharedResult.maximumUTF8Bytes = 256 * 1024`; `maximumEnvelopeBytes = maximumUTF8Bytes * 6 + 16 * 1024`. Oversized text stays app-only. Library/audio/settings/keys are not shared (`LibraryStore`, `AppSettings`, `SecurityCredentialBackend`).

## 7. UI structure

`ios/Sources/App/ParlaApp.swift`, `ParlaApp`, owns singleton `DictationCoordinator` as a StateObject and injects it, `LibraryStore`, `AppSettings`, `ModelDownloads`. `ios/Sources/App/RootView.swift`, `destinations`/`body`, uses a NavigationStack and menu-driven route strings, not tabs: Home→`HistoryView`, Scratchpad→`NotesView`, Dictionary, Snippets, Models, Settings, Local account. `SessionBanner` spans screens; `OnboardingView` is a full-screen cover. Settings links to `LanguageView`, `CleanupView`, `PresetEditor`, replacements and models (`ios/Sources/App/SettingsView.swift`). Existing attachment points are `RootView.destinations`/route switch for a top-level screen, and `ios/Sources/Shared/Domain.swift`, `Library`, plus `LibraryStore` persistence for another stored item kind.

## 8. Project and checks

`ios/Scripts/generate_project.py` deterministically writes project, scheme, plists/entitlements/privacy resources. `parlacore.py` centralizes `CORE_SWIFT`, `core_paths`, native sources, shim/includes/defines and `DEPLOYMENT = '26.0'`. All targets use iOS 26.0, Swift language mode 5, `SDKROOT = iphoneos`, with device/simulator support. `ios/docs/VERIFICATION.md` records Xcode 26.6 and Simulator SDK/runtime 26.5.

From `ios/`, documented non-build checks (`ios/README.md`):

```sh
python3 Scripts/typecheck.py
python3 Scripts/validate_project.py
```

`typecheck.py` performs Swift checks/module diagnostics and clang syntax-only checks; `validate_project.py` checks structure/resources. Both write evidence. No separate iOS linter found in Scripts or root CI. README's test command:

```sh
xcodebuild -project Parla.xcodeproj -scheme Parla -configuration Debug -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath evidence/simulator/DerivedData \
  -parallel-testing-enabled NO CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
```

`generate_project.py` defines five targets: app, keyboard, widgets, static core, and one app-hosted test target `ParlaTests`. `ios/Tests/ParlaTests.swift` currently has 36 test methods across seven suites:

- `DeliveryTests`: explicit consent and identity.
- `SessionStorageTests`: ownership, cancellation, expiration, one-time consumption, corruption.
- `RetentionTests`: policy boundaries and linked audio deletion.
- `DesktopCoreGlueTests`: recognition/cleanup, model rejection, WAV/resampling, publication failures and size limits.
- `EditorAndBackgroundTests`: draft disposal and background-task lifecycle.
- `SpeechReservationTests`: capacity/reservation/release seams.
- `CleanupTransportTests`: response bounds, discovery, redirects and call-start errors.

## 9. Product documentation and limits

- `ios/README.md`: “Speech is recognized on the iPhone”; “No third-party dependencies and no sign-in.” Scope matches `DictationEngine`/project composition.
- `ios/docs/IMPLEMENTATION.md`, Models: “Downloads are not resumable and stop if iOS suspends the app.” Its Capture section says “Interruptions, route changes and media resets cancel the session through a generation token.” That sentence predates current `onInvalidated` prefix processing described above.
- `ios/docs/IMPLEMENTATION.md`, Capture: “expiry cancels and every completion or cancellation ends the task.” Current `process` additionally attempts retained failed-result saving at expiration.
- `docs/features/history.md`: “Delete, Clear and count eviction remove **text only**.” This describes desktop `HistoryStore`, not iOS `LibraryStore`'s linked WAV deletion. Its 50/default, 1–1,000 count policy is not wired into iOS.
- `docs/features/audio-recovery.md`: “Ordinary successful recognition deletes its audio as soon as raw text exists,” followed by cleanup/delivery caveats. This desktop recovery policy is not iOS History retention; iOS uses `RecordingStore.writeWAV`, not its recovery-store lifecycle.
- `docs/features/meeting-workspace.md`: “The existing single retained meeting slot remains.” Its meeting capture/retention/summary policy is not an iOS feature: `ios/Scripts/parlacore.py`, `CORE_SWIFT`, excludes the meeting modules; `RootView` has no Meetings screen.
- `docs/features/credentials.md`: “Configuration checks, Hub rendering, the iOS Settings view and endpoint warmup never retrieve a secret or permit a prompt.” Relevant symbols: `CleanupView`, `cleanupConfigurationIssue`, `CredentialStore.status`.
- `docs/HANDOFF-2026-11-28.md`: “**iPhone device checks:** a call in the middle of a take, the app running out of time in the background, AirPods.” These remain listed checks, not runtime evidence. `ios/docs/VERIFICATION.md` likewise says “No physical-device build, archive, model download or recognition run was performed.”

## Checked and found as described

- Memory capture/caps, interruption-prefix completion, expiration-save and launch-failure handling: `AudioCapture`, `SampleSink`, `DictationCoordinator`.
- Distinct note/transcript persistence and retention: `Domain.swift`, `LibraryStore`, `NoteEditor`.
- Text-only iOS recognition projection and credential/extension boundaries: `DictationEngine`, `SessionStore`, `SecurityCredentialBackend`.
- Manifest, generated targets and present test methods: `parlacore.py`, `generate_project.py`, `ParlaTests.swift`.

## Could not establish

- Real-device background duration, interruptions, AirPods, inference or locked-device provider behavior: static reading only; qualification docs explicitly leave these open.
- Capture crash recovery, pause/resume, speaker labels, stored timing, note/audio linkage or summary schema: not found in iOS sources and included recognition/cleanup path.
- System-managed Apple Speech asset filesystem path: not exposed by `AppleSpeechNative.assets`.
- iOS library count/byte cap or transcript editor: not found in `Domain`, `LibraryStore`, `HistoryView` or `NoteEditor`.
