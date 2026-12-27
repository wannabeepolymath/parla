import Darwin
import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

final class LifecycleMeetingBottom: MeetingStorageBottom {
    enum Cut: Error { case injected }
    final class Node {
        enum Body { case metadata(Data), source(Data,Int), raw(UInt8,Int) }
        var s = stat(), children: [String:Node] = [:], body: Body = .metadata(Data()), name: String, locked = false, privateRoot = false
        init(name: String, inode: UInt64, directory: Bool) {
            self.name = name; s.st_dev = 1; s.st_ino = inode; s.st_uid = 501; s.st_nlink = 1
            s.st_mode = directory ? mode_t(S_IFDIR | 0o700) : mode_t(S_IFREG | 0o600)
            s.st_birthtimespec.tv_sec = 1; s.st_mtimespec.tv_sec = 1; s.st_ctimespec.tv_sec = 1
        }
        var length: Int { switch body { case .metadata(let d):return d.count; case .source(_,let n),.raw(_,let n):return n } }
        func bytes(_ offset: Int, _ maximum: Int) -> Data {
            let n = min(maximum,max(0,length-offset))
            switch body {
            case .metadata(let d): return d.subdata(in:offset..<offset+n)
            case .raw(let c,_): return Data(repeating:c,count:n)
            case .source(let header,_):
                var data = Data(repeating:0,count:n)
                if offset < header.count { let end = min(header.count,offset+n); data.replaceSubrange(0..<end-offset,with:header[offset..<end]) }; return data
            }
        }
    }
    final class Descriptor { let node: Node; var position = 0, stream = false, flocked = false; init(_ node: Node) { self.node = node } }
    private static let counterLock = NSLock(); private static var counter: UInt64 = 100
    let registryScope = MeetingStorageContext()
    var registryDomain: MeetingRegistryDomain { .virtual(registryScope) }
    let uid: uid_t = 501, rootURL: URL, top: Node
    private var nextInode: UInt64, nextFD: Int32 = 100
    var descriptors: [Int32:Descriptor] = [:], rootNode: Node?
    var tick: TimeInterval = 0, space = Int64.max, ancestorACL = 0, writeLimit = Int.max, interruptWrites = false
    var closeFailureAt: Int?, closeCount = 0, closes: [Int32] = [], payloadReads = 0, writes = 0, calls = 0
    // Opt-in for stream byte oracles. Existing foundation fixtures keep their compact zero-source default.
    var retainSourceBytes = false, retainResultBytes = false
    var openFault: ((Int32?,String,MeetingOpenMode) throws -> Void)?
    var namedFault: ((Int32,String) throws -> Void)?
    var openedFDs: [Int32] = [], streamCloses: [Int32] = [], openNames: [String] = [], namedNames: [String] = []
    var uptimeReads = 0, uptimeHook: (() -> Void)?
    var observe: ((String,String?) -> Void)?
    var events: [(String,String?)] = [], cut: Int?, advanceAtWrite = false
    init(depth: Int = 12) {
        let base = Self.counterLock.withLock { Self.counter += 1; return Self.counter * 1_000_000 }
        nextInode = base; top = Node(name:"/",inode:base,directory:true)
        let parts = (0..<depth-1).map { "p\($0)" } + ["meeting"]
        rootURL = URL(fileURLWithPath:"/"+parts.joined(separator:"/"),isDirectory:true)
        var node = top
        for name in parts.dropLast() { nextInode += 1; let child = Node(name:name,inode:nextInode,directory:true); node.children[name] = child; node = child }
    }
    func uptime() -> TimeInterval { uptimeReads += 1; uptimeHook?(); return tick }
    func checkpoint(_ operation: String, name: String?) throws {
        observe?(operation,name); events.append((operation,name)); if advanceAtWrite && operation == "write" { tick += 31 }
        if events.count-1 == cut { throw Cut.injected }
    }
    func reset(cut: Int? = nil) { events.removeAll(); self.cut = cut }
    func open(parent: Int32?, name: String, mode: MeetingOpenMode) throws -> Int32 {
        calls += 1; openNames.append(name); try openFault?(parent,name,mode); let node: Node
        if let parent {
            guard let p = descriptors[parent]?.node else { throw MeetingStorageFault.io }
            if mode == .exclusive {
                guard p.children[name] == nil else { throw MeetingStorageFault.io }; nextInode += 1
                let child = Node(name:name,inode:nextInode,directory:false)
                if name.hasSuffix(".source.pending"),!retainSourceBytes { child.body = .source(Data(),0) }
                if name.hasSuffix(".result.pending"), !retainResultBytes { child.body = .raw(81,0) }
                p.children[name] = child; node = child
            } else { guard let existing = p.children[name] else { throw MeetingStorageFault.missing }; node = existing }
        } else { guard name == "/",mode == .directory else { throw MeetingStorageFault.io }; node = top }
        nextFD += 1; descriptors[nextFD] = .init(node); openedFDs.append(nextFD); return nextFD
    }
    func mkdir(parent: Int32, name: String) throws {
        calls += 1; guard let p = descriptors[parent]?.node,p.children[name] == nil else { throw MeetingStorageFault.io }
        nextInode += 1; let node = Node(name:name,inode:nextInode,directory:true); p.children[name] = node
        if name == "meeting" { node.privateRoot = true; rootNode = node }
    }
    func inspect(_ fd: Int32) throws -> stat { calls += 1; guard let node = descriptors[fd]?.node else { throw MeetingStorageFault.io }; return node.s }
    func named(parent: Int32, name: String) throws -> stat? { calls += 1; namedNames.append(name); try namedFault?(parent,name); guard let p = descriptors[parent]?.node else { throw MeetingStorageFault.io }; return p.children[name]?.s }
    func volume(_ fd: Int32) throws -> MeetingVolume { calls += 1; guard descriptors[fd] != nil else { throw MeetingStorageFault.io }; return .init(local:true,name:"apfs") }
    func finderAlias(_ fd: Int32) throws -> Bool { calls += 1; guard descriptors[fd] != nil else { throw MeetingStorageFault.io }; return false }
    func denyACLCount(_ fd: Int32, maximum: Int, check: () throws -> Void) throws -> Int { calls += 1; guard let n = descriptors[fd]?.node else { throw MeetingStorageFault.io }; let count = n.s.st_mode & S_IFMT == S_IFDIR && !n.privateRoot ? ancestorACL : 0; guard count >= 0,count <= maximum else { throw MeetingStorageFault.io }; for _ in 0...count { try check() }; return count }
    func flock(_ fd: Int32) throws { calls += 1; guard let d = descriptors[fd],!d.node.locked else { throw SavedAudioImportStorage.Failure.contended }; d.node.locked = true; d.flocked = true }
    func duplicate(_ fd: Int32) throws -> Int32 { calls += 1; guard let d = descriptors[fd] else { throw MeetingStorageFault.io }; nextFD += 1; descriptors[nextFD] = .init(d.node); return nextFD }
    func makeStream(_ fd: Int32) throws { calls += 1; guard let d = descriptors[fd] else { throw MeetingStorageFault.io }; d.stream = true; d.position = 0 }
    func nextName(_ stream: Int32) throws -> String? {
        calls += 1; guard let d = descriptors[stream],d.stream else { throw MeetingStorageFault.io }
        let names = [".",".."]+d.node.children.keys.sorted(); guard d.position < names.count else { return nil }; defer { d.position += 1 }; return names[d.position]
    }
    func closeStream(_ stream: Int32) throws { streamCloses.append(stream); try close(stream) }
    func read(_ fd: Int32, maximum: Int) throws -> Data {
        calls += 1; guard let d = descriptors[fd],maximum <= 65_536 else { throw MeetingStorageFault.io }
        if d.node.name.hasSuffix(".wav") || d.node.name.hasSuffix(".pending") || d.node.name.hasSuffix(".raw.txt") { payloadReads += 1 }
        let bytes = d.node.bytes(d.position,maximum); d.position += bytes.count; return bytes
    }
    func write(_ fd: Int32, bytes: Data) throws -> Int {
        calls += 1; writes += 1; if interruptWrites { throw MeetingStorageFault.interrupted }
        guard let d = descriptors[fd],d.position == d.node.length else { throw MeetingStorageFault.io }
        let n = min(writeLimit,bytes.count), data = bytes.prefix(n)
        switch d.node.body {
        case .metadata(var prior): prior.append(data); d.node.body = .metadata(prior)
        case .raw(_,let count): let c = data.first ?? UInt8(81); guard data.allSatisfy({$0 == c}) else { throw MeetingStorageFault.io }; d.node.body = .raw(c,count+n)
        case .source(var header,let count):
            let headerCount = min(n,max(0,44-header.count)); header.append(data.prefix(headerCount))
            guard data.dropFirst(headerCount).allSatisfy({$0 == 0}) else { throw MeetingStorageFault.io }; d.node.body = .source(header,count+n)
        }
        d.position += n; d.node.s.st_size = off_t(d.node.length); d.node.s.st_mtimespec.tv_sec += 1; d.node.s.st_ctimespec.tv_sec += 1; return n
    }
    func freeBytes(_ fd: Int32) throws -> Int64 { calls += 1; guard descriptors[fd] != nil else { throw MeetingStorageFault.io }; return space }
    func sync(_ fd: Int32) throws { calls += 1; guard descriptors[fd] != nil else { throw MeetingStorageFault.io } }
    func rename(parent: Int32, from: String, to: String) throws {
        calls += 1; guard let p = descriptors[parent]?.node,let source = p.children.removeValue(forKey:from) else { throw MeetingStorageFault.io }
        p.children[to] = source; source.name = to; source.s.st_ctimespec.tv_sec += 1
    }
    func unlink(parent: Int32, name: String, directory: Bool) throws {
        calls += 1; guard let p = descriptors[parent]?.node,let child = p.children[name],!directory || child.children.isEmpty else { throw MeetingStorageFault.io }
        p.children.removeValue(forKey:name); child.s.st_nlink = 0; child.s.st_ctimespec.tv_sec += 1
    }
    func close(_ fd: Int32) throws {
        calls += 1; guard let d = descriptors.removeValue(forKey:fd) else { throw MeetingStorageFault.io }; if d.flocked { d.node.locked = false }
        closes.append(fd); closeCount += 1; if closeCount == closeFailureAt { throw MeetingStorageFault.io }
    }
    func add(_ name: String, data: Data = Data()) throws {
        guard let rootNode else { throw MeetingStorageFault.io }; nextInode += 1; let node = Node(name:name,inode:nextInode,directory:false); node.body = .metadata(data); node.s.st_size = off_t(data.count); rootNode.children[name] = node
    }
    var names: Set<String> { Set(rootNode?.children.keys.map { $0 } ?? []) }
    var metadata: Data { rootNode?.children["manifest.json"]?.bytes(0,524_288) ?? Data() }
}

private func lifecycleID(_ n: UInt64) -> UUID { UUID(uuidString:String(format:"00000000-0000-0000-0000-%012llx",n))! }
private func lifecycleWAV(frames: Int = 8_000) -> Data {
    func le(_ n: Int,_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded:n >> ($0*8)) }) }
    var bytes = Data("RIFF".utf8)
    bytes.append(le(36+frames*2,4))
    bytes.append(Data("WAVEfmt ".utf8))
    bytes.append(le(16,4))
    bytes.append(le(1,2))
    bytes.append(le(1,2))
    bytes.append(le(16_000,4))
    bytes.append(le(32_000,4))
    bytes.append(le(2,2))
    bytes.append(le(16,2))
    bytes.append(Data("data".utf8))
    bytes.append(le(frames*2,4))
    bytes.append(Data(repeating:0,count:frames*2))
    return bytes
}
private func lifecycleProvenance(_ observed: Bool) throws -> MeetingSession.Provenance {
    try .init(id:lifecycleID(observed ? 501 : 500),generation:1,role:observed ? .observed : .requested,engine:.unknown,artifact:.unknown,catalogID:"",language:"",model:"",filter:"",nativeVersion:"",buildScope:"",systemScope:"",verification:"",computeScope:"",digest:"",helperDigest:"",releaseDigest:"",sdkRevision:"",modelRevision:"",expectedBytes:0,fileGeneration:nil,adapter:0,compute:0,hints:false)
}
private actor MeetingLifecycleGate {
    private var opened = false, waiters: [CheckedContinuation<Void,Never>] = []
    func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
    func open() { opened = true; let pending = waiters; waiters.removeAll(); for waiter in pending { waiter.resume() } }
}
private final class LifecycleHeldWrite: @unchecked Sendable {
    private let lock = NSLock(), release = DispatchSemaphore(value:0)
    private var armed = true, sawIntent = false, deliveredIntent = false
    private var entered = false, timedOut = false
    let enteredExpectation: XCTestExpectation, intentExpectation: XCTestExpectation
    init(entered: XCTestExpectation, intent: XCTestExpectation) { enteredExpectation = entered; intentExpectation = intent }
    func observe(_ operation: String, _ name: String?) {
        let hold = lock.withLock { () -> Bool in
            guard armed,operation == "write",name?.hasSuffix(".source.pending") == true else { return false }
            armed = false; entered = true; return true
        }
        if hold {
            enteredExpectation.fulfill()
            if release.wait(timeout:.now()+10) == .timedOut { lock.withLock { timedOut = true } }
        }
        let intent = lock.withLock { () -> Bool in
            if operation == "exclusive-create",name?.hasSuffix(".delete") == true { sawIntent = true }
            guard sawIntent,!deliveredIntent,operation == "before-outward-receipt" else { return false }
            deliveredIntent = true; return true
        }
        if intent { intentExpectation.fulfill() }
    }
    var didEnter: Bool { lock.withLock { entered } }
    var didTimeOut: Bool { lock.withLock { timedOut } }
    func open() { release.signal() }
}
private actor MeetingDeadlineGate {
    private var opened = false
    private var waiters: [UUID:(CheckedContinuation<Bool,Never>,Task<Void,Never>)] = [:]
    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        if opened { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let timer = Task { [weak self] in
                do { try await Task.sleep(for:timeout) } catch { return }
                await self?.expire(id)
            }
            waiters[id] = (continuation,timer)
        }
    }
    private func expire(_ id: UUID) { if let pending = waiters.removeValue(forKey:id) { pending.0.resume(returning:false) } }
    func open() {
        opened = true; let pending = waiters.values; waiters.removeAll()
        for (continuation,timer) in pending { timer.cancel(); continuation.resume(returning:true) }
    }
}
private final class LifecycleHeldOperation: @unchecked Sendable {
    private let lock = NSLock(), release = DispatchSemaphore(value:0)
    private var armed = true, timedOut = false
    let entered: XCTestExpectation
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func holdOnce() {
        guard lock.withLock({ () -> Bool in if !armed { return false }; armed = false; return true }) else { return }
        entered.fulfill()
        if release.wait(timeout:.now()+10) == .timedOut { lock.withLock { timedOut = true } }
    }
    func open() { release.signal() }
    var didTimeOut: Bool { lock.withLock { timedOut } }
}
private enum LifecycleConsumerFailure: Error { case expected }
@MainActor private final class MeetingLifecycleRig {
    let bottom = LifecycleMeetingBottom(), producerExit = MeetingLifecycleGate(), stopAcknowledged = MeetingLifecycleGate(), stopCalled = MeetingLifecycleGate(), consumerExit = MeetingLifecycleGate(), consumerEntered = MeetingLifecycleGate()
    var clock: Int64 = 1_000_000_000_000, validates = 0, starts = 0, recognitions = 0, cancels = 0, ownerClockCalls = 0
    let session = lifecycleID(2), source = lifecycleID(3), segment = lifecycleID(100), epoch = lifecycleID(200)
    let store: MeetingSessionStore
    let clockBox: LifecycleClock
    var owner: MeetingSessionOwner!
    var onStopRequested: (() -> Void)?
    var validation: (() async -> Bool)?
    var onConsumerEntered: (() -> Void)?, onConsumerReturned: (() -> Void)?
    var consumerFailure = false
    init() {
        let clock = LifecycleClock(); clockBox = clock
        store = .init(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{clock.value})
        let producerExit = producerExit, stopAcknowledged = stopAcknowledged, stopCalled = stopCalled, consumerExit = consumerExit, consumerEntered = consumerEntered
        owner = .init(store:store,capture:.init(validate:{[unowned self] _ in validates += 1; if let validation { return await validation() }; return true},start:{[unowned self] selections in
            starts += 1
            func outcome(_ selection: MeetingSession.Selection) -> MeetingSessionOwner.Producer { .init(source:selection.instance,exit:.actual(Task { await producerExit.wait() })) }
            return .init(first:selections.first.map(outcome),second:selections.dropFirst().first.map(outcome))
        },requestStop:{[unowned self] in onStopRequested?(); await stopCalled.open(); await stopAcknowledged.wait()}),recognition:.init(run:{[unowned self] _,_ in
            recognitions += 1
            return Task { [weak self] in
                self?.onConsumerEntered?(); await consumerEntered.open(); await consumerExit.wait()
                self?.onConsumerReturned?()
                if self?.consumerFailure == true { return .failure(LifecycleConsumerFailure.expected) }
                return Result { try MeetingSessionOwner.RawResult(bytes:Data(repeating:81,count:1024),observed:lifecycleProvenance(true)) }
            }
        },requestCancel:{[unowned self] in cancels += 1}),wallClock:{[unowned self] in ownerClockCalls += 1; return clockBox.value},holdEpoch:1)
    }
    var timing: MeetingSession.Timing { .init(pts:0,denominator:1,sample:0,rate:16_000,epoch:epoch,mapping:.validated) }
    func start(twoSources: Bool = false) async throws {
        var selections = [MeetingSession.Selection(instance:source,kind:.microphone,label:"",generation:7)]
        var segments = [MeetingSession.Segment(id:segment,track:0,generation:7,timing:timing,canonicalStart:0)]
        if twoSources {
            selections.append(.init(instance:lifecycleID(4),kind:.selectedApplication,label:"",generation:9))
            segments.append(.init(id:lifecycleID(101),track:1,generation:9,timing:.init(pts:0,denominator:1,sample:0,rate:16_000,epoch:lifecycleID(201),mapping:.validated),canonicalStart:0))
        }
        try await owner.start(owner:lifecycleID(1),session:session,selections:selections,segments:segments)
    }
    func input(track: Int = 0, session: UUID? = nil, source: UUID? = nil) throws -> MeetingSessionStore.ChunkInput {
        let timing = track == 0 ? self.timing : MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:lifecycleID(201),mapping:.validated)
        return try .init(session:session ?? self.session,source:source ?? (track == 0 ? self.source : lifecycleID(4)),id:lifecycleID(UInt64(1000+track)),generation:1,track:track,sourceGeneration:track == 0 ? 7 : 9,segment:track == 0 ? segment : lifecycleID(101),sequence:0,start:0,frames:8000,timing:timing,bytes:lifecycleWAV())
    }
    func seal() async throws { let ticket = try owner.reserveInput(id:lifecycleID(700),track:0); try await owner.submit(ticket,input:input()) }
    func releaseStop() async { await stopAcknowledged.open(); await producerExit.open() }
    func stop() async throws { await releaseStop(); try await owner.stop() }
}
private final class LifecycleClock: @unchecked Sendable { var value: Int64 = 1_000_000_000_000 }

final class MeetingSessionLifecycleTests: XCTestCase {
    @MainActor func testInertConstructorAndExplicitStartAndStopNeverRunRecognition() async throws {
        let rig = MeetingLifecycleRig()
        XCTAssertEqual(rig.owner.state,.idle); XCTAssertEqual(rig.owner.projection,.idle); XCTAssertEqual(rig.bottom.calls,0); XCTAssertTrue(rig.bottom.events.isEmpty)
        XCTAssertEqual(rig.starts,0); XCTAssertEqual(rig.validates,0); XCTAssertEqual(rig.recognitions,0); XCTAssertEqual(rig.ownerClockCalls,0)
        XCTAssertThrowsError(try rig.owner.reserveInput(id:lifecycleID(700),track:0))
        try await rig.start(); XCTAssertEqual(rig.starts,1); XCTAssertEqual(rig.validates,1)
        try await rig.seal(); try await rig.stop(); try await rig.owner.stop()
        XCTAssertEqual(rig.owner.state,.stopped); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,1); XCTAssertEqual(rig.recognitions,0)
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); rig.owner.cancelQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        XCTAssertThrowsError(try rig.owner.reserveInput(id:lifecycleID(701),track:0)); XCTAssertEqual(rig.starts,1)
        rig.owner.reserveQuit(); try await rig.owner.committedDetach(); XCTAssertTrue(rig.bottom.descriptors.isEmpty)
    }
    @MainActor func testStopAcknowledgmentCannotReleaseActualProducerOrUnsubmittedCallback() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start(); let ticket = try rig.owner.reserveInput(id:lifecycleID(700),track:0)
        let stopping = Task { try await rig.owner.stop() }; await rig.stopCalled.wait()
        XCTAssertFalse(rig.store.actualHoldsDrained); rig.owner.reserveQuit(); XCTAssertFalse(rig.owner.shutdownReady); rig.owner.cancelQuit()
        await rig.stopAcknowledged.open(); XCTAssertFalse(rig.store.actualHoldsDrained)
        await rig.producerExit.open(); XCTAssertFalse(rig.store.actualHoldsDrained)
        try rig.owner.abandon(ticket); try await stopping.value
        XCTAssertEqual(rig.recognitions,0); XCTAssertEqual(rig.owner.projection.state,.interrupted)
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach()
    }
    @MainActor func testDeleteWaitsForActualWriterThenDurableIntentBeforeProducerJoin() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start(); let ticket = try rig.owner.reserveInput(id:lifecycleID(700),track:0)
        let entered = XCTestExpectation(description:"actual writer held"), intent = XCTestExpectation(description:"intent outward boundary")
        let stopRequested = XCTestExpectation(description:"producer stop requested"), writerDone = XCTestExpectation(description:"submit exited"), deleteDone = XCTestExpectation(description:"delete exited")
        let held = LifecycleHeldWrite(entered:entered,intent:intent)
        rig.bottom.observe = held.observe; rig.onStopRequested = { stopRequested.fulfill() }
        var writerExited = false, deleteExited = false
        let writing = Task { () -> Result<Void,Error> in
            let result: Result<Void,Error>
            do { try await rig.owner.submit(ticket,input:rig.input()); result = .success(()) } catch { result = .failure(error) }
            writerExited = true; writerDone.fulfill(); return result
        }
        // Always release test-owned gates, including assertion/error paths. The worker has its own finite deadline.
        defer { held.open(); Task { await rig.releaseStop() } }
        await fulfillment(of:[entered],timeout:5)
        guard held.didEnter else {
            held.open(); await fulfillment(of:[writerDone],timeout:5)
            if writerExited { _ = await writing.value }
            return
        }
        let deleting = Task { () -> Result<Void,Error> in
            let result: Result<Void,Error>
            do { try await rig.owner.delete(id:lifecycleID(90_000)); result = .success(()) } catch { result = .failure(error) }
            deleteExited = true; deleteDone.fulfill(); return result
        }
        await fulfillment(of:[stopRequested],timeout:5)
        // Only actor-owned state is observable while the detached writer holds the store lock.
        XCTAssertFalse(rig.owner.shutdownReady)
        held.open(); await fulfillment(of:[intent],timeout:5)
        XCTAssertEqual(rig.recognitions,0)
        await rig.releaseStop()
        await fulfillment(of:[writerDone,deleteDone],timeout:5)
        guard writerExited,deleteExited else { return } // Never join a task whose completion has not been observed.
        _ = await writing.value; try await deleting.value.get()
        rig.bottom.observe = nil; rig.onStopRequested = nil
        XCTAssertFalse(held.didTimeOut)
        XCTAssertEqual(rig.owner.state,.idle); XCTAssertTrue(rig.bottom.descriptors.isEmpty)
    }
    @MainActor func testCancelRecognitionPreservesPriorResultAndBorrowUntilActualExit() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start(); try await rig.seal(); try await rig.stop()
        let first = Task { try await rig.owner.transcribe(chunk:lifecycleID(1000),requested:lifecycleProvenance(false)) }
        await rig.consumerEntered.wait(); rig.owner.cancelTranscription()
        XCTAssertFalse(rig.store.actualHoldsDrained); XCTAssertEqual(rig.owner.projection.acceptedResults,0)
        rig.owner.reserveQuit(); rig.owner.cancelQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        await rig.consumerExit.open(); _ = try? await first.value
        XCTAssertEqual(rig.owner.state,.stopped); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,1); XCTAssertEqual(rig.owner.projection.acceptedResults,0)
        // A separate explicit action is permitted; rejected quit never restarted it.
        try await rig.owner.transcribe(chunk:lifecycleID(1000),requested:lifecycleProvenance(false)); XCTAssertEqual(rig.owner.projection.acceptedResults,1)
        rig.owner.cancelTranscription(); XCTAssertEqual(rig.owner.projection.acceptedResults,1)
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach()
    }
    @MainActor func testExpiryRevokesImmediatelyWhileActualConsumerStillOwnsBorrow() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start(); try await rig.seal(); try await rig.stop()
        let transcribing = Task { try await rig.owner.transcribe(chunk:lifecycleID(1000),requested:lifecycleProvenance(false)) }; await rig.consumerEntered.wait()
        let intent = expectation(description:"expiry intent has reached its outward boundary"); var seen = false, delivered = false
        rig.bottom.observe = { operation,name in
            if operation == "exclusive-create",name?.hasSuffix(".delete") == true { seen = true }
            if seen,!delivered,operation == "before-outward-receipt" { delivered = true; intent.fulfill() }
        }
        rig.clockBox.value += MeetingSession.RecordingPolicy.transcriptRetention
        let expiring = Task { try await rig.owner.evaluateExpiry(deleteID:lifecycleID(90_000)) }
        await fulfillment(of:[intent],timeout:5); XCTAssertFalse(rig.store.actualHoldsDrained)
        await rig.consumerExit.open(); _ = try? await transcribing.value; try await expiring.value
        XCTAssertEqual(rig.owner.state,.idle); XCTAssertTrue(rig.bottom.descriptors.isEmpty)
    }
    @MainActor func testForeignSessionAndSourceCannotConsumeReservedTicket() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start(); let ticket = try rig.owner.reserveInput(id:lifecycleID(700),track:0)
        for input in [try rig.input(session:lifecycleID(999)),try rig.input(source:lifecycleID(998))] {
            do { try await rig.owner.submit(ticket,input:input); XCTFail("Foreign event admitted") } catch { XCTAssertEqual(rig.owner.projection.acknowledgedChunks,0) }
        }
        try rig.owner.abandon(ticket); try await rig.stop(); rig.owner.reserveQuit(); try await rig.owner.committedDetach()
    }
}

final class MeetingSessionOwnershipRegressionTests: XCTestCase {
    @MainActor func testAbsentRootCloseUncertaintyCannotReportReadyOrDetach() async throws {
        let rig = MeetingLifecycleRig(); rig.bottom.closeFailureAt = 1
        await rig.owner.refresh()
        XCTAssertEqual(rig.owner.state,.unavailable); XCTAssertEqual(rig.owner.concern,.close)
        rig.owner.reserveQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        do { try await rig.owner.committedDetach(); XCTFail("Uncertain bootstrap must refuse detach") } catch { }
        XCTAssertTrue(rig.bottom.descriptors.isEmpty)
        XCTAssertEqual(Set(rig.bottom.closes).count,rig.bottom.closes.count)
    }
    @MainActor func testCleanAbsentRootCanStillQuitWithoutCreatingStorage() async throws {
        let rig = MeetingLifecycleRig(); await rig.owner.refresh()
        XCTAssertEqual(rig.owner.state,.idle); XCTAssertNil(rig.owner.concern); XCTAssertNil(rig.bottom.rootNode)
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach()
        XCTAssertTrue(rig.bottom.descriptors.isEmpty); XCTAssertNil(rig.bottom.rootNode)
    }
    @MainActor func testPendingValidationBlocksDetachAndQuitCancellationCannotReviveIt() async throws {
        let rig = MeetingLifecycleRig(), gate = MeetingDeadlineGate()
        let entered = XCTestExpectation(description:"validation entered"), done = XCTestExpectation(description:"start exited")
        var exited = false, validationExpired = false
        rig.validation = { entered.fulfill(); let opened = await gate.wait(); validationExpired = !opened; return opened }
        let starting = Task { () -> Result<Void,Error> in
            let result: Result<Void,Error>; do { try await rig.start(); result = .success(()) } catch { result = .failure(error) }
            exited = true; done.fulfill(); return result
        }
        defer { Task { await gate.open(); await rig.releaseStop() } }
        await fulfillment(of:[entered],timeout:2)
        rig.owner.reserveQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        let ready = await rig.owner.beginShutdown(); XCTAssertFalse(ready)
        do { try await rig.owner.committedDetach(); XCTFail("Pending validation must refuse detach") } catch { }
        rig.owner.cancelQuit(); await gate.open(); await fulfillment(of:[done],timeout:2)
        guard exited else { return }
        let startResult = await starting.value; XCTAssertThrowsError(try startResult.get())
        XCTAssertFalse(validationExpired); XCTAssertEqual(rig.starts,0); XCTAssertEqual(rig.bottom.calls,0)
        rig.validation = nil; try await rig.start(); try await rig.stop()
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach()
    }
    @MainActor func testTwoSourcesCompleteTheirProjectionBeforeSuccessorWriter() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start(twoSources:true)
        let first = try rig.owner.reserveInput(id:lifecycleID(700),track:0), second = try rig.owner.reserveInput(id:lifecycleID(701),track:1)
        let entered = XCTestExpectation(description:"first writer held"), done0 = XCTestExpectation(description:"first submit exited"), done1 = XCTestExpectation(description:"second submit exited")
        let held = LifecycleHeldOperation(entered)
        rig.bottom.observe = { operation,name in if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() } }
        var exited0 = false, exited1 = false
        let task0 = Task { () -> Result<Void,Error> in
            let result: Result<Void,Error>; do { try await rig.owner.submit(first,input:rig.input()); result = .success(()) } catch { result = .failure(error) }
            exited0 = true; done0.fulfill(); return result
        }
        defer { held.open(); Task { await rig.releaseStop() } }
        await fulfillment(of:[entered],timeout:2)
        let task1 = Task { () -> Result<Void,Error> in
            let result: Result<Void,Error>; do { try await rig.owner.submit(second,input:rig.input(track:1)); result = .success(()) } catch { result = .failure(error) }
            exited1 = true; done1.fulfill(); return result
        }
        held.open(); await fulfillment(of:[done0,done1],timeout:3)
        guard exited0,exited1 else { return }
        try await task0.value.get(); try await task1.value.get(); rig.bottom.observe = nil
        XCTAssertFalse(held.didTimeOut); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,2); XCTAssertEqual(rig.recognitions,0)
        try await rig.stop(); XCTAssertTrue(rig.store.actualHoldsDrained)
        rig.owner.reserveQuit(); try await rig.owner.committedDetach(); XCTAssertTrue(rig.bottom.descriptors.isEmpty)
    }
    @MainActor func testConsumerExitDuringHeldDeletionIntentRetiresBorrowOnSuccessAndFailure() async throws {
        for consumerFailure in [false,true] {
            let rig = MeetingLifecycleRig(); rig.consumerFailure = consumerFailure
            try await rig.start(); try await rig.seal(); try await rig.stop()
            let consumerEntered = XCTestExpectation(description:"consumer entered"), consumerReturned = XCTestExpectation(description:"consumer returned")
            let heldIntent = XCTestExpectation(description:"intent held"), transcribed = XCTestExpectation(description:"transcription exited"), deleted = XCTestExpectation(description:"deletion exited")
            let earlyExit = XCTestExpectation(description:"no transcription exit before intent settles"); earlyExit.isInverted = true
            let held = LifecycleHeldOperation(heldIntent)
            rig.onConsumerEntered = { consumerEntered.fulfill() }; rig.onConsumerReturned = { consumerReturned.fulfill() }
            var transcriptionExited = false, deletionExited = false, checkingEarly = true
            let transcription = Task { () -> Result<Void,Error> in
                let result: Result<Void,Error>; do { try await rig.owner.transcribe(chunk:lifecycleID(1000),requested:lifecycleProvenance(false)); result = .success(()) } catch { result = .failure(error) }
                transcriptionExited = true; if checkingEarly { earlyExit.fulfill() }; transcribed.fulfill(); return result
            }
            defer { held.open(); Task { await rig.consumerExit.open(); await rig.releaseStop() } }
            await fulfillment(of:[consumerEntered],timeout:2)
            rig.bottom.observe = { operation,name in if operation == "exclusive-create",name?.hasSuffix(".delete") == true { held.holdOnce() } }
            let deletion = Task { () -> Result<Void,Error> in
                let result: Result<Void,Error>; do { try await rig.owner.delete(id:lifecycleID(90_000)); result = .success(()) } catch { result = .failure(error) }
                deletionExited = true; deleted.fulfill(); return result
            }
            await fulfillment(of:[heldIntent],timeout:2)
            await rig.consumerExit.open(); await fulfillment(of:[consumerReturned],timeout:2)
            await fulfillment(of:[earlyExit],timeout:0.05); checkingEarly = false
            held.open(); await fulfillment(of:[transcribed,deleted],timeout:3)
            guard transcriptionExited,deletionExited else { return }
            _ = await transcription.value; try await deletion.value.get(); rig.bottom.observe = nil
            XCTAssertFalse(held.didTimeOut); XCTAssertEqual(rig.owner.state,.idle); XCTAssertTrue(rig.bottom.descriptors.isEmpty)
            XCTAssertTrue(rig.store.actualHoldsDrained); XCTAssertEqual(Set(rig.bottom.closes).count,rig.bottom.closes.count)
        }
    }
    @MainActor func testCancelingQuitCannotRevivePendingStartAuthority() async throws {
        let rig = MeetingLifecycleRig(), gate = MeetingDeadlineGate()
        let entered = XCTestExpectation(description:"validation entered"), done = XCTestExpectation(description:"start exited")
        var exited = false, validationExpired = false
        rig.validation = { entered.fulfill(); let opened = await gate.wait(); validationExpired = !opened; return opened }
        let starting = Task { () -> Result<Void,Error> in
            let result: Result<Void,Error>; do { try await rig.start(); result = .success(()) } catch { result = .failure(error) }
            exited = true; done.fulfill(); return result
        }
        defer { Task { await gate.open(); await rig.releaseStop() } }
        await fulfillment(of:[entered],timeout:2)
        rig.owner.reserveQuit(); rig.owner.cancelQuit(); await gate.open()
        await fulfillment(of:[done],timeout:2); guard exited else { return }
        let result = await starting.value; XCTAssertThrowsError(try result.get())
        XCTAssertFalse(validationExpired); XCTAssertEqual(rig.starts,0)
        // Finish any wrongly admitted RED-control work without hiding the failed assertions.
        if rig.owner.state == .recording { try await rig.stop() }
        rig.owner.reserveQuit(); if rig.owner.shutdownReady { try await rig.owner.committedDetach() }
    }
}

@MainActor private final class StreamOperation {
    let done = XCTestExpectation(description:"stream operation actually returned")
    private(set) var result: Result<Void,Error>?
    private(set) var task: Task<Void,Never>?
    init(_ operation: @escaping @MainActor () async throws -> Void) {
        task = Task {
            do { try await operation(); result = .success(()) } catch { result = .failure(error) }
            done.fulfill()
        }
    }
}
@MainActor private final class StreamingMeetingRig {
    let bottom = LifecycleMeetingBottom(), clock = LifecycleClock()
    let stopRequested = MeetingDeadlineGate(), allowExit = MeetingDeadlineGate()
    let store: MeetingSessionStore
    var owner: MeetingSessionOwner!, streams: [MeetingAudioIngress] = []
    var stream: MeetingAudioIngress? { streams.first }
    var closure = MeetingAudioIngress.Closure.complete
    let kind: MeetingSession.SourceKind
    var validates = 0, starts = 0, recognitions = 0, stopRequests = 0, producerExited = false, gateTimedOut = false
    var initialHoldsDrained = true
    var initialSlots = 0, initialOpen = false, initialFrames: [Float] = [], tail: [Float] = [], notStarted = false
    var earlyEndFrames: Int?, earlyAccepted = 0
    var validation: (() async -> Bool)?, sourceReturned: XCTestExpectation?
    var sourceError: Error?
    init(kind: MeetingSession.SourceKind = .microphone, stopTimeout: Duration = .seconds(5)) {
        self.kind = kind; bottom.retainSourceBytes = true
        let clock = clock
        store = .init(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{clock.value})
        let port = MeetingSessionOwner.SingleSourceStreamPort(validate:{ [unowned self] _ in
            validates += 1; if let validation { return await validation() }; return true
        },start:{ [unowned self] selection,ingress in
            starts += 1; streams.append(ingress); initialSlots = ingress.facts.slots; initialOpen = ingress.facts.open
            initialHoldsDrained = store.actualHoldsDrained
            if !initialFrames.isEmpty { do { _ = try input(initialFrames) } catch { sourceError = error } }
            if notStarted { return .init(source:selection.instance,exit:.notStarted) }
            if let frames = earlyEndFrames {
                do {
                    for offset in stride(from:0,to:frames,by:8_192) {
                        earlyAccepted += try input(Array(repeating:0,count:min(8_192,frames-offset)))
                    }
                    _ = try ingress.end(ingress.fence(),tail:UnsafeBufferPointer<Float>(start:nil,count:0))
                } catch { sourceError = error; ingress.revoke() }
                return .init(source:selection.instance,exit:.actual(Task { [self] in
                    producerExited = true; sourceReturned?.fulfill()
                }))
            }
            return .init(source:selection.instance,exit:.actual(Task { [self] in
                let requested = await self.stopRequested.wait(timeout:stopTimeout), permitted = await self.allowExit.wait()
                gateTimedOut = !requested || !permitted
                if gateTimedOut { ingress.revoke() }
                do { _ = try self.tail.withUnsafeBufferPointer { try ingress.end(ingress.fence(),tail:$0,closure:self.closure) } }
                catch { sourceError = error }
                producerExited = true; sourceReturned?.fulfill()
            }))
        },requestStop:{ [unowned self] in stopRequests += 1; await stopRequested.open() })
        let recognition = MeetingSessionOwner.RecognitionPort(run:{ [unowned self] _,_ in
            recognitions += 1; return Task { .failure(LifecycleConsumerFailure.expected) }
        },requestCancel:{})
        if kind == .microphone {
            owner = .init(store:store,microphone:port,recognition:recognition,wallClock:{clock.value},holdEpoch:1)
        } else {
            owner = .init(store:store,singleSource:port,recognition:recognition,wallClock:{clock.value},holdEpoch:1)
        }
    }
    func start(selection: MeetingSession.Selection? = nil, segment: MeetingSession.Segment? = nil, pair: Bool = false) async throws {
        let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:lifecycleID(200),mapping:.unknown)
        let selection = selection ?? .init(instance:lifecycleID(3),kind:kind,label:"",generation:7)
        let segment = segment ?? .init(id:lifecycleID(100),track:0,generation:7,timing:timing,canonicalStart:0)
        if pair {
            let app = MeetingSession.Selection(instance:lifecycleID(4),kind:.selectedApplication,label:"App",generation:7)
            try await owner.startSources(owner:lifecycleID(1),session:lifecycleID(2),selections:[selection,app],segments:[
                segment,.init(id:lifecycleID(101),track:1,generation:7,timing:timing,canonicalStart:0)])
        } else if kind == .microphone {
            try await owner.startMicrophone(owner:lifecycleID(1),session:lifecycleID(2),selection:selection,segment:segment)
        } else {
            try await owner.startSingleSource(owner:lifecycleID(1),session:lifecycleID(2),selection:selection,segment:segment)
        }
    }
    @discardableResult func input(_ samples: [Float], hostFrame: Int64? = nil, track: Int = 0) throws -> Int {
        let ingress = try XCTUnwrap(streams.dropFirst(track).first), body = try ingress.enter()
        defer { try? ingress.leave(body) }
        return try samples.withUnsafeBufferPointer { try ingress.receive(body,canonical:$0,input:.init(rate:16_000,channels:1,frames:samples.count),hostFrame:hostFrame) }
    }
    func feed(_ count: Int, at host: Int64?, track: Int = 0) throws {
        for offset in stride(from:0,to:count,by:8_000) {
            let n = min(8_000,count-offset)
            let accepted = try input(.init(repeating:0.25,count:n),hostFrame:host.map { $0+Int64(offset) },track:track)
            XCTAssertEqual(accepted,n)
        }
    }
    func recharge(after chunks: Int, track: Int = 0) async throws {
        let stream = streams[track], deadline = ContinuousClock.now + .seconds(10)
        while stream.facts.allocated < UInt64(chunks+2) {
            guard stream.facts.open,ContinuousClock.now < deadline else { throw MeetingSession.Failure.held }
            try await Task.sleep(for:.milliseconds(1))
        }
    }
    func fill(_ frames: Int) throws {
        for offset in stride(from:0,to:frames,by:8_192) { let n = min(8_192,frames-offset); XCTAssertEqual(try input(Array(repeating:0,count:n)),n) }
    }
    func release() async { await allowExit.open() }
    var saved: [Data] {
        (bottom.rootNode?.children.values.filter { $0.name.hasSuffix(".wav") }.sorted { $0.name < $1.name } ?? []).map { $0.bytes(0,$0.length) }
    }
}

final class MeetingStreamingIngressLifecycleTests: XCTestCase {
    @MainActor private func record(timed: Bool = true, pair: Bool = false, timeout: Duration = .seconds(5), drainTimeout: TimeInterval = 4,
                                   _ send: @MainActor (StreamingMeetingRig) async throws -> Void) async throws
        -> (rig: StreamingMeetingRig, ledger: MeetingSession.Ledger, chunks: [MeetingSessionStore.ChunkMetadata]) {
        let rig = StreamingMeetingRig(stopTimeout:timeout)
        XCTAssertFalse(rig.owner.recordsChunkTimes)
        if timed { rig.owner.recordsChunkTimes = true }
        try await rig.start(pair:pair)
        var failure: Error?
        do { try await send(rig) } catch { failure = error }
        await rig.release()
        let result = await completed(StreamOperation { try await rig.owner.stop() },timeout:drainTimeout)
        try XCTUnwrap(result).get()
        XCTAssertNil(rig.sourceError)
        let chunks = try XCTUnwrap(rig.owner.metadata?.chunks)
        try await detach(rig)
        if let failure { throw failure }
        return (rig,try MeetingSession.Ledger.decode(rig.bottom.metadata),chunks)
    }

    @MainActor func testDefaultGateIgnoresStampsAndNeverSplitsOnFiveSecondJump() async throws {
        let second = [Float](repeating:-0.5,count:8_000)
        let plain = try await record(timed:false) { try $0.feed(8_000,at:nil); try $0.input(second) }
        let stamped = try await record(timed:false) { rig in
            try rig.feed(8_000,at:160_000); try rig.input(second,hostFrame:248_000)
            XCTAssertNil(rig.stream?.readyPermit)
        }
        XCTAssertEqual(stamped.rig.saved,plain.rig.saved)
        XCTAssertEqual(stamped.ledger.segments.count,1)
        XCTAssertEqual(stamped.ledger.segments,plain.ledger.segments) // fixed IDs and epoch in this fixture
        XCTAssertEqual(stamped.chunks.map(\.timing),plain.chunks.map(\.timing))
        XCTAssertEqual(stamped.chunks.map(\.frames),[16_000])
        XCTAssertEqual(stamped.chunks.first?.timing.mapping,.unknown)
        XCTAssertTrue(stamped.ledger.gaps.isEmpty)
    }

    @MainActor func testContinuousRecordingKeepsExactTimesAndOneKnownSegment() async throws {
        let r = try await record { try $0.feed(480_000,at:160_000); try $0.feed(8_000,at:640_000) }
        XCTAssertEqual(r.chunks.map(\.timing),[
            .init(pts:160_000,denominator:16_000,sample:0,rate:16_000,epoch:lifecycleID(200),mapping:.validated),
            .init(pts:640_000,denominator:16_000,sample:480_000,rate:16_000,epoch:lifecycleID(200),mapping:.validated)])
        XCTAssertEqual(r.ledger.segments.map(\.timing.mapping),[.unknown,.validated])
        XCTAssertEqual(r.ledger.chunks.map(\.segment),[1,1])
        let p = NoteTimeline.place(r.chunks)
        XCTAssertEqual(r.chunks.compactMap { p.starts[$0.id] },[0,30_000])
        XCTAssertEqual(p.end,30_500); XCTAssertTrue(p.gaps.isEmpty && !p.approximate)
    }

    @MainActor func testAppDropoutKeepsBothFullTracksWithin240Chunks() async throws {
        // Stopping with all four final slots occupied drains four writes against a full ledger.
        let r = try await record(pair:true,timeout:.seconds(600),drainTimeout:30) { rig in
            try rig.feed(8_000,at:160_000,track:1)
            try rig.feed(8_000,at:184_000,track:1)
            XCTAssertNil(rig.streams[1].readyPermit)
            try rig.feed(464_000,at:192_000,track:1)
            try rig.feed(480_000,at:160_000)
            for i in 1..<120 {
                // Both final chunks already have slots. At the ceiling no more can be reserved.
                if i < 119 { for t in 0..<2 { try await rig.recharge(after:i,track:t) } }
                let start = 160_000+Int64(i)*480_000
                try rig.feed(480_000,at:start)
                try rig.feed(480_000,at:start+16_000,track:1)
            }
        }
        XCTAssertEqual(r.ledger.tracks.map(\.captured),[57_600_000,57_600_000])
        XCTAssertEqual(r.chunks.count,240)
        XCTAssertTrue(r.chunks.allSatisfy { $0.frames == 480_000 })
        let unknown = r.chunks.filter { $0.timing.mapping == .unknown }
        XCTAssertEqual(unknown.map(\.track),[1]); XCTAssertEqual(unknown.first?.sequence,0)
        XCTAssertEqual(r.ledger.terminal?.mask,0)
    }

    @MainActor func testDropoutSplitsUnknownPrefixWithoutForgettingLastKnownEnd() async throws {
        let r = try await record { rig in
            // Each clock correction is one frame short of a second. The second known chunk ends at 1,120,000.
            try rig.feed(480_000,at:160_000); try await rig.recharge(after:1)
            try rig.feed(480_000,at:624_001); try await rig.recharge(after:2)
            try rig.feed(6_400,at:1_088_002); try rig.input([0.25])
            try rig.feed(8_000,at:1_110_403) // one second late, yet still before that known end
        }
        XCTAssertEqual(r.chunks.map(\.frames),[480_000,480_000,6_401,8_000])
        XCTAssertEqual(r.chunks.map(\.timing.mapping),[.validated,.validated,.unknown,.validated])
        XCTAssertEqual(r.chunks.last?.timing.pts,1_120_000)
        XCTAssertEqual(r.ledger.chunks.map(\.segment),[1,1,2,3])
    }

    @MainActor func testShortPrefixDropoutReanchorsWithoutSplittingTheNextBuffer() async throws {
        let r = try await record { rig in
            try rig.feed(6_399,at:160_000)
            try rig.input([0.25],hostFrame:182_399)
            try rig.feed(8_000,at:182_400)
        }
        XCTAssertEqual(r.chunks.map(\.frames),[14_400])
        XCTAssertEqual(r.chunks.first?.timing.mapping,.unknown)
    }

    @MainActor func testChunkStartsAtFirstSampleInsideCrossingBuffer() async throws {
        let r = try await record { rig in
            try rig.feed(478_911,at:160_000)
            try rig.feed(8_000,at:639_391) // 480 frames of drift, then 1,089 frames before the cut
        }
        XCTAssertEqual(r.chunks.map(\.frames),[480_000,6_911])
        XCTAssertEqual(r.chunks.map { [$0.timing.pts,Int64($0.timing.denominator)] },[[160_000,16_000],[640_480,16_000]])
    }

    @MainActor func testFastClockAndJitterKeep120ChunksInRealLedger() async throws {
        var expected: [Int64] = []
        let r = try await record(timeout:.seconds(300)) { rig in
            for i in 0..<120 {
                let host = 160_000 + Int64(i)*479_992 + Int64(i%3)*17
                expected.append(max(host,(expected.last ?? -480_000)+480_000))
                try rig.feed(480_000,at:host)
                if i < 119 { try await rig.recharge(after:i+1) }
            }
        }
        XCTAssertEqual(r.chunks.count,120)
        XCTAssertTrue(zip(r.chunks,expected).allSatisfy { $0.timing.mapping == .validated && $0.timing.pts == $1 && $0.frames == 480_000 },
                      "Each start must equal the later of its host frame and the previous end")
        XCTAssertEqual(r.ledger.segments.count,2)
    }

    @MainActor func testSlowClockReanchorsWithoutAccumulatingAFalseGap() async throws {
        let r = try await record(timeout:.seconds(60)) { rig in
            for i in 0..<12 {
                for j in 0..<60 { try rig.feed(8_000,at:160_000+Int64(i*60+j)*8_025) }
                try await rig.recharge(after:i+1)
            }
        }
        XCTAssertEqual(r.chunks.map(\.timing.pts),(0..<12).map { 160_000+Int64($0)*481_500 })
        XCTAssertTrue(NoteTimeline.place(r.chunks).gaps.isEmpty)
    }

    @MainActor func testOneSecondDropoutSplitsAt6400AndOnlyPlacementAddsTheGap() async throws {
        let r = try await record { try $0.feed(6_400,at:160_000); try $0.feed(8_000,at:182_400) }
        XCTAssertEqual(r.chunks.map(\.frames),[6_400,8_000])
        XCTAssertEqual(r.ledger.chunks.map(\.segment),[1,1])
        XCTAssertTrue(r.ledger.gaps.isEmpty)
        XCTAssertEqual(NoteTimeline.place(r.chunks).gaps,[.init(track:0,start:400,end:1_400,measured:true)])
    }

    @MainActor func testDropoutInsideFinalChunkKeepsEvenTheShortSuffix() async throws {
        let r = try await record { rig in
            try rig.feed(480_000,at:160_000); try await rig.recharge(after:1)
            try rig.feed(8_000,at:640_000); try rig.feed(1_600,at:680_000)
        }
        XCTAssertEqual(r.chunks.map(\.frames),[480_000,8_000,1_600])
        XCTAssertEqual(NoteTimeline.place(r.chunks).gaps,[.init(track:0,start:30_500,end:32_500,measured:true)])
    }

    @MainActor func testKnownSegmentIsDurableBeforeFirstChunkRegistration() async throws {
        var before: MeetingSession.Ledger?
        let r = try await record { rig in
            let bottom = rig.bottom
            bottom.observe = { [unowned bottom] op,_ in
                if op == "allocation-registered" { before = try? MeetingSession.Ledger.decode(bottom.metadata) }
            }
            try rig.feed(8_000,at:160_000)
        }
        let prior = try XCTUnwrap(before)
        XCTAssertTrue(prior.chunks.isEmpty)
        XCTAssertEqual(prior.segments.map(\.timing.mapping),[.unknown,.validated])
        XCTAssertEqual(prior.segments.last?.canonicalStart,0)
        XCTAssertEqual(r.ledger.chunks.first?.segment,1)
        XCTAssertEqual(prior.segments.last?.timing,r.chunks.first?.timing)
    }

    @MainActor func testBothTimedTracksUseTheAdmittedEpoch() async throws {
        let r = try await record(pair:true) { try $0.feed(8_000,at:160_000); try $0.feed(8_000,at:164_000,track:1) }
        XCTAssertEqual(r.chunks.map(\.timing.epoch),[lifecycleID(200),lifecycleID(200)])
        let p = NoteTimeline.place(r.chunks)
        XCTAssertEqual(r.chunks.compactMap { p.starts[$0.id] },[0,250])
        XCTAssertFalse(p.approximate)
    }

    @MainActor func testInterruptedRecordingReopensWithChunkTimes() async throws {
        let r = try await record { rig in
            try rig.feed(8_000,at:160_000); try rig.feed(8_000,at:184_000)
            rig.closure = .unknown(.interrupted)
        }
        let bottom = r.rig.bottom
        let next = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
        XCTAssertEqual(try next.bootstrap().state,.interrupted)
        let reopened = try XCTUnwrap(next.metadata()).chunks
        next.reserveQuit(); try next.detach()
        XCTAssertEqual(reopened,r.chunks)
        XCTAssertEqual(reopened.map(\.timing.pts),[160_000,184_000])
    }

    @MainActor func testMissingStampInvalidatesCurrentFirstMiddleAndLastChunksOnly() async throws {
        let r = try await record { rig in
            for i in 0..<5 {
                let start = 160_000+Int64(i)*480_000
                try rig.feed(8_000,at:start); try rig.feed(8_000,at:i%2 == 0 ? nil : start+8_000)
                if i < 4 { try rig.feed(464_000,at:start+16_000); try await rig.recharge(after:i+1) }
            }
        }
        XCTAssertEqual(r.chunks.map(\.timing.mapping),[.unknown,.validated,.unknown,.validated,.unknown])
        XCTAssertEqual(r.ledger.terminal?.mask,0)
    }

    @MainActor func testOneSecondEarlyInvalidatesCurrentChunkOnly() async throws {
        let r = try await record { rig in
            try rig.feed(8_000,at:160_000); try rig.feed(8_000,at:152_000) // expected 168,000
            try rig.feed(464_000,at:176_000); try rig.feed(8_000,at:640_000)
        }
        XCTAssertEqual(r.chunks.map(\.timing.mapping),[.unknown,.validated])
        XCTAssertEqual(r.chunks.map(\.frames),[480_000,8_000])
    }

    @MainActor func testLateBufferWithShortPrefixOrBusyStandbyKeepsPCMButLosesTiming() async throws {
        for prefix in [6_399,6_400] {
            let r = try await record { rig in
                try rig.feed(480_000,at:160_000)
                if prefix < 6_400 { try await rig.recharge(after:1) }
                try rig.feed(prefix,at:640_000)
                try rig.input([-0.5],hostFrame:656_000+Int64(prefix))
            }
            XCTAssertEqual(r.chunks.map(\.timing.mapping),[.validated,.unknown],"prefix \(prefix)")
            XCTAssertEqual(r.chunks.map(\.frames),[480_000,UInt64(prefix+1)])
            XCTAssertEqual(r.rig.saved.first { $0.count == 44+2*(prefix+1) }?.suffix(2),Data([0,192]))
        }
    }

    @MainActor func testConverterTailContinuesOnlyAKnownPredecessor() async throws {
        for known in [true,false] {
            let r = try await record { rig in
                try rig.feed(480_000,at:160_000); try await rig.recharge(after:1)
                try rig.feed(472_000,at:640_000); try rig.feed(8_000,at:known ? 1_112_000 : nil)
                rig.tail = [0.5]
            }
            XCTAssertEqual(r.chunks.map(\.frames),[480_000,480_000,1])
            XCTAssertEqual(r.chunks.map(\.timing.mapping),known ? [.validated,.validated,.validated] : [.validated,.unknown,.unknown])
            if known { XCTAssertEqual(r.chunks.last?.timing.pts,1_120_000) }
        }
    }

    @MainActor func testFiftyDoubtsPerTrackBoundSegmentsAndKeepRecording() async throws {
        let r = try await record(pair:true,timeout:.seconds(600)) { rig in
            for i in 0..<102 {
                for t in 0..<2 {
                    let missing = i < 100 && i%2 == 1
                    try rig.feed(480_000,at:missing ? nil : 160_000+Int64(i)*480_000,track:t)
                    try await rig.recharge(after:i+1,track:t)
                }
            }
            XCTAssertEqual(rig.owner.state,.recording)
        }
        for t in 0..<2 {
            let chunks = r.chunks.filter { $0.track == t }
            XCTAssertEqual(chunks.count,102)
            XCTAssertEqual(r.ledger.tracks[t].captured,102*480_000)
            XCTAssertEqual(r.ledger.segments.filter { $0.track == t }.count,101,"track \(t)")
            XCTAssertTrue(chunks.enumerated().allSatisfy { i,c in
                c.timing.mapping == (i < 100 && i%2 == 0 ? .validated : .unknown)
            },"track \(t) must stay unknown after its fiftieth doubt")
        }
        XCTAssertEqual(r.ledger.terminal?.reason,.normalStop)
    }

    @MainActor private func completed(_ operation: StreamOperation, timeout: TimeInterval = 4) async -> Result<Void,Error>? {
        await fulfillment(of:[operation.done],timeout:timeout)
        guard let result = operation.result else { XCTFail("Operation held; not joining an unobserved exit"); return nil }
        if let task = operation.task { await task.value }
        return result
    }
    @MainActor private func detach(_ rig: StreamingMeetingRig) async throws {
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach()
        XCTAssertTrue(rig.bottom.descriptors.isEmpty); XCTAssertEqual(rig.recognitions,0); XCTAssertFalse(rig.gateTimedOut)
    }
    @MainActor func testSynchronousFirstPCMHasPrechargedSlotsAndStopSavesIndependentBytes() async throws {
        for kind in [MeetingSession.SourceKind.microphone,.selectedApplication] {
            let rig = StreamingMeetingRig(kind:kind); rig.initialFrames = [-1,0,0.5,1]; rig.tail = [-0.5]
            defer { Task { await rig.release(); await rig.stopRequested.open() } }
            XCTAssertEqual(rig.bottom.calls,0); XCTAssertNil(rig.stream); XCTAssertEqual(rig.starts,0)
            try await rig.start(); XCTAssertEqual(rig.initialSlots,2); XCTAssertTrue(rig.initialOpen)
            XCTAssertEqual(rig.stream?.facts.allocated,2); XCTAssertFalse(rig.initialHoldsDrained)
            XCTAssertThrowsError(try rig.owner.reserveInput(id:lifecycleID(800),track:0))
            await rig.release(); let stop = StreamOperation { try await rig.owner.stop() }
            guard let result = await completed(stop) else { return }; try result.get()
            XCTAssertNil(rig.sourceError); XCTAssertTrue(rig.producerExited); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,1)
            let file = try XCTUnwrap(rig.saved.first)
            let expected: [UInt8] = [82,73,70,70,46,0,0,0,87,65,86,69,102,109,116,32,16,0,0,0,1,0,1,0,
                                    128,62,0,0,0,125,0,0,2,0,16,0,100,97,116,97,10,0,0,0,0,128,0,0,0,64,255,127,0,192]
            XCTAssertEqual(file,Data(expected)); XCTAssertEqual(rig.owner.projection.state,.stopped)
            let ledger = try MeetingSession.Ledger.decode(rig.bottom.metadata)
            XCTAssertEqual(ledger.tracks.count,1); XCTAssertEqual(ledger.tracks.first?.selection.kind,kind)
            XCTAssertEqual(ledger.tracks.first?.selection.instance,lifecycleID(3))
            let chunk = try XCTUnwrap(ledger.chunks.first)
            XCTAssertEqual(chunk.track,0); XCTAssertEqual(chunk.sourceGeneration,7); XCTAssertEqual(chunk.start,0)
            XCTAssertEqual(chunk.timing,.init(pts:0,denominator:1,sample:0,rate:16_000,epoch:lifecycleID(200),mapping:.unknown))
            XCTAssertThrowsError(try rig.input([1]))
            XCTAssertEqual(rig.stream?.facts.slots,0); try await detach(rig)
        }
    }
    @MainActor func testSingleSourceInvalidDeclarationsRefuseBeforeValidationStartOrStoreIO() async throws {
        typealias Case = (kind: MeetingSession.SourceKind, generation: UInt64, track: Int, segmentGeneration: UInt64,
                          start: UInt64, mapping: MeetingSession.Mapping, rate: UInt64, pts: Int64, denominator: UInt64, sample: UInt64)
        let cases: [Case] = [
            (.disclosedSystem,7,0,7,0,.unknown,16_000,0,1,0),
            (.selectedApplication,0,0,0,0,.unknown,16_000,0,1,0),
            (.selectedApplication,7,1,7,0,.unknown,16_000,0,1,0),
            (.selectedApplication,7,0,8,0,.unknown,16_000,0,1,0),
            (.selectedApplication,7,0,7,1,.unknown,16_000,0,1,0),
            (.selectedApplication,7,0,7,0,.validated,16_000,0,1,0),
            (.selectedApplication,7,0,7,0,.unknown,48_000,0,1,0),
            (.selectedApplication,7,0,7,0,.unknown,16_000,1,1,0),
            (.selectedApplication,7,0,7,0,.unknown,16_000,0,2,0),
            (.selectedApplication,7,0,7,0,.unknown,16_000,0,1,1)
        ]
        for value in cases {
            let rig = StreamingMeetingRig(kind:.selectedApplication)
            defer { Task { await rig.release(); await rig.stopRequested.open() } }
            let timing = MeetingSession.Timing(pts:value.pts,denominator:value.denominator,sample:value.sample,
                rate:value.rate,epoch:lifecycleID(200),mapping:value.mapping)
            let starting = StreamOperation {
                try await rig.start(selection:.init(instance:lifecycleID(3),kind:value.kind,label:"",generation:value.generation),
                    segment:.init(id:lifecycleID(100),track:value.track,generation:value.segmentGeneration,timing:timing,canonicalStart:value.start))
            }
            guard let result = await completed(starting) else { return }
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? MeetingSession.Failure,.bounds) }
            XCTAssertEqual(rig.validates,0); XCTAssertEqual(rig.starts,0); XCTAssertNil(rig.stream)
            XCTAssertEqual(rig.bottom.calls,0); XCTAssertEqual(rig.bottom.uptimeReads,0); XCTAssertTrue(rig.bottom.events.isEmpty)
            XCTAssertTrue(rig.bottom.descriptors.isEmpty); XCTAssertEqual(rig.owner.state,.idle); XCTAssertEqual(rig.recognitions,0)
        }
    }
    @MainActor func testStopBeforePCMRetiresEmptySlotsWithoutUnknownOrPayload() async throws {
        let rig = StreamingMeetingRig(); try await rig.start(); await rig.release()
        let stopping = StreamOperation { try await rig.owner.stop() }
        guard let result = await completed(stopping) else { return }; try result.get()
        XCTAssertTrue(rig.saved.isEmpty); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,0)
        XCTAssertEqual(rig.owner.projection.state,.stopped); XCTAssertFalse(try XCTUnwrap(rig.stream).facts.unknown)
        XCTAssertEqual(rig.stream?.facts.allocated,2); XCTAssertEqual(rig.stream?.facts.copies,0); try await detach(rig)
    }
    @MainActor func testHeldWriterQuitCancelPreservesOnlySnapshottedDrainAndActualExits() async throws {
        let rig = StreamingMeetingRig(); try await rig.start()
        let entered = XCTestExpectation(description:"stream writer held"), returned = XCTestExpectation(description:"producer actually exited")
        let held = LifecycleHeldOperation(entered); rig.sourceReturned = returned
        rig.bottom.observe = { operation,name in if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() } }
        defer { held.open(); Task { await rig.release() } }
        try rig.fill(480_000); await fulfillment(of:[entered],timeout:3)
        let stream = try XCTUnwrap(rig.stream), lateBody = try stream.enter()
        // A second precharged slot is active while the writer owns the first; no third slot exists.
        let accepted = try [Float(0.5),-0.5].withUnsafeBufferPointer { try stream.receive(lateBody,canonical:$0,input:.init(rate:16_000,channels:1,frames:2)) }
        XCTAssertEqual(accepted,2); rig.owner.reserveQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        let refused = try [Float(1)].withUnsafeBufferPointer { try stream.receive(lateBody,canonical:$0,input:.init(rate:16_000,channels:1,frames:1)) }
        XCTAssertEqual(refused,0); XCTAssertThrowsError(try stream.enter()); XCTAssertThrowsError(try stream.reserve(id:lifecycleID(900),slot:3))
        rig.owner.cancelQuit(); XCTAssertFalse(stream.facts.open); XCTAssertFalse(rig.owner.shutdownReady)
        let stopping = StreamOperation { try await rig.owner.stop() }
        XCTAssertFalse(rig.producerExited); try stream.leave(lateBody); await rig.release()
        await fulfillment(of:[returned],timeout:3)
        XCTAssertTrue(rig.producerExited); XCTAssertFalse(rig.owner.shutdownReady)
        held.open(); guard let result = await completed(stopping) else { return }; try result.get()
        rig.bottom.observe = nil
        XCTAssertFalse(held.didTimeOut); XCTAssertNil(rig.sourceError); XCTAssertEqual(rig.stopRequests,1)
        XCTAssertEqual(rig.owner.projection.acknowledgedChunks,2); XCTAssertEqual(rig.owner.projection.state,.stopped)
        let payloads = rig.saved.map { Data($0.dropFirst(44)) }
        XCTAssertTrue(payloads.contains(Data(repeating:0,count:960_000))); XCTAssertTrue(payloads.contains(Data([0,64,0,192])))
        XCTAssertEqual(stream.facts.allocated,2); XCTAssertEqual(stream.facts.copies,2); try await detach(rig)
    }
    @MainActor func testHeldWriterNormalStopAndCommittedQuitJoinActualBodies() async throws {
        for kind in [MeetingSession.SourceKind.microphone,.selectedApplication] {
            for quit in [false,true] {
                let rig = StreamingMeetingRig(kind:kind); try await rig.start()
                let entered = XCTestExpectation(description:"normal or quit writer held"), returned = XCTestExpectation(description:"source callback ownership actually exited")
                let held = LifecycleHeldOperation(entered); rig.sourceReturned = returned
                rig.bottom.observe = { operation,name in if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() } }
                defer { held.open(); Task { await rig.release() } }
                try rig.fill(480_000); await fulfillment(of:[entered],timeout:3)
                XCTAssertEqual(try rig.input([0.5]),1)
                let stream = try XCTUnwrap(rig.stream), body = try stream.enter()
                defer { try? stream.leave(body) }
                let operation = StreamOperation {
                    if quit { let ready = await rig.owner.beginShutdown(); XCTAssertTrue(ready) }
                    else { try await rig.owner.stop() }
                }
                let requested = await rig.stopRequested.wait(); XCTAssertTrue(requested)
                XCTAssertFalse(stream.facts.open); XCTAssertFalse(rig.producerExited); XCTAssertFalse(rig.owner.shutdownReady)
                XCTAssertThrowsError(try stream.enter())
                let refused = try [Float(1)].withUnsafeBufferPointer {
                    try stream.receive(body,canonical:$0,input:.init(rate:16_000,channels:1,frames:1))
                }
                XCTAssertEqual(refused,0); XCTAssertNil(operation.result)
                // An already entered body has to leave before EOS/producer exit; acknowledgment alone cannot retire it.
                try stream.leave(body); XCTAssertThrowsError(try stream.leave(body))
                await rig.release(); await fulfillment(of:[returned],timeout:3)
                XCTAssertTrue(rig.producerExited); XCTAssertNil(operation.result)
                XCTAssertFalse(rig.owner.shutdownReady); held.open()
                guard let result = await completed(operation) else { return }; try result.get(); rig.bottom.observe = nil
                XCTAssertNil(rig.sourceError); XCTAssertFalse(held.didTimeOut); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,2)
                XCTAssertEqual(stream.facts.allocated,2); XCTAssertTrue(rig.store.actualHoldsDrained)
                if quit {
                    XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach(); XCTAssertTrue(rig.bottom.descriptors.isEmpty)
                } else { try await detach(rig) }
            }
        }
    }
    @MainActor func testHeldWriterPressureStopsWithoutThirdSlotAndRetainsPrefixUnknownCoverage() async throws {
        let rig = StreamingMeetingRig(); try await rig.start()
        let entered = XCTestExpectation(description:"pressure writer held"), held = LifecycleHeldOperation(entered)
        rig.bottom.observe = { operation,name in if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() } }
        defer { held.open(); Task { await rig.release() } }
        try rig.fill(480_000); await fulfillment(of:[entered],timeout:3); try rig.fill(479_999)
        XCTAssertEqual(try rig.input([0.5,1]),1)
        let stream = try XCTUnwrap(rig.stream); XCTAssertTrue(stream.facts.unknown); XCTAssertFalse(stream.facts.open)
        let requested = await rig.stopRequested.wait(); XCTAssertTrue(requested); XCTAssertEqual(rig.stopRequests,1)
        XCTAssertEqual(stream.facts.allocated,2); XCTAssertEqual(stream.facts.rawBytes,1_920_088)
        await rig.release(); let stopping = StreamOperation { try await rig.owner.stop() }; held.open()
        guard let result = await completed(stopping) else { return }; try result.get(); rig.bottom.observe = nil
        XCTAssertFalse(held.didTimeOut); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,2); XCTAssertEqual(rig.owner.projection.state,.interrupted)
        XCTAssertEqual(rig.saved.reduce(0) { $0+max(0,$1.count-44) },1_920_000); try await detach(rig)
    }
    @MainActor func testDeleteAndExpiryRevokeUnsubmittedPositiveTailBeforePublication() async throws {
        for expiry in [false,true] {
            let rig = StreamingMeetingRig(); try await rig.start(); XCTAssertEqual(try rig.input([0.5]),1)
            if expiry { rig.clock.value += MeetingSession.RecordingPolicy.transcriptRetention }
            let deleting = StreamOperation {
                if expiry { try await rig.owner.evaluateExpiry(deleteID:lifecycleID(90_000)) }
                else { try await rig.owner.delete(id:lifecycleID(90_000)) }
            }
            defer { Task { await rig.release() } }
            let requested = await rig.stopRequested.wait(); XCTAssertTrue(requested)
            XCTAssertFalse(try XCTUnwrap(rig.stream).facts.open); XCTAssertFalse(rig.owner.shutdownReady)
            XCTAssertThrowsError(try rig.input([1])); XCTAssertFalse(rig.producerExited)
            await rig.release(); guard let result = await completed(deleting) else { return }; try result.get()
            XCTAssertEqual(rig.owner.state,.idle); XCTAssertTrue(rig.bottom.descriptors.isEmpty); XCTAssertTrue(rig.saved.isEmpty)
            XCTAssertFalse(rig.bottom.events.contains(where:{$0.0 == "exclusive-create" && $0.1?.hasSuffix(".source.pending") == true}))
            XCTAssertEqual(rig.recognitions,0); XCTAssertFalse(rig.gateTimedOut)
        }
    }
    @MainActor func testDeleteDuringHeldStreamWriteRemainsNonpositiveOnStoreUncertainty() async throws {
        let rig = StreamingMeetingRig(); try await rig.start()
        let entered = XCTestExpectation(description:"delete holds existing stream write"), held = LifecycleHeldOperation(entered)
        let returned = XCTestExpectation(description:"revoked producer actually returned"); rig.sourceReturned = returned
        rig.bottom.observe = { operation,name in if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() } }
        defer { held.open(); Task { await rig.release() } }
        try rig.fill(480_000); await fulfillment(of:[entered],timeout:3); XCTAssertEqual(try rig.input([0.5]),1)
        let deleting = StreamOperation { try await rig.owner.delete(id:lifecycleID(90_000)) }
        let requested = await rig.stopRequested.wait(); XCTAssertTrue(requested)
        XCTAssertFalse(try XCTUnwrap(rig.stream).facts.open); XCTAssertFalse(rig.owner.shutdownReady)
        await rig.release(); await fulfillment(of:[returned],timeout:3)
        XCTAssertTrue(rig.producerExited); held.open()
        guard let result = await completed(deleting) else { return }; XCTAssertThrowsError(try result.get())
        // Revocation inside the existing physical phase is charged uncertainty, never a fabricated successful Delete.
        XCTAssertFalse(held.didTimeOut); XCTAssertEqual(rig.owner.state,.unavailable); XCTAssertEqual(rig.owner.concern,.firstIntentFailure)
        XCTAssertEqual(rig.owner.projection.acknowledgedChunks,0); rig.owner.reserveQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        do { try await rig.owner.committedDetach(); XCTFail("Uncertain writer cannot detach") } catch { }
        XCTAssertEqual(rig.recognitions,0)
    }
    @MainActor func testQuitDuringValidationNeverStartsOrCollectsAfterCancellation() async throws {
        let rig = StreamingMeetingRig(), gate = MeetingDeadlineGate(), entered = XCTestExpectation(description:"stream validation entered")
        rig.validation = { entered.fulfill(); return await gate.wait() }
        let starting = StreamOperation { try await rig.start() }; defer { Task { await gate.open(); await rig.release() } }
        await fulfillment(of:[entered],timeout:2); rig.owner.reserveQuit(); XCTAssertFalse(rig.owner.shutdownReady)
        rig.owner.cancelQuit(); await gate.open()
        guard let result = await completed(starting) else { return }; XCTAssertThrowsError(try result.get())
        XCTAssertEqual(rig.starts,0); XCTAssertNil(rig.stream); XCTAssertEqual(rig.bottom.calls,0)
        try await detach(rig)
    }
    @MainActor func testDurableEdgesKeepExistingTooShortRuleAndUnknownTiming() async throws {
        for frames in [0,1,6_399,6_400,479_999,480_000] {
            let rig = StreamingMeetingRig(); try await rig.start(); try rig.fill(frames); await rig.release()
            let stopping = StreamOperation { try await rig.owner.stop() }
            guard let result = await completed(stopping) else { return }; try result.get()
            let ledger = try MeetingSession.Ledger.decode(rig.bottom.metadata)
            XCTAssertEqual(ledger.chunks.count,frames == 0 ? 0 : 1)
            if let chunk = ledger.chunks.first {
                XCTAssertEqual(chunk.stage,frames < 6_400 ? .tooShort : .sealed); XCTAssertEqual(chunk.frames,UInt64(frames))
                XCTAssertEqual(chunk.timing.mapping,.unknown); XCTAssertEqual(chunk.timing.pts,0); XCTAssertEqual(chunk.timing.sample,0)
                XCTAssertEqual(chunk.timing.denominator,1); XCTAssertEqual(chunk.start,0)
            }
            try await detach(rig)
        }
    }
    @MainActor func testLegacyReservedInputCannotBorrowStreamDrainAfterQuitCancellation() async throws {
        let rig = MeetingLifecycleRig(); try await rig.start()
        let ticket = try rig.owner.reserveInput(id:lifecycleID(700),track:0), input = try rig.input()
        rig.owner.reserveQuit(); rig.owner.cancelQuit()
        let writing = StreamOperation { try await rig.owner.submit(ticket,input:input) }
        guard let result = await completed(writing) else { return }; XCTAssertThrowsError(try result.get())
        XCTAssertEqual(rig.owner.projection.acknowledgedChunks,0)
        await rig.releaseStop(); let stopping = StreamOperation { try await rig.owner.stop() }
        guard let stopped = await completed(stopping) else { return }; try stopped.get()
        XCTAssertEqual(rig.owner.projection.state,.interrupted); XCTAssertEqual(rig.recognitions,0)
        rig.owner.reserveQuit(); XCTAssertTrue(rig.owner.shutdownReady); try await rig.owner.committedDetach()
    }
    @MainActor func testNotStartedOutcomeRetiresPrechargesAndCannotReviveSource() async throws {
        let rig = StreamingMeetingRig(); rig.notStarted = true
        let starting = StreamOperation { try await rig.start() }
        guard let result = await completed(starting) else { return }; XCTAssertThrowsError(try result.get())
        let stream = try XCTUnwrap(rig.stream); XCTAssertTrue(stream.facts.settled); XCTAssertFalse(stream.facts.open)
        XCTAssertThrowsError(try stream.enter()); XCTAssertTrue(rig.store.actualHoldsDrained); XCTAssertFalse(rig.owner.shutdownReady)
        // A deliberate Delete, rather than readiness or automatic restart, releases this retained failed session.
        let deleting = StreamOperation { try await rig.owner.delete(id:lifecycleID(90_000)) }
        guard let deleted = await completed(deleting) else { return }; try deleted.get()
        XCTAssertTrue(rig.bottom.descriptors.isEmpty); XCTAssertEqual(rig.starts,1)
    }

    @MainActor func testNonexpiredEvaluationWaitsAcrossHeldChunkPhasesWithoutRevokingCapture() async throws {
        let rig = StreamingMeetingRig(); try await rig.start()
        let entered = XCTestExpectation(description:"chunk B held before expiry evaluation")
        let held = LifecycleHeldOperation(entered)
        rig.bottom.observe = { operation,name in
            if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() }
        }
        defer { held.open(); Task { await rig.release() } }
        try rig.fill(480_000); await fulfillment(of:[entered],timeout:3)
        let evaluating = XCTestExpectation(description:"normal evaluator entered while chunk B is held")
        let evaluation = StreamOperation {
            evaluating.fulfill()
            try await rig.owner.evaluateExpiry(deleteID:lifecycleID(90_000))
        }
        await fulfillment(of:[evaluating],timeout:2)
        held.open()
        guard let result = await completed(evaluation) else { return }
        do { try result.get() } catch { XCTFail("Non-expired evaluation refused: \(error)") }
        XCTAssertFalse(held.didTimeOut); XCTAssertEqual(rig.owner.state,.recording); XCTAssertNil(rig.owner.concern)
        let stream = try XCTUnwrap(rig.stream)
        XCTAssertTrue(stream.facts.open); XCTAssertFalse(stream.facts.unknown)
        if stream.facts.open { XCTAssertEqual(try rig.input([0.5]),1) }
        await rig.release()
        let stopping = StreamOperation { try await rig.owner.stop() }
        guard let stopped = await completed(stopping) else { return }
        do { try stopped.get() } catch { XCTFail("Stop after normal evaluation refused: \(error)") }
        rig.bottom.observe = nil
        if rig.owner.state == .stopped {
            XCTAssertEqual(rig.owner.projection.acknowledgedChunks,2)
            let payloads = rig.saved.map { Data($0.dropFirst(44)) }
            XCTAssertTrue(payloads.contains(Data(repeating:0,count:960_000)))
            XCTAssertTrue(payloads.contains(Data([0,64])))
            XCTAssertFalse(stream.facts.unknown); XCTAssertTrue(rig.store.actualHoldsDrained)
            try await detach(rig)
        }
    }
    @MainActor func testEndedBeforeObservationNeverReportsRecordingAndKeepsActualExitHold() async throws {
        for kind in [MeetingSession.SourceKind.microphone,.selectedApplication] {
            for frames in [0,960_001] {
                let rig = StreamingMeetingRig(kind:kind); rig.earlyEndFrames = frames
                let returned = XCTestExpectation(description:"early actual source task returned"); rig.sourceReturned = returned
                try await rig.start(); await fulfillment(of:[returned],timeout:2)
                let stream = try XCTUnwrap(rig.stream)
                XCTAssertTrue(stream.facts.ended); XCTAssertFalse(stream.facts.open); XCTAssertTrue(rig.producerExited)
                // Bounded convergence gives the coalesced observer an opportunity; it cannot create the missing state transition.
                for _ in 0..<100 {
                    if rig.owner.state != .recording { break }
                    try await Task.sleep(nanoseconds:1_000_000)
                }
                XCTAssertEqual(rig.owner.state,.stopping); XCTAssertEqual(rig.stopRequests,0)
                XCTAssertEqual(rig.earlyAccepted,min(frames,960_000)); XCTAssertThrowsError(try stream.enter())
                XCTAssertFalse(rig.owner.shutdownReady)
                let stopping = StreamOperation { try await rig.owner.stop() }
                guard let result = await completed(stopping) else { return }; try result.get()
                XCTAssertNil(rig.sourceError); XCTAssertEqual(rig.owner.projection.acknowledgedChunks,frames == 0 ? 0 : 2)
                XCTAssertEqual(rig.owner.projection.state,frames == 0 ? .stopped : .interrupted)
                XCTAssertEqual(rig.saved.reduce(0) { $0+max(0,$1.count-44) },min(frames,960_000)*2)
                XCTAssertTrue(rig.store.actualHoldsDrained); try await detach(rig)
            }
        }
    }
}


extension MeetingSessionLifecycleTests {
    func testCachedMetadataIsPureAndKeepsExactDatesSelectionsAndChunkOrder() async throws {
        let bottom = LifecycleMeetingBottom(); var clocks = 0
        let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{clocks += 1; return 1_000_000_000_000})
        XCTAssertNil(try store.metadata()); XCTAssertEqual(clocks,0); XCTAssertEqual(bottom.calls,0)
        let source = lifecycleID(3),epoch = lifecycleID(200),session = lifecycleID(2)
        let selection = MeetingSession.Selection(instance:source,kind:.microphone,label:"Literal microphone",generation:7)
        let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16000,epoch:epoch,mapping:.unknown)
        _ = try store.admit(owner:lifecycleID(1),session:session,selections:[selection],segments:[.init(id:lifecycleID(100),track:0,generation:7,timing:timing,canonicalStart:0)],authorized:{true})
        let before = bottom.calls,clockBefore = clocks,metadata = try XCTUnwrap(store.metadata())
        XCTAssertEqual(metadata.created,1_000_000_000_000); XCTAssertEqual(metadata.expires,2_593_000_000_000_000)
        XCTAssertEqual(metadata.selections,[selection]); XCTAssertTrue(metadata.chunks.isEmpty); XCTAssertTrue(metadata.provenance.isEmpty)
        XCTAssertEqual(bottom.calls,before); XCTAssertEqual(clocks,clockBefore)
        _ = try store.terminal(reason:.normalStop,unknownMask:0,generation:1,holdEpoch:1,flags:127,authorized:{true}); store.reserveQuit(); try store.detach()
    }
    @MainActor func testLoadedProtectionUsesCachedFullMembersWithoutPayloadReads() async throws {
        let r = MeetingLifecycleRig(); await r.releaseStop()
        guard await hubComplete({ do { try await r.start(); try await r.seal(); try await r.owner.stop() } catch { XCTFail("Setup failed") } }) else { return }
        let reads = r.bottom.payloadReads,carry = r.bottom.descriptors.count
        var paths: [URL] = []
        let value = try r.owner.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{ protection in paths = protection.files },perform:{17})
        XCTAssertEqual(value,17); XCTAssertEqual(paths.count,4); XCTAssertTrue(paths.contains { $0.lastPathComponent.hasSuffix(".source.wav") })
        XCTAssertEqual(r.bottom.payloadReads,reads); XCTAssertEqual(r.bottom.descriptors.count,carry)
        r.owner.reserveQuit(); guard await hubComplete({do {try await r.owner.committedDetach()} catch {XCTFail("Detach failed")}}) else {return}
    }
    func testColdEveryAncestorAbsenceAndExistingUnopenedRefusal() throws {
        for depth in 1...12 {
            for missing in 1...depth {
                let bottom = LifecycleMeetingBottom(depth:depth)
                var node = bottom.top
                for i in 0..<missing-1 { node = node.children["p\(i)"]! }
                let name = missing == depth ? "meeting" : "p\(missing-1)"; node.children.removeValue(forKey:name)
                let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{XCTFail("Protection has no wall query");return 0})
                var writes = 0
                try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{ _ in },perform:{writes += 1})
                XCTAssertEqual(writes,1); XCTAssertEqual(bottom.payloadReads,0); XCTAssertTrue(bottom.descriptors.isEmpty)
                XCTAssertFalse(bottom.events.contains {$0.0 == "root-registered" || $0.0 == "flock-acquired"})
            }
        }
        let bottom = LifecycleMeetingBottom(depth:1)
        bottom.top.children["meeting"] = .init(name:"meeting",inode:777,directory:true)
        let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{0})
        XCTAssertThrowsError(try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in XCTFail()},perform:{XCTFail()}))
        XCTAssertTrue(bottom.descriptors.isEmpty); XCTAssertEqual(bottom.payloadReads,0)
    }
    func testColdCloseUnknownCannotBeClearedByAnEmptyMetadataProjection() throws {
        let bottom = LifecycleMeetingBottom(depth:2); bottom.closeFailureAt = 1
        let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{0})
        XCTAssertThrowsError(try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in},perform:{}))
        XCTAssertTrue(store.protectionQuarantined); XCTAssertNil(try store.metadata())
        XCTAssertThrowsError(try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in},perform:{XCTFail()}))
    }
    @MainActor func testAcceptedReplacementRetiresBeforeNextAttemptAndVerifiedTextKeepsRawBytes() async throws {
        let r = MeetingLifecycleRig(); await r.releaseStop(); await r.consumerExit.open()
        guard await hubComplete({do {try await r.start();try await r.seal();try await r.owner.stop();try await r.owner.transcribe(chunk:r.input().id,requested:lifecycleProvenance(false))} catch {XCTFail("First part failed")}}) else {return}
        let first = try XCTUnwrap(r.owner.metadata?.chunks.first?.accepted)
        guard await hubComplete({do {try await r.owner.transcribe(chunk:r.input().id,requested:lifecycleProvenance(false))} catch {XCTFail("Replacement failed")}}) else {return}
        let replacement = try XCTUnwrap(r.owner.metadata?.chunks.first?.accepted)
        XCTAssertNotEqual(first.id,replacement.id); XCTAssertEqual(r.owner.metadata?.retirement,.some(.none))
        XCTAssertFalse(r.bottom.names.contains(first.id.uuidString.lowercased()+".raw.txt"))
        guard await hubComplete({do {let text = try await r.owner.openAcceptedText(authorized:{true}); XCTAssertEqual(text.text,String(repeating:"Q",count:1024))} catch {XCTFail("Verified read failed")}}) else {return}
        r.owner.reserveQuit(); guard await hubComplete({do {try await r.owner.committedDetach()} catch {XCTFail("Detach failed")}}) else {return}
    }
}


private final class HubReadinessRelease: @unchecked Sendable {
    private let lock = NSLock(), returned = DispatchSemaphore(value:0)
    private var observed = false
    let workerExit = XCTestExpectation(description:"independent readiness release completed")
    func start(_ gate: HubOwnedLatch) {
        DispatchQueue.global().async { [self] in
            let completed = returned.wait(timeout:.now()+2) == .success
            lock.withLock {observed = completed}; gate.open(); workerExit.fulfill()
        }
    }
    func didReturn() {returned.signal()}
    var releasedAfterRead: Bool {lock.withLock {observed}}
}
extension MeetingStreamingIngressLifecycleTests {
    @MainActor func testR2HeldWriterReadinessReturnsBeforeIndependentNonMainRelease() async throws {
        let rig = StreamingMeetingRig();try await rig.start()
        let entered = XCTestExpectation(description:"actual stream writer owns store lock")
        let held = HubCheckpointHold(entered:entered,match:{$0 == "write" && $1?.hasSuffix(".source.pending") == true})
        defer {held.latch.open();Task {await rig.release()}}
        rig.bottom.observe = held.observe;try rig.fill(480_000)
        guard await hubEntered([entered]) else {return}
        let release = HubReadinessRelease();release.start(held.latch)
        rig.owner.reserveQuit()
        let ready = rig.owner.shutdownReady // Original C blocks here until the independent two-second fallback.
        release.didReturn();XCTAssertFalse(ready)
        guard await hubEntered([release.workerExit]) else {return}
        XCTAssertTrue(release.releasedAfterRead,"Readiness must have actually returned before writer release")
        XCTAssertFalse(held.latch.timedOut)
        await rig.release();guard await hubComplete({let ready = await rig.owner.beginShutdown();XCTAssertTrue(ready)}) else {return}
        guard await hubComplete({do {try await rig.owner.committedDetach()} catch {XCTFail("known detach failed")}}) else {return}
        XCTAssertTrue(rig.bottom.descriptors.isEmpty)
    }
}


/// A finite durable sequence rig: real owner/store/execution interner, virtual IO,
/// literal raw job completion. Queue/acquisition/native-free consumer composition has separate tests.
@MainActor final class MeetingSequenceRig {
    let bottom = LifecycleMeetingBottom(), execution = MeetingRecognitionExecution()
    let settings = HubSavedSettings(), session = UUID(), source = UUID(), segment = UUID(), epoch = UUID()
    let store: MeetingSessionStore
    var owner: MeetingSessionOwner!
    var jobs: [MeetingRecognitionExecution.Job] = [], ids: [UUID] = []
    var raw: (Int) -> Data = {Data("part-\($0)".utf8)}
    var identity: RecognitionIdentity?, failIndex: Int?
    var onJob: ((MeetingRecognitionExecution.Job) -> Void)?
    init() {
        bottom.retainSourceBytes = true;bottom.retainResultBytes = true
        store = .init(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
        owner = freshOwner()
        execution.bind(enqueue:{[unowned self] job in
            let index = ids.firstIndex(of:job.context.chunk)!
            jobs.append(job);onJob?(job)
            if failIndex == index {job.put(.failure(MeetingSession.Failure.unavailable))}
            else {job.put(.success((raw(index),identity)))}
            return Task {job.operation.finish()}
        },diagnostics:DiagnosticStore())
    }
    private func freshOwner() -> MeetingSessionOwner {
        .init(store:store,capture:.init(validate:{_ in true},start:{ selections in
            .init(first:selections.first.map {.init(source:$0.instance,exit:.actual(Task {}))},second:nil)
        },requestStop:{}),recognition:execution.port,wallClock:{1_000_000_000_000},holdEpoch:1)
    }
    func seed(_ count: Int,lastFrames: Int = 8000,speech: Bool = false) async throws {
        precondition((1...17).contains(count) && (1...8000).contains(lastFrames))
        let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16000,epoch:epoch,mapping:.unknown)
        try await owner.start(owner:UUID(),session:session,selections:[.init(instance:source,kind:.microphone,label:"Literal microphone",generation:7)],segments:[.init(id:segment,track:0,generation:7,timing:timing,canonicalStart:0)])
        for i in 0..<count {
            let id = UUID();ids.append(id)
            let frames = i == count-1 ? lastFrames : 8000
            var bytes = lifecycleWAV()
            if frames != 8000 {
                bytes.replaceSubrange(44..<bytes.count,with:Data(repeating:0,count:frames*2))
                for (offset,value) in [(4,36+frames*2),(40,frames*2)] {bytes.replaceSubrange(offset..<offset+4,with:(0..<4).map {UInt8(truncatingIfNeeded:value >> ($0*8))})}
            }
            if speech {for frame in 0..<frames {bytes[44+frame*2+1] = 64}}
            let input = try MeetingSessionStore.ChunkInput(session:session,source:source,id:id,generation:1,track:0,sourceGeneration:7,segment:segment,sequence:UInt64(i),start:UInt64(i*8000),frames:UInt64(frames),timing:timing,bytes:bytes)
            let ticket = try owner.reserveInput(id:UUID(),track:0);try await owner.submit(ticket,input:input)
        }
        try await owner.stop()
    }
    func transcribe(_ index: Int) async throws {
        try execution.prime(owner.metadata?.provenance ?? [])
        let context = MeetingRecognitionExecution.Context(session:session,chunk:ids[index],generation:1,intent:UUID(),configuration:.init(settings.current),selectionEpoch:UUID(),preparationEpoch:nil,authority:.init(),authorize:{true})
        let requested = try execution.prepare(context)
        do {try await owner.transcribe(chunk:ids[index],requested:requested);await execution.settled()}
        catch {await execution.settled();throw error}
    }
    func detach() async throws {owner.reserveQuit();try await owner.committedDetach()}
    func reopen() async throws {
        // New normally opened store, same virtual bottom/bytes; no old lease is reused.
        let next = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
        owner = .init(store:next,capture:.init(validate:{_ in XCTFail("metadata only");return false},start:{_ in XCTFail("metadata only");return .init(first:nil,second:nil)},requestStop:{}),recognition:execution.port,wallClock:{1_000_000_000_000},holdEpoch:1)
        try await owner.openMetadata();try execution.prime(owner.metadata?.provenance ?? [])
    }
}
extension MeetingSessionLifecycleTests {
    @MainActor func testSeventeenDurableAcceptedPartsReopenAndReprimeExactTwoRows() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({do {try await r.seed(17)} catch {XCTFail("durable seed failed: \(error)")}}) else {return}
        for index in 0..<17 {
            guard await hubComplete({do {try await r.transcribe(index)} catch {XCTFail("durable part failed: \(error)")}}) else {return}
        }
        let original = try XCTUnwrap(r.owner.metadata),rows = original.provenance
        XCTAssertEqual(original.chunks.compactMap(\.accepted).count,17);XCTAssertEqual(rows.count,2)
        let requested = try XCTUnwrap(rows.first {$0.role == .requested}),observed = try XCTUnwrap(rows.first {$0.role == .observed})
        XCTAssertTrue(original.chunks.allSatisfy {$0.accepted?.requested == requested.id && $0.accepted?.observed == observed.id})
        XCTAssertEqual(original.chunks.map(\.sequence),Array(0..<17).map(UInt64.init))
        let beforeReopenReads = r.bottom.payloadReads
        guard await hubComplete({do {try await r.detach();try await r.reopen()} catch {XCTFail("reopen failed")}}) else {return}
        XCTAssertEqual(r.bottom.payloadReads,beforeReopenReads,"explicit metadata reopen never reads audio or raw text")
        let reads = r.bottom.payloadReads,calls = r.bottom.calls,reopened = try XCTUnwrap(r.owner.metadata)
        XCTAssertEqual(reopened.created,original.created);XCTAssertEqual(reopened.expires,original.expires)
        XCTAssertEqual(reopened.chunks,original.chunks);XCTAssertEqual(reopened.provenance,rows)
        XCTAssertEqual(try r.owner.store.metadata(),reopened);XCTAssertEqual(r.bottom.payloadReads,reads);XCTAssertEqual(r.bottom.calls,calls)
        guard await hubComplete({do {try await r.transcribe(16)} catch {XCTFail("replacement with re-primed rows failed")}}) else {return}
        XCTAssertEqual(r.owner.metadata?.provenance,rows)
        XCTAssertEqual(r.owner.metadata?.chunks.last?.accepted?.requested,requested.id)
        XCTAssertEqual(r.owner.metadata?.chunks.last?.accepted?.observed,observed.id)
        XCTAssertEqual(r.jobs.count,18)
        guard await hubComplete({do {try await r.detach()} catch {XCTFail("detach failed")}}) else {return}
        XCTAssertTrue(r.bottom.descriptors.isEmpty)
    }
    @MainActor func testReplacementPhysicalRetirementPrecedesSuccessorAndFailureBlocksSuccessor() async throws {
        for failRetirement in [false,true] {
            let r = MeetingSequenceRig()
            guard await hubComplete({do {try await r.seed(2);try await r.transcribe(0)} catch {XCTFail("prefix failed")}}) else {return}
            let old = try XCTUnwrap(r.owner.metadata?.chunks[0].accepted),oldName = old.id.uuidString.lowercased()+".raw.txt"
            var sawUnlink = false
            r.bottom.observe = {op,name in
                if op == "unlink",name == oldName {
                    sawUnlink = true
                    if failRetirement {r.bottom.cut = r.bottom.events.count}
                }
            }
            guard await hubComplete({do {
                try await r.transcribe(0)
                if failRetirement {XCTFail("retirement failure must refuse completion")}
            } catch {if !failRetirement {XCTFail("replacement failed")}}}) else {return}
            XCTAssertTrue(sawUnlink)
            XCTAssertNotEqual(r.owner.metadata?.chunks[0].accepted?.id,old.id)
            if failRetirement {
                XCTAssertTrue(r.bottom.names.contains(oldName));XCTAssertEqual(r.owner.state,.unavailable);XCTAssertNotNil(r.owner.concern)
                let jobs = r.jobs.count
                guard await hubComplete({do {try await r.transcribe(1);XCTFail("successor must remain fenced")} catch {}}) else {return}
                XCTAssertEqual(r.jobs.count,jobs);r.owner.reserveQuit();XCTAssertFalse(r.owner.shutdownReady)
            } else {
                XCTAssertFalse(r.bottom.names.contains(oldName));XCTAssertEqual(r.owner.metadata?.retirement,.some(.none))
                r.onJob = {[weak r] job in guard let r else {return};if job.context.chunk == r.ids[1] {XCTAssertFalse(r.bottom.names.contains(oldName))}}
                guard await hubComplete({do {try await r.transcribe(1);try await r.detach()} catch {XCTFail("successor failed")}}) else {return}
            }
            r.bottom.observe = nil
        }
    }
    @MainActor func testVerifiedUTF8AssemblyAtRawLimitAndChangedSelectionSetRefusesOutput() async throws {
        let r = MeetingSequenceRig()
        // Sixteen actual 64 KiB UTF-8 results hit the inherited 1 MiB cap exactly.
        let part = String(repeating:"é",count:32_768),partBytes = Data(part.utf8)
        r.raw = {_ in partBytes}
        guard await hubComplete({do {try await r.seed(17)} catch {XCTFail("bounded raw seed failed: \(error)")}}) else {return}
        for i in 0..<16 {
            guard await hubComplete({do {try await r.transcribe(i)} catch {XCTFail("bounded raw part failed: \(error)")}}) else {return}
        }
        guard await hubComplete({do {
            let text = try await r.owner.openAcceptedText(authorized:{true})
            XCTAssertEqual(text.text.utf8.count,1_048_606)
            XCTAssertEqual(text.text,Array(repeating:part,count:16).joined(separator:"\n\n"))
            XCTAssertLessThanOrEqual(text.text.utf8.count,1_049_054)
            // Replace a selected result. The earlier exact metadata/result set is no longer an output grant.
            r.raw = {_ in Data("replacement".utf8)};try await r.transcribe(0)
            XCTAssertThrowsError(try r.owner.beginExplicitOutput(text))
        } catch {XCTFail("text boundary failed")}}) else {return}
        XCTAssertThrowsError(try MeetingSessionStore.ResultInput(Data(repeating:65,count:65_537)))
        XCTAssertThrowsError(try MeetingSessionStore.ResultInput(Data([0xc3,0x28])))
        guard await hubComplete({do {try await r.detach()} catch {XCTFail("detach failed")}}) else {return}
    }
}


extension MeetingSessionLifecycleTests {
    func testProtectionColdAtomicRetryPrechargeAndDeniedInterrupt129() throws {
        for interrupts in [1,129] {
            let bottom = LifecycleMeetingBottom(depth:2)
            let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{XCTFail("no wall read");return 0})
            var attempts = 0,lastTimeCount: Int?,timeDeltas: [Int] = [],writes = 0
            bottom.openFault = {_,name,_ in
                guard name == "/" else {return}
                attempts += 1
                if let lastTimeCount {timeDeltas.append(bottom.uptimeReads-lastTimeCount)}
                lastTimeCount = bottom.uptimeReads
                if attempts <= interrupts {throw MeetingStorageFault.interrupted}
            }
            do {
                try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in},perform:{writes += 1})
                XCTAssertEqual(interrupts,1)
            } catch {XCTAssertEqual(interrupts,129)}
            XCTAssertEqual(attempts,interrupts == 1 ? 2 : 129)
            XCTAssertTrue(timeDeltas.allSatisfy {$0 == 3},"interrupt charge, empty retry check, and next F3 attempt each consult original Work time")
            XCTAssertEqual(writes,interrupts == 1 ? 1 : 0)
            XCTAssertEqual(bottom.events.filter {$0.0 == "protection-entry"}.count,1)
            XCTAssertEqual(bottom.events.filter {$0.0 == "protection-path-open" && $0.1 == "/"}.count,attempts)
            XCTAssertEqual(bottom.closes,Array(bottom.openedFDs.reversed()));XCTAssertEqual(Set(bottom.closes).count,bottom.closes.count)
            XCTAssertTrue(bottom.descriptors.isEmpty);XCTAssertEqual(bottom.payloadReads,0)
            XCTAssertFalse(bottom.events.contains {$0.0 == "root-registered" || $0.0 == "flock-acquired" || $0.0 == "cold-acquire"})
        }
        let bottom = LifecycleMeetingBottom(depth:1)
        let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{0})
        var afterEntry: Int?
        bottom.observe = {op,_ in if op == "protection-entry" {afterEntry = 0}}
        bottom.uptimeHook = {
            guard let value = afterEntry else {return};afterEntry = value+1
            if afterEntry == 2 {bottom.tick = 31} // V2 charge returned; first F3 attempt precharge now refuses.
        }
        XCTAssertThrowsError(try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in XCTFail()},perform:{XCTFail()}))
        XCTAssertTrue(bottom.openNames.isEmpty,"expired Work refuses F3 before first atomic open")
    }
    func testProtectionReturnedFDIsTrackedBeforePostOpenFailureAndClosesInReverseOnce() throws {
        let bottom = LifecycleMeetingBottom(depth:3)
        let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{0})
        var returns = 0
        bottom.observe = {op,_ in
            if op == "base-open" {returns += 1;if returns == 2 {bottom.cut = bottom.events.count}}
        }
        XCTAssertThrowsError(try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in XCTFail()},perform:{XCTFail()}))
        XCTAssertEqual(bottom.openedFDs.count,2);XCTAssertEqual(bottom.closes,Array(bottom.openedFDs.reversed()))
        XCTAssertEqual(Set(bottom.closes).count,2);XCTAssertTrue(bottom.descriptors.isEmpty)
        XCTAssertEqual(bottom.payloadReads,0);XCTAssertFalse(store.protectionQuarantined)
    }
    @MainActor func testProtectionLoadedNamedRetryPrechargeDeniesInterrupt129AndExitsOutput() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({do {try await r.seed(1)} catch {XCTFail("loaded setup failed")}}) else {return}
        let carry = Set(r.bottom.descriptors.keys),reads = r.bottom.payloadReads,openCount = r.bottom.openNames.count,begin = r.bottom.events.count
        var active = false,attempts = 0,last: Int?,deltas: [Int] = [],writes = 0
        r.bottom.observe = {op,_ in if op == "protection-entry" {active = true}}
        r.bottom.namedFault = {_,name in
            guard active,name == "owner.json" else {return}
            attempts += 1;if let last {deltas.append(r.bottom.uptimeReads-last)};last = r.bottom.uptimeReads
            throw MeetingStorageFault.interrupted
        }
        XCTAssertThrowsError(try r.owner.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in XCTFail()},perform:{writes += 1}))
        XCTAssertEqual(attempts,129);XCTAssertTrue(deltas.allSatisfy {$0 == 3})
        XCTAssertEqual(writes,0);XCTAssertEqual(r.bottom.openNames.count,openCount,"loaded protection never opens a member")
        XCTAssertEqual(r.bottom.payloadReads,reads);XCTAssertEqual(Set(r.bottom.descriptors.keys),carry)
        XCTAssertTrue(r.store.actualHoldsDrained,"exact output hold exits even after retry-budget refusal")
        r.owner.reserveQuit();XCTAssertFalse(r.owner.shutdownReady)
        XCTAssertFalse(r.bottom.events.dropFirst(begin).contains {$0.0 == "root-registered" || $0.0 == "flock-acquired"})
    }
    @MainActor func testProtectionPostStreamTransferFailureUsesOnlyOnceStreamCloseAndPreservesCarry() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({do {try await r.seed(1)} catch {XCTFail("loaded setup failed")}}) else {return}
        let carry = Set(r.bottom.descriptors.keys),closeStart = r.bottom.closes.count,streamStart = r.bottom.streamCloses.count,reads = r.bottom.payloadReads
        var active = false
        r.bottom.observe = {op,_ in
            if op == "protection-entry" {active = true}
            if active,op == "fdopendir-transfer" {r.bottom.cut = r.bottom.events.count}
        }
        XCTAssertThrowsError(try r.owner.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in XCTFail()},perform:{XCTFail()}))
        let closed = Array(r.bottom.closes.dropFirst(closeStart)),streams = Array(r.bottom.streamCloses.dropFirst(streamStart))
        XCTAssertEqual(closed.count,1);XCTAssertEqual(closed,streams)
        let closedFD = try XCTUnwrap(closed.first);XCTAssertFalse(carry.contains(closedFD))
        XCTAssertEqual(Set(r.bottom.descriptors.keys),carry);XCTAssertTrue(r.store.actualHoldsDrained);XCTAssertEqual(r.bottom.payloadReads,reads)
    }
    @MainActor func testProtectionFinalNamespaceMemberAndAuthorityChangesRefuseBeforeWriter() async throws {
        enum Change: CaseIterable {case namespace,member,authority}
        for change in Change.allCases {
            let r = MeetingSequenceRig()
            guard await hubComplete({do {try await r.seed(1)} catch {XCTFail("loaded setup failed")}}) else {return}
            var allowed = true,writes = 0
            let reads = r.bottom.payloadReads,carry = Set(r.bottom.descriptors.keys),begin = r.bottom.events.count
            XCTAssertThrowsError(try r.owner.withExportProtection(operation:UUID(),authorized:{allowed},validateDestination:{_ in
                switch change {
                case .namespace:try r.bottom.add("unknown.json")
                case .member:r.bottom.rootNode!.children["owner.json"]!.s.st_ino += 1
                case .authority:allowed = false
                }
            },perform:{writes += 1}))
            XCTAssertEqual(writes,0);XCTAssertEqual(r.bottom.payloadReads,reads);XCTAssertEqual(Set(r.bottom.descriptors.keys),carry)
            XCTAssertTrue(r.store.actualHoldsDrained)
            XCTAssertFalse(r.bottom.events.dropFirst(begin).contains {$0.0 == "root-registered" || $0.0 == "flock-acquired" || $0.0 == "read-open"})
        }
    }
    func testProtectionOneOriginalWorkAcrossValidatorWriterAndFinishUncertainty() throws {
        for boundary in ["validator-time","writer-time","phase-exit","close-observed","before-outward-receipt"] {
            let bottom = LifecycleMeetingBottom(depth:3)
            let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{0})
            var writes = 0
            bottom.observe = {op,_ in if op == boundary {bottom.cut = bottom.events.count}}
            XCTAssertThrowsError(try store.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in
                if boundary == "validator-time" {bottom.tick = 31}
                else {bottom.tick = 20}
            },perform:{writes += 1;if boundary == "writer-time" {bottom.tick = 31}}))
            XCTAssertEqual(writes,boundary == "validator-time" ? 0 : 1)
            XCTAssertEqual(bottom.events.filter {$0.0 == "protection-entry"}.count,1)
            XCTAssertEqual(bottom.closes,Array(bottom.openedFDs.reversed()));XCTAssertEqual(Set(bottom.closes).count,bottom.closes.count)
            XCTAssertTrue(bottom.descriptors.isEmpty);XCTAssertEqual(bottom.payloadReads,0)
            if boundary == "close-observed" || boundary == "before-outward-receipt" {XCTAssertTrue(store.protectionQuarantined)}
            XCTAssertFalse(bottom.events.contains {$0.0 == "root-registered" || $0.0 == "flock-acquired" || $0.0 == "cold-acquire"})
        }
    }
}


extension MeetingSessionLifecycleTests {
    @MainActor func testReopenedSealedTooShortAndAcceptedSelectorsKeepDatesWithoutPayloadRead() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({do {try await r.seed(2,lastFrames:100);try await r.transcribe(0)} catch {XCTFail("selector setup failed")}}) else {return}
        let before = try XCTUnwrap(r.owner.metadata),reads = r.bottom.payloadReads
        guard await hubComplete({do {try await r.detach();try await r.reopen()} catch {XCTFail("selector reopen failed")}}) else {return}
        let after = try XCTUnwrap(r.owner.metadata)
        XCTAssertEqual(after.created,before.created);XCTAssertEqual(after.expires,before.expires)
        XCTAssertEqual(after.chunks.map(\.id),r.ids);XCTAssertEqual(after.chunks.map(\.stage),[.sealed,.tooShort])
        XCTAssertEqual(after.chunks.map(\.frames),[8000,100]);XCTAssertEqual(after.chunks.map(\.generation),[1,1])
        XCTAssertEqual(after.chunks.map(\.sourceGeneration),[7,7]);XCTAssertEqual(after.chunks.first?.accepted,before.chunks.first?.accepted)
        XCTAssertNil(after.chunks.last?.accepted);XCTAssertEqual(r.bottom.payloadReads,reads)
        guard await hubComplete({do {try await r.detach()} catch {XCTFail("selector detach failed")}}) else {return}
    }
    @MainActor func testRecoverableInterruptedAndDeletingMetadataReopenNeverStartsOrReadsPayload() async throws {
        for deleting in [false,true] {
            let bottom = LifecycleMeetingBottom(),session = UUID(),source = UUID(),segment = UUID(),epoch = UUID()
            let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
            let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16000,epoch:epoch,mapping:.unknown)
            _ = try store.admit(owner:UUID(),session:session,selections:[.init(instance:source,kind:.microphone,label:"Literal",generation:7)],segments:[.init(id:segment,track:0,generation:7,timing:timing,canonicalStart:0)],authorized:{true})
            let input = try MeetingSessionStore.ChunkInput(session:session,source:source,id:UUID(),generation:1,track:0,sourceGeneration:7,segment:segment,sequence:0,start:0,frames:8000,timing:timing,bytes:lifecycleWAV())
            let a = try store.chunkA(input,authorized:{true}),b = try store.chunkB(a,bytes:input.bytes,authorized:{true});_ = try store.chunkC(b,authorized:{true})
            if deleting {_ = try store.deleteIntent(id:UUID(),terminalGeneration:1,holdEpoch:1,authorized:{true})}
            let original = try XCTUnwrap(store.metadata());store.reserveQuit();try store.detach()
            let reads = bottom.payloadReads
            let next = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
            var starts = 0,recognitions = 0
            let owner = MeetingSessionOwner(store:next,capture:.init(validate:{_ in XCTFail("metadata cannot validate capture");return false},start:{_ in starts += 1;return .init(first:nil,second:nil)},requestStop:{}),recognition:.init(run:{_,_ in recognitions += 1;return Task {.failure(CancellationError())}},requestCancel:{}),wallClock:{1_000_000_000_000},holdEpoch:1)
            guard await hubComplete({do {try await owner.openMetadata()} catch {XCTFail("recoverable metadata open failed")}}) else {return}
            XCTAssertEqual(owner.metadata?.created,original.created);XCTAssertEqual(owner.metadata?.expires,original.expires)
            XCTAssertEqual(owner.metadata?.chunks.map(\.id),[input.id]);XCTAssertEqual(bottom.payloadReads,reads)
            XCTAssertEqual(starts,0);XCTAssertEqual(recognitions,0)
            if deleting {
                XCTAssertEqual(owner.state,.deleting);XCTAssertEqual(owner.metadata?.deleting,true)
                guard await hubComplete({do {try await owner.delete(id:UUID())} catch {XCTFail("durable deletion resume failed")}}) else {return}
                XCTAssertNil(owner.metadata);XCTAssertTrue(bottom.descriptors.isEmpty)
            } else {
                XCTAssertEqual(owner.state,.stopped);XCTAssertEqual(owner.metadata?.terminal,.interrupted);XCTAssertEqual(owner.metadata?.unknownCoverage,true)
                owner.reserveQuit();guard await hubComplete({do {try await owner.committedDetach()} catch {XCTFail("recovered interrupted detach failed")}}) else {return}
                XCTAssertTrue(bottom.descriptors.isEmpty)
            }
        }
    }
}


extension MeetingSessionLifecycleTests {
    @MainActor func testLoadedNamedRetryNextAttemptPrechargeRefusesBeforeSecondPrimitive() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({do {try await r.seed(1)} catch {XCTFail("loaded setup failed")}}) else {return}
        var active = false,attempts = 0,afterInterrupt = 0
        r.bottom.observe = {op,_ in if op == "protection-entry" {active = true}}
        r.bottom.namedFault = {_,name in
            guard active,name == "owner.json" else {return};attempts += 1
            r.bottom.uptimeHook = {
                afterInterrupt += 1
                if afterInterrupt == 3 {r.bottom.tick = 31} // interrupt and empty-check admitted; next F1 refuses.
            }
            throw MeetingStorageFault.interrupted
        }
        XCTAssertThrowsError(try r.owner.withExportProtection(operation:UUID(),authorized:{true},validateDestination:{_ in XCTFail()},perform:{XCTFail()}))
        XCTAssertEqual(attempts,1);XCTAssertEqual(afterInterrupt,3);XCTAssertTrue(r.store.actualHoldsDrained)
    }
    func testProtectionWorkDeniedInterrupt129KeepsOnly128Admissions() throws {
        let bottom = LifecycleMeetingBottom(),work = SavedAudioImportStorage.MeetingLease.Work(bottom,carry:0)
        for _ in 0..<128 {try work.charge(f:1);try work.charge(interrupt:true);try work.charge()}
        try work.charge(f:1) // observed 129th attempt is prepaid; its interrupt admission is denied.
        XCTAssertThrowsError(try work.charge(interrupt:true))
        XCTAssertEqual(work.interrupts,128);XCTAssertEqual(work.fixed,129)
        XCTAssertEqual(work.opens,0);XCTAssertEqual(work.closes,0)
    }
}


/// S3 app-port wiring only; the existing lifecycle bodies and fixtures above are unchanged.
final class MeetingSelectedApplicationOwnerLifecycleTests: XCTestCase {
    @MainActor func testDefaultOffApplicationAdapterOwnerDoesNotAdmitOrStart() async throws {
        let bottom = LifecycleMeetingBottom(), binding = selectedApplicationTestBinding()
        let backend = SelectedApplicationTestBackend(binding)
        let adapter = MeetingSelectedApplicationCapture(binding:binding,core:backend.port)
        let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
        let owner = MeetingSessionOwner(store:store,singleSource:adapter.port,recognition:.init(run:{ _,_ in
            XCTFail("Recognition was not requested"); return Task { .failure(MeetingSession.Failure.unavailable) }
        },requestCancel:{}),wallClock:{1_000_000_000_000},holdEpoch:1)
        let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:binding.captureEpoch,mapping:.unknown)
        let start = SelectedApplicationTestOperation {
            try await owner.startSingleSource(owner:UUID(),session:UUID(),selection:selectedApplicationTestSelection(binding),
                segment:.init(id:UUID(),track:0,generation:binding.sourceGeneration,timing:timing,canonicalStart:0))
        }
        guard let result = await selectedApplicationTestCompleted(self,start) else { return }
        XCTAssertThrowsError(try result.get()); XCTAssertEqual(owner.state,.idle)
        XCTAssertEqual(bottom.calls,0); XCTAssertTrue(bottom.descriptors.isEmpty)
        XCTAssertEqual(backend.pureChecks,0); XCTAssertEqual(backend.contextChecks,0); XCTAssertEqual(backend.starts,0)
    }
    @MainActor func testApplicationAdapterOwnerJoinsBodyCleanupAndWriterAcrossStopAndQuitCancel() async throws {
        for quitCancel in [false,true] {
            let bottom = LifecycleMeetingBottom(), binding = selectedApplicationTestBinding()
            bottom.retainSourceBytes = true
            let backend = SelectedApplicationTestBackend(binding); backend.initialPCM = [-1,0.5,0,1]
            let adapter = MeetingSelectedApplicationCapture(binding:binding,core:backend.port,enabled:true)
            let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{1_000_000_000_000})
            var recognitions = 0
            let owner = MeetingSessionOwner(store:store,singleSource:adapter.port,recognition:.init(run:{ _,_ in
                recognitions += 1; return Task { .failure(MeetingSession.Failure.unavailable) }
            },requestCancel:{}),wallClock:{1_000_000_000_000},holdEpoch:1)
            let selection = selectedApplicationTestSelection(binding)
            let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:binding.captureEpoch,mapping:.unknown)
            let writerEntered = XCTestExpectation(description:"selected application writer owns actual store body")
            let held = LifecycleHeldOperation(writerEntered)
            defer { held.open(); backend.releaseAll(); bottom.observe = nil }
            let starting = SelectedApplicationTestOperation {
                try await owner.startSingleSource(owner:UUID(),session:UUID(),selection:selection,
                    segment:.init(id:UUID(),track:0,generation:binding.sourceGeneration,timing:timing,canonicalStart:0))
            }
            guard let started = await selectedApplicationTestCompleted(self,starting) else { return }; try started.get()
            let ingress = try XCTUnwrap(backend.ingress)
            XCTAssertEqual(backend.starts,1); XCTAssertEqual(backend.receivedBinding,binding)
            XCTAssertEqual(backend.checkedContext,ingress.context); XCTAssertEqual(owner.metadata?.selections,[selection])
            XCTAssertTrue(ingress.facts.open); XCTAssertEqual(ingress.facts.allocated,2); XCTAssertEqual(ingress.facts.accepted,4)
            XCTAssertFalse(store.actualHoldsDrained)
            bottom.observe = { operation,name in
                if operation == "write",name?.hasSuffix(".source.pending") == true { held.holdOnce() }
            }
            if quitCancel { owner.reserveQuit(); owner.cancelQuit() }
            let stopping = SelectedApplicationTestOperation { try await owner.stop() }
            await fulfillment(of:[backend.stopRequested],timeout:3)
            XCTAssertFalse(ingress.facts.open); XCTAssertTrue(ingress.facts.bodyEntered)
            XCTAssertFalse(backend.didComplete); XCTAssertNil(stopping.result); XCTAssertFalse(owner.shutdownReady)
            XCTAssertThrowsError(try ingress.enter()); XCTAssertEqual(try backend.latePCM([1]),0)
            let successor = adapter.start(selection,ingress:ingress)
            XCTAssertEqual(successor.source,selection.instance)
            if case .actual = successor.exit { XCTFail("An adapter identity cannot acquire a successor") }
            backend.releaseBody(); await fulfillment(of:[backend.cleanupEntered],timeout:3)
            XCTAssertFalse(ingress.facts.bodyEntered); XCTAssertFalse(ingress.facts.ended)
            XCTAssertFalse(backend.didComplete); XCTAssertNil(stopping.result); XCTAssertFalse(store.actualHoldsDrained)
            backend.releaseCleanup(); await fulfillment(of:[backend.completed,writerEntered],timeout:3)
            guard backend.didComplete else { XCTFail("No actual completion; not joining"); return }
            if let actual = backend.task { await actual.value }
            // Source completion cannot stand in for an entered writer's actual return.
            XCTAssertNil(stopping.result); XCTAssertFalse(owner.shutdownReady); held.open()
            guard let stopped = await selectedApplicationTestCompleted(self,stopping) else { return }; try stopped.get()
            bottom.observe = nil
            XCTAssertNil(backend.error); XCTAssertFalse(backend.timedOut); XCTAssertFalse(held.didTimeOut)
            XCTAssertEqual(backend.stopRequests,1); XCTAssertEqual(backend.starts,1); XCTAssertEqual(recognitions,0)
            XCTAssertTrue(store.actualHoldsDrained); XCTAssertEqual(owner.projection.state,.stopped)
            XCTAssertEqual(owner.projection.acknowledgedChunks,1); XCTAssertEqual(ingress.facts.allocated,2)
            let ledger = try MeetingSession.Ledger.decode(bottom.metadata)
            XCTAssertEqual(ledger.tracks.count,1); XCTAssertEqual(ledger.tracks.first?.selection,selection)
            let chunk = try XCTUnwrap(ledger.chunks.first)
            XCTAssertEqual(chunk.track,0); XCTAssertEqual(chunk.sourceGeneration,binding.sourceGeneration)
            XCTAssertEqual(chunk.timing,timing); XCTAssertEqual(chunk.frames,4)
            let files = bottom.rootNode?.children.values.filter { $0.name.hasSuffix(".wav") } ?? []
            XCTAssertEqual(files.count,1)
            let file = try XCTUnwrap(files.first)
            XCTAssertEqual(Data(file.bytes(0,file.length).dropFirst(44)),Data([0,128,0,64,0,0,255,127]))
            owner.reserveQuit(); XCTAssertTrue(owner.shutdownReady)
            let detach = SelectedApplicationTestOperation { try await owner.committedDetach() }
            guard let detached = await selectedApplicationTestCompleted(self,detach) else { return }; try detached.get()
            XCTAssertTrue(bottom.descriptors.isEmpty)
        }
    }
}

extension MeetingSessionLifecycleTests {
    /// Lane 02 review focus: a quit mid-recording still stops and saves; the next launch lists the note
    /// as saved with its sealed audio intact (bootstrap recovery, now per note root).
    @MainActor func testQuitStillStopsAndSaves() async throws {
        let r = try MeetingHubRig(); defer { r.release() }
        let note = try XCTUnwrap(r.controller.startNote(source:.microphone,continuing:nil))
        guard await hubComplete({await r.controller.drainActions()}),await hubEntered([r.engine.started]) else { return }
        r.engine.emit([Float](repeating:0.5,count:8000))
        r.controller.reserveShutdown(); let ready = await r.controller.drainRestart(); XCTAssertTrue(ready)
        XCTAssertFalse(r.engine.isRunning); XCTAssertTrue(r.admission.isAvailable)
        let audio = try lifecycleSourceBytes(r.notes.bottom(note:note))
        XCTAssertEqual(audio.count,1)
        let next = try MeetingHubRig(notes:r.notes); defer { next.release() }
        next.controller.maintainSavedMeeting(); guard await hubComplete({await next.controller.drainActions()}) else { return }
        let record = try next.library.load(note)
        XCTAssertEqual(record.status,.saved); XCTAssertTrue(record.audioKept); XCTAssertEqual(record.durationMs,500)
        XCTAssertEqual(next.controller.model.metadata?.chunks.count,1); XCTAssertEqual(try lifecycleSourceBytes(r.notes.bottom(note:note)),audio)
    }
    /// Lane 02 fix round 1: abrupt stops (ledgers still active) in two note roots, reopened late. The note still
    /// inside its 30-day store window is recovered, kept past its 7-day raw deadline, and its audio bytes are
    /// unchanged. The note whose store passed its own 30-day deadline (which refuses Keep) is retired by the
    /// store's expiry, is marked failed, and blocks neither the other note nor a new recording.
    @MainActor func testDelayedRecoveryOfAbruptStopsAcrossNotesKeepsAudio() async throws {
        let day: Int64 = 86_400_000_000_000, t0: Int64 = 1_000_000_000_000
        let notes = HubNoteFixture(bottom:nil); defer { notes.remove() }
        notes.first.retainSourceBytes = true
        func seed(created: Int64,fill: UInt8) throws -> (UUID,[String:Data]) {
            let id = UUID()
            try notes.library.create(NoteRecord(id:id,created:created,sources:[.init(label:"Microphone",kind:"microphone")],status:.recording,route:"onDevice",audioKept:true))
            let bottom = try notes.bottom(note:id), session = UUID(), source = UUID(), segment = UUID()
            let store = MeetingSessionStore(root:bottom.rootURL,profile:.init(),bottom:bottom,wallClock:{created})
            let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:UUID(),mapping:.unknown)
            _ = try store.admit(owner:UUID(),session:session,selections:[.init(instance:source,kind:.microphone,label:"Literal",generation:1)],
                segments:[.init(id:segment,track:0,generation:1,timing:timing,canonicalStart:0)],authorized:{true})
            var wav = lifecycleWAV(); wav.replaceSubrange(44..<wav.count,with:(0..<16_000).map { UInt8(truncatingIfNeeded:Int($0)+Int(fill)) })
            let input = try MeetingSessionStore.ChunkInput(session:session,source:source,id:UUID(),generation:1,track:0,sourceGeneration:1,segment:segment,
                sequence:0,start:0,frames:8000,timing:timing,bytes:wav)
            let a = try store.chunkA(input,authorized:{true}), b = try store.chunkB(a,bytes:wav,authorized:{true}); _ = try store.chunkC(b,authorized:{true})
            store.reserveQuit(); try store.detach() // abrupt: no terminal, the ledger stays active
            return (id,lifecycleSourceBytes(bottom))
        }
        let (old,_) = try seed(created:t0,fill:3), (recent,recentAudio) = try seed(created:t0+23*day,fill:7)
        XCTAssertEqual(recentAudio.count,1)
        let next = try MeetingHubRig(notes:notes); defer { next.release() }
        next.clock = t0+31*day
        next.controller.maintainSavedMeeting(); guard await hubComplete({await next.controller.drainActions()}) else { return }
        let kept = try notes.library.load(recent)
        XCTAssertEqual(kept.status,.saved); XCTAssertTrue(kept.audioKept); XCTAssertNil(kept.audioExpires); XCTAssertEqual(kept.durationMs,500)
        XCTAssertEqual(try lifecycleSourceBytes(notes.bottom(note:recent)),recentAudio)
        let expired = try notes.library.load(old)
        XCTAssertEqual(expired.status,.failed); XCTAssertNotNil(expired.failure)
        XCTAssertEqual(next.controller.model.metadata?.chunks.count,1, "the newest note loads")
        XCTAssertNotNil(next.controller.startNote(source:.microphone,continuing:nil))
        guard await hubComplete({await next.controller.drainActions()}) else { return }
        XCTAssertEqual(next.controller.model.state,.recording, "a late-recovered root does not block a new recording")
        next.controller.stopNote(); guard await hubComplete({await next.controller.drainActions()}) else { return }
    }
}

extension MeetingStreamingIngressLifecycleTests {
    private enum Cut: String {
        case segmentEmpty, segmentPartial, segmentDraft, beforeAllocation
        case created, emptySynced, registrationEmpty, registrationPartial, registrationDraft, registered
        case partialAudio, fullAudio, audioSynced, writeEmpty, writePartial, writeDraft, written
        case renamed, sealEmpty, sealPartial, sealDraft, sealed, normalStop
    }

    // A process exit leaves the directory entries, file identities and bytes at the checkpoint.
    // No descriptor, flock, store or in-process registry is carried into the new hub.
    private typealias Node = LifecycleMeetingBottom.Node
    private static func snapshot(_ node: Node) -> Node {
        let copy = Node(name:node.name,inode:UInt64(node.s.st_ino),directory:node.s.st_mode & S_IFMT == S_IFDIR)
        copy.s = node.s; copy.body = node.body; copy.privateRoot = node.privateRoot
        copy.children = node.children.mapValues(snapshot)
        return copy
    }

    private func restore(_ image: Node,to disk: LifecycleMeetingBottom) throws {
        disk.top.s = image.s; disk.top.children = image.children
        var root = disk.top
        for part in disk.rootURL.path.split(separator:"/") { root = try XCTUnwrap(root.children[String(part)]) }
        disk.rootNode = root
    }

    @MainActor private func checkRecovery(_ cuts: [Cut]) async throws {
        for timed in [false,true] {
            var images: [(Int,Cut,Node)] = []
            // 30 s timed, 30 s without stamps, then 2.5 s timed after a 2 s gap. Distinct PCM on each.
            let hosts: [Int64?] = [160_000,nil,1_152_000]
            let result = try await record(timed:timed) { rig in
                let bottom = rig.bottom
                for i in hosts.indices {
                    if i > 0 { try await rig.recharge(after:i) }
                    // Each change opens a segment. With timing off, all three use the admitted one.
                    let phases: [(empty: Cut,partial: Cut,synced: Cut,published: Cut)] = [
                        (.segmentEmpty,.segmentPartial,.segmentDraft,.beforeAllocation),
                        (.registrationEmpty,.registrationPartial,.registrationDraft,.registered),
                        (.writeEmpty,.writePartial,.writeDraft,.written),
                        (.sealEmpty,.sealPartial,.sealDraft,.sealed)]
                    var step = timed ? 0 : 1, writes = 0
                    func save(_ cut: Cut) {
                        if cuts.contains(cut) { images.append((i,cut,Self.snapshot(bottom.top))) }
                    }
                    bottom.observe = { op,name in
                        guard step < phases.count else { return } // stop has its own publication
                        let phase = phases[step]
                        if op == "encode-ledger",phase.published == .sealed { save(.renamed) }
                        if name == "manifest.next" {
                            // One short write leaves a real prefix of the next manifest.
                            if op == "created" { save(phase.empty); bottom.writeLimit = 256 }
                            if op == "write",bottom.rootNode?.children["manifest.next"]?.length == 256 {
                                save(phase.partial); bottom.writeLimit = .max
                            }
                            if op == "rename" { save(phase.synced) }
                        }
                        if op == "publication" { save(phase.published); step += 1 }
                        guard name?.hasSuffix(".source.pending") == true else { return }
                        switch op {
                        case "exclusive-create" where !timed: save(.beforeAllocation)
                        case "created": save(.created)
                        case "allocation-registered": save(.emptySynced)
                        case "write":
                            writes += 1
                            if writes == 2 { save(.partialAudio) }
                        case "input-hash": save(.fullAudio)
                        case "read-open" where phase.published == .written: save(.audioSynced)
                        default: break
                        }
                    }
                    let samples = [Float](repeating:[Float(0.25),-0.5,0.75][i],count:8_000)
                    for offset in stride(from:0,to:i == 2 ? 40_000 : 480_000,by:8_000) {
                        XCTAssertEqual(try rig.input(samples,hostFrame:hosts[i].map { $0+Int64(offset) }),8_000)
                    }
                }
            }
            let bottom = result.rig.bottom
            bottom.observe = nil
            XCTAssertEqual(result.chunks.map(\.frames),[480_000,480_000,40_000])
            guard result.chunks.count == 3 else { return }
            XCTAssertEqual(result.chunks.map(\.timing.pts),timed ? [160_000,0,1_152_000] : [0,0,0])
            if cuts.contains(.normalStop) { images.append((2,.normalStop,Self.snapshot(bottom.top))) }
            let expected = cuts.filter { timed || ![.segmentEmpty,.segmentPartial,.segmentDraft].contains($0) }
            for cut in expected {
                XCTAssertEqual(images.filter { $0.1 == cut }.map { $0.0 },cut == .normalStop ? [2] : [0,1,2],cut.rawValue)
            }
            let audio = lifecycleSourceBytes(bottom)
            for (index,cut,image) in images {
                try await reopen(image,at:cut,index:index,timed:timed,original:result.chunks,audio:audio)
            }
        }
    }

    @MainActor private func reopen(_ image: Node,at cut: Cut,index: Int,timed: Bool,
        original: [MeetingSessionStore.ChunkMetadata],audio: [String:Data]) async throws {
        let label = "\(cut.rawValue), chunk \(index+1), timing \(timed)"
        let notes = HubNoteFixture(bottom:nil), id = UUID()
        defer { notes.remove() }
        try notes.library.create(.init(id:id,created:1_000_000_000_000,sources:[.init(label:"Microphone",kind:"microphone")],
                                       status:.recording,route:"onDevice",audioKept:true))
        let disk = try notes.bottom(note:id)
        try restore(image,to:disk)
        let root = try XCTUnwrap(disk.rootNode)
        let before = try MeetingSession.Ledger.decode(disk.metadata)
        let normal = cut == .normalStop
        XCTAssertEqual(before.state,normal ? .stopped : .active,label)
        let opening = [Cut.segmentEmpty,.segmentPartial,.segmentDraft].contains(cut)
        XCTAssertEqual(before.segments.count,timed ? index + (opening ? 1 : 2) : 1,label)
        // Verify the actual bytes at the cut independently of the stage the manifest acknowledges.
        let name = MeetingSession.uuid(original[index].id)+".source"
        let pending = root.children[name+".pending"], final = root.children[name+".wav"]
        let wav = try XCTUnwrap(audio[name+".wav"])
        let count: Int
        switch cut {
        case .segmentEmpty,.segmentPartial,.segmentDraft,.beforeAllocation:
            XCTAssertNil(pending,label); count = index
        case .created,.emptySynced,.registrationEmpty,.registrationPartial,.registrationDraft,.registered,.partialAudio:
            XCTAssertEqual(pending?.length,cut == .partialAudio ? 65_536 : 0,label); count = index
        case .fullAudio,.audioSynced,.writeEmpty,.writePartial,.writeDraft,.written:
            XCTAssertEqual(pending?.bytes(0,MeetingSession.sourceBytes),wav,label); count = index+1
        case .renamed,.sealEmpty,.sealPartial,.sealDraft,.sealed,.normalStop:
            XCTAssertNil(pending,label)
            XCTAssertEqual(final?.bytes(0,MeetingSession.sourceBytes),wav,label); count = index+1
        }
        let hub = try MeetingHubRig(notes:notes)
        defer { hub.release() }
        hub.controller.maintainSavedMeeting()
        guard await hubComplete({ await hub.controller.drainActions() }) else { return }
        let record = try notes.library.load(id)
        let model = hub.controller.model
        XCTAssertEqual(hub.controller.loadedNote,id,label)
        if let metadata = model.metadata {
            XCTAssertEqual(record.status,.saved,label)
            XCTAssertTrue(record.audioKept && metadata.kept && !metadata.unavailable,label)
            XCTAssertEqual(metadata.terminal,normal ? .normalStop : .interrupted,label)
            XCTAssertEqual(metadata.unknownCoverage,!normal,label)
            XCTAssertFalse(disk.names.contains("manifest.next"),label)
            let expected = Array(original.prefix(count)), chunks = metadata.chunks
            let ledger = try MeetingSession.Ledger.decode(disk.metadata)
            XCTAssertEqual(ledger.chunks.prefix(count).map(\.segment),Array((timed ? [1,2,3] : [0,0,0]).prefix(count)),label)
            XCTAssertEqual(chunks.prefix(count).map(\.timing),expected.map(\.timing),label)
            let playable = chunks.filter { $0.stage == .sealed && !$0.audioRemoved }
            XCTAssertEqual(playable.map(\.id),expected.map(\.id),"\(label), stages \(chunks.map(\.stage))")
            let placed = NoteTimeline.place(chunks)
            let starts: [Int64] = [0,30_000,timed ? 62_000 : 60_000]
            let ends: [Int64] = [0,30_000,60_000,timed ? 64_500 : 62_500]
            XCTAssertEqual(record.durationMs,ends[count],label)
            XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },Array(starts.prefix(count)),label)
            XCTAssertEqual(placed.gaps,timed && count == 3 ? [.init(track:0,start:60_000,end:62_000,measured:true)] : [],label)
            XCTAssertEqual(placed.approximate,count > 0 && (!timed || count > 1),label)
            hub.controller.openPage()
            guard await hubComplete({ await hub.controller.drainActions() }) else { return }
            for chunk in playable {
                let wav = try await hub.controller.readNoteAudio(id,chunk:chunk.id)
                XCTAssertEqual(wav,audio[MeetingSession.uuid(chunk.id)+".source.wav"],label)
            }
        } else { XCTFail("\(label) reopened as \(record.status), \(model.state). \(model.message ?? "")") }
        hub.controller.reserveShutdown()
        let detached = await hub.controller.drainRestart()
        XCTAssertTrue(detached && disk.descriptors.isEmpty,label)
        // Check the last complete WAV through the store too, even if the page offers no playback.
        // A refused read fences its lease, so use a fresh one after the hub has detached.
        if detached,count == index+1,let saved = model.metadata {
            let reader = MeetingSessionStore(root:disk.rootURL,profile:.init(),bottom:disk,wallClock:{1_000_000_000_000})
            _ = try reader.bootstrap()
            do {
                let bytes = try reader.readSource(session:saved.session,chunk:original[index].id,authorized:{true})
                XCTAssertEqual(bytes,wav,label)
            } catch { XCTFail("\(label) complete WAV could not be read: \(error)") }
            try reader.detach()
        }
    }

    private func recoveryStore(_ disk: LifecycleMeetingBottom, at now: Int64 = 1_000_000_000_000) -> MeetingSessionStore {
        MeetingSessionStore(root:disk.rootURL,profile:.init(),bottom:disk,wallClock:{now})
    }

    // Use the normal store writer. For a registered chunk, leave its full WAV in place before B publishes.
    @discardableResult private func prepare(_ disk: LifecycleMeetingBottom,
        _ chunks: [(track: Int,frames: Int,stage: MeetingSession.Stage)] = [], stopped: Bool = false) throws -> MeetingSession.Ledger {
        let store = recoveryStore(disk), session = UUID()
        let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:UUID(),mapping:.unknown)
        let tracks = 0...(chunks.map(\.track).max() ?? 0)
        let sources = tracks.map { MeetingSession.Selection(instance:UUID(),kind:$0 == 0 ? .microphone : .selectedApplication,label:"Input",generation:1) }
        let segments = tracks.map { MeetingSession.Segment(id:UUID(),track:$0,generation:1,timing:timing,canonicalStart:0) }
        _ = try store.admit(owner:UUID(),session:session,selections:sources,segments:segments,authorized:{true})
        for (track,frames,stage) in chunks {
            let t = try MeetingSession.Ledger.decode(disk.metadata).tracks[track], wav = lifecycleWAV(frames:frames)
            let input = try MeetingSessionStore.ChunkInput(session:session,source:sources[track].instance,id:UUID(),generation:1,track:track,
                sourceGeneration:1,segment:segments[track].id,sequence:t.sequence,start:t.captured,frames:UInt64(frames),timing:timing,bytes:wav)
            let a = try store.chunkA(input,authorized:{true})
            if stage == .registered {
                let node = try XCTUnwrap(disk.rootNode?.children[MeetingSession.uuid(input.id)+".source.pending"])
                node.body = .metadata(wav); node.s.st_size = Int64(wav.count); node.s.st_mtimespec.tv_sec += 1
            } else {
                let b = try store.chunkB(a,bytes:wav,authorized:{true})
                if stage == .sealed { _ = try store.chunkC(b,authorized:{true}) }
            }
        }
        if stopped { _ = try store.terminal(reason:.normalStop,unknownMask:0,generation:1,holdEpoch:1,flags:0,authorized:{true}) }
        try store.detach(); disk.reset(); disk.payloadReads = 0
        return try MeetingSession.Ledger.decode(disk.metadata)
    }

    @discardableResult private func interrupt(_ store: MeetingSessionStore) throws -> MeetingSessionStore.Receipt {
        try store.terminal(reason:.interrupted,unknownMask:3,generation:0,holdEpoch:1,flags:1,authorized:{true})
    }

    func testNoteRecoveryRefusesAmbiguousStraysWithoutUnlinking() throws {
        let id = MeetingSession.uuid(lifecycleID(0xabcdef)), source = id+".source.pending", result = id+".result.pending"
        for draft in [false,true] {
            for scenario in ["nonempty","two","uppercase","malformed","activeResult","stoppedSource","foreign","unlistedWAV","deleting","linked"] {
                let disk = LifecycleMeetingBottom(), label = "\(scenario), draft \(draft)"
                try prepare(disk,stopped:scenario == "stoppedSource")
                if scenario == "deleting" {
                    let store = recoveryStore(disk)
                    _ = try store.bootstrap()
                    _ = try store.deleteIntent(id:UUID(),terminalGeneration:1,holdEpoch:1,authorized:{true})
                    try store.detach()
                }
                switch scenario {
                case "nonempty": try disk.add(source,data:Data([1]))
                case "two": try disk.add(source); try disk.add(MeetingSession.uuid(UUID())+".source.pending")
                case "uppercase": try disk.add(id.uppercased()+".source.pending")
                case "malformed": try disk.add("not-a-uuid.source.pending")
                case "activeResult","deleting": try disk.add(result)
                case "stoppedSource": try disk.add(source)
                case "foreign": try disk.add(source); try disk.add("foreign.txt")
                case "unlistedWAV": try disk.add(source); try disk.add(id+".source.wav")
                default: try disk.add(source); disk.rootNode?.children[source]?.s.st_nlink = 2
                }
                if draft { try disk.add("manifest.next",data:Data([123])) }
                disk.reset()
                let root = try XCTUnwrap(disk.rootNode), files = root.children.mapValues { $0.bytes(0,$0.length) }
                let store = recoveryStore(disk)
                XCTAssertThrowsError(try store.bootstrap(),label)
                XCTAssertEqual(root.children.mapValues { $0.bytes(0,$0.length) },files,label)
                XCTAssertFalse(disk.events.contains { $0.0 == "unlink" },label)
                XCTAssertEqual(disk.payloadReads,0,label)
                XCTAssertTrue(disk.descriptors.isEmpty,label)
            }
        }
    }

    func testNoteRecoveryDiscardsOneEmptyPlaceholderBeforeOpening() throws {
        for stopped in [false,true] {
            for draft in [false,true] {
                let disk = LifecycleMeetingBottom()
                let ledger = try prepare(disk,[(0,8000,.sealed)],stopped:stopped), names = disk.names
                let name = MeetingSession.uuid(UUID())+(stopped ? ".result.pending" : ".source.pending")
                let outside = Node(name:name,inode:42,directory:false)
                disk.top.children[name] = outside
                try disk.add(name)
                if draft { try disk.add("manifest.next",data:Data([123])) }
                let store = recoveryStore(disk)
                XCTAssertEqual(try store.bootstrap().session,ledger.session)
                XCTAssertEqual(disk.names,names); XCTAssertEqual(disk.payloadReads,0)
                XCTAssertTrue(disk.top.children[name] === outside); XCTAssertEqual(outside.s.st_nlink,1)
                XCTAssertEqual(store.lastOperation?.cost.syncAttempts,1)
                XCTAssertLessThan(try XCTUnwrap(disk.events.lastIndex { $0.0 == "unlink" }),try XCTUnwrap(disk.events.lastIndex { $0.0 == "directory-sync" }))
                try interrupt(store)
                XCTAssertEqual(try store.metadata()?.terminal,stopped ? .normalStop : .interrupted)
                XCTAssertEqual(try store.readSource(session:ledger.session,chunk:ledger.chunks[0].id,authorized:{true}),lifecycleWAV())
                try store.detach()
            }
        }
    }

    @MainActor func testNoteRecoveryExpiredRecordingWithStrayStillExpires() async throws {
        let notes = HubNoteFixture(bottom:nil), id = UUID()
        defer { notes.remove() }
        try notes.library.create(.init(id:id,created:1_000_000_000_000,sources:[.init(label:"Microphone",kind:"microphone")],
                                       status:.recording,route:"onDevice",audioKept:true))
        let disk = try notes.bottom(note:id), ledger = try prepare(disk,[(0,8000,.registered)])
        let stray = MeetingSession.uuid(UUID())+".source.pending"
        try disk.add(stray)
        let hub = try MeetingHubRig(notes:notes)
        defer { hub.release() }
        hub.clock = ledger.expires
        hub.controller.maintainSavedMeeting()
        guard await hubComplete({ await hub.controller.drainActions() }) else { return }
        let record = try notes.library.load(id)
        XCTAssertEqual(record.status,.failed); XCTAssertFalse(record.audioKept)
        XCTAssertEqual(record.failure,"This recording expired before Parla could reopen it.")
        XCTAssertTrue(disk.events.contains { $0.0 == "unlink" && $0.1 == stray })
        XCTAssertTrue(disk.names.isEmpty); XCTAssertNil(hub.controller.model.metadata)
        XCTAssertEqual(disk.payloadReads,0)
    }

    func testNoteRecoveryLeavesUnverifiedAudioUntouched() throws {
        for stage in [MeetingSession.Stage.registered,.written] {
            for fault in ["hash","identity","short","oversize","mode","link","absent"] {
                let disk = LifecycleMeetingBottom(), label = "\(stage) \(fault)"
                let ledger = try prepare(disk,[(0,8000,.sealed),(0,8000,stage)]), tail = ledger.chunks[1]
                let node = try XCTUnwrap(disk.rootNode?.children[tail.pending])
                var bytes = node.bytes(0,node.length)
                switch fault {
                case "hash": bytes[44] ^= 1
                case "identity": node.s.st_ino += 100
                case "short": bytes.removeLast()
                case "oversize": bytes.append(0)
                case "mode": node.s.st_mode = S_IFREG | 0o644
                case "link": node.s.st_nlink = 2
                default:
                    // The lookup misses after enumeration. The original entry is back for the exit audit.
                    let root = try XCTUnwrap(disk.rootNode)
                    disk.namedFault = { _,name in if name == tail.pending { root.children[name] = nil } }
                    disk.observe = { op,_ in if op == "encode-ledger" { root.children[tail.pending] = node } }
                }
                node.body = .metadata(bytes); node.s.st_size = Int64(bytes.count)
                let member = SavedAudioImportStorage.Member(node.s), names = disk.names, store = recoveryStore(disk)
                _ = try store.bootstrap(); XCTAssertEqual(disk.payloadReads,0,label)
                XCTAssertEqual(store.lastOperation?.cost.syncAttempts,0,label)
                try interrupt(store)
                XCTAssertEqual(disk.payloadReads > 0,fault == "hash",label)
                XCTAssertEqual(try MeetingSession.Ledger.decode(disk.metadata).chunks,ledger.chunks,label)
                XCTAssertEqual(disk.names,names,label)
                XCTAssertTrue(disk.rootNode?.children[tail.pending] === node,label)
                XCTAssertEqual(SavedAudioImportStorage.Member(node.s),member,label)
                XCTAssertEqual(node.bytes(0,node.length),bytes,label)
                let saved = try XCTUnwrap(store.metadata()), timeline = NoteTimeline.place(saved.chunks)
                XCTAssertFalse(saved.unavailable,label); XCTAssertEqual(timeline.end,500,label)
                XCTAssertEqual(timeline.starts,[ledger.chunks[0].id:0],label)
                XCTAssertEqual(try store.readSource(session:ledger.session,chunk:ledger.chunks[0].id,authorized:{true}),lifecycleWAV(),label)
                try store.detach()
            }
        }
    }

    // A complete chunk that cannot be opened, classified or read stays unfinished. The note still opens and keeps its other audio.
    func testNoteRecoveryUnreadableChunkStaysUnfinishedAndTheNoteStillOpens() throws {
        for fault in ["write-open","read-open","offloaded","offloaded-at-read"] {
            let disk = LifecycleMeetingBottom(), label = fault
            let ledger = try prepare(disk,[(0,8000,.sealed),(0,8000,.registered),(0,8000,.registered)])
            let tail = ledger.chunks[2], node = try XCTUnwrap(disk.rootNode?.children[tail.pending])
            switch fault {
            case "write-open": disk.openFault = { _,name,mode in if name == tail.pending,mode == .write { throw MeetingStorageFault.io } }
            case "read-open": disk.openFault = { _,name,mode in if name == tail.pending,mode == .read { throw MeetingStorageFault.io } }
            case "offloaded": node.s.st_flags |= 0x4000_0000 // refused with the write descriptor still open
            default: disk.observe = { op,name in if op == "read-open",name == tail.pending { node.s.st_flags |= 0x4000_0000 } } // read descriptor open
            }
            let store = recoveryStore(disk)
            _ = try store.bootstrap()
            XCTAssertNoThrow(try interrupt(store),label)
            let saved = try XCTUnwrap(store.metadata())
            XCTAssertEqual(saved.terminal,.interrupted,label); XCTAssertFalse(saved.unavailable,label)
            // The readable chunk before it is still finished in the same pass.
            XCTAssertEqual(saved.chunks.map(\.stage),[.sealed,.sealed,.registered],label)
            XCTAssertTrue(disk.rootNode?.children[tail.pending] === node,label)
            for chunk in ledger.chunks.prefix(2) {
                XCTAssertEqual(try store.readSource(session:ledger.session,chunk:chunk.id,authorized:{true}),lifecycleWAV(),label)
            }
            XCTAssertEqual(NoteTimeline.place(saved.chunks).end,1000,label)
            disk.openFault = nil; disk.observe = nil
            try store.detach()
            XCTAssertTrue(disk.descriptors.isEmpty,label)
        }
    }

    // Skipping a chunk never waves a lost authority through: the pass still refuses, after an earlier chunk was already renamed too.
    func testNoteRecoveryStillRefusesWhenAuthorityIsLostInsideASkippedChunk() throws {
        let disk = LifecycleMeetingBottom(), ledger = try prepare(disk,[(0,8000,.registered),(0,8000,.registered)])
        let store = recoveryStore(disk)
        _ = try store.bootstrap()
        var allowed = true
        disk.observe = { op,name in if op == "read-open",name == ledger.chunks[1].pending { allowed = false } }
        XCTAssertThrowsError(try store.terminal(reason:.interrupted,unknownMask:3,generation:0,holdEpoch:1,flags:1,authorized:{allowed}))
        disk.observe = nil
        let saved = try MeetingSession.Ledger.decode(disk.metadata)
        XCTAssertNil(saved.terminal); XCTAssertEqual(saved.chunks,ledger.chunks)
        XCTAssertTrue(disk.names.contains(ledger.chunks[0].final)); XCTAssertTrue(disk.names.contains(ledger.chunks[1].pending))
    }

    @MainActor func testNoteRecoveryUnreadableTailStillSavesTheNote() async throws {
        let notes = HubNoteFixture(bottom:nil), id = UUID()
        defer { notes.remove() }
        try notes.library.create(.init(id:id,created:1_000_000_000_000,sources:[.init(label:"Microphone",kind:"microphone")],
                                       status:.recording,route:"onDevice",audioKept:true))
        let disk = try notes.bottom(note:id)
        let pending = try prepare(disk,[(0,8000,.sealed),(0,8000,.sealed),(0,8000,.registered)]).chunks[2].pending
        disk.openFault = { _,name,mode in if name == pending,mode == .read { throw MeetingStorageFault.io } }
        let hub = try MeetingHubRig(notes:notes)
        defer { hub.release() }
        hub.controller.maintainSavedMeeting()
        guard await hubComplete({ await hub.controller.drainActions() }) else { return }
        XCTAssertEqual(try notes.library.load(id).status,.saved)
        XCTAssertEqual(hub.controller.model.state,.stopped)
    }

    func testNoteRecoveryTailThresholdAndKeep() throws {
        let disk = LifecycleMeetingBottom(), ledger = try prepare(disk,[(0,6400,.written),(0,6399,.registered)])
        let store = recoveryStore(disk)
        _ = try store.bootstrap(); try interrupt(store)
        XCTAssertEqual(try store.metadata()?.chunks.map(\.stage),[.sealed,.tooShort])
        try store.setKeep(true,authorized:{true}); try store.detach()
        let kept = recoveryStore(disk,at:ledger.expires)
        XCTAssertFalse(try kept.bootstrap().expired)
        try kept.sweepRawAudio(authorized:{true})
        XCTAssertTrue(try XCTUnwrap(kept.metadata()).kept)
        XCTAssertEqual(try kept.readSource(session:ledger.session,chunk:ledger.chunks[0].id,authorized:{true}),lifecycleWAV(frames:6400))
        XCTAssertEqual(disk.rootNode?.children[ledger.chunks[1].final]?.bytes(0,MeetingSession.sourceBytes),lifecycleWAV(frames:6399))
        try kept.detach()
    }

    func testNoteRecoveryTwoFullTracksFitOneInterruptedPhase() throws {
        let disk = LifecycleMeetingBottom(), ledger = try prepare(disk,[(0,480_000,.registered),(1,480_000,.written)])
        let store = recoveryStore(disk)
        _ = try store.bootstrap(); XCTAssertEqual(disk.payloadReads,0)
        let receipt = try interrupt(store), cost = receipt.cost
        XCTAssertEqual(receipt.phase,.interrupted); XCTAssertEqual(cost.publications,1)
        XCTAssertLessThanOrEqual(cost.validates,32); XCTAssertLessThanOrEqual(cost.enumerations,2)
        XCTAssertLessThanOrEqual(cost.credits,65_536)
        XCTAssertLessThanOrEqual(cost.credits-cost.retirement+512+17,65_536) // Work.charge reserves unwind and failure
        XCTAssertLessThanOrEqual(cost.fixed,2048-17); XCTAssertLessThanOrEqual(cost.progress,1024)
        XCTAssertEqual(try store.metadata()?.chunks.map(\.stage),[.sealed,.sealed])
        for chunk in ledger.chunks {
            let sync = try XCTUnwrap(disk.events.firstIndex { $0 == ("file-sync",chunk.pending) })
            XCTAssertLessThan(sync,try XCTUnwrap(disk.events.firstIndex { $0 == ("read-open",chunk.pending) }))
            XCTAssertEqual(try store.readSource(session:ledger.session,chunk:chunk.id,authorized:{true}),lifecycleWAV(frames:480_000))
        }
        try store.detach()
    }

    @MainActor func testNoteRecoveryCanRestartDuringInterruptionPublication() async throws {
        let disk = LifecycleMeetingBottom(), ledger = try prepare(disk,[(0,8000,.registered)]), chunk = ledger.chunks[0]
        let store = recoveryStore(disk)
        _ = try store.bootstrap()
        var cuts: [(String,Node)] = []
        disk.observe = { op,name in
            func save(_ label: String) { cuts.append((label,Self.snapshot(disk.top))) }
            if op == "read-open",name == chunk.pending { save("audio synced") }
            if name == "manifest.next" {
                switch op {
                case "encode-ledger": save("audio renamed")
                case "created": save("empty"); disk.writeLimit = 256
                case "write" where disk.rootNode?.children["manifest.next"]?.length == 256:
                    save("prefix"); disk.writeLimit = .max
                case "input-hash": save("full")
                case "rename": save("draft synced")
                default: break
                }
            }
            if op == "publication" { save("published") }
        }
        try interrupt(store); disk.observe = nil; try store.detach()
        XCTAssertEqual(cuts.map(\.0),["audio synced","audio renamed","empty","prefix","full","draft synced","published"])
        for (label,image) in cuts {
            let rig = MeetingLifecycleRig()
            try restore(image,to:rig.bottom)
            let before = try MeetingSession.Ledger.decode(rig.bottom.metadata)
            XCTAssertEqual(before.chunks[0].stage,label == "published" ? .sealed : .registered,label)
            XCTAssertTrue(rig.bottom.names.contains(label == "audio synced" ? chunk.pending : chunk.final),label)
            await rig.owner.refresh()
            XCTAssertEqual(rig.owner.state,.stopped,label)
            XCTAssertEqual(rig.owner.metadata?.chunks.map(\.stage),[.sealed],label)
            XCTAssertFalse(rig.bottom.names.contains("manifest.next"),label)
            XCTAssertEqual(try rig.store.readSource(session:ledger.session,chunk:chunk.id,authorized:{true}),lifecycleWAV(),label)
            rig.owner.reserveQuit(); try await rig.owner.committedDetach()
        }
    }

    @MainActor func testNoteRecoveryFinishesLastTwoThenOldestOnReopen() async throws {
        let rig = MeetingLifecycleRig(), disk = rig.bottom
        let ledger = try prepare(disk,[(0,8000,.written),(0,8000,.registered),(0,8000,.written)])
        let first = recoveryStore(disk)
        _ = try first.bootstrap(); try interrupt(first)
        XCTAssertEqual(try first.metadata()?.chunks.map(\.stage),[.written,.sealed,.sealed])
        XCTAssertTrue(disk.names.contains(ledger.chunks[0].pending))
        try first.detach()
        await rig.owner.refresh()
        XCTAssertEqual(rig.owner.metadata?.chunks.map(\.stage),[.sealed,.sealed,.sealed])
        XCTAssertEqual(try rig.store.readSource(session:ledger.session,chunk:ledger.chunks[0].id,authorized:{true}),lifecycleWAV())
        rig.owner.reserveQuit(); try await rig.owner.committedDetach()
    }

    func testNoteRecoverySkipsRemovedAndRemovingChunksBeforeCountingTwo() throws {
        let disk = LifecycleMeetingBottom()
        var ledger = try prepare(disk,[(0,8000,.registered),(0,8000,.written),(0,8000,.written),(0,8000,.written)],stopped:true)
        let root = try XCTUnwrap(disk.rootNode), removing = ledger.chunks[2], removed = ledger.chunks[3]
        ledger.retention?.removing = removing.id; ledger.chunks[3].audioRemoved = true
        root.children.removeValue(forKey:removed.pending)
        let data = try ledger.encoded(tier:MeetingSession.terminalBytes), manifest = try XCTUnwrap(root.children["manifest.json"])
        manifest.body = .metadata(data); manifest.s.st_size = Int64(data.count)
        let store = recoveryStore(disk)
        _ = try store.bootstrap(); try interrupt(store)
        let after = try MeetingSession.Ledger.decode(disk.metadata)
        XCTAssertEqual(after.terminal,ledger.terminal); XCTAssertEqual(after.chunks.map(\.stage),[.sealed,.sealed,.written,.written])
        XCTAssertEqual(after.chunks[2...],ledger.chunks[2...])
        XCTAssertFalse(disk.events.contains { $0.1 == removing.pending || $0.1 == removed.pending })
        XCTAssertTrue(disk.names.contains(removing.pending))
        try store.sweepRawAudio(authorized:{true})
        XCTAssertFalse(disk.names.contains(removing.pending))
        XCTAssertEqual(try store.metadata()?.chunks.map(\.audioRemoved),[false,false,true,true])
        try store.detach()
    }

    func testNoteRecoverySweepsOrResumesDeletingRegisteredFinalName() throws {
        for delete in [false,true] {
            let disk = LifecycleMeetingBottom()
            let ledger = try prepare(disk,[(0,8000,.written),(0,8000,.written),(0,8000,.registered)],stopped:true)
            let root = try XCTUnwrap(disk.rootNode), tail = ledger.chunks[2]
            let node = try XCTUnwrap(root.children.removeValue(forKey:tail.pending))
            node.name = tail.final; node.s.st_ctimespec.tv_sec += 1; root.children[tail.final] = node
            let now = ledger.admitted + MeetingSession.RecordingPolicy.failedAudioRetention
            let store = recoveryStore(disk,at:now)
            _ = try store.bootstrap()
            if delete {
                let intent = try store.deleteIntent(id:UUID(),terminalGeneration:1,holdEpoch:1,authorized:{true})
                XCTAssertEqual(try store.deleteSlice(intent,authorized:{true}).deletionRemaining,1)
                try store.detach()
                XCTAssertTrue(disk.names.contains(tail.final))
                let next = recoveryStore(disk,at:now)
                XCTAssertEqual(try next.bootstrap().state,.deleting)
                let resumed = try next.resumeDeletion(authorized:{true})
                XCTAssertEqual(resumed.deletionRemaining,1)
                let slice = try next.deleteSlice(resumed,authorized:{true})
                let dead = try next.deleteAuthority(slice,authorized:{true})
                _ = try next.deleteClose(dead,authorized:{true})
                XCTAssertTrue(disk.names.isEmpty)
            } else {
                try store.sweepRawAudio(authorized:{true})
                XCTAssertEqual(try store.metadata()?.chunks.map(\.audioRemoved),[true,true,true])
                XCTAssertEqual(disk.names,["lock","owner.json","manifest.json"])
                try store.detach()
            }
            XCTAssertEqual(node.s.st_nlink,0); XCTAssertEqual(disk.payloadReads,0)
            XCTAssertTrue(disk.descriptors.isEmpty)
        }
    }

    @MainActor func testNoteRecoveryBeforeChunkAllocation() async throws {
        try await checkRecovery([.segmentEmpty,.segmentPartial,.segmentDraft,.beforeAllocation])
    }
    @MainActor func testNoteRecoveryAfterAllocationBeforeRegistration() async throws {
        try await checkRecovery([.created,.emptySynced,.registrationEmpty,.registrationPartial,.registrationDraft])
    }
    @MainActor func testNoteRecoveryWithEmptyOrPartialAudio() async throws {
        try await checkRecovery([.registered,.partialAudio])
    }
    @MainActor func testNoteRecoveryWithCompletePendingAudio() async throws {
        try await checkRecovery([.fullAudio,.audioSynced,.writeEmpty,.writePartial,.writeDraft,.written])
    }
    @MainActor func testNoteRecoveryAfterRenameBeforeSeal() async throws {
        try await checkRecovery([.renamed,.sealEmpty,.sealPartial,.sealDraft])
    }
    @MainActor func testNoteRecoveryAfterSealBeforeStop() async throws {
        try await checkRecovery([.sealed])
    }
    @MainActor func testNoteRecoveryAfterNormalStop() async throws {
        try await checkRecovery([.normalStop])
    }
}

@MainActor private func lifecycleSourceBytes(_ bottom: LifecycleMeetingBottom) -> [String:Data] {
    var result: [String:Data] = [:]
    for (name,node) in bottom.rootNode?.children ?? [:] where name.hasSuffix(".source.wav") { result[name] = node.bytes(0,node.length) }
    return result
}
