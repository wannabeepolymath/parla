import XCTest
@testable import ParlaCore

final class NoteModelsTests: XCTestCase {
    let key = "sk-test-NOTES-KEY"
    let compatibleURL = "https://llm.example.com/v1"

    func anthropic() -> (Settings, CredentialStore) {
        let backend = FakeCredentialBackend(); backend.values[.anthropic] = key
        var s = Settings(); s.notesRoute = "provider"
        return (s, CredentialStore(backend: backend))
    }
    func compatible() throws -> (Settings, CredentialStore) {
        var s = Settings(); s.notesRoute = "provider"; s.cleanup.provider = "openai-compatible"; s.cleanup.baseURL = compatibleURL; s.cleanup.model = "m1"
        let backend = FakeCredentialBackend(); backend.values[try CredentialScope.compatible(compatibleURL)] = key
        return (s, CredentialStore(backend: backend))
    }
    func body(_ http: MockHTTP) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(http.lastRequest?.httpBody)) as? [String: Any])
    }
    static let anthropicReply = Data(#"{"content":[{"type":"text","text":"{\"kind\":\"meeting\"}"}],"stop_reason":"end_turn"}"#.utf8)
    static let compatibleReply = Data(#"{"choices":[{"message":{"content":"{\"kind\":\"meeting\"}"},"finish_reason":"stop"}]}"#.utf8)

    func testProviderCompleteBuildsRequestWithoutCleanupPrompt() async throws {
        let http = MockHTTP(); http.body = Self.anthropicReply
        let (s, credentials) = anthropic()
        let made = try NoteModels.provider(settings: s, env: [:], credentials: credentials, http: http)
        XCTAssertEqual(made.name, "claude-haiku-4-5")
        let reply = try await made.model("NOTE SYSTEM", "L1 [0:00] hello")
        XCTAssertEqual(reply, #"{"kind":"meeting"}"#)
        XCTAssertEqual(http.lastRequest?.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(http.lastRequest?.value(forHTTPHeaderField: "x-api-key"), key)
        var json = try body(http)
        XCTAssertEqual(json["system"] as? String, "NOTE SYSTEM")
        XCTAssertEqual(json["max_tokens"] as? Int, 4_000)
        XCTAssertEqual((json["messages"] as? [[String: String]])?.first?["content"], "L1 [0:00] hello")
        XCTAssertFalse(String(decoding: http.lastRequest?.httpBody ?? Data(), as: UTF8.self).contains("dictated"))

        let compatibleHTTP = MockHTTP(); compatibleHTTP.body = Self.compatibleReply
        let (cs, ccredentials) = try compatible()
        let other = try NoteModels.provider(settings: cs, env: [:], credentials: ccredentials, http: compatibleHTTP)
        XCTAssertEqual(other.name, "m1")
        let otherReply = try await other.model("NOTE SYSTEM", "L1 [0:00] hello")
        XCTAssertEqual(otherReply, #"{"kind":"meeting"}"#)
        XCTAssertEqual(compatibleHTTP.lastRequest?.url?.absoluteString, compatibleURL + "/chat/completions")
        XCTAssertEqual(compatibleHTTP.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
        json = try body(compatibleHTTP)
        XCTAssertEqual(json["model"] as? String, "m1")
        XCTAssertEqual(json["max_completion_tokens"] as? Int, 4_000)
        XCTAssertEqual(json["messages"] as? [[String: String]], [["role": "system", "content": "NOTE SYSTEM"], ["role": "user", "content": "L1 [0:00] hello"]])
    }

    func testProviderTimeoutIsNinetySeconds() async throws {
        let http = MockHTTP(); http.body = Self.anthropicReply
        let (s, credentials) = anthropic()
        _ = try await NoteModels.provider(settings: s, env: [:], credentials: credentials, http: http).model("s", "u")
        XCTAssertEqual(http.lastRequest?.timeoutInterval, 90)
        let compatibleHTTP = MockHTTP(); compatibleHTTP.body = Self.compatibleReply
        let (cs, ccredentials) = try compatible()
        _ = try await NoteModels.provider(settings: cs, env: [:], credentials: ccredentials, http: compatibleHTTP).model("s", "u")
        XCTAssertEqual(compatibleHTTP.lastRequest?.timeoutInterval, 90)
    }

    func testCleanDefaultTimeoutUnchanged() async throws {
        let context = CleanupContext(dictionary: [], snippets: [:], appName: nil)
        let http = MockHTTP(); http.body = Self.anthropicReply
        _ = try await CleanupClient(apiKey: "k", model: "m", http: http, usage: { _, _, _ in }).clean(transcript: "hi", context: context)
        XCTAssertEqual(http.lastRequest?.timeoutInterval, 15)
        XCTAssertEqual(try body(http)["max_tokens"] as? Int, 4096)
        let compatibleHTTP = MockHTTP(); compatibleHTTP.body = Self.compatibleReply
        _ = try await OpenAICompatClient(baseURL: compatibleURL, apiKey: nil, model: "m", http: compatibleHTTP, usage: { _, _, _ in })
            .clean(transcript: "hi", context: context)
        XCTAssertEqual(compatibleHTTP.lastRequest?.timeoutInterval, 15)
        XCTAssertEqual(try body(compatibleHTTP)["max_completion_tokens"] as? Int, 4096)
    }

    func testProviderErrorTextIsRedacted() async throws {
        let echo = Data(#"{"error":{"type":"authentication_error","message":"bad key sk-test-NOTES-KEY"}}"#.utf8)
        let http = MockHTTP(); http.status = 401; http.body = echo
        let (s, credentials) = anthropic()
        let compatibleHTTP = MockHTTP(); compatibleHTTP.status = 401; compatibleHTTP.body = echo
        let (cs, ccredentials) = try compatible()
        for model in [try NoteModels.provider(settings: s, env: [:], credentials: credentials, http: http).model,
                      try NoteModels.provider(settings: cs, env: [:], credentials: ccredentials, http: compatibleHTTP).model] {
            do {
                _ = try await model("s", "u"); XCTFail("expected an error")
            } catch let error as CleanupError {
                XCTAssertFalse(error.description.contains(key)); XCTAssertFalse(error.userMessage.contains(key))
                XCTAssertTrue(error.description.contains("[redacted]"))
                XCTAssertEqual(error.statusCode, 401)
            }
        }
    }

    func testSuccessfulRepliesAreScrubbedOnlyForLongKeys() async throws {
        func reply(key: String, content: String) async throws -> String {
            var s = Settings(); s.notesRoute = "provider"; s.cleanup.provider = "openai-compatible"; s.cleanup.baseURL = compatibleURL; s.cleanup.model = "m1"
            let backend = FakeCredentialBackend(); backend.values[try CredentialScope.compatible(compatibleURL)] = key
            let http = MockHTTP()
            http.body = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content], "finish_reason": "stop"]]])
            return try await NoteModels.provider(settings: s, env: [:], credentials: CredentialStore(backend: backend), http: http).model("s", "u")
        }
        // A short local-server placeholder must not rewrite the notes JSON.
        let notes = #"{"sections":[{"items":[{"text":"ship it"}]}]}"#
        let untouched = try await reply(key: "text", content: notes)
        XCTAssertEqual(untouched, notes)
        let long = String(repeating: "k", count: NoteModels.minimumScrubbedKeyLength)
        let scrubbed = try await reply(key: long, content: "echo \(long).")
        XCTAssertEqual(scrubbed, "echo [redacted].")
    }

    func testOnDeviceUnavailableReturnsNil() {
        XCTAssertNil(NoteModels.onDevice(availability: .ineligible))
        XCTAssertNil(NoteModels.onDevice(availability: .disabled))
        XCTAssertNil(NoteModels.onDevice(availability: .missingFramework))
    }

    func testProviderRefusesUnlessRouteIsProviderAndCleanupIsANetworkProvider() {
        let (allowed, credentials) = anthropic()
        let http = MockHTTP()
        for route in ["onDevice", "off"] {
            var s = allowed; s.notesRoute = route
            XCTAssertThrowsError(try NoteModels.provider(settings: s, env: [:], credentials: credentials, http: http))
        }
        var local = allowed; local.cleanup.provider = "apple-intelligence"
        XCTAssertThrowsError(try NoteModels.provider(settings: local, env: [:], credentials: credentials, http: http))
        XCTAssertNil(http.lastRequest)
    }

    func testNotesRouteDefaultsValidatesAndRoundTrips() throws {
        let unset = LocalCleanupNative.availability([]) == nil ? "onDevice" : "off"
        XCTAssertEqual(Settings().notesRoute, unset)
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"hudIdleSize": "large"}"#.utf8))
        XCTAssertEqual(old.notesRoute, unset)
        let bad = try JSONDecoder().decode(Settings.self, from: Data(#"{"notesRoute": "cloud"}"#.utf8))
        XCTAssertEqual(bad.notesRoute, unset)
        let encodedUnset = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as? [String: Any])
        XCTAssertNil(encodedUnset["notesRoute"], "the default is resolved on read, never saved")
        for route in ["provider", "off", "onDevice"] {
            var s = Settings(); s.notesRoute = route
            let data = try JSONEncoder().encode(s)
            XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["notesRoute"] as? String, route)
            XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: data).notesRoute, route)
        }
    }

    func testStoredTemplatesStayOutOfAutoRequestsAndDiagnostics() async throws {
        let unused = NoteKind(id: NoteKind.newTemplate().id, name: "PrivateTitle", guidance: "PrivateGuidance",
                              sections: [.init(id: "PrivateTopic", heading: "PrivateTopic", type: "task", showsHeading: true)])
        let prompt = NoteGenerator.prompt(lines: [], speakers: [], kinds: NoteKind.all, fixedKind: nil)
        for ((base, credentials), reply) in [(anthropic(), Self.anthropicReply), (try compatible(), Self.compatibleReply)] {
            var settings = base; settings.noteTemplates = [unused]
            let http = MockHTTP(); http.body = reply
            let client = try NoteModels.provider(settings: settings, env: [:], credentials: credentials, http: http)
            _ = try await client.model(prompt.system, "L1 [0:00] hello")
            let diagnostics = DiagnosticStore()
            diagnostics.start(id: UUID(), origin: .dictation).providerSettings(settings)
            let request = try XCTUnwrap(http.lastRequest?.httpBody)
            XCTAssertTrue(String(decoding: request, as: UTF8.self).contains("hello"))
            for bytes in [request, try diagnostics.snapshot().encoded()] {
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Private") || bytes.range(of: Data(unused.id.utf8)) != nil)
            }
        }
    }
}
