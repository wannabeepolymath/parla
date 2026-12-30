import AVFoundation
import Combine
import Foundation
import ParlaCore

/// One recorded note on the phone (lane 11): sections for its kind, proof on every line, playback of the moment.
/// Files are read off the main actor and a newer read makes an older one's result stale. `note.json` and `capture.json`
/// changes stay on main, where `NoteProcessor` makes its own, so the two never overwrite each other.
/// Reading, ticking, sharing and switching kind never wait. Play waits while a note records or a dictation holds the
/// microphone; Keep audio, Retry and Delete wait while this note is recorded or processed. Every change made here bumps
/// the read revision, so a read already in flight never puts older data back.
@MainActor final class NoteDetailModel: ObservableObject {
    struct Proof: Equatable {
        let lines: [NoteTranscript.Line]
        let audio: String, from: Int64, to: Int64   // the chunk file, and ms into it
        let position: ClosedRange<Double>           // where the moment sits in the whole recording, 0...1
    }
    /// `regenerate`: Retry switches kind again with the saved choice, instead of lane 07's Retry.
    struct Banner: Equatable { let title: String; let detail: String?; let retry: Bool; var regenerate = false }
    /// Lane 07's Retry table on the phone: transcribe these chunks again then write notes, or write notes again.
    enum Retry: Equatable { case chunks([Int]), notes }
    enum Tab: Hashable { case notes, transcript }
    static let playWaitText = "Available when the recording stops."
    static let dictationWaitText = "Available when the current dictation finishes."
    static let noteWaitText = "Available when the current note finishes."
    static let switchFailedText = "Notes couldn't be written. The previous notes are kept."
    static let removeNowText = "Remove this recording now? The words stay."
    static let keptText = "Audio kept until you delete the note"
    static let unknownSource = "Part of this recording may be missing."
    static let audioDays: Int64 = 7

    let id: UUID
    let recorder: NoteRecorder
    let processor: NoteProcessor
    private let root: URL
    private let library: NoteLibrary
    private let settings: () -> Settings
    private let now: () -> Date
    /// A dictation is starting or recording, so it owns the audio session.
    private let dictating: () -> Bool

    @Published private(set) var record: NoteRecord?
    @Published private(set) var transcript: NoteTranscript?
    @Published private(set) var document: NoteDocument?
    @Published private(set) var capture: NoteCapture?
    @Published private(set) var hasPrevious = false
    /// The first read has finished; Share and Copy wait for it so they never leave out the note's content.
    @Published private(set) var loaded = false
    /// Chunk files whose audio is on disk and whole.
    @Published private(set) var sealed: Set<String> = []
    /// S4: every part of this recording, in order (just this note when it has no linked parts).
    @Published private(set) var parts: [UUID] = []
    @Published private(set) var title = ""
    @Published private(set) var switchingKind = false
    @Published private(set) var playing: String?
    @Published var tab = Tab.notes
    @Published var openProof: String?
    @Published var message: String?
    private var generation = 0
    private var player: AVAudioPlayer?, stopAt: TimeInterval = 0, timer: Timer?
    /// Playback activated the shared session and nothing has taken it since.
    private var ownsSession = false
    private var subscriptions: [AnyCancellable] = []

    init(id: UUID, root: URL, recorder: NoteRecorder, processor: NoteProcessor, settings: @escaping () -> Settings,
         now: @escaping () -> Date = Date.init, dictating: @escaping () -> Bool = { false }) {
        self.id = id; self.root = root; library = NoteLibrary(root: root, legacyRecordingRoot: nil)
        self.recorder = recorder; self.processor = processor; self.settings = settings; self.now = now; self.dictating = dictating
        subscriptions = [
            // Recording and processing decide what may run, so the page follows them.
            recorder.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
            processor.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
            // Playing stops when a recording starts and on an audio interruption; the session is theirs now.
            recorder.$current.dropFirst().sink { [weak self] value in if value != nil { self?.stopPlayback(release: false) } },
            NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.stopPlayback(release: false) },
        ]
    }

    // MARK: Reading

    struct Loaded: Sendable {
        var record: NoteRecord?, transcript: NoteTranscript?, document: NoteDocument?, capture: NoteCapture?
        var hasPrevious = false, sealed: Set<String> = [], parts: [UUID] = [], title = ""
    }

    func load() async {
        generation += 1
        let mine = generation, root = root, id = id
        let loaded = await Task.detached(priority: .userInitiated) { Self.read(root: root, id: id) }.value
        guard mine == generation else { return } // a newer read or a change made here came after it
        let audioChanged = loaded.sealed != sealed || loaded.record?.audioKept != record?.audioKept || loaded.record?.audioExpires != record?.audioExpires
        record = loaded.record; transcript = loaded.transcript; document = loaded.document; capture = loaded.capture
        hasPrevious = loaded.hasPrevious; sealed = loaded.sealed; parts = loaded.parts; title = loaded.title
        self.loaded = true
        if audioChanged || audioGone { stopPlayback() }
    }
    /// After a change made here: a read already in flight is stale, and a fresh one follows.
    private func reread() { generation += 1; Task { await load() } }

    nonisolated static func read(root: URL, id: UUID) -> Loaded {
        let library = NoteLibrary(root: root, legacyRecordingRoot: nil), folder = NoteRecorder.folder(root, id)
        var out = Loaded()
        guard let record = try? library.load(id) else { return out }
        out.record = record
        out.transcript = (try? library.readTranscript(id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteTranscript.self, from: $0) }
        out.document = (try? library.readNotes(id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteDocument.self, from: $0) }
        out.hasPrevious = (try? library.hasPreviousNotes(id)) ?? false
        out.capture = try? NoteCapture.load(folder)
        out.sealed = Set((out.capture?.chunks ?? []).filter { NoteFiles.sealedFrames(folder.appendingPathComponent("audio/\($0.name)")) == $0.frames }.map(\.name))
        let records = (try? library.list().notes) ?? [record]
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var parts = [NotesHome.firstPart(record, among: byID).0.id], seen = Set(parts)
        while let next = records.filter({ $0.continues == parts.last }).min(by: { $0.created < $1.created }), seen.insert(next.id).inserted { parts.append(next.id) }
        out.parts = parts; out.title = NotesHome.title(record, among: byID)
        return out
    }

    /// The Markdown Share sends, read from disk (the home list's Share).
    nonisolated static func markdown(root: URL, id: UUID) async throws -> String {
        let loaded = await Task.detached(priority: .userInitiated) { read(root: root, id: id) }.value
        guard let record = loaded.record else { throw NoteLibrary.Failure.missing }
        return NoteExport.markdown(record: record, document: loaded.document, transcript: loaded.transcript, device: "iPhone")
    }

    // MARK: The note

    var waiting: Bool { record.map { [.recording, .saved, .transcribing, .writing].contains($0.status) } ?? false }
    var starts: [Int: Int64] { Dictionary((transcript?.lines ?? []).map { ($0.id, $0.start) }, uniquingKeysWith: { first, _ in first }) }
    /// Pause labels keyed by the id of the following transcript line.
    var pausesBeforeLine: [Int: [String]] {
        (capture?.gaps ?? []).reduce(into: [:]) { rows, gap in
            guard let ms = gap.pausedMs, let line = transcript?.lines.first(where: { $0.start >= gap.startMs }) else { return }
            rows[line.id, default: []].append("Paused for \(NoteExport.length(max(1_000, ms)))")
        }
    }
    var sections: [(id: String, heading: String?, items: [NoteDocument.Item])] { NoteExport.visibleSections(document, starts: starts) }
    func sectionType(_ id: String) -> String { NoteKind.named(document?.kind ?? "")?.sections.first { $0.id == id }?.type ?? "point" }

    /// Date and time, length, and which part this is.
    var facts: [String] {
        guard let record else { return [] }
        let date = Date(timeIntervalSince1970: Double(record.created) / 1_000_000_000), calendar = Calendar.current, today = now()
        let day = calendar.isDate(date, inSameDayAs: today) ? "Today"
            : calendar.date(byAdding: .day, value: -1, to: today).map { calendar.isDate(date, inSameDayAs: $0) } == true ? "Yesterday" : nil
        let when = day.map { "\($0), " + date.formatted(date: .omitted, time: .shortened) } ?? NoteExport.date(record.created)
        let part = parts.count > 1 ? (parts.firstIndex(of: id)).map { ["Part \($0 + 1) of \(parts.count)"] } ?? [] : []
        return [when, NoteExport.length(record.durationMs)] + part
    }
    /// Where the shown notes were written, from notes.json alone; "Transcript only" without notes.
    var processed: String? { NoteExport.processed(document, device: "iPhone") ?? (transcript == nil ? nil : "Transcript only") }

    /// The cited lines, the chunk the first one plays from, and the span to play inside that chunk.
    static func proof(_ item: NoteDocument.Item, in transcript: NoteTranscript, durationMs: Int64) -> Proof? {
        let byID = Dictionary(transcript.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let cited = Set(item.lines).sorted(), lines = cited.compactMap { byID[$0] }
        guard !lines.isEmpty, lines.count == cited.count, let first = lines.min(by: { ($0.start, $0.id) < ($1.start, $1.id) }) else { return nil }
        let inChunk = lines.filter { $0.audio == first.audio }
        let to = inChunk.map { $0.offset + max(0, $0.end - $0.start) }.max() ?? first.offset
        let end = inChunk.map(\.end).max() ?? first.end, total = Double(max(1, durationMs, end))
        return Proof(lines: lines, audio: first.audio, from: first.offset, to: to, position: (Double(first.start) / total)...(Double(end) / total))
    }
    func proof(_ item: NoteDocument.Item) -> Proof? { transcript.flatMap { Self.proof(item, in: $0, durationMs: record?.durationMs ?? 0) } }

    // MARK: Banners and Retry

    var banners: [Banner] {
        guard let record else { return [] }
        let failed = record.status == .ready && processor.switchFailed.contains(id)
        return (failed ? [Banner(title: Self.switchFailedText, detail: nil, retry: true, regenerate: true)] : [])
            + Self.banners(record, transcript: transcript, document: document, capture: capture, sealed: sealed, audioGone: audioGone, route: settings().notesRoute)
    }
    static func banners(_ record: NoteRecord, transcript: NoteTranscript?, document: NoteDocument?, capture: NoteCapture?,
                        sealed: Set<String>, audioGone: Bool, route: String) -> [Banner] {
        if [.saved, .transcribing, .writing].contains(record.status) {
            let chunks = capture?.chunks ?? []
            return [.init(title: "Finishes when you open Parla.",
                          detail: record.status == .writing ? "Writing notes" : "Transcribing \(chunks.filter(\.transcribed).count) of \(chunks.count)", retry: false)]
        }
        guard record.status == .ready || record.status == .failed else { return [] }
        let retry = retryStep(record, document: document, capture: capture, sealed: sealed)
        var out: [Banner] = []
        if record.status == .failed { out.append(.init(title: record.failure ?? "This note couldn't be finished.", detail: nil, retry: retry != nil)) }
        // A ready note offers Retry once, on the first gap whose chunk can be transcribed again.
        var offer = record.status == .ready && { if case .chunks = retry { true } else { false } }()
        for gap in transcript?.gaps ?? [] {
            guard let end = gap.end else { continue }
            let chunk = capture?.chunks.first { $0.heard?.lost == true && $0.startMs == gap.start }
            let again = offer && chunk.map { sealed.contains($0.name) } == true
            if again { offer = false }
            out.append(.init(title: "Not captured, \(NoteExport.clock(gap.start)) to \(NoteExport.clock(end)).",
                             detail: chunk == nil ? "A call or another app interrupted the recording." : "This part couldn't be transcribed.", retry: again))
        }
        if capture?.state == .interrupted { out.append(.init(title: NoteRecorder.closedEarly, detail: nil, retry: false)) }
        else if transcript?.gaps.contains(where: { $0.end == nil }) == true { out.append(.init(title: unknownSource, detail: nil, retry: false)) }
        if let windows = document?.incompleteWindows, !windows.isEmpty {
            let spans = windows.map { "\(NoteExport.clock($0.start)) to \(NoteExport.clock($0.end))" }.joined(separator: ", ")
            out.append(.init(title: "Notes are missing for \(spans).", detail: nil, retry: record.status == .ready && retry == .notes))
        }
        if audioGone { out.append(.init(title: "Audio is no longer kept. The words are still here.", detail: nil, retry: false)) }
        if route == "off", document == nil, transcript != nil { out.append(.init(title: "Notes are off. Turn on notes in Settings to get a summary.", detail: nil, retry: false)) }
        if let transcript, transcript.lines.isEmpty { out.append(.init(title: "Nothing was heard in this recording.", detail: nil, retry: false)) }
        return out
    }

    /// A chunk is offered again only when recognition lost it and its audio is still whole on disk; otherwise Retry falls
    /// through to writing notes again from what was heard. No Retry replaces `notes.previous.json`.
    static func retryStep(_ record: NoteRecord, document: NoteDocument?, capture: NoteCapture?, sealed: Set<String>) -> Retry? {
        let again = (capture?.chunks ?? []).filter { $0.transcribed && $0.heard?.lost == true && sealed.contains($0.name) }.map(\.index)
        switch record.status {
        case .failed where record.failedStep == "notes": return .notes
        case .failed where record.failedStep == "transcript":
            if !again.isEmpty { return .chunks(again) }
            return capture?.chunks.contains { $0.heard?.lost == false } == true ? .notes : nil // the transcript could not be saved
        case .ready where !again.isEmpty: return .chunks(again)
        case .ready where document?.incompleteWindows.isEmpty == false: return .notes
        default: return nil
        }
    }
    var retryStep: Retry? { record.flatMap { Self.retryStep($0, document: document, capture: capture, sealed: sealed) } }
    /// A claimed note still offers Retry; the tap says to wait.
    var canRetry: Bool { retryStep != nil && !waiting && !processor.pending.contains(id) }

    /// The failed kind switch's Retry: the same switch again, with the saved choice.
    var canRetrySwitch: Bool { record?.status == .ready && processor.switchFailed.contains(id) && canSwitchKind }
    func retrySwitch() async {
        guard canRetrySwitch else { return }
        await switchKind(record?.kindChosen)
    }

    /// Hands the note back to `NoteProcessor`, which decides under the note's claim and re-runs the step.
    func retry() async {
        generation += 1
        switch processor.retry(id) {
        case .wait: message = Self.noteWaitText
        case .failed: message = "Couldn't retry. Try again."
        case .started, .ineligible: break
        }
        await load()
    }

    // MARK: Gates

    /// This note is recording or a worker owns it.
    var busy: Bool { processor.claimed(id) || processor.pending.contains(id) || waiting }
    /// Any note recording or dictation owns the audio session, so playback waits for it.
    var playWait: String? { recorder.recording ? Self.playWaitText : dictating() ? Self.dictationWaitText : nil }
    var canPlay: Bool { playWait == nil && !audioGone && (record?.status == .ready || record?.status == .failed) }
    var canKeep: Bool { !audioGone && !busy && (record?.status == .ready || record?.status == .failed) }
    var canDelete: Bool { record != nil && !busy && !switchingKind }
    var canShare: Bool { loaded && record != nil }

    /// Expired, or every chunk's audio is gone from disk.
    var audioGone: Bool {
        guard let record, record.status != .recording else { return false }
        if !record.audioKept, (record.audioExpires ?? .min) <= Int64(now().timeIntervalSince1970 * 1_000_000_000) { return true }
        return capture.map { !$0.chunks.isEmpty && sealed.isEmpty } ?? false
    }
    var audioText: String {
        if audioGone { return "Audio is no longer kept" }
        guard let record, !record.audioKept, let expires = record.audioExpires else { return Self.keptText }
        return "Audio removed after " + NoteExport.date(expires)
    }

    // MARK: Changes

    /// Turning Keep audio off on a note older than 7 days removes its audio at once, so the screen asks first.
    var keepOffRemovesNow: Bool { record.map { $0.created + Self.audioDays * 86_400 * 1_000_000_000 <= Int64(now().timeIntervalSince1970 * 1_000_000_000) } ?? false }
    /// S2: off lets the audio go 7 days after the recording; the words stay. Past that date it goes now.
    func setKeepAudio(_ keep: Bool) {
        guard canKeep, let record else { return }
        stopPlayback()
        let expires = keep ? nil : record.created + Self.audioDays * 86_400 * 1_000_000_000
        do { self.record = try library.update(id) { $0.audioKept = keep; $0.audioExpires = expires } } catch { message = "Couldn't change Keep audio. Try again." }
        generation += 1
        let sweep = !keep && keepOffRemovesNow, at = now()
        Task { if sweep { await processor.removeExpiredAudio(now: at) }; await load() }
    }

    func isChecked(_ item: NoteDocument.Item) -> Bool { record?.checked.contains(item.id) == true }
    /// Ticks are stored by item id, so a tick survives a reload, and a kind switch only where the item is unchanged.
    func toggle(_ item: NoteDocument.Item) {
        let checked = !isChecked(item)
        do { record = try library.update(id) { $0.checked.removeAll { $0 == item.id }; if checked { $0.checked.append(item.id) } } }
        catch { message = "Couldn't save the tick. Try again." }
        reread()
    }

    /// Only a note's first part has its own title; later parts carry it.
    var canRename: Bool { record != nil && parts.first == id }
    func rename(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canRename, !trimmed.isEmpty else { return }
        do { try library.update(id) { $0.title = String(trimmed.prefix(200)); $0.titleEdited = true } } catch { message = "Couldn't rename the note." }
        reread()
    }

    var canSwitchKind: Bool {
        guard let record, !switchingKind, !busy, settings().notesRoute != "off", transcript?.lines.isEmpty == false else { return false }
        return record.status == .ready || (record.status == .failed && record.failedStep == "notes")
    }
    /// Lane 06 "Switching kind"; nil is Auto. `NoteProcessor` saves the choice first, so a failure keeps it for Retry. On
    /// failure the old notes stay on screen; a ready note shows the failure as a banner with Retry.
    func switchKind(_ kind: String?) async {
        guard canSwitchKind else { return }
        switchingKind = true; message = nil; generation += 1
        do { try await processor.regenerate(id: id, kind: kind) }
        catch is CancellationError {}
        catch { if !banners.contains(where: \.regenerate) { message = Self.switchFailedText } } // the banner says it otherwise
        switchingKind = false
        await load()
    }

    var canRestore: Bool { hasPrevious && !switchingKind && !busy }
    /// Single use: `notes.previous.json` replaces `notes.json`, and the action goes away.
    func restorePrevious() async {
        guard canRestore else { return }
        generation += 1
        let root = root, id = id
        do {
            let restored = try await Task.detached(priority: .userInitiated) { () -> NoteDocument? in
                let library = NoteLibrary(root: root, legacyRecordingRoot: nil)
                guard try library.takePreviousNotes(id), let data = try library.readNotes(id) else { return nil }
                return try JSONDecoder().decode(NoteDocument.self, from: data)
            }.value
            if let restored {
                try library.update(id) {
                    $0.kind = restored.kind; $0.kindChosen = restored.kind; $0.status = .ready; $0.failure = nil; $0.failedStep = nil
                    if !$0.titleEdited { $0.title = restored.title }
                }
                processor.restored(id)
            }
        } catch { message = "Couldn't restore the previous notes." }
        await load()
    }

    /// Through `NoteProcessor`, which cancels and waits for any work on the note first.
    func delete() async throws {
        guard canDelete else { return }
        stopPlayback()
        try await processor.delete(id)
    }

    var shareText: String? { canShare ? record.map { NoteExport.markdown(record: $0, document: document, transcript: transcript, device: "iPhone") } : nil }
    var copyText: String? { canShare ? record.map { NoteExport.notes(record: $0, document: document, transcript: transcript, device: "iPhone") } : nil }

    // MARK: Playback: one player, inside one chunk

    func play(_ proof: Proof, key: String) { play(audio: proof.audio, from: proof.from, to: proof.to, key: key) }
    func play(_ line: NoteTranscript.Line) { play(audio: line.audio, from: line.offset, to: nil, key: "line-\(line.id)") }
    func canPlay(_ audio: String) -> Bool { canPlay && sealed.contains(audio) }

    private func play(audio: String, from: Int64, to: Int64?, key: String) {
        if playing == key { return stopPlayback() }
        guard canPlay(audio) else { return }
        stopPlayback(); playing = key
        let url = NoteRecorder.folder(root, id).appendingPathComponent("audio/\(audio)")
        Task { [self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url) }.value
                guard playing == key else { return }
                // A recording or dictation may have taken the session during the read.
                guard canPlay(audio) else { playing = nil; return }
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback); try session.setActive(true); ownsSession = true
                let player = try AVAudioPlayer(data: data)
                player.currentTime = Double(from) / 1000; stopAt = to.map { Double($0) / 1000 } ?? player.duration
                self.player = player; player.play()
                timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let player = self.player else { return }
                        if !player.isPlaying || player.currentTime >= self.stopAt { self.stopPlayback() }
                    }
                }
            } catch { if playing == key { stopPlayback(); message = "Couldn't play this audio." } }
        }
    }

    /// Releases the player and its bytes, and the session if playback still owns it. `release: false` when a recording,
    /// dictation or interruption has taken the session, so it is never deactivated under them.
    func stopPlayback(release: Bool = true) {
        timer?.invalidate(); timer = nil; player?.stop(); player = nil; playing = nil
        guard ownsSession else { return }
        ownsSession = false
        if release, !recorder.recording, !dictating() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}
