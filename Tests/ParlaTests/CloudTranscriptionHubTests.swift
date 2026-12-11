import XCTest
@testable import ParlaCore
@testable import Parla

@MainActor final class CloudTranscriptionHubTests: XCTestCase {
    func testCloudSettingsChangeReselectsAndNewHostAsksConsentAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-hub-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = HubModel(store: SettingsStore(url: root.appendingPathComponent("settings.json"), credentials: testCredentialStore()),
                           history: HistoryStore(url: root.appendingPathComponent("history.json")),
                           recordings: RecordingStore(directory: root.appendingPathComponent("recordings")))
        var selections: [RecognitionSelection] = []
        hub.onPreparationSelection = { selections.append($1.selection) }

        hub.settings.recognitionEngine = .cloud
        hub.settings.cloudTranscription.consentedHost = "api.groq.com"
        XCTAssertEqual(selections.last, .cloud(baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo"))
        hub.settings.cloudTranscription.model = "whisper-large-v3"
        XCTAssertEqual(selections.last, .cloud(baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3"))

        hub.settings.cloudTranscription.baseURL = "https://API.groq.com/openai/v1/"  // same host
        XCTAssertTrue(hub.settings.cloudTranscription.consented)
        hub.settings.cloudTranscription.baseURL = "https://api.openai.com/v1"
        XCTAssertFalse(hub.settings.cloudTranscription.consented)
        XCTAssertEqual(selections.last, .invalid)
        hub.settings.cloudTranscription.baseURL = "https://api.groq.com/openai/v1"  // back to the accepted host
        XCTAssertTrue(hub.settings.cloudTranscription.consented)
        // Consent binds the explicit port too; the default port is normalized away.
        hub.settings.cloudTranscription.baseURL = "https://api.groq.com:443/openai/v1"
        XCTAssertTrue(hub.settings.cloudTranscription.consented)
        hub.settings.cloudTranscription.baseURL = "http://localhost:8000/v1"
        XCTAssertEqual(HubModel.cloudHost(hub.settings.cloudTranscription.baseURL), "localhost:8000")
        hub.settings.cloudTranscription.consentedHost = "localhost:8000"
        XCTAssertTrue(hub.settings.cloudTranscription.consented)
        hub.settings.cloudTranscription.baseURL = "http://localhost:9000/v1"
        XCTAssertFalse(hub.settings.cloudTranscription.consented)
        hub.settings.cloudTranscription.baseURL = "http://localhost/v1"
        XCTAssertFalse(hub.settings.cloudTranscription.consented)
    }
}
