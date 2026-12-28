import XCTest
import SwiftUI
import ParlaCore
@testable import Parla

private final class CredentialHTTP: HTTPPosting {
    var requests: [URLRequest] = []
    func post(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        return (Data(#"{"choices":[{"message":{"content":"polished"}}]}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

final class HubCredentialTests: XCTestCase {
    private var root: URL!
    private var backend: FakeCredentialBackend!
    private var credentials: CredentialStore!
    private var store: SettingsStore!
    private var hub: HubModel!
    private var failWrite = false
    private var http: CredentialHTTP!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("parla-wave3a-hub-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try recordWave4BFixture(root, "created")
        backend = FakeCredentialBackend(); credentials = CredentialStore(backend: backend)
        store = SettingsStore(url: root.appendingPathComponent("settings.json"), credentials: credentials, atomicWrite: { [unowned self] data, url in
            if self.failWrite { throw CocoaError(.fileWriteOutOfSpace) }; try data.write(to: url, options: .atomic)
        })
        try store.save(Settings())
        http = CredentialHTTP()
        hub = HubModel(store: store, history: HistoryStore(url: root.appendingPathComponent("history.json")),
                       clipboard: { _ in XCTFail("No clipboard") }, recordings: RecordingStore(directory: root.appendingPathComponent("recordings")), retryHTTP: self.http)
        hub.credentialEnvironment = { [:] }; hub.retryEnvironment = { [:] }; hub.refresh()
    }
    override func tearDownWithError() throws {
        hub.flushPendingSave(); hub = nil
        try FileManager.default.removeItem(at: root)
        try recordWave4BFixture(root, "removed")
    }
    @MainActor func testSetupOffersLocalCleanupOnlyWithConsentAndAvailability() throws {
        let before = hub.settings
        var reason: LocalCleanupReason? = .ineligible
        hub.localCleanupRuntime = LocalCleanupRuntime(availability: { _ in reason })
        hub.recheckLocalCleanup()
        XCTAssertEqual(hub.setupCleanup, .unavailable)
        hub.finishCleanupStep(useAppleIntelligence: true)
        XCTAssertEqual(hub.settings, before)

        reason = nil
        hub.recheckLocalCleanup()
        XCTAssertEqual(hub.setupCleanup, .offer)
        hub.finishCleanupStep(useAppleIntelligence: false)
        XCTAssertEqual(hub.settings, before)
        XCTAssertNil(hub.tryoutCleanup())
        reason = .disabled // availability changed before the click
        hub.finishCleanupStep(useAppleIntelligence: true)
        XCTAssertEqual(hub.settings, before)

        reason = nil
        hub.recheckLocalCleanup()
        hub.finishCleanupStep(useAppleIntelligence: true)
        var expected = before
        expected.cleanup.provider = "apple-intelligence"
        XCTAssertEqual(store.load(), expected)
        XCTAssertEqual(hub.setupCleanup, .configured)
        hub.finishCleanupStep(useAppleIntelligence: false)
        XCTAssertEqual(hub.settings, expected)
        reason = .notReady
        hub.recheckLocalCleanup()
        XCTAssertEqual(hub.setupCleanup, .configured)
    }

    func testSetupKeepsConfiguredCleanupAndPracticeSkipsOnlineProviders() {
        backend.values[.anthropic] = "stored"
        hub.refreshCredentialStatus()
        hub.localCleanupRuntime = LocalCleanupRuntime(availability: { _ in nil })
        hub.recheckLocalCleanup()
        let before = hub.settings
        XCTAssertEqual(hub.setupCleanup, .configured)
        hub.finishCleanupStep(useAppleIntelligence: true)
        XCTAssertEqual(hub.settings, before)
        XCTAssertNil(hub.tryoutCleanup())
        backend.readState = .denied
        hub.refreshCredentialStatus()
        XCTAssertEqual(hub.setupCleanup, .configured)
        XCTAssertTrue(hub.finishCleanupStep(useAppleIntelligence: true))
        XCTAssertEqual(hub.settings, before)
        backend.statusState = .error
        hub.refreshCredentialStatus()
        XCTAssertEqual(hub.setupCleanup, .configured)
        XCTAssertEqual(store.load(), before)
        hub.settings.outputMode = .raw
        XCTAssertEqual(hub.setupCleanup, .customOutput)
        XCTAssertNil(hub.tryoutCleanup())
    }

    func testCleanupChoiceLeavesDownloadAloneButAnEngineChangeStillSchedulesSetup() {
        hub.downloadProgress = 0.42
        hub.downloadingModel = ModelCatalog.default
        let epoch = hub.modelSelectionEpoch
        var setups = 0
        hub.onSaved = { [unowned self] in
            setups += 1
            self.hub.downloadError = "Speech model unavailable — check General"
        }
        hub.localCleanupRuntime = LocalCleanupRuntime(availability: { _ in nil })
        hub.recheckLocalCleanup()
        XCTAssertTrue(hub.finishCleanupStep(useAppleIntelligence: true))
        XCTAssertTrue(store.load().usesAppleIntelligence)
        XCTAssertEqual(setups, 0)
        XCTAssertEqual(hub.modelSelectionEpoch, epoch)
        XCTAssertEqual(hub.downloadProgress, 0.42)
        XCTAssertEqual(hub.downloadingModel?.id, ModelCatalog.default.id)
        XCTAssertNil(hub.downloadError)

        hub.settings.recognitionEngine = .appleSpeech
        hub.flushPendingSave()
        XCTAssertEqual(store.load().recognitionEngine, .appleSpeech)
        XCTAssertEqual(setups, 1)
    }

    func testFailedSetupSaveRestoresTheOfferAndCanBeRetried() {
        hub.localCleanupRuntime = LocalCleanupRuntime(availability: { _ in nil })
        hub.recheckLocalCleanup()
        let before = hub.settings
        failWrite = true
        XCTAssertFalse(hub.finishCleanupStep(useAppleIntelligence: true))
        XCTAssertEqual(hub.setupCleanupError, "Couldn't save that. Try again.")
        XCTAssertEqual(hub.setupCleanup, .offer)
        XCTAssertFalse(hub.hasPendingSettingsSave)
        XCTAssertEqual(hub.settings, before)
        XCTAssertEqual(store.load(), before)
        failWrite = false
        XCTAssertTrue(hub.finishCleanupStep(useAppleIntelligence: true))
        XCTAssertNil(hub.setupCleanupError)
        XCTAssertTrue(store.load().usesAppleIntelligence)
    }

    @MainActor func testPracticeReplaysLastStepAndOnlyShowsChangesTwice() async throws {
        XCTAssertEqual(OnboardingView.initialStep(replay: false), 0)
        XCTAssertEqual(OnboardingView.initialStep(replay: true), 3)
        let raw = "Please um send the proposal before the meeting tomorrow."
        let written = "Please send the proposal before the meeting tomorrow."
        hub.localCleanupRuntime = LocalCleanupRuntime(availability: { _ in nil }, language: { _ in ["en": 1] },
            generate: { _, attempted in try attempted(); return written })
        hub.settings.cleanup.provider = "apple-intelligence"
        let pipeline = try XCTUnwrap(hub.tryoutCleanup())
        let output = await pipeline.clean(transcript: raw)
        XCTAssertNil(output.failure)
        var texts: [String] = []
        let done = TryoutCompletion { raw, cleaned in texts = [raw, cleaned].compactMap { $0 } }
        done(raw, cleaned: output.text)
        XCTAssertEqual(texts, [raw, written])
        done(written, cleaned: written)
        XCTAssertEqual(texts, [written])
        done(raw)
        XCTAssertEqual(texts, [raw])
        XCTAssertTrue(hub.history.entries.isEmpty)
    }

    func testRefreshNeverHydratesAndBlankSaveDoesNotMutate() {
        backend.values[.anthropic] = "stored-secret"
        hub.refresh(); XCTAssertEqual(hub.credentialDraft, ""); XCTAssertTrue(hub.credentialStatus.contains("stored"))
        let reads = backend.reads; hub.saveCredential(); hub.flushPendingSave()
        XCTAssertEqual(backend.reads, reads); XCTAssertEqual(backend.updates, 0); XCTAssertEqual(backend.deletes, 0)
        XCTAssertFalse(hub.credentialStatus.contains("stored-secret")); XCTAssertNil(hub.settings.anthropicApiKey)
    }
    func testRenderingOnlyUsesPublishedStatusAndDraft() {
        backend.values[.anthropic] = "not-for-render"
        hub.refreshCredentialStatus(); let reads = backend.reads; let statuses = backend.statuses
        for _ in 0..<5 { _ = CleanupPage(model: hub).body }
        XCTAssertEqual(backend.reads, reads); XCTAssertEqual(backend.statuses, statuses)
    }
    func testScopeChangesClearDraftAndNeverMoveOrDeleteOldKey() throws {
        backend.values[.anthropic] = "anthropic"
        hub.credentialDraft = "discard-draft"
        hub.credentialMessage = "old scope action failure"
        hub.settings.cleanup.provider = "openai-compatible"
        XCTAssertEqual(hub.credentialDraft, ""); XCTAssertNil(hub.credentialMessage)
        hub.settings.cleanup.baseURL = "https://a.test/v1"
        hub.credentialDraft = "a-key"; hub.saveCredential(); hub.flushPendingSave()
        let a = try CredentialScope.compatible("https://a.test/v1")
        XCTAssertEqual(backend.values[a], "a-key")
        hub.credentialDraft = "do-not-carry"; hub.settings.cleanup.baseURL = "https://a.test/v2"
        XCTAssertEqual(hub.credentialDraft, ""); XCTAssertTrue(hub.credentialStatus.contains("No key saved"))
        hub.saveCredential(); hub.flushPendingSave()
        XCTAssertNil(backend.values[try .compatible("https://a.test/v2")])
        XCTAssertEqual(backend.values[a], "a-key"); XCTAssertEqual(backend.values[.anthropic], "anthropic")
        XCTAssertEqual(backend.deletes, 0)
        let actual = try String(contentsOf: store.url, encoding: .utf8)
        XCTAssertFalse(actual.contains("a-key")); XCTAssertFalse(actual.contains("anthropicApiKey"))
    }
    func testCloudKeySaveAndRemoveUseTheVisibleBaseURL() throws {
        let original = hub.settings.cloudTranscription.baseURL
        let old = try CredentialScope.compatible(original)
        let url = "https://new.test/v1", scope = try CredentialScope.compatible(url)
        backend.values[old] = "old-key"
        hub.cloudBaseURLDraft = url
        hub.cloudKeyDraft = "new-key"
        XCTAssertNotEqual(hub.settings.cloudTranscription.baseURL, url)
        hub.changeCloudKey(remove: false)
        XCTAssertEqual(store.load().cloudTranscription.baseURL, url)
        XCTAssertEqual(backend.values[scope], "new-key")
        XCTAssertEqual(backend.values[old], "old-key")

        hub.settings.cloudTranscription.baseURL = original
        hub.cloudBaseURLDraft = url
        hub.changeCloudKey(remove: true)
        XCTAssertNil(backend.values[scope])
        XCTAssertEqual(backend.values[old], "old-key")
    }

    @MainActor func testClosingTheRetainedHubCommitsTheCloudBaseURL() {
        let url = "https://new.test/v1"
        hub.cloudBaseURLDraft = url
        HubWindowController(model: hub).windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertNil(hub.cloudBaseURLDraft)
        XCTAssertEqual(store.load().cloudTranscription.baseURL, url)
    }

    func testExplicitReplaceAndRemoveRemainIndependentOfEnvironmentOverride() {
        backend.values[.anthropic] = "old"
        hub.credentialEnvironment = { ["ANTHROPIC_API_KEY": "env-secret"] }; hub.refreshCredentialStatus()
        XCTAssertTrue(hub.credentialStatus.contains("environment variable")); XCTAssertTrue(hub.credentialStatus.contains("overrides"))
        hub.credentialDraft = "replacement"; hub.saveCredential(); hub.flushPendingSave()
        XCTAssertEqual(backend.values[.anthropic], "replacement"); XCTAssertEqual(hub.credentialDraft, "")
        hub.removeCredential(); hub.flushPendingSave()
        XCTAssertNil(backend.values[.anthropic]); XCTAssertTrue(hub.credentialStatus.contains("environment variable")); XCTAssertTrue(hub.credentialStatus.contains("overrides"))
        XCTAssertFalse(hub.credentialStatus.contains("env-secret"))
    }
    func testDeniedCanceledUpdateDeleteAreVisibleAndDraftIsRetainedForRetry() {
        backend.values[.anthropic] = "old"; backend.statusState = .denied
        hub.refreshCredentialStatus(); XCTAssertTrue(hub.credentialIssue?.contains("denied") == true)
        backend.updateResult = .canceled; hub.credentialDraft = "new"
        hub.saveCredential(); XCTAssertTrue(hub.credentialMessage?.contains("canceled") == true)
        XCTAssertEqual(hub.credentialDraft, "new"); XCTAssertEqual(backend.values[.anthropic], "old")
        backend.updateResult = nil; hub.saveCredential(); hub.flushPendingSave()
        XCTAssertEqual(backend.values[.anthropic], "new")
        backend.deleteResult = .denied; hub.removeCredential()
        XCTAssertTrue(hub.credentialMessage?.contains("denied") == true); XCTAssertEqual(backend.values[.anthropic], "new")
    }
    func testFailedLegacyMigrationSurvivesActualHubDebounceAndFlushThenExplicitReplace() throws {
        let original = Data(#"{ "anthropicApiKey":"legacy-only", "dictionary":["old"] }"#.utf8)
        try original.write(to: store.url); backend.readState = .denied
        hub.refresh(); XCTAssertNotNil(hub.credentialMessage); XCTAssertEqual(hub.credentialDraft, "")
        hub.words.append(.init(text: "new")); hub.settings.whisperModelPath = "downloaded-model"
        hub.flushPendingSave()
        XCTAssertNotNil(hub.saveError); XCTAssertEqual(try Data(contentsOf: store.url), original)
        backend.readState = nil; backend.statusState = nil
        hub.credentialDraft = "chosen"; hub.saveCredential(); hub.flushPendingSave()
        XCTAssertEqual(backend.values[.anthropic], "chosen")
        XCTAssertNil(hub.credentialMessage); XCTAssertNil(hub.saveError)
        XCTAssertFalse(try String(contentsOf: store.url, encoding: .utf8).contains("anthropicApiKey"))
        XCTAssertEqual(store.load().whisperModelPath, "downloaded-model")
        XCTAssertEqual(store.load().dictionary, ["old", "new"])
    }
    func testConflictIsActionableAndExplicitRemoveDoesNotRemigrateLegacy() throws {
        let original = Data(#"{"anthropicApiKey":"legacy"}"#.utf8)
        try original.write(to: store.url); backend.values[.anthropic] = "existing"
        hub.refresh(); XCTAssertTrue(hub.credentialMessage?.contains("different key") == true)
        hub.removeCredential(); hub.flushPendingSave()
        XCTAssertNil(backend.values[.anthropic]); XCTAssertNil(store.load().anthropicApiKey)
        hub.refresh(); XCTAssertNil(backend.values[.anthropic]); XCTAssertNil(hub.credentialMessage)
    }
    func testLoadAndSaveErrorsGateCredentialMutation() throws {
        try Data("invalid".utf8).write(to: store.url); hub.refresh()
        hub.credentialDraft = "must-not-write"; hub.saveCredential(); hub.removeCredential()
        XCTAssertEqual(backend.adds, 0); XCTAssertEqual(backend.deletes, 0); XCTAssertNotNil(hub.credentialMessage)
        try Data("{}".utf8).write(to: store.url); hub.refresh()
        failWrite = true; hub.settings.cleanupModel = "edited"; hub.flushPendingSave()
        XCTAssertNotNil(hub.saveError)
        hub.credentialDraft = "blocked-by-save"; hub.saveCredential()
        XCTAssertEqual(backend.adds, 0); XCTAssertTrue(hub.credentialMessage?.contains("settings error") == true)
    }
    func testCredentialDiskFailurePreservesLegacyBytesAndRetriesWithoutLosingSource() throws {
        let original = Data(#"{"anthropicApiKey":"legacy"}"#.utf8)
        try original.write(to: store.url); backend.values[.anthropic] = "conflicting"
        hub.refresh(); failWrite = true
        hub.credentialDraft = "replacement"; hub.saveCredential()
        XCTAssertEqual(backend.values[.anthropic], "replacement"); XCTAssertEqual(try Data(contentsOf: store.url), original)
        XCTAssertNotNil(hub.credentialMessage); XCTAssertEqual(hub.credentialDraft, "replacement")
        failWrite = false; hub.saveCredential(); hub.flushPendingSave()
        XCTAssertNil(hub.credentialMessage); XCTAssertNil(store.load().anthropicApiKey)
    }
    @MainActor func testDefaultRetryFactoryUsesPreparedCredentialDespiteLaterEndpointAndKeyChanges() async throws {
        hub.settings.cleanup.provider = "openai-compatible"; hub.settings.cleanup.baseURL = "https://old.test/v1"
        hub.settings.cleanup.model = "chosen"; hub.credentialDraft = "prepared-key"; hub.saveCredential(); hub.flushPendingSave()
        let entry = HistoryEntry(raw: "source"); hub.history.append(entry)
        hub.prepareHistoryRetry(entry.id)
        let reads = backend.reads
        backend.values[try .compatible("https://old.test/v1")] = "changed-key"; backend.readState = .denied
        hub.settings.cleanup.baseURL = "https://new.test/v1"; hub.flushPendingSave()
        await hub.startHistoryRetry(entry.id)
        XCTAssertEqual(backend.reads, reads)
        XCTAssertEqual(http.requests.first?.url?.absoluteString, "https://old.test/v1/chat/completions")
        XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer prepared-key")
        XCTAssertEqual(hub.historyRetries[entry.id]?.proposed, "polished")
        let provenance = try XCTUnwrap(hub.historyRetries[entry.id]?.provenance)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(provenance), as: UTF8.self).contains("prepared-key"))
    }
    func testRefreshRetryMigrationRemovesBothFieldsWithoutHydration() throws {
        let original = Data(#"{"anthropicApiKey":"anthropic","cleanup":{"provider":"openai-compatible","baseURL":"http://localhost:80/v1/","apiKey":"compatible"}}"#.utf8)
        try original.write(to: store.url); backend.readState = .canceled; hub.refresh()
        XCTAssertNotNil(hub.credentialMessage)
        backend.readState = nil; hub.retryCredentialMigration()
        XCTAssertNil(hub.credentialMessage); XCTAssertEqual(hub.credentialDraft, "")
        XCTAssertNil(hub.settings.anthropicApiKey); XCTAssertNil(hub.settings.cleanup.apiKey)
        XCTAssertEqual(backend.values[try .compatible("http://localhost/v1")], "compatible")
        XCTAssertFalse(try String(contentsOf: store.url, encoding: .utf8).contains("apiKey"))
    }
    /// Keys page (and Witty key sync) path: a plaintext key left in settings.json for the same
    /// server is dropped with the change, so it can't block cleanup or be re-migrated later.
    private func plaintextOpenAISettings() throws -> CredentialScope {
        let original = Data(#"{"cleanup":{"provider":"openai-compatible","baseURL":"https://api.openai.com/v1","apiKey":"old-plain"}}"#.utf8)
        try original.write(to: store.url); backend.readState = .canceled; hub.refresh(); backend.readState = nil
        XCTAssertTrue(try String(contentsOf: store.url, encoding: .utf8).contains("old-plain")) // migration didn't happen
        return LinkProvider.openai.scope
    }
    func testKeysPageSaveReplacesPlaintextCopy() throws {
        let scope = try plaintextOpenAISettings()
        XCTAssertNil(try hub.changeCredential(scope: scope, replacement: "new-key"))
        XCTAssertEqual(backend.values[scope], "new-key")
        XCTAssertNil(hub.settings.cleanup.apiKey)
        XCTAssertFalse(try String(contentsOf: store.url, encoding: .utf8).contains("apiKey"))
        XCTAssertNil(store.migrateCredentials()); XCTAssertNil(hub.credentialIssue)
        XCTAssertEqual(backend.values[scope], "new-key")
    }
    func testKeysPageRemoveLeavesNothingToRemigrate() throws {
        let scope = try plaintextOpenAISettings()
        backend.values[scope] = "stored"
        XCTAssertNil(try hub.changeCredential(scope: scope, replacement: nil))
        XCTAssertNil(backend.values[scope]); XCTAssertNil(hub.settings.cleanup.apiKey)
        XCTAssertFalse(try String(contentsOf: store.url, encoding: .utf8).contains("apiKey"))
        XCTAssertNil(store.migrateCredentials()); XCTAssertNil(backend.values[scope])
    }
    func testPastedKeyIsTrimmedOnEverySavePath() throws {
        let scope = LinkProvider.openai.scope
        XCTAssertNil(try hub.changeCredential(scope: scope, replacement: "  sk-hub \n"))
        XCTAssertEqual(backend.values[scope], "sk-hub")
        try store.saveCredential(scope: .anthropic, replacement: "sk-store\t ") // key sync without a Hub
        XCTAssertEqual(backend.values[.anthropic], "sk-store")
        let before = backend.values
        XCTAssertNil(try hub.changeCredential(scope: scope, replacement: " \n"))
        XCTAssertEqual(backend.values, before, "whitespace alone changes nothing")
    }
}
