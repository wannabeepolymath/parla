import ActivityKit
import AVFoundation
import Foundation
import UIKit
import ParlaCore

/// `capture.json`: what the recorder has sealed to disk, rewritten atomically after every change.
/// `startMs` comes from a continuous clock since the part began, so gaps are measured, not guessed.
struct NoteCapture: Codable, Equatable {
    enum State: String, Codable { case recording, stopped, interrupted }
    struct Chunk: Codable, Equatable {
        var index: Int
        var startMs: Int64
        var frames: Int              // 16 kHz mono PCM16, at most `NoteRecorder.chunkFrames`
        var transcribed = false
        var heard: Heard?            // set with `transcribed` by NoteProcessor
        var name: String { String(format: "%05d.wav", index) }
        var endMs: Int64 { startMs + Int64(frames / 16) }
    }
    /// One chunk's recognition. Cues (Whisper) are 10 ms units from the chunk's first sample; text alone (Apple Speech)
    /// becomes one line. No text and no cues is silence; `lost` is a failure the transcript shows as a gap.
    struct Heard: Codable, Equatable {
        struct Cue: Codable, Equatable { var start: Int64; var end: Int64; var text: String }
        var text: String?
        var cues: [Cue]?
        var lost = false
    }
    struct Gap: Codable, Equatable {
        var startMs: Int64
        var endMs: Int64?            // nil: audio is missing and its length is unknown
    }
    var state = State.recording
    var chunks: [Chunk] = []
    var gaps: [Gap] = []
    var endMs: Int64 { chunks.last?.endMs ?? 0 }
    static func load(_ folder: URL) throws -> NoteCapture {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: folder.appendingPathComponent("capture.json")))
    }
    func save(_ folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("capture.json"),
                                             options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Long note recording: 30-second WAV chunks plus `capture.json` in the note's folder, so a killed app loses at most
/// the chunk in memory. The note holds the shared session (kind `note`): dictation and the keyboard are refused and the
/// lock-screen Stop and Cancel find it.
@MainActor final class NoteRecorder: ObservableObject {
    /// Delivers 16 kHz mono samples on the main actor between `start` and `stop`.
    struct Source {
        var start: @MainActor (@escaping @MainActor ([Float]) -> Void) throws -> Void
        var stop: @MainActor () -> Void
    }
    static let chunkFrames = 480_000
    static let maximumMs: Int64 = 4 * 3_600_000
    // ponytail: PCM WAV is about 115 MB an hour; move to AAC if storage complaints arrive.
    static let freeSpaceFloor: Int64 = 200 * 1_048_576
    // ponytail: the sample clock and the system clock drift apart by a few ms an hour; a reinstall re-anchors to the clock.
    static let gapThresholdMs: Int64 = 250
    static let dictationRefused = SessionStore.noteRecording
    static let lowSpace = "There isn't enough free space to record. Free at least 200 MB and try again."
    static let lowSpaceStopped = "Storage is almost full, so recording stopped. Saved."
    static let saveFailed = "Recording stopped because it couldn't be saved. Everything before that was kept."
    static let inputLost = "Recording stopped because the microphone was lost. Saved."
    static let pausedByCall = "Paused by a call"
    static let closedEarly = "Recording stopped when the app was closed."

    @Published private(set) var current: UUID?
    @Published private(set) var paused = false
    @Published private(set) var notice: String?
    @Published private(set) var started: Date?
    /// RMS of the latest buffer; the recording screen samples it, so it is not published.
    private(set) var level: Float = 0
    var recording: Bool { current != nil }
    var bufferedFrames: Int { buffer.count }
    var onSealed: (UUID) -> Void = { _ in }
    var onStopped: (UUID) -> Void = { _ in }

    private let root: URL
    private let library: NoteLibrary
    private let sessions: () throws -> SessionStore
    private let source: Source
    private let clock: () -> Int64
    private let freeSpace: () -> Int64
    private let live: Bool
    private var buffer: [Float] = []
    private var origin: Int64 = 0       // clock at the start of this part
    private var chunkStart: Int64 = 0   // ms since `origin` of buffer[0]
    private var part = 1
    private var route = "off"
    private var session: DictationSession?
    private var observers: [NSObjectProtocol] = []
    private var activity: Activity<RecordingActivity>?

    init(root: URL, sessions: @escaping () throws -> SessionStore = { try SessionStore() }, source: Source,
         clock: @escaping () -> Int64 = { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000) },
         freeSpace: @escaping () -> Int64 = NoteRecorder.volumeFreeSpace, live: Bool = false) {
        self.root = root; library = NoteLibrary(root: root, legacyRecordingRoot: nil)
        self.sessions = sessions; self.source = source; self.clock = clock; self.freeSpace = freeSpace; self.live = live
    }
    nonisolated static func folder(_ root: URL, _ id: UUID) -> URL { root.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) }
    nonisolated static func volumeFreeSpace() -> Int64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
    }

    /// Microphone checks, free space, the note folder, the shared session, then the tap. Returns the new note's id.
    @discardableResult func start(route: String, continuing: UUID? = nil) async throws -> UUID {
        guard current == nil else { throw ParlaError.message("A note is already recording.") }
        if live {
            guard await AVAudioApplication.requestRecordPermission() else { throw ParlaError.message("Microphone access is denied. Enable it in iPhone Settings → Parla.") }
            guard UIApplication.shared.applicationState == .active else { throw ParlaError.unavailable }
            guard !AudioInput.callActive else { throw AudioCapture.duringCall }
        }
        guard current == nil else { throw ParlaError.message("A note is already recording.") }
        guard freeSpace() >= Self.freeSpaceFloor else { throw ParlaError.message(Self.lowSpace) }
        let store = try sessions()
        let request = try store.request(destination: .app, kind: .note)
        var id: UUID?
        do {
            guard let owned = try store.updateSnapshot(id: request.id, generation: request.generation, { $0.phase = .recording }) else { throw CancellationError() }
            session = owned; self.route = route; part = 1
            id = try open(continuing: continuing)
            try source.start { [weak self] in self?.append($0) }
        } catch {
            if let id { try? library.remove(id) }
            current = nil; endSession()
            if live { Self.deactivate() }
            throw live ? AudioCapture.startFailure(error, callActive: AudioInput.callActive) : error
        }
        if live { observe() }
        started = Date(); notice = nil
        showActivity(RecordingActivity.ContentState.noteRecording)
        return id!
    }

    func append(_ samples: [Float]) {
        guard current != nil, !paused else { return }
        level = AudioRecorder.rms(samples)
        var rest = samples[...]
        while !rest.isEmpty, current != nil {
            let take = min(rest.count, Self.chunkFrames - buffer.count)
            buffer.append(contentsOf: rest.prefix(take)); rest = rest.dropFirst(take)
            if buffer.count == Self.chunkFrames { sealOrStop() }
        }
        if current != nil, clock() - origin >= Self.maximumMs { rollOver() }
    }

    /// A call or Siri: keep what was heard, then record where the gap starts.
    func interruptionBegan() {
        guard let id = current, !paused else { return }
        source.stop()
        do {
            try seal()
            var capture = try NoteCapture.load(Self.folder(root, id))
            capture.gaps.append(.init(startMs: chunkStart, endMs: nil))
            try capture.save(Self.folder(root, id))
        } catch { return end(notice: Self.saveFailed, seal: false) }
        paused = true; notice = Self.pausedByCall
        showActivity(RecordingActivity.ContentState.notePaused)
    }
    /// Without iOS's permission to resume, the note stays paused with its gap open; Stop still saves it.
    func interruptionEnded(shouldResume: Bool) {
        guard let id = current, paused, shouldResume else { return }
        do { try source.start { [weak self] in self?.append($0) } } catch { return }
        let at = clock() - origin
        do {
            var capture = try NoteCapture.load(Self.folder(root, id))
            if let last = capture.gaps.indices.last, capture.gaps[last].endMs == nil { capture.gaps[last].endMs = max(at, capture.gaps[last].startMs) }
            try capture.save(Self.folder(root, id))
        } catch { return end(notice: Self.saveFailed, seal: false) }
        chunkStart = at; paused = false; notice = nil
        showActivity(RecordingActivity.ContentState.noteRecording)
    }
    /// Route change or media reset: reinstall the tap on the new input. A gap is recorded only if samples were lost.
    func inputChanged() {
        guard let id = current, !paused else { return }
        source.stop()
        let heard = chunkStart + Int64(buffer.count / 16)
        do { try source.start { [weak self] in self?.append($0) } } catch { return end(notice: Self.inputLost) }
        let at = clock() - origin
        guard at - heard > Self.gapThresholdMs else { return }
        do {
            try seal()
            var capture = try NoteCapture.load(Self.folder(root, id))
            capture.gaps.append(.init(startMs: heard, endMs: at))
            try capture.save(Self.folder(root, id))
        } catch { return end(notice: Self.saveFailed, seal: false) }
        chunkStart = at
    }

    func stop(notice: String? = nil) { end(notice: notice) }

    /// Stop and Cancel from the lock screen or a shortcut arrive through the shared session; so does the time limit.
    func poll() {
        guard current != nil, let own = session else { return }
        let shared: DictationSession?
        do { shared = try sessions().read() } catch { return } // unreadable storage never ends a recording
        if shared?.id != own.id || shared?.generation != own.generation || shared?.phase != .recording || shared?.command != SessionCommand.none {
            return stop()
        }
        if clock() - origin >= Self.maximumMs { paused ? stop() : rollOver() }
    }

    /// Launch recovery. A note whose capture still says `recording` was cut off: its sealed chunks stay, the unsealed
    /// tail is lost and an open gap says so. A note session left by the dead process is released for the keyboard.
    @discardableResult func recover() -> [UUID] {
        guard current == nil else { return [] }
        if let store = try? sessions(), let stale = try? store.read(), stale.kind == .note, stale.active {
            _ = try? store.update(id: stale.id, generation: stale.generation) { $0.phase = .completed; $0.command = .none; $0.expires = Date().addingTimeInterval(120) }
        }
        let folders = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("notes"), includingPropertiesForKeys: nil)) ?? []
        var recovered: [UUID] = []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent), var capture = try? NoteCapture.load(folder), capture.state == .recording else { continue }
            capture.state = .interrupted
            if capture.gaps.last.map({ $0.endMs != nil }) ?? true { capture.gaps.append(.init(startMs: capture.endMs, endMs: nil)) }
            guard (try? capture.save(folder)) != nil else { continue }
            _ = try? library.update(id) { $0.status = .transcribing; $0.durationMs = capture.endMs }
            recovered.append(id)
        }
        return recovered
    }

    // MARK: Parts and chunks

    private func open(continuing: UUID?) throws -> UUID {
        let id = UUID()
        try library.create(NoteRecord(id: id, created: Int64(Date().timeIntervalSince1970 * 1_000_000_000),
                                      sources: [.init(label: "Microphone", kind: "microphone")], status: .recording, route: route,
                                      audioKept: true, continues: continuing))
        let folder = Self.folder(root, id)
        do {
            let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            try FileManager.default.setAttributes(protection, ofItemAtPath: folder.path)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("audio", isDirectory: true), withIntermediateDirectories: false, attributes: protection)
            var location = folder; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try location.setResourceValues(values)
            try NoteCapture().save(folder)
        } catch { try? library.remove(id); throw error }
        current = id; origin = clock(); chunkStart = 0; buffer.removeAll(keepingCapacity: true)
        return id
    }
    /// Writes the WAV, then lists it in `capture.json`. A chunk the manifest could not list is removed.
    private func seal() throws {
        guard let id = current, !buffer.isEmpty else { return }
        let folder = Self.folder(root, id)
        var capture = try NoteCapture.load(folder)
        let chunk = NoteCapture.Chunk(index: capture.chunks.count + 1, startMs: chunkStart, frames: buffer.count)
        let url = folder.appendingPathComponent("audio/\(chunk.name)")
        do {
            try RecordingStore.writeWAV(buffer, to: url)
            capture.chunks.append(chunk)
            try capture.save(folder)
        } catch { try? FileManager.default.removeItem(at: url); throw error }
        chunkStart = chunk.endMs; buffer.removeAll(keepingCapacity: true)
        onSealed(id)
    }
    private func sealOrStop() {
        do { try seal() } catch { return end(notice: Self.saveFailed, seal: false) }
        if freeSpace() < Self.freeSpaceFloor { end(notice: Self.lowSpaceStopped) }
    }
    /// Marks a part stopped and hands it to processing. The microphone and the session are untouched.
    private func close(_ id: UUID) {
        let elapsed = clock() - origin, folder = Self.folder(root, id)
        if var capture = try? NoteCapture.load(folder) {
            if paused, let last = capture.gaps.indices.last, capture.gaps[last].endMs == nil { capture.gaps[last].endMs = max(elapsed, capture.gaps[last].startMs) }
            capture.state = .stopped
            try? capture.save(folder)
        }
        _ = try? library.update(id) { $0.status = .transcribing; $0.durationMs = elapsed }
        onStopped(id)
    }
    /// S4: at four hours this part is saved and recording goes on, without a gap, in a linked next part.
    private func rollOver() {
        guard let id = current else { return }
        do { try seal() } catch { return end(notice: Self.saveFailed, seal: false) }
        close(id)
        do { _ = try open(continuing: id) } catch { source.stop(); return teardown(notice: "Four hours reached, so recording stopped. Saved.") }
        part += 1
        notice = "Four hours reached. Saved, and recording goes on as part \(part)."
    }
    private func end(notice: String?, seal sealing: Bool = true) {
        guard let id = current else { return }
        source.stop()
        var notice = notice
        if sealing { do { try seal() } catch { notice = Self.saveFailed } }
        close(id)
        teardown(notice: notice)
    }
    private func teardown(notice: String?) {
        current = nil; paused = false; started = nil; level = 0; buffer = []
        self.notice = notice
        endSession()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll()
        if let activity { Task { await activity.end(nil, dismissalPolicy: .immediate) } }
        activity = nil
        if live { Self.deactivate() }
    }
    /// The lock-screen Stop. Optional: without Live Activities the note still records, and stops in the app.
    private func showActivity(_ phase: String) {
        guard live, let started else { return }
        let content = ActivityContent(state: RecordingActivity.ContentState(phase: phase, started: started, words: 0), staleDate: nil)
        if let activity { Task { await activity.update(content) }; return }
        guard let session, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(attributes: RecordingActivity(sessionID: session.id, generation: session.generation), content: content, pushType: nil)
    }
    private func endSession() {
        if let own = session, let store = try? sessions() {
            _ = try? store.update(id: own.id, generation: own.generation) { $0.phase = .completed; $0.command = .none; $0.expires = Date().addingTimeInterval(120) }
        }
        session = nil
    }

    // MARK: Microphone

    private static func deactivate() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { began ? self?.interruptionBegan() : self?.interruptionEnded(shouldResume: options.contains(.shouldResume)) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard [AVAudioSession.RouteChangeReason.newDeviceAvailable, .oldDeviceUnavailable].map(\.rawValue).contains(reason) else { return }
            MainActor.assumeIsolated { self?.inputChanged() }
        })
        for name in [AVAudioSession.mediaServicesWereResetNotification, .AVAudioEngineConfigurationChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.inputChanged() } })
        }
    }
}

extension NoteRecorder.Source {
    /// The shared session and tap (`AudioInput`), converted to 16 kHz mono on the audio thread and delivered in order on main.
    static func microphone(_ microphoneID: @escaping @MainActor () -> String?) -> Self {
        final class Tap: @unchecked Sendable {
            let resampler = Resampler()
            let deliver: @MainActor ([Float]) -> Void
            init(_ deliver: @escaping @MainActor ([Float]) -> Void) { self.deliver = deliver }
            // ponytail: a buffer the converter refuses is dropped; dictation cancels instead, a note keeps going.
            func receive(_ buffer: AVAudioPCMBuffer) {
                guard let samples = resampler.convert(buffer), !samples.isEmpty else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver(samples) } }
            }
        }
        var engine: AVAudioEngine?
        return Self(start: { deliver in
            try AudioInput.activate(microphoneID: microphoneID())
            let tap = Tap(deliver)
            engine = try AudioInput.tap { tap.receive($0) }
        }, stop: {
            engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
        })
    }
}
