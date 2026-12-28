import XCTest
@testable import ParlaCore

final class CleanupMeaningTests: XCTestCase {
    func testLegitimateCleanups() {
        let rows: [(String, String, String?)] = [
            ("Transfer twelve dollars and five cents", "Transfer $12.05.", "en"),
            ("It costs five dollars", "It costs $5.00.", "en"),
            ("Pay fifty cents", "Pay $0.50.", "en"),
            ("It costs a dollar fifty", "It costs $1.50.", "en"),
            ("Meet at nine oh five", "Meet at 9:05.", "en"),
            ("Call me at three PM", "Call me at 3:00 PM.", "en"),
            ("Meet at half past four", "Meet at 4:30.", "en"),
            ("Meet at quarter past six", "Meet at 6:15.", "en"),
            ("March fifth twenty twenty six", "March 5th, 2026.", "en"),
            ("The deadline is December thirty first", "The deadline is 12/31.", "en"),
            ("I started in nineteen oh five", "I started in 1905.", "en"),
            ("Order a dozen eggs", "Order 12 eggs.", "en"),
            ("Allow a couple of days", "Allow 2 days.", "en"),
            ("We need one and a half hours", "We need 1.5 hours.", "en"),
            ("The discount is half a percent", "The discount is 0.5%.", "en"),
            ("Revenue reached 1.5 million dollars", "Revenue reached $1,500,000.", "en"),
            ("Numbered list wash the dishes take out the trash walk the dog",
             "1. Wash the dishes\n2. Take out the trash\n3. Walk the dog", "en"),
            ("My number is five five five um one two three four five six seven", "My number is 555-123-4567.", "en"),
            ("Send it to one oh five Main Street", "Send it to 105 Main Street.", "en"),
            ("Transfer $12.05", "Transfer twelve dollars and five cents.", "en"),
            ("Don't send it, sorry, actually send it now", "Send it now.", "en"),
            ("I can't make Friday, actually I can make Friday", "I can make Friday.", "en"),
            ("There is nothing left", "There isn't anything left.", "en"),
            ("We have no remaining seats", "We do not have any remaining seats.", "en"),
            ("I have none left", "I don't have any left.", "en"),
            ("I went without lunch", "I didn't have lunch.", "en"),
            ("I dont think we should ship", "I don't think we should ship.", "en"),
            ("Don't forget, actually scratch that, remember to call Sam", "Remember to call Sam.", "en"),
            ("5 people", "5.00 people", "en"), ("१२", "12", "hi"), ("١٢", "12", "ar"),
            ("cinco personas", "5 personas", "es"), ("twenty five people", "25 people", nil),
            ("1.000,50", "1.000,5", "de"),
            ("We raised 5k", "We raised $5,000.", "en"), ("Nah I'm good", "No, I'm good.", "en")
        ]
        for (raw, cleaned, language) in rows {
            XCTAssertNil(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: language), raw)
        }
    }

    func testMeaningChanges() {
        let rows = [
            ("15", "50", "en"), ("3rd", "13th", "en"),
            ("Transfer $12.50", "Transfer $1,250.", "en"),
            ("Transfer $12.05", "Transfer $1,205.", "en"),
            ("The dose is 1.5 mg", "The dose is 15 mg.", "en"),
            ("१२", "१३", "hi"), ("予約は15日", "予約は16日", "ja")
        ]
        for (raw, cleaned, language) in rows {
            XCTAssertEqual(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: language),
                           "cleanup changed a number", raw)
        }
        for (raw, cleaned) in [("don't push", "push"), ("push it", "don't push it")] {
            XCTAssertEqual(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"),
                           "cleanup changed a negation", raw)
        }
    }

    func testKnownLimits() {
        for (raw, cleaned) in [
            // Known limit: numbers spelled out as words are not compared.
            ("five", "ten"),
            // Known limit: swapping the same two values leaves the multiset unchanged.
            ("Give Alice 5 and Bob 10", "Give Alice 10 and Bob 5"),
            // Known limit: negation can move between clauses.
            ("Don't email Alice, email Bob", "Email Alice, don't email Bob")
        ] {
            XCTAssertNil(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"), raw)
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

    func testCompareOnlyUnambiguousValues() {
        for (raw, cleaned) in [
            ("5", "05"), ("1.000,50", "1,000.50"), ("5 10", "510"),
            ("15", "1. item"), ("15", "2) item"), ("at 12", "at 12:30"),
            ("on January 5", "on 6"), ("the twentieth at 5", "the twentieth at 7"),
            ("a quarter of 20", "5"), ("double 15", "30")
        ] {
            XCTAssertNil(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"), raw)
        }
        for (raw, cleaned) in [
            ("5 5 10", "5 10 10"), ("15", "1. item\n2) costs 50"),
            ("15", "50.99"), ("5 10", "5 11"), ("5", "50")
        ] {
            XCTAssertEqual(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: nil),
                           "cleanup changed a number", raw)
        }
        let outputs = ["Team 05", "costs 10.00"]
        XCTAssertNil(cleanupMeaningFailure(source: "15", cleaned: "5", language: "en", localOutputs: outputs))
        XCTAssertNil(cleanupMeaningFailure(source: "15", cleaned: "10", language: "en", localOutputs: outputs))
        XCTAssertNotNil(cleanupMeaningFailure(source: "15", cleaned: "5 and 50", language: "en", localOutputs: outputs))
    }

    func testNegationStrengthAndCorrections() {
        for strong in ["not", "don’t", "dont", "never", "cannot", "wouldnt", "hadnt"] {
            XCTAssertNotNil(cleanupMeaningFailure(source: strong, cleaned: "go", language: "en"), strong)
            XCTAssertNil(cleanupMeaningFailure(source: strong, cleaned: "go", language: nil))
        }
        for weak in ["no", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without"] {
            XCTAssertNotNil(cleanupMeaningFailure(source: "go", cleaned: weak, language: "en"), weak)
            XCTAssertNil(cleanupMeaningFailure(source: weak, cleaned: "go", language: "en"), weak)
            XCTAssertNil(cleanupMeaningFailure(source: "not", cleaned: weak, language: "en"), weak)
        }
        for cue in ["actually", "sorry", "scratch that", "I mean", "no wait", "wait", "rather", "instead", "correction"] {
            XCTAssertNil(cleanupMeaningFailure(source: "Don't go, \(cue), go", cleaned: "Go", language: "en"), cue)
        }
        XCTAssertNil(cleanupMeaningFailure(source: "no son 15", cleaned: "Son 15.", language: "es"))
        XCTAssertNil(cleanupMeaningFailure(source: "push", cleaned: "don't push", language: nil))
    }

    func testApprovedCleanupPairs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("eval")
        for directory in ["cases", "quality/cases"] {
            let folder = root.appendingPathComponent(directory)
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            let rawFiles = files.filter { $0.hasSuffix(".raw.txt") }
            XCTAssertFalse(rawFiles.isEmpty)
            for file in rawFiles {
                let raw = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
                let golden = String(file.dropLast(".raw.txt".count)) + ".golden.txt"
                let cleaned = try String(contentsOf: folder.appendingPathComponent(golden), encoding: .utf8)
                    .components(separatedBy: "\n").drop(while: { $0.hasPrefix("# ") }).joined(separator: "\n")
                XCTAssertNil(cleanupMeaningFailure(source: raw, cleaned: cleaned, language: "en"), "\(directory)/\(file)")
            }
        }
    }
}
