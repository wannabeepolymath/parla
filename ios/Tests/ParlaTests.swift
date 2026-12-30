import XCTest
import AVFoundation
import UIKit
import SwiftUI
import ParlaCore
#if !SOURCE_CHECK
@testable import Parla
#endif

final class DeliveryTests: XCTestCase {
    func completed() -> DictationSession {
        var session = DictationSession(); session.destination = .keyboard
        session.keyboardInstance = UUID(); session.documentID = UUID(); session.phase = .completed; session.result = "Ready to send."
        return session
    }
    func testExplicitConsentAndIdentityAreBothRequired() throws {
        let session = completed(); let instance = try XCTUnwrap(session.keyboardInstance); let document = try XCTUnwrap(session.documentID)
        func allowed(request: UUID? = nil, owner: UUID? = nil, field: UUID? = nil, sensitive: Bool = false, reviewed: Bool = true, now: Date = Date()) -> Bool {
            DeliveryGuard.canConsume(session, request: request ?? session.id, instance: owner ?? instance, document: field ?? document, sensitive: sensitive, explicitlyReviewed: reviewed, now: now)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(request: UUID()))
        XCTAssertFalse(allowed(owner: UUID()), "A relaunched extension must not inherit insertion consent")
        XCTAssertFalse(allowed(field: UUID()), "A later document must not receive an earlier result")
        XCTAssertFalse(allowed(sensitive: true)); XCTAssertFalse(allowed(reviewed: false))
        XCTAssertFalse(allowed(now: session.expires))
    }
    func testCancelledAndSpentCapabilitiesCannotBeConsumed() throws {
        var session = completed(); let document = try XCTUnwrap(session.documentID); let instance = try XCTUnwrap(session.keyboardInstance)
        for phase in [SessionPhase.cancelled, .consumed, .processing, .failed] {
            session.phase = phase
            XCTAssertFalse(DeliveryGuard.canConsume(session, request: session.id, instance: instance, document: document, sensitive: false, explicitlyReviewed: true, now: Date()))
        }
    }
}
final class SessionStorageTests: XCTestCase {
    private var directory: URL!
    private var store: SessionStore!
    override func setUpWithError() throws {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("parla-unit-tests", isDirectory: true)
        directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = SessionStore(file: ProtectedFile(url: directory.appendingPathComponent("session.json"), initial: { SessionEnvelope() }))
    }
    override func tearDownWithError() throws { if let directory { try FileManager.default.removeItem(at: directory) } }
    func testCancelDefeatsLateCompletionAndDuplicateCommands() throws {
        let request = try store.request(destination: .keyboard, document: UUID(), instance: UUID())
        try store.command(.cancel, id: request.id, generation: request.generation)
        try store.command(.stop, id: request.id, generation: request.generation)
        XCTAssertFalse(try store.update(id: request.id, generation: request.generation) { $0.phase = .completed; $0.result = "late" })
        XCTAssertEqual(try store.read()?.phase, .cancelled); XCTAssertNil(try store.read()?.result)
    }
    func testNewAttemptHasDistinctIdentityAndRejectsOldGeneration() throws {
        let first = try store.request(destination: .app)
        XCTAssertThrowsError(try store.request(destination: .app))
        try store.command(.cancel, id: first.id, generation: first.generation)
        let next = try store.request(destination: .app)
        XCTAssertNotEqual(first.id, next.id); XCTAssertNotEqual(first.generation, next.generation)
        XCTAssertFalse(try store.update(id: first.id, generation: first.generation) { $0.result = "wrong" })
        XCTAssertFalse(try store.update(id: next.id, generation: first.generation) { $0.result = "wrong generation" })
        XCTAssertNil(try store.read()?.result)
    }
    func testOwnedTransitionSurvivesReplacementWithoutCancellingTheNewRequest() throws {
        let otherProcess = SessionStore(file: ProtectedFile(url: directory.appendingPathComponent("session.json"), initial: { SessionEnvelope() }))
        for phase in [SessionPhase.recording, .processing] {
            let first = try store.request(destination: .keyboard)
            let owned = try XCTUnwrap(store.updateSnapshot(id: first.id, generation: first.generation) { $0.phase = phase })
            // Another process replaces shared state before the coordinator adopts its returned snapshot.
            try otherProcess.command(.cancel, id: first.id, generation: first.generation)
            let replacement = try otherProcess.request(destination: .keyboard)
            XCTAssertEqual(try store.read()?.id, replacement.id)
            XCTAssertEqual(owned.id, first.id); XCTAssertEqual(owned.generation, first.generation)
            XCTAssertEqual(owned.phase, phase)
            // Teardown must address the owned operation, never the later shared request.
            try store.command(.cancel, id: owned.id, generation: owned.generation)
            XCTAssertEqual(try otherProcess.read()?.id, replacement.id)
            XCTAssertEqual(try otherProcess.read()?.phase, .requested)
            XCTAssertNil(try store.updateSnapshot(id: first.id, generation: first.generation) { $0.phase = .recording })
            try otherProcess.command(.cancel, id: replacement.id, generation: replacement.generation)
        }
    }
    func testOneTimeClaimPersistsBeforeInsertionEvenAcrossIndependentStoreInstances() throws {
        let instance = UUID(); let document = UUID()
        let request = try store.request(destination: .keyboard, document: document, instance: instance)
        try store.update(id: request.id, generation: request.generation) { $0.phase = .completed; $0.result = "Only once" }
        let independent = SessionStore(file: ProtectedFile(url: directory.appendingPathComponent("session.json"), initial: { SessionEnvelope() }))
        XCTAssertEqual(try independent.consume(request: request.id, instance: instance, document: document, sensitive: false, reviewed: true), "Only once")
        XCTAssertNil(try store.consume(request: request.id, instance: instance, document: document, sensitive: false, reviewed: true))
        XCTAssertEqual(try store.read()?.phase, .consumed); XCTAssertNotNil(try store.read()?.acknowledgedAt)
    }
    func testExpiryRemovesTransientTextAndPreventsResurrection() throws {
        let request = try store.request(destination: .app)
        try store.update(id: request.id, generation: request.generation) { $0.phase = .completed; $0.result = "temporary"; $0.expires = Date().addingTimeInterval(-1) }
        XCTAssertNil(try store.read()?.result)
        XCTAssertFalse(try store.update(id: request.id, generation: request.generation) { $0.result = "resurrected" })
    }
    func testCorruptStorageIsNotSilentlyOverwritten() throws {
        _ = try store.request(destination: .app)
        let url = directory.appendingPathComponent("session.json"); let corrupt = Data("not-json".utf8)
        try corrupt.write(to: url)
        XCTAssertThrowsError(try store.read()); XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }
}
final class RetentionTests: XCTestCase {
    func testRetentionBoundaryAndNeverPolicy() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertTrue(RetentionPolicy.keep.retains(.distantPast, now: now))
        XCTAssertFalse(RetentionPolicy.never.retains(now, now: now))
        XCTAssertFalse(RetentionPolicy.day.retains(now.addingTimeInterval(-86_400), now: now))
        XCTAssertTrue(RetentionPolicy.day.retains(now.addingTimeInterval(-86_399), now: now))
    }
    @MainActor func testPolicyChangeDeletesBothTextAndAudioAndPreservesNotes() throws {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("parla-retention-tests/\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root); try store.prepareDirectories()
        let name = UUID().uuidString + ".wav"; let audio = try XCTUnwrap(store.audioURL(name)); try Data([1,2,3]).write(to: audio)
        let old = Transcript(date: Date().addingTimeInterval(-90_000), raw: "old", audioName: name)
        try store.mutate { $0.transcripts = [old]; $0.notes = [Note(text: "Keep this note")] }
        var preferences = store.library.preferences; preferences.retention = .day; try store.savePreferences(preferences)
        XCTAssertTrue(store.library.transcripts.isEmpty); XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(store.library.notes.first?.text, "Keep this note")
        preferences.retention = .never; try store.savePreferences(preferences)
        try store.mutate { $0.transcripts.append(Transcript(raw: "never retained")) }
        XCTAssertTrue(store.library.transcripts.isEmpty)
    }
}
/// Injected seams only: no model, network, microphone or Keychain.
private struct StubCleanup: CleanupProviding {
    let reply: (String) throws -> String
    func clean(transcript: String, context: CleanupContext) async throws -> String { try reply(transcript) }
}
final class DesktopCoreGlueTests: XCTestCase {
    private func settings(_ body: (inout Settings) -> Void = { _ in }) -> Settings { var s = Settings(); body(&s); return s }
    private func pipeline(_ s: Settings, reply: @escaping (String) throws -> String) -> Pipeline {
        Pipeline(outputSettings: s, bundleID: nil, failureLogging: .contentFree) { _ in StubCleanup(reply: reply) }
    }
    private let speech = (0..<16_000).map { Float(sin(Double($0) * 0.05)) * 0.2 }

    @MainActor func testMultilingualModelLabelsIdentifyEachDownload() throws {
        for (id, name) in [("base", "Base"), ("small-q5_1", "Small"), ("large-v3-turbo-q5_0", "Large v3 Turbo")] {
            let model = try XCTUnwrap(ModelCatalog.all.first { $0.id == id })
            XCTAssertEqual(ConsumerCopy.modelName(model), "\(name) (Multilingual)")
        }
        let english = try XCTUnwrap(ModelCatalog.all.first { $0.id == "small.en-q5_1" })
        XCTAssertEqual(ConsumerCopy.modelName(english), "Small (English)")
    }

    @MainActor func testConnectionUsesOnlySampleTextAndHidesProviderErrors() async {
        struct Probe: HTTPPosting {
            let status: Int
            func post(_ request: URLRequest) async throws -> (Data, URLResponse) {
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.absoluteString, "https://fixture.invalid/v1/chat/completions")
                let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
                XCTAssertTrue(body.contains("hello world"))
                XCTAssertFalse(body.contains("private-fixture"))
                let reply = status == 200
                    ? #"{"choices":[{"finish_reason":"stop","message":{"content":"Hello world."}}]}"#
                    : #"{"error":{"message":"private-fixture"}}"#
                return (Data(reply.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
            }
        }
        var s = Settings()
        s.cleanup.provider = "openai-compatible"
        s.cleanup.baseURL = "https://fixture.invalid/v1"
        s.cleanup.model = "test-model"
        s.dictionary = ["private-fixture"]
        s.snippets = ["shortcut": "private-fixture"]
        let store = CredentialStore(backend: NoteProcessorTests.Keys())
        for (status, expected) in [(200, "Connection works"), (401, "rejected the key"), (429, "rate limiting")] {
            let result = await DictationEngine.testConnection(s, credentials: store, http: Probe(status: status))
            XCTAssertTrue(result.contains(expected), result)
            XCTAssertFalse(result.contains("private-fixture"))
        }
    }

    @MainActor func testRomanHinglishRequiresExplicitCleanupAndKeepsRawOnFailure() async throws {
        var s = Settings()
        let starter = try XCTUnwrap(s.availableTransformStarters.first { $0.name == "Roman Hinglish" })
        let preset = starter.makeDraft()
        s.transformPresets = [preset]
        s.selectedPresetID = preset.id
        s.outputMode = .selectedPreset
        s.cleanupEnabled = false
        XCTAssertFalse(s.availableTransformStarters.contains { $0.name == preset.name })
        XCTAssertNotEqual(CleanupView.summary(s), preset.name, "A disabled preset must not look active")
        let input = "कल meeting cancel मत करना"
        let off = await DictationEngine.finish(raw: input, pipeline: pipeline(s) { _ in
            XCTFail("Disabled cleanup must not contact a provider")
            return "unexpected"
        })
        XCTAssertEqual(off.final, input)
        XCTAssertNotNil(off.cleanupFailure)

        s.cleanupEnabled = true
        XCTAssertEqual(CleanupView.summary(s), preset.name)
        let rewritten = "Kal meeting cancel mat karna."
        let on = await DictationEngine.finish(raw: input, pipeline: pipeline(s) { instruction in
            XCTAssertEqual(instruction, starter.instruction)
            return rewritten
        })
        XCTAssertEqual(on.final, rewritten)
        XCTAssertNil(on.cleanupFailure)
        let failed = await DictationEngine.finish(raw: input, pipeline: pipeline(s) { _ in
            throw CleanupError(description: "fixture", userMessage: "provider unavailable")
        })
        XCTAssertEqual(failed.final, input)
        XCTAssertNil(failed.cleaned)
        XCTAssertNotNil(failed.cleanupFailure)
    }

    func testRecognitionProjectsTextAndCleanupOutput() async throws {
        let s = settings { $0.dictionary = ["Parla", "SwiftUI"] }
        let raw = try await DictationEngine.recognize(speech) { { _ in .completed(.init(text: "  hello parla  ")) } }
        XCTAssertEqual(raw, "hello parla")
        let outcome = await DictationEngine.finish(raw: raw, pipeline: pipeline(s) { _ in "Hello, Parla." })
        XCTAssertEqual(outcome, .init(raw: "hello parla", cleaned: "Hello, Parla.", final: "Hello, Parla.", cleanupFailure: nil))
    }
    func testSilenceAndShortAudioNeverAcquireAModel() async {
        var acquired = false
        for samples in [[Float](repeating: 0, count: 32_000), [Float](repeating: 0.3, count: 3_000)] {
            do {
                _ = try await DictationEngine.recognize(samples) { acquired = true; return { _ in .completed(.init(text: "invented")) } }
                XCTFail("The desktop floor must refuse silence and sub-0.4 s audio")
            } catch {}
        }
        XCTAssertFalse(acquired)
    }
    func testTypedResultsKeepEmptyFailureAndCancellationDistinct() async {
        func message(_ outcome: RecognitionNativeOutcome) async -> String? {
            do { _ = try await DictationEngine.recognize(speech) { { _ in outcome } }; return nil }
            catch is CancellationError { return "canceled" }
            catch { return error.localizedDescription }
        }
        let empty = await message(.completed(.init(text: " ")))
        XCTAssertEqual(empty, "No speech was recognized in that recording.")
        let failed = await message(.failed(.nativeDecode))
        XCTAssertEqual(failed, "Speech recognition failed on this recording. Retry from History.")
        let unready = await message(.failed(.clientUnavailable))
        XCTAssertEqual(unready, "The speech model isn't ready. Open Models, then retry from History.")
        let canceled = await message(.canceled)
        XCTAssertEqual(canceled, "canceled")
    }
    func testCleanupFailureKeepsRawTextWithReason() async {
        let outcome = await DictationEngine.finish(raw: "keep me", pipeline: pipeline(settings()) { _ in throw CleanupError(description: "fixture", userMessage: "provider unavailable") })
        XCTAssertEqual(outcome.final, "keep me"); XCTAssertNil(outcome.cleaned); XCTAssertEqual(outcome.cleanupFailure, "provider unavailable")
    }
    func testRawModeSkipsProviderAndLocalRulesApplyWithCleanupOff() async {
        var called = false
        let raw = await DictationEngine.finish(raw: "teh plan", pipeline: pipeline(settings { $0.outputMode = .raw }) { _ in called = true; return "x" })
        XCTAssertEqual(raw.final, "teh plan"); XCTAssertNil(raw.cleaned); XCTAssertFalse(called)
        let local = settings { $0.cleanupEnabled = false; $0.replacements = [LiteralReplacement(source: "teh", replacement: "the")]; $0.snippets = ["sign off": "Best, D."] }
        let replaced = await DictationEngine.finish(raw: "teh plan", pipeline: pipeline(local) { _ in called = true; return "x" })
        XCTAssertEqual(replaced.final, "the plan")
        let locked = await DictationEngine.finish(raw: "Sign off.", pipeline: pipeline(local) { _ in called = true; return "x" })
        XCTAssertEqual(locked.final, "Best, D."); XCTAssertFalse(called)
    }
    func testMissingModelIsReportedBeforeCaptureAndNeverReplaced() throws {
        let missing = settings { $0.recognitionEngine = .whisper; $0.whisperModelPath = ModelCatalog.directory.appendingPathComponent("ggml-\(UUID()).bin").path }
        XCTAssertNotNil(DictationEngine.recognitionIssue(missing))
        XCTAssertNotNil(DictationEngine.recognitionIssue(settings { $0.recognitionEngine = .invalid }))
        // A stale container path follows today's models directory; unknown paths stay as they are.
        let moved = settings { $0.whisperModelPath = "/old/container/Library/Application Support/Parla/models/ggml-small.en-q5_1.bin" }
        XCTAssertEqual(AppSettings.normalized(moved).whisperModelPath, ModelCatalog.path(for: ModelCatalog.all[1]))
        XCTAssertEqual(AppSettings.normalized(missing).whisperModelPath, missing.whisperModelPath)
    }
    func testCloudEngineIsRefusedAndNeverAcquiredOnIOS() {
        let cloud = settings { $0.recognitionEngine = .cloud; $0.cloudTranscription.consentedHost = CloudTranscriptionSettings.host($0.cloudTranscription.baseURL) }
        XCTAssertEqual(RecognitionRequest(settings: cloud).selection.engine, .cloud) // a consented desktop Cloud selection
        XCTAssertNotNil(DictationEngine.recognitionIssue(cloud))
        XCTAssertEqual(RecognitionRequest(settings: cloud).onDevice.selection.engine, .whisper) // what iOS acquires instead
        // Local engines are unchanged.
        XCTAssertNil(DictationEngine.recognitionIssue(settings { $0.recognitionEngine = .appleSpeech; $0.appleSpeechLocale = "en_US" }))
        let whisper = settings { $0.recognitionEngine = .whisper }
        XCTAssertEqual(RecognitionRequest(settings: whisper).onDevice, RecognitionRequest(settings: whisper))
    }
    func testModelVerificationRefusesWrongBytesAndLeavesInstalledFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parla-model-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ModelCatalog.default
        let destination = root.appendingPathComponent(model.filename), cache = VerifiedCache(url: root.appendingPathComponent("verified.json"))
        try Data("installed".utf8).write(to: destination)
        for bytes in [Data("<!doctype html><title>Sign in</title>".utf8), Data(count: 1_024)] {
            let staged = root.appendingPathComponent("staged"); try bytes.write(to: staged)
            XCTAssertThrowsError(try ModelCatalog.install(staged: staged, as: model, at: destination, cache: cache)) { error in
                XCTAssertTrue((error as? ModelFileError)?.description.contains("expected \(model.bytes) bytes") == true)
            }
            XCTAssertEqual(try Data(contentsOf: destination), Data("installed".utf8))
            XCTAssertFalse(cache.isVerified(destination))
        }
    }
    func testRetainedAudioRoundTripsAs16kMonoPCM16() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("parla-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try RecordingStore.writeWAV(speech, to: url)
        let format = try AVAudioFile(forReading: url).fileFormat
        XCTAssertEqual(format.sampleRate, 16_000); XCTAssertEqual(format.channelCount, 1); XCTAssertEqual(format.commonFormat, .pcmFormatInt16)
        let back = try Eval.loadSamples(url: url)
        XCTAssertEqual(back.count, speech.count)
        XCTAssertLessThan(zip(back, speech).map { abs($0 - $1) }.max() ?? 1, 1.0 / 16_000)
    }
    func testResamplerStreamsAnyTapFormatTo16kMono() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let resampler = Resampler()
        var total = 0
        for _ in 0..<10 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)); buffer.frameLength = 4_800
            total += try XCTUnwrap(resampler.convert(buffer)).count
        }
        total += resampler.flush().count
        XCTAssertEqual(Double(total), 16_000, accuracy: 64) // one second of 48 kHz stereo
    }
}

extension SessionStorageTests {
    func testWAVAndHistoryFailuresStillDeliverTheOwnedFinalText() throws {
        for error in [CocoaError(.fileWriteOutOfSpace), CocoaError(.fileWriteNoPermission)] {
            let request = try store.request(destination: .keyboard)
            try store.update(id: request.id, generation: request.generation) { $0.phase = .processing }
            var retained = ""
            let result = try store.complete(request, final: "Keep the final text", failure: nil, note: "Cleanup warning", save: { throw error }, retain: { retained = $0.result ?? "" })
            XCTAssertEqual(retained, "Keep the final text")
            XCTAssertEqual(result?.phase, .completed)
            XCTAssertEqual(try store.read()?.result, retained)
            XCTAssertTrue(result?.error?.contains("Couldn't save to history") == true)
            XCTAssertTrue(result?.error?.contains("Cleanup warning") == true)
        }
    }
    func testExpiredTakeIsSavedAndFailsWithItsExplanation() throws {
        // The background-expiration path: no text yet, the take is still saved, and the shared
        // session ends failed with the note (not cancelled), so the keyboard can explain it.
        let request = try store.request(destination: .keyboard)
        try store.update(id: request.id, generation: request.generation) { $0.phase = .processing }
        var saved = false
        let result = try store.complete(request, final: "", failure: "iOS ended background processing", note: "Recording stopped early. iOS ended background processing", save: { saved = true }, retain: { _ in })
        XCTAssertTrue(saved)
        XCTAssertEqual(result?.phase, .failed); XCTAssertNil(result?.result)
        XCTAssertEqual(try store.read()?.error, "Recording stopped early. iOS ended background processing")
    }
    func testSharedWriteFailureRetainsLocalTextBeforeThrowing() throws {
        let request = try store.request(destination: .app)
        try store.update(id: request.id, generation: request.generation) { $0.phase = .processing }
        let url = directory.appendingPathComponent("session.json")
        var retained = ""
        XCTAssertThrowsError(try store.complete(request, final: "Temporary result", failure: nil, note: nil, save: {}, retain: { current in
            retained = current.result ?? ""
            // Replace the destination with a directory after the locked read, forcing the atomic write to fail.
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }))
        XCTAssertEqual(retained, "Temporary result")
    }
    func testCompletionCannotSaveOrRetainCancelledOrReplacedWork() throws {
        let request = try store.request(destination: .keyboard)
        try store.command(.cancel, id: request.id, generation: request.generation)
        let next = try store.request(destination: .keyboard)
        let result = try store.complete(request, final: "late", failure: nil, note: nil, save: { XCTFail("Must not save") }, retain: { _ in XCTFail("Must not publish locally") })
        XCTAssertNil(result); XCTAssertEqual(try store.read()?.id, next.id)
        try store.update(id: next.id, generation: next.generation) { $0.phase = .processing; $0.command = .cancel }
        XCTAssertThrowsError(try store.complete(next, final: "late", failure: nil, note: nil, save: { XCTFail("Must not save") }, retain: { _ in XCTFail("Must not publish locally") }))
    }
    func testUTF8ResultCapKeepsOversizedTextAppOnlyAndNeverTruncates() throws {
        let request = try store.request(destination: .keyboard, document: UUID(), instance: UUID())
        let atLimit = String(repeating: "é", count: SharedResult.maximumUTF8Bytes / 2)
        try store.update(id: request.id, generation: request.generation) { $0.phase = .completed; $0.result = atLimit }
        XCTAssertEqual(try store.read()?.result, atLimit)
        try store.update(id: request.id, generation: request.generation) { $0.phase = .processing }
        let oversized = atLimit + "é"
        var local = ""
        let result = try store.complete(request, final: oversized, failure: nil, note: nil, save: {}, retain: { _ in local = oversized })
        XCTAssertEqual(local, oversized); XCTAssertNil(result?.result)
        XCTAssertEqual(result?.error, SharedResult.copyFromApp)
        XCTAssertNil(try store.consume(request: request.id, instance: XCTUnwrap(request.keyboardInstance), document: XCTUnwrap(request.documentID), sensitive: false, reviewed: true))
    }
    func testOversizedEnvelopeIsRefusedBeforeJSONDecodingAndPreserved() throws {
        _ = try store.request(destination: .app)
        let url = directory.appendingPathComponent("session.json")
        let bytes = Data(repeating: 120, count: SharedResult.maximumEnvelopeBytes + 1)
        try bytes.write(to: url)
        let bounded = SessionStore(file: ProtectedFile(url: url, maximumBytes: SharedResult.maximumEnvelopeBytes, initial: { SessionEnvelope() }))
        XCTAssertThrowsError(try bounded.read()) { error in XCTAssertTrue(error.localizedDescription.contains("copy from the app")) }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testAppReplacesOversizedEnvelopeSoDictationCanStartAgain() throws {
        let url = directory.appendingPathComponent("session.json")
        try Data(repeating: 120, count: SharedResult.maximumEnvelopeBytes + 1).write(to: url)
        let app = SessionStore(file: ProtectedFile(url: url, maximumBytes: SharedResult.maximumEnvelopeBytes, replacesOversized: true, initial: { SessionEnvelope() }))
        XCTAssertNil(try app.read())
        XCTAssertNoThrow(try app.request(destination: .app))
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, SharedResult.maximumEnvelopeBytes)
    }
    func testWorstCaseJSONEscapingFitsBoundedEnvelope() throws {
        let url = directory.appendingPathComponent("session.json")
        let bounded = SessionStore(file: ProtectedFile(url: url, maximumBytes: SharedResult.maximumEnvelopeBytes, initial: { SessionEnvelope() }))
        let request = try bounded.request(destination: .keyboard)
        let escaped = String(repeating: "\u{01}", count: SharedResult.maximumUTF8Bytes)
        try bounded.update(id: request.id, generation: request.generation) { $0.phase = .completed; $0.result = escaped }
        XCTAssertEqual(try bounded.read()?.result, escaped)
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, SharedResult.maximumEnvelopeBytes)
    }
}

final class EditorAndBackgroundTests: XCTestCase {
    func testCancelAndDismissalClearDraftAndRefuseSaveWithoutAnOpenEditor() throws {
        var draft = NoteEditorDraft()
        draft.text = "stale text"
        XCTAssertThrowsError(try draft.noteToSave()) { error in XCTAssertTrue(error.localizedDescription.contains("Open a note")) }
        for text in ["cancelled edit", "dismissed edit"] {
            let original = Note(text: "original")
            draft.open(original); draft.text = text
            XCTAssertEqual(try draft.noteToSave().id, original.id)
            draft.close()
            XCTAssertFalse(draft.isOpen); XCTAssertNil(draft.id); XCTAssertEqual(draft.text, "")
            XCTAssertThrowsError(try draft.noteToSave())
        }
        let next = Note(text: "next note"); draft.open(next)
        XCTAssertEqual(try draft.noteToSave().text, "next note")
    }
    @MainActor func testProcessingBackgroundTimeEndsOnCompletionAndExpirationExactlyOnce() {
        var expiration: (@MainActor () -> Void)?
        var began = 0, ended = 0, cancelled = 0
        let background = ProcessingBackgroundTime(begin: { handler in
            began += 1; expiration = handler; return UIBackgroundTaskIdentifier(rawValue: began)
        }, finish: { _ in ended += 1 })
        // Stop and Retry both enter this shared lifecycle in process().
        background.start { cancelled += 1 }
        let oldExpiration = expiration
        background.end(); background.end()
        XCTAssertEqual(began, 1); XCTAssertEqual(ended, 1); XCTAssertEqual(cancelled, 0)
        background.start { cancelled += 1; background.end() }
        oldExpiration?(); XCTAssertEqual(cancelled, 0, "A stale expiration must not cancel later processing")
        expiration?()
        XCTAssertEqual(began, 2); XCTAssertEqual(ended, 2); XCTAssertEqual(cancelled, 1)
        background.end(); XCTAssertEqual(ended, 2)
    }
}

final class SpeechReservationTests: XCTestCase {
    func testCapacityRefusalExplainsExplicitReleaseAndNeverReservesOrDownloads() async {
        let assets = AppleSpeechAssets(observe: { _ in .init(reserved: ["en-US"], capacity: 1) }, reserve: { _ in XCTFail("At capacity"); return false }, installation: { _ in XCTFail("At capacity"); return nil }, release: { _ in XCTFail("Never release automatically"); return false })
        do { try await AppleSpeechSetup.prepare("fr-FR", assets: assets) { _ in }; XCTFail("Expected refusal") }
        catch {
            XCTAssertEqual(error as? AppleSpeechRefusal, .capacity)
            XCTAssertTrue((error as? AppleSpeechRefusal)?.message.contains("Release") == true)
        }
    }
    func testFalseReservationIsNotSilentlyTreatedAsPrepared() async {
        let assets = AppleSpeechAssets(observe: { _ in .init(capacity: 2) }, reserve: { _ in false }, installation: { _ in XCTFail("No reservation"); return nil }, release: { _ in XCTFail("Never release automatically"); return false })
        do { try await AppleSpeechSetup.prepare("en-US", assets: assets) { _ in }; XCTFail("Expected refusal") }
        catch { XCTAssertEqual(error as? AppleSpeechRefusal, .reservationUnavailable) }
    }
    func testExistingReservationCanBePreparedAtCapacityAndReleaseWaitsForIdle() async throws {
        let assets = AppleSpeechAssets(observe: { _ in .init(reserved: ["en-US"], capacity: 1) }, reserve: { _ in XCTFail("Already reserved"); return false }, installation: { _ in nil }, release: { _ in XCTFail("Never release automatically"); return false })
        try await AppleSpeechSetup.prepare("en-US", assets: assets) { _ in }
        XCTAssertTrue(AppleSpeechSetup.canRelease(busy: false, preparing: false))
        XCTAssertFalse(AppleSpeechSetup.canRelease(busy: true, preparing: false))
        XCTAssertFalse(AppleSpeechSetup.canRelease(busy: false, preparing: true))
    }
}

/// Synthetic URL loading only; these fixtures never contact a provider or a network.
private final class CleanupURLProtocol: URLProtocol {
    static var reply: (CleanupURLProtocol) -> Void = { _ in }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.reply(self) }
    override func stopLoading() {}
    func respond(_ data: Data, headers: [String: String] = [:]) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let half = data.count / 2
        client?.urlProtocol(self, didLoad: data.prefix(half))
        client?.urlProtocol(self, didLoad: data.suffix(data.count - half))
        client?.urlProtocolDidFinishLoading(self)
    }
}
final class CleanupTransportTests: XCTestCase {
    private func transport() -> CleanupHTTP {
        CleanupHTTP(configuration: { let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CleanupURLProtocol.self]; return config })
    }
    func testStreamingLimitIncludesChunkedResponsesAndDeclaredOversize() async throws {
        for declared in [false, true] {
            CleanupURLProtocol.reply = { fixture in
                fixture.respond(Data(count: CleanupHTTP.maximumResponseBytes + 1), headers: declared ? ["Content-Length": "\(CleanupHTTP.maximumResponseBytes + 1)"] : [:])
            }
            do { _ = try await transport().post(URLRequest(url: URL(string: "https://fixture.invalid/models")!)); XCTFail("Expected bounded refusal") }
            catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
        }
        CleanupURLProtocol.reply = { $0.respond(Data(count: CleanupHTTP.maximumResponseBytes)) }
        let (data, _) = try await transport().post(URLRequest(url: URL(string: "https://fixture.invalid/models")!))
        XCTAssertEqual(data.count, CleanupHTTP.maximumResponseBytes)
    }
    func testOpenAIModelDiscoveryAndCompletionUseBoundedTransport() async throws {
        var methods: [String] = []
        CleanupURLProtocol.reply = { fixture in
            methods.append(fixture.request.httpMethod ?? "GET")
            XCTAssertLessThanOrEqual(fixture.request.timeoutInterval, 15)
            let json = fixture.request.url?.path == "/models" ? #"{"data":[{"id":"chat-fixture"}]}"# : #"{"choices":[{"message":{"content":"Ready."}}]}"#
            fixture.respond(Data(json.utf8))
        }
        let client = OpenAICompatClient(baseURL: "https://fixture.invalid", apiKey: nil, model: nil, http: transport(), usage: { _, _, _ in })
        let result = try await client.clean(transcript: "ready", context: CleanupContext(dictionary: [], snippets: [:], appName: nil))
        XCTAssertEqual(result, "Ready."); XCTAssertEqual(methods, ["GET", "POST"])
    }
    func test307And308RefuseRedirectedGETAndCredentialBearingPOST() async throws {
        for status in [307, 308] {
            for method in ["GET", "POST"] {
                var calls = 0
                CleanupURLProtocol.reply = { fixture in
                    calls += 1
                    let response = HTTPURLResponse(url: fixture.request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://other.invalid/collect"])!
                    var redirect = fixture.request; redirect.url = URL(string: "https://other.invalid/collect")!
                    fixture.client?.urlProtocol(fixture, wasRedirectedTo: redirect, redirectResponse: response)
                }
                var request = URLRequest(url: URL(string: "https://fixture.invalid/cleanup")!); request.httpMethod = method
                request.setValue("fixture-key", forHTTPHeaderField: "x-api-key")
                if method == "POST" { request.httpBody = Data("private transcript".utf8) }
                do { _ = try await transport().post(request); XCTFail("Must refuse redirect") }
                catch { XCTAssertEqual((error as? URLError)?.code, .httpTooManyRedirects) }
                XCTAssertEqual(calls, 1, "The redirected origin must receive no request")
            }
        }
    }
    @MainActor func testStartFailureNamesTheCall() {
        let priority = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.insufficientPriority.rawValue)
        XCTAssertEqual(AudioCapture.startFailure(priority, callActive: false).localizedDescription, AudioCapture.duringCall.localizedDescription)
        XCTAssertEqual(AudioCapture.startFailure(CocoaError(.fileNoSuchFile), callActive: true).localizedDescription, AudioCapture.duringCall.localizedDescription)
        XCTAssertEqual(AudioCapture.startFailure(ParlaError.message("Microphone is unavailable or in use."), callActive: false).localizedDescription,
                       "Microphone is unavailable or in use.")
    }
}
final class NotesHomeTests: XCTestCase {
    private func record(_ title: String, at seconds: TimeInterval, durationMs: Int64 = 0) -> NoteRecord {
        NoteRecord(id: UUID(), created: Int64(seconds * 1_000_000_000), sources: [], status: .ready, route: "onDevice", audioKept: true,
                   title: title, durationMs: durationMs)
    }
    func testListMergesTextNotesAndRecordedNotesNewestFirst() {
        let text = Note(date: Date(timeIntervalSince1970: 2_000), text: "Gift idea for Ma\nsomething small")
        let long = Note(date: Date(timeIntervalSince1970: 500), text: String(repeating: "a", count: 80))
        let items = NotesHome.items(notes: [long, text], records: [record("Kitchen plan with Ravi", at: 3_000, durationMs: 1_620_000), record("Walk", at: 1_000, durationMs: 21_000)])
        XCTAssertEqual(items.map(\.title), ["Kitchen plan with Ravi", "Gift idea for Ma", "Walk", String(repeating: "a", count: 60)])
        XCTAssertEqual(items[1].note, text, "A text note keeps its Note so it opens in NoteEditor")
        XCTAssertNil(items[0].note)
        XCTAssertEqual(items.map(\.length), ["27 min", nil, "21 sec", nil])
        XCTAssertEqual(NotesHome.length(ms: 4_320_000), "1 h 12 min")
    }
    func testPressUnderThresholdIsTapOverIsHold() {
        XCTAssertFalse(RecordPress.isHold(0.349)); XCTAssertTrue(RecordPress.isHold(0.35))
        let t = Date()
        var press = RecordPress()
        XCTAssertEqual(press.down(at: t, blocked: false), .start(.note))
        XCTAssertEqual(press.up(at: t.addingTimeInterval(0.2), inside: true), .record, "A tap hands over to a long note recording (lane 10)")
        XCTAssertEqual(press.phase, .idle)
        XCTAssertEqual(press.down(at: t, blocked: true), .none, "A press while another session is active is refused")
        XCTAssertEqual(press.phase, .idle)
        press.adopt(at: t)
        XCTAssertEqual(press.down(at: t, blocked: true), .none)
        XCTAssertEqual(press.up(at: t, inside: true), .stop, "A note dictation started by the shortcut stops on a tap")
    }
    func testHoldReleaseSavesNoteThroughNoteDestination() {
        let t = Date()
        var press = RecordPress()
        XCTAssertEqual(press.down(at: t, blocked: false), .start(.note))
        XCTAssertFalse(press.holding(at: t.addingTimeInterval(0.3))); XCTAssertTrue(press.holding(at: t.addingTimeInterval(0.4)))
        XCTAssertEqual(press.up(at: t.addingTimeInterval(2), inside: true), .stop)
        XCTAssertEqual(press.phase, .idle)
    }
    func testSlideOffCancelsHold() {
        let t = Date()
        var press = RecordPress()
        _ = press.down(at: t, blocked: false)
        XCTAssertEqual(press.up(at: t.addingTimeInterval(2), inside: false), .cancel)
        XCTAssertEqual(press.phase, .idle)
    }
    func testLinkedPartsShowTogetherUnderTheFirstTitle() {
        let first = record("Distributed systems", at: 1_000, durationMs: 14_400_000)
        let second = NoteRecord(id: UUID(), created: 15_400_000_000_000, sources: [], status: .ready, route: "off", audioKept: true, title: "Consensus", continues: first.id)
        let third = NoteRecord(id: UUID(), created: 29_800_000_000_000, sources: [], status: .ready, route: "off", audioKept: true, continues: second.id)
        let items = NotesHome.items(notes: [Note(date: Date(timeIntervalSince1970: 50_000), text: "Later")], records: [first, third, second])
        XCTAssertEqual(items.map(\.title), ["Later", "Distributed systems", "Distributed systems, part 2", "Distributed systems, part 3"],
                       "Each part follows the one before it, where the first part sorts")
        // Across midnight, with other notes recorded between the parts: the parts stay together under the first part's day.
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let midnight: TimeInterval = 86_400 * 20_000
        let lecture = record("Lecture", at: midnight - 3_600)
        let next = NoteRecord(id: UUID(), created: Int64((midnight + 3 * 3_600) * 1_000_000_000), sources: [], status: .ready, route: "off", audioKept: true, continues: lecture.id)
        let other = record("Call", at: midnight - 1_800)
        let night = NotesHome.items(notes: [Note(date: Date(timeIntervalSince1970: midnight + 3_600), text: "Idea")], records: [next, other, lecture])
        XCTAssertEqual(night.map(\.title), ["Idea", "Call", "Lecture", "Lecture, part 2"])
        XCTAssertEqual(NotesHome.groups(night, calendar: calendar).map { $0.1.map(\.title) }, [["Idea"], ["Call", "Lecture", "Lecture, part 2"]])
    }
    func testTranscribingShownOnlyWhileAWorkerIsOnTheNote() {
        var walk = record("Walk", at: 1); walk.status = .transcribing
        let item = NotesHome.items(notes: [], records: [walk])[0]
        XCTAssertEqual(NotesHome.status(item, active: walk.id), "Transcribing…")
        XCTAssertEqual(NotesHome.status(item, active: nil), "Finishes when you open Parla.", "Processing whose background time ran out")
        XCTAssertEqual(NotesHome.status(item, active: UUID()), "Finishes when you open Parla.")
    }
    func testSearchMatchesTitleAndText() {
        let items = NotesHome.items(notes: [Note(text: "Shopping\nbuy oat milk")], records: [record("Dentist follow-up", at: 1)])
        XCTAssertEqual(NotesHome.filter(items, "oat").map(\.title), ["Shopping"])
        XCTAssertEqual(NotesHome.filter(items, "dentist").map(\.title), ["Dentist follow-up"])
        XCTAssertEqual(NotesHome.filter(items, "").count, 2)
        XCTAssertTrue(NotesHome.filter(items, "zebra").isEmpty)
    }
    func testRecordedNoteBodyIsSearchable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = NoteLibrary(root: root, legacyRecordingRoot: nil)
        let spoken = record("Walk", at: 2), generated = record("Standup", at: 1)
        try library.create(spoken); try library.create(generated)
        try library.writeTranscript(spoken.id, JSONEncoder().encode(NoteTranscript(lines: [.init(id: 1, track: 0, start: 0, end: 900, text: "remember the pharmacy", audio: "a", offset: 0)], gaps: [], approximate: false, speakers: [])))
        try library.writeTranscript(generated.id, JSONEncoder().encode(NoteTranscript(lines: [.init(id: 1, track: 0, start: 0, end: 900, text: "raw words", audio: "a", offset: 0)], gaps: [], approximate: false, speakers: [])))
        try library.writeNotes(generated.id, JSONEncoder().encode(NoteDocument(kind: "meeting", title: "Standup", sections: [.init(id: "tasks", items: [.init(type: "task", text: "Book the venue", owner: nil, due: nil, lines: [1])])],
                                                                              route: "onDevice", model: "m", generatedAt: 0, dropped: 0, incompleteWindows: [])), keepPrevious: false)
        let scan = try NotesHome.scan(root: root)
        let items = NotesHome.items(notes: [], records: scan.records, texts: scan.texts)
        XCTAssertEqual(NotesHome.filter(items, "pharmacy").map(\.title), ["Walk"], "No notes.json: the transcript is searched")
        XCTAssertEqual(NotesHome.filter(items, "venue").map(\.title), ["Standup"], "notes.json items are searched")
        XCTAssertTrue(NotesHome.filter(items, "raw words").isEmpty, "Generated notes replace the transcript for search")
    }
    func testUnreadableRecordingsAreCountedNotHidden() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let broken = root.appendingPathComponent("notes/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: broken.appendingPathComponent("note.json"))
        let scan = try NotesHome.scan(root: root)
        XCTAssertTrue(scan.records.isEmpty)
        XCTAssertEqual(scan.unreadable, 1)
        XCTAssertEqual(NotesHome.unreadableNotice(scan.unreadable), "1 recording couldn't be read")
        XCTAssertEqual(NotesHome.unreadableNotice(3), "3 recordings couldn't be read")
        XCTAssertNil(NotesHome.unreadableNotice(0))
    }
    @MainActor func testLastResultCardShowsOnlyWithAResult() {
        XCTAssertNil(ImageRenderer(content: LastResultCard(text: "")).uiImage, "No result, no card")
        XCTAssertNotNil(ImageRenderer(content: LastResultCard(text: "Pick up the keys")).uiImage)
    }
    func testHistoryStillReachableFromMenu() {
        XCTAssertTrue(RootView.destinations.map(\.0).contains("History"))
        XCTAssertEqual(RootView.screen("History"), .history)
        XCTAssertFalse(RootView.destinations.map(\.0).contains("Scratchpad"))
    }
    func testScratchpadRouteOpensNotes() {
        for route in ["Scratchpad", "Notes", "Home", "unknown"] { XCTAssertEqual(RootView.screen(route), .notes, route) }
    }
}
@MainActor final class NoteRecorderTests: XCTestCase {
    private final class Fake {
        var ms: Int64 = 0; var free: Int64 = 1 << 40; var starts = 0; var stops = 0
        var startError: Error?
        var onStart: (() throws -> Void)?
        var storeUnavailable = false
        var deliver: (@MainActor (NoteRecorder.Input) -> Void)?
        var queued: [NoteRecorder.Input] = []   // reached the tap, not yet main; `stop` delivers it
    }
    private var root: URL!
    private var store: SessionStore!
    private let fake = Fake()
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SessionStore(file: ProtectedFile(url: root.appendingPathComponent("session.json"), initial: { SessionEnvelope() }))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func recorder() -> NoteRecorder {
        let fake = fake, store = store!
        return NoteRecorder(root: root, sessions: {
                                if fake.storeUnavailable { throw ParlaError.unavailable }
                                return store
                            }, source: .init(start: {
                                try fake.onStart?()
                                if let error = fake.startError { throw error }
                                fake.deliver = $0; fake.starts += 1
                            }, stop: {
                                fake.stops += 1; let queued = fake.queued; fake.queued = []; for input in queued { fake.deliver?(input) }
                            }),
                            clock: { fake.ms }, freeSpace: { fake.free })
    }
    private func capture(_ id: UUID) throws -> NoteCapture { try NoteCapture.load(NoteRecorder.folder(root, id)) }
    private func audio(_ id: UUID, _ name: String) -> URL { NoteRecorder.folder(root, id).appendingPathComponent("audio/\(name)") }
    private func record(_ id: UUID) throws -> NoteRecord { try NoteLibrary(root: root, legacyRecordingRoot: nil).load(id) }
    private func speech(_ count: Int) -> [Float] { (0..<count).map { Float(sin(Double($0) / 9)) * 0.2 } }

    func testChunkSealsAtThirtySecondsAndManifestListsIt() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        XCTAssertEqual(try record(id).status, .recording); XCTAssertTrue(try record(id).audioKept, "S2: new notes keep their audio")
        notes.append(speech(NoteRecorder.chunkFrames + 100))
        let manifest = try capture(id)
        XCTAssertEqual(manifest.state, .recording)
        XCTAssertEqual(manifest.chunks, [.init(index: 1, startMs: 0, frames: 480_000)])
        XCTAssertEqual(try Eval.loadSamples(url: audio(id, "00001.wav")).count, 480_000)
        XCTAssertEqual(notes.bufferedFrames, 100)
    }
    func testMemoryNeverHoldsMoreThanOneChunk() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        let piece = speech(1_024)
        for _ in 0..<(NoteRecorder.chunkFrames * 2 / 1_024 + 10) {
            notes.append(piece); XCTAssertLessThanOrEqual(notes.bufferedFrames, NoteRecorder.chunkFrames)
        }
        notes.append(speech(NoteRecorder.chunkFrames * 2))
        XCTAssertLessThan(notes.bufferedFrames, NoteRecorder.chunkFrames)
        XCTAssertEqual(try capture(id).chunks.map(\.index), [1, 2, 3, 4])
        XCTAssertEqual(try capture(id).chunks.map(\.startMs), [0, 30_000, 60_000, 90_000], "Rollover chunks are contiguous")
    }
    func testRedundantControlsAndLateCallNotificationsLeaveTheMicrophoneAlone() async throws {
        let notes = recorder()
        notes.pause(); notes.resume(); notes.interruptionEnded(shouldResume: true)
        XCTAssertEqual(fake.stops, 0); XCTAssertEqual(fake.starts, 0)
        let id = try await notes.start(route: "off")
        notes.resume(); notes.interruptionEnded(shouldResume: true)
        notes.pause(); fake.ms = 1_000; notes.pause()
        notes.interruptionBegan(); notes.interruptionEnded(shouldResume: true); notes.inputChanged()
        XCTAssertEqual(fake.stops, 1); XCTAssertEqual(fake.starts, 1)
        XCTAssertTrue(try capture(id).chunks.isEmpty)
        fake.ms += 2_000; notes.resume(); notes.resume()
        XCTAssertEqual(fake.starts, 2)
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 0, endMs: 0, pausedMs: 3_000)])
        notes.append(speech(1_600)); fake.ms += 100; notes.stop()
        XCTAssertEqual(try record(id).durationMs, 100)
    }
    func testPauseOnTheFirstBufferMovesTheVisibleTimerOriginByThePauseOnly() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        let start = try XCTUnwrap(notes.started)
        notes.append(speech(1_600)); fake.ms = 100; notes.pause()
        let at = try XCTUnwrap(notes.pausedAt)
        XCTAssertEqual(notes.level, 0); XCTAssertEqual(notes.started, start)
        fake.ms += 60_000
        let before = Date(); notes.resume()
        let shifted = try XCTUnwrap(notes.started)
        XCTAssertGreaterThanOrEqual(shifted, start.addingTimeInterval(before.timeIntervalSince(at)))
        XCTAssertLessThanOrEqual(shifted, start.addingTimeInterval(Date().timeIntervalSince(at)))
        XCTAssertNil(notes.pausedAt)
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 100, endMs: 100, pausedMs: 60_000)])
    }
    func testPauseDrainClockStartsAfterTheQueuedTailFillsTheChunk() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames - 1_600))
        fake.queued = [.audio(speech(1_600))]; fake.ms = 30_000
        var notifiedWhilePaused = false
        notes.onSealed = { [weak notes, fake] _ in
            if notes?.pausedAt != nil { notifiedWhilePaused = true } else { fake.ms += 20 }
        }
        notes.pause()
        XCTAssertTrue(notifiedWhilePaused)
        XCTAssertEqual(NoteFiles.sealedFrames(audio(id, "00001.wav")), 480_000)
        fake.ms += 2_000; notes.resume()
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 30_000, endMs: 30_000, pausedMs: 2_000)])
    }
    func testPauseTailRollsIntoPartTwoAndResumesFromItsOwnLastSample() async throws {
        let notes = recorder()
        let first = try await notes.start(route: "off")
        // A measured interruption puts the part half a second from its limit without a four-hour WAV.
        notes.append(speech(8_000)); fake.ms = 500; notes.interruptionBegan()
        fake.ms = NoteRecorder.maximumMs - 500; notes.interruptionEnded(shouldResume: true)
        fake.ms += 500; fake.queued = [.audio(speech(8_000)), .audio(speech(1_600))]
        var lastSealed: UUID?
        notes.onSealed = { lastSealed = $0 }
        notes.pause()
        let second = try XCTUnwrap(notes.current)
        XCTAssertEqual(try record(second).continues, first)
        XCTAssertEqual(try capture(first).chunks.map(\.frames), [8_000, 8_000])
        XCTAssertEqual(try capture(first).endMs, NoteRecorder.maximumMs)
        XCTAssertEqual(lastSealed, second); XCTAssertTrue(notes.paused); XCTAssertNil(notes.notice)
        fake.ms += 5_000; notes.resume()
        notes.append(speech(16_000)); fake.ms += 1_000; notes.pause()
        fake.ms += 3_000; notes.resume()
        notes.append(speech(8_000)); fake.ms += 500; notes.stop()
        XCTAssertEqual(try capture(second).chunks.map(\.startMs), [0, 100, 1_100])
        XCTAssertEqual(try capture(second).gaps, [.init(startMs: 100, endMs: 100, pausedMs: 5_000),
                                                 .init(startMs: 1_100, endMs: 1_100, pausedMs: 3_000)])
        XCTAssertEqual(try record(second).durationMs, 1_600)
    }
    func testPauseTailEndsTheNoteWithoutLeavingAPausedRecorder() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(8_000)); fake.ms = 1_600
        fake.queued = [.unreadable(frames: 17_600)]
        notes.pause(); notes.resume()
        XCTAssertFalse(notes.recording); XCTAssertFalse(notes.paused); XCTAssertNil(notes.pausedAt)
        XCTAssertEqual(notes.notice, NoteRecorder.unreadable); XCTAssertEqual(fake.starts, 1)
        XCTAssertEqual(try capture(id).chunks.map(\.frames), [8_000])
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 500, endMs: 1_600)])
        XCTAssertFalse(try XCTUnwrap(store.read()).active)
    }
    func testResumeRestoresExpiryBeforeEachStartAndRollsBackToTheOriginalDeadline() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        notes.pause()
        let deadline = try XCTUnwrap(store.read()?.expires)
        var attempts: [Date?] = []
        fake.onStart = { [store] in attempts.append(try store?.read()?.expires) }
        fake.startError = AudioCapture.duringCall
        notes.resume()
        XCTAssertTrue(notes.paused); XCTAssertEqual(try store.read()?.expires, deadline)
        fake.startError = nil; notes.resume()
        XCTAssertEqual(attempts, [.distantFuture, .distantFuture]); XCTAssertFalse(notes.paused)
    }
    func testMissingSessionStoreRefusesResumeUntilItReturns() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        notes.pause()
        fake.storeUnavailable = true; notes.resume()
        XCTAssertTrue(notes.paused); XCTAssertEqual(fake.starts, 1)
        XCTAssertEqual(notes.notice, "Couldn't resume. Try again.")
        fake.storeUnavailable = false; notes.resume()
        XCTAssertFalse(notes.paused); XCTAssertEqual(fake.starts, 2); XCTAssertNil(notes.notice)
    }
    // A call already owns a non-expiring session. Only a user pause needs the deadline lifted.
    func testCallRestartWithStoreOffline() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        notes.interruptionBegan(); notes.interruptionEnded(shouldResume: false)
        fake.storeUnavailable = true; notes.resume()
        XCTAssertFalse(notes.paused); XCTAssertEqual(fake.starts, 2)
        fake.storeUnavailable = false
        XCTAssertEqual(try store.read()?.expires, .distantFuture)
    }
    func testManualCallResumeAfterAFailedAutomaticRestartThenUserPause() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.interruptionBegan()
        fake.startError = AudioCapture.duringCall
        fake.ms += 4_000; notes.interruptionEnded(shouldResume: true)
        XCTAssertTrue(notes.paused); XCTAssertNil(notes.pausedAt)
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: nil)])
        fake.startError = nil; notes.resume()
        notes.append(speech(8_000)); fake.ms += 500; notes.pause()
        fake.ms += 2_000; notes.resume(); notes.stop()
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 5_000),
                                             .init(startMs: 5_500, endMs: 5_500, pausedMs: 2_000)])
        XCTAssertEqual(try record(id).durationMs, 5_500)
    }
    func testCallEndCannotPrecedeTheLastDrainedSample() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 990; notes.interruptionBegan()
        fake.ms = 999; notes.resume()
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 1_000)])
    }
    func testPausedStopCommandSavesAndClearsThePauseBeforeANewNote() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_080; notes.pause()
        let session = try XCTUnwrap(try store.read())
        try store.command(.stop, id: session.id, generation: session.generation)
        fake.ms += 60_000; notes.poll()
        XCTAssertFalse(notes.recording); XCTAssertNil(notes.pausedAt); XCTAssertEqual(fake.starts, 1)
        XCTAssertEqual(try capture(id).state, .stopped); XCTAssertTrue(try capture(id).gaps.isEmpty)
        XCTAssertEqual(try record(id).durationMs, 1_000)
        try await notes.start(route: "off")
        XCTAssertFalse(notes.paused); XCTAssertNil(notes.pausedAt)
    }
    func testPollRollsOverOnlyAfterFourHoursOnTheRecordedTimeline() async throws {
        let notes = recorder()
        let first = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        fake.ms += 600_000; notes.resume()
        fake.ms = NoteRecorder.maximumMs + 599_999; notes.poll()
        XCTAssertEqual(notes.current, first)
        fake.ms += 1; notes.poll()
        let second = try XCTUnwrap(notes.current)
        XCTAssertEqual(try record(second).continues, first)
        XCTAssertEqual(try record(first).durationMs, NoteRecorder.maximumMs)
    }
    func testCaptureWriteFailureOnPauseOrResumeStopsAndKeepsSealedAudio() async throws {
        let notes = recorder()
        for resuming in [false, true] {
            let id = try await notes.start(route: "off")
            notes.append(speech(16_000)); fake.ms += 1_000; notes.pause()
            if !resuming { notes.resume(); notes.append(speech(8_000)); fake.ms += 500 }
            let folder = NoteRecorder.folder(root, id)
            // Leave capture.json readable and block only the atomic write.
            let blocker = folder.appendingPathComponent(".capture.json.tmp")
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
            if resuming { fake.ms += 2_000; notes.resume() } else { notes.pause() }
            XCTAssertFalse(notes.recording); XCTAssertFalse(notes.paused); XCTAssertNil(notes.pausedAt)
            XCTAssertEqual(notes.notice, NoteRecorder.saveFailed); XCTAssertFalse(try XCTUnwrap(store.read()).active)
            XCTAssertEqual(try capture(id).chunks.map(\.frames), [16_000])
            XCTAssertEqual(NoteFiles.sealedFrames(audio(id, "00001.wav")), 16_000)
            XCTAssertFalse(FileManager.default.fileExists(atPath: audio(id, "00002.wav").path))
            try FileManager.default.removeItem(at: blocker)
        }
    }
    func testPauseDrainsAndSealsThePartialChunkAndRejectsLaterAudio() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        let mic = try XCTUnwrap(fake.deliver)
        mic(.audio(speech(16_000))); fake.queued = [.audio(speech(8_000))]; fake.ms = 1_500
        notes.pause()
        XCTAssertEqual(fake.stops, 1); XCTAssertTrue(notes.recording && notes.paused)
        XCTAssertEqual(try capture(id), NoteCapture(chunks: [.init(index: 1, startMs: 0, frames: 24_000)]))
        mic(.audio(speech(1_600)))
        XCTAssertEqual(notes.bufferedFrames, 0)
        XCTAssertThrowsError(try store.request(destination: .app)) { XCTAssertEqual($0.localizedDescription, NoteRecorder.dictationRefused) }
        XCTAssertThrowsError(try store.request(destination: .keyboard, document: UUID(), instance: UUID()))
    }
    func testResumeContinuesAtTheLastSampleAndWritesOnePause() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_080; notes.pause() // the last sample is 80 ms behind the clock
        fake.ms += 180_000; notes.resume()
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 1_000, pausedMs: 180_000)])
        XCTAssertEqual(try store.read()?.expires, .distantFuture)
        XCTAssertEqual(fake.starts, 2); XCTAssertFalse(notes.paused)
        try XCTUnwrap(fake.deliver)(.audio(speech(16_000))); fake.ms += 1_000; notes.stop()
        XCTAssertEqual(try capture(id).chunks.map(\.startMs), [0, 1_000])
        XCTAssertEqual(try record(id).durationMs, 2_000)
    }
    func testCallDuringUserPauseDoesNotRestartTheMicrophone() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        notes.interruptionBegan(); fake.ms += 30_000; notes.interruptionEnded(shouldResume: true)
        XCTAssertTrue(notes.paused); XCTAssertEqual(fake.starts, 1)
        XCTAssertEqual(try capture(id).gaps, [])
    }
    func testManualResumeAfterIOSWithholdsAutomaticResume() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.interruptionBegan()
        notes.interruptionEnded(shouldResume: false)
        fake.ms = 6_000; notes.resume()
        XCTAssertFalse(notes.paused); XCTAssertEqual(fake.starts, 2)
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 6_000)])
    }
    func testFailedResumeExplainsTheCallAndCanBeRetried() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        fake.startError = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.insufficientPriority.rawValue)
        fake.ms += 5_000; notes.resume()
        XCTAssertTrue(notes.paused); XCTAssertEqual(notes.notice, AudioCapture.duringCall.localizedDescription)
        XCTAssertTrue(try capture(id).gaps.isEmpty)
        XCTAssertEqual(try store.read()?.phase, .recording); XCTAssertNotEqual(try store.read()?.expires, .distantFuture)
        fake.startError = nil; fake.ms += 2_000; notes.resume()
        XCTAssertFalse(notes.paused); XCTAssertNil(notes.notice); XCTAssertEqual(fake.starts, 2)
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 1_000, pausedMs: 7_000)])
    }
    func testFailedMicrophoneStartRemovesTheNewNoteAndReleasesTheSession() async throws {
        let notes = recorder()
        fake.startError = AudioCapture.duringCall
        do { try await notes.start(route: "off"); XCTFail("The microphone could not start") }
        catch { XCTAssertEqual(error.localizedDescription, AudioCapture.duringCall.localizedDescription) }
        XCTAssertFalse(notes.recording); XCTAssertEqual(try store.read()?.active, false)
        XCTAssertTrue(try NoteLibrary(root: root, legacyRecordingRoot: nil).list().notes.isEmpty)
    }
    func testResumeWaitsUntilTheSessionExpiryCanBeRestored() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        let url = store.file.url, saved = try Data(contentsOf: url)
        try Data().write(to: url) // the shared session cannot be updated
        fake.ms += 5_000; notes.resume()
        XCTAssertTrue(notes.paused); XCTAssertEqual(fake.starts, 1); XCTAssertTrue(try capture(id).gaps.isEmpty)
        XCTAssertEqual(notes.notice, "Couldn't resume. Try again.")
        try saved.write(to: url); notes.resume()
        XCTAssertEqual(fake.starts, 2); XCTAssertEqual(try store.read()?.expires, .distantFuture)
    }
    func testPauseBetweenACallAndADropoutKeepsAllThreeGaps() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.interruptionBegan()
        fake.ms = 5_000; notes.interruptionEnded(shouldResume: true); notes.pause()
        fake.ms += 3_000; notes.resume()
        try XCTUnwrap(fake.deliver)(.overflow(frames: 1_600))
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 5_000),
                                             .init(startMs: 5_000, endMs: 5_000, pausedMs: 3_000),
                                             .init(startMs: 5_000, endMs: 5_100)])
    }
    func testStopWhileUserPausedEndsAtThePauseWithoutAMarker() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        fake.ms += 60_000; notes.stop()
        XCTAssertEqual(try record(id).durationMs, 1_000); XCTAssertEqual(try capture(id).gaps, [])
        XCTAssertEqual(try capture(id).state, .stopped)
    }
    func testStopDuringACallClosesAndCountsTheGap() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.interruptionBegan()
        fake.ms += 60_000; notes.stop()
        XCTAssertEqual(try record(id).durationMs, 61_000)
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 61_000)])
    }
    func testTenMinutePauseAtThreeHoursFiftyFiveKeepsTheSamePart() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = NoteRecorder.maximumMs - 300_000; notes.pause()
        fake.ms += 600_000; notes.poll()
        XCTAssertTrue(notes.paused); XCTAssertTrue(notes.current == id, "Keep this part open while paused")
        notes.resume(); notes.poll()
        XCTAssertTrue(notes.current == id, "Resume in the same part"); XCTAssertEqual(try capture(id).state, .recording)
    }
    func testResumeAfterFourHoursSavesTheNoteInsteadOfRestarting() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        fake.ms += 14_400_000; notes.resume()
        XCTAssertFalse(notes.recording); XCTAssertEqual(fake.starts, 1)
        XCTAssertEqual(notes.notice, "Paused for four hours, so the note ended. Saved.")
        XCTAssertEqual(try record(id).durationMs, 1_000); XCTAssertEqual(try capture(id).gaps, [])
    }

    func testResumeAfterAStopWasSentDoesNotStartTheMicrophone() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        let session = try XCTUnwrap(try store.read())
        try store.command(.stop, id: session.id, generation: session.generation)
        notes.resume()
        XCTAssertFalse(notes.recording); XCTAssertEqual(fake.starts, 1); XCTAssertEqual(try capture(id).state, .stopped)
    }

    func testFourHourPauseEndsTheNoteWhileStorageIsUnreadable() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        fake.storeUnavailable = true; fake.ms += 14_399_999; notes.poll()
        XCTAssertTrue(notes.recording)
        fake.ms += 1; notes.poll()
        XCTAssertFalse(notes.recording); XCTAssertEqual(notes.notice, "Paused for four hours, so the note ended. Saved.")
    }

    func testNoteThatEndedWhileStorageWasUnreadableFreesDictationOnceItReturns() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        fake.storeUnavailable = true; notes.pause()
        fake.ms += 14_400_000; notes.poll()
        XCTAssertFalse(notes.recording); fake.storeUnavailable = false
        XCTAssertThrowsError(try store.request(destination: .app))
        notes.poll()
        let next = try store.request(destination: .app)
        notes.poll(); XCTAssertEqual(try store.read(), next) // retired once; a newer session is never touched
    }

    func testMissedPauseDeadlineIsWrittenOnceStorageReturns() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        fake.storeUnavailable = true; notes.pause(); fake.storeUnavailable = false
        XCTAssertEqual(try store.read()?.expires, .distantFuture)
        notes.poll()
        XCTAssertTrue(notes.paused)
        XCTAssertEqual(try XCTUnwrap(try store.read()?.expires).timeIntervalSinceNow, 14_400, accuracy: 60)
        notes.resume(); notes.poll()
        XCTAssertTrue(notes.recording)
        XCTAssertFalse(notes.paused); XCTAssertEqual(try store.read()?.expires, .distantFuture)
    }

    func testAudioAfterACallNeverOverlapsTheLastSample() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 990; notes.interruptionBegan()
        fake.ms = 999; notes.resume()
        notes.append(speech(1_600)); fake.ms = 1_100; notes.pause(); notes.stop()
        XCTAssertEqual(try capture(id).chunks.map(\.startMs), [0, 1_000]); XCTAssertEqual(try record(id).durationMs, 1_100)
    }

    func testFourHourPauseFreesTheSessionAndSavesOnPoll() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000
        let before = Date(); notes.pause()
        XCTAssertEqual(try store.read(now: before.addingTimeInterval(14_399))?.active, true)
        XCTAssertEqual(try store.read(now: Date().addingTimeInterval(14_401))?.active, false)
        fake.ms += 14_400_000; notes.poll()
        XCTAssertFalse(notes.recording); XCTAssertEqual(notes.notice, "Paused for four hours, so the note ended. Saved.")
        XCTAssertNoThrow(try store.request(destination: .app))
        XCTAssertEqual(try record(id).durationMs, 1_000); XCTAssertEqual(try record(id).status, .transcribing)
        XCTAssertEqual(try capture(id).gaps, [])
    }
    func testExpiredPauseLeavesTheNewKeyboardRequestAloneBeforeAndAfterPoll() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.pause()
        let deadline = try XCTUnwrap(store.read()?.expires)
        fake.ms += NoteRecorder.maximumMs
        XCTAssertEqual(try store.read(now: deadline)?.active, false)
        let keyboard = try store.request(destination: .keyboard, document: UUID(), instance: UUID())
        notes.resume() // the pause ran out: the note ends here, without waiting for the next poll
        XCTAssertFalse(notes.recording); XCTAssertEqual(fake.starts, 1)
        notes.poll()
        XCTAssertFalse(notes.recording); XCTAssertEqual(notes.notice, NoteRecorder.pauseExpired)
        XCTAssertEqual(try record(id).durationMs, 1_000)
        XCTAssertEqual(try store.read(), keyboard)
    }
    func testRecoveryAfterUserPauseKeepsTheFullAndPartialChunks() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames + 16_000)); fake.ms = 31_000; notes.pause()
        XCTAssertEqual(recorder().recover(), [id])
        XCTAssertEqual(try capture(id).chunks.map(\.frames), [480_000, 16_000])
        XCTAssertEqual(NoteFiles.sealedFrames(audio(id, "00002.wav")), 16_000)
        XCTAssertEqual(try record(id).durationMs, 31_000)
    }
    func testInputChangeWhileUserPausedDoesNotStartTheMicrophone() async throws {
        let notes = recorder()
        try await notes.start(route: "off")
        notes.pause(); notes.inputChanged()
        XCTAssertEqual(fake.starts, 1); XCTAssertTrue(notes.paused)
    }
    func testOldCaptureWithAnInterruptionStillOpens() throws {
        let json = #"{"state":"stopped","chunks":[{"index":1,"startMs":0,"frames":16000,"transcribed":false}],"gaps":[{"startMs":1000,"endMs":2000}]}"#
        try Data(json.utf8).write(to: root.appendingPathComponent("capture.json"))
        XCTAssertEqual(try NoteCapture.load(root).gaps, [.init(startMs: 1_000, endMs: 2_000)])
    }
    func testRecordingWithoutUserPauseOmitsPausedMs() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000; notes.interruptionBegan()
        fake.ms += 5_000; notes.stop()
        let json = try String(contentsOf: NoteRecorder.folder(root, id).appendingPathComponent("capture.json"), encoding: .utf8)
        XCTAssertTrue(json.contains("endMs")); XCTAssertFalse(json.contains("pausedMs"))
    }
    func testPausedLiveActivityIsANote() {
        XCTAssertTrue(RecordingActivity.ContentState(phase: "Paused", started: Date(), words: 0).note)
    }
    func testLiveActivityPreservesTheFrozenTimeAndStillReadsOlderStates() throws {
        typealias State = RecordingActivity.ContentState
        let start = Date(timeIntervalSinceReferenceDate: 500)
        let paused = State(phase: "Paused", started: start, words: 0, pausedAt: start.addingTimeInterval(42))
        XCTAssertEqual(try JSONDecoder().decode(State.self, from: JSONEncoder().encode(paused)), paused)
        let old = #"{"phase":"Recording","started":500,"words":0}"#
        XCTAssertEqual(try JSONDecoder().decode(State.self, from: Data(old.utf8)), State(phase: "Recording", started: start, words: 0))
    }
    func testCallAndRecordingLiveActivitiesAreNotesAndDictationIsNot() {
        for phase in ["Recording", "Paused by a call"] { XCTAssertTrue(RecordingActivity.ContentState(phase: phase, started: Date(), words: 0).note) }
        XCTAssertFalse(RecordingActivity.ContentState(phase: "Listening", started: Date(), words: 0).note)
    }
    func testInterruptionSealsPartialChunkAndRecordsGap() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(160_000)); fake.ms = 10_000
        notes.interruptionBegan()
        XCTAssertTrue(notes.paused); XCTAssertEqual(notes.notice, "Paused by a call")
        XCTAssertEqual(try capture(id).chunks, [.init(index: 1, startMs: 0, frames: 160_000)])
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 10_000, endMs: nil)])
        notes.append(speech(16_000))
        XCTAssertEqual(notes.bufferedFrames, 0, "Nothing is captured while paused")
        XCTAssertTrue(notes.recording)
    }
    func testResumeAfterInterruptionClosesGapAndStartsNewChunk() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(160_000)); fake.ms = 10_000
        notes.interruptionBegan(); fake.ms = 25_000
        notes.interruptionEnded(shouldResume: true)
        XCTAssertFalse(notes.paused); XCTAssertNil(notes.notice); XCTAssertEqual(fake.starts, 2, "The tap is reinstalled")
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 10_000, endMs: 25_000)])
        notes.append(speech(16_000)); fake.ms = 26_000
        notes.stop()
        let manifest = try capture(id)
        XCTAssertEqual(manifest.state, .stopped)
        XCTAssertEqual(manifest.chunks.last, .init(index: 2, startMs: 25_000, frames: 16_000))
        XCTAssertEqual(try record(id).status, .transcribing); XCTAssertEqual(try record(id).durationMs, 26_000)
    }
    func testNoResumeLeavesOpenGapAndStateInterruptedOnRecovery() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(160_000)); fake.ms = 10_000
        notes.interruptionBegan()
        notes.interruptionEnded(shouldResume: false)
        XCTAssertTrue(notes.paused); XCTAssertEqual(fake.starts, 1)
        // The app is killed while paused; the next launch recovers.
        XCTAssertEqual(recorder().recover(), [id])
        let manifest = try capture(id)
        XCTAssertEqual(manifest.state, .interrupted)
        XCTAssertEqual(manifest.gaps, [.init(startMs: 10_000, endMs: nil)], "One open gap, not a second one")
    }
    func testRecoveryKeepsSealedChunksAndMarksInterrupted() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames * 3 / 2))
        XCTAssertEqual(try store.read()?.phase, .recording)
        XCTAssertEqual(recorder().recover(), [id])
        let manifest = try capture(id)
        XCTAssertEqual(manifest.state, .interrupted)
        XCTAssertEqual(manifest.chunks, [.init(index: 1, startMs: 0, frames: 480_000)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio(id, "00001.wav").path))
        XCTAssertEqual(manifest.gaps, [.init(startMs: 30_000, endMs: nil)], "The unsealed tail is lost and says so")
        XCTAssertEqual(try record(id).status, .transcribing); XCTAssertEqual(try record(id).durationMs, 30_000)
        XCTAssertNotEqual(try store.read()?.active, true, "The keyboard is no longer refused")
        XCTAssertEqual(recorder().recover(), [], "Recovery runs once")
    }
    func testCrashBetweenEntryAndWAVAfterPauseKeepsTheGap() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames + 160_000)); fake.ms = 40_000
        notes.interruptionBegan()
        XCTAssertEqual(try capture(id).chunks, [.init(index: 1, startMs: 0, frames: 480_000), .init(index: 2, startMs: 30_000, frames: 160_000)])
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 40_000, endMs: nil)], "The entry and its gap are listed before the WAV")
        // Killed after capture.json, before the WAV reached disk.
        try FileManager.default.removeItem(at: audio(id, "00002.wav"))
        XCTAssertEqual(recorder().recover(), [id])
        let manifest = try capture(id)
        XCTAssertEqual(manifest.state, .interrupted)
        XCTAssertEqual(manifest.chunks.map(\.index), [1])
        XCTAssertEqual(manifest.gaps, [.init(startMs: 30_000, endMs: 40_000), .init(startMs: 40_000, endMs: nil)], "The lost chunk is a gap; the pause stays open")
        XCTAssertEqual(try record(id).status, .transcribing); XCTAssertEqual(try record(id).durationMs, 40_000)
    }
    func testRecoveryKeepsOnlyChunksWhoseWAVMatchesTheEntry() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames * 3))
        XCTAssertEqual(NoteFiles.sealedFrames(audio(id, "00001.wav")), 480_000)
        try NoteFiles.wav(speech(1_000)).write(to: audio(id, "00002.wav")) // a WAV whose header is not the listed length
        try FileManager.default.removeItem(at: audio(id, "00003.wav"))      // a missing WAV
        XCTAssertEqual(recorder().recover(), [id])
        let manifest = try capture(id)
        XCTAssertEqual(manifest.chunks, [.init(index: 1, startMs: 0, frames: 480_000)])
        XCTAssertEqual(manifest.gaps, [.init(startMs: 30_000, endMs: 60_000), .init(startMs: 60_000, endMs: 90_000), .init(startMs: 90_000, endMs: nil)])
        XCTAssertEqual(try record(id).durationMs, 90_000)
    }
    func testRecoveryFinishesAStopKilledBeforeNoteJSON() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = 1_000
        notes.stop()
        // Killed after capture.json said stopped, before note.json was updated.
        try NoteLibrary(root: root, legacyRecordingRoot: nil).update(id) { $0.status = .recording; $0.durationMs = 0 }
        XCTAssertEqual(recorder().recover(), [id])
        XCTAssertEqual(try capture(id).state, .stopped, "A finished capture is left as it is")
        XCTAssertEqual(try record(id).status, .transcribing, "Processing picks it up"); XCTAssertEqual(try record(id).durationMs, 1_000)
        XCTAssertEqual(recorder().recover(), [])
    }
    func testRecoveryFinishesARecoveryKilledBeforeNoteJSON() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames + 100))
        // An earlier recovery saved `interrupted`, then was killed before note.json.
        var interrupted = try capture(id); interrupted.state = .interrupted; interrupted.gaps = [.init(startMs: 30_000, endMs: nil)]
        try interrupted.save(NoteRecorder.folder(root, id))
        XCTAssertEqual(recorder().recover(), [id])
        XCTAssertEqual(try capture(id), interrupted, "Not finalised a second time")
        XCTAssertEqual(try record(id).status, .transcribing); XCTAssertEqual(try record(id).durationMs, 30_000)
        // Killed between note.json and capture.json: handed on with nothing recorded.
        let bare = NoteRecord(id: UUID(), created: 0, sources: [], status: .recording, route: "off", audioKept: true)
        try NoteLibrary(root: root, legacyRecordingRoot: nil).create(bare)
        XCTAssertEqual(recorder().recover(), [bare.id])
        XCTAssertEqual(try capture(bare.id).state, .interrupted); XCTAssertEqual(try record(bare.id).status, .transcribing)
    }
    func testUnreadableAudioIsAGapAndPersistentlyUnreadableStopsTheNote() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        let mic = try XCTUnwrap(fake.deliver)
        mic(.audio(speech(16_000))); mic(.unreadable(frames: 1_600)); mic(.audio(speech(16_000)))
        XCTAssertTrue(notes.recording)
        XCTAssertEqual(try capture(id).chunks, [.init(index: 1, startMs: 0, frames: 16_000)])
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 1_000, endMs: 1_100)], "A refused buffer is a measured gap, not silence")
        XCTAssertEqual(notes.bufferedFrames, 16_000)
        for _ in 0..<10 { mic(.unreadable(frames: 1_600)) }
        XCTAssertTrue(notes.recording, "Up to a second unreadable is a gap")
        mic(.unreadable(frames: 1_600))
        XCTAssertFalse(notes.recording); XCTAssertEqual(notes.notice, "Recording stopped: the microphone audio couldn't be read.")
        let manifest = try capture(id)
        XCTAssertEqual(manifest.state, .stopped)
        XCTAssertEqual(manifest.chunks.map(\.startMs), [0, 1_100])
        XCTAssertEqual(manifest.gaps, [.init(startMs: 1_000, endMs: 1_100), .init(startMs: 2_100, endMs: 3_200)])
        XCTAssertEqual(try record(id).status, .transcribing)
    }
    func testUnreadableCountStartsAgainWithTheNextRecording() async throws {
        let notes = recorder()
        _ = try await notes.start(route: "off")
        for _ in 0..<11 { try XCTUnwrap(fake.deliver)(.unreadable(frames: 1_600)) }
        XCTAssertFalse(notes.recording, "Stopped for unreadable audio")
        let id = try await notes.start(route: "off")
        try XCTUnwrap(fake.deliver)(.unreadable(frames: 1_600))
        XCTAssertTrue(notes.recording, "The last recording's unreadable audio does not count against this one")
        XCTAssertEqual(try capture(id).gaps, [.init(startMs: 0, endMs: 100)])
    }
    func testRouteRestartDoesNotClearUnreadableCount() async throws {
        let notes = recorder()
        _ = try await notes.start(route: "off")
        for _ in 0..<10 { try XCTUnwrap(fake.deliver)(.unreadable(frames: 1_600)) }
        notes.inputChanged()
        try XCTUnwrap(fake.deliver)(.unreadable(frames: 1_600))
        XCTAssertFalse(notes.recording, "17,600 unreadable frames in a row stop the note even across a route restart")
    }
    func testRouteRestartWithStaleSamplesQueued() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        let old = try XCTUnwrap(fake.deliver)
        old(.audio(speech(16_000)))
        fake.queued = [.audio(speech(8_000))]; fake.ms = 1_500
        notes.inputChanged()
        XCTAssertEqual(fake.starts, 2)
        XCTAssertEqual(notes.bufferedFrames, 24_000, "What the old tap queued counts against the chunk it was heard in")
        old(.audio(speech(4_000)))
        XCTAssertEqual(notes.bufferedFrames, 24_000, "A late delivery from the old tap is dropped")
        let new = try XCTUnwrap(fake.deliver)
        new(.audio(speech(16_000)))
        new(.overflow(frames: 8_000))
        XCTAssertTrue(notes.recording, "Main falling behind is a gap, not a stop")
        fake.queued = [.audio(speech(1_600))]
        notes.stop()
        let manifest = try capture(id)
        XCTAssertEqual(manifest.chunks, [.init(index: 1, startMs: 0, frames: 40_000), .init(index: 2, startMs: 3_000, frames: 1_600)], "Stop drains the queue before the final seal")
        XCTAssertEqual(manifest.gaps, [.init(startMs: 2_500, endMs: 3_000)])
    }
    func testStopsAtFourHours() async throws {
        let notes = recorder()
        let first = try await notes.start(route: "off")
        notes.append(speech(16_000)); fake.ms = NoteRecorder.maximumMs
        notes.append(speech(16_000))
        XCTAssertEqual(try capture(first).state, .stopped)
        XCTAssertEqual(try record(first).status, .transcribing)
        XCTAssertEqual(try capture(first).chunks.map(\.frames), [32_000])
        let second = try XCTUnwrap(notes.current)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try record(second).continues, first, "S4: the recording continues in a linked part 2")
        XCTAssertEqual(notes.notice, "Four hours reached. Saved, and recording goes on as part 2.")
        XCTAssertEqual(try store.read()?.phase, .recording, "The keyboard stays refused across parts")
        fake.ms += 1_000; notes.append(speech(16_000)); notes.stop()
        XCTAssertEqual(try capture(second).chunks, [.init(index: 1, startMs: 0, frames: 16_000)])
    }
    func testRefusesStartUnderFreeSpaceFloor() async throws {
        fake.free = NoteRecorder.freeSpaceFloor - 1
        do { _ = try await recorder().start(route: "off"); XCTFail("Must refuse") }
        catch { XCTAssertEqual(error.localizedDescription, NoteRecorder.lowSpace) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes").path))
        XCTAssertNil(try store.read()); XCTAssertEqual(fake.starts, 0)
        // Space running out while recording stops and saves.
        fake.free = 1 << 40
        let notes = recorder()
        let id = try await notes.start(route: "off")
        fake.free = NoteRecorder.freeSpaceFloor - 1
        notes.append(speech(NoteRecorder.chunkFrames))
        XCTAssertFalse(notes.recording)
        XCTAssertEqual(try capture(id).state, .stopped); XCTAssertEqual(try capture(id).chunks.count, 1)
        XCTAssertEqual(notes.notice, "Storage is almost full, so recording stopped. Saved.")
    }
    func testManifestWriteFailureStopsRecordingAndKeepsEarlierChunks() async throws {
        let notes = recorder()
        let id = try await notes.start(route: "off")
        notes.append(speech(NoteRecorder.chunkFrames))
        let manifest = NoteRecorder.folder(root, id).appendingPathComponent("capture.json")
        let saved = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false) // an atomic replace now fails
        notes.append(speech(NoteRecorder.chunkFrames))
        XCTAssertFalse(notes.recording)
        XCTAssertEqual(notes.notice, NoteRecorder.saveFailed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio(id, "00001.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio(id, "00002.wav").path), "An unlisted chunk is not left behind")
        XCTAssertNotEqual(try store.read()?.active, true)
        try FileManager.default.removeItem(at: manifest); try saved.write(to: manifest)
        XCTAssertEqual(try capture(id).chunks.count, 1)
    }
    func testDictationRefusedWhileNoteRecording() async throws {
        let notes = recorder()
        _ = try await notes.start(route: "off")
        XCTAssertThrowsError(try store.request(destination: .app)) { XCTAssertEqual($0.localizedDescription, NoteRecorder.dictationRefused) }
        XCTAssertThrowsError(try store.request(destination: .note)) { XCTAssertEqual($0.localizedDescription, NoteRecorder.dictationRefused) }
        notes.stop()
        XCTAssertNoThrow(try store.request(destination: .app), "Dictation behaves as before once the note stops")
    }
    func testKeyboardRequestRefusedWhileNoteSessionActive() async throws {
        let notes = recorder()
        _ = try await notes.start(route: "off")
        XCTAssertThrowsError(try store.request(destination: .keyboard, document: UUID(), instance: UUID())) {
            XCTAssertEqual($0.localizedDescription, NoteRecorder.dictationRefused)
        }
        do { _ = try await notes.start(route: "off"); XCTFail("One note at a time") } catch {}
    }
    func testNoteSessionDoesNotExpireAtRecordingLifetime() async throws {
        let notes = recorder()
        _ = try await notes.start(route: "off")
        let session = try XCTUnwrap(try store.read())
        XCTAssertEqual(session.kind, .note)
        XCTAssertEqual(try store.read(now: Date().addingTimeInterval(331))?.phase, .recording)
        XCTAssertEqual(try store.read(now: Date().addingTimeInterval(5 * 3600))?.phase, .recording)
        notes.poll()
        XCTAssertTrue(notes.recording)
    }
    func testStopIntentStopsNoteRecorderAndCancelIntentAlsoSaves() async throws {
        let notes = recorder()
        for command in [SessionCommand.stop, .cancel] {
            let id = try await notes.start(route: "off")
            notes.append(speech(16_000))
            let session = try XCTUnwrap(try store.read())
            try store.command(command, id: session.id, generation: session.generation)
            XCTAssertEqual(try store.read()?.phase, .recording, "\(command): a note is never thrown away from the lock screen")
            notes.poll()
            XCTAssertFalse(notes.recording, "\(command)")
            XCTAssertEqual(try capture(id).state, .stopped)
            XCTAssertEqual(try capture(id).chunks.map(\.frames), [16_000], "\(command) saves")
            XCTAssertEqual(try record(id).status, .transcribing)
            XCTAssertNotEqual(try store.read()?.phase, .cancelled)
        }
    }
}
@MainActor final class NoteProcessorTests: XCTestCase {
    private final class Fake {
        var ms: Int64 = 0, cool = true, text: String?, reply = "", settings = Settings()
        var acquired = 0, inFlight = 0, most = 0, writers = 0, begun = 0, ended = 0
        var calls: [Int] = []
        var expire: (() -> Void)?, onRecognize: (() -> Void)?, onGenerate: (@MainActor () -> Void)?
    }
    fileprivate final class Keys: CredentialBackend {
        var reads = 0
        func status(_ scope: CredentialScope) -> CredentialStatus { .missing }
        func read(_ scope: CredentialScope, interactive: Bool) -> CredentialRead { reads += 1; return .missing }
        func add(_ value: String, scope: CredentialScope, interactive: Bool) -> CredentialMutation { .error }
        func update(_ value: String, scope: CredentialScope, interactive: Bool) -> CredentialMutation { .error }
        func delete(_ scope: CredentialScope) -> CredentialMutation { .error }
    }
    private static let meeting = #"{"kind":"meeting","title":"Planning","sections":[{"id":"decisions","items":[{"type":"point","text":"Ship on Friday","lines":[1]}]}]}"#
    private static let lecture = #"{"kind":"lecture","title":"Shipping talk","sections":[{"id":"ideas","items":[{"type":"point","text":"Ship on Friday","lines":[1]}]}]}"#
    private static let long = String(repeating: "We agreed to ship on Friday. ", count: 8)
    private var root: URL!
    private var store: SessionStore!
    private let fake = Fake()
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SessionStore(file: ProtectedFile(url: root.appendingPathComponent("session.json"), initial: { SessionEnvelope() }))
        fake.settings.notesRoute = "off"
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func pair() -> (NoteRecorder, NoteProcessor) {
        let fake = fake, store = store!
        let recorder = NoteRecorder(root: root, sessions: { store }, source: .init(start: { _ in }, stop: {}), clock: { fake.ms }, freeSpace: { 1 << 40 })
        let processor = NoteProcessor(root: root, recorder: recorder, settings: { fake.settings },
            acquire: { _ in
                fake.acquired += 1
                return { samples in
                    fake.inFlight += 1; fake.most = max(fake.most, fake.inFlight); fake.calls.append(samples.count)
                    await Task.yield()
                    fake.onRecognize?()
                    fake.inFlight -= 1
                    return .init(text: fake.text ?? "heard \(samples.count)", cues: nil)
                }
            },
            writer: { _ in fake.writers += 1; return .init(model: { _, _ in
                await MainActor.run { let hook = fake.onGenerate; fake.onGenerate = nil; hook?() }
                return fake.reply
            }, name: "fake", windowBytes: NoteGenerator.onDeviceWindowBytes) },
            mayTranscribe: { fake.cool },
            background: ProcessingBackgroundTime(begin: { expiration in fake.begun += 1; fake.expire = { expiration() }; return UIBackgroundTaskIdentifier(rawValue: 7) },
                                                 finish: { _ in fake.ended += 1 }))
        return (recorder, processor)
    }
    private func speech(_ count: Int) -> [Float] { (0..<count).map { Float(sin(Double($0) / 9)) * 0.2 } }
    private func capture(_ id: UUID) throws -> NoteCapture { try NoteCapture.load(NoteRecorder.folder(root, id)) }
    private var library: NoteLibrary { NoteLibrary(root: root, legacyRecordingRoot: nil) }
    private func transcript(_ id: UUID) throws -> NoteTranscript? { try library.readTranscript(id).map { try JSONDecoder().decode(NoteTranscript.self, from: $0) } }
    private func notes(_ id: UUID) throws -> NoteDocument? { try library.readNotes(id).map { try JSONDecoder().decode(NoteDocument.self, from: $0) } }

    func testChunksTranscribedInOrderOneAtATime() async throws {
        let (recorder, processor) = pair()
        let id = try await recorder.start(route: "off")
        recorder.append(speech(NoteRecorder.chunkFrames))
        await processor.drain()
        XCTAssertEqual(fake.calls, [480_000], "A sealed chunk is transcribed while recording goes on")
        XCTAssertTrue(recorder.recording); XCTAssertEqual(processor.lines, ["heard 480000"])
        recorder.append(speech(NoteRecorder.chunkFrames)); recorder.append(speech(16_000)); recorder.stop()
        await processor.drain()
        XCTAssertEqual(fake.calls, [480_000, 480_000, 16_000]); XCTAssertEqual(fake.most, 1); XCTAssertEqual(fake.acquired, 1)
        XCTAssertEqual(try capture(id).chunks.map(\.transcribed), [true, true, true])
        let lines = try XCTUnwrap(try transcript(id)).lines
        XCTAssertEqual(lines.map(\.audio), ["00001.wav", "00002.wav", "00003.wav"])
        XCTAssertEqual(lines.map(\.start), [0, 30_000, 60_000])
        XCTAssertFalse(try XCTUnwrap(try transcript(id)).approximate, "Phone times are measured")
        XCTAssertEqual(try library.load(id).status, .ready)
    }
    func testUserPauseReleasesTheRecognizerEvenAtAChunkBoundary() async throws {
        let (recorder, processor) = pair()
        try await recorder.start(route: "off")
        recorder.append(speech(NoteRecorder.chunkFrames)); fake.ms = 30_000
        await processor.drain()
        XCTAssertTrue(processor.holdsRecognizer)
        recorder.pause(); await processor.drain()
        XCTAssertFalse(processor.holdsRecognizer, "A pause with no partial chunk must still release the model")
        fake.ms += 5_000; recorder.resume()
        recorder.append(speech(16_000)); fake.ms += 1_000; recorder.pause(); await processor.drain()
        XCTAssertFalse(processor.holdsRecognizer, "Processing the partial chunk must not leave the model loaded")
    }
    func testRepeatedPausesLeaveOnlyTheCallInTheTranscriptAndNoLostTime() async throws {
        let (recorder, processor) = pair()
        let id = try await recorder.start(route: "off")
        recorder.append(speech(16_000)); fake.ms = 1_000; recorder.pause()
        fake.ms += 5_000; recorder.resume()
        recorder.append(speech(8_000)); fake.ms += 500; recorder.interruptionBegan()
        fake.ms += 3_000; recorder.interruptionEnded(shouldResume: false); recorder.resume()
        recorder.pause(); fake.ms += 60_000; recorder.resume()
        recorder.append(speech(16_000)); fake.ms += 1_000; recorder.stop()
        await processor.drain()
        let transcript = try XCTUnwrap(try transcript(id))
        XCTAssertEqual(transcript.lines.map(\.start), [0, 1_000, 4_500])
        XCTAssertEqual(transcript.lines.map(\.end), [1_000, 1_500, 5_500])
        XCTAssertEqual(transcript.gaps, [.init(track: 0, start: 1_500, end: 4_500)])
        XCTAssertEqual(try library.load(id).durationMs, 5_500)
        let data = try XCTUnwrap(try library.readTranscript(id))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("pausedMs"))
    }
    func testCallKeepsTheRecognizerAndTheMeasuredTranscriptGap() async throws {
        let (recorder, processor) = pair()
        let id = try await recorder.start(route: "off")
        recorder.append(speech(16_000)); fake.ms = 1_000; recorder.interruptionBegan()
        await processor.drain()
        XCTAssertTrue(processor.holdsRecognizer)
        fake.ms += 5_000; recorder.interruptionEnded(shouldResume: true)
        XCTAssertTrue(processor.holdsRecognizer)
        recorder.stop(); await processor.drain()
        XCTAssertEqual(try transcript(id)?.gaps, [.init(track: 0, start: 1_000, end: 6_000)])
    }
    func testTranscriptionPausesWhenThermalStateSerious() async throws {
        let (recorder, processor) = pair()
        fake.cool = false
        let id = try await recorder.start(route: "off")
        recorder.append(speech(NoteRecorder.chunkFrames))
        await processor.drain()
        XCTAssertEqual(fake.calls, []); XCTAssertTrue(recorder.recording, "Recording goes on while transcription waits")
        XCTAssertEqual(try capture(id).chunks.map(\.transcribed), [false])
        fake.cool = true; processor.kick()
        await processor.drain()
        XCTAssertEqual(fake.calls, [480_000]); XCTAssertEqual(try capture(id).chunks.map(\.transcribed), [true])
    }
    func testStopFinishesRemainingChunksThenWritesTranscriptAndNotes() async throws {
        let (recorder, processor) = pair()
        fake.cool = false; fake.text = Self.long; fake.reply = Self.meeting; fake.settings.notesRoute = "onDevice"
        let id = try await recorder.start(route: "onDevice")
        recorder.append(speech(NoteRecorder.chunkFrames + 16_000))
        fake.cool = true; recorder.stop()
        XCTAssertEqual(fake.begun, 1, "Remaining work runs under a background task")
        await processor.drain()
        XCTAssertEqual(fake.calls, [480_000, 16_000])
        XCTAssertEqual(try transcript(id)?.lines.count, 2)
        let document = try XCTUnwrap(try notes(id))
        XCTAssertEqual(document.kind, "meeting"); XCTAssertEqual(document.route, "onDevice"); XCTAssertEqual(document.model, "fake")
        let record = try library.load(id)
        XCTAssertEqual(record.status, .ready); XCTAssertEqual(record.title, "Planning"); XCTAssertEqual(record.kind, "meeting")
        XCTAssertEqual(fake.ended, 1); XCTAssertFalse(processor.holdsRecognizer, "The recognizer is released after the recording")
    }
    func testBackgroundExpiryLeavesNoteTranscribingAndResumesLater() async throws {
        let (recorder, processor) = pair()
        fake.cool = false
        let id = try await recorder.start(route: "off")
        recorder.append(speech(NoteRecorder.chunkFrames + 16_000))
        fake.cool = true
        fake.onRecognize = { [fake] in fake.onRecognize = nil; fake.expire?() }
        recorder.stop()
        await processor.drain()
        XCTAssertEqual(try library.load(id).status, .transcribing)
        XCTAssertEqual(try capture(id).chunks.map(\.transcribed), [false, false], "A result that arrives after expiry is not kept")
        XCTAssertNil(try transcript(id)); XCTAssertEqual(fake.ended, 1)
        XCTAssertNil(processor.active, "No worker is on it, so the row says it finishes later")
        processor.resume()
        await processor.drain()
        XCTAssertEqual(try library.load(id).status, .ready)
        XCTAssertEqual(try transcript(id)?.lines.count, 2)
    }
    func testResumeWhileACancelledWorkerFinishesStartsAnother() async throws {
        let (recorder, processor) = pair()
        fake.cool = false
        let id = try await recorder.start(route: "off")
        recorder.append(speech(NoteRecorder.chunkFrames + 16_000))
        fake.cool = true
        var during: UUID?
        // Background time runs out mid-chunk, and the app comes back before the cancelled worker has exited.
        fake.onRecognize = { [fake] in fake.onRecognize = nil; during = processor.active; fake.expire?(); processor.resume() }
        recorder.stop()
        await processor.drain()
        XCTAssertEqual(during, id)
        XCTAssertEqual(try library.load(id).status, .ready, "The resume was not lost")
        XCTAssertEqual(try transcript(id)?.lines.count, 2)
        XCTAssertEqual(fake.begun, 2); XCTAssertEqual(fake.ended, 2); XCTAssertNil(processor.active)
    }
    func testResumeWhileWritingIsCancelledFinishesTheNote() async throws {
        let (recorder, processor) = pair()
        fake.text = Self.long; fake.reply = Self.meeting; fake.settings.notesRoute = "onDevice"
        let id = try await recorder.start(route: "onDevice")
        recorder.append(speech(16_000))
        var during: NoteRecord.Status?
        // Background time runs out while notes are generated, and the app comes back before that worker exits.
        fake.onGenerate = { [fake] in during = try? self.library.load(id).status; fake.expire?(); processor.resume() }
        recorder.stop()
        await processor.drain()
        XCTAssertEqual(during, .writing)
        XCTAssertEqual(try library.load(id).status, .ready, "The resume was not lost")
        XCTAssertEqual(try notes(id)?.kind, "meeting"); XCTAssertNil(processor.active)
    }
    func testAppleSpeechChunkBecomesOneLine() async throws {
        XCTAssertEqual(NoteProcessor.heard(text: "  hello there ", cues: nil), .init(text: "hello there", cues: nil))
        XCTAssertEqual(NoteProcessor.heard(text: " ", cues: nil), .init(text: nil, cues: nil), "Blank is silence, not a line")
        XCTAssertEqual(NoteProcessor.heard(text: "a b", cues: [.init(text: " a", start: 0, end: 40), .init(text: " b", start: 40, end: 90)]),
                       .init(text: "a b", cues: [.init(start: 0, end: 40, text: " a"), .init(start: 40, end: 90, text: " b")]))
        let (recorder, processor) = pair()
        fake.text = "hello there"
        let id = try await recorder.start(route: "off")
        recorder.append(speech(NoteRecorder.chunkFrames + 32_000)); recorder.stop()
        await processor.drain()
        XCTAssertEqual(try transcript(id)?.lines, [
            .init(id: 1, track: 0, start: 0, end: 30_000, text: "hello there", audio: "00001.wav", offset: 0),
            .init(id: 2, track: 0, start: 30_000, end: 32_000, text: "hello there", audio: "00002.wav", offset: 0),
        ])
    }
    func testProviderRouteUsedOnlyWhenChosen() async throws {
        let keys = Keys(), credentials = CredentialStore(backend: keys)
        var settings = Settings()
        settings.cleanup.provider = "openai-compatible"; settings.cleanup.baseURL = "https://fixture.invalid"
        for route in ["onDevice", "off"] {
            settings.notesRoute = route
            do { let writer = try NoteProcessor.writer(settings, credentials: credentials); XCTAssertEqual(writer.name, "Apple Intelligence", route) }
            catch { XCTAssertEqual(error as? NoteGenerator.Failure, .noNotes, route) }
        }
        XCTAssertEqual(keys.reads, 0, "No provider is touched unless chosen")
        settings.notesRoute = "provider"
        let writer = try NoteProcessor.writer(settings, credentials: credentials)
        XCTAssertEqual(writer.name, "server default"); XCTAssertEqual(writer.windowBytes, NoteGenerator.providerWindowBytes)
        XCTAssertEqual(keys.reads, 1)
        // With notes off, a finished note never asks for a writer.
        let (recorder, processor) = pair()
        fake.text = Self.long
        let id = try await recorder.start(route: "off")
        recorder.append(speech(32_000)); recorder.stop()
        await processor.drain()
        XCTAssertEqual(fake.writers, 0); XCTAssertNil(try notes(id)); XCTAssertEqual(try library.load(id).status, .ready)
    }
    func testNotesTransportAllowsNinetySeconds() async throws {
        var seen: [TimeInterval] = []
        CleanupURLProtocol.reply = { seen.append($0.request.timeoutInterval); $0.respond(Data("{}".utf8)) }
        let configuration = { let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CleanupURLProtocol.self]; return config }
        let request = URLRequest(url: URL(string: "https://fixture.invalid/v1/messages")!, timeoutInterval: NoteModels.providerTimeout)
        _ = try await NotesHTTP(configuration: configuration).post(request)
        _ = try await CleanupHTTP(configuration: configuration).post(request)
        XCTAssertEqual(seen, [90, 15])
    }
    func testRegenerateWithKindKeepsPreviousNotes() async throws {
        let (recorder, processor) = pair()
        fake.text = Self.long; fake.reply = Self.meeting; fake.settings.notesRoute = "onDevice"
        let id = try await recorder.start(route: "onDevice")
        recorder.append(speech(32_000)); recorder.stop()
        await processor.drain()
        XCTAssertEqual(try notes(id)?.kind, "meeting")
        fake.reply = Self.lecture
        try await processor.regenerate(id: id, kind: "lecture")
        XCTAssertEqual(try notes(id)?.kind, "lecture")
        let record = try library.load(id)
        XCTAssertEqual(record.kindChosen, "lecture"); XCTAssertEqual(record.kind, "lecture"); XCTAssertEqual(record.status, .ready)
        XCTAssertTrue(try library.restorePreviousNotes(id))
        XCTAssertEqual(try notes(id)?.kind, "meeting", "The previous notes were kept")
    }
}

@MainActor final class NoteDetailTests: XCTestCase {
    private final class Fake {
        var reply = "", settings = Settings(), heard = "heard again", cool = true, dictating = false
        var hold: (@MainActor () async -> Void)?, started = false, released = false, finished = false, outcome: Error?
    }
    nonisolated private static let created: Int64 = 1_764_324_000 * 1_000_000_000 // 28 Nov 2025, 10:00 UTC
    nonisolated private static let text = String(repeating: "We agreed the granite counter stays and the quote comes by Wednesday. ", count: 2)
    nonisolated private static let lines = [
        NoteTranscript.Line(id: 1, track: 0, start: 1_000, end: 4_000, text: text, audio: "00001.wav", offset: 1_000),
        NoteTranscript.Line(id: 2, track: 0, start: 12_000, end: 15_000, text: text, audio: "00002.wav", offset: 2_000),
        NoteTranscript.Line(id: 3, track: 0, start: 16_000, end: 18_000, text: text, audio: "00002.wav", offset: 6_000),
    ]
    nonisolated private static let capture = NoteCapture(state: .stopped, chunks: [
        .init(index: 1, startMs: 0, frames: 160_000, transcribed: true, heard: .init(text: "one")),
        .init(index: 2, startMs: 10_000, frames: 160_000, transcribed: true, heard: .init(text: "two")),
    ])
    nonisolated private static func item(_ type: String, _ text: String, _ lines: [Int], owner: String? = nil) -> NoteDocument.Item {
        .init(type: type, text: text, owner: owner, due: nil, lines: lines)
    }
    nonisolated private static func document(kind: String = "meeting", route: String = "onDevice", incomplete: [NoteDocument.MissingWindow] = []) -> NoteDocument {
        NoteDocument(kind: kind, title: "Kitchen plan", sections: [
            .init(id: "summary", items: [item("prose", "Granite stays.", [1])]),
            .init(id: "decisions", items: []),
            .init(id: "actions", items: [item("task", "Send the quote", [3, 2], owner: "Ravi")]),
            .init(id: "risks", items: [item("point", "Cites a line that does not exist", [9])]),
            .init(id: "questions", items: [item("question", "Who buys the tiles? Not said.", [1, 2])]),
        ], route: route, model: "fake", generatedAt: created, dropped: 0, incompleteWindows: incomplete)
    }
    private static let lecture = #"{"kind":"lecture","title":"Kitchen talk","sections":[{"id":"ideas","items":[{"type":"point","text":"Granite stays","lines":[1]}]}]}"#
    private var root: URL!
    private var store: SessionStore!
    private let fake = Fake()
    private var library: NoteLibrary { NoteLibrary(root: root, legacyRecordingRoot: nil) }
    private var now = Date(timeIntervalSince1970: Double(created) / 1_000_000_000 + 3_600)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SessionStore(file: ProtectedFile(url: root.appendingPathComponent("session.json"), initial: { SessionEnvelope() }))
        fake.settings.notesRoute = "onDevice"
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func pair() -> (NoteRecorder, NoteProcessor) {
        let fake = fake, store = store!
        let recorder = NoteRecorder(root: root, sessions: { store }, source: .init(start: { _ in }, stop: {}), clock: { 0 }, freeSpace: { 1 << 40 })
        let processor = NoteProcessor(root: root, recorder: recorder, settings: { fake.settings },
            acquire: { _ in { _ in .init(text: fake.heard, cues: nil) } },
            writer: { _ in .init(model: { _, _ in if let hold = fake.hold { await hold() }; return fake.reply }, name: "fake", windowBytes: NoteGenerator.onDeviceWindowBytes) },
            mayTranscribe: { fake.cool },
            background: ProcessingBackgroundTime(begin: { _ in UIBackgroundTaskIdentifier(rawValue: 7) }, finish: { _ in }))
        return (recorder, processor)
    }
    private func model(_ id: UUID, _ pair: (NoteRecorder, NoteProcessor)? = nil) async -> NoteDetailModel {
        let (recorder, processor) = pair ?? self.pair()
        let fake = fake, now = now
        let model = NoteDetailModel(id: id, root: root, recorder: recorder, processor: processor, settings: { fake.settings }, now: { now },
                                    dictating: { fake.dictating })
        await model.load()
        return model
    }
    @discardableResult private func note(status: NoteRecord.Status = .ready, failedStep: String? = nil, audioKept: Bool = true, audioExpires: Int64? = nil,
                                         title: String = "Kitchen plan", continues: UUID? = nil, created: Int64 = created,
                                         lines: [NoteTranscript.Line]? = lines, gaps: [NoteTranscript.Gap] = [],
                                         document: NoteDocument? = document(), capture: NoteCapture = capture) throws -> UUID {
        let id = UUID()
        try library.create(NoteRecord(id: id, created: created, sources: [.init(label: "Microphone", kind: "microphone")], status: status,
                                      route: "onDevice", audioKept: audioKept, title: title, durationMs: 20_000, kind: document?.kind ?? "",
                                      failure: status == .failed ? "Notes couldn't be written." : nil, failedStep: failedStep,
                                      continues: continues, audioExpires: audioExpires))
        let folder = NoteRecorder.folder(root, id)
        if let lines { try library.writeTranscript(id, JSONEncoder().encode(NoteTranscript(lines: lines, gaps: gaps, approximate: false, speakers: []))) }
        if let document { try library.writeNotes(id, JSONEncoder().encode(document), keepPrevious: false) }
        try capture.save(folder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("audio"), withIntermediateDirectories: true)
        for chunk in capture.chunks {
            try NoteFiles.wav((0..<chunk.frames).map { Float(sin(Double($0) / 9)) * 0.2 }).write(to: folder.appendingPathComponent("audio/\(chunk.name)"))
        }
        return id
    }

    func testSectionsFollowKindOrderAndHideEmpty() async throws {
        let detail = await model(try note())
        XCTAssertEqual(detail.sections.map(\.id), ["summary", "actions", "questions"], "Empty sections and items without proof are hidden")
        XCTAssertEqual(detail.sections.map(\.heading), ["Summary", "Action items", "Open questions"])
        XCTAssertEqual(detail.sectionType("actions"), "task")
        XCTAssertEqual(detail.sectionType("questions"), "question")
        let thought = NoteDocument(kind: "quickThought", title: "", sections: [.init(id: "thought", items: [Self.item("prose", "Tiles later.", [1])])],
                                   route: "onDevice", model: "", generatedAt: 0, dropped: 0, incompleteWindows: [])
        let quick = await model(try note(document: thought))
        XCTAssertEqual(quick.sections.map(\.id), ["thought"]); XCTAssertNil(quick.sections[0].heading, "The prose opens a quick thought")
    }
    func testProofResolvesLineToChunkFileAndOffset() async throws {
        let detail = await model(try note())
        let task = try XCTUnwrap(detail.sections.first { $0.id == "actions" }?.items.first)
        let proof = try XCTUnwrap(detail.proof(task))
        XCTAssertEqual(proof.lines.map(\.id), [2, 3])
        XCTAssertEqual(proof.audio, "00002.wav"); XCTAssertEqual(proof.from, 2_000); XCTAssertEqual(proof.to, 8_000)
        XCTAssertEqual(proof.position.lowerBound, 0.6, accuracy: 0.001); XCTAssertEqual(proof.position.upperBound, 0.9, accuracy: 0.001)
        let question = try XCTUnwrap(detail.sections.last?.items.first)
        let across = try XCTUnwrap(detail.proof(question))
        XCTAssertEqual(across.lines.map(\.id), [1, 2], "Every cited line is shown")
        XCTAssertEqual([across.audio, "\(across.from)", "\(across.to)"], ["00001.wav", "1000", "4000"], "Playback stays inside the first line's chunk")
        XCTAssertEqual(NoteExport.clock(NoteExport.start(task, detail.starts) ?? 0), "0:12", "The time chip is the first cited line's start")
    }
    func testPauseAppearsBetweenLinesWithoutATranscriptGapOrWarning() async throws {
        var capture = Self.capture
        capture.gaps = [.init(startMs: 10_000, endMs: 10_000, pausedMs: 180_000)]
        let id = try note(status: .transcribing, lines: nil, document: nil, capture: capture)
        let (recorder, processor) = pair()
        processor.resume(); await processor.drain()
        let detail = await model(id, (recorder, processor))
        XCTAssertEqual(detail.transcript?.lines.map(\.start), [0, 10_000])
        XCTAssertEqual(detail.transcript?.gaps, [])
        XCTAssertEqual(detail.pausesBeforeLine, [2: ["Paused for 3 min"]])
        XCTAssertFalse(detail.banners.contains { $0.title.hasPrefix("Not captured") })
        XCTAssertEqual(detail.document?.sections.first?.items.first?.text, "one two")
    }
    func testPauseRowsKeepTheirOrderBeforeTheNextWordsAndSkipCallsAndTrailingSilence() async throws {
        var capture = Self.capture
        capture.chunks[0].frames = 64_000
        capture.gaps = [.init(startMs: 4_000, endMs: 10_000),
                        .init(startMs: 10_000, endMs: 10_000, pausedMs: 450),
                        .init(startMs: 10_000, endMs: 10_000, pausedMs: 65_000),
                        .init(startMs: 20_000, endMs: 20_000, pausedMs: 5_000)]
        let detail = await model(try note(capture: capture))
        XCTAssertEqual(detail.pausesBeforeLine, [2: ["Paused for 1 sec", "Paused for 1 min"]])
    }
    func testBannerTextForGapInterruptedExpiredAndIncomplete() async throws {
        let gap = await model(try note(gaps: [.init(track: 0, start: 842_000, end: 880_000)],
                                         capture: NoteCapture(state: .stopped, chunks: Self.capture.chunks, gaps: [.init(startMs: 842_000, endMs: 880_000)])))
        XCTAssertEqual(gap.banners, [.init(title: "Not captured, 14:02 to 14:40.", detail: "A call or another app interrupted the recording.", retry: false)])
        let interrupted = await model(try note(gaps: [.init(track: 0, start: 20_000, end: nil)],
                                                 capture: NoteCapture(state: .interrupted, chunks: Self.capture.chunks, gaps: [.init(startMs: 20_000, endMs: nil)])))
        XCTAssertEqual(interrupted.banners.map(\.title), [NoteRecorder.closedEarly])
        let missing = await model(try note(gaps: [.init(track: 0, start: 20_000, end: nil)]))
        XCTAssertEqual(missing.banners.map(\.title), ["Part of this recording may be missing."])
        let expired = await model(try note(audioKept: false, audioExpires: Self.created + 1))
        XCTAssertEqual(expired.banners.map(\.title), ["Audio is no longer kept. The words are still here."])
        XCTAssertTrue(expired.audioGone); XCTAssertFalse(expired.canPlay)
        let incomplete = await model(try note(document: Self.document(incomplete: [.init(start: 720_000, end: 1_080_000)])))
        XCTAssertEqual(incomplete.banners, [.init(title: "Notes are missing for 12:00 to 18:00.", detail: nil, retry: true)])
        var waitingCapture = Self.capture; waitingCapture.chunks[1].transcribed = false; waitingCapture.chunks[1].heard = nil
        let waiting = await model(try note(status: .transcribing, lines: nil, document: nil, capture: waitingCapture))
        XCTAssertEqual(waiting.banners, [.init(title: "Finishes when you open Parla.", detail: "Transcribing 1 of 2", retry: false)])
        fake.settings.notesRoute = "off"
        let off = await model(try note(document: nil))
        XCTAssertEqual(off.banners.map(\.title), ["Notes are off. Turn on notes in Settings to get a summary."])
        let silent = await model(try note(lines: [], document: nil))
        XCTAssertEqual(silent.banners.map(\.title), ["Notes are off. Turn on notes in Settings to get a summary.", "Nothing was heard in this recording."])
    }
    func testRetryOffersChunkOnlyWhenItCanBeTranscribedAgain() async throws {
        var lost = Self.capture; lost.chunks[1].heard = .init(lost: true)
        let id = try note(lines: [Self.lines[0]], gaps: [.init(track: 0, start: 10_000, end: 20_000)], capture: lost)
        let pair = pair()
        let detail = await model(id, pair)
        XCTAssertEqual(detail.retryStep, .chunks([2]))
        XCTAssertEqual(detail.banners, [.init(title: "Not captured, 0:10 to 0:20.", detail: "This part couldn't be transcribed.", retry: true)])
        fake.reply = Self.lecture
        await detail.retry(); await pair.1.drain(); await detail.load()
        XCTAssertEqual(detail.transcript?.lines.map(\.audio), ["00001.wav", "00002.wav"], "The lost chunk was transcribed again")
        XCTAssertEqual(detail.record?.status, .ready); XCTAssertEqual(detail.banners, [])
        XCTAssertFalse(try library.hasPreviousNotes(id), "A Retry never replaces notes.previous.json")

        let gone = try note(lines: [Self.lines[0]], gaps: [.init(track: 0, start: 10_000, end: 20_000)], capture: lost)
        try FileManager.default.removeItem(at: NoteRecorder.folder(root, gone).appendingPathComponent("audio/00002.wav"))
        let noAudio = await model(gone)
        XCTAssertNil(noAudio.retryStep, "Without the chunk's audio there is nothing to transcribe again")
        XCTAssertEqual(noAudio.banners.map(\.retry), [false])
        let failed = await model(try note(status: .failed, failedStep: "notes"))
        XCTAssertEqual(failed.retryStep, .notes, "Notes are written again from the transcript")
        XCTAssertEqual(failed.banners.first, .init(title: "Notes couldn't be written.", detail: nil, retry: true))
    }
    func testPlaybackUnavailableWhileRecording() async throws {
        let pair = pair()
        let detail = await model(try note(), pair)
        XCTAssertTrue(detail.canPlay); XCTAssertNil(detail.playWait)
        try await pair.0.start(route: "off")
        XCTAssertFalse(detail.canPlay, "Playback waits while any note records")
        XCTAssertEqual(detail.playWait, "Available when the recording stops.")
        pair.0.stop()
        XCTAssertTrue(detail.canPlay)
    }
    func testKindSwitchReplacesAndOffersRestore() async throws {
        let id = try note()
        let detail = await model(id)
        XCTAssertFalse(detail.hasPrevious)
        fake.reply = Self.lecture
        await detail.switchKind("lecture")
        XCTAssertEqual(detail.document?.kind, "lecture"); XCTAssertEqual(detail.record?.kindChosen, "lecture")
        XCTAssertTrue(detail.hasPrevious, "Restore previous is offered after a kind switch")
        fake.reply = "not notes"
        await detail.switchKind("meeting")
        XCTAssertTrue(detail.processor.switchFailed.contains(id)); XCTAssertTrue(detail.hasPrevious)
        await detail.restorePrevious()
        XCTAssertEqual(detail.document?.kind, "meeting"); XCTAssertEqual(detail.record?.kind, "meeting")
        XCTAssertFalse(detail.processor.switchFailed.contains(id), "A successful restore clears the failed switch")
        XCTAssertFalse(detail.banners.contains(where: \.regenerate))
        XCTAssertFalse(detail.hasPrevious, "Restore previous is single use")
        XCTAssertFalse(try library.hasPreviousNotes(id))
    }
    func testFailedKindSwitchKeepsNotesAndChoice() async throws {
        let id = try note()
        let detail = await model(id)
        fake.reply = "not notes"
        await detail.switchKind("lecture")
        XCTAssertEqual(detail.document?.kind, "meeting", "The old notes stay")
        XCTAssertEqual(detail.banners.first?.title, "Notes couldn't be written. The previous notes are kept.")
        XCTAssertEqual(try library.load(id).kindChosen, "lecture", "The choice is saved before generating, so Retry uses it")
        await detail.switchKind(nil)
        XCTAssertNil(try library.load(id).kindChosen, "Auto clears the choice")
    }
    func testTaskTickPersists() async throws {
        let id = try note()
        let detail = await model(id)
        let task = try XCTUnwrap(detail.sections.first { $0.id == "actions" }?.items.first)
        detail.toggle(task)
        XCTAssertTrue(detail.isChecked(task)); XCTAssertEqual(try library.load(id).checked, [task.id])
        let reopened = await model(id)
        XCTAssertTrue(reopened.isChecked(task))
        reopened.toggle(task)
        XCTAssertEqual(try library.load(id).checked, [])
    }
    func testShareTextMatchesNoteExport() async throws {
        let id = try note()
        let (recorder, processor) = pair()
        let fresh = NoteDetailModel(id: id, root: root, recorder: recorder, processor: processor, settings: { Settings() })
        XCTAssertFalse(fresh.canShare); XCTAssertNil(fresh.shareText, "Share waits until the note has loaded")
        let detail = await model(id)
        let record = try library.load(id)
        let transcript = NoteTranscript(lines: Self.lines, gaps: [], approximate: false, speakers: [])
        XCTAssertEqual(detail.shareText, NoteExport.markdown(record: record, document: Self.document(), transcript: transcript, device: "iPhone"))
        XCTAssertEqual(detail.copyText, NoteExport.notes(record: record, document: Self.document(), transcript: transcript, device: "iPhone"))
        XCTAssertTrue(detail.shareText?.contains("Notes written on this iPhone") == true)
        XCTAssertEqual(detail.processed, "Notes written on this iPhone")
        XCTAssertEqual(NoteExport.processed(Self.document()), "Notes written on this Mac", "The Mac's text is unchanged")
        let provider = await model(try note(document: Self.document(route: "provider")))
        XCTAssertEqual(provider.processed, "Notes written by your AI provider")
        let bare = await model(try note(document: nil))
        XCTAssertEqual(bare.processed, "Transcript only")
    }
    func testKeepAudioShowsExpiryAndExpiredAudioIsRemoved() async throws {
        let id = try note()
        let detail = await model(id)
        XCTAssertEqual(detail.audioText, "Audio kept until you delete the note")
        detail.setKeepAudio(false)
        let week: Int64 = 7 * 86_400 * 1_000_000_000
        XCTAssertEqual(try library.load(id).audioExpires, Self.created + week)
        XCTAssertEqual(detail.audioText, "Audio removed after " + NoteExport.date(Self.created + week))
        await detail.processor.removeExpiredAudio(now: Date(timeIntervalSince1970: Double(Self.created + week) / 1_000_000_000 - 1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: NoteRecorder.folder(root, id).appendingPathComponent("audio").path))
        let kept = try note(created: Self.created - week * 2)
        await detail.processor.removeExpiredAudio(now: Date(timeIntervalSince1970: Double(Self.created + week) / 1_000_000_000))
        XCTAssertFalse(FileManager.default.fileExists(atPath: NoteRecorder.folder(root, id).appendingPathComponent("audio").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: NoteRecorder.folder(root, kept).appendingPathComponent("audio").path), "Kept audio stays")
        await detail.load()
        XCTAssertTrue(detail.audioGone); XCTAssertFalse(detail.canKeep)
    }
    func testDeleteWaitsWhileProcessingAndRemovesTheFolder() async throws {
        let busy = await model(try note(status: .transcribing))
        XCTAssertFalse(busy.canDelete)
        let id = try note()
        let detail = await model(id)
        XCTAssertTrue(detail.canDelete)
        try await detail.delete()
        XCTAssertFalse(FileManager.default.fileExists(atPath: NoteRecorder.folder(root, id).path))
    }
    private func audioExists(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: NoteRecorder.folder(root, id).appendingPathComponent("audio").path) }
    private func queuedNote() throws -> UUID {
        var capture = Self.capture; capture.chunks[1].transcribed = false; capture.chunks[1].heard = nil
        return try note(status: .transcribing, audioKept: false, audioExpires: Self.created + 1, lines: nil, document: nil, capture: capture)
    }
    func testPlaybackWaitsForDictationBeforeAndAfterTheRead() async throws {
        let detail = await model(try note())
        fake.dictating = true
        XCTAssertFalse(detail.canPlay); XCTAssertEqual(detail.playWait, "Available when the current dictation finishes.")
        detail.play(Self.lines[0])
        XCTAssertNil(detail.playing, "Refused before starting")
        fake.dictating = false
        XCTAssertTrue(detail.canPlay); XCTAssertNil(detail.playWait)
        detail.play(Self.lines[0])
        XCTAssertEqual(detail.playing, "line-1")
        fake.dictating = true // a dictation takes the session while the chunk is read
        var tries = 0
        while detail.playing != nil, tries < 200 { tries += 1; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(detail.playing, "Refused after the read")
    }
    func testRetryStartedAfterTheExpirySnapshotKeepsItsAudio() async throws {
        var lost = Self.capture; lost.chunks[1].heard = .init(lost: true)
        let id = try note(audioKept: false, audioExpires: Self.created + 1, lines: [Self.lines[0]], gaps: [.init(track: 0, start: 10_000, end: 20_000)], capture: lost)
        let pair = pair()
        let detail = await model(id, pair)
        let snapshot = NoteProcessor.expiredAudio(root: root, at: Self.created + 2)
        XCTAssertEqual(snapshot.map(\.id), [id])
        fake.cool = false // the worker has not reached the note yet
        await detail.retry()
        XCTAssertFalse(pair.1.claimed(id))
        pair.1.removeExpiredAudio(snapshot)
        XCTAssertTrue(audioExists(id), "The Retry started after the snapshot wins")
        fake.cool = true; pair.1.kick(); await pair.1.drain()
        XCTAssertEqual(try NoteCapture.load(NoteRecorder.folder(root, id)).chunks[1].heard?.text, "heard again")
    }
    func testKeepTurnedOnAfterTheExpirySnapshotKeepsAudio() async throws {
        let week: Int64 = 7 * 86_400 * 1_000_000_000
        let id = try note(audioKept: false, audioExpires: Self.created + week)
        let pair = pair()
        let detail = await model(id, pair)
        let snapshot = NoteProcessor.expiredAudio(root: root, at: Self.created + week)
        XCTAssertEqual(snapshot.map(\.id), [id])
        detail.setKeepAudio(true)
        pair.1.removeExpiredAudio(snapshot)
        XCTAssertTrue(audioExists(id), "Keep turned on after the snapshot wins")
    }
    func testIdleQueuedNoteExpires() async throws {
        let id = try queuedNote()
        let (_, processor) = pair()
        fake.cool = false; processor.resume(); await processor.drain()
        XCTAssertEqual(processor.pending, [id]); XCTAssertFalse(processor.claimed(id))
        await processor.removeExpiredAudio(now: now)
        XCTAssertFalse(audioExists(id), "Queued but idle is not claimed")
    }
    func testProcessingExpiredAudioFinishesTheNote() async throws {
        let id = try queuedNote()
        let (_, processor) = pair()
        fake.settings.notesRoute = "off"; fake.cool = false
        processor.resume(); await processor.drain()
        await processor.removeExpiredAudio(now: now)
        fake.cool = true; processor.kick(); await processor.drain()
        XCTAssertEqual(try library.load(id).status, .ready)
        let transcript = try XCTUnwrap(try library.readTranscript(id).map { try JSONDecoder().decode(NoteTranscript.self, from: $0) })
        XCTAssertEqual(transcript.lines.map(\.text), ["one"], "What was heard before expiry stays")
        XCTAssertEqual(transcript.gaps.map(\.start), [10_000], "The expired chunk is a lost gap")
    }
    func testDeleteCancelsAKindSwitchAndWaitsForIt() async throws {
        let id = try note()
        let (_, processor) = pair()
        let fake = fake
        fake.reply = Self.lecture
        fake.hold = { fake.started = true; while !Task.isCancelled && !fake.released { try? await Task.sleep(for: .milliseconds(5)) } }
        let switching = Task { do { try await processor.regenerate(id: id, kind: "lecture") } catch { fake.outcome = error }; fake.finished = true }
        while !fake.started { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(processor.claimed(id)); XCTAssertTrue(processor.regenerating(id))
        try await processor.delete(id)
        XCTAssertTrue(fake.finished, "Delete waited for the kind switch")
        XCTAssertTrue(fake.outcome is CancellationError, "The kind switch was cancelled")
        fake.released = true; await switching.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: NoteRecorder.folder(root, id).path), "Nothing was written after the delete")
        XCTAssertFalse(processor.claimed(id))
    }
    /// Holds a kind switch on `id` until `fake.released`.
    private func holdSwitch(_ id: UUID, _ processor: NoteProcessor) async throws -> Task<Void, Never> {
        let fake = fake
        fake.reply = Self.lecture
        fake.hold = { fake.started = true; while !Task.isCancelled && !fake.released { try? await Task.sleep(for: .milliseconds(5)) } }
        let switching = Task { _ = try? await processor.regenerate(id: id, kind: "lecture") }
        while !fake.started { try await Task.sleep(for: .milliseconds(5)) }
        return switching
    }
    func testOverdueAudioGoesWhenTheKindSwitchHoldingItEnds() async throws {
        let id = try note(audioKept: false, audioExpires: Self.created + 1)
        let (_, processor) = pair()
        let switching = try await holdSwitch(id, processor)
        await processor.removeExpiredAudio(now: now)
        XCTAssertTrue(audioExists(id), "The sweep skips a claimed note")
        fake.released = true; await switching.value
        XCTAssertFalse(processor.claimed(id))
        XCTAssertFalse(audioExists(id), "Released with its audio overdue, so it goes at once")
    }
    func testRetryDuringAKindSwitchWaitsAndChangesNothing() async throws {
        var lost = Self.capture; lost.chunks[1].heard = .init(lost: true)
        let id = try note(capture: lost) // the whole transcript, so the kind switch reaches the model
        let pair = pair()
        let detail = await model(id, pair)
        let switching = try await holdSwitch(id, pair.1)
        let record = try library.load(id), capture = try NoteCapture.load(NoteRecorder.folder(root, id))
        XCTAssertTrue(detail.canRetry, "Retry stays tappable so it can say why it waits")
        XCTAssertEqual(pair.1.retry(id), .wait)
        await detail.retry()
        XCTAssertEqual(detail.message, "Available when the current note finishes.")
        XCTAssertEqual(try library.load(id), record); XCTAssertEqual(try NoteCapture.load(NoteRecorder.folder(root, id)), capture)
        XCTAssertEqual(pair.1.pending, [])
        fake.released = true; await switching.value; fake.hold = nil
        detail.message = nil; await detail.load()
        await detail.retry(); await pair.1.drain(); await detail.load()
        XCTAssertNil(detail.message)
        XCTAssertEqual(try NoteCapture.load(NoteRecorder.folder(root, id)).chunks[1].heard?.text, "heard again", "After the switch, Retry runs")
    }
    func testReadInFlightDoesNotUndoATick() async throws {
        let detail = await model(try note())
        let task = try XCTUnwrap(detail.sections.first { $0.id == "actions" }?.items.first)
        let reading = Task { await detail.load() }
        await Task.yield() // the read has started from the file as it was
        detail.toggle(task)
        await reading.value
        XCTAssertTrue(detail.isChecked(task), "The older read was discarded")
    }
    func testFailedKindSwitchOnAReadyNoteOffersRetryWithTheSavedChoice() async throws {
        let id = try note()
        let pair = pair()
        let detail = await model(id, pair)
        fake.reply = "not notes"
        await detail.switchKind("lecture")
        let banner = NoteDetailModel.Banner(title: "Notes couldn't be written. The previous notes are kept.", detail: nil, retry: true, regenerate: true)
        XCTAssertEqual(detail.banners, [banner]); XCTAssertNil(detail.message); XCTAssertTrue(detail.canRetrySwitch)
        let reopened = await model(id, pair)
        XCTAssertEqual(reopened.banners, [banner], "The banner stays")
        fake.reply = Self.lecture
        await reopened.retrySwitch()
        XCTAssertEqual(reopened.document?.kind, "lecture"); XCTAssertEqual(reopened.record?.kindChosen, "lecture")
        XCTAssertEqual(reopened.banners, [])
    }
    func testKeepOffPastSevenDaysRemovesTheRecordingNow() async throws {
        let young = await model(try note())
        XCTAssertFalse(young.keepOffRemovesNow, "A younger note shows its expiry date instead")
        let id = try note(created: Self.created - 8 * 86_400 * 1_000_000_000)
        let old = await model(id)
        XCTAssertTrue(old.keepOffRemovesNow)
        old.setKeepAudio(false)
        var tries = 0
        while audioExists(id), tries < 200 { tries += 1; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(audioExists(id)); XCTAssertEqual(old.audioText, "Audio is no longer kept")
    }
    func testLinkedPartsShowTogether() async throws {
        let first = try note()
        let second = try note(title: "", continues: first, created: Self.created + 1)
        let detail = await model(second)
        XCTAssertEqual(detail.parts, [first, second])
        XCTAssertEqual(detail.title, "Kitchen plan, part 2")
    }
    func testSettingsRouteDefaultsAndProviderLabel() {
        var settings = Settings()
        XCTAssertEqual(settings.notesRoute, LocalCleanupNative.availability([]) == nil ? "onDevice" : "off", "Unset follows Apple Intelligence")
        settings.notesRoute = "provider"
        XCTAssertEqual(NotesSettings.provider(settings), "Anthropic")
        XCTAssertEqual(NotesSettings.detail(settings, onDevice: true), "Sends the transcript text to Anthropic. Audio stays on this iPhone.")
        settings.cleanup.provider = "openai-compatible"
        XCTAssertEqual(NotesSettings.provider(settings), "OpenAI or compatible service")
        settings.cleanup.provider = "apple-intelligence"
        XCTAssertEqual(NotesSettings.provider(settings), "your Cleanup provider")
        settings.notesRoute = "onDevice"
        XCTAssertNil(NotesSettings.detail(settings, onDevice: true))
        XCTAssertEqual(NotesSettings.detail(settings, onDevice: false), "Apple Intelligence isn't available on this iPhone, so notes can't be written here.")
        settings.notesRoute = "off"
        XCTAssertNil(NotesSettings.detail(settings, onDevice: true))
    }
}
