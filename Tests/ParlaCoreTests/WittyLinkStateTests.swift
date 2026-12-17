import XCTest
@testable import ParlaCore

final class WittyLinkStateTests: XCTestCase {
    private func check(_ state: HUDState, _ s: String, _ text: String? = nil, line: UInt = #line) {
        let got = linkState(for: state)
        XCTAssertEqual(got?.s, s, line: line)
        XCTAssertEqual(got?.text, text, line: line)
    }

    func testEveryHUDStateMaps() {
        check(.listening(command: false), "listening")
        check(.listening(command: true), "command")
        check(.handsFree, "handsFree")
        check(.preview("so far"), "preview", "so far")
        check(.speculativePreview(.draft("draft words", englishOnly: true)), "preview", "draft words")
        check(.speculativePreview(.status(.limitReached)), "preview", RecognitionPreviewStatus.limitReached.message)
        check(.transcribing, "transcribing")
        check(.progress("Mic stopped"), "notice", "Mic stopped")
        check(.polishing, "polishing")
        check(.done, "done")
        check(.savedToHistory, "savedToHistory")
        check(.cleanedInHistory, "cleanedInHistory")
        check(.rawFallback("cleanup timed out"), "rawFallback", "cleanup timed out")
        check(.cancelled, "cancelled")
        check(.error("Microphone unavailable"), "error", "Microphone unavailable")
        check(.notice("You're up to date"), "notice", "You're up to date")
    }

    func testNoteStatesStayOnThePill() {
        XCTAssertNil(linkState(for: .noteRecording(elapsed: 64, sources: "Mic and Zoom")))
        XCTAssertNil(linkState(for: .noteNotice("Zoom isn't running. Recording your mic only.")))
        XCTAssertNil(linkState(for: .noteSaved(title: "Standup")))
        check(.notice("Mic stopped"), "notice", "Mic stopped") // ordinary notices still go to Witty
    }

    func testPreviewTrimmedTo200() {
        let long = String(repeating: "a", count: 150) + String(repeating: "b", count: 200)
        XCTAssertEqual(linkState(for: .preview(long))?.text, String(repeating: "b", count: 200))
        XCTAssertEqual(linkState(for: .speculativePreview(.draft(long, englishOnly: false)))?.text,
                       String(repeating: "b", count: 200))
    }
}
