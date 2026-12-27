import XCTest
@testable import ParlaCore

final class NoteLibraryTests: XCTestCase {
    private var directory: URL!
    private var library: NoteLibrary!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("parla-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try recordTestFixture(directory, "created")
        library = NoteLibrary(root: directory, legacyRecordingRoot: nil)
    }
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
        try recordTestFixture(directory, "removed")
    }

    private func record(created: Int64 = 1, legacy: Bool = false) -> NoteRecord {
        NoteRecord(id: UUID(), created: created, sources: [.init(label: "You", kind: "microphone")],
                   status: .recording, route: "onDevice", audioKept: true, legacyRecording: legacy)
    }

    func testCreateThenListReturnsNewestFirst() throws {
        let records = [record(created: 10), record(created: 20), record(created: 30)]
        for item in records { try library.create(item) }
        let listed = try library.list()
        XCTAssertEqual(listed.notes.map(\.id), records.reversed().map(\.id))
        XCTAssertEqual(listed.unreadable, 0)
        let folder = directory.appendingPathComponent("notes/\(records[0].id.uuidString)")
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func testCreateTwiceThrowsExists() throws {
        let item = record()
        try library.create(item)
        XCTAssertThrowsError(try library.create(item)) { XCTAssertEqual($0 as? NoteLibrary.Failure, .exists) }
    }

    func testUpdatePersistsAndKeepsIdentity() throws {
        let item = record(created: 42)
        try library.create(item)
        let updated = try library.update(item.id) { note in
            note.title = "Standup"
            note = NoteRecord(id: UUID(), created: 99, sources: [], status: .ready, route: "off",
                              audioKept: false, title: "Standup", schema: 7)
        }
        XCTAssertEqual(updated.title, "Standup")
        let reloaded = try NoteLibrary(root: directory, legacyRecordingRoot: nil).load(item.id)
        XCTAssertEqual(reloaded, updated)
        XCTAssertEqual(reloaded.id, item.id)
        XCTAssertEqual(reloaded.created, 42)
        XCTAssertEqual(reloaded.schema, 1)
    }

    func testOversizedTranscriptIsRefusedAndOldFileKept() throws {
        let item = record()
        try library.create(item)
        let small = Data(repeating: 1, count: 10)
        try library.writeTranscript(item.id, small)
        XCTAssertThrowsError(try library.writeTranscript(item.id, Data(count: NoteLibrary.transcriptBytes + 1))) {
            XCTAssertEqual($0 as? NoteLibrary.Failure, .tooLarge)
        }
        XCTAssertEqual(try library.readTranscript(item.id), small)
    }

    func testUnreadableFolderIsCountedNotThrown() throws {
        let good = record()
        try library.create(good)
        let bad = directory.appendingPathComponent("notes/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: bad.appendingPathComponent("note.json"))
        let listed = try library.list()
        XCTAssertEqual(listed.notes.map(\.id), [good.id])
        XCTAssertEqual(listed.unreadable, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bad.path))
    }

    func testWriteNotesKeepsPreviousOnlyWhenAskedAndRestoreSwaps() throws {
        let item = record()
        try library.create(item)
        let previous = directory.appendingPathComponent("notes/\(item.id.uuidString)/notes.previous.json")
        let first = Data("first".utf8), second = Data("second".utf8), third = Data("third".utf8)
        XCTAssertFalse(try library.restorePreviousNotes(item.id))
        try library.writeNotes(item.id, first, keepPrevious: false)
        try library.writeNotes(item.id, second, keepPrevious: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        try library.writeNotes(item.id, third, keepPrevious: true)
        XCTAssertEqual(try library.readNotes(item.id), third)
        XCTAssertEqual(try Data(contentsOf: previous), second)
        XCTAssertTrue(try library.restorePreviousNotes(item.id))
        XCTAssertEqual(try library.readNotes(item.id), second)
        XCTAssertEqual(try Data(contentsOf: previous), third)
        XCTAssertThrowsError(try library.writeNotes(item.id, Data(count: NoteLibrary.notesBytes + 1), keepPrevious: true)) {
            XCTAssertEqual($0 as? NoteLibrary.Failure, .tooLarge)
        }
        XCTAssertEqual(try library.readNotes(item.id), second)
        XCTAssertEqual(try Data(contentsOf: previous), third)
    }

    private func notes(_ text: String, edited: Bool? = nil) throws -> Data {
        let task = NoteDocument.Item(type: "task", text: text, owner: "Jo", due: "Friday", lines: [1])
        let document = NoteDocument(kind: "meeting", title: "Launch", sections: [.init(id: "actions", items: [task])],
                                    route: "onDevice", model: "test", generatedAt: 1, dropped: 0, incompleteWindows: [], edited: edited)
        return try JSONEncoder().encode(document)
    }

    func testReplacementSizeAndRecovery() throws {
        let item = record(), id = item.id
        try library.create(item)
        let folder = directory.appendingPathComponent("notes/\(id.uuidString)")
        let old = try notes("Confirm date"), new = try notes("Confirm launch on Friday", edited: true)
        // The only staged file must be recovered before comparing the opened bytes.
        try old.write(to: folder.appendingPathComponent("notes.next.json"))
        XCTAssertTrue(try library.replaceNotes(id, opened: old, with: new))
        XCTAssertThrowsError(try library.replaceNotes(id, opened: new, with: Data(count: NoteLibrary.notesBytes + 1))) {
            XCTAssertEqual($0 as? NoteLibrary.Failure, .tooLarge)
        }
        XCTAssertEqual(try library.readNotes(id), new)
        // A committed switch may still be waiting for the backup rename.
        try new.write(to: folder.appendingPathComponent("notes.old.json"))
        try old.write(to: folder.appendingPathComponent("notes.json"))
        let flags = try library.editedNotes(id)
        XCTAssertFalse(flags.current); XCTAssertTrue(flags.previous)
    }

    func testOnlyOneEditorCanReplaceTheSameBytes() async throws {
        let item = record(), store = try XCTUnwrap(library)
        try store.create(item)
        let opened = try notes("Confirm launch")
        try store.writeNotes(item.id, opened, keepPrevious: false)
        let drafts = try (1...12).map { try notes("Launch on June \($0)", edited: true) }
        let winners = try await withThrowingTaskGroup(of: Data?.self) { group in
            for revised in drafts {
                group.addTask {
                    try store.replaceNotes(item.id, opened: opened, with: revised) ? revised : nil
                }
            }
            var saved: [Data] = []
            for try await result in group { if let result { saved.append(result) } }
            return saved
        }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(try store.readNotes(item.id), winners.first)
    }

    func testEditFlagsReadBothVersionsTogether() async throws {
        let item = record(), store = try XCTUnwrap(library)
        try store.create(item)
        try store.writeNotes(item.id, notes("Confirm date"), keepPrevious: false)
        try store.writeNotes(item.id, notes("Confirm Friday", edited: true), keepPrevious: true)
        let swapping = Task.detached {
            for _ in 0..<100 { _ = try store.restorePreviousNotes(item.id) }
        }
        for _ in 0..<50 {
            let state = try store.editedNotes(item.id)
            XCTAssertNotEqual(state.current, state.previous)
        }
        try await swapping.value
    }

    func testTakePreviousNotesIsSingleUse() throws {
        let item = record()
        try library.create(item)
        XCTAssertFalse(try library.hasPreviousNotes(item.id)); XCTAssertFalse(try library.takePreviousNotes(item.id))
        try library.writeNotes(item.id, Data("old".utf8), keepPrevious: false)
        try library.writeNotes(item.id, Data("new".utf8), keepPrevious: true)
        XCTAssertTrue(try library.hasPreviousNotes(item.id))
        XCTAssertTrue(try library.takePreviousNotes(item.id))
        XCTAssertEqual(try library.readNotes(item.id), Data("old".utf8))
        XCTAssertFalse(try library.hasPreviousNotes(item.id), "the previous file is gone once used")
        XCTAssertFalse(try library.takePreviousNotes(item.id))
        XCTAssertEqual(try library.readNotes(item.id), Data("old".utf8))
    }

    func testFailedNotesReplacementKeepsBothOldFiles() throws {
        let item = record()
        try library.create(item)
        let folder = directory.appendingPathComponent("notes/\(item.id.uuidString)")
        let current = folder.appendingPathComponent("notes.json"), previous = folder.appendingPathComponent("notes.previous.json")
        let first = Data("first".utf8), second = Data("second".utf8)
        try library.writeNotes(item.id, first, keepPrevious: false)
        try library.writeNotes(item.id, second, keepPrevious: true)
        // An immutable file cannot be renamed over: first the swap into notes.json fails, then the backup rename.
        for locked in [current, previous] {
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
            XCTAssertThrowsError(try library.writeNotes(item.id, Data("third".utf8), keepPrevious: true), locked.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: current), second, locked.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: previous), first, locked.lastPathComponent)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.next.json").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.old.json").path))
        }
    }

    func testFailedPrecommitCleanupKeepsMarkerAndPreviousNotes() throws {
        let item = record()
        try library.create(item)
        let folder = directory.appendingPathComponent("notes/\(item.id.uuidString)")
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func chmod(_ arguments: String...) throws {
            let process = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: arguments)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try library.writeNotes(item.id, Data("P".utf8), keepPrevious: false)
        try library.writeNotes(item.id, Data("C".utf8), keepPrevious: true)
        // Linking works, but neither notes.json nor its new link notes.old.json can be deleted or replaced.
        try chmod("+a", "everyone deny delete", file("notes.json").path)
        defer {
            for name in ["notes.json", "notes.old.json"] where FileManager.default.fileExists(atPath: file(name).path) {
                try? chmod("-N", file(name).path)
            }
        }
        XCTAssertThrowsError(try library.writeNotes(item.id, Data("N".utf8), keepPrevious: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("notes.old.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("notes.next.json").path))
        try chmod("-N", file("notes.json").path)
        XCTAssertEqual(try library.readNotes(item.id), Data("C".utf8))
        XCTAssertEqual(try Data(contentsOf: file("notes.previous.json")), Data("P".utf8))
        for name in ["notes.next.json", "notes.old.json"] { XCTAssertFalse(FileManager.default.fileExists(atPath: file(name).path), name) }
    }

    func testInterruptedKindSwitchIsSettledBeforeNotesAreUsed() throws {
        let item = record()
        try library.create(item)
        let folder = directory.appendingPathComponent("notes/\(item.id.uuidString)")
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func put(_ text: String, _ name: String) throws { try Data(text.utf8).write(to: file(name)) }
        // Committed, backup rename and rollback both failed: the old notes live only in notes.old.json.
        try put("new", "notes.json"); try put("old", "notes.old.json"); try put("older", "notes.previous.json")
        XCTAssertEqual(try library.readNotes(item.id), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: file("notes.previous.json")), Data("old".utf8))
        // A later kind switch keeps that backup chain instead of overwriting it.
        try put("pending", "notes.old.json")
        try library.writeNotes(item.id, Data("newest".utf8), keepPrevious: true)
        XCTAssertEqual(try library.readNotes(item.id), Data("newest".utf8))
        XCTAssertEqual(try Data(contentsOf: file("notes.previous.json")), Data("new".utf8))
        // Staged next with no notes.json: it is the only copy and becomes notes.json.
        try FileManager.default.removeItem(at: file("notes.json"))
        try put("staged", "notes.next.json")
        XCTAssertEqual(try library.readNotes(item.id), Data("staged".utf8))
        // Stopped before the commit: the staged file and the extra link are dropped, current stays.
        try put("uncommitted", "notes.next.json"); try put("staged", "notes.old.json")
        XCTAssertEqual(try library.readNotes(item.id), Data("staged".utf8))
        XCTAssertEqual(try Data(contentsOf: file("notes.previous.json")), Data("new".utf8))
        for name in ["notes.next.json", "notes.old.json"] { XCTAssertFalse(FileManager.default.fileExists(atPath: file(name).path), name) }
    }

    func testRecordMatchesFixture() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("fixtures/notes-v1.json"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(fixture["version"] as? Int, 1)
        let expected = try XCTUnwrap(fixture["record"] as? NSDictionary)
        let decoded = try JSONDecoder().decode(NoteRecord.self, from: JSONSerialization.data(withJSONObject: expected))
        let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary)
        XCTAssertEqual(reencoded, expected)
    }

    func testRecordingRootUsesLegacyRootWhenFlagged() throws {
        let legacyRoot = directory.appendingPathComponent("meeting-session")
        let library = NoteLibrary(root: directory, legacyRecordingRoot: legacyRoot)
        let fresh = record(), legacy = record(legacy: true)
        try library.create(fresh)
        try library.create(legacy)
        XCTAssertEqual(try library.recordingRoot(fresh.id).path, directory.appendingPathComponent("notes/\(fresh.id.uuidString)/recording").path)
        XCTAssertEqual(try library.recordingRoot(legacy.id), legacyRoot)
    }

    func testRemoveDeletesFolder() throws {
        let item = record()
        try library.create(item)
        try library.remove(item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("notes/\(item.id.uuidString)").path))
        XCTAssertEqual(try library.list().notes, [])
    }

    func testRemoveMissingThrowsMissing() {
        XCTAssertThrowsError(try library.remove(UUID())) { XCTAssertEqual($0 as? NoteLibrary.Failure, .missing) }
    }
}
