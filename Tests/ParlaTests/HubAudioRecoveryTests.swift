import AppKit
import XCTest
import ParlaCore
@testable import Parla

private final class RecoveryClient: RecognitionClient {
    var calls = 0
    var language: String?
    var prompt: String?
    var result: String? = "raw recovered text"
    func transcribe(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> String? {
        calls += 1; self.language = language; prompt = initialPrompt
        return shouldAbort?() == true ? nil : result
    }
}
private final class FakeRecoveryPlayer: RecoveryAudioPlaying {
    var played: [URL] = []
    var stops = 0
    var error = false
    var finished: ((Bool) -> Void)?
    func play(url: URL, finished: @escaping (Bool) -> Void) throws {
        if error { throw RecordingStore.Failure("Fake player failed.") }
        played.append(url); self.finished = finished
    }
    func stop() { stops += 1; finished = nil }
    func finish(_ success: Bool) { let done = finished; finished = nil; done?(success) }
}
private actor RecoveryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private final class BlockingRecoveryClient: RecognitionClient, @unchecked Sendable {
    let entered = XCTestExpectation(description: "recovery native entered")
    let exit = RecognitionTestLatch()
    private let lock = NSLock()
    private var abort: (() -> Bool)?
    var shouldAbort: Bool { lock.withLock { abort?() == true } }
    func transcribe(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> String? {
        lock.withLock { abort = shouldAbort }; entered.fulfill(); await exit.wait()
        return "ignored cancellation late result"
    }
}

private final class RecoveryRetryRequest: CleanupProviding, @unchecked Sendable {
    let entered = XCTestExpectation(description: "independent text retry entered")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    func clean(transcript: String, context: CleanupContext) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }; entered.fulfill()
        }
    }
    func complete() { lock.withLock { continuation?.resume(returning: "independent retry result"); continuation = nil } }
}

final class HubAudioRecoveryTests: XCTestCase {
    private var root: URL!
    private var settings: SettingsStore!
    private var recordings: RecordingStore!
    private var history: HistoryStore!
    private var hub: HubModel!
    private var player: FakeRecoveryPlayer!
    private var client: RecoveryClient!
    private var queue: Task<Void, Never>?
    private var loads: [RecognitionRequest] = []
    private var copies: [String] = []
    private var failWrite = false
    private var forbidden = 0
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("parla-hub-recovery-2c4-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try recordWave4BFixture(root, "created")
        settings = SettingsStore(url: root.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        var s = Settings(); s.whisperModelPath = "/fake/old.bin"; s.language = "hi"; s.dictionary = ["Parla"]
        try settings.save(s)
        recordings = RecordingStore(directory: root.appendingPathComponent("recordings"), keepAll: false, requireValidatedPolicy: true)
        history = HistoryStore(url: root.appendingPathComponent("history.json"), persistence: .init(writeAtomically: { [unowned self] data, url in
            if self.failWrite { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        }))
        hub = HubModel(store: settings, history: history, clipboard: { [unowned self] in self.copies.append($0) }, recordings: recordings)
        player = FakeRecoveryPlayer(); client = RecoveryClient()
        hub.recoveryPlayback.factory = { [unowned self] in self.player }
        hub.onDownloadModel = { [unowned self] _ in self.forbidden += 1 }
        hub.onTryoutStart = { [unowned self] in self.forbidden += 1; return nil }
        hub.onTryoutStop = { [unowned self] _ in self.forbidden += 1 }
        hub.retryFactory = { [unowned self] _, _, _, _ in self.forbidden += 1; throw RecordingStore.Failure("No provider") }
        bindQueue()
        hub.refresh()
    }
    override func tearDownWithError() throws {
        XCTAssertEqual(forbidden, 0)
        hub.stopRecoveryPlayback(); hub.flushPendingSave(); hub = nil
        queue = nil; client = nil; player = nil; recordings = nil; history = nil; settings = nil
        try FileManager.default.removeItem(at: root)
        try recordWave4BFixture(root, "removed")
    }
    private func bindQueue(load: ((RecognitionRequest) async throws -> RecognitionHandle)? = nil) {
        hub.onRecoveryTranscribe = { [unowned self] lease, request, done in
            self.queue = RecoveryTranscription.enqueue(previous: self.queue, recordings: self.recordings,
                lease: lease, request: request, authorize: { [unowned self] in
                    return self.recordings.refreshPolicy(from: self.settings)
                }, load: load ?? { [unowned self] request in
                    self.loads.append(request)
                    return try RecognitionHandle(request: request) { _ in self.client }
                }, done: done)
        }
    }
    private func failed(silent: Bool = false, short: Bool = false) throws -> URL {
        let samples = silent ? [Float](repeating: 0, count: 8_000) : (0..<(short ? 1_000 : 8_000)).map { Float(sin(Double($0) * 0.05)) * 0.5 }
        let url = try XCTUnwrap(recordings.stash(samples, settings: settings))
        recordings.resolve(url, transcript: nil, secure: false)
        return url
    }
    @MainActor func testRealDefaultFactoryRecoveryQueueAndFloorBeforeNativeAdmission() async throws {
        let probe = FoundationNativeProbe(), factory = probe.factory()
        bindQueue(load: { request in
            try await RecognitionAcquisition.acquire(request: request, resident: nil, factory: factory)
        })
        let silent = try failed(silent: true)
        hub.transcribeRecovery(silent); await queue?.value
        XCTAssertTrue(probe.paths.isEmpty); XCTAssertEqual(probe.admissions, 0)
        let url = try failed()
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertEqual(hub.recoveryPreview?.entry?.raw, "native original")
        XCTAssertEqual(probe.paths, ["/fake/old.bin"]); XCTAssertEqual(probe.calls.count, 1)
        XCTAssertEqual(probe.calls.first?.language, "hi"); XCTAssertEqual(probe.calls.first?.prompt, "Parla")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(history.entries.isEmpty); XCTAssertEqual(probe.releases, 1)
        hub.copyRecovery(); XCTAssertEqual(copies, ["native original"])
        hub.saveRecovery(); XCTAssertEqual(history.entries.first?.raw, "native original")
        XCTAssertEqual(probe.calls.count, 1)
    }
    @MainActor func testProductionQueueHubSuccessDisposesBeforeSaveCopyAndDiskOnlyRetry() async throws {
        let url = try failed(); failWrite = true
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertEqual(client.calls, 1); XCTAssertEqual(loads.count, 1)
        XCTAssertEqual(client.language, "hi"); XCTAssertTrue(client.prompt?.contains("Parla") == true)
        XCTAssertEqual(hub.recoveryPreview?.entry?.raw, "raw recovered text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)); XCTAssertTrue(history.entries.isEmpty)
        hub.copyRecovery(); XCTAssertEqual(copies, ["raw recovered text"])
        hub.saveRecovery(); XCTAssertEqual(hub.recoveryPreview?.saveFailed, true)
        let id = try XCTUnwrap(hub.recoveryPreview?.entry?.id)
        XCTAssertEqual(history.pendingEntries.map(\.id), [id])
        failWrite = false; hub.saveRecovery(); hub.saveRecovery()
        XCTAssertEqual(history.entries.map(\.id), [id]); XCTAssertTrue(history.pendingEntries.isEmpty)
        XCTAssertNil(history.entries.first?.cleaned); XCTAssertNil(history.entries.first?.operation)
        XCTAssertNil(history.entries.first?.appName); XCTAssertNil(history.entries.first?.metrics?.cleanupModel)
        XCTAssertEqual(client.calls, 1); XCTAssertEqual(hub.recoveryPreview?.saved, true)
    }
    @MainActor func testHistoryOffPreviewThenEnableSavesSameResultWithoutASR() async throws {
        var s = settings.load(); s.historyEnabled = false; try settings.save(s); hub.refresh()
        hub.transcribeRecovery(try failed()); await queue?.value
        hub.copyRecovery(); hub.saveRecovery()
        XCTAssertEqual(copies.count, 1); XCTAssertTrue(history.entries.isEmpty); XCTAssertTrue(history.pendingEntries.isEmpty)
        s.historyEnabled = true; try settings.save(s); hub.refresh(); hub.saveRecovery()
        XCTAssertEqual(history.entries.count, 1); XCTAssertEqual(client.calls, 1)
    }
    @MainActor func testFailedASRRetainsAudioAndReleasesOwnership() async throws {
        client.result = nil; let url = try failed()
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertNotNil(hub.recoveryPreview?.error); XCTAssertNil(hub.recoveryPreview?.entry)
        XCTAssertEqual(client.calls, 1); XCTAssertEqual(recordings.descriptors().map(\.url), [url])
        hub.saveRecovery(); XCTAssertTrue(history.entries.isEmpty)
    }

    @MainActor func testAppleDeadlineReportsFailureAndKeepsRecoverySource() async throws {
        let native = AppleOriginSession(), factory = native.factory(finishingAt: 60)
        try settings.save(AppleOwnerRig().saved); hub.refresh()
        let url = try failed()
        hub.onRecoveryTranscribe = { [unowned self] lease, request, done in
            self.queue = RecoveryTranscription.enqueue(previous: nil, recordings: self.recordings, lease: lease,
                request: request, authorize: { [unowned self] in self.recordings.refreshPolicy(from: self.settings) },
                load: { try await RecognitionAcquisition.acquire(request: $0, resident: nil,
                    factory: factory, operation: lease.operation) }, done: done)
        }
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertEqual(native.calls, 1)
        XCTAssertEqual(hub.recoveryPreview?.loading, false)
        XCTAssertEqual(hub.recoveryPreview?.error, "Apple Speech took too long. Try again.")
        XCTAssertNil(hub.recoveryPreview?.entry)
        XCTAssertEqual(recordings.descriptors().filter(\.available).map(\.url), [url])
    }

    @MainActor func testAppleDeadlineEndsDictationAndListsStashedAudio() async throws {
        try await checkAppleFinal()
    }
    @MainActor func testAppleDeadlineWithRecoveryDisabledWritesNoAudio() async throws {
        try await checkAppleFinal(recovery: false)
    }
    @MainActor func testAppleDeadlineDeletesAudioWhenFocusTurnsSecure() async throws {
        try await checkAppleFinal(secure: true)
    }
    @MainActor func testDiscardAfterAppleDeadlineDisposesAudioBeforeNativeExit() async throws {
        try await checkAppleFinal(discardAt: 60)
    }
    @MainActor func testDiscardBeforeAppleDeadlineDisposesAudioBeforeNativeExit() async throws {
        try await checkAppleFinal(discardAt: 59)
    }

    @MainActor private func checkAppleFinal(recovery: Bool = true, secure: Bool = false,
                                           discardAt: TimeInterval? = nil) async throws {
        let rig = AutomationRig(), native = AppleOriginSession(), exit = RecognitionTestLatch()
        rig.settings.recognitionEngine = .appleSpeech; rig.settings.appleSpeechLocale = "en-US"
        rig.settings.recoveryAudioEnabled = recovery
        try settings.save(rig.settings)
        rig.keyboard(); rig.send(.stopRequested)
        guard case .transcribing(let s) = rig.machine.state else { return XCTFail("Expected a pending dictation") }
        let elapsed = discardAt ?? 60
        let handle = try await RecognitionAcquisition.acquire(request: s.recognition, resident: nil,
            factory: native.factory(finishingAt: elapsed, hold: exit), operation: s.operation)
        let apple = try XCTUnwrap(handle.client as? AppleSpeechRecognition)
        let recordings = try XCTUnwrap(self.recordings)
        let finalizer = OrdinaryDictationFinalization(recordings: recordings, settings: settings)
        let task = PendingOperationQueue.enqueue(previous: nil, operation: s.operation, completes: true, work: {
            await finalizer.run(operation: s.operation, samples: [Float](repeating: 0.2, count: 8_000), window: nil,
                prepare: { _, disposal in
                    await MainActor.run {
                        rig.beforeEffect = { effect in
                            if case .abortOperation(s.operation) = effect, let disposal {
                                XCTAssertTrue(recordings.discard(disposal))
                            }
                        }
                    }
                    return handle
                }, recognized: { _, raw in
                    await MainActor.run {
                        rig.complete(s, raw: raw, text: raw ?? "")
                        finalizer.resolve(transcript: raw, secure: rig.secure)
                    }
                    return nil as String?
                }, clean: { _ in XCTFail("No cleanup expected"); return ("", nil) },
                completed: { _, _, _ in XCTFail("No delivery expected") })
        }, finished: { await MainActor.run { rig.send(.operationFinished(s.operation)) } })
        await native.finalizing.wait()
        if elapsed == 60 {
            await native.canceled.wait()
            XCTAssertEqual(apple.deadlineMessage, "Apple Speech took too long. Try again.")
        }
        XCTAssertFalse(s.operation.hasExited)
        XCTAssertEqual(rig.machine.pendingOperation, s.operation)
        let url = finalizer.recording
        XCTAssertEqual(url != nil, recovery)
        if let url { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertTrue(recordings.descriptors().isEmpty)
        rig.secure = secure
        if discardAt != nil {
            let start = rig.effects.count
            rig.send(.discardPending(token: s.operation.id))
            XCTAssertEqual(rig.effects.dropFirst(start).compactMap { effect -> HUDState? in
                if case .hud(let cue) = effect { return cue }; return nil
            }, [.notice("Discarded")])
            XCTAssertTrue(rig.machine.state == .idle)
            XCTAssertEqual(rig.abortions, [s.operation.id])
            if let url { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        }
        let effects = rig.effects.count
        exit.signal(); await task.value
        XCTAssertTrue(s.operation.hasExited); XCTAssertNil(rig.machine.pendingOperation)
        XCTAssertTrue(rig.insertions.isEmpty && rig.history.isEmpty)
        if discardAt != nil {
            XCTAssertEqual(rig.effects.count, effects)
            XCTAssertEqual(apple.deadlineMessage, elapsed < 60 ? nil : "Apple Speech took too long. Try again.")
        } else {
            XCTAssertTrue(rig.machine.state == .idle)
            XCTAssertEqual(apple.deadlineMessage, "Apple Speech took too long. Try again.")
        }
        if let url, !secure && discardAt == nil {
            XCTAssertEqual(recordings.descriptors().filter(\.available).map(\.url), [url])
        } else if let url {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        } else if FileManager.default.fileExists(atPath: recordings.directory.path) {
            let files = try FileManager.default.contentsOfDirectory(at: recordings.directory, includingPropertiesForKeys: nil)
            XCTAssertFalse(files.contains { $0.pathExtension == "wav" })
        }
    }
    // Keep the real preparation owner's leases, but control native exit and the deadline independently.
    @MainActor private func heldApple(_ native: AppleOriginSession, exit: RecognitionTestLatch) async -> (AppleSpeechPreparation, RecognitionFactory) {
        let apple = AppleOwnerRig(); apple.nilRequest = true
        apple.configure(); await apple.wait(); await apple.prepare()
        var factory = native.factory(finishingAt: 1, hold: exit)
        factory.appleInstalledUse = apple.factory(native).appleInstalledUse
        return (apple.owner, factory)
    }

    @MainActor func testAppleExitAfterQuitCancelEndsDictation() async throws { try await checkAppleQuit(.idle, cancelFirst: true) }
    @MainActor func testAppleExitBeforeQuitCancelEndsDictation() async throws { try await checkAppleQuit(.idle, cancelFirst: false) }
    @MainActor func testAppleExitAfterQuitCancelListsAudio() async throws { try await checkAppleQuit(.listed, cancelFirst: true) }
    @MainActor func testAppleExitBeforeQuitCancelListsAudio() async throws { try await checkAppleQuit(.listed, cancelFirst: false) }
    @MainActor func testDiscardAfterQuitCancelRemovesAppleAudio() async throws { try await checkAppleQuit(.discardLast, cancelFirst: true) }
    @MainActor func testDiscardDuringPendingQuitRemovesAppleAudio() async throws { try await checkAppleQuit(.discardLast, cancelFirst: false) }
    @MainActor func testDiscardThenQuitRemovesAppleAudio() async throws { try await checkAppleQuit(.discardFirst, cancelFirst: false) }
    @MainActor func testSecureAppleExitAfterQuitCancelRemovesAudio() async throws { try await checkAppleQuit(.secure, cancelFirst: true) }
    @MainActor func testSecureAppleExitBeforeQuitCancelRemovesAudio() async throws { try await checkAppleQuit(.secure, cancelFirst: false) }
    @MainActor func testAppleQuitWithRecoveryOffKeepsNothing() async throws { try await checkAppleQuit(.disabled, cancelFirst: false) }
    @MainActor func testAcceptedQuitWaitsForAppleExitAndAudioSurvivesRelaunch() async throws { try await checkAppleQuit(.accepted, cancelFirst: false) }

    private enum AppleQuitCheck { case idle, listed, discardFirst, discardLast, secure, disabled, accepted }
    @MainActor private func checkAppleQuit(_ check: AppleQuitCheck, cancelFirst: Bool) async throws {
        let rig = AutomationRig(), native = AppleOriginSession(), exit = RecognitionTestLatch()
        let (owner, factory) = await heldApple(native, exit: exit)
        rig.settings.recognitionEngine = .appleSpeech; rig.settings.appleSpeechLocale = "en-US"
        rig.settings.recoveryAudioEnabled = check != .disabled
        try settings.save(rig.settings)
        rig.keyboard(); rig.send(.stopRequested)
        guard case .transcribing(let s) = rig.machine.state else { return XCTFail("Expected pending dictation") }
        let recordings = try XCTUnwrap(self.recordings), drained = RecognitionTestLatch()
        let finalizer = OrdinaryDictationFinalization(recordings: recordings, settings: settings)
        let task = PendingOperationQueue.enqueue(previous: nil, operation: s.operation, completes: true, work: {
            await finalizer.run(operation: s.operation, samples: [Float](repeating: 0.2, count: 8000), window: nil,
                prepare: { _, disposal in
                    await MainActor.run {
                        rig.beforeEffect = { effect in
                            if case .abortOperation(s.operation) = effect, let disposal { XCTAssertTrue(recordings.discard(disposal)) }
                        }
                    }
                    return try! await RecognitionAcquisition.acquire(request: s.recognition, resident: nil, factory: factory, operation: s.operation)
                }, recognized: { _, raw in
                    await MainActor.run { rig.complete(s, raw: raw); finalizer.resolve(transcript: raw, secure: rig.secure) }
                    return nil as String?
                }, clean: { _ in XCTFail("Unexpected cleanup"); return ("", nil) },
                completed: { _, _, _ in XCTFail("Unexpected delivery") })
        }, finished: { await MainActor.run { rig.send(.operationFinished(s.operation)); native.finalizing.signal() } })
        await native.finalizing.wait()
        let url = finalizer.recording
        XCTAssertEqual(url != nil, check != .disabled)
        if check == .secure { rig.secure = true; finalizer.observeSecurity(secure: true) }
        if check == .discardFirst { rig.send(.discardPending(token: s.operation.id)) }
        var clipboard: ((Bool) -> Void)?, replies: [Bool] = []
        let quit = TerminationCoordinator(clipboard: { clipboard = $0 }, updater: { $0(true) },
            appleSpeech: { reply in owner.beginShutdown(chain: { task }) { reply($0); drained.signal() } },
            cancelAppleSpeech: { owner.cancelShutdown() }, cancelClipboard: {}, cancelUpdater: {},
            reply: { replies.append($0) }, failure: {})
        XCTAssertEqual(quit.request(), .terminateLater)
        if cancelFirst || check == .accepted { clipboard?(check == .accepted) }
        if check == .discardLast {
            let menu = NSMenu()
            AppDelegate.addPendingOperation(to: menu, operation: rig.machine.pendingOperation, target: nil)
            let item = menu.items.first
            XCTAssertEqual(item?.title, "Discard current dictation")
            XCTAssertEqual(item?.isEnabled, true)
            XCTAssertEqual(item?.action, #selector(AppDelegate.discardPending(_:)))
            if let token = item?.representedObject as? UUID { rig.send(.discardPending(token: token)) }
            XCTAssertEqual(rig.abortions, [s.operation.id])
            XCTAssertEqual(url.map { FileManager.default.fileExists(atPath: $0.path) }, false)
        }
        XCTAssertFalse(s.operation.hasExited); XCTAssertTrue(s.operation.shouldAbort)
        if check == .accepted { XCTAssertTrue(replies.isEmpty) }
        exit.signal(); await task.value
        XCTAssertTrue(s.operation.hasExited && s.operation.shouldAbort); XCTAssertNil(rig.machine.pendingOperation)
        XCTAssertTrue(rig.history.isEmpty && rig.insertions.isEmpty); XCTAssertNil(rig.results.read())
        let fresh = RecordingStore(directory: recordings.directory, keepAll: false)
        switch check {
        case .idle: XCTAssertTrue(rig.machine.state == .idle, "Dictation still busy after Apple Speech exited")
        case .listed, .accepted:
            XCTAssertEqual(fresh.descriptors().filter(\.available).map(\.url), [url].compactMap { $0 })
            if check == .listed { XCTAssertEqual(recordings.descriptors().filter(\.available).map(\.url), [url].compactMap { $0 }) }
        default:
            XCTAssertTrue(recordings.descriptors().isEmpty)
            XCTAssertTrue(fresh.recordings().isEmpty, "Private or discarded audio survived on disk")
        }
        if !cancelFirst && check != .accepted { clipboard?(false) }
        await drained.wait()
        XCTAssertEqual(replies, [check == .accepted])
    }

    @MainActor func testAppleKeyUpAfterQuitCancelStopsCapture() async throws { try await checkRevokedKeyUp(cancelFirst: true) }
    @MainActor func testAppleKeyUpBeforeQuitCancelStopsCapture() async throws { try await checkRevokedKeyUp(cancelFirst: false) }
    @MainActor private func checkRevokedKeyUp(cancelFirst: Bool) async throws {
        let rig = AutomationRig(), apple = AppleOwnerRig(), drained = RecognitionTestLatch()
        apple.nilRequest = true; apple.configure(); await apple.wait(); await apple.prepare()
        rig.settings = apple.saved; rig.keyboard()
        guard case .recording(let s) = rig.machine.state else { return XCTFail("Expected active microphone") }
        let lease = try await apple.owner.installedUse("en-US", operation: s.operation)
        apple.owner.retireHandles = { lease.release() }
        apple.owner.beginShutdown(chain: { nil }) { _ in drained.signal() }
        await drained.wait()
        if cancelFirst { apple.owner.cancelShutdown() }
        XCTAssertTrue(s.operation.shouldAbort)
        // Observe the actual drain, before the test rig's extra delivery filter.
        var stops = 0, queued = false
        rig.machine.send(.stopRequested) { effect in
            if effect == .stopCapture(discard: false) || effect == .stopOwnedCapture(generation: s.gen, discard: false) { stops += 1 }
            if case .transcribeFinal = effect { queued = true }
        }
        if queued { await rig.run(s).value }
        XCTAssertEqual(stops, 1); XCTAssertTrue(rig.machine.state == .idle); XCTAssertNil(rig.machine.pendingOperation)
        XCTAssertTrue(rig.history.isEmpty && rig.insertions.isEmpty); XCTAssertNil(rig.results.read())
        if !cancelFirst { apple.owner.cancelShutdown() }
    }

    @MainActor func testRecoveryExitAfterQuitCancelStopsLoading() async throws { try await checkRecoveryQuit(cancelFirst: true) }
    @MainActor func testRecoveryExitBeforeQuitCancelStopsLoading() async throws { try await checkRecoveryQuit(cancelFirst: false) }
    @MainActor private func checkRecoveryQuit(cancelFirst: Bool) async throws {
        let native = AppleOriginSession(), exit = RecognitionTestLatch(), drained = RecognitionTestLatch()
        let (owner, factory) = await heldApple(native, exit: exit)
        try settings.save(AppleOwnerRig().saved); hub.refresh()
        let url = try failed()
        var callbacks = 0
        hub.onRecoveryTranscribe = { [unowned self] lease, request, done in
            self.queue = RecoveryTranscription.enqueue(previous: nil, recordings: self.recordings, lease: lease,
                request: request, authorize: { true }, load: { try await RecognitionAcquisition.acquire(
                    request: $0, resident: nil, factory: factory, operation: lease.operation) }, done: { result in
                        callbacks += 1
                        XCTAssertTrue(Thread.isMainThread)
                        XCTAssertTrue(lease.operation.hasExited)
                        XCTAssertEqual(self.recordings.descriptors().filter(\.available).map(\.url), [url])
                        done(result)
                    })
        }
        hub.transcribeRecovery(url); await native.finalizing.wait()
        let op = hub.recoveryOperation
        owner.beginShutdown(chain: { self.queue }) { _ in drained.signal() }
        if cancelFirst { owner.cancelShutdown() }
        exit.signal(); await queue?.value
        XCTAssertTrue(op?.shouldAbort == true && op?.hasExited == true)
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(hub.recoveryPreview?.loading, false)
        XCTAssertEqual(hub.recoveryPreview?.error, "Transcription stopped. The audio is still saved.")
        XCTAssertNil(hub.recoveryPreview?.entry)
        XCTAssertEqual(recordings.descriptors().filter(\.available).map(\.url), [url])
        hub.copyRecovery(); hub.saveRecovery(); XCTAssertTrue(copies.isEmpty && history.entries.isEmpty)
        if !cancelFirst { owner.cancelShutdown() }
        await drained.wait()
    }

    @MainActor func testQuitAfterRecoveryDeliveryKeepsTheResult() async throws {
        let url = try failed(), run = hub.onRecoveryTranscribe
        var callbacks = 0
        hub.onRecoveryTranscribe = { lease, request, done in
            run(lease, request) { result in
                // Quit reenters the delivery callback before HubModel marks the operation finished.
                XCTAssertTrue(lease.operation.hasFinalResult)
                callbacks += 1; lease.operation.revoke(withdrawing: true); lease.operation.requestAbort()
                done(result)
            }
        }
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertEqual(callbacks, 1); XCTAssertEqual(hub.recoveryPreview?.loading, false)
        XCTAssertNil(hub.recoveryPreview?.error); XCTAssertEqual(hub.recoveryPreview?.entry?.raw, "raw recovered text")
    }

    @MainActor func testQueuedExitAfterQuitCancelSavesAudio() async throws { try await checkLocalQuit(.queued, cancelFirst: true) }
    @MainActor func testQueuedExitBeforeQuitCancelSavesAudio() async throws { try await checkLocalQuit(.queued, cancelFirst: false) }
    @MainActor func testStashExitAfterQuitCancelListsAudio() async throws { try await checkLocalQuit(.stashed, cancelFirst: true) }
    @MainActor func testStashExitBeforeQuitCancelListsAudio() async throws { try await checkLocalQuit(.stashed, cancelFirst: false) }
    @MainActor func testCleanupExitAfterQuitCancelKeepsAudio() async throws { try await checkLocalQuit(.cleanup, cancelFirst: true) }
    @MainActor func testCleanupExitBeforeQuitCancelKeepsAudio() async throws { try await checkLocalQuit(.cleanup, cancelFirst: false) }
    @MainActor func testQueuedDiscardBeforeQuitNeverSavesAudio() async throws { try await checkLocalQuit(.discard, cancelFirst: true) }
    @MainActor func testSuccessfulCleanupInsertsOnceAndLeavesNoWAV() async throws { try await checkLocalQuit(.success, cancelFirst: false) }

    private enum LocalQuitPoint { case queued, stashed, cleanup, discard, success }
    @MainActor private func checkLocalQuit(_ point: LocalQuitPoint, cancelFirst: Bool) async throws {
        let rig = AutomationRig(), local = LocalCleanupAdmission(), provider = AutomationProvider()
        rig.settings.cleanupEnabled = true; rig.settings.outputMode = .cleanup
        rig.settings.cleanup.provider = "apple-intelligence"; rig.settings.cleanup.localSourceLocale = "en"
        try settings.save(rig.settings)
        rig.keyboard(); rig.send(.stopRequested)
        guard case .transcribing(let s) = rig.machine.state else { return XCTFail("Expected pending dictation") }
        XCTAssertTrue(local.admit(s.operation))
        let held = RecognitionTestLatch(), exit = RecognitionTestLatch(), drained = RecognitionTestLatch()
        let client = AutomationRecognition(), recordings = try XCTUnwrap(self.recordings)
        let finalizer = OrdinaryDictationFinalization(recordings: recordings, settings: settings)
        var order: [String] = []
        let dispatcher = DictationExecutionDispatcher(makePreview: { fatalError("Ordinary only") }, ordinary: { session, samples, _ in
            order.append("ordinary")
            await finalizer.run(operation: session.operation, samples: samples, window: nil, prepare: { url, _ in
                XCTAssertNotNil(url)
                if point == .stashed { held.signal(); await exit.wait() }
                return try! RecognitionHandle(request: session.recognition) { _ in client }
            }, recognized: { _, raw in await MainActor.run {
                rig.send(.transcribed(session, raw: raw, probe: .init(focus: .editable, deferInsertionUntilClean: true)))
                finalizer.resolve(transcript: raw, secure: false)
                defer { rig.pending = nil }; return rig.pending
            } }, clean: { context in
                let result = await Pipeline(outputSettings: context.0.effectiveSettings, bundleID: nil) { _ in provider }
                    .clean(transcript: context.1.raw)
                if point == .cleanup { held.signal(); await exit.wait() }
                return result
            }, completed: { context, text, failure in await MainActor.run {
                finalizer.observeSecurity(secure: false)
                rig.send(.cleanReady(context.0, context.1, text: text, failure: failure, focus: .editable))
            } })
        })
        let queued = point == .queued || point == .discard
        let previous = queued ? Task { held.signal(); await exit.wait() } : nil
        let task = dispatcher.enqueue(.ordinary(s, samples: [Float](repeating: 0.2, count: 8000), ledger: ""), previous: previous) {
            await MainActor.run {
                order.append("finished")
                local.exited(s.operation); rig.send(.operationFinished(s.operation)); held.signal()
            }
        }
        if point != .success {
            await held.wait()
            if point == .cleanup || point == .stashed {
                XCTAssertTrue(finalizer.recording.map { FileManager.default.fileExists(atPath: $0.path) } == true, "WAV gone before cleanup ended")
                XCTAssertTrue(recordings.descriptors().isEmpty)
            }
            if point == .discard { rig.send(.discardPending(token: s.operation.id)) }
            local.beginShutdown(chain: { task }) { allowed in XCTAssertTrue(allowed); drained.signal() }
            XCTAssertFalse(local.admit(PendingOperation(name: "During quit")))
            if cancelFirst { local.cancelShutdown() }
            XCTAssertTrue(s.operation.shouldAbort); XCTAssertFalse(s.operation.hasExited)
            exit.signal()
        }
        await task.value
        XCTAssertTrue(s.operation.hasExited); XCTAssertNil(rig.machine.pendingOperation)
        XCTAssertEqual(order, point == .discard ? ["finished"] : ["ordinary", "finished"])
        XCTAssertTrue(rig.machine.state == .idle, "Dictation still busy after \(point)")
        if point == .success || point == .discard {
            XCTAssertTrue(RecordingStore(directory: recordings.directory, keepAll: false).recordings().isEmpty)
        } else {
            XCTAssertEqual(recordings.descriptors().filter(\.available).map(\.duration), [0.5])
        }
        if point == .success {
            XCTAssertEqual(provider.calls, 1); XCTAssertEqual(rig.insertions, [provider.text]); XCTAssertEqual(rig.history, [provider.text])
        } else {
            XCTAssertTrue(s.operation.shouldAbort); XCTAssertTrue(rig.history.isEmpty && rig.insertions.isEmpty); XCTAssertNil(rig.results.read())
            XCTAssertEqual(client.calls, point == .cleanup ? 1 : 0)
            if !cancelFirst { local.cancelShutdown() }
            await drained.wait()
        }
    }

    @MainActor func testSilentShortAndMissingNeverAcquireModel() async throws {
        for url in [try failed(silent: true), try failed(short: true)] {
            hub.transcribeRecovery(url); await queue?.value
            XCTAssertNotNil(hub.recoveryPreview?.error); XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        let missing = try failed(); try FileManager.default.removeItem(at: missing)
        hub.transcribeRecovery(missing)
        XCTAssertTrue(loads.isEmpty); XCTAssertEqual(client.calls, 0)
    }
    @MainActor func testMissingRequestedModelShowsFailureWithoutFallback() async throws {
        bindQueue(load: { [unowned self] request in
            self.loads.append(request); throw RecordingStore.Failure("Requested local model missing.")
        })
        let url = try failed(); hub.transcribeRecovery(url); await queue?.value
        XCTAssertEqual(loads.map(\.modelPath), ["/fake/old.bin"]); XCTAssertEqual(client.calls, 0)
        XCTAssertEqual(hub.recoveryPreview?.error, "Requested local model missing.")
        XCTAssertEqual(recordings.descriptors().map(\.url), [url])
    }
    @MainActor func testCloudSelectionRecoversOnTheLocalModel() async throws {
        var s = settings.load(); s.recognitionEngine = .cloud; s.cloudTranscription.consentedHost = "api.groq.com"
        try settings.save(s); hub.refresh()
        hub.transcribeRecovery(try failed()); await queue?.value
        XCTAssertEqual(loads.map(\.selection), [.whisper(localPath: "/fake/old.bin")])
    }
    @MainActor func testQueueFreezesOldAndNewGlobalRequestAndExactAudioPath() async throws {
        let gate = RecoveryGate(); queue = Task { await gate.wait() }
        let old = try failed(), other = try failed()
        hub.transcribeRecovery(old)
        XCTAssertTrue(recordings.recordings().contains(other)); XCTAssertFalse(recordings.recordings().contains(old))
        var s = settings.load(); s.whisperModelPath = "/fake/new.bin"; s.language = "en"; s.dictionary = ["Updated"]
        try settings.save(s); hub.refresh()
        await gate.release(); await queue?.value
        XCTAssertEqual(loads.first?.modelPath, "/fake/old.bin"); XCTAssertEqual(client.language, "hi")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        hub.transcribeRecovery(other); await queue?.value
        XCTAssertEqual(loads.map(\.modelPath), ["/fake/old.bin", "/fake/new.bin"])
        XCTAssertEqual(client.language, "en"); XCTAssertTrue(client.prompt?.contains("Updated") == true)
    }
    @MainActor func testQueuedMissingChangedExpiredAndSettingsErrorsStopBeforeModel() async throws {
        for variant in 0..<4 {
            let gate = RecoveryGate(); queue = Task { await gate.wait() }
            let url = try failed(); hub.transcribeRecovery(url)
            switch variant {
            case 0: try FileManager.default.removeItem(at: url)
            case 1: try RecordingStore.writeWAV([Float](repeating: 0.2, count: 7_000), to: url)
            case 2: try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: url.path)
            default: try Data("invalid".utf8).write(to: settings.url)
            }
            await gate.release(); await queue?.value
            XCTAssertTrue(loads.isEmpty); XCTAssertEqual(client.calls, 0); XCTAssertNotNil(hub.recoveryPreview?.error)
            if variant == 3 { try JSONEncoder().encode(Settings()).write(to: settings.url); hub.refresh() }
        }
    }
    @MainActor func testUseTimeChangeAfterAcquisitionAndRevocationPreventsASR() async throws {
        let url = try failed()
        bindQueue(load: { [unowned self] request in
            self.recordings.resolve(url, transcript: nil, secure: true)
            return try RecognitionHandle(request: request) { _ in self.client }
        })
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertEqual(client.calls, 0); XCTAssertNotNil(hub.recoveryPreview?.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testPlaybackNeverAutomaticAndStopsOnCompletionErrorStopDeleteAndWindowClose() throws {
        let url = try failed(); hub.refreshRecovery()
        XCTAssertTrue(player.played.isEmpty)
        hub.playRecovery(url); XCTAssertEqual(player.played, [url]); XCTAssertEqual(recordings.clear().busy, 1)
        player.finish(true); XCTAssertNil(hub.playingRecordingID); XCTAssertEqual(recordings.descriptors().count, 1)
        hub.playRecovery(url); player.finish(false); XCTAssertTrue(hub.recoveryMessage?.contains("Couldn’t play") == true)
        hub.playRecovery(url); hub.stopRecoveryPlayback(); XCTAssertNil(hub.playingRecordingID)
        hub.playRecovery(url)
        HubWindowController(model: hub).windowWillClose(Notification(name: Notification.Name("test")))
        XCTAssertNil(hub.playingRecordingID); XCTAssertEqual(recordings.descriptors().count, 1)
        player.error = true; hub.playRecovery(url); XCTAssertNil(hub.playingRecordingID)
        XCTAssertEqual(recordings.descriptors().count, 1)
        player.error = false; hub.playRecovery(url); hub.deleteRecovery(url)
        XCTAssertNil(hub.playingRecordingID); XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testSecurePurgeStopsOwnedPlaybackBeforeRemovalAndBulkClearSkipsOtherOwner() async throws {
        let url = try failed(); hub.playRecovery(url)
        recordings.resolve(url, transcript: nil, secure: true)
        XCTAssertNil(hub.recoveryPlayback.id); XCTAssertGreaterThan(player.stops, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let active = try failed(), inactive = try failed()
        let lease = try recordings.acquire(active); hub.playRecovery(inactive); hub.clearRecovery()
        XCTAssertTrue(hub.recoveryMessage?.contains("1 in use") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inactive.path)); recordings.release(lease)
    }
    @MainActor func testInvalidSettingsDisallowRequestAndSaveButPreservePreviewCopy() async throws {
        let url = try failed(); hub.transcribeRecovery(url); await queue?.value
        try Data("bad settings".utf8).write(to: settings.url); hub.refresh()
        hub.saveRecovery(); hub.copyRecovery()
        XCTAssertEqual(copies, ["raw recovered text"]); XCTAssertTrue(history.entries.isEmpty)
        let before = client.calls
        hub.transcribeRecovery(url); XCTAssertEqual(client.calls, before)
        XCTAssertNotNil(hub.recoveryPolicyStatus); XCTAssertNotNil(hub.loadError)
        XCTAssertNotNil(hub.recoveryPreview?.entry)
    }
    func testPlaybackOwnerDeinitAndExplicitStopReleaseWithoutRealPlayer() async throws {
        let url = try failed()
        var owner: RecoveryPlayback? = RecoveryPlayback(); owner?.factory = { self.player }
        try owner?.start(url: url, store: recordings, now: Date(), finished: { _ in })
        XCTAssertTrue(recordings.recordings().isEmpty)
        owner = nil; XCTAssertEqual(recordings.recordings(), [url])
    }
    @MainActor func testExternalCorruptHistoryCannotBeOverwrittenByRecoverySave() async throws {
        hub.transcribeRecovery(try failed()); await queue?.value
        let bad = Data("broken history".utf8); try bad.write(to: history.url)
        hub.saveRecovery()
        XCTAssertEqual(try Data(contentsOf: history.url), bad)
        XCTAssertTrue(history.loadBlocked); XCTAssertNotNil(hub.recoveryPreview?.entry)
        XCTAssertEqual(client.calls, 1)
    }
    @MainActor func testPendingPolicyEditCannotOverwriteExternallyBrokenSettings() async throws {
        let audio = try failed()
        let valid = try Data(contentsOf: settings.url)
        hub.settings.recoveryAudioEnabled = false
        let broken = Data("external broken settings".utf8); try broken.write(to: settings.url)
        hub.refreshRecovery()
        XCTAssertEqual(try Data(contentsOf: settings.url), broken)
        XCTAssertNotNil(hub.loadError); XCTAssertNotNil(hub.recoveryPolicyStatus)
        XCTAssertNotNil(hub.saveError)
        hub.refresh(); XCTAssertNotNil(hub.saveError) // invalid reload cannot resolve the error
        hub.transcribeRecovery(audio); XCTAssertEqual(client.calls, 0)

        // A full reload replaces the refused edit with authoritative disk settings.
        try valid.write(to: settings.url)
        hub.onSaved = { XCTFail("Repair/reload must not require another settings write") }
        hub.refresh()
        XCTAssertNil(hub.loadError); XCTAssertNil(hub.saveError)
        XCTAssertTrue(hub.settings.recoveryAudioEnabled)
        hub.transcribeRecovery(audio); await queue?.value
        XCTAssertEqual(client.calls, 1)
        XCTAssertEqual(hub.recoveryPreview?.entry?.raw, "raw recovered text")
        hub.saveRecovery()
        XCTAssertEqual(history.entries.map(\.raw), ["raw recovered text"])
        XCTAssertEqual(hub.recoveryPreview?.saved, true)
        XCTAssertEqual(client.calls, 1)
        XCTAssertEqual(try Data(contentsOf: settings.url), valid)
    }

    func testHistoryDeleteCountAndClearDoNotInferAnAudioLink() async throws {
        let audio = try failed()
        history.applyCountLimit(1)
        let a = HistoryEntry(raw: "same"), b = HistoryEntry(raw: "same")
        history.append(a); history.append(b); hub.deleteHistory(b.id); hub.clearHistory()
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(recordings.policy?.days, 7); XCTAssertEqual(recordings.policy?.enabled, true)
    }

    @MainActor func testQueueAppliesNewValidLifetimeBeforeReadingOrModelAcquisition() async throws {
        let url = try failed()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-6 * 86_400)], ofItemAtPath: url.path)
        let gate = RecoveryGate(); queue = Task { await gate.wait() }
        hub.transcribeRecovery(url)
        var shorter = settings.load(); shorter.recoveryAudioDays = 1; try settings.save(shorter)
        await gate.release(); await queue?.value
        XCTAssertTrue(loads.isEmpty); XCTAssertEqual(client.calls, 0)
        XCTAssertNil(hub.recoveryPreview?.entry); XCTAssertNotNil(hub.recoveryPreview?.error)
        XCTAssertEqual(recordings.policy?.days, 1)
    }

    @MainActor func testCancelRecoveryReleasesLeaseBeforeAbortAndRetainsSourceSuppressingLateSave() async throws {
        let gate = RecoveryGate(), entered = expectation(description: "acquisition entered"), aborted = expectation(description: "acquisition cancelled")
        var lease: RecordingStore.Lease?
        var verifications = 0, constructions = 0
        let url = try failed()
        hub.onRecoveryTranscribe = { [unowned self] current, request, done in
            lease = current
            self.queue = RecoveryTranscription.enqueue(previous: self.queue, recordings: self.recordings,
                lease: current, request: request, authorize: { true }, load: { request in
                    try await RecoveryTranscription.acquire(request: request, operation: current.operation, snapshot: {
                        await withTaskCancellationHandler(operation: {
                            entered.fulfill(); await gate.wait()
                        }, onCancel: {
                            XCTAssertTrue(current.operation.shouldAbort)
                            XCTAssertFalse(self.recordings.isActive(current), "lease release must precede abort")
                            aborted.fulfill()
                        })
                        return (nil, nil)
                    }, verify: { _ in verifications += 1 }, load: { _ in
                        constructions += 1
                        return self.client
                    })
                }, done: done)
        }
        hub.transcribeRecovery(url)
        await fulfillment(of: [entered], timeout: 2)
        let token = try XCTUnwrap(hub.recoveryPreview?.token)
        hub.discardRecovery(); hub.discardRecovery()
        XCTAssertNil(hub.recoveryPreview); XCTAssertFalse(recordings.isActive(try XCTUnwrap(lease)))
        await fulfillment(of: [aborted], timeout: 2)
        hub.transcribeRecovery(url) // exiting request must not be abandoned by re-preparation
        XCTAssertNil(hub.recoveryPreview)
        await gate.release(); await queue?.value
        hub.saveRecovery()
        XCTAssertTrue(history.entries.isEmpty); XCTAssertNil(hub.recoveryPreview)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)); XCTAssertEqual(client.calls, 0)
        XCTAssertTrue(lease!.operation.hasExited)
        XCTAssertEqual(verifications, 0); XCTAssertEqual(constructions, 0)
        // The same source becomes explicitly usable again only after exit.
        bindQueue(); hub.transcribeRecovery(url); await queue?.value
        XCTAssertNotEqual(hub.recoveryPreview?.token, token); XCTAssertNotNil(hub.recoveryPreview?.entry)
    }

    @MainActor func testRecoveryAcquisitionRevokedDuringVerificationSkipsNativeConstruction() async throws {
        let operation = PendingOperation(name: "Recovery verification")
        var verifications = 0, constructions = 0
        do {
            _ = try await RecoveryTranscription.acquire(request: RecognitionRequest(settings: settings.load()),
                operation: operation, snapshot: { (nil, nil) }, verify: { _ in
                    verifications += 1
                    operation.revoke()
                }, load: { _ in
                    constructions += 1
                    return self.client
                })
            XCTFail("Revoked acquisition must throw")
        } catch is CancellationError {
        } catch { XCTFail("Unexpected acquisition error: \(error)") }
        XCTAssertEqual(verifications, 1); XCTAssertEqual(constructions, 0)
    }

    @MainActor func testRecoveryNativeCancelDoesNotCancelConcurrentRetryOrPlaybackAndNoLatePreview() async throws {
        var current = settings.load(); current.cleanup.provider = "openai-compatible"
        current.cleanup.baseURL = "https://example.test"; current.cleanup.model = "fake"
        try settings.save(current); hub.refresh()
        let row = HistoryEntry(raw: "original text"); XCTAssertTrue(history.append(row))
        let retry = RecoveryRetryRequest(); hub.retryFactory = { _, _, _, _ in retry }
        hub.prepareHistoryRetry(row.id)
        let retryTask = Task { await hub.startHistoryRetry(row.id) }
        await fulfillment(of: [retry.entered], timeout: 2)
        let playing = try failed(), recovering = try failed()
        hub.playRecovery(playing)
        let native = BlockingRecoveryClient()
        bindQueue(load: { request in try RecognitionHandle(request: request) { _ in native } })
        hub.transcribeRecovery(recovering)
        await fulfillment(of: [native.entered], timeout: 2)
        hub.discardRecovery()
        XCTAssertTrue(native.shouldAbort)
        XCTAssertEqual(hub.playingRecordingID, playing.lastPathComponent)
        XCTAssertFalse(hub.historyRetries[row.id]!.operation.shouldAbort)
        retry.complete(); await retryTask.value; hub.saveHistoryRetry(row.id)
        native.exit.signal(); await queue?.value
        hub.saveRecovery()
        XCTAssertNil(hub.recoveryPreview); XCTAssertTrue(FileManager.default.fileExists(atPath: recovering.path))
        XCTAssertEqual(history.entries.count, 1); XCTAssertEqual(history.entries.first?.best, "independent retry result")
        XCTAssertEqual(hub.playingRecordingID, playing.lastPathComponent)
    }

}

extension HubAudioRecoveryTests {
    @MainActor func testSafeStartRefusalMapsBeforeGenericCatchCompletesLeaseAndPreservesSource() async throws {
        let p = try PreparationAppRig()
        p.owner.core.revokeDraft()
        bindQueue(load: { request in try await RecognitionAcquisition.acquire(request: request, resident: nil, factory: p.factory) })
        let url = try failed(), before = try Data(contentsOf: url)
        hub.transcribeRecovery(url); await queue?.value
        XCTAssertNil(hub.recoveryLease); XCTAssertEqual(hub.recoveryOperation?.hasExited, true)
        XCTAssertEqual(hub.recoveryPreview?.error, PreparationRefusal.consentRequired.description)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertTrue(p.probe.paths.isEmpty); XCTAssertTrue(history.entries.isEmpty)
        try await p.close()
    }
}

extension HubAudioRecoveryTests {
    @MainActor func testQueuedWithdrawalChecksPasswordBeforeWritingAndReturnsDisposal() async throws {
        for secure in [true, false] {
            let op = PendingOperation(name: "Dictation")
            op.revoke(withdrawing: true)
            var entries: [OrdinaryDictationFinalization.Entry] = []
            let finalizer = OrdinaryDictationFinalization(recordings: recordings, settings: settings) { entries.append($0) }
            var disposal: RecordingStore.CaptureDisposal?
            await finalizer.run(operation: op, samples: [Float](repeating: 0.2, count: 8000), window: nil,
                prepare: { _, _ in XCTFail("Queued withdrawal loaded a model"); return nil },
                recognized: { _, _ in XCTFail(); return nil as String? },
                clean: { _ in XCTFail(); return ("", nil) }, completed: { _, _, _ in XCTFail() },
                drain: { XCTAssertEqual(self.recordings.descriptors().count, secure ? 0 : 1) },
                secure: { secure }, saved: { disposal = $0 })
            XCTAssertEqual(entries, secure ? [.resolve] : [.stash, .resolve])
            XCTAssertEqual(recordings.descriptors().filter(\.available).map(\.duration), secure ? [] : [0.5])
            if secure {
                XCTAssertNil(disposal)
            } else {
                XCTAssertTrue(recordings.discard(try XCTUnwrap(disposal)))
            }
            XCTAssertTrue(RecordingStore(directory: recordings.directory, keepAll: false).recordings().isEmpty)
        }
    }

    @MainActor func testWithdrawalInsideWriterReachesPostSaveOwnershipAndRechecksFocus() async throws {
        for secure in [true, false] {
            let op = PendingOperation(name: "Dictation")
            let store = RecordingStore(directory: root.appendingPathComponent("during-write-\(secure)"), keepAll: false,
                writer: { samples, url in
                    try RecordingStore.writeWAV(samples, to: url)
                    op.revoke(withdrawing: true)
                })
            let finalizer = OrdinaryDictationFinalization(recordings: store, settings: settings)
            var captured: RecordingStore.CaptureDisposal?
            await finalizer.run(operation: op, samples: [Float](repeating: 0.2, count: 8000), window: nil,
                prepare: { _, ownership in
                    XCTAssertTrue(op.isWithdrawn)
                    captured = ownership
                    return nil
                }, recognized: { _, _ in XCTFail(); return nil as String? },
                clean: { _ in XCTFail(); return ("", nil) }, completed: { _, _, _ in XCTFail() },
                secure: { secure }, saved: { _ in XCTFail("Already stashed") })
            XCTAssertNotNil(captured)
            XCTAssertEqual(store.descriptors().filter(\.available).map(\.duration), secure ? [] : [0.5])
            XCTAssertEqual(RecordingStore(directory: store.directory, keepAll: false).recordings().count, secure ? 0 : 1)
        }
    }

    @MainActor func testDeliveryBeforeQuitSettlesOnlyOnceAndCannotRecreateAudio() async throws {
        let op = PendingOperation(name: "Dictation"), request = RecognitionRequest(settings: settings.load())
        var resolutions = 0
        let store = RecordingStore(directory: recordings.directory, keepAll: false,
            access: { if case .resolve = $0 { resolutions += 1 } })
        let finalizer = OrdinaryDictationFinalization(recordings: store, settings: settings)
        let client = AutomationRecognition()
        await finalizer.run(operation: op, samples: [Float](repeating: 0.2, count: 8000), window: nil,
            prepare: { _, _ in try! RecognitionHandle(request: request) { _ in client } },
            recognized: { _, raw in
                finalizer.resolve(transcript: raw, secure: false)
                return raw
            }, clean: { ($0, nil) }, completed: { _, _, _ in
                await MainActor.run {
                    XCTAssertEqual(resolutions, 0)
                    finalizer.delivered()
                    XCTAssertEqual(resolutions, 1)
                    op.revoke(withdrawing: true)
                }
            }, secure: { XCTFail("Already delivered"); return false }, saved: { _ in XCTFail("Already delivered") })
        XCTAssertTrue(op.isWithdrawn)
        XCTAssertEqual(resolutions, 1)
        XCTAssertTrue(RecordingStore(directory: store.directory, keepAll: false).recordings().isEmpty)
    }

    @MainActor func testSecureTranscriptNeverBecomesACorpusRecording() async throws {
        for secure in [true, false] {
            var writes = 0
            var duplicate: (() -> Void)?
            let store = RecordingStore(directory: root.appendingPathComponent("corpus-\(secure)"), keepAll: true,
                access: { event in
                    guard case .resolve = event else { return }
                    writes += 1
                    if writes == 1 { duplicate?() }
                })
            let finalizer = OrdinaryDictationFinalization(recordings: store, settings: settings)
            duplicate = { [weak finalizer] in finalizer?.resolve(transcript: nil, secure: false) }
            let request = RecognitionRequest(settings: settings.load())
            await finalizer.run(operation: PendingOperation(name: "Dictation"),
                samples: [Float](repeating: 0.2, count: 8000), window: nil,
                prepare: { _, _ in try! RecognitionHandle(request: request) { _ in AutomationRecognition() } },
                recognized: { _, raw in
                    finalizer.resolve(transcript: raw, secure: secure)
                    XCTAssertEqual(writes, secure ? 1 : 0)
                    finalizer.delivered()
                    return nil as String?
                }, clean: { _ in XCTFail(); return ("", nil) }, completed: { _, _, _ in XCTFail() })
            XCTAssertEqual(writes, 1)
            let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
            XCTAssertEqual(files.filter { $0.hasSuffix(".wav") }.count, secure ? 0 : 1)
            XCTAssertEqual(files.filter { $0.hasSuffix(".hyp.txt") }.count, secure ? 0 : 1)
        }
    }

    @MainActor func testDiscardBetweenDequeueAndStashNeverCreatesRecoveryAudio() async throws {
        let op = PendingOperation(name: "Dictation")
        let store = RecordingStore(directory: recordings.directory, keepAll: false,
            access: { _ in XCTFail("Already discarded before any storage access") })
        let finalizer = OrdinaryDictationFinalization(recordings: store, settings: settings)
        op.revoke(withdrawing: true); op.revoke()
        await finalizer.run(operation: op, samples: [Float](repeating: 0.2, count: 8000), window: nil,
            prepare: { _, _ in XCTFail(); return nil }, recognized: { _, _ in XCTFail(); return nil as Int? },
            clean: { _ in XCTFail(); return ("", nil) }, completed: { _, _, _ in XCTFail() },
            saved: { _ in XCTFail("Discard must not enter recovery") })
        XCTAssertTrue(RecordingStore(directory: recordings.directory, keepAll: false).recordings().isEmpty)
    }
}
