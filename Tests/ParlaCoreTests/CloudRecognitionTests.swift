import XCTest
@testable import ParlaCore

final class CloudHTTP: HTTPPosting {
    var requests: [URLRequest] = []
    var status = 200
    var body = Data(#"{"text":"hello world"}"#.utf8)
    var error: Error?
    var onPost: (() -> Void)?
    var suspend = false
    func post(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request); onPost?()
        if suspend { try await Task.sleep(nanoseconds: 30_000_000_000) } // throws when the Task is cancelled
        if let error { throw error }
        return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

final class CloudStubLocal: RecognitionClient {
    var calls = 0
    func recognize(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> RecognitionNativeOutcome {
        calls += 1; return .completed(.init(text: "local"))
    }
    func transcribe(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> String? { nil }
}

final class CloudRecognitionTests: XCTestCase {
    let http = CloudHTTP(), local = CloudStubLocal()
    let base = "https://api.groq.com/openai/v1"
    func client(key: String? = "k", mayUpload: @escaping () async -> Bool = { true }) -> CloudRecognition {
        CloudRecognition(baseURL: base, model: "whisper-large-v3-turbo", apiKey: { key }, http: http, mayUpload: mayUpload, local: { self.local })
    }
    var bodyText: String { String(decoding: http.requests.first?.httpBody ?? Data(), as: UTF8.self) }
    let samples: [Float] = [0, 0.5, -0.5]

    func testWAVHeaderAndLength() {
        let d = CloudWAV.encode([0, 1, -1, 2])
        XCTAssertEqual(d.count, 44 + 8)
        XCTAssertEqual(d.prefix(4), Data("RIFF".utf8)); XCTAssertEqual(d[8..<12], Data("WAVE".utf8))
        XCTAssertEqual(d[24..<28], Data([0x80, 0x3E, 0, 0]))
        XCTAssertEqual(d[46..<48], Data([0xFF, 0x7F]))
        XCTAssertEqual(d[50..<52], Data([0xFF, 0x7F]))
    }

    func testSuccessSendsMultipartAndReturnsText() async throws {
        let c = client(mayUpload: { true })
        let out = await c.recognize(samples, initialPrompt: "Sinead", language: "en", shouldAbort: nil)
        XCTAssertEqual(out.text, "hello world"); XCTAssertNil(c.lastFallback); XCTAssertEqual(local.calls, 0)
        XCTAssertEqual(http.requests.count, 1)
        let req = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(req.url?.absoluteString, base + "/audio/transcriptions")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.timeoutInterval, 15)
        let boundary = try XCTUnwrap(req.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last)
        XCTAssertTrue(boundary.hasPrefix("parla-"))
        XCTAssertEqual(req.allHTTPHeaderFields, ["Authorization": "Bearer k", "Content-Type": "multipart/form-data; boundary=\(boundary)"])
        var body = Data()
        for (name, value) in [("model", "whisper-large-v3-turbo"), ("response_format", "json"), ("temperature", "0"),
                              ("language", "en"), ("prompt", "Sinead")] {
            body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        // Independent 16 kHz PCM fixture for [0, 0.5, -0.5].
        body += Data("RIFF*\0\0\0WAVEfmt ".utf8) + Data([16,0,0,0, 1,0, 1,0, 128,62,0,0, 0,125,0,0, 2,0, 16,0])
        body += Data("data".utf8) + Data([6,0,0,0, 0,0, 255,63, 1,192])
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        XCTAssertEqual(req.httpBody, body)
    }

    func testResolvedLanguageReachesMultipartAndAutoOmitsField() async throws {
        for (json, automatic) in [
            (#"{"dictationLanguage":"hi"}"#, false), (#"{"dictationLanguage":"auto"}"#, true),
            (#"{"recognitionEngine":"cloud","language":"hi"}"#, false), (#"{"recognitionEngine":"cloud"}"#, true)
        ] {
            http.requests = []
            var settings = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
            settings.recognitionEngine = .cloud
            settings.cloudTranscription.consentedHost = "api.groq.com"
            let factory = RecognitionFactory(cloudKey: { _ in "test" }, cloudHTTP: http)
            let handle = try await factory.acquire(request: RecognitionRequest(settings: settings))
            let result = await handle.recognize(samples, pass: .fullFinal)
            XCTAssertEqual(result.text, "hello world")
            XCTAssertEqual(bodyText.contains("name=\"language\""), !automatic, json)
            if !automatic { XCTAssertTrue(bodyText.contains("name=\"language\"\r\n\r\nhi\r\n")) }
        }
    }

    func testNoLanguageFieldWhenAuto() async {
        _ = await client().recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertFalse(bodyText.contains("name=\"language\"")); XCTAssertFalse(bodyText.contains("name=\"prompt\""))
    }

    func assertFallback(_ c: CloudRecognition, _ expected: CloudRecognition.Fallback, requests: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
        let out = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertEqual(out.text, "local", file: file, line: line)
        XCTAssertEqual(c.lastFallback, expected, file: file, line: line)
        XCTAssertEqual(http.requests.count, requests, file: file, line: line)
    }

    func testNetworkErrorFallsBackToLocal() async {
        http.error = URLError(.notConnectedToInternet); await assertFallback(client(), .unavailable)
    }
    func testSecureFocusWithholdsUploadAndRecognizesLocallyOnce() async {
        await assertFallback(client(mayUpload: { false }), .passwordField, requests: 0)
        XCTAssertEqual(local.calls, 1)
    }
    func testFocusTurningSecureDuringKeyReadWithholdsUpload() async {
        var secure = false
        let c = CloudRecognition(baseURL: base, model: "m", apiKey: { secure = true; return "k" },
            http: http, mayUpload: { !secure }, local: { self.local })
        await assertFallback(c, .passwordField, requests: 0)
        XCTAssertTrue(secure)
    }
    func testCancellationDuringFocusCheckSkipsUploadAndFallback() async {
        for cancelTask in [true, false] {
            for allowed in [true, false] {
                let operation = PendingOperation(name: "Dictation")
                let c = CloudRecognition(baseURL: base, model: "m", apiKey: { "k" }, http: http, mayUpload: {
                    if cancelTask { withUnsafeCurrentTask { $0?.cancel() } } else { operation.revoke() }
                    return allowed
                }, local: { XCTFail("Canceled recognition constructed a local client"); return self.local })
                let out = await Task { await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { operation.shouldAbort }) }.value
                XCTAssertEqual(out, .canceled); XCTAssertNil(c.lastFallback)
            }
        }
        XCTAssertEqual(http.requests.count, 0); XCTAssertEqual(local.calls, 0)
    }
    func testUploadProbeSkippedIfCanceledWhilePreparingRequest() async {
        let operation = PendingOperation(name: "Dictation")
        let c = CloudRecognition(baseURL: base, model: "m", apiKey: { operation.revoke(); return "k" },
            http: http, mayUpload: { XCTFail("Canceled before the focus check"); return true }, local: { self.local })
        let result = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { operation.shouldAbort })
        XCTAssertEqual(result, .canceled); XCTAssertNil(c.lastFallback)
        XCTAssertTrue(http.requests.isEmpty); XCTAssertEqual(local.calls, 0)
    }
    func testKeylessLocalServerChecksEachUploadAndClearsSecureNotice() async {
        var checks = 0
        let c = CloudRecognition(baseURL: "http://localhost:8000/v1", model: "whisper-1", apiKey: { nil },
            http: http, mayUpload: { checks += 1; return checks > 1 }, local: { self.local })
        await assertFallback(c, .passwordField, requests: 0)
        XCTAssertEqual(c.lastFallback?.hudNotice(over: .done, secure: false),
                       .notice("Cloud skipped for secure input — used the local model"))
        XCTAssertNil(c.lastFallback?.hudNotice(over: .done, secure: true))
        http.onPost = { XCTAssertEqual(checks, 2) }
        let result = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertEqual(result.text, "hello world"); XCTAssertNil(c.lastFallback)
        XCTAssertEqual(checks, 2); XCTAssertEqual(http.requests.count, 1); XCTAssertEqual(local.calls, 1)
    }
    func testServerErrorFallsBackToLocal() async { http.status = 500; await assertFallback(client(), .unavailable) }
    func testUnauthorizedFallsBackWithKeyRejected() async {
        http.status = 401; await assertFallback(client(), .keyRejected)
        http.status = 403; await assertFallback(client(), .keyRejected, requests: 2)
    }
    func testMissingKeyFallsBackWithoutRequest() async {
        await assertFallback(client(key: nil), .keyRejected, requests: 0)
        await assertFallback(client(key: "  \n"), .keyRejected, requests: 0)
    }
    func testKeylessLocalServerUploadsWithoutAuthorization() async {
        for base in ["http://localhost:8000/v1", "http://127.0.0.1:8000/v1", "http://[::1]:8000/v1", "http://mac-mini.local/v1",
                     "http://10.0.0.5/v1", "http://172.16.1.2/v1", "http://172.31.255.1/v1", "http://192.168.1.20:9000/v1"] {
            let http = CloudHTTP()
            let c = CloudRecognition(baseURL: base, model: "m", apiKey: { nil }, http: http, local: { self.local })
            let out = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
            XCTAssertEqual(out.text, "hello world", base); XCTAssertNil(c.lastFallback, base)
            XCTAssertNil(http.requests.first?.value(forHTTPHeaderField: "Authorization"), base)
        }
    }
    func testKeylessRemoteServerStillFallsBack() async {
        for base in ["https://api.groq.com/openai/v1", "http://172.32.0.1/v1", "http://11.0.0.1/v1", "http://192.169.0.1/v1", "http://localhost.example.com/v1"] {
            let http = CloudHTTP()
            let c = CloudRecognition(baseURL: base, model: "m", apiKey: { nil }, http: http, local: { self.local })
            _ = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
            XCTAssertEqual(c.lastFallback, .keyRejected, base); XCTAssertEqual(http.requests.count, 0, base)
        }
    }
    func testSavedKeyIsSentToLocalServer() async {
        let c = CloudRecognition(baseURL: "http://localhost:8000/v1", model: "m", apiKey: { "k" }, http: http, local: { self.local })
        _ = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
    }
    func testOversizeSkipsUpload() async {
        let c = client()
        let out = await c.recognize([Float](repeating: 0, count: (CloudWAV.maxBytes - 44) / 2 + 1), initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertEqual(out.text, "local"); XCTAssertEqual(c.lastFallback, .unavailable); XCTAssertTrue(http.requests.isEmpty)
    }
    func testAbortBeforeUploadIsCanceled() async {
        let out = await client().recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { true })
        XCTAssertEqual(out, .canceled); XCTAssertTrue(http.requests.isEmpty); XCTAssertEqual(local.calls, 0)
    }
    func testAbortAfterResponseIsCanceledWithoutFallback() async {
        var aborted = false; http.onPost = { aborted = true }; http.status = 500
        let c = client()
        let out = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { aborted })
        XCTAssertEqual(out, .canceled); XCTAssertEqual(local.calls, 0); XCTAssertNil(c.lastFallback)
    }
    /// Runs recognize inside a Task that is already cancelled before recognition starts.
    func preCancelled(_ c: CloudRecognition, _ samples: [Float]) async -> RecognitionNativeOutcome {
        await Task { () -> RecognitionNativeOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { false })
        }.value
    }
    func testPreCancelledTaskNeverUploadsOrFallsBack() async {
        let tooLong = [Float](repeating: 0, count: (CloudWAV.maxBytes - 44) / 2 + 1)
        for (c, input) in [(client(), samples), (client(key: nil), samples), (client(), tooLong)] {
            let out = await preCancelled(c, input)
            XCTAssertEqual(out, .canceled); XCTAssertNil(c.lastFallback)
        }
        XCTAssertTrue(http.requests.isEmpty); XCTAssertEqual(local.calls, 0)
    }
    func testTaskCancelledWhileUploadingIsCanceledWithoutFallback() async {
        let c = client(), samples = samples
        // post runs inside recognize's Task, so this cancels exactly that Task mid-upload.
        http.onPost = { withUnsafeCurrentTask { $0?.cancel() } }; http.error = URLError(.cancelled)
        let out = await Task { await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { false }) }.value
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertEqual(out, .canceled); XCTAssertEqual(local.calls, 0); XCTAssertNil(c.lastFallback)
    }
    func testTaskCancelledWhileReadingKeyNeverUploadsOrFallsBack() async {
        for key in ["k", nil] as [String?] {
            let c = CloudRecognition(baseURL: base, model: "m", apiKey: { withUnsafeCurrentTask { $0?.cancel() }; return key },
                                     http: http, local: { self.local })
            let samples = samples
            let out = await Task { await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { false }) }.value
            XCTAssertEqual(out, .canceled, String(describing: key)); XCTAssertNil(c.lastFallback)
        }
        XCTAssertTrue(http.requests.isEmpty); XCTAssertEqual(local.calls, 0)
    }
    func testExternalCancelDuringSuspendedUploadIsCanceledWithoutFallback() async {
        http.suspend = true
        let c = client(), samples = samples
        let (posted, signal) = AsyncStream<Void>.makeStream()
        http.onPost = { signal.yield() } // fires inside post, just before it suspends
        let task = Task { await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { false }) }
        var it = posted.makeAsyncIterator(); _ = await it.next()
        task.cancel()
        let out = await task.value
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertEqual(out, .canceled); XCTAssertEqual(local.calls, 0); XCTAssertNil(c.lastFallback)
    }
    func testTaskCancelledWhileBuildingLocalClientNeverRunsIt() async {
        http.status = 500
        let c = CloudRecognition(baseURL: base, model: "m", apiKey: { "k" }, http: http,
                                 local: { withUnsafeCurrentTask { $0?.cancel() }; return self.local })
        let samples = samples
        let out = await Task { await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { false }) }.value
        XCTAssertEqual(out, .canceled); XCTAssertEqual(local.calls, 0); XCTAssertNil(c.lastFallback)
    }
    func testTaskCancelledWhileLocalBuildThrowsIsCanceled() async {
        http.status = 500
        struct Boom: Error {}
        let c = CloudRecognition(baseURL: base, model: "m", apiKey: { "k" }, http: http,
                                 local: { withUnsafeCurrentTask { $0?.cancel() }; throw Boom() })
        let samples = samples
        let out = await Task { await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: { false }) }.value
        XCTAssertEqual(out, .canceled); XCTAssertNil(c.lastFallback)
    }
    func testEmptyTextIsCompletedNotFallback() async {
        http.body = Data(#"{"text":""}"#.utf8)
        let c = client()
        let out = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertEqual(out, .completed(.init(text: ""))); XCTAssertNil(c.lastFallback); XCTAssertEqual(local.calls, 0)
    }
    func testUnparseableBodyFallsBack() async { http.body = Data("<html>".utf8); await assertFallback(client(), .unavailable) }
    func testLocalThrowingIsClientUnavailable() async {
        http.status = 500
        let c = CloudRecognition(baseURL: base, model: "m", apiKey: { "k" }, http: http, local: { throw URLError(.unknown) })
        let out = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil)
        XCTAssertEqual(out, .failed(.clientUnavailable)); XCTAssertEqual(c.lastFallback, .unavailable)
    }
    func testLastFallbackResetsEachCall() async {
        let c = client(); http.status = 500
        _ = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil); XCTAssertEqual(c.lastFallback, .unavailable)
        http.status = 200
        _ = await c.recognize(samples, initialPrompt: nil, language: nil, shouldAbort: nil); XCTAssertNil(c.lastFallback)
    }
    func testPromptRespectsBudget() {
        let terms = (0..<200).map { $0.isMultiple(of: 2) ? "शब्दकोश\($0)नमस्ते" : "Kubernetes\($0)" }
        let prompt = VocabularyHints.asrPrompt(terms, budget: client().promptBudget)!
        XCTAssertLessThanOrEqual((prompt.utf8.count + 2) / 3, 200)
        XCTAssertEqual(client().capabilities, .cloud)
    }
    func testKeyNeverAppearsInErrorsOrBodyOutsideHeader() async {
        let secret = "gsk_SECRET123"
        _ = await client(key: secret).recognize(samples, initialPrompt: "p", language: "en", shouldAbort: nil)
        let req = http.requests[0]
        XCTAssertFalse(bodyText.contains(secret)); XCTAssertFalse(req.url!.absoluteString.contains(secret))
        XCTAssertEqual(req.allHTTPHeaderFields?.filter { $0.value.contains(secret) }.map(\.key), ["Authorization"])
        XCTAssertFalse(CloudRecognition.Fallback.unavailable.message.contains(secret))
    }
    func testFallbackNoticeOnlyReplacesPlainSuccessOutsideSecureFields() {
        let f = CloudRecognition.Fallback.unavailable
        XCTAssertEqual(f.hudNotice(over: .done, secure: false), .notice(f.message))
        XCTAssertNil(f.hudNotice(over: .done, secure: true)) // never over a password field
        for shown: HUDState? in [nil, .error("x"), .rawFallback("x"), .savedToHistory, .cleanedInHistory, .polishing, .cancelled, .notice("x")] {
            XCTAssertNil(f.hudNotice(over: shown, secure: false), "\(String(describing: shown))")
        }
    }
    func testFallbackMessages() {
        XCTAssertEqual(CloudRecognition.Fallback.unavailable.message, "Cloud unavailable — used the local model")
        XCTAssertEqual(CloudRecognition.Fallback.keyRejected.message, "Cloud key rejected — used the local model")
    }
}
