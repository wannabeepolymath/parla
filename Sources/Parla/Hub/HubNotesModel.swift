import AVFoundation
import Combine
import Foundation
import ParlaCore

/// The Notes page (lane 07): the library on the left, the selected note on the right, proof on every line.
/// Reading notes, proof text, copying, exporting and switching kind never wait. Play, Keep audio and Delete need
/// the note's recording store, so they wait while any note is recording or being processed.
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
    static let waitText = "Available when the current note finishes."
    static let unknownSource = "Part of this recording may be missing."

    let controller: MeetingHubController
    private let savedSource: () -> NotesSource, saveSource: (NotesSource) -> Void, route: () -> String
    private let copyText: (String) -> Void
    /// The pill's own Record and Stop (`NoteControls`), so the page, shortcut and menu bar stay one control.
    let startRecording: () -> Void, stopRecording: () -> Void
    var now: () -> Date = Date.init
    var calendar = Calendar.current

    @Published private(set) var notes: [NoteRecord] = []
    @Published private(set) var unreadable = 0
    @Published var search = "" { didSet { if search != oldValue { refreshSearch() } } }
    @Published private(set) var matches: Set<UUID>?
    @Published var selected: UUID? { didSet { if selected != oldValue { openProof = nil; stopPlayback(); loadSelected() } } }
    @Published private(set) var transcript: NoteTranscript?
    @Published private(set) var document: NoteDocument?
    @Published private(set) var hasPrevious = false
    @Published private(set) var switchingKind = false
    @Published var tab = Tab.notes
    @Published var openProof: String?
    @Published private(set) var playing: String?
    @Published var message: String?
    @Published private(set) var applications: [MeetingHubController.ApplicationSnapshot] = []
    private var player: AVAudioPlayer?, stopAt: TimeInterval = 0, timer: Timer?
    private var subscriptions: [AnyCancellable] = []

    init(controller: MeetingHubController, savedSource: @escaping () -> NotesSource, saveSource: @escaping (NotesSource) -> Void,
         route: @escaping () -> String, startRecording: @escaping () -> Void, stopRecording: @escaping () -> Void,
         copy: @escaping (String) -> Void = HubModel.writeExplicitCopy) {
        self.controller = controller; self.savedSource = savedSource; self.saveSource = saveSource; self.route = route
        self.startRecording = startRecording; self.stopRecording = stopRecording; copyText = copy
        controller.onNoteChanged = { [weak self] _ in self?.reload() }
        subscriptions = [
            // A recording starting stops playback; a change in what the controller is doing refreshes gating.
            controller.$activeNote.dropFirst().sink { [weak self] value in if value != nil { self?.stopPlayback() } },
            controller.$model.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() },
            // The pill's Open while the page is already showing; published in willSet, so act on the next turn.
            controller.$requestedNote.dropFirst().compactMap { $0 }.sink { [weak self] _ in Task { @MainActor in self?.reload() } },
        ]
        reload()
    }

    // MARK: Library

    var note: NoteRecord? { notes.first { $0.id == selected } }
    var groups: [Group] { Self.groups(notes.filter { matches?.contains($0.id) ?? true },now:now(),calendar:calendar) }

    func reload() {
        guard let library = controller.library,let listed = try? library.list() else { return }
        notes = listed.notes; unreadable = listed.unreadable
        if let requested = controller.requestedNote,notes.contains(where:{ $0.id == requested }) { controller.requestedNote = nil; selected = requested }
        if selected == nil || !notes.contains(where:{ $0.id == selected }) { selected = notes.first?.id }
        loadSelected(); if !search.isEmpty { refreshSearch() }
    }

    private func loadSelected() {
        guard let id = selected,let library = controller.library else { transcript = nil; document = nil; hasPrevious = false; return }
        transcript = (try? library.readTranscript(id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteTranscript.self,from:$0) }
        document = (try? library.readNotes(id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteDocument.self,from:$0) }
        hasPrevious = controller.hasPreviousNotes(id)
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

    // ponytail: reads every note's files per search change; fine to a few hundred notes, index them if search lags.
    private func refreshSearch() {
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !query.isEmpty,let library = controller.library else { matches = nil; return }
        matches = Set(notes.filter { note in
            let notesText = (try? library.readNotes(note.id)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(NoteDocument.self,from:$0) }
                .map { $0.title + "\n" + $0.sections.flatMap(\.items).map(\.text).joined(separator:"\n") } ?? ""
            let transcriptText = (try? library.readTranscript(note.id)).flatMap { $0 }
                .flatMap { try? JSONDecoder().decode(NoteTranscript.self,from:$0) }.map { $0.lines.map(\.text).joined(separator:"\n") } ?? ""
            return [note.title,notesText,transcriptText].contains { $0.range(of:query,options:[.caseInsensitive,.diacriticInsensitive]) != nil }
        }.map(\.id))
    }

    // MARK: The note

    var starts: [Int: Int64] { Dictionary((transcript?.lines ?? []).map { ($0.id,$0.start) },uniquingKeysWith:{ a,_ in a }) }
    var sections: [(id: String, heading: String?, items: [NoteDocument.Item])] { NoteExport.visibleSections(document,starts:starts) }
    func sectionType(_ id: String) -> String { NoteKind.named(document?.kind ?? "")?.sections.first { $0.id == id }?.type ?? "point" }

    /// Date and time, length, sources, where it was processed.
    var facts: [String] {
        guard let note = note else { return [] }
        let date = Self.day(note.created,now:now(),calendar:calendar)
        let when = ["Today","Yesterday"].contains(date) ? "\(date), " + Self.format(note.created,"h:mm a",calendar)
            : Self.format(note.created,"d MMM yyyy, h:mm a",calendar)
        return [when,NoteExport.length(note.durationMs),NoteExport.sources(note.sources),NoteExport.processed(document)]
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

    static func banners(_ note: NoteRecord, transcript: NoteTranscript?, document: NoteDocument?, unknownCoverage: Bool,
                        audioGone: Bool, route: String) -> [Banner] {
        guard note.status == .ready || note.status == .failed else { return [] }
        var out: [Banner] = []
        let retry = MeetingHubController.retryStep(note,transcript:transcript,document:document)
        if note.status == .failed { out.append(.init(title:note.failure ?? "This note couldn't be finished.",detail:nil,retry:retry != nil)) }
        let gaps = transcript?.gaps ?? []
        for (index,gap) in gaps.filter({ $0.end != nil }).enumerated() {
            out.append(.init(title:"Not captured, \(NoteExport.clock(gap.start)) to \(NoteExport.clock(gap.end ?? gap.start)).",
                             detail:gap.track == 1 ? "The other side's audio stopped and came back." : "Your microphone stopped and came back.",
                             retry:index == 0 && note.status == .ready && retry == .saved))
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

    var banners: [Banner] {
        guard let note = note else { return [] }
        let live = controller.loadedNote == note.id ? controller.model.metadata : nil
        return Self.banners(note,transcript:transcript,document:document,unknownCoverage:live?.unknownCoverage == true,audioGone:audioGone,route:route())
    }

    /// Removed or expired audio. The open store's facts win; otherwise the record's copy of the keep flag.
    var audioGone: Bool {
        guard let note = note,note.status != .recording else { return false }
        if controller.loadedNote == note.id,let metadata = controller.model.metadata {
            return metadata.expired || (!metadata.chunks.isEmpty && metadata.chunks.allSatisfy(\.audioRemoved))
        }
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
        stopPlayback()
        Task {
            do { try await controller.deleteNote(id); selected = nil }
            catch { message = "Couldn't finish deleting. Try again." }
            reload()
        }
    }

    // MARK: Never wait

    var canSwitchKind: Bool {
        guard let note = note,!switchingKind,route() != "off",transcript?.lines.isEmpty == false else { return false }
        return note.status == .ready || (note.status == .failed && note.failedStep == "notes")
    }

    /// nil is Auto. On failure the old notes stay on screen with the message.
    func switchKind(_ kind: String?) {
        guard canSwitchKind,let id = selected else { return }
        switchingKind = true; message = nil
        Task {
            do { try await controller.regenerateNote(id,kind:kind) }
            catch { if selected == id { message = "Notes couldn't be written. The previous notes are kept." } }
            switchingKind = false; reload()
        }
    }

    func restorePrevious() {
        guard let id = selected else { return }
        do { try controller.restorePreviousNotes(id) } catch { message = "Couldn't restore the previous notes." }
        reload()
    }

    var canRetry: Bool { banners.contains(where:\.retry) }
    func retry() { if let id = selected { controller.retryNote(id) }; reload() }

    func rename(_ title: String) { if let id = selected { controller.renameNote(id,title:title) } }
    func isChecked(_ item: NoteDocument.Item) -> Bool { note?.checked.contains(item.id) == true }
    func toggle(_ item: NoteDocument.Item) { if let id = selected { controller.setTask(id,item:item.id,checked:!isChecked(item)) } }

    func copy() {
        guard let note = note else { return }
        copyText(NoteExport.notes(record:note,document:document,transcript:transcript))
    }
    var markdown: String? { note.map { NoteExport.markdown(record:$0,document:document,transcript:transcript) } }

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
    func leave() { stopPlayback() }
}
