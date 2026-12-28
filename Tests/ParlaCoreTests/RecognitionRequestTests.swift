import XCTest
@testable import ParlaCore

final class RecognitionRequestTests: XCTestCase {
    private final class Client: RecognitionClient {
        struct Call { let samples: Int; let prompt: String?; let language: String? }
        var calls: [Call] = []
        var result: String? = "tail"
        var deliveryRevoked = false
        func transcribe(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> String? {
            calls.append(.init(samples: samples.count, prompt: initialPrompt, language: language))
            return shouldAbort?() == true ? nil : result
        }
    }

    private let audio = [Float](repeating: 0.1, count: 16_000)

    func testFallbackFreezesTheStartingProfileAndOnlyTargetsAnotherLocalEngine() throws {
        var saved = Settings(), profile = DictationProfile()
        saved.cloudTranscription.consentedHost = "api.groq.com"; saved.recognitionEngine = .cloud
        profile.name = "Editor"; profile.target = "example.editor"; profile.dictionary = ["Córdoba"]
        profile.whisperModelPath = "/owned/ggml-base.bin"; profile.language = "es"; profile.appleSpeechLocale = "es-MX"
        for engine in [RecognitionEngine.appleSpeech, .parakeet, .whisper] {
            profile.recognitionEngine = engine; saved.profiles = [profile]
            let start = DictationSession.Session(gen: 1, mode: .dictation, settings: saved, cleanupConfigured: false,
                recognitionDestination: .init(bundleID: profile.target), diagnostics: nil)
            let landing = start.resolvingOutput(at: .init(bundleID: "example.other"))
            XCTAssertEqual(start.recognition.selection.engine, engine)
            let other = try XCTUnwrap(landing.recognitionFallback)
            XCTAssertEqual(other.selection, engine == .whisper ? .appleSpeech(locale: "es-MX") : .whisper(localPath: "/owned/ggml-base.bin"))
            XCTAssertEqual(other.dictionary, ["Córdoba"]); XCTAssertEqual(other.language, "es")
            XCTAssertEqual(start.recognitionFallback, other)
        }
    }

    func testNoExtraEngineForIneligibleOriginsChoicesOrLanguages() throws {
        var saved = Settings()
        func other(_ mode: DictationSession.Mode = .dictation, _ delivery: DictationSession.Delivery = .keyboard) -> RecognitionRequest? {
            DictationSession.Session(gen: 1, mode: mode, settings: saved, cleanupConfigured: false,
                diagnostics: nil, delivery: delivery).recognitionFallback
        }
        for engine in [RecognitionEngine.whisper, .appleSpeech, .parakeet] {
            saved.recognitionEngine = engine
            XCTAssertNil(other(.command(selection: "Shorten this"))); XCTAssertNil(other(.dictation, .resultOnly))
        }
        saved.recognitionEngine = .cloud; XCTAssertNil(other())
        saved.cloudTranscription.consentedHost = "api.groq.com"; XCTAssertNil(other())
        saved.recognitionEngine = .invalid; XCTAssertNil(other())
        saved.whisperModelPath = "/owned/ggml-base.en.bin"; saved.language = "es"
        saved.recognitionEngine = .appleSpeech; XCTAssertNil(other())
        saved.recognitionEngine = .parakeet; XCTAssertNil(other())
        saved.language = nil; XCTAssertNil(other())
        saved.recognitionEngine = .whisper; saved.whisperModelPath = "/owned/ggml-base.bin"; XCTAssertNil(other())
        saved = try JSONDecoder().decode(Settings.self, from: Data(#"{"recognitionEngine":"parakeet","whisperModelPath":"/owned/ggml-base.en.bin"}"#.utf8))
        XCTAssertEqual(RecognitionRequest(settings: saved).selection, .parakeet(model: ParakeetWire.model, filter: nil))
        XCTAssertNil(other(), "Legacy Cloud compatibility must not force an unfiltered Parakeet capture into English")
    }

    func testLocalFallbackNoticeNamesBothEnginesOnlyOverPlainNonsecureSuccess() {
        for (chosen, used, message) in [(RecognitionEngine.appleSpeech, RecognitionEngine.whisper, "Apple Speech didn't work — used Whisper"),
            (.parakeet, .whisper, "Parakeet didn't work — used Whisper"), (.whisper, .appleSpeech, "Whisper didn't work — used Apple Speech")] {
            var saved = Settings(); saved.recognitionEngine = chosen
            let s = DictationSession.Session(gen: 1, mode: .dictation, settings: saved, cleanupConfigured: false, diagnostics: nil)
            XCTAssertEqual(s.fallbackNotice(using: used, over: .done, secure: false), .notice(message))
            XCTAssertNil(s.fallbackNotice(using: used, over: .done, secure: true))
            XCTAssertNil(s.fallbackNotice(using: chosen, over: .done, secure: false))
            for hud in [HUDState?.none, .error("Paste failed"), .savedToHistory, .rawFallback("Cleanup failed"), .noTextField] {
                XCTAssertNil(s.fallbackNotice(using: used, over: hud, secure: false))
            }
        }
    }

    func testMigratedLanguageStillRejectsARenamedEnglishOnlyFallbackModel() throws {
        let saved = try JSONDecoder().decode(Settings.self, from: Data(#"{"recognitionEngine":"appleSpeech","appleSpeechLocale":"es-MX","whisperModelPath":"/owned/custom.bin"}"#.utf8))
        let s = DictationSession.Session(gen: 1, mode: .dictation, settings: saved, cleanupConfigured: false, diagnostics: nil)
        let fallback = try XCTUnwrap(s.recognitionFallback)
        XCTAssertEqual(fallback.selection, .whisper(localPath: "/owned/custom.bin"))
        XCTAssertEqual(fallback.language, "es")
        XCTAssertNil(fallback.languageRefusal)
        XCTAssertEqual(fallback.loadedModelRefusal(.englishOnly), .englishOnly)
    }

    func testDiscardAtEndOfPreparationDoesNotReportAnAttempt() async throws {
        for discard in [false, true] {
            let store = DiagnosticStore(), client = Client()
            let operation = PendingOperation(name: "Dictation", origin: .dictation, diagnostics: store)
            var saved = Settings(); saved.whisperModelPath = ModelCatalog.directory.appendingPathComponent("ggml-base.bin").path
            let request = RecognitionRequest(settings: saved)
            let handle = try RecognitionHandle(request: request) { _ in client }
            var texts: [String] = []
            await DictationProcessing.final(operation: operation, samples: audio, window: nil, prepare: {
                if discard { operation.revoke() }
                return handle
            }, fallback: { XCTFail(); return nil }, unavailable: { XCTFail() }, recognized: { _, raw in
                XCTAssertEqual(operation.stage, .recognizing)
                if let raw { texts.append(raw) }
                return nil as String?
            }, clean: { _ in XCTFail(); return ("", nil) }, completed: { _, _, _ in XCTFail() })
            let record = try XCTUnwrap(store.snapshot().records.first)
            XCTAssertEqual(record.resolvedASR, discard ? .unavailable : .base)
            XCTAssertEqual(record.asr, discard ? .unknown : .text)
            XCTAssertEqual(texts, discard ? [] : ["tail"])
            XCTAssertEqual(client.calls.count, discard ? 0 : 1)
        }
    }

    func testRevokedNativeFailureNeverRequestsAnotherEngine() async throws {
        for revoked in [false, true] {
            let client = Client()
            client.result = nil; client.deliveryRevoked = revoked
            let handle = try RecognitionHandle(request: RecognitionRequest(settings: Settings())) { _ in client }
            var requests = 0
            await DictationProcessing.final(operation: PendingOperation(name: "Dictation"), samples: audio, window: nil,
                prepare: { handle }, fallback: { requests += 1; return nil },
                recognized: { _, raw in XCTAssertNil(raw); return nil as String? },
                clean: { _ in XCTFail(); return ("", nil) }, completed: { _, _, _ in XCTFail() })
            XCTAssertEqual(client.calls.count, 1)
            XCTAssertEqual(requests, revoked ? 0 : 1)
        }
    }

    func testActualFinalCommandAndStreamSeamsUseFrozenRequest() async throws {
        var s = Settings(); s.whisperModelPath = "/old.bin"; s.language = "hi"; s.dictionary = ["OldName"]
        let client = Client()
        var profile = DictationProfile()
        profile.name = "Capture"; profile.target = "capture"; profile.language = "hi"
        profile.whisperModelPath = "/old.bin"; profile.dictionary = ["OldName"]
        s.profiles = [profile]
        let session = DictationSession.Session(gen: 1, mode: .dictation, settings: s, cleanupConfigured: true,
                                              recognitionDestination: .init(bundleID: "capture"))
        let handle = try RecognitionHandle(request: session.recognition) { path in
            XCTAssertEqual(path, "/old.bin"); return client
        }
        // Subsequent preference changes must not enter any old request.
        s.language = "en"; s.whisperModelPath = "/new.bin"; s.dictionary = ["NewName"]
        recognitionAssertEqual(await handle.transcribe(audio, pass: .streamHead("prefix")), "tail")
        recognitionAssertEqual(await handle.transcribe(audio, pass: .streamTail("prefix")), "tail")
        recognitionAssertEqual(await handle.finalTranscript(samples: audio, window: handle.window(confirmedText: "prefix", cutSample: 8000)), "prefix tail")
        recognitionAssertEqual(await handle.finalTranscript(samples: audio, window: nil), "tail")
        recognitionAssertEqual(await handle.commandInstruction(samples: audio), "tail")
        XCTAssertEqual(client.calls.count, 5)
        XCTAssertTrue(client.calls.allSatisfy { $0.language == "hi" && $0.prompt?.contains("OldName") == true && $0.prompt?.contains("NewName") == false })
        XCTAssertEqual(client.calls.map(\.samples), [16000, 16000, 8000, 16000, 16000])
        XCTAssertEqual(handle.request.modelPath, "/old.bin")
        XCTAssertEqual(client.calls.suffix(2).map(\.prompt), ["OldName", "OldName"])
    }

    func testQueuedOldAndNewSessionsKeepTheirOwnModelAndExplicitAuto() async throws {
        var s = Settings(); s.whisperModelPath = "/old.bin"; s.language = "hi"
        let oldClient = Client(), newClient = Client()
        let old = try RecognitionHandle(request: RecognitionRequest(settings: s), residentPath: "/old.bin", resident: oldClient) { _ in
            XCTFail("resident should be retained"); return newClient
        }
        s.whisperModelPath = "/new.bin"; s.language = nil
        let next = try RecognitionHandle(request: RecognitionRequest(settings: s), residentPath: "/old.bin", resident: oldClient) { path in
            XCTAssertEqual(path, "/new.bin"); return newClient
        }
        let audio = audio
        let first = Task { _ = await old.commandInstruction(samples: audio) }
        let second = Task { await first.value; _ = await next.finalTranscript(samples: audio, window: nil) }
        let third = Task { await second.value; _ = await old.finalTranscript(samples: audio, window: nil) }
        await third.value
        XCTAssertEqual(oldClient.calls.map(\.language), ["hi", "hi"])
        XCTAssertEqual(newClient.calls.count, 1); XCTAssertNil(newClient.calls.first?.language)
        XCTAssertEqual(old.request.modelPath, "/old.bin"); XCTAssertEqual(next.request.modelPath, "/new.bin")
    }

    func testUnavailableModelNeverFallsBackToResidentAndSilenceDoesNotDecode() async throws {
        let client = Client()
        var s = Settings(); s.whisperModelPath = "/missing.bin"
        XCTAssertThrowsError(try RecognitionHandle(request: RecognitionRequest(settings: s), residentPath: "/global.bin", resident: client) { _ in
            throw TranscriberError(description: "missing")
        })
        XCTAssertTrue(client.calls.isEmpty)
        let handle = try RecognitionHandle(request: RecognitionRequest(settings: s)) { _ in client }
        recognitionAssertNil(await handle.finalTranscript(samples: [Float](repeating: 0, count: 16000), window: nil))
        recognitionAssertEqual(await handle.commandInstruction(samples: []), "")
        recognitionAssertEqual(await handle.finalTranscript(samples: [], window: handle.window(confirmedText: "confirmed", cutSample: 0)), "confirmed")
        XCTAssertTrue(client.calls.isEmpty)
        client.result = nil
        recognitionAssertEqual(await handle.finalTranscript(samples: audio, window: handle.window(confirmedText: "confirmed", cutSample: 0)), "confirmed")
    }
    func testCloudSelectionRequiresConsent() {
        var s = Settings(); s.recognitionEngine = .cloud
        XCTAssertEqual(RecognitionRequest(settings: s).selection, .invalid)
        s.cloudTranscription.consentedHost = "api.groq.com"
        XCTAssertEqual(RecognitionRequest(settings: s).selection, .cloud(baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo"))
        XCTAssertEqual(RecognitionRequest(settings: s).metricLabel, "cloud-whisper-large-v3-turbo")
    }
    func testProfileLanguageAppliesAcrossEnginesAndAutoIsExplicit() {
        var s = Settings()
        var p = DictationProfile()
        p.name = "App"; p.target = "app"; p.language = "fr"
        func request() -> RecognitionRequest {
            s.profiles = [p]
            return RecognitionRequest(settings: ProfileResolver.resolve(s, at: .init(bundleID: "app")).settings)
        }
        s.recognitionEngine = .appleSpeech
        XCTAssertEqual(request().selection, .appleSpeech(locale: "fr_FR"))
        p.appleSpeechLocale = "fr-CA"
        XCTAssertEqual(request().selection, .appleSpeech(locale: "fr-CA"))
        p.language = "auto"
        XCTAssertEqual(request().selection, .appleSpeech(locale: "en_US"))
        s.recognitionEngine = .parakeet
        XCTAssertEqual(request().selection, .parakeet(model: ParakeetWire.model, filter: nil))
        p.language = "fr"
        XCTAssertEqual(request().selection, .parakeet(model: ParakeetWire.model, filter: "fr"))
        p.language = "hi"
        XCTAssertEqual(request().selection, .invalid)
        s.recognitionEngine = .cloud; s.cloudTranscription.consentedHost = "api.groq.com"
        XCTAssertEqual(request().language, "hi")
        p.language = nil
        XCTAssertEqual(request().language, "en")
    }

    func testIncompatibleLanguageRefusesRecognitionWithoutChangingTheModelOrBlockingCloud() throws {
        for language in ["hi", nil] as [String?] {
            var s = Settings()
            s.language = language
            let request = RecognitionRequest(settings: s)
            XCTAssertEqual(request.languageRefusal, .englishOnly)
            XCTAssertEqual(request.selection, .invalid)
            XCTAssertEqual(request.modelPath, WhisperTranscriber.defaultModelPath())
            s.recognitionEngine = .cloud
            s.cloudTranscription.consentedHost = "api.groq.com"
            let cloud = RecognitionRequest(settings: s)
            XCTAssertNil(cloud.languageRefusal)
            XCTAssertEqual(cloud.selection.engine, .cloud)
            XCTAssertEqual(cloud.whisperFallback, request)
            s.recognitionEngine = .whisper
            s.whisperModelPath = "/models/ggml-small.en-q5_1.bin"
            XCTAssertEqual(RecognitionRequest(settings: s).languageRefusal, .smallEnglishOnly)
            s.whisperModelPath = "/models/ggml-small-q5_1.bin"
            let multilingual = RecognitionRequest(settings: s)
            XCTAssertEqual(multilingual.language, language)
            XCTAssertEqual(multilingual.selection.engine, .whisper)
        }
    }

    func testLanguageRefusalPointsToTheProfileOnlyWhenItOverridesTheModel() {
        var globals = Settings()
        globals.language = "fr"
        var profile = DictationProfile()
        for path in ["ggml-base.en.bin", "ggml-small.en-q5_1.bin"] {
            profile.whisperModelPath = path
            let request = RecognitionRequest(settings: ProfileResolver.speechSettings(for: profile, in: globals))
            XCTAssertTrue(request.languageRefusal?.description.hasSuffix("in this profile.") == true)
        }
        profile.whisperModelPath = nil
        let inherited = RecognitionRequest(settings: ProfileResolver.speechSettings(for: profile, in: globals))
        XCTAssertTrue(inherited.languageRefusal?.description.hasSuffix("in General.") == true)
    }

    func testOnlySupportedLanguageCodesReachEngines() {
        var s = Settings()
        s.language = "yue"
        s.recognitionEngine = .cloud
        s.cloudTranscription.consentedHost = "api.groq.com"
        XCTAssertEqual(RecognitionRequest(settings: s).languageRefusal, .cloud)
        XCTAssertEqual(DictationLanguageRefusal.cloud.description, "Cloud can't use this language. Choose another language or Auto-detect.")
        s.recognitionEngine = .whisper
        s.whisperModelPath = "/models/ggml-base.bin"
        XCTAssertEqual(RecognitionRequest(settings: s).languageRefusal, .whisper)
        s.whisperModelPath = "/models/ggml-large-v3-turbo-q5_0.bin"
        XCTAssertNil(RecognitionRequest(settings: s).languageRefusal)
        s.recognitionEngine = .parakeet
        XCTAssertEqual(RecognitionRequest(settings: s).languageRefusal, .parakeet)
        for code in ParakeetWire.filters {
            s.language = code
            XCTAssertEqual(RecognitionRequest(settings: s).selection, .parakeet(model: ParakeetWire.model, filter: code))
        }
    }

    func testCloudConsentIsBoundToTheAcceptedHost() throws {
        func selection(_ json: String) throws -> RecognitionSelection {
            RecognitionRequest(settings: try JSONDecoder().decode(Settings.self, from: Data(json.utf8))).selection
        }
        // Consent for host A, baseURL edited (e.g. by hand in settings.json) to host B.
        XCTAssertEqual(try selection(#"{"recognitionEngine":"cloud","cloudTranscription":{"baseURL":"https://api.openai.com/v1","consentedHost":"api.groq.com"}}"#), .invalid)
        // Legacy boolean consent names no host.
        XCTAssertEqual(try selection(#"{"recognitionEngine":"cloud","cloudTranscription":{"consented":true}}"#), .invalid)
        // Matching canonical host (case, trailing slash) is consented.
        XCTAssertEqual(try selection(#"{"recognitionEngine":"cloud","cloudTranscription":{"baseURL":"https://API.groq.com/openai/v1/","consentedHost":"api.groq.com"}}"#),
                       .cloud(baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo"))
    }
    func testCloudSelectionInvalidForBadBaseURL() {
        var s = Settings(); s.recognitionEngine = .cloud; s.cloudTranscription.consentedHost = "api.groq.com"
        for bad in ["groq", "https://x.com/v1?key=abc", "ftp://x.com", ""] {
            s.cloudTranscription.baseURL = bad
            XCTAssertEqual(RecognitionRequest(settings: s).selection, .invalid, bad)
        }
    }
    func testCloudSelectionInvalidForBlankModel() {
        var s = Settings(); s.recognitionEngine = .cloud; s.cloudTranscription.consentedHost = "api.groq.com"
        for blank in ["", "  \n"] {
            s.cloudTranscription.model = blank
            XCTAssertEqual(RecognitionRequest(settings: s).selection, .invalid, blank)
        }
    }
    func testOnlyLocalEnginesRunLocalOnlyWork() {
        XCTAssertEqual(RecognitionEngine.allCases.filter(\.blocksLocalOnlyWork), [.cloud, .invalid])
    }
}
