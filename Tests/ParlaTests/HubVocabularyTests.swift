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

    @MainActor func testWindowNamesAskOnceAndSaveWithoutRestartingTheMic() {
        let hub = HubModel(store: store, history: self.hub.history, recordings: self.hub.recordings)
        XCTAssertFalse(hub.screenGranted)
        var granted = false, requests = 0, passive = 0, general = 0
        var port = ScreenVocabulary.Port.live
        port.hasPermission = { granted }
        port.requestPermission = { requests += 1; granted = true; return true }
        hub.screenVocabulary = ScreenVocabulary(port: port)
        hub.refresh()
        XCTAssertFalse(hub.screenGranted)
        hub.settings.historyEnabled = false; hub.flushPendingSave()
        hub.onSaved = { general += 1 }; hub.onMouseBindingSaved = { passive += 1 }
        for enabled in [true, false] {
            hub.setScreenVocabulary(enabled)
            XCTAssertTrue(hub.screenGranted)
            hub.flushPendingSave()
            XCTAssertFalse(store.load().historyEnabled)
            XCTAssertEqual(store.load().screenVocabularyEnabled, enabled)
        }
        XCTAssertEqual(requests, 1); XCTAssertEqual(passive, 2); XCTAssertEqual(general, 0)
    }

    func testAddSeveralUsesEditorRulesAndKeepsRefusedLinesForCorrection() throws {
        hub.words = [.init(text: "New York")]
        hub.snippets = [.init(trigger: "home", expansion: "Main Street")]
        hub.replacements = [.init(source: "k8s", replacement: "Kubernetes")]
        hub.flushPendingSave()
        let tooLong = String(repeating: "界", count: 86)
        let list = "  new  york \r\n\t\n Parla \nPARLA\n\(long)\n San   José \n\(tooLong)\n"
        let result = hub.addDictionaryWords(list)
        XCTAssertEqual(result.message, "Added 2. Skipped 2 already in your Dictionary. 2 lines couldn't be added.")
        XCTAssertEqual(result.remaining, long + "\n" + tooLong)
        XCTAssertEqual(store.load().dictionary, ["New York", "Parla", "San José"])
        XCTAssertEqual(store.load().snippets, ["home": "Main Street"])
        XCTAssertEqual(store.load().replacements, [.init(source: "k8s", replacement: "Kubernetes")])
        XCTAssertTrue(hub.vocabularyDraft.problems.isEmpty)
    }

    func testAddSeveralAtWordLimitAndRetryAfterCorrection() {
        let fits = String(repeating: "é", count: VocabularyHints.maxHintBytes / 2)
        let refused = fits + "A"
        let result = hub.addDictionaryWords(" \(fits) \n\(refused)")
        XCTAssertEqual(result.remaining, refused)
        XCTAssertEqual(result.message, "Added 1. 1 line couldn't be added.")
        XCTAssertEqual(hub.addDictionaryWords("Corrected").message, "Added 1.")
        XCTAssertEqual(store.load().dictionary, [fits, "Corrected"])
    }

    func testAddFiftyFromFileInOrderAndSkipRepeats() throws {
        let words = (1...50).map { "Team \($0)" }
        let url = directory.appendingPathComponent("teams.txt")
        try Data(words.joined(separator: "\n").utf8).write(to: url)
        let list = try VocabularyDocument.wordListText(from: url)
        let result = hub.addDictionaryWords(list)
        XCTAssertEqual(result.message, "Added 50.")
        XCTAssertTrue(result.remaining.isEmpty)
        hub.refresh()
        XCTAssertEqual(hub.addDictionaryWords(list).message, "Added 0. Skipped 50 already in your Dictionary.")
        XCTAssertEqual(store.load().dictionary, words)
    }

    func testAddSeveralKeepsTextAndExistingDraftOnSaveFailure() {
        hub.words = [.init(text: "Original")]
        hub.flushPendingSave()
        hub.words[0].text = long
        hub.onPreparationBeforeSave = { _ in throw PreparationRefusal.busy }
        let result = hub.addDictionaryWords("original\nNew")
        XCTAssertEqual(result.remaining, "original\nNew")
        XCTAssertFalse(result.message.contains("Added"))
        XCTAssertEqual(hub.words.map(\.text), [long])
        XCTAssertEqual(store.load().dictionary, ["Original"])
        hub.onPreparationBeforeSave = { _ in }
        XCTAssertEqual(hub.addDictionaryWords(result.remaining).message, "Added 1. Skipped 1 already in your Dictionary.")
        XCTAssertEqual(store.load().dictionary, ["Original", "New"])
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
        let result = hub.addDictionaryWords("Parla\nTokyo")
        XCTAssertEqual(result.remaining, "Parla\nTokyo")
        XCTAssertTrue(hub.words.isEmpty)
        hub.previewVocabulary(data)
        XCTAssertNil(hub.importPreview)
        hub.applyVocabulary(.merge)
        XCTAssertEqual(try Data(contentsOf: store.url), Data("bad settings".utf8))
        hub.loadError = nil
        hub.saveError = "save failed"
        hub.previewVocabulary(data)
        XCTAssertNil(hub.importPreview)
    }

    private let long = String(repeating: "a", count: 257)

    private func load(_ saved: Settings) throws {
        try store.save(saved)
        hub.refresh()
    }

    func testRefusedEditKeepsTheSavedEntryUntilAValidEditOrDelete() throws {
        var saved = Settings()
        saved.dictionary = ["keep", "other"]
        saved.snippets = ["my address": "1 Main St", "sign off": "Thanks"]
        saved.replacements = [.init(source: "k8s", replacement: "Kubernetes")]
        try load(saved)
        hub.words[0].text = long
        hub.snippets[1].trigger = "My Address!" // collides with "my address"
        hub.replacements[0].replacement = String(repeating: "b", count: VocabularyDocument.maxTextBytes + 1)
        hub.settings.historyEnabled = false
        hub.flushPendingSave()
        XCTAssertNil(hub.saveError)
        var disk = store.load()
        XCTAssertEqual(disk.dictionary, saved.dictionary)
        XCTAssertEqual(disk.snippets, saved.snippets)
        XCTAssertEqual(disk.replacements, saved.replacements)
        XCTAssertFalse(disk.historyEnabled)
        XCTAssertEqual(hub.words[0].text, long)
        let problems = hub.vocabularyDraft.problems
        XCTAssertNotNil(problems[hub.words[0].id]); XCTAssertNotNil(problems[hub.snippets[1].id])
        XCTAssertNotNil(problems[hub.replacements[0].id])
        // Emptying a saved row is not deleting it.
        hub.snippets[1].trigger = ""; hub.snippets[0].expansion = " "
        hub.flushPendingSave()
        XCTAssertEqual(store.load().snippets, saved.snippets)
        // A valid edit replaces; deleting deletes; a later refused edit keeps the new value.
        hub.words[0].text = "kept"; hub.words.remove(at: 1)
        hub.snippets[1].trigger = "sign out"; hub.snippets[0].expansion = "2 Main St"
        hub.replacements[0].replacement = "K8s"
        hub.words.append(.init(text: "fresh"))
        hub.flushPendingSave()
        disk = store.load()
        XCTAssertEqual(disk.dictionary, ["kept", "fresh"])
        XCTAssertEqual(disk.snippets, ["my address": "2 Main St", "sign out": "Thanks"])
        XCTAssertEqual(disk.replacements, [.init(source: "k8s", replacement: "K8s")])
        hub.words[0].text = long
        hub.flushPendingSave()
        XCTAssertEqual(store.load().dictionary, ["kept", "fresh"])
    }

    func testEditingOnlyTheExpansionOfASavedSnippetKeepsItsTrigger() throws {
        var saved = Settings(); saved.snippets = ["my address": "A", "My Address!": "B"]
        try load(saved)
        let a = try XCTUnwrap(hub.snippets.firstIndex { $0.trigger == "my address" })
        hub.snippets[a].expansion = "A2"
        hub.flushPendingSave()
        XCTAssertEqual(store.load().snippets, ["my address": "A2", "My Address!": "B"])
        XCTAssertNil(hub.vocabularyDraft.problems[hub.snippets[a].id])
        hub.snippets[a].expansion = "A"
        hub.flushPendingSave()
        XCTAssertEqual(store.load().snippets, saved.snippets)
    }

    func testRefusedDraftsSurviveARefresh() throws {
        var saved = Settings(); saved.dictionary = ["keep"]; saved.snippets = ["sign off": "Thanks"]
        try load(saved)
        hub.words[0].text = long
        hub.words.append(.init(text: String(repeating: "界", count: 100)))
        hub.snippets.append(.init(trigger: "!!!", expansion: "bang"))
        hub.refresh()
        XCTAssertEqual(hub.words.map(\.text), [long, String(repeating: "界", count: 100)])
        XCTAssertEqual(hub.snippets.map(\.trigger), ["sign off", "!!!"])
        XCTAssertEqual(hub.vocabularyDraft.problems.count, 3)
        XCTAssertEqual(store.load().dictionary, ["keep"])
        hub.words.removeAll()
        hub.flushPendingSave()
        XCTAssertEqual(store.load().dictionary, [])
    }

    func testImportPreviewAndBackupKeepTheSavedValueOfARefusedEdit() throws {
        var saved = Settings(); saved.dictionary = ["keep"]
        try load(saved)
        hub.words[0].text = long
        var incoming = Settings(); incoming.dictionary = ["imported"]
        hub.previewVocabulary(try VocabularyDocument(settings: incoming).encoded())
        XCTAssertEqual(hub.importPreview?.original.words, ["keep"])
        hub.applyVocabulary(.replace)
        let message = try XCTUnwrap(hub.transferMessage)
        let path = try XCTUnwrap(message.components(separatedBy: "Backup saved to ").last)
        XCTAssertEqual(try VocabularyDocument.decode(Data(contentsOf: URL(fileURLWithPath: path))).words, ["keep"])
    }

    func testSavedEntriesWithOuterWhitespaceSurviveAnUnrelatedSave() throws {
        var saved = Settings()
        saved.snippets = [" !!! ": "valuable expansion"]
        saved.dictionary = ["  " + String(repeating: "界", count: 100) + "  "]
        try load(saved)
        hub.settings.historyEnabled = false
        hub.flushPendingSave()
        XCTAssertEqual(store.load().snippets, saved.snippets)
        XCTAssertEqual(store.load().dictionary, saved.dictionary)
        XCTAssertTrue(hub.vocabularyDraft.problems.isEmpty)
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
