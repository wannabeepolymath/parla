import XCTest
import ApplicationServices
@testable import Parla
@testable import ParlaCore

/// Synthetic AX field: the production reader/worker and timeout/reference logic
/// run unchanged. No real app, permission request, clipboard or provider is used.
final class SyntheticSurroundingAX: SurroundingAXAPI, @unchecked Sendable {
    enum Element: Equatable { case app, window, field, otherField }
    let lock = NSLock()
    var units = Array("Existing document context.".utf16)
    var caret: Int? = nil
    var role = "AXTextArea", subrole: String? = nil
    var bundle = "test.editor", field = Element.field
    var secure = false, editable = true
    var time: TimeInterval = 0
    var timeouts: [(Element, Float)] = [], requests: [NSRange] = []
    var onText: () -> Void = {}
    func focusedApplication() -> Element? { .app }
    func trusted() -> Bool { true }
    func secureInput() -> Bool { secure }
    func timeout(_ element: Element, seconds: Float) throws {
        XCTAssertGreaterThan(seconds, 0); XCTAssertLessThanOrEqual(seconds, 0.1)
        lock.withLock { timeouts.append((element, seconds)) }
    }
    func attribute(_ element: Element, _ name: String) throws -> SurroundingAXValue<Element>? {
        switch (element, name) {
        case (.app, kAXFocusedUIElementAttribute): return .element(field)
        case (.app, kAXFocusedWindowAttribute): return .element(.window)
        case (.field, kAXWindowAttribute), (.otherField, kAXWindowAttribute): return .element(.window)
        case (.field, kAXRoleAttribute), (.otherField, kAXRoleAttribute): return .string(role)
        case (.field, kAXSubroleAttribute), (.otherField, kAXSubroleAttribute): return subrole.map { .string($0) }
        case (.field, kAXSelectedTextRangeAttribute), (.otherField, kAXSelectedTextRangeAttribute): return .range(NSRange(location: caret ?? units.count, length: 0))
        case (.field, kAXNumberOfCharactersAttribute), (.otherField, kAXNumberOfCharactersAttribute): return .integer(units.count)
        default: XCTFail("Unexpected AX attribute: \(name)"); throw SurroundingTextFailure.refused
        }
    }
    func settable(_ element: Element) throws -> Bool { editable }
    func pid(_ element: Element) throws -> Int32 { 123 }
    func bundleID(_ pid: Int32) -> String? { bundle }
    func same(_ a: Element, _ b: Element) -> Bool { a == b }
    func text(_ element: Element, range: NSRange) throws -> [UInt16] {
        lock.withLock { requests.append(range) }
        let result = Array(units[range.location..<NSMaxRange(range)])
        onText()
        return result
    }
    var port: SurroundingTextPort { .usingAX(now: { self.lock.withLock { self.time } }) { self } }
}

final class NativeSurroundingTextTests: XCTestCase {
    private func open(_ api: SyntheticSurroundingAX, target: String = "test.editor") throws -> SurroundingTextOperation {
        try XCTUnwrap(api.port.open(UUID(), target))
    }
    @MainActor private func read(_ operation: SurroundingTextOperation) async throws -> SurroundingTextResponse {
        let observed = try await operation.proof(admit: { 1 })
        let field = try XCTUnwrap(observed)
        let read = try operation.issue(field, range: field.request, admit: { 1 })
        return try await read.value()
    }
    @MainActor func testNativeTimeoutRejectsLateReturnAndSetsEachReferenceTimeout() async throws {
        let good = SyntheticSurroundingAX(), success = try open(good)
        _ = try await read(success); await success.finishAndWaitForExit()
        XCTAssertTrue([SyntheticSurroundingAX.Element.app, .field, .window].allSatisfy { element in good.timeouts.contains { $0.0 == element } })
        let api = SyntheticSurroundingAX(), operation = try open(api)
        api.onText = { api.lock.withLock { api.time = 1 } }
        do { _ = try await read(operation); XCTFail("Deadline equality must refuse") } catch {}
        await operation.finishAndWaitForExit()
        XCTAssertEqual(api.requests.count, 1)
    }
    @MainActor func testNativeCaretOrFieldChangeDuringReadRefuses() async throws {
        let good = SyntheticSurroundingAX(), success = try open(good)
        _ = try await read(success); await success.finishAndWaitForExit()
        for moveField in [false, true] {
            let api = SyntheticSurroundingAX(), operation = try open(api)
            api.onText = { if moveField { api.field = .otherField } else { api.caret = 1 } }
            do { _ = try await read(operation); XCTFail("Changed destination accepted") } catch {}
            await operation.finishAndWaitForExit()
            XCTAssertEqual(api.requests.count, 1)
        }
    }
    @MainActor func testNativeSecurePasswordTerminalAndUnknownFieldsNeverReadText() async throws {
        let good = SyntheticSurroundingAX(), success = try open(good)
        _ = try await read(success); await success.finishAndWaitForExit()
        for kind in ["secure-input", "secure-field", "password-manager", "password-manager-dotted", "terminal", "integrated-terminal", "unknown"] {
            let api = SyntheticSurroundingAX()
            switch kind {
            case "secure-input": api.secure = true
            case "secure-field": api.subrole = "AXSecureTextField"
            case "password-manager": api.bundle = "com.agilebits.onepassword7"
            case "password-manager-dotted": api.bundle = "example.proton.pass"
            case "terminal": api.bundle = "com.apple.Terminal"
            case "integrated-terminal": api.bundle = "com.microsoft.VSCode"
            default: api.role = "AXUnknown"
            }
            let operation = try open(api, target: api.bundle)
            let field = try await operation.proof(admit: { 1 })
            XCTAssertNil(field, kind); XCTAssertTrue(api.requests.isEmpty, kind)
            await operation.finishAndWaitForExit()
        }
    }
    @MainActor func testNativeOversizeWindowTrimsAndChecksCaretUnicodeBoundary() async throws {
        let api = SyntheticSurroundingAX()
        api.units = Array((String(repeating: "old ", count: 1000) + " final words here").utf16)
        let operation = try open(api), response = try await read(operation)
        let prefix = try XCTUnwrap(try response.prefix(expected: response.field))
        let prompt = PromptBuilder.user(transcript: "new speech", context: {
            var context = CleanupContext(dictionary: [], snippets: [:], appName: nil); context.precedingText = prefix; return context
        }())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? [String: String])
        let text = try XCTUnwrap(json["preceding_text"])
        XCTAssertLessThanOrEqual(text.utf16.count, 256); XCTAssertLessThanOrEqual(text.utf8.count, 1024)
        XCTAssertTrue(text.hasSuffix("final words here")); XCTAssertEqual(api.requests, [NSRange(location: api.units.count - 512, length: 512)])
        await operation.finishAndWaitForExit()
        let middle = SyntheticSurroundingAX(); middle.units = Array("hello world".utf16); middle.caret = 5
        let middleOperation = try open(middle), middleResponse = try await read(middleOperation)
        XCTAssertNotNil(try middleResponse.prefix(expected: middleResponse.field))
        XCTAssertEqual(middle.requests, [NSRange(location: 0, length: 5), NSRange(location: 5, length: 2)])
        await middleOperation.finishAndWaitForExit()
        let split = SyntheticSurroundingAX(); split.units = Array("a\u{0301} tail".utf16); split.caret = 1
        let splitOperation = try open(split)
        do { _ = try await read(splitOperation); XCTFail("Split grapheme accepted") } catch {}
        await splitOperation.finishAndWaitForExit()
    }
    @MainActor func testNativeCancellationDrainsHeldReadBeforeScopeExit() async throws {
        let api = SyntheticSurroundingAX(), operation = try open(api)
        let entered = expectation(description: "Native range read entered"), exited = expectation(description: "Owned worker exited")
        let earlyExit = expectation(description: "No caller exit before worker release"); earlyExit.isInverted = true
        let gate = DispatchSemaphore(value: 0)
        api.onText = { entered.fulfill(); gate.wait() }
        let observed = try await operation.proof(admit: { 1 })
        let field = try XCTUnwrap(observed)
        let handle = try operation.issue(field, range: field.request, admit: { 1 })
        let state = B26NativeDrainState()
        let task = Task {
            do { _ = try await handle.value(); XCTFail("Canceled read accepted") } catch {}
            await operation.finishAndWaitForExit()
            if !state.released { earlyExit.fulfill() }
            state.finished = true; exited.fulfill()
        }
        await fulfillment(of: [entered], timeout: 2)
        task.cancel(); operation.cancel()
        await fulfillment(of: [earlyExit], timeout: 0.05)
        XCTAssertFalse(state.finished)
        state.released = true; gate.signal()
        await fulfillment(of: [exited], timeout: 2); await task.value
        XCTAssertTrue(state.finished)
        do { _ = try await operation.proof(admit: { 1 }); XCTFail("Closed scope reopened") } catch {}
    }
    @MainActor func testNativeContextNeverReachesHistoryDiagnosticsOrOrdinaryRequest() async throws {
        let d = try B26AppDocument(), r = try B26AppRig(d), session = try r.start()
        let api = SyntheticSurroundingAX(), http = B26AppHTTP()
        let sentinel = "PRIVATE_EXISTING_DOCUMENT_SENTINEL"
        api.units = Array(sentinel.utf16); http.text = "Cleaned dictated speech."
        await r.work(session, field: B26AppField(), http: http, port: api.port).value
        XCTAssertEqual(http.resumed, 1); XCTAssertEqual(r.categories, 0)
        XCTAssertTrue(String(decoding: try XCTUnwrap(http.requests.first?.httpBody), as: UTF8.self).contains(sentinel))
        XCTAssertEqual(r.posted, ["Cleaned dictated speech."])
        XCTAssertFalse(String(decoding: d.historyBytes, as: UTF8.self).contains(sentinel))
        XCTAssertNil(d.history.entries.first?.cleaned); XCTAssertEqual(d.history.entries.first?.raw, r.raw)
        let receipt = r.diagnostics.snapshot()
        XCTAssertFalse(receipt.records.isEmpty)
        let diagnostic = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        XCTAssertFalse(diagnostic.contains(sentinel)); XCTAssertFalse(r.logs.joined().contains(sentinel))
        XCTAssertTrue(r.learned.isEmpty)
        let ordinary = try B26AppDocument(), baseline = try B26AppRig(ordinary), unreviewed = try baseline.start(reviewed: false)
        let unread = SyntheticSurroundingAX(), unusedHTTP = B26AppHTTP()
        unread.units = Array(sentinel.utf16)
        await baseline.work(unreviewed, field: B26AppField(), http: unusedHTTP, port: unread.port).value
        XCTAssertTrue(unread.requests.isEmpty); XCTAssertEqual(unusedHTTP.constructed, 0); XCTAssertEqual(baseline.categories, 1)
        XCTAssertFalse(String(decoding: try XCTUnwrap(baseline.categoryBodies.first), as: UTF8.self).contains(sentinel))
    }
    @MainActor func testLocalDefaultUsesNativeContextWithoutCloudOrCredentialAccess() async throws {
        let d = try B26AppDocument(provider: "apple-intelligence")
        try d.patch { root in
            var cleanup = root["cleanup"] as! [String: Any]; cleanup["localSourceLocale"] = "en"; root["cleanup"] = cleanup
            root["profiles"] = [] // The default must work without creating an app profile.
        }
        let r = try B26AppRig(d), session = try r.start(reviewed: false)
        XCTAssertNotNil(session.surroundingTextGrant)
        let api = SyntheticSurroundingAX(), http = B26AppHTTP()
        api.units = Array("PRIVATE_LOCAL_DOCUMENT_CONTEXT".utf16)
        r.raw = "Please review the complete proposal before the meeting tomorrow"
        let state = B26LocalPromptState()
        let runtime = LocalCleanupRuntime(availability: { _ in nil }, language: { _ in ["en": 0.99] }, generate: { prompt, attempted in
            try attempted(); state.prompts.append(prompt)
            return "Please review the complete proposal before the meeting tomorrow."
        }, now: { 100 }, sleep: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) }, appLocale: { "en" })
        await r.work(session, field: B26AppField(), http: http, port: api.port, localRuntime: runtime).value
        XCTAssertEqual(state.prompts.count, 1)
        XCTAssertTrue(state.prompts.first?.user.contains("PRIVATE_LOCAL_DOCUMENT_CONTEXT") == true)
        XCTAssertEqual(http.constructed, 0); XCTAssertEqual(r.categories, 0); XCTAssertEqual(d.backend.reads, 0)
        XCTAssertEqual(r.posted, ["Please review the complete proposal before the meeting tomorrow."])
        XCTAssertNil(d.history.entries.first?.cleaned)
        XCTAssertFalse(String(decoding: d.historyBytes, as: UTF8.self).contains("PRIVATE_LOCAL_DOCUMENT_CONTEXT"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(r.diagnostics.snapshot()), as: UTF8.self).contains("PRIVATE_LOCAL_DOCUMENT_CONTEXT"))
    }

}
@MainActor private final class B26NativeDrainState { var finished = false, released = false }

private final class B26LocalPromptState: @unchecked Sendable { var prompts: [LocalCleanupPrompt] = [] }

/// Window Server order and ScreenCaptureKit order deliberately differ. Only the
/// matched source can read pixels. The fake returns lines instead of an image.
private final class SyntheticScreen {
    var front: ScreenVocabulary.Front
    var sources: [(id: UInt32, pid: Int32)] = [(42, 7), (41, 7)]
    var permitted = true, handlesHTTPS = false
    var focus = Inserter.FocusTarget.editable, secureInput = false
    var lines = ["Meeting with Kaelith"]
    var duringLookup: (SyntheticScreen) -> Void = { _ in }
    var duringRead: (SyntheticScreen) async -> Void = { _ in }
    let clock = B21Clock()
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    var reads: [String] { calls.filter { $0.hasPrefix("read ") } }
    private func record(_ name: String) {
        if ["front", "lookup"].contains(name) || name.hasPrefix("read ") { XCTAssertFalse(Thread.isMainThread, name) }
        lock.withLock { log.append(name) }
    }
    init() {
        let frame = CGRect(x: 64, y: 100, width: 840, height: 600)
        front = .init(bundle: "com.apple.Notes", pid: 7, focusedFrame: frame, windows: [
            .init(id: 40, pid: 7, frame: frame, layer: 3),
            .init(id: 41, pid: 7, frame: frame),
            .init(id: 42, pid: 7, frame: frame.offsetBy(dx: 50, dy: 0))])
    }
    var port: ScreenVocabulary.Port {
        .init(hasPermission: { self.record("check"); return self.permitted },
              requestPermission: { self.record("request"); self.permitted = true; return true },
              security: { self.record("security"); return (self.focus, self.secureInput) },
              front: { self.record("front"); return self.front },
              opensHTTPS: { self.record("https"); return self.handlesHTTPS && $0 == self.front.bundle },
              shareable: {
                  self.record("lookup"); self.duringLookup(self)
                  return self.sources.map { source in
                      .init(id: source.id, pid: source.pid) {
                          self.record("read \(source.id)"); await self.duringRead(self); return self.lines
                      }
                  }
              }, known: { $0 == "Meeting" }, now: { self.clock.now })
    }
}

@MainActor private final class WindowDictation {
    let rig = AutomationRig(), screen = SyntheticScreen(), whisper = FoundationNativeProbe()
    lazy var vocabulary = ScreenVocabulary(port: screen.port)
    lazy var factory = whisper.factory()
    var job: Task<Void, Never>?
    var resident: RecognitionResident?
    var cleanup: [URLRequest] = []
    init(enabled: Bool = true, engine: RecognitionEngine = .whisper) {
        rig.settings.screenVocabularyEnabled = enabled
        rig.settings.whisperModelPath = "/owned/ggml-base.bin"
        rig.settings.recognitionEngine = engine; rig.settings.appleSpeechLocale = "en-US"
        rig.settings.cloudTranscription.consentedHost = "api.groq.com"
        rig.settings.dictionary = ["Sinead", "Parla"]
        rig.beforeEffect = { [weak self] effect in
            guard let self, let work = self.vocabulary.observe(effect) else { return }
            guard case .captureAcknowledged = effect else { return XCTFail("Started outside acknowledgement") }
            self.job = work
        }
    }
    func start() throws -> DictationSession.Session {
        job = nil; rig.keyboard()
        guard case .recording(let session) = rig.machine.state else { return try XCTUnwrap(nil, "Expected recording") }
        XCTAssertEqual(session.recognition.selection.engine, rig.settings.recognitionEngine)
        return session
    }
    func acquire(_ s: DictationSession.Session) async throws -> RecognitionHandle {
        let handle = try await RecognitionAcquisition.acquire(request: s.recognition, resident: resident,
            factory: factory, operation: s.operation, capture: s.operation.id)
        resident = handle.resident
        return handle
    }
    func finish(_ s: DictationSession.Session, using prepared: RecognitionHandle? = nil, window: StreamWindow? = nil) async throws {
        if rig.machine.isCapturing { rig.send(.stopRequested) }
        let handle: RecognitionHandle
        if let prepared { handle = prepared } else { handle = try await acquire(s) }
        let factory = self.factory, rig = self.rig
        let samples = [Float](repeating: 0.2, count: (window?.cutSample ?? 0) + 8_000)
        let http = B21AppHTTP { request in
            await MainActor.run { self.cleanup.append(request) }
            return b21Response(request, status: 200, text: "Native original.")
        }
        await DictationProcessing.final(operation: s.operation, samples: samples, window: window, prepare: { handle }, fallback: {
            guard let request = s.recognitionFallback else { return nil }
            return try? await RecognitionAcquisition.acquire(request: request, resident: nil, factory: factory,
                operation: s.operation, capture: s.operation.id)
        }, recognized: { _, raw in
            await MainActor.run {
                rig.send(.transcribed(s, raw: raw, probe: .init(focus: .editable, bundleID: "com.apple.Notes", deferInsertionUntilClean: true)))
                defer { rig.pending = nil }; return rig.pending
            }
        }, clean: { context in
            await Pipeline(outputSettings: context.0.effectiveSettings, bundleID: context.1.bundleID) { _ in
                OpenAICompatClient(baseURL: "https://cleanup.test/v1", apiKey: nil, model: "test", http: http, usage: { _, _, _ in })
            }.clean(transcript: context.1.raw)
        }, completed: { context, text, failure in
            await MainActor.run { rig.send(.cleanReady(context.0, context.1, text: text, failure: failure, focus: .editable)) }
        })
        s.operation.finish(); rig.send(.operationFinished(s.operation))
        XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
    }
}

final class ScreenVocabularyTests: XCTestCase {
    @MainActor func testPermissionRequestOnlyOnEnabling() {
        let d = WindowDictation(enabled: false)
        d.screen.permitted = false
        d.vocabulary.setEnabled(true, in: &d.rig.settings)
        XCTAssertTrue(d.rig.settings.screenVocabularyEnabled)
        XCTAssertEqual(d.screen.calls.filter { $0 == "request" }.count, 1)
        d.vocabulary.setEnabled(true, in: &d.rig.settings) // already granted
        d.screen.permitted = false
        d.vocabulary.setEnabled(false, in: &d.rig.settings)
        XCTAssertFalse(d.rig.settings.screenVocabularyEnabled)
        XCTAssertEqual(d.screen.calls.filter { $0 == "request" }.count, 1)
        XCTAssertFalse(d.screen.calls.contains("front"))
    }

    @MainActor func testWindowReadNeedsWhisperInBothGlobalAndAppSettings() async throws {
        let pairs: [(RecognitionEngine, RecognitionEngine)] = [(.appleSpeech, .whisper), (.whisper, .appleSpeech), (.whisper, .whisper)]
        for (main, chosen) in pairs {
            let d = WindowDictation(engine: main)
            var profile = DictationProfile()
            profile.name = "Notes"; profile.target = "com.apple.Notes"; profile.recognitionEngine = chosen
            d.rig.settings.profiles = [profile]
            d.rig.send(.startDictation(settings: d.rig.settings, cleanupConfigured: false, live: false,
                                       recognitionDestination: .init(bundleID: profile.target)))
            let s = try XCTUnwrap(d.rig.accepted)
            XCTAssertEqual(s.recognition.selection.engine, chosen)
            await d.job?.value
            if main == .whisper && chosen == .whisper { XCTAssertEqual(s.operation.temporaryTerms, ["Kaelith"]) }
            else { XCTAssertTrue(d.screen.calls.isEmpty) }
        }
    }

    @MainActor func testRevokedOrExpiredLookupSkipsTheNextStep() async {
        for phase in ["before", "front", "lookup", "cancel", "valid"] {
            let d = WindowDictation(), screen = d.screen
            let s = DictationSession.Session(gen: 1, mode: .dictation, settings: d.rig.settings, cleanupConfigured: false)
            var port = screen.port
            if phase == "before" { s.operation.revoke() }
            if phase == "front" { port.front = { screen.clock.set(2); return screen.front } }
            if phase == "lookup" { d.screen.duringLookup = { _ in s.operation.revoke() } }
            if phase == "cancel" { d.screen.duringLookup = { _ in withUnsafeCurrentTask { $0?.cancel() } } }
            let reader = ScreenVocabulary(port: port)
            await reader.observe(.captureAcknowledged(s))?.value
            if phase == "before" { XCTAssertTrue(d.screen.calls.isEmpty) }
            if phase == "front" { XCTAssertFalse(d.screen.calls.contains("lookup")) }
            XCTAssertEqual(d.screen.reads, phase == "valid" ? ["read 41"] : [], phase)
        }
    }

    @MainActor func testRecordingEndsBeforeLateWritesAndCancelsWork() async throws {
        for end in ["stop", "owned", "abort", "next"] {
            let d = WindowDictation(), release = RecognitionTestLatch()
            let entered = expectation(description: "read started")
            d.screen.duringRead = { _ in entered.fulfill(); await release.wait() }
            let s = try d.start(), job = try XCTUnwrap(d.job)
            await fulfillment(of: [entered], timeout: 4)
            switch end {
            case "stop": d.vocabulary.observe(.stopCapture(discard: false))
            case "owned": d.vocabulary.observe(.stopOwnedCapture(generation: s.gen, discard: true))
            case "abort": d.vocabulary.observe(.abortOperation(s.operation))
            default:
                let next = DictationSession.Session(gen: s.gen + 1, mode: .dictation, settings: d.rig.settings, cleanupConfigured: false)
                d.vocabulary.observe(.captureAccepted(next))
            }
            XCTAssertTrue(job.isCancelled, end)
            s.operation.acceptTemporaryTerms(["Late"])
            XCTAssertTrue(s.operation.temporaryTerms.isEmpty, end)
            release.signal(); await job.value
        }
    }

    @MainActor func testStalledRecognizerGetsCancellationAtTheDeadline() async throws {
        let d = WindowDictation(), release = RecognitionTestLatch()
        let canceled = expectation(description: "recognizer canceled")
        d.screen.duringRead = { _ in
            await withTaskCancellationHandler { await release.wait() } onCancel: { canceled.fulfill() }
        }
        let start = ProcessInfo.processInfo.systemUptime
        let s = try d.start()
        await fulfillment(of: [canceled], timeout: 6)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 1.9)
        release.signal(); await d.job?.value
        XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
    }

    func testCompletionAndRevocationIndependentlySealTemporaryWords() {
        for complete in [false, true] {
            let operation = PendingOperation(name: "Dictation")
            operation.acceptTemporaryTerms(["Sinead"])
            XCTAssertEqual(operation.temporaryTerms, ["Sinead"])
            if complete { operation.finish() } else { operation.revoke() }
            operation.acceptTemporaryTerms(["Kaelith"])
            XCTAssertTrue(operation.temporaryTerms.isEmpty)
        }
    }

    @MainActor func testStoppedReaderReleasesItsOperation() async {
        let d = WindowDictation()
        weak var pending: PendingOperation?
        do {
            let s = DictationSession.Session(gen: 1, mode: .dictation, settings: d.rig.settings, cleanupConfigured: false)
            pending = s.operation
            await d.vocabulary.observe(.captureAcknowledged(s))?.value
            XCTAssertEqual(s.operation.temporaryTerms, ["Kaelith"])
        }
        d.vocabulary.observe(.stopCapture(discard: false))
        XCTAssertNil(pending)
    }

    @MainActor func testNoWorkUntilAcknowledgedAndOnlyTheFrontNotesWindowReachesWhisper() async throws {
        let d = WindowDictation()
        d.rig.settings.outputMode = .cleanup; d.rig.settings.cleanupEnabled = true
        d.screen.duringLookup = { _ in XCTAssertEqual(Task.basePriority, .utility) }
        d.rig.acknowledge = false; d.rig.keyboard()
        XCTAssertNil(d.job); XCTAssertTrue(d.screen.calls.isEmpty)
        d.rig.send(.recorderStarted(gen: d.rig.machine.gen))
        guard case .recording(let s) = d.rig.machine.state else { return XCTFail("Expected recording") }
        await (try XCTUnwrap(d.job)).value
        XCTAssertEqual(d.screen.reads, ["read 41"])
        XCTAssertTrue(d.screen.calls.contains("check")); XCTAssertFalse(d.screen.calls.contains("request"))
        XCTAssertEqual(s.operation.temporaryTerms, ["Kaelith"])
        try await d.finish(s)
        XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla, Kaelith"])
        XCTAssertEqual(s.recognition, RecognitionRequest(settings: d.rig.settings))
        XCTAssertEqual(d.rig.history, ["Native original."])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(d.rig.diagnostic.snapshot()), as: UTF8.self).contains("Kaelith"))
    }

    @MainActor func testOffPreservesWhisperAndBothModesSendTheSameCleanupRequest() async throws {
        var requests: [URLRequest] = []
        for enabled in [false, true] {
            let d = WindowDictation(enabled: enabled)
            d.rig.settings.outputMode = .cleanup; d.rig.settings.cleanupEnabled = true
            let s = try d.start(); await d.job?.value; try await d.finish(s)
            if !enabled { XCTAssertTrue(d.screen.calls.isEmpty); XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla"]) }
            XCTAssertEqual(d.cleanup.count, 1); requests.append(try XCTUnwrap(d.cleanup.first))
            XCTAssertEqual(d.rig.history, ["Native original."])
        }
        let body = try XCTUnwrap(requests[0].httpBody)
        XCTAssertNotNil(body.range(of: Data("Sinead".utf8))); XCTAssertNil(body.range(of: Data("Kaelith".utf8)))
        XCTAssertEqual(requests[0], requests[1]); XCTAssertEqual(body, requests[1].httpBody)
    }

    @MainActor func testMissingPermissionNeverAsksOrCaptures() async throws {
        let d = WindowDictation(); d.screen.permitted = false
        let s = try d.start(); await d.job?.value
        XCTAssertTrue(d.screen.calls.contains("check"))
        XCTAssertFalse(d.screen.calls.contains("request")); XCTAssertTrue(d.screen.reads.isEmpty)
        try await d.finish(s)
        XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla"])
    }

    @MainActor func testRefusedAppsAndUnlistedHTTPSHandlerVersusMail() async throws {
        for bundle in ["com.agilebits.onepassword7", "com.apple.Terminal", "com.microsoft.VSCode",
                       "com.apple.Safari", "com.apple.screensharing", "test.linkviewer", "com.apple.mail"] {
            let d = WindowDictation(), allowed = bundle == "com.apple.mail"
            d.screen.front.bundle = bundle; d.screen.handlesHTTPS = bundle == "test.linkviewer"
            let s = try d.start(); await d.job?.value
            XCTAssertEqual(d.screen.reads, allowed ? ["read 41"] : [], bundle)
            XCTAssertEqual(s.operation.temporaryTerms, allowed ? ["Kaelith"] : [], bundle)
        }
    }

    @MainActor func testAmbiguousOrMismatchedWindowsNeverReadEvenIfAnotherWindowMatches() async throws {
        let cases: [(SyntheticScreen) -> Void] = [
            { $0.front.windows = [] }, { $0.front.pid = 8 }, { $0.front.focusedFrame = $0.front.windows[2].frame },
            { $0.front.windows[2].frame = $0.front.windows[1].frame }, // two windows exactly on top of each other
            { $0.sources = [(41, 9)] }, { $0.sources = [(42, 7)] }, { $0.sources = [(41, 7), (41, 7)] }
        ]
        for (index, change) in cases.enumerated() {
            let d = WindowDictation(); change(d.screen)
            let s = try d.start(); await d.job?.value
            XCTAssertTrue(d.screen.reads.isEmpty, "case \(index)"); XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
        }
    }

    @MainActor func testSecurityAtStartBeforeReadingAndAfterRecognition() async throws {
        let changes: [(SyntheticScreen) -> Void] = [{ $0.focus = .secure }, { $0.secureInput = true }, { $0.focus = .unknown }]
        for phase in ["start", "lookup", "read"] {
            for change in changes {
                let d = WindowDictation()
                if phase == "start" {
                    change(d.screen)
                    d.screen.duringLookup = { $0.focus = .editable; $0.secureInput = false }
                }
                if phase == "lookup" { d.screen.duringLookup = change }
                if phase == "read" { d.screen.duringRead = { change($0) } }
                let s = try d.start(); await d.job?.value
                XCTAssertEqual(d.screen.reads, phase == "read" ? ["read 41"] : [], phase)
                XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
                try await d.finish(s)
                XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla"], phase)
            }
        }
    }

    @MainActor func testSwitchingWindowsDuringTheReadDropsItsNamesButOtherWindowsMayMove() async throws {
        let changes: [(kept: Bool, change: (SyntheticScreen) -> Void)] = [
            (false, { $0.front.windows.swapAt(1, 2); $0.front.focusedFrame = $0.front.windows[1].frame }), // another window of the same app
            (false, { $0.front = .init(bundle: "com.apple.mail", pid: 9, focusedFrame: $0.front.focusedFrame,
                                       windows: [.init(id: 50, pid: 9, frame: $0.front.focusedFrame)] + $0.front.windows) }),
            (true, { $0.front.windows[2].frame.origin.x += 40 })
        ]
        for phase in ["lookup", "read"] {
            for (index, (kept, change)) in changes.enumerated() {
                let d = WindowDictation()
                if phase == "lookup" { d.screen.duringLookup = change } else { d.screen.duringRead = { change($0) } }
                let s = try d.start(); await d.job?.value
                XCTAssertEqual(d.screen.reads, kept || phase == "read" ? ["read 41"] : [], "\(phase) \(index)")
                XCTAssertEqual(s.operation.temporaryTerms, kept ? ["Kaelith"] : [], "\(phase) \(index)")
            }
        }
    }

    @MainActor func testDiscardingAnEarlierDictationKeepsThisOnesNames() async throws {
        for own in [false, true] {
            let d = WindowDictation(), earlier = PendingOperation(name: "Dictation")
            var recording: PendingOperation?
            d.screen.duringRead = { _ in await MainActor.run { _ = d.vocabulary.observe(.abortOperation(own ? recording! : earlier)) } }
            let s = try d.start(); recording = s.operation; await d.job?.value
            XCTAssertEqual(d.screen.reads, ["read 41"])
            XCTAssertEqual(s.operation.temporaryTerms, own ? [] : ["Kaelith"])
        }
    }

    @MainActor func testTwoSecondsIncludesWindowLookup() async throws {
        for elapsed in [1.99, 2.0, 2.01] {
            let d = WindowDictation()
            d.screen.clock.set(100)
            d.screen.duringLookup = { $0.clock.set(101) }
            d.screen.duringRead = { $0.clock.set(100 + elapsed) }
            let s = try d.start(); await d.job?.value
            XCTAssertEqual(d.screen.reads, ["read 41"])
            try await d.finish(s)
            XCTAssertEqual(d.whisper.calls.map(\.prompt), [elapsed < 2 ? "Sinead, Parla, Kaelith" : "Sinead, Parla"])
        }
        let d = WindowDictation()
        d.screen.duringLookup = { $0.clock.set(2.01) }
        let s = try d.start(); await d.job?.value
        XCTAssertTrue(d.screen.reads.isEmpty); XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
    }

    @MainActor func testKeyReleaseOrCancelBetweenReadAndAcceptanceDiscardsLateNames() async throws {
        for cancel in [false, true] {
            let d = WindowDictation(), rig = d.rig
            d.screen.duringRead = { _ in
                await MainActor.run { rig.send(cancel ? .cancelRequested(silent: false) : .stopRequested) }
            }
            let s = try d.start(); await d.job?.value
            XCTAssertEqual(d.screen.reads, ["read 41"])
            XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
            if cancel { XCTAssertTrue(s.operation.shouldAbort) }
            else {
                try await d.finish(s)
                XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla"])
            }
        }
    }

    @MainActor func testStalledReadNeverBlocksRecordingFinalOrNextDictation() async throws {
        let d = WindowDictation(), release = RecognitionTestLatch()
        let entered = XCTestExpectation(description: "reading"), done = expectation(description: "final returned")
        d.screen.duringRead = { _ in entered.fulfill(); await release.wait() }
        let s = try d.start(), job = d.job
        defer { release.signal() }
        if job != nil { await fulfillment(of: [entered], timeout: 3) }
        XCTAssertTrue(d.rig.machine.isCapturing)
        let final = Task { try await d.finish(s); done.fulfill() }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(d.rig.insertions, ["native original"])
        let next = try d.start()
        XCTAssertNil(d.job, "Do not queue or overlap another read")
        release.signal(); await job?.value; try await final.value
        XCTAssertTrue(s.operation.temporaryTerms.isEmpty); XCTAssertTrue(next.operation.temporaryTerms.isEmpty)
        try await d.finish(next)
        XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla", "Sinead, Parla"])
    }

    @MainActor func testStreamingHeadAndFinalKeepSavedPriorityAndOnlyThisOperationsNames() async throws {
        let d = WindowDictation(), s = try d.start()
        let handle = try await d.acquire(s)
        await d.job?.value
        let audio = [Float](repeating: 0.2, count: StreamWindow.cutTarget)
        let head = await DictationProcessing.stream(operation: s.operation, handle: handle, samples: audio,
            pass: .streamHead(""), sampleRange: audio.indices, capturing: { true })
        let window = handle.window(confirmedText: try XCTUnwrap(head), cutSample: audio.count)
        _ = await DictationProcessing.stream(operation: s.operation, handle: handle, samples: audio,
            pass: .streamTail(window.confirmedText), capturing: { true })
        try await d.finish(s, using: handle, window: window)
        let prompt = "Sinead, Parla, Kaelith", tail = prompt + " native original"
        XCTAssertEqual(d.whisper.calls.map(\.prompt), [prompt, tail, tail])
        XCTAssertEqual(d.whisper.sampleCounts, [audio.count, audio.count, 8_000])
        d.screen.lines = ["Raghavan"]
        let next = try d.start(); await d.job?.value; try await d.finish(next)
        XCTAssertEqual(d.whisper.calls.last?.prompt, "Sinead, Parla, Raghavan")
        XCTAssertEqual(d.whisper.paths.count, 1); XCTAssertEqual(next.recognition, s.recognition)
    }

    @MainActor func testCancelClearsAlreadyAcceptedNames() async throws {
        let d = WindowDictation(), s = try d.start(); await d.job?.value
        XCTAssertEqual(s.operation.temporaryTerms, ["Kaelith"])
        d.rig.send(.cancelRequested(silent: false, reason: .explicitCancel))
        XCTAssertTrue(s.operation.shouldAbort); XCTAssertTrue(s.operation.temporaryTerms.isEmpty)
    }

    @MainActor func testCloudUploadAndLocalFallbackUseOnlyTheSavedDictionary() async throws {
        for enabled in [false, true] {
            let d = WindowDictation(enabled: enabled, engine: .cloud)
            var uploads: [URLRequest] = []
            d.factory.cloudKey = { _ in "fixture" }
            d.factory.cloudHTTP = B21AppHTTP { request in uploads.append(request); return b21Response(request, status: 503) }
            let s = try d.start(); await d.job?.value
            if enabled { s.operation.acceptTemporaryTerms(["Kaelith"]) } // independently exercise the upload guard
            try await d.finish(s)
            XCTAssertTrue(d.screen.calls.isEmpty); XCTAssertEqual(uploads.count, 1)
            let request = try XCTUnwrap(uploads.first)
            XCTAssertEqual(request.url?.absoluteString, "https://api.groq.com/openai/v1/audio/transcriptions")
            XCTAssertEqual(request.httpMethod, "POST")
            let boundary = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last)
            XCTAssertEqual(request.allHTTPHeaderFields, ["Authorization": "Bearer fixture", "Content-Type": "multipart/form-data; boundary=\(boundary)"])
            var body = Data()
            for (key, value) in [("model", "whisper-large-v3-turbo"), ("response_format", "json"),
                                 ("temperature", "0"), ("language", "en"), ("prompt", "Sinead, Parla")] {
                body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8)
            }
            body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
            body += CloudWAV.encode([Float](repeating: 0.2, count: 8_000))
            body += Data("\r\n--\(boundary)--\r\n".utf8)
            XCTAssertEqual(request.httpBody, body)
            XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla"])
        }
    }

    @MainActor func testAppleSpeechFailureDoesNotOptWhisperSecondAttemptIntoWindowNames() async throws {
        let d = WindowDictation(engine: .appleSpeech), apple = AppleOriginSession()
        apple.onAnalyze = { throw AppleSpeechRefusal.native }
        d.factory.appleBottom = .init(available: {}, session: { _ in apple })
        d.factory.appleInstalledUse = { _, operation in .init(operation: try XCTUnwrap(operation), retirement: {}) }
        d.factory.appleClock = .init(now: { 0 }, wait: { _ in })
        let s = try d.start(); await d.job?.value
        s.operation.acceptTemporaryTerms(["Kaelith"]) // even a populated operation must not affect the second engine
        try await d.finish(s)
        XCTAssertEqual(apple.calls, 1); XCTAssertTrue(d.screen.calls.isEmpty)
        XCTAssertEqual(d.whisper.calls.map(\.prompt), ["Sinead, Parla"])
    }

    @MainActor func testCommandsPresetsShortcutsAndParakeetNeverCheckPermission() async throws {
        for origin in ["command", "preset", "shortcut", "parakeet"] {
            let d = WindowDictation(engine: origin == "parakeet" ? .parakeet : .whisper)
            let rig = d.rig
            switch origin {
            case "command": rig.send(.startCommand(settings: rig.settings, cleanupConfigured: true, focus: .editable, selection: "Reply tomorrow"))
            case "shortcut": rig.send(.startAutomation(settings: rig.settings, cleanupConfigured: false))
            default:
                if origin == "preset" {
                    let preset = TransformPreset(name: "Polish", instruction: "Make it shorter")
                    rig.settings.transformPresets = [preset]; rig.settings.selectedPresetID = preset.id
                    rig.settings.cleanupEnabled = true; rig.settings.outputMode = .selectedPreset
                }
                _ = try d.start()
            }
            XCTAssertTrue(rig.machine.isCapturing, origin); await d.job?.value
            XCTAssertTrue(d.screen.calls.isEmpty, origin)
        }
    }
}
