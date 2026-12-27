import Foundation
import ParlaCore

/// Transcribes a note's sealed chunks one at a time while it records, then writes `transcript.json` and `notes.json`
/// once it stops. Transcription waits, and recording goes on, while the phone is hot or in Low Power Mode. Results live
/// in `capture.json` beside each chunk's `transcribed` flag, so work killed halfway resumes where it stopped.
@MainActor final class NoteProcessor: ObservableObject {
    typealias Recognize = ([Float]) async -> NoteCapture.Heard
    struct Writer { let model: NoteModel; let name: String; let windowBytes: Int }
    static let untranscribed = "This recording couldn't be transcribed."
    static let notesFailed = "Notes couldn't be written."

    /// The last two lines heard in `linesNote`, for the recording screen.
    @Published private(set) var lines: [String] = []
    @Published private(set) var linesNote: UUID?
    /// Stopped notes this run will finish.
    @Published private(set) var pending: [UUID] = []
    /// The note a worker is transcribing or writing right now.
    @Published private(set) var active: UUID? { didSet { if let old = oldValue, old != active { expireIfDue(old) } } }
    /// Ready notes whose last kind switch failed; their notes are the previous ones, and Retry switches again.
    @Published private(set) var switchFailed: Set<UUID> = []
    /// Kind switches in flight. Held here, not by the screen, so Delete can cancel one and wait for it.
    @Published private var regenerations: [UUID: Task<Void, Error>] = [:]
    var holdsRecognizer: Bool { recognizer != nil }

    private let root: URL
    private let library: NoteLibrary
    private let recorder: NoteRecorder
    private let settings: () -> Settings
    private let acquire: (Settings) async throws -> Recognize
    private let writer: (Settings) throws -> Writer
    private let mayTranscribe: () -> Bool
    private let background: ProcessingBackgroundTime
    private var recognizer: Recognize?
    private var work: Task<Void, Never>?
    private var again = false
    private var deleting: Set<UUID> = []

    init(root: URL, recorder: NoteRecorder, settings: @escaping () -> Settings, acquire: @escaping (Settings) async throws -> Recognize,
         writer: @escaping (Settings) throws -> Writer, mayTranscribe: @escaping () -> Bool = NoteProcessor.coolAndCharged,
         background: ProcessingBackgroundTime? = nil) {
        self.root = root; library = NoteLibrary(root: root, legacyRecordingRoot: nil); self.recorder = recorder
        self.settings = settings; self.acquire = acquire; self.writer = writer; self.mayTranscribe = mayTranscribe
        self.background = background ?? ProcessingBackgroundTime()
        recorder.onSealed = { [weak self] _ in self?.kick() }
        recorder.onStopped = { [weak self] in self?.finish($0) }
    }
    func lines(for id: UUID?) -> [String] { id != nil && id == linesNote ? lines : [] }

    /// The one claim on a note: it records, a worker is on it, a kind switch runs, or it is being deleted. Ordinary work
    /// and a kind switch each need it free; expiry skips a claimed note; Delete cancels the holder and waits for it.
    func claimed(_ id: UUID) -> Bool { recorder.current == id || active == id || regenerations[id] != nil || deleting.contains(id) }
    func regenerating(_ id: UUID) -> Bool { regenerations[id] != nil }

    /// Starts the work loop, or asks a running one to look again.
    func kick() {
        guard work == nil else { again = true; return }
        work = Task(priority: .utility) { [weak self] in await self?.run() }
    }
    /// After Stop: finish under a background task. If iOS ends it first, the note stays `transcribing` until `resume`.
    func finish(_ id: UUID) {
        if !pending.contains(id) { pending.append(id) }
        background.start { [weak self] in self?.work?.cancel() }
        kick()
    }
    /// At launch and on return to the app: every stopped note that is not finished.
    func resume() {
        let waiting = ((try? library.list().notes) ?? []).filter { [.transcribing, .writing].contains($0.status) && $0.id != recorder.current }
        for record in waiting where !pending.contains(record.id) { pending.append(record.id) }
        if !pending.isEmpty { background.start { [weak self] in self?.work?.cancel() } }
        kick()
    }
    func drain() async { while let running = work { await running.value } }

    private func run() async {
        repeat {
            again = false
            while !Task.isCancelled, await step() {}
        } while again && !Task.isCancelled
        // The handle is held for the recording and released at stop and while the person has paused; a cancelled one may be
        // revoked, so it goes too.
        if recorder.current == nil || recorder.pausedAt != nil || Task.isCancelled { recognizer = nil }
        work = nil; active = nil
        // A request that came in while this worker was finishing or cancelled (resume after expiry) gets a new worker,
        // which keeps the background time that request started.
        if again { return kick() }
        background.end()
    }
    /// One unit of work: the next chunk of the recording note, else the next chunk or the write of a stopped note.
    /// False when nothing can be done now.
    private func step() async -> Bool {
        for id in (recorder.current.map { [$0] } ?? []) + pending where regenerations[id] == nil && !deleting.contains(id) {
            guard let capture = try? NoteCapture.load(NoteRecorder.folder(root, id)) else {
                guard id != recorder.current else { continue }
                update(id) { $0.status = .failed; $0.failedStep = "transcript"; $0.failure = Self.untranscribed }
                pending.removeAll { $0 == id }; return true
            }
            if let chunk = capture.chunks.first(where: { !$0.transcribed }) {
                guard mayTranscribe() else { continue }
                active = id
                return await transcribe(id, chunk)
            }
            if id != recorder.current, capture.state != .recording {
                active = id
                await write(id, capture)
                // Cancelled mid-write: the note stays pending, so a worker started by resume() finishes it.
                guard !Task.isCancelled else { return false }
                pending.removeAll { $0 == id }; return true
            }
        }
        return false
    }
    /// False when the result could not be kept (cancelled, or `capture.json` unwritable), so the loop stops instead of repeating.
    private func transcribe(_ id: UUID, _ chunk: NoteCapture.Chunk) async -> Bool {
        let folder = NoteRecorder.folder(root, id)
        var heard = NoteCapture.Heard(lost: true)
        if recognizer == nil { recognizer = try? await acquire(settings()) }
        // ponytail: one 30-second WAV is read on main; move it off if it shows up in a trace.
        if let recognizer, let samples = try? Eval.loadSamples(url: folder.appendingPathComponent("audio/\(chunk.name)")) {
            heard = await recognizer(samples)
        }
        guard !Task.isCancelled, var capture = try? NoteCapture.load(folder),
              let index = capture.chunks.firstIndex(where: { $0.index == chunk.index }) else { return false }
        capture.chunks[index].transcribed = true; capture.chunks[index].heard = heard
        do { try capture.save(folder) } catch { return false }
        if id == recorder.current {
            if linesNote != id { linesNote = id; lines = [] }
            lines = Array((lines + (heard.cues?.map(\.text) ?? heard.text.map { [$0] } ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }).suffix(2))
        }
        return true
    }
    /// Transcript first (phone times are measured, so not approximate), then notes, as on the Mac.
    private func write(_ id: UUID, _ capture: NoteCapture) async {
        let chunks = capture.chunks.map { c in
            NoteTranscript.Chunk(audio: c.name, track: 0, start: c.startMs, duration: c.endMs - c.startMs, text: c.heard?.text,
                                 cues: c.heard?.cues?.map { .init(start: $0.start, end: $0.end, text: $0.text) }, lost: c.heard?.lost ?? true)
        }
        let transcript = NoteTranscript.build(chunks: chunks, speakers: [],
                                              measuredGaps: capture.gaps.filter { $0.pausedMs == nil }.map { .init(track: 0, start: $0.startMs, end: $0.endMs) }, approximate: false)
        let unheard = chunks.contains(where: \.lost) && !chunks.contains { $0.text != nil || $0.cues?.isEmpty == false }
        do { try library.writeTranscript(id, JSONEncoder().encode(transcript)) } catch {
            return update(id) { $0.status = .failed; $0.failedStep = "transcript"; $0.failure = Self.untranscribed }
        }
        if unheard { return update(id) { $0.status = .failed; $0.failedStep = "transcript"; $0.failure = Self.untranscribed } }
        let settings = settings()
        guard settings.notesRoute != "off", !transcript.lines.isEmpty else {
            return update(id) { $0.route = settings.notesRoute; $0.status = .ready; $0.failedStep = nil; $0.failure = nil }
        }
        guard let record = try? library.load(id) else { return }
        update(id) { $0.status = .writing; $0.route = settings.notesRoute }
        do {
            let document = try await generate(transcript, fixedKind: record.kindChosen, settings)
            try Task.checkCancellation()
            try library.writeNotes(id, JSONEncoder().encode(document), keepPrevious: false)
            update(id) { Self.adopt(document, into: &$0) }
        } catch is CancellationError { // stays `writing`; resume picks it up
        } catch { update(id) { $0.status = .failed; $0.failedStep = "notes"; $0.failure = Self.notesFailed } }
    }

    /// Lane 06 "Switching kind" (nil is Auto), under the note's claim. The choice is saved first, so a failure keeps it for
    /// Retry. On success the old notes become `notes.previous.json`; on failure the notes files are untouched.
    func regenerate(id: UUID, kind: String?) async throws {
        let record = try library.load(id), settings = settings()
        guard !claimed(id), record.status == .ready || (record.status == .failed && record.failedStep == "notes"),
              settings.notesRoute != "off", let data = try library.readTranscript(id),
              let transcript = try? JSONDecoder().decode(NoteTranscript.self, from: data), !transcript.lines.isEmpty
        else { throw ParlaError.message("Notes can't be written for this recording right now.") }
        let task = Task {
            try library.update(id) { $0.kindChosen = kind }
            do {
                let document = try await generate(transcript, fixedKind: kind, settings)
                try Task.checkCancellation()
                try library.writeNotes(id, JSONEncoder().encode(document), keepPrevious: true)
                update(id) { $0.route = settings.notesRoute; Self.adopt(document, into: &$0) }
                switchFailed.remove(id)
            } catch is CancellationError { throw CancellationError()
            } catch { if !Task.isCancelled { switchFailed.insert(id) }; throw error }
        }
        regenerations[id] = task
        defer { if regenerations[id] == task { regenerations[id] = nil; expireIfDue(id) } }
        try await task.value
    }

    enum RetryResult: Equatable { case started, wait, ineligible, failed }
    /// Lane 07's Retry, by the Retry table read again from disk, under the claim: while the note is claimed (recording, the
    /// worker, a kind switch, a delete) nothing changes and the screen says to wait. A note already queued or with nothing to
    /// retry is left alone. The worker writes with `keepPrevious: false`, so no Retry replaces `notes.previous.json`.
    func retry(_ id: UUID) -> RetryResult {
        if claimed(id) { return .wait }
        guard !pending.contains(id) else { return .ineligible }
        // ponytail: the read (it also lists the library for parts) runs on main so nothing takes the claim before the change; a tap.
        let loaded = NoteDetailModel.read(root: root, id: id), folder = NoteRecorder.folder(root, id)
        guard let record = loaded.record,
              let step = NoteDetailModel.retryStep(record, document: loaded.document, capture: loaded.capture, sealed: loaded.sealed)
        else { return .ineligible }
        do {
            if case .chunks(let indices) = step {
                var capture = try NoteCapture.load(folder)
                for i in capture.chunks.indices where indices.contains(capture.chunks[i].index) { capture.chunks[i].transcribed = false; capture.chunks[i].heard = nil }
                try capture.save(folder)
            }
            try library.update(id) { $0.status = step == .notes ? .writing : .transcribing; $0.failure = nil; $0.failedStep = nil }
        } catch { return .failed }
        finish(id)
        return .started
    }
    /// Restore previous put back the notes from before the failed switch, so its banner goes.
    func restored(_ id: UUID) { switchFailed.remove(id) }

    /// Deletes a note. Whatever holds its claim is cancelled first, and the folder goes only once that work has returned,
    /// so nothing is written into a deleted note. A note that is recording is refused.
    func delete(_ id: UUID) async throws {
        guard recorder.current != id else { throw ParlaError.message("Stop the recording before deleting it.") }
        deleting.insert(id); defer { deleting.remove(id) }
        pending.removeAll { $0 == id }; switchFailed.remove(id)
        let worker = active == id ? work : nil, switching = regenerations[id]
        worker?.cancel(); switching?.cancel()
        await worker?.value; _ = await switching?.result
        let root = root
        try await Task.detached(priority: .userInitiated) { try NoteLibrary(root: root, legacyRecordingRoot: nil).remove(id) }.value
        // The cancelled worker gave up the background time; other stopped notes still need it.
        if worker != nil, !pending.isEmpty { background.start { [weak self] in self?.work?.cancel() } }
        kick()
    }

    /// S2: a note whose Keep audio is off loses its chunks once its expiry passes; transcript and notes stay. The list is
    /// read off main; the decision is made per note on main, where every claim is taken, so it cannot interleave with one.
    func removeExpiredAudio(now: Date = Date()) async {
        let root = root, at = Int64(now.timeIntervalSince1970 * 1_000_000_000)
        removeExpiredAudio(await Task.detached(priority: .utility) { Self.expiredAudio(root: root, at: at) }.value)
    }
    /// Expired by their own record (nanoseconds since 1970). Call off the main actor.
    nonisolated static func expiredAudio(root: URL, at nanoseconds: Int64) -> [NoteRecord] {
        ((try? NoteLibrary(root: root, legacyRecordingRoot: nil).list().notes) ?? []).filter { expired($0, at: nanoseconds) }
    }
    nonisolated static func expired(_ record: NoteRecord, at nanoseconds: Int64) -> Bool { !record.audioKept && (record.audioExpires ?? .min) <= nanoseconds }
    /// The sweep for one note, run as its last claim goes: audio that passed its date while held goes now, not at the next list load.
    private func expireIfDue(_ id: UUID) {
        guard let record = try? library.load(id), Self.expired(record, at: Int64(Date().timeIntervalSince1970 * 1_000_000_000)) else { return }
        removeExpiredAudio([record])
    }
    /// Skips a claimed note, and one whose record changed since `snapshot` (Keep turned on, a Retry started); the next sweep
    /// looks again. An idle queued note expires: processing that reaches the missing audio makes those chunks lost gaps.
    func removeExpiredAudio(_ snapshot: [NoteRecord]) {
        // ponytail: the folder is removed on main so nothing can take the claim in between; a few files, so no hitch.
        for seen in snapshot where !claimed(seen.id) && (try? library.load(seen.id)) == seen {
            try? FileManager.default.removeItem(at: NoteRecorder.folder(root, seen.id).appendingPathComponent("audio", isDirectory: true))
        }
    }
    private func generate(_ transcript: NoteTranscript, fixedKind: String?, _ settings: Settings) async throws -> NoteDocument {
        let writer = try writer(settings)
        return try await NoteGenerator.generate(transcript: transcript, kinds: NoteKind.all, fixedKind: fixedKind, windowBytes: writer.windowBytes,
                                                route: settings.notesRoute, modelName: writer.name,
                                                now: Int64(Date().timeIntervalSince1970 * 1_000_000_000), model: writer.model)
    }
    private static func adopt(_ document: NoteDocument, into record: inout NoteRecord) {
        record.kind = document.kind; record.status = .ready; record.failedStep = nil; record.failure = nil
        if !record.titleEdited { record.title = document.title }
    }
    private func update(_ id: UUID, _ change: (inout NoteRecord) -> Void) { _ = try? library.update(id, change) }

    // MARK: Production engines

    /// Notes from Settings' `notesRoute`, exactly as on the Mac: the provider only when chosen, never as a fallback.
    static func writer(_ settings: Settings, credentials: CredentialStore) throws -> Writer {
        if settings.notesRoute == "provider" {
            let provider = try NoteModels.provider(settings: settings, credentials: credentials, http: NotesHTTP())
            return Writer(model: provider.model, name: provider.name, windowBytes: NoteGenerator.providerWindowBytes)
        }
        guard let model = NoteModels.onDevice() else { throw NoteGenerator.Failure.noNotes }
        return Writer(model: model, name: "Apple Intelligence", windowBytes: NoteGenerator.onDeviceWindowBytes)
    }
    /// One handle for the whole recording. Whisper returns cues unless the model is multilingual with no language set,
    /// which can't time audio; Apple Speech returns text only, which becomes one line per chunk.
    static func recognizer(_ settings: Settings) async throws -> Recognize {
        let operation = PendingOperation(name: "Parla note")
        let handle = try await DictationEngine.factory.acquire(request: RecognitionRequest(settings: settings).onDevice,
                                                               shouldAbort: { operation.shouldAbort }, operation: operation)
        let timed = handle.request.selection.engine == .whisper
            && !(handle.request.language == nil && handle.client.capabilities.modelLanguages == .multilingual)
        return { samples in
            guard TextRules.audioWorthTranscribing(sampleCount: samples.count, rms: AudioRecorder.rms(samples)) else { return .init() }
            let result = await withTaskCancellationHandler {
                timed ? await handle.timedFileResult(samples: samples, shouldAbort: { operation.shouldAbort })
                      : await handle.finalResult(samples: samples, window: nil, shouldAbort: { operation.shouldAbort })
            } onCancel: { operation.revoke() }
            guard result.text != nil else { return .init(lost: true) }
            return heard(text: result.text, cues: result.segments?.cues)
        }
    }
    nonisolated static func heard(text: String?, cues: [RecognitionSegments.Cue]?) -> NoteCapture.Heard {
        NoteCapture.Heard(text: Pipeline.transcriptProjection(text), cues: cues.map { $0.map { .init(start: $0.start, end: $0.end, text: $0.text) } })
    }
    nonisolated static func coolAndCharged() -> Bool {
        let info = ProcessInfo.processInfo
        return ![.serious, .critical].contains(info.thermalState) && !info.isLowPowerModeEnabled
    }
}
