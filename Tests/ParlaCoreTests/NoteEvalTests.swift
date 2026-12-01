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

    private func stats(incompleteWindows: Int = 0) -> NoteEval.Stats {
        .init(items: 1, dropped: 0, incompleteWindows: incompleteWindows, modelCalls: 1, seconds: 1, transcriptBytes: 1)
    }
}
