import ActivityKit
import AVFoundation
import Foundation
import UIKit
import ParlaCore

/// `capture.json`: what the recorder has sealed to disk, rewritten atomically and synced after every change.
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
        var pausedMs: Int64?         // set only on a person's pause: a zero-length marker, nothing is missing
    }
    var state = State.recording
    var chunks: [Chunk] = []
    var gaps: [Gap] = []
    /// The end of what is accounted for: the last chunk or the last gap, whichever is later.
    var endMs: Int64 { max(chunks.last?.endMs ?? 0, gaps.map { $0.endMs ?? $0.startMs }.max() ?? 0) }
    static func load(_ folder: URL) throws -> NoteCapture {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: folder.appendingPathComponent("capture.json")))
    }
    func save(_ folder: URL) throws { try NoteFiles.write(JSONEncoder().encode(self), to: folder.appendingPathComponent("capture.json")) }
}

/// Crash-safe files for a note: a process crash leaves the old file or the new one, never a torn one.
// ponytail: fsync is process-crash durability, not power-loss (the disk cache may still hold it); F_FULLFSYNC on the
// file and folder is the upgrade path, skipped because a full flush every 30 s costs battery on a phone that rarely loses power.
enum NoteFiles {
    /// Writes beside `url`, syncs, renames into place, then syncs the folder so the new entry is on disk too.
    static func write(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent(), temp = folder.appendingPathComponent(".\(url.lastPathComponent).tmp")
        try data.write(to: temp, options: .completeFileProtectionUntilFirstUserAuthentication)
        do {
            let handle = try FileHandle(forWritingTo: temp)
            defer { try? handle.close() }
            try handle.synchronize()
            guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch { try? FileManager.default.removeItem(at: temp); throw error }
        try sync(folder)
    }
    static func sync(_ folder: URL) throws {
        let fd = Darwin.open(folder.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    /// 16 kHz mono PCM16 with the canonical 44-byte header, so recovery can check a chunk by its header and size alone.
    static func wav(_ samples: [Float]) -> Data {
        var data = header(frames: samples.count)
        let pcm = samples.map { Int16((($0.isFinite ? max(-1, min(1, $0)) : 0) * 32_767).rounded()).littleEndian }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
    static func header(frames: Int) -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + frames * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(16_000)); put(UInt32(32_000)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(frames * 2))
        return data
    }
    /// The frames of a chunk exactly as `wav` wrote it, else nil (missing, torn, or not ours).
    static func sealedFrames(_ url: URL) -> Int? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > 44, size <= 44 + NoteRecorder.chunkFrames * 2, size % 2 == 0,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let frames = (size - 44) / 2
        return (try? handle.read(upToCount: 44)) == header(frames: frames) ? frames : nil
    }
}

/// Long note recording: 30-second WAV chunks plus `capture.json` in the note's folder, so a killed app loses at most
/// the chunk in memory. The note holds the shared session (kind `note`): dictation and the keyboard are refused and the
/// lock-screen Stop and Cancel find it.
@MainActor final class NoteRecorder: ObservableObject {
    /// What a source hands over on main: 16 kHz mono samples, or the length of audio that never arrived — buffers the
    /// converter refused (`unreadable`), or audio dropped because main fell behind (`overflow`). Lengths are 16 kHz frames.
    enum Input: Equatable { case audio([Float]), unreadable(frames: Int), overflow(frames: Int) }
    /// Delivers input on the main actor between `start` and `stop`. `stop` delivers whatever it still holds before it returns.
    struct Source {
        var start: @MainActor (@escaping @MainActor (Input) -> Void) throws -> Void
        var stop: @MainActor () -> Void
    }
    nonisolated static let chunkFrames = 480_000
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
    static let pauseExpired = "Paused for four hours, so the note ended. Saved."
    static let resumeFailed = "Couldn't resume. Try again."
    nonisolated static let closedEarly = "Recording stopped when the app was closed."
    static let unreadable = "Recording stopped: the microphone audio couldn't be read."
    /// More unreadable audio than this in a row (about a second) stops the note; less is a gap.
    static let unreadableLimit = 16_000

    @Published private(set) var current: UUID?
    @Published private(set) var paused = false
    /// Set only while the person has paused; a call leaves it nil. The visible timer stops here.
    @Published private(set) var pausedAt: Date?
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
    private var pausedFrom: Int64 = 0   // clock when the person paused
    private var part = 1
    private var generation = 0          // bumped when the source stops; input from an earlier start is dropped
    private var unread = 0              // consecutive unreadable frames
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
            session = owned; self.route = route; part = 1; unread = 0 // a route restart keeps the count; only readable audio clears it
            id = try open(continuing: continuing)
            try listen()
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
        unread = 0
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
        guard current != nil, !paused else { return }
        silence()
        guard current != nil else { return } // the drained tail can end the note
        do { try seal(gap: .init(startMs: heardMs, endMs: nil)) } catch { return end(notice: Self.saveFailed, seal: false) }
        paused = true; notice = Self.pausedByCall
        showActivity(RecordingActivity.ContentState.notePaused)
    }
    /// Without iOS's permission to resume, the note stays paused with its gap open; Stop still saves it.
    func interruptionEnded(shouldResume: Bool) {
        guard paused, pausedAt == nil, shouldResume else { return }
        do { try listen() } catch { return }
        goOn()
    }
    /// Route change or media reset: reinstall the tap on the new input. A gap is recorded only if samples were lost.
    func inputChanged() {
        guard current != nil, !paused else { return }
        silence() // what the old tap queued is counted against the current chunk
        guard current != nil else { return }
        let heard = heardMs
        do { try listen() } catch { return end(notice: Self.inputLost) }
        let at = clock() - origin
        guard at - heard > Self.gapThresholdMs else { return }
        do { try seal(gap: .init(startMs: heard, endMs: at)) } catch { return end(notice: Self.saveFailed, seal: false) }
        chunkStart = at
    }

    /// The person's pause: the microphone goes off and stays off until `resume`, for at most four hours.
    func pause() {
        guard current != nil, !paused else { return }
        silence()
        guard let id = current else { return } // the drained tail can end the note
        do { try seal() } catch { return end(notice: Self.saveFailed, seal: false) }
        let at = Date()
        pausedFrom = clock(); pausedAt = at; paused = true; notice = nil; level = 0
        expireSession(at: Self.pauseDeadline(at))
        if live { try? AVAudioSession.sharedInstance().setActive(false) } // without notifying, so other audio does not start aloud
        showActivity(RecordingActivity.ContentState.noteUserPaused)
        onSealed(id) // also with nothing left to seal: the processor releases the speech model during a pause
    }
    /// After the person's pause, or a call iOS did not resume from. The session's expiry is lifted first, so a recording
    /// note never holds one that can run out; a refused microphone leaves the note paused with its deadline.
    func resume() {
        poll() // a pause that ran out, or a Stop already sent, ends the note before the microphone can start
        guard current != nil, paused else { return }
        guard pausedAt == nil || expireSession(at: .distantFuture) else { notice = Self.resumeFailed; return }
        do {
            if live, AudioInput.callActive { throw AudioCapture.duringCall }
            try listen()
        } catch {
            if let pausedAt {
                expireSession(at: Self.pauseDeadline(pausedAt))
                if live { try? AVAudioSession.sharedInstance().setActive(false) }
            }
            notice = AudioCapture.startFailure(error, callActive: live && AudioInput.callActive).localizedDescription
            return
        }
        goOn()
    }
    func stop(notice: String? = nil) { end(notice: notice) }

    /// Stop and Cancel from the lock screen or a shortcut arrive through the shared session; so does the time limit.
    func poll() {
        guard let own = session else { return }
        guard current != nil else { return endSession() }
        // An expired pause also lost its session, so it is told apart first. It needs no storage.
        if let pausedAt, clock() - pausedFrom >= Self.maximumMs || Date() >= Self.pauseDeadline(pausedAt) { return stop(notice: Self.pauseExpired) }
        let shared: DictationSession?
        do { shared = try sessions().read() } catch { return } // unreadable storage never ends a recording
        if shared?.id != own.id || shared?.generation != own.generation || shared?.phase != .recording || shared?.command != SessionCommand.none {
            return stop()
        }
        // The deadline could not be written when the person paused, or when a Resume failed: write it now.
        if let pausedAt, let expires = shared?.expires, expires > Self.pauseDeadline(pausedAt).addingTimeInterval(1) { expireSession(at: Self.pauseDeadline(pausedAt)) }
        if pausedAt == nil, clock() - origin >= Self.maximumMs { paused ? stop() : rollOver() }
    }

    /// Launch recovery. A crash can land between any two writes, so each file is repaired on its own and a second run
    /// finishes what the first could not. A capture still `recording` was cut off: listed chunks whose WAV is missing or
    /// not the listed length become gaps, the unsealed tail is lost and an open gap says so. A note still `recording`
    /// beside a finished capture goes to processing. A note session left by the dead process is released for the keyboard.
    @discardableResult func recover() -> [UUID] {
        guard current == nil else { return [] }
        if let store = try? sessions(), let stale = try? store.read(), stale.kind == .note, stale.active {
            _ = try? store.update(id: stale.id, generation: stale.generation) { $0.phase = .completed; $0.command = .none; $0.expires = Date().addingTimeInterval(120) }
        }
        var recovered: [UUID] = []
        for record in (try? library.list().notes) ?? [] {
            let folder = Self.folder(root, record.id)
            // Killed between note.json and capture.json: nothing was recorded.
            guard var capture = (try? NoteCapture.load(folder)) ?? (record.status == .recording ? NoteCapture() : nil) else { continue }
            var repaired = false
            if capture.state == .recording {
                var kept: [NoteCapture.Chunk] = []
                for chunk in capture.chunks {
                    // Only the canonical header: lane 10 never shipped, so no older chunk format exists to migrate.
                    if NoteFiles.sealedFrames(folder.appendingPathComponent("audio/\(chunk.name)")) == chunk.frames { kept.append(chunk) }
                    else { capture.gaps.append(.init(startMs: chunk.startMs, endMs: chunk.endMs)) }
                }
                capture.chunks = kept; capture.gaps.sort { $0.startMs < $1.startMs }
                if capture.gaps.last.map({ $0.endMs != nil }) ?? true { capture.gaps.append(.init(startMs: capture.endMs, endMs: nil)) }
                capture.state = .interrupted
                guard (try? capture.save(folder)) != nil else { continue }
                repaired = true
            }
            if record.status == .recording {
                guard (try? library.update(record.id, { $0.status = .transcribing; $0.durationMs = max($0.durationMs, capture.endMs) })) != nil else { continue }
                repaired = true
            }
            if repaired { recovered.append(record.id) }
        }
        return recovered
    }

    // MARK: Parts and chunks

    private func open(continuing: UUID?) throws -> UUID {
        let id = UUID()
        let record = NoteRecord(id: id, created: Int64(Date().timeIntervalSince1970 * 1_000_000_000),
                                sources: [.init(label: "Microphone", kind: "microphone")], status: .recording, route: route,
                                audioKept: true, continues: continuing)
        try library.create(record)
        let folder = Self.folder(root, id)
        do {
            let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            try FileManager.default.setAttributes(protection, ofItemAtPath: folder.path)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("audio", isDirectory: true), withIntermediateDirectories: false, attributes: protection)
            var location = folder; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try location.setResourceValues(values)
            // NoteLibrary.create (shared with the Mac) writes note.json without syncing; write it again durably here.
            try NoteFiles.write(JSONEncoder().encode(record), to: folder.appendingPathComponent("note.json"))
            // notes/ in the root, the note folder and its audio/ entry are on disk before capture.json can list a chunk.
            try NoteFiles.sync(root.appendingPathComponent("notes", isDirectory: true))
            try NoteFiles.sync(root)
            try NoteCapture().save(folder)
        } catch { try? library.remove(id); throw error }
        current = id; origin = clock(); chunkStart = 0; buffer.removeAll(keepingCapacity: true)
        return id
    }
    /// Where the buffered audio ends, in ms since the part began.
    private var heardMs: Int64 { chunkStart + Int64(buffer.count / 16) }
    /// Lists the buffered chunk, with its start and any new gap, in `capture.json`, then writes its WAV. A crash between
    /// the two leaves an entry whose WAV is missing or short, which recovery turns into a gap; every WAV on disk has its
    /// true place. A gap that starts where the last one ended extends it, unless that one marks a pause.
    private func seal(gap: NoteCapture.Gap? = nil) throws {
        guard let id = current, !buffer.isEmpty || gap != nil else { return }
        let folder = Self.folder(root, id)
        var capture = try NoteCapture.load(folder)
        let chunk = buffer.isEmpty ? nil : NoteCapture.Chunk(index: (capture.chunks.last?.index ?? 0) + 1, startMs: chunkStart, frames: buffer.count)
        if let chunk { capture.chunks.append(chunk) }
        if let gap {
            if let last = capture.gaps.indices.last, capture.gaps[last].endMs == gap.startMs, capture.gaps[last].pausedMs == nil { capture.gaps[last].endMs = gap.endMs } else { capture.gaps.append(gap) }
        }
        try capture.save(folder)
        guard let chunk else { return }
        do { try NoteFiles.write(NoteFiles.wav(buffer), to: folder.appendingPathComponent("audio/\(chunk.name)")) } catch {
            capture.chunks.removeLast(); try? capture.save(folder) // unlisted again; if this fails too, recovery or the processor sees no WAV
            throw error
        }
        chunkStart = chunk.endMs; buffer.removeAll(keepingCapacity: true)
        onSealed(id)
    }
    /// Starts the source for a new generation; input from any earlier start is dropped.
    private func listen() throws {
        generation += 1
        let mine = generation
        try source.start { [weak self] input in
            guard let self, self.generation == mine else { return }
            self.receive(input)
        }
    }
    /// The microphone is on again. A call's gap is closed at the clock; a person's pause is marked where the audio ended,
    /// and the clock moves on so the pause takes no time in the note.
    private func goOn() {
        guard let id = current else { return }
        let now = clock(), folder = Self.folder(root, id)
        do {
            var capture = try NoteCapture.load(folder)
            if pausedAt != nil { capture.gaps.append(.init(startMs: chunkStart, endMs: chunkStart, pausedMs: now - pausedFrom)) }
            else if let last = capture.gaps.indices.last, capture.gaps[last].endMs == nil { capture.gaps[last].endMs = max(now - origin, capture.gaps[last].startMs) }
            try capture.save(folder)
        } catch { return end(notice: Self.saveFailed, seal: false) }
        if let at = pausedAt { origin = now - chunkStart; started = started?.addingTimeInterval(Date().timeIntervalSince(at)) } else { chunkStart = max(now - origin, chunkStart) }
        pausedAt = nil; paused = false; notice = nil
        showActivity(RecordingActivity.ContentState.noteRecording)
    }
    /// Stops the source. Its queued input arrives during `stop`, still current, so it counts against this chunk.
    private func silence() {
        source.stop()
        generation += 1
    }
    private func receive(_ input: Input) {
        switch input {
        case .audio(let samples): append(samples)
        case .unreadable(let frames): lose(frames, unreadable: true)
        case .overflow(let frames): lose(frames, unreadable: false)
        }
    }
    /// Audio that never reached the buffer: what was heard is sealed and the lost span becomes a gap, so the timeline
    /// stays true and nothing is filled with silence. Unreadable audio for more than about a second stops the note.
    private func lose(_ frames: Int, unreadable: Bool) {
        guard current != nil, !paused, frames > 0 else { return }
        let at = heardMs, ms = Int64((frames + 15) / 16)
        do { try seal(gap: .init(startMs: at, endMs: at + ms)) } catch { return end(notice: Self.saveFailed, seal: false) }
        chunkStart = at + ms
        unread = unreadable ? unread + frames : 0
        if unread > Self.unreadableLimit { end(notice: Self.unreadable) }
    }
    private func sealOrStop() {
        do { try seal() } catch { return end(notice: Self.saveFailed, seal: false) }
        if freeSpace() < Self.freeSpaceFloor { end(notice: Self.lowSpaceStopped) }
    }
    /// Marks a part stopped and hands it to processing. The microphone and the session are untouched.
    private func close(_ id: UUID) {
        let elapsed = pausedAt == nil ? clock() - origin : chunkStart, folder = Self.folder(root, id)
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
        do { _ = try open(continuing: id) } catch { current = nil; silence(); return teardown(notice: "Four hours reached, so recording stopped. Saved.") }
        part += 1
        notice = "Four hours reached. Saved, and recording goes on as part \(part)."
    }
    private func end(notice: String?, seal sealing: Bool = true) {
        guard current != nil else { return }
        silence() // the queued tail lands in the buffer before the final seal
        // That tail may already have ended the note (a failed seal, low space, unreadable audio): nothing left to do.
        // If it crossed four hours, the part it rolled into is the one to end.
        guard let id = current else { return }
        var notice = notice
        if sealing { do { try seal() } catch { notice = Self.saveFailed } }
        close(id)
        teardown(notice: notice)
    }
    private func teardown(notice: String?) {
        current = nil; paused = false; pausedAt = nil; started = nil; level = 0; buffer = []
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
        let content = ActivityContent(state: RecordingActivity.ContentState(phase: phase, started: started, words: 0, pausedAt: pausedAt), staleDate: nil)
        if let activity { Task { await activity.update(content) }; return }
        guard let session, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(attributes: RecordingActivity(sessionID: session.id, generation: session.generation), content: content, pushType: nil)
    }
    private static func pauseDeadline(_ at: Date) -> Date { at.addingTimeInterval(Double(maximumMs) / 1000) }
    /// False when the shared session is unreadable or no longer this note's.
    @discardableResult private func expireSession(at date: Date) -> Bool {
        guard let own = session, let store = try? sessions() else { return false }
        return (try? store.update(id: own.id, generation: own.generation) { $0.expires = date }) ?? false
    }
    /// Frees dictation and the next note. While storage fails the session stays known, and every poll tries again.
    private func endSession() {
        guard let own = session else { return }
        do {
            try sessions().update(id: own.id, generation: own.generation) { $0.phase = .completed; $0.command = .none; $0.expires = Date().addingTimeInterval(120) }
            session = nil
        } catch {}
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
    /// The shared session and tap (`AudioInput`), converted to 16 kHz mono on the audio thread into a bounded queue
    /// that main drains in order. `stop` removes the tap, then delivers the queue and the resampler's tail.
    static func microphone(_ microphoneID: @escaping @MainActor () -> String?) -> Self {
        final class Tap: @unchecked Sendable {
            typealias Input = NoteRecorder.Input
            /// Five seconds waiting for main; past that main has fallen behind and the rest becomes a gap, not memory.
            static let queueLimit = 80_000
            private let lock = NSLock(), resampler = Resampler()
            private let deliver: @MainActor (Input) -> Void
            private var queue: [Input] = [], queued = 0, closed = false
            init(_ deliver: @escaping @MainActor (Input) -> Void) { self.deliver = deliver }
            /// Audio thread. A buffer the converter refuses is reported, never replaced with silence.
            func receive(_ buffer: AVAudioPCMBuffer) {
                let wake: Bool = lock.withLock {
                    guard !closed else { return false }
                    let input: Input
                    if let samples = resampler.convert(buffer) {
                        guard !samples.isEmpty else { return false }
                        input = queued + samples.count > Self.queueLimit ? .overflow(frames: samples.count) : .audio(samples)
                    } else { input = .unreadable(frames: Int(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate)) }
                    let wasEmpty = queue.isEmpty
                    switch (queue.last, input) {
                    case (.overflow(let a)?, .overflow(let b)): queue[queue.count - 1] = .overflow(frames: a + b)
                    case (.unreadable(let a)?, .unreadable(let b)): queue[queue.count - 1] = .unreadable(frames: a + b)
                    case (_, .audio(let samples)): queued += samples.count; queue.append(input)
                    default: queue.append(input)
                    }
                    return wasEmpty
                }
                if wake { DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } } }
            }
            @MainActor func drain() {
                let inputs: [Input] = lock.withLock { defer { queue = []; queued = 0 }; return queue }
                for input in inputs { deliver(input) }
            }
            /// After the tap is removed: what was queued, then what the resampler still holds. Later buffers are ignored.
            @MainActor func close() {
                let tail: [Float] = lock.withLock { closed = true; return resampler.flush() }
                drain()
                if !tail.isEmpty { deliver(.audio(tail)) }
            }
        }
        var engine: AVAudioEngine?, tap: Tap?
        return Self(start: { deliver in
            try AudioInput.activate(microphoneID: microphoneID())
            let next = Tap(deliver)
            engine = try AudioInput.tap { next.receive($0) }
            tap = next
        }, stop: {
            engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
            let last = tap; tap = nil; last?.close()
        })
    }
}
