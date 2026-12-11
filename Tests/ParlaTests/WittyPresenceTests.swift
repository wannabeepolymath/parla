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

    func testRunningDMGCopyIsStillNotInstalled() {
        XCTAssertEqual(WittyPresence.card(installed: false, running: true, linked: false, notch: false), .notInstalled)
    }

    func testOpenPicksTheUsableCopy() {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/Witty.app")
        let dmg = URL(fileURLWithPath: "/Volumes/Witty/Witty.app")
        let apps = URL(fileURLWithPath: "/Applications/Witty.app")
        XCTAssertEqual(WittyPresence.usableCopy([trash, dmg, apps], isReadOnly: { $0 == dmg }), apps)
        XCTAssertNil(WittyPresence.usableCopy([trash, dmg], isReadOnly: { $0 == dmg }))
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

    func testLinkedButParlaNotReadyCard() {
        XCTAssertEqual(WittyPresence.card(installed: true, running: true, linked: true, notch: true, ready: false), .linkedNotReady)
    }

    func testOtherLinkVersionAsksToUpdateWitty() {
        XCTAssertEqual(WittyPresence.card(installed: true, running: true, linked: true, notch: true, sameVersion: false), .needsUpdate)
        XCTAssertEqual(WittyPresence.card(installed: true, running: true, linked: true, notch: false, sameVersion: false), .needsUpdate)
    }
}
