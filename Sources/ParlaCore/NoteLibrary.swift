import Foundation

/// One note's `note.json`. Field names are shared with iOS and Android (`fixtures/notes-v1.json`).
public struct NoteRecord: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case recording, saved, transcribing, writing, ready, failed }
    public struct Source: Codable, Equatable, Sendable {
        public let label: String
        public let kind: String // "microphone" | "application"
        public init(label: String, kind: String) { self.label = label; self.kind = kind }
    }
    public let id: UUID
    public let created: Int64            // wall clock, nanoseconds since 1970
    public var title: String             // "" until the first notes pass names it
    public var titleEdited: Bool
    public var durationMs: Int64
    public var sources: [Source]
    public var kind: String              // lane 06 id; "" until known
    public var kindChosen: String?       // set when the user picks a kind
    public var status: Status
    public var failure: String?          // short user-facing reason when status == .failed
    public var failedStep: String?       // "transcript" | "notes"; what Retry re-runs
    public var route: String             // "onDevice" | "provider" | "off"
    public var continues: UUID?          // previous part of a long recording
    public var checked: [String]         // ids of ticked task items
    public var audioKept: Bool           // Mac: a copy of the ledger's keep flag, which wins. Phones: the flag itself
    public var audioExpires: Int64?      // wall clock ns; nil when kept or already gone
    public var legacyRecording: Bool
    public var schema: Int               // 1

    public init(id: UUID, created: Int64, sources: [Source], status: Status, route: String, audioKept: Bool,
                title: String = "", titleEdited: Bool = false, durationMs: Int64 = 0, kind: String = "",
                kindChosen: String? = nil, failure: String? = nil, failedStep: String? = nil, continues: UUID? = nil,
                checked: [String] = [], audioExpires: Int64? = nil, legacyRecording: Bool = false, schema: Int = 1) {
        self.id = id; self.created = created; self.title = title; self.titleEdited = titleEdited
        self.durationMs = durationMs; self.sources = sources; self.kind = kind; self.kindChosen = kindChosen
        self.status = status; self.failure = failure; self.failedStep = failedStep; self.route = route
        self.continues = continues; self.checked = checked; self.audioKept = audioKept
        self.audioExpires = audioExpires; self.legacyRecording = legacyRecording; self.schema = schema
    }
}

/// Folder-per-note store: `<root>/notes/<id>/` holds `note.json`, `transcript.json`, `notes.json`
/// and the recording store's `recording/`. Nothing here ever writes inside `recording/`.
public struct NoteLibrary: Sendable {
    public enum Failure: Error, Equatable { case missing, tooLarge, unreadable, exists }
    public static let recordBytes = 65_536, transcriptBytes = 2_097_152, notesBytes = 524_288

    private let notes: URL
    private let legacyRecordingRoot: URL?

    public init(root: URL, legacyRecordingRoot: URL?) {
        notes = root.appendingPathComponent("notes", isDirectory: true)
        self.legacyRecordingRoot = legacyRecordingRoot
    }

    public func create(_ record: NoteRecord) throws {
        let folder = folder(record.id)
        if FileManager.default.fileExists(atPath: folder.path) { throw Failure.exists }
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do { try save(record) } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }

    // ponytail: a directory scan is fine to about a thousand notes; add an index when listing is measurably slow.
    public func list() throws -> (notes: [NoteRecord], unreadable: Int) {
        guard FileManager.default.fileExists(atPath: notes.path) else { return ([], 0) }
        // Dot entries (.DS_Store and the like, which macOS creates) are skipped on purpose, not counted unreadable.
        let folders = try FileManager.default.contentsOfDirectory(at: notes, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") }
        var found: [NoteRecord] = [], unreadable = 0
        for folder in folders {
            if let id = UUID(uuidString: folder.lastPathComponent), let record = try? load(id, from: folder) {
                found.append(record)
            } else { unreadable += 1 }
        }
        return (found.sorted { ($0.created, $0.id.uuidString) > ($1.created, $1.id.uuidString) }, unreadable)
    }

    public func load(_ id: UUID) throws -> NoteRecord { try load(id, from: folder(id)) }

    private func load(_ id: UUID, from folder: URL) throws -> NoteRecord {
        guard let data = try read(folder.appendingPathComponent("note.json"), cap: Self.recordBytes) else { throw Failure.missing }
        guard let record = try? JSONDecoder().decode(NoteRecord.self, from: data), record.id == id else { throw Failure.unreadable }
        return record
    }

    @discardableResult public func update(_ id: UUID, _ change: (inout NoteRecord) -> Void) throws -> NoteRecord {
        let old = try load(id)
        var new = old
        change(&new)
        new = NoteRecord(id: old.id, created: old.created, sources: new.sources, status: new.status, route: new.route,
                         audioKept: new.audioKept, title: new.title, titleEdited: new.titleEdited, durationMs: new.durationMs,
                         kind: new.kind, kindChosen: new.kindChosen, failure: new.failure, failedStep: new.failedStep,
                         continues: new.continues, checked: new.checked, audioExpires: new.audioExpires,
                         legacyRecording: new.legacyRecording, schema: old.schema)
        try save(new)
        return new
    }

    public func recordingRoot(_ id: UUID) throws -> URL {
        guard try load(id).legacyRecording else { return folder(id).appendingPathComponent("recording", isDirectory: true) }
        guard let legacyRecordingRoot else { throw Failure.missing }
        return legacyRecordingRoot
    }

    public func readTranscript(_ id: UUID) throws -> Data? { try readFile(id, "transcript.json", cap: Self.transcriptBytes) }
    public func writeTranscript(_ id: UUID, _ data: Data) throws { try writeFile(id, "transcript.json", data, cap: Self.transcriptBytes) }
    public func readNotes(_ id: UUID) throws -> Data? {
        try Self.notesLock.withLock {
            try settleNotes(existingFolder(id))
            return try readFile(id, "notes.json", cap: Self.notesBytes)
        }
    }

    // ponytail: one global lock for every notes read, write, restore and settle; per-note locks if contention ever matters.
    // Cross-process access is out of scope: one app process owns the library.
    private static let notesLock = NSLock()

    /// `keepPrevious` is true on a kind switch and over edited notes: the old file becomes `notes.previous.json`.
    /// Steps: stage `notes.next.json`, hard-link the current file as `notes.old.json`, rename next over current
    /// (the commit), rename old over previous. Every crash or failure state is told apart by which files exist
    /// (see `settleNotes`), and `notes.json` is never missing.
    public func writeNotes(_ id: UUID, _ data: Data, keepPrevious: Bool) throws {
        guard data.count <= Self.notesBytes else { throw Failure.tooLarge }
        try Self.notesLock.withLock { try writeNotesLocked(id, data, keepPrevious: keepPrevious) }
    }

    /// Saves edited notes over `opened`, the exact bytes the editor read; false when the file holds anything else. The
    /// compare and the replace share one lock, so a newer write is never lost between them.
    public func replaceNotes(_ id: UUID, opened: Data, with data: Data) throws -> Bool {
        guard data.count <= Self.notesBytes else { throw Failure.tooLarge }
        return try Self.notesLock.withLock {
            try settleNotes(existingFolder(id))
            guard try readFile(id, "notes.json", cap: Self.notesBytes) == opened else { return false }
            try writeNotesLocked(id, data, keepPrevious: false)
            return true
        }
    }

    /// Whether a person edited the current notes, and the copy kept for "Restore previous".
    public func editedNotes(_ id: UUID) throws -> (current: Bool, previous: Bool) {
        try Self.notesLock.withLock {
            try settleNotes(existingFolder(id))
            func edited(_ name: String) throws -> Bool {
                try readFile(id, name, cap: Self.notesBytes).flatMap { try? JSONDecoder().decode(NoteDocument.self, from: $0) }?.edited == true
            }
            return (try edited("notes.json"), try edited("notes.previous.json"))
        }
    }

    private func writeNotesLocked(_ id: UUID, _ data: Data, keepPrevious: Bool) throws {
        let folder = try existingFolder(id)
        try settleNotes(folder)
        let current = folder.appendingPathComponent("notes.json")
        guard keepPrevious, FileManager.default.fileExists(atPath: current.path) else { return try data.write(to: current, options: .atomic) }
        let next = folder.appendingPathComponent("notes.next.json"), old = folder.appendingPathComponent("notes.old.json")
        let previous = folder.appendingPathComponent("notes.previous.json")
        try data.write(to: next, options: .atomic)
        guard link(current.path, old.path) == 0, rename(next.path, current.path) == 0 else {
            let error = Self.posixError()
            try? FileManager.default.removeItem(at: old)
            // Keep next while old survives: old + next is the pre-commit marker settleNotes relies on.
            if !FileManager.default.fileExists(atPath: old.path) { try? FileManager.default.removeItem(at: next) }
            throw error
        }
        guard rename(old.path, previous.path) == 0 else {
            let error = Self.posixError()
            _ = rename(old.path, current.path) // roll back; if this fails too, settleNotes finishes the switch later
            throw error
        }
    }

    /// Finishes or undoes an interrupted `writeNotes(keepPrevious: true)`.
    private func settleNotes(_ folder: URL) throws {
        let fm = FileManager.default
        let current = folder.appendingPathComponent("notes.json"), next = folder.appendingPathComponent("notes.next.json")
        let old = folder.appendingPathComponent("notes.old.json"), previous = folder.appendingPathComponent("notes.previous.json")
        if fm.fileExists(atPath: old.path) {
            if fm.fileExists(atPath: next.path) { try fm.removeItem(at: old) } // stopped before the commit: old is a second link to current
            else if rename(old.path, previous.path) != 0 { throw Self.posixError() } // committed: finish the backup
        }
        guard fm.fileExists(atPath: next.path) else { return }
        if fm.fileExists(atPath: current.path) { try fm.removeItem(at: next) } // never committed
        else if rename(next.path, current.path) != 0 { throw Self.posixError() }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// Swaps `notes.json` and `notes.previous.json`; false when there is no previous file.
    public func restorePreviousNotes(_ id: UUID) throws -> Bool {
        try Self.notesLock.withLock { try restorePreviousNotesLocked(id) }
    }

    private func restorePreviousNotesLocked(_ id: UUID) throws -> Bool {
        let folder = try existingFolder(id)
        try settleNotes(folder)
        let current = folder.appendingPathComponent("notes.json"), previous = folder.appendingPathComponent("notes.previous.json")
        guard FileManager.default.fileExists(atPath: previous.path) else { return false }
        guard FileManager.default.fileExists(atPath: current.path) else {
            try FileManager.default.moveItem(at: previous, to: current)
            return true
        }
        guard renamex_np(current.path, previous.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure.unreadable }
        return true
    }

    /// "Restore previous" (lane 06), single-use: `notes.previous.json` replaces `notes.json` in one rename, so the
    /// previous file is gone afterwards and a crash leaves one whole state. False when there is no previous file.
    public func takePreviousNotes(_ id: UUID) throws -> Bool {
        try Self.notesLock.withLock {
            let folder = try existingFolder(id)
            try settleNotes(folder)
            let previous = folder.appendingPathComponent("notes.previous.json")
            guard FileManager.default.fileExists(atPath: previous.path) else { return false }
            guard rename(previous.path, folder.appendingPathComponent("notes.json").path) == 0 else { throw Self.posixError() }
            return true
        }
    }

    /// Whether "Restore previous" has a file to restore.
    public func hasPreviousNotes(_ id: UUID) throws -> Bool {
        try Self.notesLock.withLock {
            let folder = try existingFolder(id)
            try settleNotes(folder)
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.previous.json").path)
        }
    }

    /// The caller must already have finished the recording store's own delete. A legacy note removes only its folder.
    public func remove(_ id: UUID) throws {
        try FileManager.default.removeItem(at: existingFolder(id))
    }

    private func folder(_ id: UUID) -> URL { notes.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func existingFolder(_ id: UUID) throws -> URL {
        let folder = folder(id)
        guard FileManager.default.fileExists(atPath: folder.path) else { throw Failure.missing }
        return folder
    }

    private func save(_ record: NoteRecord) throws {
        try writeFile(record.id, "note.json", JSONEncoder().encode(record), cap: Self.recordBytes)
    }

    private func readFile(_ id: UUID, _ name: String, cap: Int) throws -> Data? {
        try read(existingFolder(id).appendingPathComponent(name), cap: cap)
    }

    private func writeFile(_ id: UUID, _ name: String, _ data: Data, cap: Int) throws {
        guard data.count <= cap else { throw Failure.tooLarge }
        try data.write(to: existingFolder(id).appendingPathComponent(name), options: .atomic)
    }

    /// nil when the file does not exist; reads at most `cap + 1` bytes.
    private func read(_ file: URL, cap: Int) throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw Failure.unreadable }
        defer { try? handle.close() }
        let data: Data
        do { data = try handle.read(upToCount: cap + 1) ?? Data() } catch { throw Failure.unreadable }
        guard data.count <= cap else { throw Failure.tooLarge }
        return data
    }
}
