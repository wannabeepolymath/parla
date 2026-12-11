import XCTest
@testable import Parla

final class WittyPresenceTests: XCTestCase {
    func testTrashCopyIsNotInstalled() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/Witty.app")
        XCTAssertFalse(WittyPresence.isInstalled([url], isReadOnly: { _ in false }))
    }

    func testReadOnlyVolumeCopyIsNotInstalled() {
        let url = URL(fileURLWithPath: "/Volumes/Witty/Witty.app")
        XCTAssertFalse(WittyPresence.isInstalled([url], isReadOnly: { _ in true }))
    }

    func testApplicationsCopyIsInstalledEvenBehindATrashCopy() {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/Witty.app")
        let apps = URL(fileURLWithPath: "/Applications/Witty.app")
        XCTAssertTrue(WittyPresence.isInstalled([trash, apps], isReadOnly: { _ in false }))
        XCTAssertFalse(WittyPresence.isInstalled([], isReadOnly: { _ in false }))
    }

    func testNotInstalledCard() {
        XCTAssertEqual(WittyPresence.card(installed: false, running: false, linked: false, notch: false), .notInstalled)
    }

    func testInstalledNotRunningCard() {
        XCTAssertEqual(WittyPresence.card(installed: true, running: false, linked: false, notch: false), .installedNotRunning)
    }

    func testLinkedCard() {
        XCTAssertEqual(WittyPresence.card(installed: true, running: true, linked: true, notch: true), .linked)
    }

    func testLinkedNoNotchCard() {
        XCTAssertEqual(WittyPresence.card(installed: true, running: true, linked: true, notch: false), .linkedNoNotch)
    }
}
