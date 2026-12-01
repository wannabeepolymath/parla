import SwiftUI
import ParlaCore

/// One row of the home list: a text `Note` (opens in `NoteEditor`) or a recorded note from `NoteLibrary`.
struct NotesHomeItem: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let title: String
    let text: String
    let length: String?
    let note: Note?
}

enum NotesHome {
    /// Recorded notes plus the text search reads for each (generated note items, else the transcript).
    struct Recorded: Equatable, Sendable {
        var records: [NoteRecord] = []
        var texts: [UUID: String] = [:]
        var unreadable = 0
    }
    /// Reads the whole library from disk; call off the main actor.
    static func scan(root: URL) throws -> Recorded {
        let library = NoteLibrary(root: root, legacyRecordingRoot: nil)
        let (records, unreadable) = try library.list()
        var texts: [UUID: String] = [:]
        for record in records { texts[record.id] = searchText(library, record.id) }
        return Recorded(records: records, texts: texts, unreadable: unreadable)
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
    static func items(notes: [Note], records: [NoteRecord], texts: [UUID: String] = [:]) -> [NotesHomeItem] {
        let text = notes.map { note in
            let first = note.text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            return NotesHomeItem(id: note.id, date: note.date, title: first.isEmpty ? "Empty note" : String(first.prefix(60)), text: note.text, length: nil, note: note)
        }
        let recorded = records.map { record in
            NotesHomeItem(id: record.id, date: Date(timeIntervalSince1970: Double(record.created) / 1_000_000_000),
                          title: record.title.isEmpty ? "Untitled note" : record.title, text: texts[record.id] ?? "", length: length(ms: record.durationMs), note: nil)
        }
        return (text + recorded).sorted { $0.date > $1.date }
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
    enum Action: Equatable { case none, start(DeliveryDestination), stop, cancel }
    private(set) var phase = Phase.idle

    static func isHold(_ duration: TimeInterval) -> Bool { duration >= holdThreshold }
    var started: Date? {
        switch phase {
        case .idle: nil
        case .pressed(let s), .tapRecording(let s), .stopping(let s): s
        }
    }
    /// Recording after a short press, waiting for the second tap.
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
            if Self.isHold(now.timeIntervalSince(s)) { phase = .idle; return .stop }
            phase = .tapRecording(s); return .none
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
    @State private var search = ""
    @State private var recorded = NotesHome.Recorded()
    @State private var editing: Note?
    @State private var deleting: Note?
    @State private var press = RecordPress()
    @State private var outside = false
    static let live = Color(red: 0.933, green: 0.416, blue: 0.416)

    var items: [NotesHomeItem] { NotesHome.filter(NotesHome.items(notes: store.library.notes, records: recorded.records, texts: recorded.texts), search) }
    var groups: [(Date, [NotesHomeItem])] {
        Dictionary(grouping: items) { Calendar.current.startOfDay(for: $0.date) }.sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }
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
            .sheet(item: $editing) { NoteEditor(note: $0) }
            .confirmationDialog("Delete this note?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let deleting { do { try store.mutate { $0.notes.removeAll { $0.id == deleting.id } } } catch { store.error = error.localizedDescription } }; deleting = nil }
            }
            .task(id: coordinator.busy) { await loadRecords() }
            // The take can end without a release: the five-minute cap, an interruption, the Live Activity.
            .onChange(of: coordinator.busy) { _, busy in if !busy { press.reset() } }
            .onChange(of: coordinator.recording, initial: true) { _, recording in
                if recording && coordinator.session?.destination == .note { press.adopt(at: .now) }
                else if !recording && !coordinator.isStarting { press.reset() }
            }
    }
    func row(_ item: NotesHomeItem) -> some View {
        Button { editing = item.note } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.system(size: 15.5, weight: .medium)).lineLimit(1)
                HStack(spacing: 10) {
                    Text(item.date, style: .time)
                    if let length = item.length { Text(length) }
                }.font(.system(size: 12.5)).foregroundStyle(.secondary).monospacedDigit()
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(item.note == nil)
            // ponytail: recorded notes open, share and delete in lane 11, which owns the note screen and its store.
            .listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 9, leading: 18, bottom: 9, trailing: 18))
            .swipeActions { if let note = item.note { Button("Delete", role: .destructive) { deleting = note } } }
            .contextMenu {
                if let note = item.note {
                    ShareLink(item: note.text)
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = note }
                }
            }
    }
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
                            if value.translation == .zero { perform(press.down(at: .now, blocked: coordinator.busy || coordinator.session?.phase == .requested)) }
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
    func tap() {
        perform(press.down(at: .now, blocked: coordinator.busy || coordinator.session?.phase == .requested))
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
        }
    }
    func loadRecords() async {
        let root = store.root
        // ponytail: a superseded scan finishes but never publishes; forward cancellation into scan if large libraries make the wasted work matter.
        do {
            let result = try await Task.detached(priority: .userInitiated) { try NotesHome.scan(root: root) }.value
            if !Task.isCancelled { recorded = result }
        } catch { if !Task.isCancelled { store.error = error.localizedDescription } }
    }
}
