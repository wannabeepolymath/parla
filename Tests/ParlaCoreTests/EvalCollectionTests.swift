import XCTest
@testable import ParlaCore

final class EvalCollectionTests: XCTestCase {
    func testForcedAppleIntelligenceRefusesUnavailableAndOnlyCreatesLocalClient() throws {
        let unavailable = LocalCleanupRuntime(availability: { _ in .disabled })
        XCTAssertThrowsError(try EvalCleanupSelection.appleIntelligence(runtime: unavailable)) {
            XCTAssertEqual($0 as? LocalCleanupReason, .disabled)
        }
        let ready = LocalCleanupRuntime(availability: { _ in nil })
        let selected = try EvalCleanupSelection.appleIntelligence(runtime: ready)
        XCTAssertTrue(selected.settings.usesAppleIntelligence)
        XCTAssertEqual((selected.client as? AppleIntelligenceCleanup)?.configuration.sourceLocale, "en")
        let french = try EvalCleanupSelection.appleIntelligence(language: "fr", runtime: ready)
        XCTAssertEqual((french.client as? AppleIntelligenceCleanup)?.configuration.sourceLocale, "fr")
    }

    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recordings = support.appendingPathComponent("Parla/recordings")
        try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        try body(support, recordings)
    }

    func testPrivateDraftsPairByIDOrUniqueExactTextAndLeaveSourcesAlone() throws {
        try fixture { support, recordings in
            let fm = FileManager.default
            let repeated = HistoryEntry(raw: "repeat", cleaned: "Repeat this.")
            let entries = [HistoryEntry(raw: "repeat", cleaned: "Another."), repeated,
                           HistoryEntry(raw: "unique", cleaned: "Unique."), HistoryEntry(raw: "untouched")]
            let source = support.appendingPathComponent("Parla")
            try JSONEncoder().encode(entries).write(to: source.appendingPathComponent("history.json"))
            func add(_ name: String, _ raw: String?, pairing: String? = nil) throws {
                let url = recordings.appendingPathComponent(name)
                try RecordingStore.writeWAV([0.1, 0, -0.1], to: url.appendingPathExtension("wav"))
                try raw?.write(to: url.appendingPathExtension("hyp.txt"), atomically: true, encoding: .utf8)
                try pairing?.write(to: url.appendingPathExtension("history-id"), atomically: true, encoding: .utf8)
            }
            try add("2026-02-26-000000-000", "too early")
            try add("2026-02-27-000000-000", "repeat", pairing: repeated.id.uuidString)
            try add("2026-02-27-000001-000", "unique")
            try add("2026-02-27-000002-000", "repeat")
            try add("2026-02-27-000003-000", "unique", pairing: UUID().uuidString)
            try add("2026-02-27-000004-000", "unique", pairing: "unpaired")
            try add("2026-02-27-000005-000", "unique ")
            try add("2026-02-28-235959-999", "untouched")
            try add("2026-03-01-000000-000", "too late")
            try add("2026-02-28-110000-000", nil)
            try add("2026-02-28-120000-000", "partial")
            try Data().write(to: recordings.appendingPathComponent("2026-02-28-120000-000.wav.partial"))
            try Data("no audio".utf8).write(to: recordings.appendingPathComponent("2026-02-28-130000-000.hyp.txt"))
            func snapshot() throws -> [String: Data] {
                var files = [String: Data]()
                for path in try fm.subpathsOfDirectory(atPath: source.path) where path != "recordings" {
                    files[path] = try Data(contentsOf: source.appendingPathComponent(path))
                }
                return files
            }
            let before = try snapshot()
            let now = Date()
            let report = try EvalCollection.collect(from: "2026-02-27", to: "2026-02-28", out: nil, applicationSupport: support, now: now)
            XCTAssertEqual(report, "drafts=7 id=1 exact=3 unpaired=3 skipped=2")
            let day = RecordingStore.name(now).prefix(10)
            let out = support.appendingPathComponent("Parla-Evaluation/\(day)/drafts")
            XCTAssertEqual(try fm.attributesOfItem(atPath: out.path)[.posixPermissions] as? Int, 0o700)
            for file in try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil) {
                XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
            }
            func read(_ file: String) throws -> String { try String(contentsOf: out.appendingPathComponent(file), encoding: .utf8) }
            XCTAssertEqual(try read("0001.raw.txt"), "repeat")
            XCTAssertEqual(try read("0001.golden.txt"), "Repeat this.")
            XCTAssertEqual(try read("0002.golden.txt"), "Unique.")
            XCTAssertEqual(try read("0003.golden.txt"), "Another.")
            XCTAssertEqual(try read("0004.golden.txt"), "unique")
            XCTAssertEqual(try read("0005.golden.txt"), "unique")
            XCTAssertEqual(try read("0006.golden.txt"), "unique ")
            XCTAssertEqual(try read("0007.golden.txt"), "untouched")
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("0001.wav")),
                           try Data(contentsOf: recordings.appendingPathComponent("2026-02-27-000000-000.wav")))
            XCTAssertEqual(try read("review.tsv"), "0001\trecorded id\n0002\tunique exact raw text\n0003\tunique exact raw text\n"
                + "0004\tunpaired\n0005\tunpaired\n0006\tunpaired\n0007\tunique exact raw text\n")
            XCTAssertThrowsError(try EvalCollection.collect(from: "2026-02-27", to: "2026-02-28", out: out, applicationSupport: support))
            XCTAssertEqual(try snapshot(), before)
        }
    }

    func testRejectsInvalidDatesAndUnsafeFoldersBeforeWriting() throws {
        try fixture { support, recordings in
            let fm = FileManager.default
            let repo = support.appendingPathComponent("worktree")
            try fm.createDirectory(at: repo, withIntermediateDirectories: false)
            try Data().write(to: repo.appendingPathComponent(".git"))
            let alias = support.appendingPathComponent("alias")
            try fm.createSymbolicLink(at: alias, withDestinationURL: repo)
            let day = "2026-02-28"
            let good = support.appendingPathComponent("private")
            for date in ["2026-02-29", "2026-2-1", "2026-03-01"] {
                XCTAssertThrowsError(try EvalCollection.collect(from: date, to: day, out: good, applicationSupport: support))
            }
            for parent in [repo, alias, recordings, recordings.deletingLastPathComponent()] {
                let out = parent.appendingPathComponent("\(UUID())/drafts")
                XCTAssertThrowsError(try EvalCollection.collect(from: day, to: day, out: out, applicationSupport: support)) {
                    XCTAssertEqual($0 as? EvalCollection.Failure, .output)
                }
                XCTAssertFalse(fm.fileExists(atPath: out.deletingLastPathComponent().path))
            }
            let report = try EvalCollection.collect(from: day, to: day, out: good, applicationSupport: support)
            XCTAssertEqual(report, "drafts=0 id=0 exact=0 unpaired=0 skipped=0")
        }
    }

    private let day = "2026-02-27"
    private func recording(_ folder: URL, _ index: Int, _ text: String, _ id: UUID? = nil) throws {
        let base = folder.appendingPathComponent("\(day)-00000\(index)-000")
        try RecordingStore.writeWAV([0.1, 0, -0.1], to: base.appendingPathExtension("wav"))
        try Data(text.utf8).write(to: base.appendingPathExtension("hyp.txt"))
        if let id { try Data(id.uuidString.utf8).write(to: base.appendingPathExtension("history-id")) }
    }

    func testLegacyPairingIsOneToOneAfterRecordedClaims() throws {
        try fixture { support, recordings in
            let rows = ["twice", "claimed", "shared", "duplicate", "once", "ambiguous", "ambiguous"].map {
                HistoryEntry(raw: $0, cleaned: $0 + "!")
            }
            let collision = HistoryEntry(id: rows[3].id, raw: "duplicate", cleaned: "wrong")
            try JSONEncoder().encode(rows + [collision]).write(to: support.appendingPathComponent("Parla/history.json"))
            try recording(recordings, 0, "twice")
            try recording(recordings, 1, "twice")
            try recording(recordings, 2, "claimed")
            try recording(recordings, 3, "claimed", rows[1].id)
            try recording(recordings, 4, "shared", rows[2].id)
            try recording(recordings, 5, "shared", rows[2].id)
            try recording(recordings, 6, "duplicate", rows[3].id)
            try recording(recordings, 7, "once")
            try recording(recordings, 8, "ambiguous")
            let out = support.appendingPathComponent("drafts")
            let report = try EvalCollection.collect(from: day, to: day, out: out, applicationSupport: support)
            XCTAssertEqual(report, "drafts=9 id=1 exact=1 unpaired=7 skipped=0")
            for (i, expected) in ["twice", "twice", "claimed", "claimed!", "shared", "shared", "duplicate", "once!", "ambiguous"].enumerated() {
                let url = out.appendingPathComponent("000\(i+1).golden.txt")
                XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), expected)
            }
        }
    }

    func testSyncedDestinationsAndAliasesAreRefusedButLocalFoldersWork() throws {
        try fixture { support, _ in
            let fm = FileManager.default
            let home = support.appendingPathComponent("home")
            for name in ["Library/Mobile Documents", "Library/CloudStorage", "Dropbox", "Google Drive", "OneDrive", "Desktop", "Documents"] {
                let folder = home.appendingPathComponent(name)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let alias = support.appendingPathComponent(UUID().uuidString)
                try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
                for base in [folder, alias] {
                    let out = base.appendingPathComponent("private/drafts")
                    XCTAssertThrowsError(try EvalCollection.collect(from: day, to: day, out: out, applicationSupport: support,
                                                                   home: home, ubiquitous: {
                        XCTAssertEqual($0.path, folder.resolvingSymlinksInPath().path)
                        return name == "Desktop" || name == "Documents"
                    })) { XCTAssertEqual($0 as? EvalCollection.Failure, .synced) }
                    XCTAssertFalse(fm.fileExists(atPath: out.path))
                }
                if name == "Desktop" || name == "Documents" {
                    _ = try EvalCollection.collect(from: day, to: day, out: folder.appendingPathComponent("local"),
                                                   applicationSupport: support, home: home, ubiquitous: { _ in false })
                }
            }
            _ = try EvalCollection.collect(from: day, to: day, out: home.appendingPathComponent("Dropbox backup"), applicationSupport: support, home: home)
        }
    }

    func testFailedExportRemovesOnlyItsOwnDraftsAndCanRetry() throws {
        try fixture { support, recordings in
            try recording(recordings, 0, "private")
            let fm = FileManager.default
            let out = support.appendingPathComponent("drafts")
            var count = 0
            XCTAssertThrowsError(try EvalCollection.collect(from: day, to: day, out: out, applicationSupport: support, afterWrite: {
                count += 1
                XCTAssertTrue(fm.fileExists(atPath: out.appendingPathComponent("0001.wav").path))
                throw CocoaError(.fileWriteOutOfSpace)
            }))
            XCTAssertEqual(count, 1)
            XCTAssertFalse(fm.fileExists(atPath: out.path))
            let report = try EvalCollection.collect(from: day, to: day, out: out, applicationSupport: support)
            XCTAssertEqual(report, "drafts=1 id=0 exact=0 unpaired=1 skipped=0")
        }
    }

    func testPlantedFileAndSwappedDirectoryNeverReceiveDrafts() throws {
        try fixture { support, recordings in
            try recording(recordings, 0, "private")
            let fm = FileManager.default
            let outside = support.appendingPathComponent("outside")
            try fm.createDirectory(at: outside, withIntermediateDirectories: false)
            for swap in [false, true] {
                let out = support.appendingPathComponent(swap ? "swap" : "file")
                var planted = false
                XCTAssertThrowsError(try EvalCollection.collect(from: day, to: day, out: out, applicationSupport: support, afterWrite: {
                    if swap {
                        try fm.moveItem(at: out, to: support.appendingPathComponent("original"))
                        try fm.createSymbolicLink(at: out, withDestinationURL: outside)
                    } else {
                        try fm.createSymbolicLink(at: out.appendingPathComponent("0001.raw.txt"),
                                                  withDestinationURL: outside.appendingPathComponent("leak"))
                    }
                    planted = true
                }))
                XCTAssertTrue(planted)
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])
                if swap { XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: out.path), outside.path) }
            }
        }
    }
}
