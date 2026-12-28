import XCTest
import Darwin
@testable import ParlaCore

/// Runs only the exact managed product emitted by the authorized root swift test.
/// There is no directory search, package/build invocation, model or audio decoder.
final class EvalCorpusCLITests: XCTestCase {
    private func executable() throws -> URL {
        guard let bundlePath = CommandLine.arguments.first(where: { $0.hasSuffix(".xctest") }) else {
            XCTFail("unsupported managed test product layout"); throw EvalCorpusError.unreadable
        }
        let test = URL(fileURLWithPath: bundlePath)
        let product = test.deletingLastPathComponent().appendingPathComponent("parla-eval")
        guard FileManager.default.isExecutableFile(atPath: product.path) else {
            XCTFail("required test-produced parla-eval unavailable"); throw EvalCorpusError.unreadable
        }
        print("CORPUS-CLI exact-managed-executable=\(product.path); version flag unavailable, source revision recorded by task")
        return product
    }
    private func probe(_ arguments: [String], fixture: EvalCorpusFixture) throws -> (Int32, String) {
        let p = Process(), output = Pipe(), error = Pipe()
        p.executableURL = try executable(); p.arguments = arguments
        p.currentDirectoryURL = fixture.root
        p.environment = arguments.first == "collect" ? ["HOME": fixture.root.path, "CFFIXED_USER_HOME": fixture.root.path] : [:]
        p.standardOutput = output; p.standardError = error
        try p.run()
        let pid = p.processIdentifier
        // Reports are bounded by tiny test-owned selections, below pipe capacity.
        let out = output.fileHandleForReading.readDataToEndOfFile()
        let err = error.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        print("CORPUS-CLI parent=\(getpid()) child=\(pid) raw-exit=\(p.terminationStatus) reason=\(p.terminationReason.rawValue) absent=\(kill(pid, 0) == -1 && errno == ESRCH)")
        return (p.terminationStatus, String(decoding: out + err, as: UTF8.self))
    }
    func testOnDeviceFlagRejectsConflictsBeforeDiscovery() throws {
        let fixture = try EvalCorpusFixture()
        let invalid = try probe(["--cleanup-only", "--apple-intelligence", "--language", "invalid!"], fixture: fixture)
        XCTAssertEqual(invalid.0, 2)
        XCTAssertTrue(invalid.1.contains(LocalCleanupReason.unknownLanguage.message))
        for args in [["--asr-only"], ["--model", "other"], ["verify"], ["notes", "--score"]] {
            let (status, message) = try probe(args + ["--apple-intelligence"], fixture: fixture)
            XCTAssertEqual(status, 2)
            XCTAssertTrue(message.contains("--apple-intelligence requires"))
        }
    }

    func testCollectPrintsOnlyCountsForPrivateDrafts() throws {
        let fixture = try EvalCorpusFixture()
        let app = fixture.root.appendingPathComponent("Library/Application Support/Parla")
        let recordings = app.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let row = HistoryEntry(raw: "PRIVATE-RAW", cleaned: "PRIVATE-CLEANED")
        try JSONEncoder().encode([row]).write(to: app.appendingPathComponent("history.json"))
        let base = recordings.appendingPathComponent("2026-02-27-123456-000")
        try RecordingStore.writeWAV([0.1, 0, -0.1], to: base.appendingPathExtension("wav"))
        try Data(row.raw.utf8).write(to: base.appendingPathExtension("hyp.txt"))
        let (status, output) = try probe(["collect", "--from", "2026-02-27", "--to", "2026-02-27", "--out", "drafts"], fixture: fixture)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(output, "drafts=1 id=0 exact=1 unpaired=0 skipped=0\n")
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("drafts/0001.golden.txt"), encoding: .utf8), row.cleaned)
    }

    func testCollectRejectsMissingAndMixedArgumentsOffline() throws {
        let fixture = try EvalCorpusFixture()
        for args in [["collect", "--from", "PRIVATE-CANARY"],
                     ["collect", "--from", "2026-02-28", "--to", "2026-02-28", "--model", "PRIVATE-CANARY"]] {
            let (status, message) = try probe(args, fixture: fixture)
            XCTAssertEqual(status, 2)
            XCTAssertTrue(message.contains("usage: parla-eval collect"))
            XCTAssertFalse(message.contains("PRIVATE-CANARY"))
        }
    }

    func testProductionManifestSavedRunAndFailureExitZero() throws {
        let f = try EvalCorpusFixture()
        // Actual clock is used by CLI, so the test snapshot must already be effective.
        f.manifest["snapshotAt"] = .number("1700000000")
        f.mutateConsent { $0["effectiveAt"] = .number("1600000000"); $0["reviewedAt"] = .number("1700000000") }
        f.mutateCase { c in
            for key in ["verbatim", "cleaned"] {
                if case .object(var ref) = c[key] { ref["reviewedAt"] = .number("1700000000"); c[key] = .object(ref) }
            }
        }
        try f.writeManifest()
        let before = try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted()
        let metadata = try probe(["corpus-check", f.manifestPath], fixture: f)
        XCTAssertEqual(metadata.0, 0, metadata.1); XCTAssertTrue(metadata.1.contains("no model quality measured"))
        var run = try f.makeRun(hypothesis: "PRIVATE-CANARY")
        let path = try f.writeRun(run)
        let scored = try probe(["corpus-check", f.manifestPath, "--results", path], fixture: f)
        XCTAssertEqual(scored.0, 0, scored.1); XCTAssertTrue(scored.1.contains("quality-failed(>20%)=1/1"))
        XCTAssertFalse(scored.1.contains("PRIVATE-CANARY")); XCTAssertFalse(scored.1.contains(f.root.path))
        EvalCorpusFixture.mutateRow(&run) { $0["status"] = .string("failed"); $0["reason"] = .string("decode"); $0["hypothesis"] = .null }
        _ = try f.writeRun(run)
        let failed = try probe(["corpus-check", f.manifestPath, "--results", path], fixture: f)
        XCTAssertEqual(failed.0, 0, failed.1); XCTAssertTrue(failed.1.contains("scored=0 operational-failed=1"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted(), (before + ["run.json"]).sorted())
    }
    func testActualStrictArgumentAndUnreadableRefusalsNoFallback() throws {
        let f = try EvalCorpusFixture(); try f.writeManifest()
        for args in [
            ["corpus-check"], ["corpus-check", f.manifestPath, "--out", "PRIVATE-CANARY"],
            ["verify", "corpus-check", f.manifestPath], ["--self-check", "corpus-check", f.manifestPath],
            ["corpus-check", f.manifestPath, "--results", "x.json", "--results", "y.json"],
            ["corpus-check", f.manifestPath, "--against", "x.json"],
            ["corpus-check", f.manifestPath, "extra"], ["corpus-check", f.manifestPath, "--unknown"],
            ["corpus-check", "PRIVATE-CANARY.json"],
            ["corpus-check", f.manifestPath, "--results", "--against"],
            ["corpus-check", f.manifestPath, "--cleanup-cmd", "PRIVATE-CANARY"]
        ] {
            let result = try probe(args, fixture: f)
            XCTAssertEqual(result.0, 2, result.1); XCTAssertFalse(result.1.contains("PRIVATE-CANARY")); XCTAssertFalse(result.1.contains(f.root.path))
            XCTAssertFalse(result.1.contains("No eval cases")); XCTAssertFalse(result.1.contains("model not found"))
        }
        try Data("{\"version\":1,\"version\":1}".utf8).write(to: URL(fileURLWithPath: f.manifestPath))
        XCTAssertEqual(try probe(["corpus-check", f.manifestPath], fixture: f).0, 2)
    }
    /// Every refusal here precedes engine acquisition, so no model or audio decoder runs.
    func testCorpusRunRefusalsWriteNothing() throws {
        let f = try EvalCorpusFixture()
        f.manifest["snapshotAt"] = .number("1700000000")
        f.mutateConsent { $0["effectiveAt"] = .number("1600000000"); $0["reviewedAt"] = .number("1700000000") }
        f.mutateCase { c in
            for key in ["verbatim", "cleaned"] {
                if case .object(var ref) = c[key] { ref["reviewedAt"] = .number("1700000000"); c[key] = .object(ref) }
            }
        }
        try f.writeManifest()
        XCTAssertEqual(try probe(["corpus-check", f.manifestPath], fixture: f).0, 0, "admitted before the digest is broken")
        let out = f.root.appendingPathComponent("run.json").path
        let base = ["corpus-run", f.manifestPath, "--out", out, "--run-id", "TEST-run", "--config-revision", "TEST-config"]
        for args in [base + ["--unknown", "x"], base + ["--run-id", "TEST-other"], Array(base.prefix(2)) + Array(base.suffix(4))] {
            let result = try probe(args, fixture: f)
            XCTAssertEqual(result.0, 2, result.1); XCTAssertFalse(FileManager.default.fileExists(atPath: out))
            XCTAssertFalse(result.1.contains(f.root.path))
        }
        // Never overwrites: an existing --out is refused and left byte-identical.
        let existing = Data("TEST-existing-bytes".utf8)
        try existing.write(to: URL(fileURLWithPath: out))
        XCTAssertEqual(try probe(base, fixture: f).0, 2)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: out)), existing)
        try FileManager.default.removeItem(atPath: out)
        // A manifest corpus-check refuses (digest mismatch) is refused here; nothing is written.
        f.mutateCase { c in
            if case .object(var audio) = c["audio"] { audio["sha256"] = .string(String(repeating: "0", count: 64)); c["audio"] = .object(audio) }
        }
        try f.writeManifest()
        XCTAssertEqual(try probe(["corpus-check", f.manifestPath], fixture: f).0, 2)
        let refused = try probe(base, fixture: f)
        XCTAssertEqual(refused.0, 2, refused.1); XCTAssertTrue(refused.1.contains("corpus-run refused: binding"), refused.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out))
    }
}
