import SwiftUI
import UniformTypeIdentifiers
import ParlaCore

/// One row of the home list: a text `Note` (opens in `NoteEditor`) or a recorded note from `NoteLibrary`.
struct NotesHomeItem: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let title: String
    let text: String
    let length: String?
    let note: Note?
    var record: NoteRecord? = nil
    var interrupted = false
    /// Where the row sorts and which day it is listed under: a linked part takes its first part's date.
    var anchor: Date? = nil
    var chain: UUID? = nil
    var part = 1
}

enum NotesHome {
    /// Recorded notes plus the text search reads for each (generated note items, else the transcript).
    struct Recorded: Equatable, Sendable {
        var records: [NoteRecord] = []
        var texts: [UUID: String] = [:]
        var unreadable = 0
        var interrupted: Set<UUID> = []
    }
    /// Reads the whole library from disk; call off the main actor. Expired audio is removed first by `NoteProcessor`.
    static func scan(root: URL) throws -> Recorded {
        let library = NoteLibrary(root: root, legacyRecordingRoot: nil)
        let (records, unreadable) = try library.list()
        var texts: [UUID: String] = [:], interrupted: Set<UUID> = []
        for record in records {
            texts[record.id] = searchText(library, record.id)
            if (try? NoteCapture.load(NoteRecorder.folder(root, record.id)))?.state == .interrupted { interrupted.insert(record.id) }
        }
        return Recorded(records: records, texts: texts, unreadable: unreadable, interrupted: interrupted)
    }
    static func searchText(_ library: NoteLibrary, _ id: UUID) -> String {
        if let data = try? library.readNotes(id), let notes = try? JSONDecoder().decode(NoteDocument.self, from: data) {
            return notes.sections.flatMap(\.items).map(\.text).joined(separator: "\n")
        }
        if let data = try? library.readTranscript(id), let transcript = try? JSONDecoder().decode(NoteTranscript.self, from: data) {
            return transcript.lines.map(\.text).joined(separator: "\n")
        }
        return ""
    }
    static func unreadableNotice(_ count: Int) -> String? {
        count == 0 ? nil : count == 1 ? "1 recording couldn't be read" : "\(count) recordings couldn't be read"
    }
    /// S4: a long recording's first part and its part number.
    static func firstPart(_ record: NoteRecord, among records: [UUID: NoteRecord]) -> (NoteRecord, part: Int) {
        var first = record, part = 1, seen: Set<UUID> = [record.id]
        while let previous = first.continues.flatMap({ records[$0] }), seen.insert(previous.id).inserted { first = previous; part += 1 }
        return (first, part)
    }
    /// S4: part 2 onwards of a long recording carries the first part's title, so the parts read as one.
    static func title(_ record: NoteRecord, among records: [UUID: NoteRecord]) -> String {
        let (first, part) = firstPart(record, among: records)
        let title = first.title.isEmpty ? "Untitled note" : first.title
        return part == 1 ? title : "\(title), part \(part)"
    }
    static func items(notes: [Note], records: [NoteRecord], texts: [UUID: String] = [:], interrupted: Set<UUID> = []) -> [NotesHomeItem] {
        let text = notes.map { note in
            let first = note.text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            return NotesHomeItem(id: note.id, date: note.date, title: first.isEmpty ? "Empty note" : String(first.prefix(60)), text: note.text, length: nil, note: note)
        }
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func date(_ record: NoteRecord) -> Date { Date(timeIntervalSince1970: Double(record.created) / 1_000_000_000) }
        let recorded = records.map { record in
            let (first, part) = firstPart(record, among: byID)
            return NotesHomeItem(id: record.id, date: date(record), title: title(record, among: byID), text: texts[record.id] ?? "",
                                 length: length(ms: record.durationMs), note: nil, record: record, interrupted: interrupted.contains(record.id),
                                 anchor: date(first), chain: first.id, part: part)
        }
        // Newest first; the parts of one recording stay together, in order, where the first part sorts.
        return (text + recorded).sorted {
            let a = $0.anchor ?? $0.date, b = $1.anchor ?? $1.date
            if a != b { return a > b }
            let x = ($0.chain ?? $0.id).uuidString, y = ($1.chain ?? $1.id).uuidString
            return x != y ? x < y : $0.part < $1.part
        }
    }
    /// Day sections, newest first. A linked part is listed under its first part's day, right after it.
    static func groups(_ items: [NotesHomeItem], calendar: Calendar = .current) -> [(Date, [NotesHomeItem])] {
        Dictionary(grouping: items) { calendar.startOfDay(for: $0.anchor ?? $0.date) }.sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }
    /// Where a recorded note stands, when it is not simply ready. "Transcribing…" only while a worker is on it.
    static func status(_ item: NotesHomeItem, active: UUID?) -> String? {
        guard let record = item.record else { return nil }
        switch record.status {
        case .failed: return record.failure
        case .transcribing, .writing: return active == record.id ? "Transcribing…" : "Finishes when you open Parla."
        case .recording, .saved, .ready: return item.interrupted ? NoteRecorder.closedEarly : nil
        }
    }
    static func filter(_ items: [NotesHomeItem], _ search: String) -> [NotesHomeItem] {
        search.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(search) || $0.text.localizedCaseInsensitiveContains(search) }
    }
    static func length(ms: Int64) -> String {
        let seconds = Int(ms / 1000)
        if seconds < 60 { return "\(seconds) sec" }
        if seconds < 3600 { return "\(seconds / 60) min" }
        return seconds % 3600 < 60 ? "\(seconds / 3600) h" : "\(seconds / 3600) h \(seconds % 3600 / 60) min"
    }
    /// Today, Yesterday, the weekday within the last week, then the date (as on the Mac).
    static func dayLabel(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day ?? 7
        return days < 7 ? day.formatted(.dateTime.weekday(.wide)) : day.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Press on the record button. Capture starts on touch-down so no words are lost; the release decides
/// whether it was a tap (keep recording until a second tap) or a hold (save on release).
struct RecordPress: Equatable {
    static let holdThreshold: TimeInterval = 0.35
    enum Phase: Equatable { case idle, pressed(Date), tapRecording(Date), stopping(Date) }
    /// `record`: the press was a tap, so the dictation begun on touch-down gives way to a long note recording.
    enum Action: Equatable { case none, start(DeliveryDestination), stop, cancel, record }
    private(set) var phase = Phase.idle

    static func isHold(_ duration: TimeInterval) -> Bool { duration >= holdThreshold }
    var started: Date? {
        switch phase {
        case .idle: nil
        case .pressed(let s), .tapRecording(let s), .stopping(let s): s
        }
    }
    /// A note dictation the shortcut started, waiting for the tap that stops it.
    var tapMode: Bool {
        switch phase { case .tapRecording, .stopping: true; case .idle, .pressed: false }
    }
    func holding(at now: Date) -> Bool {
        if case .pressed(let s) = phase { return Self.isHold(now.timeIntervalSince(s)) }
        return false
    }
    mutating func down(at now: Date, blocked: Bool) -> Action {
        switch phase {
        case .idle:
            guard !blocked else { return .none }
            phase = .pressed(now); return .start(.note)
        case .tapRecording(let s): phase = .stopping(s); return .none
        case .pressed, .stopping: return .none
        }
    }
    mutating func up(at now: Date, inside: Bool) -> Action {
        switch phase {
        case .pressed(let s):
            if !inside { phase = .idle; return .cancel }
            phase = .idle
            return Self.isHold(now.timeIntervalSince(s)) ? .stop : .record
        case .stopping(let s):
            if inside { phase = .idle; return .stop }
            phase = .tapRecording(s); return .none
        case .idle, .tapRecording: return .none
        }
    }
    mutating func reset() { phase = .idle }
    /// A note dictation started elsewhere (the shortcut) is stopped by the next tap here.
    mutating func adopt(at now: Date) { if phase == .idle { phase = .tapRecording(now) } }
}

struct NotesHomeView: View {
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var coordinator: DictationCoordinator
    @ObservedObject private var notes = DictationCoordinator.shared.notes
    @ObservedObject private var processor = DictationCoordinator.shared.processor
    @State private var acknowledging = false
    @State private var search = ""
    @State private var recorded = NotesHome.Recorded()
    @State private var editing: Note?
    @State private var deleting: Note?
    @State private var deletingRecord: UUID?
    @State private var press = RecordPress()
    @State private var outside = false
    static let live = Color(red: 0.933, green: 0.416, blue: 0.416)

    var items: [NotesHomeItem] {
        NotesHome.filter(NotesHome.items(notes: store.library.notes, records: recorded.records, texts: recorded.texts, interrupted: recorded.interrupted), search)
    }
    var groups: [(Date, [NotesHomeItem])] { NotesHome.groups(items) }
    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Notes").font(.system(size: 30, weight: .bold)).tracking(-0.6)
                    Spacer()
                    Button { editing = Note() } label: { Image(systemName: "square.and.pencil").font(.title3).frame(width: 44, height: 44) }
                        .buttonStyle(.plain).accessibilityLabel("New text note")
                }
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search)
                }.font(.system(size: 15)).padding(.horizontal, 10).padding(.vertical, 8).background(Color.ink.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 10))
            }.listRowSeparator(.hidden).listRowBackground(Color.clear)
            // Ordinary dictation (shortcuts, the keyboard's app hand-off) lands here on the default route.
            if !coordinator.lastResult.isEmpty {
                LastResultCard(text: coordinator.lastResult).listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
            if !notes.recording, let notice = notes.notice {
                Text(notice).font(.system(size: 12.5)).foregroundStyle(.secondary).listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
            if let notice = NotesHome.unreadableNotice(recorded.unreadable) {
                Text(notice).font(.system(size: 12.5)).foregroundStyle(.secondary).listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
            if items.isEmpty && (recorded.unreadable == 0 || !search.isEmpty) {
                Text(search.isEmpty ? "No notes yet. Tap the button and start talking." : "No matches.")
                    .font(.system(size: 15)).foregroundStyle(.secondary).listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
            ForEach(groups, id: \.0) { day, rows in
                Section {
                    ForEach(rows) { row($0) }
                } header: {
                    Text(NotesHome.dayLabel(day)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.secondary).textCase(nil)
                }
            }
            Color.clear.frame(height: 150).listRowSeparator(.hidden).listRowBackground(Color.clear)
        }.listStyle(.plain).scrollContentBackground(.hidden).scrollDismissesKeyboard(.immediately)
            .overlay(alignment: .bottom) { dock }
            .navigationTitle("Notes") // the back button on a note
            .navigationDestination(for: RecordedNote.self) { NoteDetailView(id: $0.id) }
            .sheet(item: $editing) { NoteEditor(note: $0) }
            .confirmationDialog("Delete this note?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let deleting { do { try store.mutate { $0.notes.removeAll { $0.id == deleting.id } } } catch { store.error = error.localizedDescription } }; deleting = nil }
            }
            .confirmationDialog("Delete this note and its recording? This can't be undone.", isPresented: Binding(get: { deletingRecord != nil }, set: { if !$0 { deletingRecord = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let id = deletingRecord {
                        Task {
                            do { try await processor.delete(id) } catch { store.error = "Couldn't delete the note. Try again." }
                            await loadRecords()
                        }
                    }
                    deletingRecord = nil
                }
            }
            .task(id: "\(coordinator.busy) \(notes.current?.uuidString ?? "") \(processor.pending)") { await loadRecords() }
            .fullScreenCover(isPresented: .constant(notes.recording)) { NoteRecordingView(notes: notes, processor: processor, input: coordinator.inputName) }
            .alert("Record a note?", isPresented: $acknowledging) {
                Button("Record") {
                    coordinator.settings.update { $0.notesAcknowledgedAt = Date() }
                    Task { await coordinator.startNote() }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Everyone in this meeting knows it's being recorded.") }
            // The take can end without a release: the five-minute cap, an interruption, the Live Activity.
            .onChange(of: coordinator.busy) { _, busy in if !busy { press.reset() } }
            .onChange(of: coordinator.recording, initial: true) { _, recording in
                if recording && coordinator.session?.destination == .note { press.adopt(at: .now) }
                else if !recording && !coordinator.isStarting { press.reset() }
            }
    }
    @ViewBuilder func row(_ item: NotesHomeItem) -> some View {
        let label = VStack(alignment: .leading, spacing: 1) {
            Text(item.title).font(.system(size: 15.5, weight: .medium)).lineLimit(1)
            HStack(spacing: 10) {
                Text(item.date, style: .time)
                if let length = item.length { Text(length) }
            }.font(.system(size: 12.5)).foregroundStyle(.secondary).monospacedDigit()
            if let status = status(item) { Text(status).font(.system(size: 12.5)).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        Group {
            if let note = item.note {
                Button { editing = note } label: { label }.buttonStyle(.plain)
                    .swipeActions { Button("Delete", role: .destructive) { deleting = note } }
                    .contextMenu {
                        ShareLink(item: note.text)
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = note }
                    }
            } else if let record = item.record {
                NavigationLink(value: RecordedNote(id: record.id)) { label }.buttonStyle(.plain)
                    .swipeActions { if deletable(record) { Button("Delete", role: .destructive) { deletingRecord = record.id } } }
                    .contextMenu {
                        ShareLink(item: NoteShare(root: store.root, id: record.id), preview: SharePreview(item.title))
                        if deletable(record) { Button("Delete", systemImage: "trash", role: .destructive) { deletingRecord = record.id } }
                    }
            }
        }.listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 9, leading: 18, bottom: 9, trailing: 18))
    }
    /// Not while it records or a worker needs its chunks (as on the note screen).
    func deletable(_ record: NoteRecord) -> Bool {
        (record.status == .ready || record.status == .failed) && notes.current != record.id && processor.active != record.id && !processor.pending.contains(record.id)
    }
    func status(_ item: NotesHomeItem) -> String? { NotesHome.status(item, active: processor.active) }
    var dock: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let holding = press.holding(at: context.date)
            let active = press.phase != .idle && coordinator.session?.destination == .note && coordinator.busy
            VStack(spacing: 0) {
                if active, let started = press.started {
                    Text(Duration.seconds(context.date.timeIntervalSince(started)), format: .time(pattern: .minuteSecond))
                        .font(.system(size: 22, weight: .light)).monospacedDigit().padding(.bottom, 10)
                }
                ZStack {
                    Circle().fill(active ? Self.live : Color.ink).shadow(color: .black.opacity(0.28), radius: 10, y: 8)
                    if active && press.tapMode { Image(systemName: "stop.fill").font(.system(size: 24)).foregroundStyle(Color.ink) }
                    else { Image("ParlaLogo").renderingMode(.template).resizable().scaledToFit().frame(height: 34).foregroundStyle(.white) }
                }.frame(width: 74, height: 74).scaleEffect(holding ? (outside ? 1 : 1.18) : 1).animation(.spring(duration: 0.25), value: holding)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            outside = !Self.hitArea.contains(value.location)
                            if value.translation == .zero { perform(press.down(at: .now, blocked: blocked)) }
                        }
                        .onEnded { value in outside = false; perform(press.up(at: .now, inside: Self.hitArea.contains(value.location))) })
                    .accessibilityElement().accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Record a note")
                    .accessibilityHint("Double-tap to start. Double-tap and hold for a quick thought.")
                    .accessibilityAction { tap() }
                Group {
                    if holding { Text(outside ? "Release to cancel" : "Release to save") }
                    else if active && press.tapMode { Text("Tap to stop") }
                    else { Text("Tap to record") }
                }.font(.system(size: 13.5, weight: .semibold)).padding(.top, 9)
                Text(active && press.tapMode ? " " : "Hold for a quick thought").font(.system(size: 12.5)).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).padding(.top, 34).padding(.bottom, 12)
                .background(LinearGradient(stops: [.init(color: Color.paper.opacity(0), location: 0), .init(color: Color.paper, location: 0.34)], startPoint: .top, endPoint: .bottom))
        }
    }
    /// The 74 pt button plus finger slop; leaving it before release cancels.
    static let hitArea = CGRect(x: 0, y: 0, width: 74, height: 74).insetBy(dx: -24, dy: -24)
    var blocked: Bool { coordinator.busy || coordinator.session?.phase == .requested || notes.recording }
    func tap() {
        perform(press.down(at: .now, blocked: blocked))
        perform(press.up(at: .now, inside: true))
    }
    func perform(_ action: RecordPress.Action) {
        switch action {
        case .none: return
        case .start(let destination):
            coordinator.start(destination: destination)
            if !coordinator.busy { press.reset() } // refused or failed before capture began
        case .stop:
            // Only discard when nothing was captured yet; a take that is already processing is left alone.
            if coordinator.recording { coordinator.stop() } else if coordinator.isStarting { coordinator.cancel() }
        case .cancel:
            if coordinator.recording || coordinator.isStarting { coordinator.cancel() }
        case .record:
            Task {
                await coordinator.yieldToNote()
                // S1: ask once, the first time; afterwards the recording screen and Live Activity are the notice.
                if coordinator.settings.current.notesAcknowledgedAt == nil { acknowledging = true } else { await coordinator.startNote() }
            }
        }
    }
    func loadRecords() async {
        let root = store.root
        await processor.removeExpiredAudio() // S2, under each note's claim
        // ponytail: a superseded scan finishes but never publishes; forward cancellation into scan if large libraries make the wasted work matter.
        do {
            let result = try await Task.detached(priority: .userInitiated) { try NotesHome.scan(root: root) }.value
            if !Task.isCancelled { recorded = result }
        } catch { if !Task.isCancelled { store.error = error.localizedDescription } }
    }
}

/// A recorded note's Markdown, read from disk only when the share sheet asks for it.
struct NoteShare: Transferable, Sendable {
    let root: URL, id: UUID
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .utf8PlainText) { share in Data(try await NoteDetailModel.markdown(root: share.root, id: share.id).utf8) }
    }
}

/// While a note records: dark, the time, live level, the last two lines heard, Pause or Resume, and Stop.
struct NoteRecordingView: View {
    @ObservedObject var notes: NoteRecorder
    @ObservedObject var processor: NoteProcessor
    let input: String
    private static let grey = Color(red: 0.651, green: 0.651, blue: 0.635)
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let now = notes.pausedAt ?? context.date, userPaused = notes.pausedAt != nil, tint = userPaused ? NoteDetailView.warn : NotesHomeView.live
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Circle().fill(tint).frame(width: 8, height: 8)
                    Text(userPaused ? "Paused" : notes.paused ? NoteRecorder.pausedByCall : "Recording")
                }.font(.system(size: 13.5, weight: .semibold)).foregroundStyle(tint)
                Text(Duration.seconds(now.timeIntervalSince(notes.started ?? now)), format: .time(pattern: .minuteSecond))
                    .font(.system(size: 62, weight: .ultraLight)).monospacedDigit().padding(.top, 8)
                Text(input).font(.system(size: 12.5)).foregroundStyle(Self.grey)
                bars(at: now).frame(height: 74).padding(.vertical, 24).accessibilityHidden(true)
                heard.frame(maxWidth: .infinity, alignment: .leading)
                Spacer()
                if let notice = notes.notice, notice != NoteRecorder.pausedByCall { // the label already says that one
                    Text(notice).font(.system(size: 12.5)).foregroundStyle(Self.grey).multilineTextAlignment(.center).padding(.bottom, 10)
                }
                Label { Text(userPaused ? "Saved so far. The microphone is off." : "Saved on this iPhone as you speak") } icon: { Image(systemName: "checkmark").foregroundStyle(Color(red: 0.435, green: 0.812, blue: 0.561)) }
                    .font(.system(size: 12.5)).foregroundStyle(Self.grey)
                HStack(spacing: 44) {
                    // One button for both, so VoiceOver stays on it when it changes.
                    control(notes.paused ? "Resume" : "Pause", icon: notes.paused ? "mic.fill" : "pause.fill", color: .white,
                            label: notes.paused ? "Resume recording" : "Pause recording") { notes.paused ? notes.resume() : notes.pause() }
                    control("Stop", icon: "stop.fill", color: NotesHomeView.live, label: "Stop and save") { notes.stop() }
                }.padding(.top, 18)
            }.padding(EdgeInsets(top: 22, leading: 22, bottom: 34, trailing: 22))
        }.foregroundStyle(.white).background(Color.ink.ignoresSafeArea())
        .onChange(of: notes.notice) { _, notice in // focus stays on the button, so say why a Resume was refused
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }
    private func control(_ title: String, icon: String, color: Color, label: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 7) {
            Button(action: action) {
                Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Color.ink)
                    .frame(width: 74, height: 74).background(color, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel(label)
            Text(title).font(.system(size: 11.5)).accessibilityHidden(true)
        }
    }
    /// Level bars that breathe out of step; flat while paused.
    func bars(at date: Date) -> some View {
        let level = notes.paused ? 0 : min(1, CGFloat(notes.level) * 8), t = date.timeIntervalSinceReferenceDate
        return HStack(spacing: 3) {
            ForEach(0..<34, id: \.self) { i in
                let shape = 0.2 + abs(sin(Double(i) * 1.7) * 0.48 + sin(Double(i) * 0.37) * 0.32)
                let breath = 0.7 + 0.3 * sin(t * 6 + Double(i * 37 % 100) / 16)
                Capsule().fill(.white).frame(width: 3, height: max(3, 74 * min(1, shape) * (0.15 + 0.85 * level) * breath))
            }
        }
    }
    var heard: some View {
        let lines = processor.lines(for: notes.current), older = lines.dropLast().joined(separator: " ")
        return Text("\(Text(older).foregroundStyle(Color(red: 0.467, green: 0.467, blue: 0.435)))\(older.isEmpty ? "" : " ")\(lines.last ?? "")")
            .font(.system(size: 18, design: .serif)).lineSpacing(4)
    }
}
