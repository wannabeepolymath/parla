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

    func testCanceledCaptureStillUsesPill() {
        hud.showCanceledCapture(.offer(UUID()))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(sent, [])
    }
}
