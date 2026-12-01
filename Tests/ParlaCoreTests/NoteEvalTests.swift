import XCTest
@testable import ParlaCore

/// Hand-written fixtures for the counting only. No model, no network, no recordings.
final class NoteEvalTests: XCTestCase {
    private let transcript = NoteTranscript(lines: [
        .init(id: 1, track: 0, start: 0, end: 900, text: "We ship on Friday, if legal approves.", audio: "a", offset: 0),
        .init(id: 2, track: 1, start: 1000, end: 1900, text: "Sam, \"can\" you send the draft?", audio: "a", offset: 1000),
        .init(id: 3, track: 0, start: 2000, end: 2900, text: "Yes, by Tuesday.", audio: "a", offset: 2000),
    ], gaps: [], approximate: false, speakers: ["You", "Others"])

    private var document: NoteDocument {
        NoteDocument(kind: "meeting", title: "Plan", sections: [
            .init(id: "decisions", items: [.init(type: "point", text: "Ship Friday, if legal approves", owner: nil, due: nil, lines: [1])]),
            .init(id: "actions", items: [.init(type: "task", text: "Send the draft", owner: "Sam", due: "Tuesday", lines: [2, 3])]),
        ], route: "provider", model: "m", generatedAt: 0, dropped: 2,
           incompleteWindows: [.init(start: 0, end: 10), .init(start: 20, end: 30)])
    }

    func testReviewSheetHasOneRowPerItemWithCitedText() throws {
        let csv = NoteEval.reviewSheet(document: document, transcript: transcript, reference: ["Ship date", "Draft, by Tuesday"])
        let rows = try NoteEval.rows(csv)
        XCTAssertEqual(rows[0], ["section", "text", "cited", "supported", "comment"])
        XCTAssertEqual(rows[1], ["decisions", "Ship Friday, if legal approves", "L1: We ship on Friday, if legal approves.", "", ""])
        XCTAssertEqual(rows[2], ["actions", "Send the draft (owner: Sam, due: Tuesday)",
                                 "L2: Sam, \"can\" you send the draft?\nL3: Yes, by Tuesday.", "", ""])
        XCTAssertEqual(Array(rows[3...]), [[""], ["reference", "covered"], ["Ship date", ""], ["Draft, by Tuesday", ""]])
        // A blank sheet scores as all unfilled.
        let blank = try NoteEval.score(sheet: csv)
        XCTAssertEqual(blank, NoteEval.Sheet(unfilledItems: 2, unfilledReference: 2))
    }

    func testScoreCountsYesPartlyNo() throws {
        let sheet = try NoteEval.score(sheet: """
        section,text,cited,supported,comment
        a,x,L1: x,yes,
        a,y,L1: y, Yes ,
        a,z,L1: z,partly,"half, right"
        a,w,L1: w,no,

        reference,covered
        """)
        XCTAssertEqual(sheet, NoteEval.Sheet(supported: 2, partly: 1, notSupported: 1))
        XCTAssertThrowsError(try NoteEval.score(sheet: "section,text,cited,supported,comment\na,x,L1,maybe,\n"))
    }

    func testScoreIgnoresUnfilledRowsAndReportsHowMany() throws {
        let sheet = try NoteEval.score(sheet: """
        section,text,cited,supported,comment
        a,x,L1: x,yes,
        a,y,L1: y,,
        a,z,L1: z, ,

        reference,covered
        r1,yes
        r2,
        """)
        XCTAssertEqual(sheet, NoteEval.Sheet(supported: 1, unfilledItems: 2, covered: 1, unfilledReference: 1))
        let report = NoteEval.report(arrangement: "provider", recordings: [.init(name: "r", sheet: sheet, stats: stats())])
        XCTAssertTrue(report.contains("2 unfilled"), report)
        XCTAssertTrue(report.contains("supported 100.0%"), report)
    }

    func testCoverageCountsReferenceLines() throws {
        XCTAssertEqual(NoteEval.referenceLines("# Decisions\n\n- Ship Friday\n* Sam sends the draft\nBudget is 4k\n  \n"),
                       ["Ship Friday", "Sam sends the draft", "Budget is 4k"])
        let sheet = try NoteEval.score(sheet: "section,text,cited,supported,comment\n\nreference,covered\na,yes\nb,no\nc,YES\nd,no\n")
        XCTAssertEqual(sheet, NoteEval.Sheet(covered: 2, notCovered: 2))
        let report = NoteEval.report(arrangement: "provider", recordings: [.init(name: "r", sheet: sheet, stats: stats())])
        XCTAssertTrue(report.contains("reference lines covered 50.0% (2 of 4"), report)
    }

    func testStatsComeFromDocumentAndNeedNoSheet() {
        let stats = NoteEval.stats(document: document, transcript: transcript, modelCalls: 3, seconds: 1.5)
        XCTAssertEqual(stats, NoteEval.Stats(items: 2, dropped: 2, incompleteWindows: 2, modelCalls: 3, seconds: 1.5,
                                             transcriptBytes: transcript.lines.reduce(0) { $0 + $1.text.utf8.count }))
    }

    func testGatesNeedTenRecordingsAndFinishedSheets() {
        let good = NoteEval.Sheet(supported: 99, notSupported: 1, covered: 8, notCovered: 2)
        func run(_ n: Int, _ sheet: NoteEval.Sheet = good, incomplete: Int = 0) -> String {
            NoteEval.report(arrangement: "onDevice", recordings: (0..<n).map {
                .init(name: "r\($0)", sheet: sheet, stats: stats(incompleteWindows: $0 < incomplete ? 1 : 0))
            })
        }
        let few = run(9)
        XCTAssertTrue(few.contains("not enough recordings (9 of 10)"), few)
        XCTAssertFalse(few.contains("pass") || few.contains("fail"), few)
        XCTAssertTrue(run(10, NoteEval.Sheet(supported: 1, unfilledItems: 1)).contains("not judged: 10 rows unfilled"))
        let ten = run(10)
        XCTAssertTrue(ten.contains("release notes: pass"), ten)
        XCTAssertTrue(ten.contains("on-device default: pass"), ten)
        // 1% not supported is at the limit; 2 of 10 recordings with an incomplete window is over it.
        XCTAssertTrue(run(10, incomplete: 2).contains("release notes: fail"))
        XCTAssertTrue(run(10, NoteEval.Sheet(supported: 98, notSupported: 2, covered: 8, notCovered: 2)).contains("release notes: fail"))
        // Coverage of 75% fails release (80%) but passes on-device default (70%).
        let mid = run(10, NoteEval.Sheet(supported: 99, notSupported: 1, covered: 3, notCovered: 1))
        XCTAssertTrue(mid.contains("release notes: fail") && mid.contains("on-device default: pass"), mid)
        XCTAssertFalse(NoteEval.report(arrangement: "provider", recordings: []).contains("on-device default"))
    }

    func testMalformedSheetsAreRefused() throws {
        let header = "section,text,cited,supported,comment\n"
        for csv in ["", "\n\n", header, header + "a,x,L1,yes,\n", "reference,covered\nr,yes\n"] {
            XCTAssertThrowsError(try NoteEval.score(sheet: csv), csv)
        }
        let full = header + "a,x,L1,yes,\n\nreference,covered\nr,yes\n"
        XCTAssertEqual(try NoteEval.score(sheet: full, stats: stats(), reference: ["r"]), NoteEval.Sheet(supported: 1, covered: 1))
        // A sheet cut short loses item rows; the stats still know how many there were.
        XCTAssertThrowsError(try NoteEval.score(sheet: header + "\nreference,covered\nr,yes\n", stats: stats(), reference: ["r"])) {
            XCTAssertTrue(String(describing: $0).contains("0 item rows, but the notes had 1"), "\($0)")
        }
    }

    func testReferenceRowsMustMatchReferenceMd() throws {
        let reference = NoteEval.referenceLines("# Wanted\n- Ship Friday\n- Sam sends the draft\n")
        let filled = "section,text,cited,supported,comment\ndecisions,x,L1,yes,\n\nreference,covered\nShip Friday,yes\nSam sends the draft,yes\n"
        XCTAssertEqual(try NoteEval.score(sheet: filled, stats: stats(), reference: reference), NoteEval.Sheet(supported: 1, covered: 2))
        // Cut after the first covered reference: counts still match the notes, so only reference.md can tell.
        let cut = filled.components(separatedBy: "\n").prefix { !$0.contains("Sam sends") }.joined(separator: "\n") + "\n"
        XCTAssertEqual(try NoteEval.score(sheet: cut), NoteEval.Sheet(supported: 1, covered: 1))
        for (sheet, why) in [(cut, "1 rows, 2 lines"), (filled.replacingOccurrences(of: "Ship Friday", with: "Ship Monday"), "row 1 differs")] {
            XCTAssertThrowsError(try NoteEval.score(sheet: sheet, stats: stats(), reference: reference)) {
                XCTAssertTrue("\($0)".contains("reference.md (\(why))"), "\($0)")
            }
        }
    }

    func testFailureFilesHoldOnlyKindAndStatus() {
        let body = CleanupError(description: "HTTP 429: {\"error\":\"slow down, transcript said hello\"}", statusCode: 429)
        XCTAssertEqual(NoteEval.failureSummary(lastModelError: body, calls: 3), "provider error 429")
        XCTAssertEqual(NoteEval.failureSummary(lastModelError: CleanupError(description: "cleanup response refused: no way"), calls: 1), "provider error")
        XCTAssertEqual(NoteEval.failureSummary(lastModelError: nil, calls: 2), "notJSON after 2 attempts")
        XCTAssertEqual(NoteEval.failureSummary(lastModelError: URLError(.timedOut), calls: 1), "network error \(URLError.Code.timedOut.rawValue)")
    }

    func testEmptyTotalsAndMissingRecordingsGiveNoVerdict() {
        func run(_ sheet: NoteEval.Sheet, missing: [String] = []) -> String {
            NoteEval.report(arrangement: "onDevice", recordings: (0..<10).map { .init(name: "r\($0)", sheet: sheet, stats: stats()) },
                            missing: missing)
        }
        for (report, reason) in [(run(NoteEval.Sheet()), "no items"), (run(NoteEval.Sheet(supported: 1)), "no reference lines"),
                                 (run(NoteEval.Sheet(supported: 1, covered: 1), missing: ["r10: no review.onDevice.csv"]), "1 recording missing")] {
            XCTAssertTrue(report.contains("not judged: \(reason)"), report)
            XCTAssertFalse(report.contains("pass") || report.contains("fail"), report)
        }
        XCTAssertTrue(run(NoteEval.Sheet(supported: 1, covered: 1), missing: ["r10: no review.onDevice.csv"])
            .contains("missing r10: no review.onDevice.csv"))
    }

    func testProviderComesOnlyFromTheEnvironment() throws {
        XCTAssertThrowsError(try NoteEval.providerSettings(env: [:], model: nil)) {
            XCTAssertTrue("\($0)".contains("ANTHROPIC_API_KEY") && "\($0)".contains("OPENAI_API_KEY") && "\($0)".contains("OPENAI_BASE_URL"))
        }
        let anthropic = try NoteEval.providerSettings(env: ["ANTHROPIC_API_KEY": "k", "OPENAI_API_KEY": "o"], model: nil)
        XCTAssertEqual(anthropic.settings.cleanup.provider, "anthropic")
        XCTAssertEqual(anthropic.settings.cleanupModel, Settings().cleanupModel)
        XCTAssertNil(anthropic.notice)
        XCTAssertEqual(try NoteEval.providerSettings(env: ["ANTHROPIC_API_KEY": "k"], model: "claude-x").settings.cleanupModel, "claude-x")
        let openAI = try NoteEval.providerSettings(env: ["OPENAI_API_KEY": "o"], model: "gpt-x")
        XCTAssertEqual(openAI.settings.cleanup.provider, "openai-compatible")
        XCTAssertEqual(openAI.settings.cleanup.baseURL, "https://api.openai.com/v1")
        XCTAssertEqual(openAI.settings.cleanup.apiKeyEnvVar, "OPENAI_API_KEY")
        XCTAssertEqual(openAI.settings.cleanup.model, "gpt-x")
        XCTAssertNil(openAI.notice)
        let local = try NoteEval.providerSettings(env: ["OPENAI_BASE_URL": "http://localhost:11434/v1"], model: nil)
        XCTAssertEqual(local.settings.cleanup.baseURL, "http://localhost:11434/v1")
        XCTAssertNil(local.settings.cleanup.apiKeyEnvVar)
        XCTAssertNil(local.settings.cleanup.model)
        XCTAssertTrue(local.notice?.contains("without a key") == true)
        XCTAssertEqual(local.settings.notesRoute, "provider")
        // The chosen settings build a provider without Keychain (no request is made).
        XCTAssertEqual(try NoteModels.provider(settings: local.settings, env: [:], credentials: CredentialStore(backend: FakeCredentialBackend())).name,
                       "server default")
    }

    func testAKeyEchoedInASuccessfulReplyIsScrubbed() async throws {
        let key = "sk-ant-test-0123456789"
        let http = MockHTTP()
        http.body = Data(#"{"content":[{"type":"text","text":"your key is \#(key)."}],"stop_reason":"end_turn"}"#.utf8)
        let settings = try NoteEval.providerSettings(env: ["ANTHROPIC_API_KEY": key], model: nil).settings
        let model = try NoteModels.provider(settings: settings, env: ["ANTHROPIC_API_KEY": key],
                                            credentials: CredentialStore(backend: FakeCredentialBackend()), http: http).model
        let reply = try await model("s", "u")
        XCTAssertEqual(reply, "your key is [redacted].")
    }

    /// The built `parla-eval`, run with an empty environment in a temp folder. No model, no network.
    func testCLIListsEveryRecordingAndKeepsAFolderNamedNotes() throws {
        guard let bundle = CommandLine.arguments.first(where: { $0.hasSuffix(".xctest") }) else { throw XCTSkip("no test bundle path") }
        let tool = URL(fileURLWithPath: bundle).deletingLastPathComponent().appendingPathComponent("parla-eval")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw XCTSkip("parla-eval not built") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("notes/\(name)"), withIntermediateDirectories: true)
        }
        try Data("timed out\n".utf8).write(to: root.appendingPathComponent("notes/a/failed.provider.txt"))
        func run(_ arguments: [String]) throws -> (Int32, String) {
            let p = Process(), out = Pipe()
            p.executableURL = tool; p.arguments = arguments; p.currentDirectoryURL = root; p.environment = [:]
            p.standardOutput = out; p.standardError = out
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let (code, output) = try run(["notes", "--score", "notes"])
        XCTAssertEqual(code, 1, output)
        XCTAssertTrue(output.contains("missing a: generation failed: timed out"), output)
        XCTAssertTrue(output.contains("missing b: no review.provider.csv"), output)
        XCTAssertTrue(output.contains("not judged: 2 recordings missing"), output)
        XCTAssertFalse(output.contains("onDevice"), output)
        let (providerCode, providerOutput) = try run(["notes", "notes", "--route", "provider"])
        XCTAssertEqual(providerCode, 2, providerOutput)
        XCTAssertTrue(providerOutput.contains("ANTHROPIC_API_KEY") && providerOutput.contains("OPENAI_BASE_URL"), providerOutput)
    }

    private func stats(incompleteWindows: Int = 0) -> NoteEval.Stats {
        .init(items: 1, dropped: 0, incompleteWindows: incompleteWindows, modelCalls: 1, seconds: 1, transcriptBytes: 1)
    }
}
