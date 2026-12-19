import Darwin
import XCTest
import ParlaCore
@testable import Parla

final class HubVocabularyTests: XCTestCase {
    private var directory: URL!
    private var store: SettingsStore!
    private var hub: HubModel!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("parla-hub-vocabulary-tests-\(UUID().uuidString)")
        store = SettingsStore(url: directory.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        try store.save(Settings())
        hub = HubModel(store: store, history: HistoryStore(url: directory.appendingPathComponent("history.json")), recordings: RecordingStore(directory: directory.appendingPathComponent("recordings")))
        hub.refresh()
    }

    override func tearDownWithError() throws {
        hub.flushPendingSave()
        hub = nil
        try FileManager.default.removeItem(at: directory)
    }

    func testManualPriorityReplacementSaveAndStalePreview() throws {
        hub.words = [.init(text: "first"), .init(text: "second")]
        hub.moveWord(hub.words[1].id, by: -1)
        hub.replacements = [.init(source: "cat", replacement: "$1\\line\nnext")]
        hub.flushPendingSave()
        XCTAssertEqual(store.load().dictionary, ["second", "first"])
        XCTAssertEqual(store.load().replacements, [.init(source: "cat", replacement: "$1\\line\nnext")])
        var incoming = Settings()
        incoming.dictionary = ["imported"]
        hub.previewVocabulary(try VocabularyDocument(settings: incoming).encoded())
        XCTAssertNotNil(hub.importPreview)
        hub.words.append(.init(text: "newer edit"))
        XCTAssertNil(hub.importPreview)
        hub.applyVocabulary(.replace)
        hub.flushPendingSave()
        XCTAssertEqual(store.load().dictionary, ["second", "first", "newer edit"])
    }

    func testOversizedNewHintIsRejectedAndExistingLargeHintIsKept() throws {
        let huge = String(repeating: "界", count: 100)
        hub.words = [.init(text: "Kubernetes"), .init(text: huge)]
        hub.settings.historyEnabled = false
        hub.flushPendingSave()
        // The refused word stays out, but it no longer blocks unrelated settings.
        XCTAssertNil(hub.saveError)
        XCTAssertEqual(store.load().dictionary, ["Kubernetes"])
        XCTAssertFalse(store.load().historyEnabled)
        XCTAssertNotNil(hub.vocabularyDraft.problems[hub.words[1].id])
        XCTAssertNil(hub.vocabularyDraft.problems[hub.words[0].id])
        var legacy = Settings()
        legacy.dictionary = [huge, "keep"]
        try store.save(legacy)
        hub.refresh()
        hub.settings.historyEnabled = false
        hub.flushPendingSave()
        XCTAssertNil(hub.saveError)
        XCTAssertEqual(store.load().dictionary, legacy.dictionary)
    }

    func testSnippetEditorRefusesWhatDictationOrExportCannotUse() throws {
        let rows: [HubModel.SnippetRow] = [
            .init(trigger: "my address", expansion: "1 Main St"), .init(trigger: "My Address!", expansion: "dup"),
            .init(trigger: "code 1", expansion: "x"), .init(trigger: "code first", expansion: "y"),
            .init(trigger: "!!!", expansion: "bang"), .init(trigger: "empty", expansion: " "),
            .init(trigger: String(repeating: "a", count: 257), expansion: "x"),
            .init(trigger: "big", expansion: String(repeating: "b", count: VocabularyDocument.maxTextBytes + 1)),
            .init(trigger: "my office address", expansion: "2 Office Rd"), .init(trigger: "C++", expansion: "C plus plus"),
        ]
        hub.snippets = rows
        hub.flushPendingSave()
        XCTAssertNil(hub.saveError)
        XCTAssertEqual(store.load().snippets, ["my address": "1 Main St", "code 1": "x",
                                               "my office address": "2 Office Rd", "C++": "C plus plus"])
        let problems = hub.vocabularyDraft.problems
        XCTAssertEqual(rows.map { problems[$0.id] != nil }, [false, true, false, true, true, true, true, true, false, false])
        XCTAssertNoThrow(try VocabularyDocument(settings: store.load()).encoded())
    }

    func testDictionaryEditorRefusesDuplicatesAndRoundTripsUnchanged() throws {
        hub.words = ["Kubernetes", "kubernetes ", "C++", "New  York", "new york", "k8s"].map { .init(text: $0) }
        hub.replacements = [.init(source: "k8s", replacement: "Kubernetes"), .init(source: "k8s", replacement: "K8S"),
                            .init(source: "K8s", replacement: "Kubernetes")]
        hub.flushPendingSave()
        let saved = store.load()
        XCTAssertEqual(saved.dictionary, ["Kubernetes", "C++", "New York", "k8s"])
        XCTAssertEqual(saved.replacements, [.init(source: "k8s", replacement: "Kubernetes"), .init(source: "K8s", replacement: "Kubernetes")])
        XCTAssertEqual(hub.words.map { hub.vocabularyDraft.problems[$0.id] != nil }, [false, true, false, false, true, false])
        XCTAssertNotNil(hub.vocabularyDraft.problems[hub.replacements[1].id])
        let back = try VocabularyImportPreview(data: VocabularyDocument(settings: saved).encoded(), settings: saved)
        XCTAssertEqual(back.duplicateWords, 0)
        XCTAssertEqual(back.result(mode: .replace), VocabularyDocument(settings: saved))
    }

    func testSavedEntriesThatBreakTheNewRulesStillLoadSaveAndDelete() throws {
        var legacy = Settings()
        legacy.dictionary = ["Foo", "foo", "Foo"]
        legacy.snippets = ["my address": "a", "My Address!": "b", "!!!": "c", "empty": "", String(repeating: "a", count: 300): "x"]
        legacy.replacements = [.init(source: "k8s", replacement: "one"), .init(source: "k8s", replacement: "two")]
        try store.save(legacy)
        hub.refresh()
        XCTAssertEqual(hub.snippets.count, 5); XCTAssertEqual(hub.words.count, 3)
        hub.settings.historyEnabled = false
        hub.flushPendingSave()
        XCTAssertNil(hub.saveError)
        XCTAssertEqual(store.load().dictionary, legacy.dictionary)
        XCTAssertEqual(store.load().snippets, legacy.snippets)
        XCTAssertEqual(store.load().replacements, legacy.replacements)
        hub.snippets.removeAll { $0.trigger == "My Address!" }
        hub.words.removeLast()
        hub.flushPendingSave()
        legacy.snippets["My Address!"] = nil
        XCTAssertEqual(store.load().snippets, legacy.snippets)
        XCTAssertEqual(store.load().dictionary, ["Foo", "foo"])
    }

    func testExportRefusalNamesTheContentNotTheLocation() throws {
        var legacy = Settings(); legacy.snippets = [String(repeating: "a", count: 300): "x"]
        try store.save(legacy)
        hub.refresh()
        var panelShown = false
        hub.vocabularyExportPanel = { panelShown = true; return nil }
        hub.exportVocabulary()
        let message = try XCTUnwrap(hub.transferMessage)
        XCTAssertTrue(message.contains("snippet"), message)
        XCTAssertFalse(message.contains("location"), message)
        XCTAssertFalse(panelShown)
    }

    func testFileBecomingInvalidAfterPreviewDisablesHubWithoutEdits() throws {
        var incoming = Settings()
        incoming.dictionary = ["imported"]
        hub.previewVocabulary(try VocabularyDocument(settings: incoming).encoded())
        XCTAssertNotNil(hub.importPreview)
        try Data("new invalid settings".utf8).write(to: store.url)
        hub.applyVocabulary(.merge)
        XCTAssertNotNil(hub.loadError)
        XCTAssertEqual(try Data(contentsOf: store.url), Data("new invalid settings".utf8))
    }

    func testLoadErrorBlocksImportAndSaveErrorBlocksPreview() throws {
        let data = try VocabularyDocument(settings: Settings()).encoded()
        try Data("bad settings".utf8).write(to: store.url)
        hub.refresh()
        XCTAssertNotNil(hub.loadError)
        hub.previewVocabulary(data)
        XCTAssertNil(hub.importPreview)
        hub.applyVocabulary(.merge)
        XCTAssertEqual(try Data(contentsOf: store.url), Data("bad settings".utf8))
        hub.loadError = nil
        hub.saveError = "save failed"
        hub.previewVocabulary(data)
        XCTAssertNil(hub.importPreview)
    }
}


extension HubVocabularyTests {
    @MainActor func testSavedOriginalHardlinkGuardPrecedesActualInjectedWriter() async throws {
        let rig = try SavedImportRig(), original = try await rig.run()
        let alias = rig.root.appendingPathComponent("original-hardlink.json")
        XCTAssertEqual(link(original.path,alias.path),0)
        rig.hub.vocabularyExportWriter = { bytes,_ in rig.written.append(bytes) }
        rig.hub.vocabularyExportPanel = { alias }; rig.hub.exportVocabulary(); XCTAssertTrue(rig.written.isEmpty)
        rig.hub.vocabularyExportPanel = { rig.root.appendingPathComponent("safe.json") }
        rig.hub.exportVocabulary(); XCTAssertEqual(rig.written.count,1)
        XCTAssertEqual(rig.native.calls.count,1)
        try await rig.close()
    }
}
