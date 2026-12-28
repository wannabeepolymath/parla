import XCTest
@testable import ParlaCore

final class CleanupMeaningTests: XCTestCase {
    func testNewNumbers() {
        for (raw, cleaned) in [
            ("five", "ten"), ("15", "50"), ("the 3rd", "the 13th"),
            ("send 15", "send 5"), ("pay five", "pay five plus two"),
            ("ship today", "ship in 2 days"), ("a hundred", "200")
        ] {
            XCTAssertEqual(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"),
                           "cleanup changed a number", raw)
        }
    }

    func testChangedNegation() {
        for (raw, cleaned) in [
            ("don't push", "push"), ("push it", "don't push it"),
            ("Don’t send 5", "Send five"), ("push", "Do not push."),
            ("never send", "send"), ("we cannot go", "We can go.")
        ] {
            XCTAssertEqual(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"),
                           "cleanup changed a negation", raw)
        }
    }

    func testCorrectionsAndReformatting() {
        for (raw, cleaned) in [
            ("five, no wait, ten", "ten"), ("twenty five", "25"),
            ("five five five one two three four", "555-1234"),
            ("two thirty pm", "2:30 PM"), ("first", "1st"), ("ten percent", "10%"),
            ("at 2pm", "At 2 PM."), ("1,250", "1250"),
            ("two thousand twenty six", "2026"), ("a hundred and twenty", "120"),
            ("Tuesday no, I mean Wednesday", "Wednesday"), ("no wait go", "Go."),
            ("please um send it", "Please send it."), ("don't push", "Do not push."),
            ("I can’t I can’t go", "I cannot go."), ("notice the knot", "Notice the knot.")
        ] {
            XCTAssertNil(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"), raw)
        }
    }

    func testOtherAndUnknownLanguagesCompareOnlyDigits() {
        for language in ["es", nil] {
            XCTAssertNil(cleanupMeaningFailure(source: "no son 15", cleaned: "Son 15.", language: language))
            XCTAssertNil(cleanupMeaningFailure(source: "don't push five", cleaned: "push ten", language: language))
            XCTAssertEqual(cleanupMeaningFailure(source: "son 15", cleaned: "Son 50.", language: language),
                           "cleanup changed a number")
        }
        XCTAssertNotNil(cleanupMeaningFailure(source: "予約は15日", cleaned: "予約は16日", language: "ja"))
        XCTAssertNil(cleanupMeaningFailure(source: "予約は15日", cleaned: "予約は 15 日", language: "ja"))
        XCTAssertNil(cleanupMeaningFailure(source: "5551234", cleaned: "555-1234", language: "fr"))
    }

    func testApprovedCleanupPairs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("eval/cases")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let rawFiles = files.filter { $0.hasSuffix(".raw.txt") }
        XCTAssertFalse(rawFiles.isEmpty)
        for file in rawFiles {
            let raw = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let golden = String(file.dropLast(".raw.txt".count)) + ".golden.txt"
            let cleaned = try String(contentsOf: root.appendingPathComponent(golden), encoding: .utf8)
                .components(separatedBy: "\n").drop(while: { $0.hasPrefix("# ") }).joined(separator: "\n")
            XCTAssertNil(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"), file)
        }
    }
}
