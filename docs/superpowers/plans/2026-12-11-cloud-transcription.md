# Cloud Transcription Engine Implementation Plan

> Implementation merged (tasks 1–5); the manual checks in task 6 are separate, and remaining decisions are tracked in `docs/implementation/2026-12-12-cloud-transcription-followups.md`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an optional "Cloud" speech engine that uploads the finished recording to an OpenAI-compatible `/audio/transcriptions` endpoint (default Groq `whisper-large-v3-turbo`) and falls back to local Whisper when that fails.

**Architecture:** A new `RecognitionClient`, `CloudRecognition`, plugs into the existing `RecognitionFactory`/`RecognitionHandle` path as a batch-only engine (`shadowWindows: false`). The finish flow, cleanup, delivery and history are unchanged. The client owns the upload, the response parsing and the local fallback, so callers never branch on the engine except to show a fallback notice. The live HUD preview keeps using a local Whisper model through the existing separate-preview path.

**Tech Stack:** Swift 5.9 SwiftPM, Foundation `URLRequest` multipart, existing `HTTPPosting`, `CredentialStore`, `VocabularyHints`, SwiftUI Hub, XCTest.

**Spec:** `docs/superpowers/specs/2026-12-11-cloud-transcription-design.md`

## Global Constraints

- Defaults: `baseURL = "https://api.groq.com/openai/v1"`, `model = "whisper-large-v3-turbo"`, `consented = false`.
- Endpoint: `POST {baseURL}/audio/transcriptions`, multipart fields `file` (`audio.wav`, `audio/wav`), `model`, `response_format=json`, `temperature=0`, optional `language`, optional `prompt`. Response JSON `{"text": String}`.
- WAV: 16 kHz, mono, 16-bit little-endian PCM, 44-byte header. Upload limit `24_000_000` bytes (Groq caps attachments at 25 MB; 24,000,000 B ≈ 12.5 min matches the spec). Above it, skip the upload and use local.
- Request timeout 15 s.
- Prompt budget: `PromptBudget(capacity: 200, count: { ($0.utf8.count + 2) / 3 })`.
- Key: `CredentialStore.shared.read(CredentialScope.compatible(baseURL), interactive: false)`. Never written to settings, logs, diagnostics or errors.
- No upload and no fallback after `shouldAbort() == true`.
- HUD copy: `"Cloud unavailable — used the local model"`; for HTTP 401/403, `"Cloud key rejected — used the local model"`.
- Selection is `.invalid` unless `settings.cloudTranscription.consented`.
- Package manager: SwiftPM only. Run focused tests with `swift test --filter <TestClass>`. Don't add dependencies.

## Review Focus

1. **Offline at key release.** The upload throws immediately, local text is delivered and the HUD shows the unavailable notice. Covered: Task 2 `testNetworkErrorFallsBackToLocal`.
2. **Cancel during upload.** The user presses cancel while the POST is in flight; the result must be `.canceled`, with no local fallback and no delivery. Covered: Task 2 `testAbortAfterResponseIsCanceledWithoutFallback`.
3. **Large dictionary.** 200 Unicode terms must not produce a `prompt` the server rejects with 400 (which would make every dictation fall back). Covered: Task 2 `testPromptRespectsBudget`.
4. **Base URL edited to junk** (`"groq"`, `"https://x.com/v1?key=…"`). It must resolve to `.invalid` (Hub shows "Choose an engine"), not crash and not send the key elsewhere. Covered: Task 1 `testCloudSelectionInvalidForBadBaseURL`.
5. **Empty transcript from the server** (`{"text": ""}` for silence). This is a valid completed empty result, not a failure, so no local fallback runs. Covered: Task 2 `testEmptyTextIsCompletedNotFallback`.

---

### Task 1: Settings and engine selection

**Files:**
- Modify: `Sources/ParlaCore/Settings.swift` (new struct, `Settings.cloudTranscription`, `CodingKeys`, encode/decode)
- Modify: `Sources/ParlaCore/RecognitionIdentity.swift` (`RecognitionEngine.cloud`, `RecognitionSelection.cloud`, `RecognitionArtifact.remote`, `RecognitionCapabilities.cloud`)
- Modify: `Sources/ParlaCore/RecognitionRequest.swift` (`init(settings:)`, `metricLabel`)
- Modify: every exhaustive `switch` over `RecognitionEngine`/`RecognitionSelection` that the compiler flags. Cloud is never valid for meetings, imports, history retry, guided templates or command mode, so those paths treat `.cloud` like `.invalid` with their existing refusal.
- Test: `Tests/ParlaCoreTests/SettingsTests.swift`, `Tests/ParlaCoreTests/RecognitionRequestTests.swift`

**Interfaces:**
- Produces:
  - `public struct CloudTranscriptionSettings: Codable, Equatable, Sendable { public var baseURL: String; public var model: String; public var consented: Bool }` with the Global Constraints defaults
  - `Settings.cloudTranscription: CloudTranscriptionSettings`
  - `RecognitionEngine.cloud` (raw value `"cloud"`)
  - `RecognitionSelection.cloud(baseURL: String, model: String)`, where `baseURL` is the canonical `CredentialScope.compatible(_:).baseURL`
  - `RecognitionArtifact.remote(baseURL: String, model: String)`
  - `RecognitionCapabilities.cloud = Self(modelLanguages: .multilingual, manualTextPrompt: true, shadowWindows: false, automaticLanguage: true)`
  - `metricLabel` for cloud: `"cloud-" + model`

- [ ] **Step 1: Write failing tests**

```swift
// SettingsTests
func testCloudTranscriptionDefaultsAndRoundTrip() throws {
    var s = Settings()
    XCTAssertEqual(s.cloudTranscription.baseURL, "https://api.groq.com/openai/v1")
    XCTAssertEqual(s.cloudTranscription.model, "whisper-large-v3-turbo")
    XCTAssertFalse(s.cloudTranscription.consented)
    s.recognitionEngine = .cloud; s.cloudTranscription.consented = true
    let back = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(s))
    XCTAssertEqual(back.recognitionEngine, .cloud)
    XCTAssertEqual(back.cloudTranscription, s.cloudTranscription)
}
// RecognitionRequestTests
func testCloudSelectionRequiresConsent() {
    var s = Settings(); s.recognitionEngine = .cloud
    XCTAssertEqual(RecognitionRequest(settings: s).selection, .invalid)
    s.cloudTranscription.consented = true
    XCTAssertEqual(RecognitionRequest(settings: s).selection, .cloud(baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo"))
    XCTAssertEqual(RecognitionRequest(settings: s).metricLabel, "cloud-whisper-large-v3-turbo")
}
func testCloudSelectionInvalidForBadBaseURL() {
    var s = Settings(); s.recognitionEngine = .cloud; s.cloudTranscription.consented = true
    for bad in ["groq", "https://x.com/v1?key=abc", "ftp://x.com", ""] {
        s.cloudTranscription.baseURL = bad
        XCTAssertEqual(RecognitionRequest(settings: s).selection, .invalid, bad)
    }
}
```

- [ ] **Step 2:** `swift test --filter SettingsTests` and `swift test --filter RecognitionRequestTests`. Expected: compile failure (`cloud` not defined).
- [ ] **Step 3:** Implement the interfaces above. A missing `cloudTranscription` key decodes to defaults, so old settings files keep working.
- [ ] **Step 4:** Re-run both filters. Expected: PASS. Then run `swift build` to confirm every flagged switch is handled.
- [ ] **Step 5:** Commit: `git commit -m "Cloud transcription: settings and engine selection"`

---

### Task 2: `CloudRecognition` client with local fallback

**Files:**
- Create: `Sources/ParlaCore/CloudRecognition.swift`
- Test: `Tests/ParlaCoreTests/CloudRecognitionTests.swift`

**Interfaces:**
- Consumes: `RecognitionCapabilities.cloud` (Task 1), `HTTPPosting` (`Cleanup.swift`), `PromptBudget`, `RecognitionNativeOutcome`, `RecognitionClient`
- Produces:
  - `enum CloudWAV { static let maxBytes = 24_000_000; static func encode(_ samples: [Float]) -> Data }`: clamps to [-1, 1] and scales by 32767
  - `public final class CloudRecognition: RecognitionClient`
    - `public enum Fallback: Equatable { case unavailable, keyRejected; public var message: String }` (copy from Global Constraints)
    - `public private(set) var lastFallback: Fallback?`, reset to nil at the start of every `recognize`
    - `public init(baseURL: String, model: String, apiKey: @escaping () -> String?, http: HTTPPosting = URLSessionPoster(), local: @escaping () throws -> RecognitionClient)`
    - `capabilities = .cloud`; `promptBudget` per Global Constraints
    - `recognize(_:initialPrompt:language:shouldAbort:)`: abort check → size check → key check → POST → abort check → parse `text`. Any failure except abort calls `try local().recognize(samples, initialPrompt: initialPrompt, language: language, shouldAbort: shouldAbort)` and sets `lastFallback`. If `local()` throws, return `.failed(.clientUnavailable)`.
    - `transcribe(...)` returns `recognize(...).text`
- The local client is built lazily, only on fallback.

- [ ] **Step 1: Write failing tests.** Use a `MockHTTP: HTTPPosting` that records the `URLRequest` and returns a scripted `(Data, HTTPURLResponse)` or throws, and a `StubLocal: RecognitionClient` that returns `.completed(.init(text: "local"))` and counts calls.

```swift
func testWAVHeaderAndLength() {
    let d = CloudWAV.encode([0, 1, -1, 2])
    XCTAssertEqual(d.count, 44 + 8)
    XCTAssertEqual(d.prefix(4), Data("RIFF".utf8)); XCTAssertEqual(d[8..<12], Data("WAVE".utf8))
    XCTAssertEqual(d[24..<28], Data([0x80, 0x3E, 0, 0]))            // 16000
    XCTAssertEqual(d[46..<48], Data([0xFF, 0x7F]))                    // +1 → 32767; 2 clamps to same
}
func testSuccessSendsMultipartAndReturnsText() async {
    // 200 {"text":"hello world"}; language "en"; initialPrompt "Sinead"
    // assert outcome text == "hello world", lastFallback == nil, local calls == 0
    // assert URL == base + "/audio/transcriptions", method POST, "Authorization: Bearer k"
    // assert body contains name="model"\r\n\r\nwhisper-large-v3-turbo, name="language"\r\n\r\nen,
    //   name="prompt"\r\n\r\nSinead, name="response_format"\r\n\r\njson, filename="audio.wav", and "RIFF"
    // assert timeoutInterval == 15
}
func testNoLanguageFieldWhenAuto() async { /* language nil → body lacks name="language" */ }
func testNetworkErrorFallsBackToLocal() async { /* http throws URLError(.notConnectedToInternet) → text "local", lastFallback == .unavailable */ }
func testServerErrorFallsBackToLocal() async { /* 500 → "local", .unavailable */ }
func testUnauthorizedFallsBackWithKeyRejected() async { /* 401 and 403 → "local", .keyRejected */ }
func testMissingKeyFallsBackWithoutRequest() async { /* apiKey nil → no request recorded, "local", .keyRejected */ }
func testOversizeSkipsUpload() async { /* samples count > (maxBytes-44)/2 → no request, "local", .unavailable */ }
func testAbortBeforeUploadIsCanceled() async { /* shouldAbort true → .canceled, no request, local calls == 0 */ }
func testAbortAfterResponseIsCanceledWithoutFallback() async { /* abort flips true inside MockHTTP.post → .canceled, local calls == 0 */ }
func testEmptyTextIsCompletedNotFallback() async { /* 200 {"text":""} → .completed(text ""), lastFallback nil, local calls 0 */ }
func testUnparseableBodyFallsBack() async { /* 200 "<html>" → "local", .unavailable */ }
func testPromptRespectsBudget() async {
    // 200 Devanagari/Latin terms through RecognitionHandle's real prompt path:
    // VocabularyHints.asrPrompt(terms, budget: client.promptBudget)!.utf8.count / 3 <= 200
}
func testKeyNeverAppearsInErrorsOrBodyOutsideHeader() async { /* body bytes do not contain the key string */ }
```

- [ ] **Step 2:** `swift test --filter CloudRecognitionTests`. Expected: compile failure.
- [ ] **Step 3:** Implement `CloudWAV` and `CloudRecognition`. Use a fixed multipart boundary per request (`"parla-" + UUID().uuidString`). Body order: model, response_format, temperature, language?, prompt?, file.
- [ ] **Step 4:** Re-run. Expected: all PASS.
- [ ] **Step 5:** Commit: `git commit -m "Cloud transcription: upload client with local fallback"`

---

### Task 3: Factory wiring

**Files:**
- Modify: `Sources/ParlaCore/RecognitionFactory.swift` (new stored properties, init params with defaults, `case .cloud` in `acquire`; `resolve` still throws for non-whisper)
- Test: `Tests/ParlaCoreTests/RecognitionFactoryTests.swift`

**Interfaces:**
- Consumes: `CloudRecognition` (Task 2), `RecognitionSelection.cloud` and `RecognitionArtifact.remote` (Task 1)
- Produces:
  - `RecognitionFactory.cloudKey: (CredentialScope) -> String?`, default reads `CredentialStore.shared` non-interactively and returns the value only for `.value`
  - `RecognitionFactory.cloudHTTP: HTTPPosting`, default `URLSessionPoster()`
  - `acquire` for `.cloud(baseURL, model)`: requires `policy == .standard` (else throw `AppleSpeechRefusal.configuration`). It builds `CloudRecognition` whose `local` closure calls `try admit(request.modelPath, .standard)`, then `WhisperTranscriber(modelPath:language:native:hints:)` exactly as the Whisper branch does. Identity is `RecognitionIdentity(engine: .cloud, selection:, artifact: .remote(baseURL:model:), generation: nil, runtime: nil, unknownRevisionScope: UUID())`.

- [ ] **Step 1: Write failing tests**

```swift
func testCloudAcquireBuildsCloudClientWithoutLoadingWhisper() async throws {
    // factory with native: { _, _ in XCTFail("whisper must load lazily"); throw ... }, cloudKey: { _ in "k" }
    // settings: engine .cloud, consented → handle.client is CloudRecognition, handle.identity?.engine == .cloud
}
func testCloudAcquireRefusesReadOnlyCatalogPolicy() async { /* policy .readOnlyCatalog throws */ }
func testCloudKeyLookupUsesCompatibleScope() async throws { /* recorded scope.account == "openai-compatible|https://api.groq.com/openai/v1" */ }
```

- [ ] **Step 2:** `swift test --filter RecognitionFactoryTests`. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Re-run. Expected: PASS.
- [ ] **Step 5:** Commit: `git commit -m "Cloud transcription: factory acquisition"`

---

### Task 4: Live preview with a cloud final, and the fallback notice

**Files:**
- Modify: `Sources/ParlaCore/RecognitionPreviewPlan.swift` (`refusal`: accept a `.cloud` final without requiring an owned final model; keep every other check)
- Modify: `Sources/Parla/Dictation.swift`: after this generation's delivery HUD state, if `(handle.client as? CloudRecognition)?.lastFallback` is set, `hud.show(.notice(fallback.message))` for the same generation only. Also log `"Parla cloud: fell back to local (<case>)"` with no URL or key.
- Test: `Tests/ParlaCoreTests/RecognitionPreviewPlanTests.swift`

**Interfaces:**
- Consumes: `RecognitionSelection.cloud`, `CloudRecognition.lastFallback`, `Fallback.message`

- [ ] **Step 1: Write failing test**

```swift
func testCloudFinalAllowsLocalPreviewModel() {
    // settings: engine .cloud, consented, streamPreviewEnabled true, recognitionPreviewModelID = catalog id of an installed model
    // plan.refusal(directory:catalog:) == nil
    // with recognitionPreviewModelID = "base.en" and language "hi" → .languageUnavailable (unchanged rule)
}
```

- [ ] **Step 2:** `swift test --filter RecognitionPreviewPlanTests`. Expected: FAIL (`.ineligibleFinal`).
- [ ] **Step 3:** Implement the refusal change and the HUD notice. Confirm by reading `DictationSession.swift:190` that the plan is built for non-Whisper finals. If it is gated on the engine there, extend the gate to `.cloud`.
- [ ] **Step 4:** Re-run. Expected: PASS. Then `swift build`.
- [ ] **Step 5:** Commit: `git commit -m "Cloud transcription: local live preview and fallback notice"`

---

### Task 5: Hub controls, consent, docs

**Files:**
- Modify: `Sources/Parla/Hub/HubPages.swift`:
  - `EnginePicker`: add `Text("Cloud (Groq, OpenAI…)").tag(RecognitionEngine.cloud)`.
  - Choosing it while `!consented` shows an alert. Title "Send recordings to the cloud?". Message: "Parla will send each recording to \(host) for transcription. Audio is not stored by Parla. If the cloud is unavailable, Parla uses your local model." Buttons **Use Cloud** (sets `consented = true`) and **Cancel** (reverts the engine to its previous value).
  - In the Speech recognition section when the engine is `.cloud`: Base URL field, Model field, API key field plus `CredentialStatus.message`, reusing the cleanup key row's component and its save/delete actions against `CredentialScope.compatible(baseURL)`. A footer explains that the local model is still used for live preview and fallback.
  - When the engine is `.cloud` and `streamPreviewEnabled` is true with `recognitionPreviewModelID == nil`, set it to the installed catalog model's id.
- Modify: `Sources/Parla/Hub/HubModel.swift`: treat `cloudTranscription` changes like the engine-change checks at lines ~258–261 so the resident recognizer is released.
- Modify: `README.md`: in the intro and privacy wording, state that recognition is on-device unless the user turns on Cloud transcription, in which case each recording is sent to the configured endpoint.
- Create: `docs/features/cloud-transcription.md`: behaviour, defaults, fallback, consent, privacy, and how to use OpenAI or a local server instead of Groq.

- [ ] **Step 1:** Implement the views and docs. These are UI files without unit tests in this repo; follow the patterns in `EnginePicker` and the cleanup key row.
- [ ] **Step 2:** `swift build`. Expected: success. Then `swift test --filter "Settings|Recognition|Cloud"`. Expected: PASS.
- [ ] **Step 3:** Commit: `git commit -m "Cloud transcription: Hub controls, consent and docs"`

---

### Task 6: Manual verification (owner's Mac)

- [ ] Build with `scripts/make-app.sh` (owner runs it), select Cloud, accept consent, and confirm the existing Groq key shows as stored.
- [ ] Dictate 10 English sentences into TextEdit, compare with the same sentences on local `base.en` and `large-v3-turbo`, and note release-to-text time.
- [ ] Turn Wi-Fi off and dictate: text arrives and the HUD shows "Cloud unavailable — used the local model".
- [ ] Save a wrong key and dictate: "Cloud key rejected — used the local model".
- [ ] Press cancel mid-dictation: nothing is inserted and no request appears (Parla diagnostics log).
- [ ] Turn on live preview: the overlay shows local words while speaking, and the final text is the cloud result.
