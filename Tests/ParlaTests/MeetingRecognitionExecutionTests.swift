import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

final class MeetingRecognitionExecutionTests: XCTestCase {
    @MainActor func testRequestedAndNilObservedAreDistinctConservativeFacts() throws {
        var settings = Settings(); settings.whisperModelPath = "/private/never-persist/model"; settings.language = "fr"; settings.dictionary = ["Literal"]
        let requested = try MeetingRecognitionExecution.requestedProvenance(request:.init(settings:settings),id:UUID(),generation:1)
        let observed = try MeetingRecognitionExecution.observedProvenance(identity:nil,id:UUID(),generation:1)
        XCTAssertEqual(requested.engine,.whisper); XCTAssertEqual(requested.language,"fr"); XCTAssertTrue(requested.hints); XCTAssertEqual(requested.model,"")
        XCTAssertEqual(observed.engine,.unknown); XCTAssertEqual(observed.artifact,.unknown); XCTAssertEqual(observed.language,""); XCTAssertFalse(observed.hints)
        XCTAssertNil(observed.fileGeneration); XCTAssertEqual(observed.nativeVersion,""); XCTAssertEqual(observed.digest,"")
    }
    @MainActor func testAvailableOverlongProvenanceRefusesRatherThanTruncates() throws {
        var settings = Settings(); settings.whisperModelPath = "/virtual/model"; settings.language = String(repeating:"f",count:65)
        XCTAssertThrowsError(try MeetingRecognitionExecution.requestedProvenance(request:.init(settings:settings),id:UUID(),generation:1))
        settings.recognitionEngine = .invalid
        XCTAssertThrowsError(try MeetingRecognitionExecution.requestedProvenance(request:.init(settings:settings),id:UUID(),generation:1))
    }
    @MainActor func testLoadedExactRegistryRowReusesIDAndGenerationForTwentyParts() throws {
        let execution = MeetingRecognitionExecution(); var settings = Settings(); settings.whisperModelPath = "/virtual/model"
        let request = RecognitionRequest(settings:settings),id = UUID()
        let row = try MeetingRecognitionExecution.requestedProvenance(request:request,id:id,generation:17)
        try execution.prime([row])
        for _ in 0..<20 {
            let context = MeetingRecognitionExecution.Context(session:UUID(),chunk:UUID(),generation:1,intent:UUID(),configuration:.init(settings),selectionEpoch:UUID(),preparationEpoch:nil,authority:.init(),authorize:{true})
            XCTAssertEqual(try execution.prepare(context),row)
        }
    }
    @MainActor func testThirtyTwoRowsRefuseNovelTupleWithoutEviction() throws {
        let execution = MeetingRecognitionExecution(); var settings = Settings(); settings.whisperModelPath = "/virtual/model"
        var rows: [MeetingSession.Provenance] = []
        let languages = WhisperTranscriber.languages
        for i in 0..<32 { settings.language = languages[i].code; rows.append(try MeetingRecognitionExecution.requestedProvenance(request:.init(settings:settings),id:UUID(),generation:1)) }
        try execution.prime(rows); settings.language = languages[32].code
        let context = MeetingRecognitionExecution.Context(session:UUID(),chunk:UUID(),generation:1,intent:UUID(),configuration:.init(settings),selectionEpoch:UUID(),preparationEpoch:nil,authority:.init(),authorize:{true})
        XCTAssertThrowsError(try execution.prepare(context)); try execution.prime(rows)
        settings.language = languages[0].code
        let reused = MeetingRecognitionExecution.Context(session:UUID(),chunk:UUID(),generation:1,intent:UUID(),configuration:.init(settings),selectionEpoch:UUID(),preparationEpoch:nil,authority:.init(),authorize:{true})
        XCTAssertEqual(try execution.prepare(reused),rows[0])
    }
    @MainActor func testSharedQueuePredecessorCancelBeforeDequeueSettlesActualChain() async throws {
        let r = try MeetingHubRig(),gate = HubOwnedLatch(); defer { gate.open(); r.release() }
        let execution = MeetingRecognitionExecution(), authority = MeetingRecognitionExecution.Authority()
        let context = MeetingRecognitionExecution.Context(session:UUID(),chunk:UUID(),generation:1,intent:UUID(),configuration:.init(r.settings.current),selectionEpoch:r.selectedEpoch,preparationEpoch:nil,authority:authority,authorize:{true})
        let row = try execution.prepare(context)
        let job = MeetingRecognitionExecution.Job(bytes:Data(),context:context,requested:row,diagnostics:DiagnosticStore())
        var factories = 0
        let predecessor = Task { await gate.wait() }
        let next = MeetingRecognitionExecution.enqueue(previous:predecessor,admission:r.localAdmission,job:job,settings:r.store,enter:{XCTFail("Canceled before dequeue")},load:{request in factories += 1; return try RecognitionHandle(request:request,load:{_ in HubLiteralRecognizer(gate:nil)})})!
        job.revoke(); XCTAssertFalse(job.operation.hasExited); gate.open()
        guard await hubComplete({await next.value}) else { return }
        XCTAssertTrue(job.operation.hasExited); XCTAssertEqual(factories,0)
    }
    @MainActor func testExplicitRawTranscriptionAndVerifiedCopyViaProductionController() async throws {
        let r = try MeetingHubRig(); defer { r.release() }
        r.controller.openPage(); guard await hubComplete({await r.controller.drainActions()}) else { return }
        r.controller.startConsentedRecording(); guard await hubComplete({await r.controller.drainActions()}) else { return }
        guard await hubEntered([r.engine.started]) else { return }
        r.engine.emit([Float](repeating:0.5,count:8000)); r.controller.stopAndSave()
        guard await hubComplete({await r.controller.drainActions()}) else { return }
        XCTAssertEqual(r.enqueues,0); r.controller.transcribeRemaining()
        guard await hubComplete({await r.controller.drainActions()}) else { return }
        XCTAssertEqual(r.enqueues,1); XCTAssertEqual(r.controller.model.metadata?.provenance.count,2)
        r.controller.copyText(); guard await hubComplete({await r.controller.drainActions()}) else { return }
        XCTAssertEqual(r.copies,["Literal raw text\nkept verbatim."])
    }
    @MainActor func testSavedSettingsEventRevokesHeldConsumerAndCannotRestartIt() async throws {
        let r = try MeetingHubRig(),gate = HubOwnedLatch(); defer { gate.open(); r.release() }; r.consumerGate = gate
        let entered = XCTestExpectation(description:"actual recognizer entered before settings event")
        r.consumerEntered = entered
        r.controller.openPage(); guard await hubComplete({await r.controller.drainActions()}) else { return }
        r.controller.startConsentedRecording(); guard await hubComplete({await r.controller.drainActions()}) else { return }
        guard await hubEntered([r.engine.started]) else { return }
        r.engine.emit([Float](repeating:0.5,count:8000)); r.controller.stopAndSave()
        guard await hubComplete({await r.controller.drainActions()}) else { return }
        r.controller.transcribeRemaining()
        guard await hubEntered([entered]) else {return}
        var changed = r.settings.current; changed.language = "fr"; r.settings.current = changed; r.changedSettings()
        r.controller.reserveShutdown(); XCTAssertFalse(r.controller.restartReady())
        let drain = HubRestartDrain(r.controller);guard await hubEntered([drain.entered]) else {return}
        XCTAssertFalse(drain.returned);gate.open()
        guard await hubEntered([drain.exited]) else {return}
        XCTAssertEqual(drain.allowed,true)
        XCTAssertEqual(r.controller.model.metadata?.chunks.filter {$0.accepted != nil}.count,0)
    }
}


extension MeetingRecognitionExecutionTests {
    @MainActor func testRequestedAndObservedNoveltyAtThirtyTwoPreservesDurablePrefixBeforeReserve() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({do {try await r.seed(2);try await r.transcribe(0)} catch {XCTFail("prefix failed")}}) else {return}
        let prefix = try XCTUnwrap(r.owner.metadata?.chunks[0].accepted),originalSettings = r.settings.current
        // Fill only the bounded registry, with failed requested attempts; no capacity/chunk campaign.
        let languages = WhisperTranscriber.languages.filter { $0.code != originalSettings.language }
        for i in 0..<30 {
            var settings = r.settings.current;settings.language = languages[i].code
            let row = try MeetingRecognitionExecution.requestedProvenance(request:.init(settings:settings),id:UUID(),generation:1)
            let token = try r.owner.store.beginAttempt(chunk:r.ids[1],requested:row,authorized:{true})
            _ = try r.owner.store.finishAttempt(token,canceled:false,authorized:{true})
        }
        guard await hubComplete({do {try await r.owner.openMetadata()} catch {XCTFail("registry refresh failed")}}) else {return}
        let full = try XCTUnwrap(r.owner.metadata);XCTAssertEqual(full.provenance.count,32)
        let jobs = r.jobs.count,revision = full.revision,events = r.bottom.events.count
        var novel = r.settings.current;novel.language = languages[30].code;r.settings.current = novel
        guard await hubComplete({do {try await r.transcribe(1);XCTFail("requested novelty must refuse before attempt")} catch {}}) else {return}
        XCTAssertEqual(r.jobs.count,jobs);XCTAssertEqual(try r.owner.store.metadata()?.revision,revision);XCTAssertEqual(r.bottom.events.count,events)
        r.settings.current = originalSettings
        r.identity = RecognitionIdentity(engine:.appleSpeech,selection:.appleSpeech(locale:"fr-FR"),artifact:.systemAssetsRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:UUID())
        let startEvents = r.bottom.events.count
        guard await hubComplete({do {try await r.transcribe(1);XCTFail("observed novelty must refuse before result reserve")} catch {}}) else {return}
        XCTAssertEqual(r.jobs.count,jobs+1)
        XCTAssertFalse(r.bottom.events.dropFirst(startEvents).contains {$0.0 == "exclusive-create" && $0.1?.hasSuffix(".result.pending") == true})
        XCTAssertEqual(r.owner.metadata?.provenance,full.provenance)
        XCTAssertEqual(r.owner.metadata?.chunks[0].accepted,prefix);XCTAssertNil(r.owner.metadata?.chunks[1].accepted)
        XCTAssertTrue(r.bottom.names.contains(prefix.id.uuidString.lowercased()+".raw.txt"))
        guard await hubComplete({do {try await r.detach()} catch {XCTFail("detach failed")}}) else {return}
    }
    @MainActor func testFiniteConservativeObservedCatalogCustomAppleAndInvalidMapping() throws {
        let runtime = RecognitionRuntime(nativeVersion:"literal-native",buildScope:"literal-build",adapterRevision:7,compute:.init(defaultsRevision:9))
        let generation = RecognitionFileGeneration(bytes:123,modified:4,changed:5,fileNumber:6)
        let catalog = RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/never/persist"),artifact:.admittedCatalog(id:"literal-id",expectedSHA256:String(repeating:"a",count:64),expectedBytes:123),generation:generation,runtime:runtime,unknownRevisionScope:nil)
        let c = try MeetingRecognitionExecution.observedProvenance(identity:catalog,id:UUID(),generation:17)
        XCTAssertEqual(c.role,.observed);XCTAssertEqual(c.engine,.whisper);XCTAssertEqual(c.artifact,.unknown)
        XCTAssertEqual(c.catalogID,"literal-id");XCTAssertEqual(c.digest,String(repeating:"a",count:64));XCTAssertEqual(c.expectedBytes,123)
        XCTAssertEqual(c.nativeVersion,"literal-native");XCTAssertEqual(c.buildScope,"literal-build");XCTAssertEqual(c.adapter,7);XCTAssertEqual(c.compute,9)
        XCTAssertEqual(c.language,"");XCTAssertEqual(c.model,"");XCTAssertNil(c.fileGeneration)
        let custom = RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/private/model"),artifact:.customRevisionUnknown,generation:generation,runtime:nil,unknownRevisionScope:UUID())
        let u = try MeetingRecognitionExecution.observedProvenance(identity:custom,id:UUID(),generation:1)
        XCTAssertEqual(u.artifact,.customUnknown);XCTAssertEqual(u.model,"");XCTAssertEqual(u.digest,"");XCTAssertEqual(u.expectedBytes,0);XCTAssertNil(u.fileGeneration)
        let apple = RecognitionIdentity(engine:.appleSpeech,selection:.appleSpeech(locale:"fr-FR"),artifact:.systemAssetsRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:UUID())
        let a = try MeetingRecognitionExecution.observedProvenance(identity:apple,id:UUID(),generation:1)
        XCTAssertEqual(a.artifact,.systemUnknown);XCTAssertEqual(a.language,"fr-FR");XCTAssertEqual(a.systemScope,"");XCTAssertEqual(a.verification,"")
        var appleRequest = Settings();appleRequest.whisperModelPath = "/virtual/model";appleRequest.recognitionEngine = .appleSpeech;appleRequest.appleSpeechLocale = "en-US";appleRequest.language = "fr"
        let requestedApple = try MeetingRecognitionExecution.requestedProvenance(request:.init(settings:appleRequest),id:UUID(),generation:1)
        XCTAssertEqual(requestedApple.engine,.appleSpeech);XCTAssertEqual(requestedApple.language,"fr_FR");XCTAssertEqual(requestedApple.artifact,.unknown);XCTAssertEqual(requestedApple.systemScope,"")
        for invalid in [
            RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/v"),artifact:.admittedCatalog(id:"x",expectedSHA256:"invalid",expectedBytes:1),generation:nil,runtime:nil,unknownRevisionScope:nil),
            RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/v"),artifact:.customRevisionUnknown,generation:nil,runtime:.init(nativeVersion:"x",buildScope:"",compute:.init(defaultsRevision:-1)),unknownRevisionScope:nil),
            RecognitionIdentity(engine:.invalid,selection:.invalid,artifact:.customRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:nil),
            RecognitionIdentity(engine:.appleSpeech,selection:.whisper(localPath:"/v"),artifact:.customRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:nil),
            RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/v"),artifact:.systemAssetsRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:nil),
            RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/v"),artifact:.admittedCatalog(id:"x",expectedSHA256:String(repeating:"a",count:64),expectedBytes:-1),generation:nil,runtime:nil,unknownRevisionScope:nil),
            RecognitionIdentity(engine:.appleSpeech,selection:.appleSpeech(locale:String(repeating:"x",count:65)),artifact:.systemAssetsRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:nil),
            RecognitionIdentity(engine:.whisper,selection:.whisper(localPath:"/v"),artifact:.customRevisionUnknown,generation:nil,runtime:.init(nativeVersion:"x",buildScope:"",adapterRevision:-1),unknownRevisionScope:nil)
        ] {XCTAssertThrowsError(try MeetingRecognitionExecution.observedProvenance(identity:invalid,id:UUID(),generation:1))}
    }
}


extension MeetingRecognitionExecutionTests {
    @MainActor func testQueuedMeetingJobAndActualDrainWaitForPredecessorWithoutFactoryEntry() async throws {
        let r = try MeetingHubRig(),gate = HubOwnedLatch();defer {gate.open();r.release()}
        guard await hubSaved(r) else {return}
        let predecessorEntered = XCTestExpectation(description:"shared predecessor actually entered")
        let enqueued = XCTestExpectation(description:"meeting appended to actual shared lane")
        let predecessorExit = XCTestExpectation(description:"shared predecessor actually returned")
        r.processTask = Task {predecessorEntered.fulfill();await gate.wait();predecessorExit.fulfill()}
        guard await hubEntered([predecessorEntered]) else {return}
        r.enqueued = enqueued;r.controller.transcribeRemaining()
        guard await hubEntered([enqueued]) else {return}
        let job = try XCTUnwrap(r.recognitionJobs.first)
        XCTAssertEqual(r.loads,0);XCTAssertFalse(job.operation.hasExited)
        XCTAssertTrue(r.controller.reserveRestart());let drain = HubRestartDrain(r.controller)
        guard await hubEntered([drain.entered]) else {return}
        XCTAssertFalse(drain.returned);XCTAssertFalse(r.controller.restartReady());XCTAssertEqual(r.loads,0)
        gate.open();guard await hubEntered([predecessorExit,drain.exited]) else {return}
        XCTAssertEqual(drain.allowed,true);XCTAssertTrue(job.operation.hasExited);XCTAssertEqual(r.loads,0)
        XCTAssertEqual(r.controller.model.metadata?.chunks.filter {$0.accepted != nil}.count,0);XCTAssertFalse(gate.timedOut)
    }
}


extension MeetingRecognitionExecutionTests {
    @MainActor func testActualControllerAcceptedPrefixFailureAndExplicitOrderedResumeNeverRewritePrefix() async throws {
        let seed = MeetingSequenceRig()
        guard await hubComplete({do {try await seed.seed(3,speech:true);try await seed.detach()} catch {XCTFail("durable source setup failed")}}) else {return}
        let r = try MeetingHubRig(bottom:seed.bottom);defer {r.release()}
        var failSecond = true
        r.recognitionText = {job in
            let index = seed.ids.firstIndex(of:job.context.chunk)!
            return failSecond && index == 1 ? nil : "literal-\(index)"
        }
        r.controller.openPage();guard await hubComplete({await r.controller.drainActions()}) else {return}
        XCTAssertEqual(r.controller.model.metadata?.chunks.map(\.id),seed.ids)
        r.controller.transcribeRemaining();guard await hubComplete({await r.controller.drainActions()}) else {return}
        XCTAssertEqual(r.recognitionJobs.map {$0.context.chunk},[seed.ids[0],seed.ids[1]])
        let prefix = try XCTUnwrap(r.controller.model.metadata?.chunks[0].accepted)
        let prefixName = prefix.id.uuidString.lowercased()+".raw.txt"
        let prefixBytes = try XCTUnwrap(seed.bottom.rootNode?.children[prefixName]).bytes(0,prefix.bytes)
        XCTAssertNil(r.controller.model.metadata?.chunks[1].accepted);XCTAssertNil(r.controller.model.metadata?.chunks[2].accepted)
        failSecond = false;r.controller.transcribeRemaining()
        guard await hubComplete({await r.controller.drainActions()}) else {return}
        XCTAssertEqual(r.recognitionJobs.map {$0.context.chunk},[seed.ids[0],seed.ids[1],seed.ids[1],seed.ids[2]])
        XCTAssertEqual(r.controller.model.metadata?.chunks[0].accepted,prefix)
        XCTAssertEqual(seed.bottom.rootNode?.children[prefixName]?.bytes(0,prefix.bytes),prefixBytes)
        XCTAssertEqual(r.controller.model.metadata?.chunks.compactMap(\.accepted).count,3)
        r.controller.copyText();guard await hubComplete({await r.controller.drainActions()}) else {return}
        XCTAssertEqual(r.copies,["literal-0\n\nliteral-1\n\nliteral-2"])
        XCTAssertEqual(r.engine.starts.value,0)
        r.controller.reserveShutdown();let drain = HubRestartDrain(r.controller)
        guard await hubEntered([drain.entered,drain.exited]) else {return}
        XCTAssertEqual(drain.allowed,true);XCTAssertTrue(r.bottom.descriptors.isEmpty)
    }
}


/// Lane 04: Whisper is asked for timed cues; the accepted bytes stay exactly the untimed raw text.
final class ExecutionLiteralClient: RecognitionClient, @unchecked Sendable {
    let text: String, cues: [RecognitionSegments.Cue], timing: Bool, languages: RecognitionCapabilities.ModelLanguages
    private let lock = NSLock(); private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    var capabilities: RecognitionCapabilities { .init(modelLanguages:languages) }
    init(text: String,cues: [RecognitionSegments.Cue],timing: Bool = true,languages: RecognitionCapabilities.ModelLanguages = .unknown) {
        self.text = text; self.cues = cues; self.timing = timing; self.languages = languages
    }
    func transcribe(_ samples: [Float],initialPrompt: String?,language: String?,shouldAbort: (() -> Bool)?) async -> String? {
        lock.withLock { log.append("untimed") }; return text
    }
    func recognizeTimed(_ samples: [Float],initialPrompt: String?,language: String?,shouldAbort: (() -> Bool)?) async -> RecognitionNativeOutcome {
        lock.withLock { log.append("timed") }
        guard timing,let segments = try? RecognitionSegments(clock:.whisper191PCM10ms,sourceSampleCount:samples.count,cues:cues) else { return .failed(.unsupportedCapability) }
        return .completed(.init(text:text,segments:segments))
    }
}
extension MeetingRecognitionExecutionTests {
    private static let text = "Literal raw text\nkept verbatim."
    private static let cues = [RecognitionSegments.Cue(text:"Literal raw text",start:0,end:20),RecognitionSegments.Cue(text:"kept verbatim.",start:20,end:50)]
    /// 8000 frames of 16 kHz mono PCM16 speech-level audio.
    private static func wav(frames: Int = 8000) -> Data {
        func le(_ n: Int,_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded:n >> ($0*8)) }) }
        var bytes = Data("RIFF".utf8) + le(36+frames*2,4) + Data("WAVEfmt ".utf8) + le(16,4) + le(1,2) + le(1,2)
        bytes += le(16_000,4) + le(32_000,4) + le(2,2) + le(16,2) + Data("data".utf8) + le(frames*2,4)
        for i in 0..<frames { bytes += le(i % 2 == 0 ? 8192 : -8192,2) }
        return bytes
    }
    @MainActor private func execute(_ settings: Settings,_ client: ExecutionLiteralClient) async throws -> (bytes: Data,segments: RecognitionSegments?) {
        try await execute(settings) { request,_ in
            if request.selection.engine == .whisper { return try RecognitionHandle(request:request,load:{_ in client}) }
            let identity = RecognitionIdentity(engine:request.selection.engine,selection:request.selection,artifact:.systemAssetsRevisionUnknown,generation:nil,runtime:nil,unknownRevisionScope:UUID())
            return RecognitionHandle(owner:RecognitionResident(request:request,identity:identity,instance:UUID(),client:client),capture:UUID())
        }
    }
    @MainActor private func execute(_ settings: Settings,load: @escaping (RecognitionRequest,PendingOperation) async throws -> RecognitionHandle) async throws -> (bytes: Data,segments: RecognitionSegments?) {
        let r = try MeetingHubRig(); defer { r.release() }
        r.settings.current = settings
        let request = RecognitionRequest(settings:settings)
        let context = MeetingRecognitionExecution.Context(session:UUID(),chunk:UUID(),generation:1,intent:UUID(),configuration:.init(settings),selectionEpoch:UUID(),preparationEpoch:nil,authority:.init(),authorize:{true})
        let job = MeetingRecognitionExecution.Job(bytes:Self.wav(),context:context,requested:try MeetingRecognitionExecution.requestedProvenance(request:request,id:UUID(),generation:1),diagnostics:DiagnosticStore())
        await MeetingRecognitionExecution.execute(job,settings:r.store,enter:{},load:{ try await load($0,job.operation) })
        job.operation.finish()
        return (try job.take().get().0,job.segments)
    }
    @MainActor func testWhisperRequestsTimedAndKeepsRawBytesIdentical() async throws {
        var settings = HubSavedSettings().current; settings.recognitionEngine = .whisper
        let client = ExecutionLiteralClient(text:Self.text,cues:Self.cues)
        let timed = try await execute(settings,client)
        XCTAssertEqual(client.calls,["timed"])
        XCTAssertEqual(timed.segments?.cues,Self.cues)
        // The untimed call the meeting path made before lane 04, on the same audio and client.
        let untimed = try await FileRecognitionBatch.runResult(request:.init(settings:settings),operation:PendingOperation(name:"untimed reference"),
            samples:{ try ImportedAudio.decode(Self.wav(),canceled:{false}).samples },validate:{},active:{true},authorize:{true},rawOnly:true,timed:false,
            load:{ try RecognitionHandle(request:$0,load:{_ in client}) })
        XCTAssertEqual(timed.bytes,Data(untimed.raw.utf8)); XCTAssertEqual(timed.bytes,Data(Self.text.utf8))
    }
    @MainActor func testAppleDeadlineIsAFailedMeetingChunkInsteadOfSilence() async throws {
        let native = AppleOriginSession(), factory = native.factory(finishingAt: 60)
        do {
            _ = try await execute(AppleOwnerRig().saved) { request, operation in
                try await RecognitionAcquisition.acquire(request: request, resident: nil, factory: factory, operation: operation)
            }
            XCTFail("Late text accepted")
        } catch let failure as RecordingStore.Failure {
            XCTAssertEqual(failure.message, "Apple Speech took too long. Try again.")
        }
        XCTAssertEqual(native.calls, 1)
    }

    @MainActor func testAppleSpeechRequestsUntimedAndReturnsNoCues() async throws {
        var settings = HubSavedSettings().current; settings.recognitionEngine = .appleSpeech; settings.appleSpeechLocale = "en-US"
        let client = ExecutionLiteralClient(text:Self.text,cues:Self.cues)
        let result = try await execute(settings,client)
        XCTAssertEqual(client.calls,["untimed"]); XCTAssertNil(result.segments)
        XCTAssertEqual(result.bytes,Data(Self.text.utf8))
    }
    /// A multilingual Whisper model with no pinned language can't time a file. It is asked for the untimed pass
    /// up front, never a timed one first; the chunk still gets its text.
    @MainActor func testWhisperWithoutTimingFallsBackToOneUntimedPass() async throws {
        var settings = HubSavedSettings().current; settings.recognitionEngine = .whisper; settings.language = nil
        let client = ExecutionLiteralClient(text:Self.text,cues:Self.cues,timing:false,languages:.multilingual)
        let result = try await execute(settings,client)
        XCTAssertEqual(client.calls,["untimed"]); XCTAssertNil(result.segments)
        XCTAssertEqual(result.bytes,Data(Self.text.utf8))
    }
    /// Fix round 1: under Safe Start a refused first request refuses every later request on that handle, so the
    /// untimed pass must be the first request. Real preparation owner, factory and Whisper adapter; fake C calls.
    @MainActor func testMultilingualWhisperUnderSafeStartGetsUntimedTextOnItsFirstRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parla-prep-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:root) }
        let consent = UUID(), selection = UUID(), build = PreparationBuild(app:UUID(),native:UUID(),architecture:"arm64")
        let core = RecognitionPreparation(storage:{ try PrivatePreparationStorage(root:root.appendingPathComponent("health")) },build:{ build })
        try core.prepareConsent(consent); core.configure(enabled:true,consent:consent,selection:selection)
        let line = strdup("Literal raw text")!; defer { free(line) }
        let calls = NSLock(); var timedFlags: [Bool] = []
        var api = WhisperCContext.API(); api.multilingual = true
        api.knowsLanguage = { $0 == "en" }; api.spokenLanguage = { "en" }
        api.full = { params,_,_ in calls.withLock { timedFlags.append(!params.no_timestamps) }; return 0 }
        api.count = { 1 }; api.text = { _ in UnsafePointer(line) }; api.start = { _ in 0 }; api.end = { _ in 50 }
        var factory = RecognitionFactory(native:{ _,_ in WhisperCContext(api:api) },runtime:{ .init(nativeVersion:"fake",buildScope:"lane04") },
            metadata:{ _ in nil },admit:{ _,_ in })
        factory.directory = URL(fileURLWithPath:"/owned"); factory.preparation = core
        let model = try XCTUnwrap(ModelCatalog.multilingualEquivalent(for: ModelCatalog.default.filename))
        factory.metadata = { _ in .init(bytes:model.bytes,modified:7,fileNumber:4) }
        factory.guardedNative = { _,_,permit in try permit.nativeEntry { WhisperCContext(api:api) } }
        var settings = HubSavedSettings().current; settings.recognitionEngine = .whisper; settings.language = nil
        settings.whisperModelPath = "/owned/" + model.filename
        settings.nativePreparationSafeStartEnabled = true; settings.nativePreparationConsent = consent
        let result = try await execute(settings) { request,operation in
            try await factory.acquire(request:request,operation:operation,selectionEpoch:selection,preparationEpoch:core.admissionEpoch)
        }
        XCTAssertEqual(String(data:result.bytes,encoding:.utf8),"Literal raw text"); XCTAssertNil(result.segments)
        XCTAssertFalse(calls.withLock { timedFlags }.isEmpty); XCTAssertFalse(calls.withLock { timedFlags }.contains(true), "no timed native call")
    }
}
