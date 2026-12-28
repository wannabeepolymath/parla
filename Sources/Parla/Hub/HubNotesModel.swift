import AVFoundation
import Combine
import Foundation
import ParlaCore

/// The Notes page (lane 07): the library on the left, the selected note on the right, proof on every line.
/// Reading notes, proof text, copying, exporting and switching kind never wait. Play, Keep audio and Delete need
/// the note's recording store, so they wait while any note is recording or being processed (so does a Retry that must
/// check a gap's chunk in the note's store).
@MainActor final class HubNotesModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        let id: UUID, title: String, status: String?, time: String, length: String
        let part: Int?          // 2, 3… for later parts of a long recording; nil for a note or its first part
        let recording: Bool
    }
    struct Group: Equatable { let title: String; let rows: [Row] }
    struct Proof: Equatable {
        let lines: [NoteTranscript.Line]
        let audio: String, from: Int64, to: Int64   // ms into that chunk
        let position: ClosedRange<Double>           // where the moment sits in the whole recording, 0...1
    }
    struct Banner: Equatable { let title: String; let detail: String?; let retry: Bool }
    struct SourceOption: Identifiable, Equatable { let id: String; let label: String } // id: bundle id, "" for the mic alone
    enum Tab: Hashable { case notes, transcript }
    struct DraftLine: Identifiable {
        let id: String, type: String, lines: [Int]  // id: the item's id when opened; a new one for an added line
        var text: String, owner: String, due: String
        /// nil when the text is blank: saving leaves the line out.
        var item: NoteDocument.Item? {
            let parts = [text,owner,due].map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
            return parts[0].isEmpty ? nil : .init(type:type,text:parts[0],owner:parts[1].isEmpty ? nil : parts[1],due:parts[2].isEmpty ? nil : parts[2],lines:lines)
        }
    }
    struct DraftSection: Identifiable { let id: String, heading: String, type: String; var lines: [DraftLine] }
    /// The open editor: its own note, bytes and lines, so a later selection or reload cannot redirect a save.
    struct Draft {
        let note: UUID, opened: Data, document: NoteDocument, unchanged: [NoteDocument.Section]
        var sections: [DraftSection]
        init(note: UUID, opened: Data, document: NoteDocument, sections: [DraftSection]) {
            self.note = note; self.opened = opened; self.document = document; self.sections = sections; unchanged = Self.written(sections)
        }
        var written: [NoteDocument.Section] { Self.written(sections) }
        /// Identical lines merge, as in `NoteGenerator`; a section left with no lines goes.
        private static func written(_ sections: [DraftSection]) -> [NoteDocument.Section] {
            var seen = Set<String>()
            return sections.compactMap { section in
                let items = section.lines.compactMap(\.item).filter { seen.insert($0.id).inserted }
                return items.isEmpty ? nil : .init(id:section.id,items:items)
            }
        }
    }
    static let waitText = "Available when the current note finishes."
    static let unknownSource = "Part of this recording may be missing."
    static let retryOff = "The transcript can't be retried because you edited these notes."

    let controller: MeetingHubController
    private let savedSource: () -> NotesSource, saveSource: (NotesSource) -> Void, settings: () -> Settings
    private let copyText: (String) -> Void
    /// The pill's own Record and Stop (`NoteControls`), so the page, shortcut and menu bar stay one control.
    let startRecording: () -> Void, stopRecording: () -> Void
    var now: () -> Date = Date.init
    var calendar = Calendar.current

    @Published private(set) var notes: [NoteRecord] = []
    @Published private(set) var unreadable = 0
    @Published var search = "" { didSet { if search != oldValue { refreshSearch() } } }
    @Published private(set) var matches: Set<UUID>?
    @Published var selected: UUID? {
        didSet {
            guard selected != oldValue else { return }
            if let note = draft?.note,note != selected {
                saveEdits()
                if draft != nil { selected = note; return } // not saved: stay on the note being edited
            }
            openProof = nil; rewrite = nil; stopPlayback(); if !applying { loadSelected() }
        }
    }
    @Published private(set) var transcript: NoteTranscript?
    @Published private(set) var document: NoteDocument?
    @Published private(set) var hasPrevious = false
    @Published private(set) var draft: Draft?
    @Published private var rewrite: (() -> Void)?
    private var notesData: Data?, previousEdited = false // the exact bytes `document` was read from; the kept copy's flag
    /// The selected note's read has finished; Copy and Export wait for it so they never leave out its content.
    @Published private(set) var noteRead = false
    @Published private(set) var switchingKind = false
    @Published var tab = Tab.notes
    @Published var openProof: String?
    @Published private(set) var playing: String?
    @Published var message: String?
    @Published private(set) var applications: [MeetingHubController.ApplicationSnapshot] = []
    private var player: AVAudioPlayer?, stopAt: TimeInterval = 0, timer: Timer?
    private var subscriptions: [AnyCancellable] = []
    /// Library and note reads run off the main actor; a newer read makes an older one's result stale.
    private var listGeneration = 0, noteGeneration = 0, searchGeneration = 0, applying = false
    private var loading: Task<Void,Never>?, searching: Task<Void,Never>?, retrying: Task<Void,Never>?

    init(controller: MeetingHubController, savedSource: @escaping () -> NotesSource, saveSource: @escaping (NotesSource) -> Void,
         settings: @escaping () -> Settings, startRecording: @escaping () -> Void, stopRecording: @escaping () -> Void,
         copy: @escaping (String) -> Void = HubModel.writeExplicitCopy) {
        self.controller = controller; self.savedSource = savedSource; self.saveSource = saveSource; self.settings = settings
        self.startRecording = startRecording; self.stopRecording = stopRecording; copyText = copy
        controller.onNoteChanged = { [weak self] _ in self?.reload() }
        controller.saveEdits = { [weak self] in self?.saveEdits() }
        subscriptions = [
            // A recording starting stops playback; a change in what the controller is doing refreshes gating.
            controller.$activeNote.dropFirst().sink { [weak self] value in if value != nil { self?.stopPlayback() } },
            controller.$model.dropFirst().sink { [weak self] value in
                guard let self else { return }
                self.objectWillChange.send()
                // Expiry (or any removal) took the playing note's audio: stop and release it, like Keep and Delete do.
                if self.playing != nil,let id = self.selected,self.controller.loadedNote == id,let metadata = value.metadata,Self.gone(metadata) {
                    self.stopPlayback()
                }
            },
            // The pill's Open while the page is already showing; published in willSet, so act on the next turn.
            controller.$requestedNote.dropFirst().compactMap { $0 }.sink { [weak self] _ in Task { @MainActor in self?.reload() } },
        ]
        reload()
    }

    // MARK: Library

    var note: NoteRecord? { notes.first { $0.id == selected } }
    /// A built-in kind or one of the person's templates.
    private func kind(_ id: String) -> NoteKind? { NoteKind.named(id) ?? settings().noteTemplates.first { $0.id == id } }
    var kindName: String? { note.flatMap { kind($0.kind)?.name ?? ($0.kind.hasPrefix("custom-") ? "Other template" : nil) } }
    var kindLabel: String { kindName ?? "Kind" }
    var groups: [Group] { Self.groups(notes.filter { matches?.contains($0.id) ?? true },now:now(),calendar:calendar) }

    /// Lists the library, then reads the selected note (the requested one, the current one, else the newest).
    func reload() { load(listing:true) }

    private func loadSelected() { transcript = nil; document = nil; notesData = nil; hasPrevious = false; previousEdited = false; noteRead = false; load(listing:false) }

    private struct Loaded: Sendable {
        var listed: [NoteRecord]?, unreadable = 0, id: UUID?
        var transcript: NoteTranscript?, document: NoteDocument?, notesData: Data?, hasPrevious = false, previousEdited = false
    }

    private func load(listing: Bool) {
        guard let library = controller.library else { return }
        if listing { listGeneration += 1 }
        noteGeneration += 1
        let lists = listGeneration, reads = noteGeneration, requested = controller.requestedNote, current = selected
        let previous = loading
        loading = Task { [weak self] in
            await previous?.value // one read at a time, so `settled()` covers them all
            guard self?.noteGeneration == reads || (listing && self?.listGeneration == lists) else { return }
            let loaded = await Task.detached(priority:.userInitiated) { () -> Loaded in
                var out = Loaded(), ids = (listing ? [requested,current] : [current]).compactMap { $0 }
                if listing {
                    guard let listed = try? library.list() else { return out }
                    out.listed = listed.notes; out.unreadable = listed.unreadable
                    ids = ids.filter { id in listed.notes.contains { $0.id == id } } + listed.notes.prefix(1).map(\.id)
                }
                guard let id = ids.first else { return out }
                out.id = id
                out.transcript = (try? library.readTranscript(id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteTranscript.self,from:$0) }
                out.notesData = (try? library.readNotes(id)).flatMap { $0 }
                out.document = out.notesData.flatMap { try? JSONDecoder().decode(NoteDocument.self,from:$0) }
                out.hasPrevious = (try? library.hasPreviousNotes(id)) ?? false
                out.previousEdited = (try? library.editedNotes(id))?.previous ?? false
                return out
            }.value
            self?.apply(loaded,listing:listing ? lists : nil,reads:reads,requested:requested)
        }
    }

    private func apply(_ loaded: Loaded, listing: Int?, reads: Int, requested: UUID?) {
        if let listing,listing == listGeneration,let listed = loaded.listed {
            notes = listed; unreadable = loaded.unreadable
            if let requested,loaded.id == requested,controller.requestedNote == requested { controller.requestedNote = nil }
            if !search.isEmpty { refreshSearch() }
        }
        guard reads == noteGeneration,listing == nil || loaded.listed != nil else { return }
        applying = true; selected = loaded.id; applying = false
        guard selected == loaded.id else { return } // an unsaved draft kept its own note selected
        transcript = loaded.transcript; document = loaded.document; notesData = loaded.notesData
        hasPrevious = loaded.hasPrevious; previousEdited = loaded.previousEdited; noteRead = true
    }

    /// Waits for the reads in flight (tests, and callers that act on what the page shows).
    func settled() async {
        while true {
            let load = loading, search = searching, retry = retrying
            await retry?.value; await load?.value; await search?.value
            if load == loading,search == searching,retry == retrying { return }
        }
    }

    /// Newest first; Today, Yesterday, the weekday within the last week, then the date. Later parts of a long
    /// recording follow their first part, oldest first, wherever they were created.
    static func groups(_ notes: [NoteRecord], now: Date, calendar: Calendar) -> [Group] {
        let ids = Set(notes.map(\.id))
        var parts: [UUID: [NoteRecord]] = [:]
        for note in notes { if let previous = note.continues,ids.contains(previous),previous != note.id { parts[previous,default:[]].append(note) } }
        var out: [Group] = [], seen = Set<UUID>()
        for first in notes where first.continues.map({ !ids.contains($0) }) ?? true {
            var rows = [row(first,part:nil,calendar:calendar)], chain = [first.id]; seen.insert(first.id)
            while let id = chain.popLast() {
                for next in (parts[id] ?? []).sorted(by:{ $0.created < $1.created }) where seen.insert(next.id).inserted {
                    rows.append(row(next,part:rows.count + 1,calendar:calendar)); chain.insert(next.id,at:0)
                }
            }
            let title = day(first.created,now:now,calendar:calendar)
            if out.last?.title == title { out[out.count - 1] = Group(title:title,rows:out[out.count - 1].rows + rows) }
            else { out.append(Group(title:title,rows:rows)) }
        }
        return out
    }

    private static func row(_ note: NoteRecord, part: Int?, calendar: Calendar) -> Row {
        Row(id:note.id,title:part.map { "Part \($0)" } ?? (note.title.isEmpty ? "New note" : note.title),status:status(note),
            time:format(note.created,"h:mm a",calendar),length:NoteExport.length(note.durationMs),part:part,recording:note.status == .recording)
    }

    static func day(_ created: Int64, now: Date, calendar: Calendar) -> String {
        let date = Date(timeIntervalSince1970:Double(created) / 1_000_000_000)
        let days = calendar.dateComponents([.day],from:calendar.startOfDay(for:date),to:calendar.startOfDay(for:now)).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2..<7: return format(created,"EEEE",calendar)
        default: return format(created,calendar.isDate(date,equalTo:now,toGranularity:.year) ? "d MMM" : "d MMM yyyy",calendar)
        }
    }

    static func format(_ created: Int64, _ pattern: String, _ calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX"); formatter.timeZone = calendar.timeZone; formatter.dateFormat = pattern
        return formatter.string(from:Date(timeIntervalSince1970:Double(created) / 1_000_000_000))
    }

    /// Row text that replaces the time and length when the note is not ready.
    static func status(_ note: NoteRecord) -> String? {
        switch note.status {
        case .recording: return "Recording"
        case .saved: return "Waiting"
        case .transcribing: return "Transcribing"
        case .writing: return "Writing notes"
        case .failed: return note.failure ?? "This note couldn't be finished."
        case .ready: return nil
        }
    }

    // MARK: Search

    // ponytail: reads every note's files per search change, off the main actor; a newer query cancels the older
    // read. Fine to a few hundred notes; index them if search lags.
    private func refreshSearch() {
        searching?.cancel(); searchGeneration += 1
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !query.isEmpty,let library = controller.library else { matches = nil; searching = nil; return }
        let generation = searchGeneration, notes = notes
        searching = Task { [weak self] in
            let read = Task.detached(priority:.userInitiated) { () -> Set<UUID>? in
                var found = Set<UUID>()
                for note in notes {
                    if Task.isCancelled { return nil }
                    if Self.matches(note,query,library) { found.insert(note.id) }
                }
                return found
            }
            let found = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            if let found,self?.searchGeneration == generation { self?.matches = found }
        }
    }

    nonisolated private static func matches(_ note: NoteRecord, _ query: String, _ library: NoteLibrary) -> Bool {
        let notesText = (try? library.readNotes(note.id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteDocument.self,from:$0) }
            .map { $0.title + "\n" + $0.sections.flatMap(\.items).map(\.text).joined(separator:"\n") } ?? ""
        let transcriptText = (try? library.readTranscript(note.id)).flatMap { $0 }
            .flatMap { try? JSONDecoder().decode(NoteTranscript.self,from:$0) }.map { $0.lines.map(\.text).joined(separator:"\n") } ?? ""
        return [note.title,notesText,transcriptText].contains { $0.range(of:query,options:[.caseInsensitive,.diacriticInsensitive]) != nil }
    }

    // MARK: The note

    var starts: [Int: Int64] { Dictionary((transcript?.lines ?? []).map { ($0.id,$0.start) },uniquingKeysWith:{ a,_ in a }) }
    var sections: [(id: String, heading: String?, items: [NoteDocument.Item])] { NoteExport.visibleSections(document,starts:starts) }
    /// A template can change or go after a note is written, so its notes keep the type their items have.
    func sectionType(_ id: String) -> String {
        NoteKind.named(document?.kind ?? "")?.sections.first { $0.id == id }?.type
            ?? document?.sections.first { $0.id == id }?.items.first?.type ?? "point"
    }

    /// Date and time, length, sources.
    var facts: [String] {
        guard let note = note else { return [] }
        let date = Self.day(note.created,now:now(),calendar:calendar)
        let when = ["Today","Yesterday"].contains(date) ? "\(date), " + Self.format(note.created,"h:mm a",calendar)
            : Self.format(note.created,"d MMM yyyy, h:mm a",calendar)
        return [when,NoteExport.length(note.durationMs),NoteExport.sources(note.sources)]
    }
    /// Where the shown notes were written, from notes.json alone; nil without notes.
    var processed: String? { NoteExport.processed(document) }
    /// Details menu: where the notes were written, then the model when it says something. notes.json does not record
    /// the provider, so it is never named.
    var writtenBy: [String] {
        guard let document,let processed else { return [] }
        let model = document.route != "provider" || document.model.isEmpty || document.model == "server default" ? [] : ["Model: \(document.model)"]
        return [processed] + model
    }

    /// The cited lines, the chunk the first one plays from, and the span to play inside that chunk.
    static func proof(_ item: NoteDocument.Item, in transcript: NoteTranscript, durationMs: Int64) -> Proof? {
        let byID = Dictionary(transcript.lines.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
        let cited = Set(item.lines).sorted()
        let lines = cited.compactMap { byID[$0] }
        guard !lines.isEmpty,lines.count == cited.count,let first = lines.min(by:{ ($0.start,$0.id) < ($1.start,$1.id) }) else { return nil }
        let inChunk = lines.filter { $0.audio == first.audio }
        let to = inChunk.map { $0.offset + max(0,$0.end - $0.start) }.max() ?? first.offset
        let end = inChunk.map(\.end).max() ?? first.end, total = Double(max(1,durationMs, end))
        return Proof(lines:lines,audio:first.audio,from:first.offset,to:to,position:(Double(first.start) / total)...(Double(end) / total))
    }
    func proof(_ item: NoteDocument.Item) -> Proof? {
        transcript.flatMap { Self.proof(item,in:$0,durationMs:note?.durationMs ?? 0) }
    }
    func speaker(_ line: NoteTranscript.Line) -> String? {
        transcript.flatMap { $0.speakers.indices.contains(line.track) ? $0.speakers[line.track] : nil }
    }
    /// The proof shows "about" when lines are placed by each track's own clock.
    func time(_ ms: Int64, proof: Bool = false) -> String { (proof && transcript?.approximate == true ? "about " : "") + NoteExport.clock(ms) }

    /// `chunks` is the note's store when it is open, nil when not checked (see `MeetingHubController.retryStep`). A gap's
    /// Retry is offered only while the note's audio exists. `edited` is the current or the kept notes.
    static func banners(_ note: NoteRecord, transcript: NoteTranscript?, document: NoteDocument?, unknownCoverage: Bool,
                        audioGone: Bool, route: String, chunks: [MeetingSessionStore.ChunkMetadata]? = nil, edited: Bool = false) -> [Banner] {
        guard note.status == .ready || note.status == .failed else { return [] }
        var out: [Banner] = []
        let chunks = audioGone ? [] : chunks
        let retry = MeetingHubController.retryStep(note,transcript:transcript,document:document,chunks:chunks,edited:edited)
        if note.status == .failed { out.append(.init(title:note.failure ?? "This note couldn't be finished.",detail:nil,retry:retry != nil)) }
        let gaps = transcript?.gaps ?? []
        let retried = note.status == .ready && retry == .saved ? gaps.firstIndex { MeetingHubController.retranscribable($0,chunks) } : nil
        for (index,gap) in gaps.enumerated() where gap.end != nil {
            out.append(.init(title:"Not captured, \(NoteExport.clock(gap.start)) to \(NoteExport.clock(gap.end ?? gap.start)).",
                             detail:gap.track == 1 ? "The other side's audio stopped and came back." : "Your microphone stopped and came back.",
                             retry:index == retried))
        }
        if edited,MeetingHubController.retryStep(note,transcript:transcript,document:document,chunks:chunks) == .saved {
            out.append(.init(title:retryOff,detail:nil,retry:false))
        }
        if unknownCoverage || gaps.contains(where:{ $0.end == nil }) { out.append(.init(title:unknownSource,detail:nil,retry:false)) }
        if let windows = document?.incompleteWindows,!windows.isEmpty {
            let spans = windows.map { "\(NoteExport.clock($0.start)) to \(NoteExport.clock($0.end))" }.joined(separator:", ")
            out.append(.init(title:"Notes are missing for \(spans).",detail:nil,retry:note.status == .ready && retry == .writing))
        }
        if audioGone { out.append(.init(title:"Audio is no longer kept. The words are still here.",detail:nil,retry:false)) }
        if route == "off",document == nil,transcript != nil { out.append(.init(title:"Notes are off. Turn on notes in Settings to get a summary.",detail:nil,retry:false)) }
        if let transcript,transcript.lines.isEmpty { out.append(.init(title:"Nothing was heard in this recording.",detail:nil,retry:false)) }
        return out
    }

    /// Unknown coverage reaches every note through its transcript (a gap with no end); the open store adds it live.
    var banners: [Banner] {
        guard let note = note else { return [] }
        let live = controller.loadedNote == note.id ? controller.model.metadata : nil
        return Self.banners(note,transcript:transcript,document:document,unknownCoverage:live?.unknownCoverage == true,audioGone:audioGone,
                            route:settings().notesRoute,chunks:live?.chunks,edited:document?.edited == true || previousEdited)
    }

    static func gone(_ metadata: MeetingSessionStore.Metadata) -> Bool {
        metadata.expired || (!metadata.chunks.isEmpty && metadata.chunks.allSatisfy(\.audioRemoved))
    }

    /// Removed or expired audio. The open store's facts win; otherwise the record's copy of the keep flag.
    var audioGone: Bool {
        guard let note = note,note.status != .recording else { return false }
        if controller.loadedNote == note.id,let metadata = controller.model.metadata { return Self.gone(metadata) }
        guard !note.audioKept else { return false }
        return note.audioExpires.map { $0 <= Int64(now().timeIntervalSince1970 * 1_000_000_000) } ?? true
    }

    // MARK: Store actions (wait while busy)

    var storeFree: Bool { !controller.busy && !controller.model.busy }
    var storeWait: String? { storeFree ? nil : Self.waitText }
    var canPlay: Bool { storeFree && !audioGone && note.map { $0.status == .ready || $0.status == .failed } == true }
    var canKeep: Bool { storeFree && !audioGone && note.map { $0.status != .recording } == true }
    var canDelete: Bool { storeFree && note != nil }

    func setKeepAudio(_ keep: Bool) {
        guard canKeep,let id = selected else { return }
        stopPlayback()
        Task { do { try await controller.setKeepAudio(id,keep) } catch { message = "Couldn't change Keep audio. Try again." }; reload() }
    }

    func delete() {
        guard canDelete,let id = selected else { return }
        let open = draft; draft = nil // leaving during the delete must not save to this note
        stopPlayback()
        Task {
            do { try await controller.deleteNote(id); selected = nil }
            catch { message = "Couldn't finish deleting. Try again."; if selected == id,draft == nil { draft = open } }
            reload()
        }
    }

    // MARK: Editing the written notes

    var canEdit: Bool {
        guard draft == nil,noteRead,document != nil,transcript != nil,let note = note,!controller.regenerating.contains(note.id) else { return false }
        return note.status == .ready || note.status == .failed
    }
    var editWait: String? { draft == nil ? nil : "Finish editing first." }

    /// Opens the lines the page shows, plus every section of the kind, empty ones too.
    func beginEditing() {
        guard canEdit,let id = selected,let document,let notesData else { return }
        openProof = nil; stopPlayback(); message = nil; tab = .notes
        let shown = sections, kind = kind(document.kind)?.sections ?? []
        let all = kind.map { section in (section.id,section.heading,shown.contains { $0.id == section.id } ? sectionType(section.id) : section.type) }
            + shown.filter { section in !kind.contains { $0.id == section.id } }.map { ($0.id,$0.heading ?? $0.id,sectionType($0.id)) }
        draft = Draft(note:id,opened:notesData,document:document,sections:all.map { id,heading,type in
            DraftSection(id:id,heading:heading,type:type,lines:shown.filter { $0.id == id }.flatMap(\.items).map {
                DraftLine(id:$0.id,type:$0.type,lines:$0.lines,text:$0.text,owner:$0.owner ?? "",due:$0.due ?? "")
            })
        })
    }
    func draftText(_ id: String) -> String? { draft?.sections.flatMap(\.lines).first { $0.id == id }?.text }
    /// A nil owner or due stays as it is; an empty one is cleared.
    func editLine(_ id: String, text: String, owner: String? = nil, due: String? = nil) {
        guard let s = draft?.sections.firstIndex(where:{ $0.lines.contains { $0.id == id } }),
              var line = draft?.sections[s].lines.first(where:{ $0.id == id }) else { return }
        line.text = text; line.owner = owner ?? line.owner; line.due = due ?? line.due
        draft?.sections[s].lines = draft?.sections[s].lines.map { $0.id == id ? line : $0 } ?? []
    }
    func addLine(to section: String, text: String) {
        guard let s = draft?.sections.firstIndex(where:{ $0.id == section }),let type = draft?.sections[s].type else { return }
        draft?.sections[s].lines.append(DraftLine(id:UUID().uuidString,type:type,lines:[],text:text,owner:"",due:""))
    }
    func deleteLine(_ id: String) {
        for s in draft?.sections.indices ?? 0..<0 { draft?.sections[s].lines.removeAll { $0.id == id } }
    }

    /// Done, and every way out of the editor. Saves to the note the draft was opened from, whatever is selected now; on
    /// failure the draft stays for another try.
    func saveEdits() {
        guard let draft else { return }
        let old = draft.document, sections = draft.written
        guard sections != draft.unchanged else { return cancelEdits() }
        let document = NoteDocument(kind:old.kind,title:old.title,sections:sections,route:old.route,model:old.model,generatedAt:old.generatedAt,
                                    dropped:old.dropped,incompleteWindows:old.incompleteWindows,edited:true)
        do {
            let data = try controller.saveNotes(draft.note,document,opened:draft.opened,
                                                lines:draft.sections.flatMap(\.lines).compactMap { line in line.item.map { (line.id,$0.id) } })
            if selected == draft.note { self.document = document; notesData = data }
            cancelEdits()
        } catch NoteLibrary.Failure.missing { cancelEdits() // the note was deleted: nothing to save to
        } catch { message = "Couldn't save your edits." }
    }
    func cancelEdits() { draft = nil; message = nil }

    /// Set while a rewrite of edited notes waits for the person's answer.
    var rewriteConfirmation: String? {
        rewrite == nil ? nil : "Write these notes again? Your edited notes will be replaced. You can bring them back with Restore."
            + (previousEdited ? " The older edited copy will be deleted." : "")
    }
    func confirmRewrite(_ confirmed: Bool) { let run = rewrite; rewrite = nil; if confirmed { run?() } }
    private func confirmingEdits(_ run: @escaping () -> Void) { if document?.edited == true { rewrite = run } else { run() } }

    // MARK: Never wait

    var canSwitchKind: Bool {
        guard draft == nil,noteRead,let note = note,!switchingKind,settings().notesRoute != "off",transcript?.lines.isEmpty == false else { return false }
        return note.status == .ready || (note.status == .failed && note.failedStep == "notes")
    }

    /// nil is Auto. On failure the old notes stay on screen with the message.
    func switchKind(_ kind: String?) {
        guard canSwitchKind,let id = selected else { return }
        confirmingEdits { [weak self] in self?.writeKind(id,kind) }
    }
    private func writeKind(_ id: UUID, _ kind: String?) {
        switchingKind = true; message = nil
        Task {
            do { try await controller.regenerateNote(id,kind:kind) }
            catch { if selected == id { message = "Notes couldn't be written. The previous notes are kept." } }
            switchingKind = false; reload()
        }
    }

    func restorePrevious() {
        guard draft == nil,let id = selected else { return }
        do {
            try controller.restorePreviousNotes(id)
            noteRead = false // the page still shows the replaced notes; a rewrite now would skip an edited copy's confirmation
        } catch { message = "Couldn't restore the previous notes." }
        reload()
    }

    var canRetry: Bool { draft == nil && noteRead && banners.contains(where:\.retry) }
    func retry() {
        guard canRetry,let id = selected else { return }
        confirmingEdits { [weak self] in self?.runRetry(id) }
    }
    private func runRetry(_ id: UUID) {
        retrying = Task {
            do { try await controller.retryNote(id) }
            catch MeetingSession.Failure.held { message = Self.waitText }
            catch { message = "Couldn't open this note's recording to retry." }
            reload()
        }
    }

    func rename(_ title: String) { if let id = selected { controller.renameNote(id,title:title) } }
    func isChecked(_ item: NoteDocument.Item) -> Bool { note?.checked.contains(item.id) == true }
    func toggle(_ item: NoteDocument.Item) { if let id = selected { controller.setTask(id,item:item.id,checked:!isChecked(item)) } }

    var canExport: Bool { draft == nil && note != nil && noteRead }
    func copy() {
        guard canExport,let note = note else { return }
        copyText(NoteExport.notes(record:note,document:document,transcript:transcript))
    }
    var markdown: String? { canExport ? note.map { NoteExport.markdown(record:$0,document:document,transcript:transcript) } : nil }

    // MARK: Source menu

    var sourceOptions: [SourceOption] { [.init(id:"",label:"Mic only")] + applications.map { .init(id:$0.bundleID,label:"Mic and \($0.label)") } }
    var sourceLabel: String {
        if case .application(_,let label) = savedSource() { return "Mic and \(label)" }
        return "Mic only"
    }
    func refreshApplications() {
        var seen = Set<String>()
        applications = controller.discoverApplications().filter { $0.valid && seen.insert($0.bundleID).inserted }
    }
    /// Remembered in settings; ⌃⌘R and Record a note use it (`NoteControls`).
    func chooseSource(_ id: String) {
        if let app = applications.first(where:{ $0.bundleID == id }) { saveSource(.application(bundleID:app.bundleID,label:app.label)) }
        else { saveSource(.microphone) }
        objectWillChange.send()
    }

    var recording: Bool { controller.model.stoppingAvailable }

    // MARK: Playback: one player, inside one chunk

    func play(_ proof: Proof, key: String) { play(audio:proof.audio,from:proof.from,to:proof.to,key:key) }
    func play(_ line: NoteTranscript.Line) { play(audio:line.audio,from:line.offset,to:nil,key:"line-\(line.id)") }

    private func play(audio: String, from: Int64, to: Int64?, key: String) {
        if playing == key { stopPlayback(); return }
        guard canPlay,let id = selected,let chunk = UUID(uuidString:audio) else { return }
        stopPlayback(); playing = key
        Task {
            do {
                let data = try await controller.readNoteAudio(id,chunk:chunk)
                guard playing == key,selected == id else { return }
                let player = try AVAudioPlayer(data:data)
                player.currentTime = Double(from) / 1000; stopAt = to.map { Double($0) / 1000 } ?? player.duration
                self.player = player; player.play()
                timer = Timer.scheduledTimer(withTimeInterval:0.1,repeats:true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self,let player = self.player else { return }
                        if !player.isPlaying || player.currentTime >= self.stopAt { self.stopPlayback() }
                    }
                }
            } catch { if playing == key { playing = nil; message = "Couldn't play this audio." } }
        }
    }

    /// Releases the player and its bytes.
    func stopPlayback() { timer?.invalidate(); timer = nil; player?.stop(); player = nil; playing = nil }

    /// Leaving the page or closing the window.
    func leave() { stopPlayback(); saveEdits() }
}
