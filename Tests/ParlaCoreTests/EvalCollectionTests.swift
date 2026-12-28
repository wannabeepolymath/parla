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
        XCTAssertTrue(selected.client is AppleIntelligenceCleanup)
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
            XCTAssertEqual(report, "drafts=7 id=1 exact=2 unpaired=4 skipped=2")
            let day = RecordingStore.name(now).prefix(10)
            let out = support.appendingPathComponent("Parla-Evaluation/\(day)/drafts")
            XCTAssertEqual(try fm.attributesOfItem(atPath: out.path)[.posixPermissions] as? Int, 0o700)
            func read(_ file: String) throws -> String { try String(contentsOf: out.appendingPathComponent(file), encoding: .utf8) }
            XCTAssertEqual(try read("0001.raw.txt"), "repeat")
            XCTAssertEqual(try read("0001.golden.txt"), "Repeat this.")
            XCTAssertEqual(try read("0002.golden.txt"), "Unique.")
            XCTAssertEqual(try read("0003.golden.txt"), "repeat")
            XCTAssertEqual(try read("0004.golden.txt"), "unique")
            XCTAssertEqual(try read("0005.golden.txt"), "unique")
            XCTAssertEqual(try read("0006.golden.txt"), "unique ")
            XCTAssertEqual(try read("0007.golden.txt"), "untouched")
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("0001.wav")),
                           try Data(contentsOf: recordings.appendingPathComponent("2026-02-27-000000-000.wav")))
            XCTAssertEqual(try read("review.tsv"), "0001\trecorded id\n0002\tunique exact raw text\n0003\tunpaired\n"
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
}
