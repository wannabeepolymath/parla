import ParlaCore
import XCTest
@testable import Parla

final class HubModelTests: XCTestCase {
    func testLanguageChoiceUpdatesReadinessWithoutChangingOrDownloadingAModel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(url: dir.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        let hub = HubModel(store: store, history: HistoryStore(url: dir.appendingPathComponent("history.json")),
                           recordings: RecordingStore(directory: dir.appendingPathComponent("recordings")))
        hub.onDownloadModel = { _ in XCTFail("Selecting a language must never start a model download") }
        var selections: [RecognitionRequest] = []
        hub.onPreparationSelection = { selections.append($1) }
        hub.settings.language = "fr"
        XCTAssertEqual(selections.last?.languageRefusal, .englishOnly)
        XCTAssertNil(hub.settings.whisperModelPath)
        XCTAssertEqual(hub.recognitionCapabilityDetail, DictationLanguageRefusal.englishOnly.description)
        XCTAssertEqual(hub.dictationLanguageWarning(for: hub.settings),
                       "This Whisper model is English only. Choose English or use Base (Multilingual) in General.")
        hub.settings.recognitionEngine = .cloud
        hub.settings.cloudTranscription.consentedHost = "api.groq.com"
        XCTAssertEqual(selections.last?.selection.engine, .cloud)
        XCTAssertTrue(hub.dictationLanguageWarning(for: hub.settings)?.hasPrefix("Local fallback is unavailable.") == true)
        hub.settings.recognitionEngine = .appleSpeech
        hub.settings.language = nil
        XCTAssertEqual(selections.last?.selection, .appleSpeech(locale: "en_US"))
        XCTAssertEqual(hub.dictationLanguageDetail(for: hub.settings),
                       "Apple Speech can’t auto-detect. It will use English (United States).")
        hub.settings.recognitionEngine = .parakeet
        XCTAssertNil(hub.dictationLanguageWarning(for: hub.settings))
        hub.settings.language = "ja"
        XCTAssertEqual(selections.last?.selection, .invalid)
        XCTAssertEqual(hub.dictationLanguageWarning(for: hub.settings),
                       "Parakeet doesn’t support this language. Choose another language or engine.")
        hub.flushPendingSave()
        XCTAssertEqual(store.load().language, "ja")
    }

    /// A debounced save that has already run must not run again at the next
    /// refresh(): the replay wrote the Hub's copy over whatever had reached
    /// settings.json since — a finished download's model path — and the app
    /// switched straight back to the old model.
    func testAFiredSaveIsNotReplayedOverALaterWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(url: dir.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        let hub = HubModel(store: store, history: HistoryStore(url: dir.appendingPathComponent("history.json")), recordings: RecordingStore(directory: dir.appendingPathComponent("recordings")))
        hub.refresh()
        hub.settings.showHudAlways.toggle()             // a Hub edit, saved on a 0.5 s debounce…
        RunLoop.main.run(until: Date() + 0.8)           // …which fires
        XCTAssertFalse(store.load().showHudAlways)

        var s = store.load()                            // finishDownload's write
        s.whisperModelPath = "/models/new.bin"
        try store.save(s)
        hub.refresh()

        XCTAssertEqual(store.load().whisperModelPath, "/models/new.bin")
        XCTAssertEqual(hub.settings.whisperModelPath, "/models/new.bin")
    }
}
