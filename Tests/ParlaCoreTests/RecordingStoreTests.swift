import XCTest
@testable import ParlaCore

final class RecordingStoreTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parla-recordings-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func store(keepAll: Bool = false) -> RecordingStore {
        RecordingStore(directory: dir, keepAll: keepAll)
    }

    private func tone(_ count: Int = 1600) -> [Float] {
        (0..<count).map { Float(sin(Double($0) * 0.05)) * 0.5 }
    }

    // MARK: - Write

    /// The whole eval-corpus claim rests on this: what lands on disk has to be
    /// the same 16 kHz mono WAV `eval/cases` holds, readable by the same loader.
    func testStashWritesWAVReadableByEval() throws {
        let url = try XCTUnwrap(store().stash(tone()))
        XCTAssertEqual(url.pathExtension, "wav")
        let back = try Eval.loadSamples(url: url)
        XCTAssertEqual(back.count, 1600)
        // 16-bit quantization, not a re-encode: the waveform must survive.
        for (a, b) in zip(tone(), back) { XCTAssertEqual(a, b, accuracy: 0.001) }
    }

    func testStashOfEmptyAudioWritesNothing() {
        XCTAssertNil(store().stash([]))
        XCTAssertTrue(store().recordings().isEmpty)
    }

    /// Two stashes only collide when both land in the same millisecond, so simply
    /// stashing twice exercises the dodge on maybe half of runs and silently
    /// proves nothing on the rest. Pinning `stash(now:)` to the instant a file
    /// already occupies makes the clash certain, with no wall-clock budget for
    /// the test to spend or overrun.
    func testStashDodgesAnExistingRecordingInsteadOfOverwritingIt() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let instant = Date(timeIntervalSince1970: 1_700_000_000.5) // non-zero ms too
        let taken = dir.appendingPathComponent(RecordingStore.name(instant) + ".wav")
        try Data().write(to: taken)

        let url = try XCTUnwrap(store().stash(tone(), now: instant))
        XCTAssertEqual(url.lastPathComponent, RecordingStore.name(instant) + "-1.wav")
        XCTAssertEqual(try Eval.loadSamples(url: url).count, 1600)
        // And the name it dodged still holds the file that was there: the point of
        // the dodge is that the earlier recording is not what pays for the clash.
        XCTAssertEqual(try Data(contentsOf: taken).count, 0)
    }

    // MARK: - Resolve

    func testTranscriptDeletesTheRecording() throws {
        let s = store()
        let url = try XCTUnwrap(s.stash(tone()))
        s.resolve(url, transcript: "hello there", secure: false, historyID: UUID())
        XCTAssertFalse(FileManager.default.fileExists(atPath: RecordingStore.historySidecar(for: url).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// The Handy #1332 case: no transcript came back, so the audio is the only
    /// thing left that proves the dictation happened.
    func testNoTranscriptKeepsTheRecording() throws {
        let s = store()
        let url = try XCTUnwrap(s.stash(tone()))
        s.resolve(url, transcript: nil, secure: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        s.resolve(url, transcript: "", secure: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// Focus moved into a password field between fn-down and landing. The
    /// reducer drops the transcript; this must drop the audio, in corpus mode
    /// too — that gate is not allowed to be a way past this rule.
    func testSecureDeletesTheRecordingEvenInCorpusMode() throws {
        for keepAll in [false, true] {
            let s = store(keepAll: keepAll)
            let url = try XCTUnwrap(s.stash(tone()))
            s.resolve(url, transcript: "hunter2", secure: true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                           "secure recording survived (keepAll: \(keepAll))")
            XCTAssertTrue(s.recordings().isEmpty)
        }
    }

    // MARK: - Corpus mode

    func testHistoryPairingFollowsDeletePruneAndClear() throws {
        let s = store(keepAll: true)
        let id = UUID()
        for action in ["delete", "prune", "clear orphan"] {
            let url = try XCTUnwrap(s.stash(tone()))
            let pairing = RecordingStore.historySidecar(for: url)
            s.resolve(url, transcript: "repeat", secure: false, historyID: id)
            XCTAssertEqual(try String(contentsOf: pairing, encoding: .utf8), id.uuidString)
            switch action {
            case "delete": XCTAssertTrue(s.delete(url))
            case "prune": XCTAssertEqual(s.prune(now: Date().addingTimeInterval(8 * 86_400)), 1)
            default:
                try FileManager.default.removeItem(at: url)
                try FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("hyp.txt"))
                XCTAssertEqual(s.clear().removed, 1)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
        }
    }

    func testCorpusModeKeepsSuccessesWithAHypothesisSidecar() throws {
        let s = store(keepAll: true)
        let url = try XCTUnwrap(s.stash(tone()))
        s.resolve(url, transcript: "hello there", secure: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let hyp = dir.appendingPathComponent(
            url.deletingPathExtension().lastPathComponent + ".hyp.txt")
        XCTAssertEqual(try String(contentsOf: hyp, encoding: .utf8), "hello there")
        XCTAssertEqual(try String(contentsOf: RecordingStore.historySidecar(for: url), encoding: .utf8), "unpaired")
        // .raw.txt is what parla-eval scores the ASR leg against, and it has to
        // be what a human heard — never whisper's own guess.
        let written = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(written.contains { $0.hasSuffix(".raw.txt") })
    }

    func testSidecarIsDeletedWithItsRecording() throws {
        let s = store(keepAll: true)
        let url = try XCTUnwrap(s.stash(tone()))
        s.resolve(url, transcript: "hello", secure: false)
        s.clear()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    // MARK: - Retention

    func testPruneDropsOnlyWhatIsPastRetention() throws {
        let s = store()
        let old = try XCTUnwrap(s.stash(tone()))
        let fresh = try XCTUnwrap(s.stash(tone()))
        s.resolve(old, transcript: nil, secure: false)
        s.resolve(fresh, transcript: nil, secure: false)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-Double(RecordingStore.retentionDays + 1) * 86_400)],
            ofItemAtPath: old.path)
        XCTAssertEqual(s.prune(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    /// Exactly at the boundary the file stays: retention is "older than N days",
    /// so a 7-day-old recording on a 7-day policy is not yet expired.
    func testPruneKeepsAFileExactlyAtTheBoundary() throws {
        let s = store()
        let url = try XCTUnwrap(s.stash(tone()))
        s.resolve(url, transcript: nil, secure: false)
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-Double(RecordingStore.retentionDays) * 86_400)],
            ofItemAtPath: url.path)
        XCTAssertEqual(s.prune(now: now), 0)
    }

    func testSummaryCountsAndSizesWhatIsThere() throws {
        let s = store()
        XCTAssertEqual(s.summary(), RecordingStore.Summary(count: 0, bytes: 0))
        s.resolve(s.stash(tone()), transcript: nil, secure: false)
        let summary = s.summary()
        XCTAssertEqual(summary.count, 1)
        XCTAssertGreaterThan(summary.bytes, 3200) // 1600 frames × 16-bit + header
    }

    func testClearEmptiesTheFolder() throws {
        let s = store()
        s.resolve(s.stash(tone()), transcript: nil, secure: false)
        s.resolve(s.stash(tone()), transcript: nil, secure: false)
        s.clear()
        XCTAssertTrue(s.recordings().isEmpty)
        XCTAssertEqual(s.summary().count, 0)
    }

    func testNamesSortNewestFirst() {
        let early = RecordingStore.name(Date(timeIntervalSince1970: 1_000_000))
        let late = RecordingStore.name(Date(timeIntervalSince1970: 1_000_060))
        XCTAssertLessThan(early, late)
    }
}
