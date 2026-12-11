import AppKit
import XCTest
@testable import ParlaCore
@testable import Parla

@MainActor
final class HUDWittyForwardingTests: XCTestCase {
    private var hud: HUD!
    private var panel: NSPanel!
    private var draws = true
    private var sent: [ParlaLinkOutgoing] = []

    override func setUpWithError() throws {
        hud = HUD()
        panel = try XCTUnwrap(Mirror(reflecting: hud!).children.first { $0.label == "panel" }?.value as? NSPanel)
        panel.alphaValue = 0 // show() orders it front; keep it invisible on screen
        hud.wittyDraws = { [unowned self] in draws }
        hud.sendToWitty = { [unowned self] in sent.append($0) }
    }

    override func tearDown() {
        hud.wittyDraws = { false }
        hud.showAlways = false
        hud.hide()
        panel.orderOut(nil)
    }

    func testPillHiddenWhileWittyShowsNotch() {
        hud.showAlways = true
        panel.orderOut(nil) // as after an earlier Witty-drawn dictation
        hud.show(.listening(command: false))
        hud.show(.preview("hello there"))
        XCTAssertFalse(panel.isVisible)
        hud.hide()
        XCTAssertFalse(panel.isVisible, "the idle bar stays hidden too")
        XCTAssertEqual(sent, [.state("listening", text: nil), .state("preview", text: "hello there"),
                              .state("idle", text: nil)])
    }

    func testPillReturnsWhenWittyDisconnectsMidDictation() {
        hud.show(.listening(command: false))
        XCTAssertFalse(panel.isVisible)
        draws = false
        hud.wittyReleasedNotch()
        XCTAssertTrue(panel.isVisible, "back at once, before any new state")
        hud.show(.transcribing)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(sent, [.state("listening", text: nil)])
    }

    func testNotchFalseShowsPillFromNextState() {
        hud.show(.done) // a finished toast is not brought back
        draws = false
        hud.wittyReleasedNotch()
        XCTAssertFalse(panel.isVisible)
        hud.show(.listening(command: false))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(sent, [.state("done", text: nil)])
    }

    func testFailedSendDrawsThePill() {
        hud.sendToWitty = { [unowned self] _ in draws = false } // write failed, link dropped
        hud.show(.transcribing)
        XCTAssertTrue(panel.isVisible)
    }

    func testToastDrawnByWittyEndsWithIdle() {
        hud.show(.error("Microphone unavailable"))
        XCTAssertFalse(panel.isVisible)
        let hidden = expectation(description: "toast hides")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { hidden.fulfill() }
        wait(for: [hidden], timeout: 3)
        XCTAssertEqual(sent, [.state("error", text: "Microphone unavailable"), .state("idle", text: nil)])
        XCTAssertFalse(panel.isVisible)
    }

    func testIdleBarHidesWhileWittyHoldsNotch() {
        draws = false
        hud.showAlways = true
        XCTAssertTrue(panel.isVisible)
        draws = true
        hud.wittyTookNotch()
        XCTAssertFalse(panel.isVisible)
        draws = false
        hud.wittyReleasedNotch()
        XCTAssertTrue(panel.isVisible, "idle bar back")
        XCTAssertEqual(sent, [])
    }

    func testInProgressPillMovesToWittyWhenItTakesNotch() {
        draws = false
        hud.show(.preview("hello there"))
        XCTAssertTrue(panel.isVisible)
        draws = true
        hud.wittyTookNotch()
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(sent, [.state("preview", text: "hello there")])
        draws = false
        hud.wittyReleasedNotch()
        XCTAssertTrue(panel.isVisible, "the held state comes back")
    }

    func testUndoUIAndFinishingToastStayWhenWittyTakesNotch() {
        draws = false
        hud.showCanceledCapture(.offer(UUID()))
        draws = true
        hud.wittyTookNotch()
        XCTAssertTrue(panel.isVisible, "Undo is never hidden")
        draws = false
        hud.show(.done)
        draws = true
        hud.wittyTookNotch()
        XCTAssertTrue(panel.isVisible, "a finishing toast runs out on the pill")
        XCTAssertEqual(sent, [])
    }

    func testCanceledCaptureStillUsesPill() {
        hud.showCanceledCapture(.offer(UUID()))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(sent, [])
    }
}
