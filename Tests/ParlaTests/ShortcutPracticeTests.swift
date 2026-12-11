import XCTest
@testable import ParlaCore
@testable import Parla

/// Onboarding's shortcut practice: real push-to-talk edges from the hotkey
/// monitor go to the try-out while it is shown, and to dictation otherwise.
@MainActor
final class ShortcutPracticeTests: XCTestCase {
    private var active = true
    private let session = DictationSession()
    private var tryout: [ShortcutPractice.Action] = []
    private var dictation: [HotkeyMonitor.Edge] = []
    private var monitor: HotkeyMonitor!
    private var practice: ShortcutPractice!

    override func setUp() {
        active = true; tryout = []; dictation = []
        practice = ShortcutPractice(session: session, active: { [unowned self] in active }, send: { [unowned self] in tryout.append($0) })
        monitor = HotkeyMonitor(store: SettingsStore(url: URL(fileURLWithPath: "/dev/null/parla-tests"), credentials: testCredentialStore()))
        monitor.keyIsPhysicallyDown = { _ in false }
        // Same dispatch as AppDelegate's onEdge: practice first, dictation only if it declines.
        monitor.onEdge = { [unowned self] edge in
            MainActor.assumeIsolated { if !practice.route(edge) { dictation.append(edge) } }
        }
    }

    private func fn(_ down: Bool, at time: TimeInterval) {
        monitor.handle(keyCode: 63, modifiers: down ? [.fn] : [], at: time)
    }

    func testHoldAndReleaseGoesToTheTryoutNotDictation() {
        fn(true, at: 0); fn(false, at: 1)
        XCTAssertEqual(tryout, [.start, .stop])
        XCTAssertEqual(dictation, [])
    }

    func testAfterPracticeEndsDictationRoutesNormally() {
        fn(true, at: 0); fn(false, at: 1)
        active = false
        fn(true, at: 2); fn(false, at: 3)
        XCTAssertEqual(tryout, [.start, .stop])
        XCTAssertEqual(dictation, [.down(command: false), .up(short: false)])
    }

    func testCancelDuringPracticeReachesNothingButTheTryout() {
        fn(true, at: 0)
        XCTAssertTrue(monitor.keyDown(keyCode: 53, at: 0.5)) // Esc, swallowed
        fn(false, at: 1)
        XCTAssertEqual(tryout, [.start, .cancel])
        XCTAssertEqual(dictation, [])
    }

    func testShortTapCancelsTheTryout() {
        fn(true, at: 0); fn(false, at: 0.05)
        XCTAssertEqual(tryout, [.start, .cancel])
        XCTAssertEqual(dictation, [])
    }

    /// The window lost focus mid-hold: the release still belongs to practice,
    /// so dictation never sees a stop without its start.
    func testReleaseAfterFocusLossStaysWithPractice() {
        fn(true, at: 0)
        active = false
        fn(false, at: 1)
        XCTAssertEqual(tryout, [.start, .stop])
        XCTAssertEqual(dictation, [])
    }

    func testHandsFreeLatchDuringPracticeStopsOnTheNextPress() {
        fn(true, at: 0)
        XCTAssertTrue(monitor.keyDown(keyCode: 49, modifiers: [.fn], at: 0.5)) // fn+Space latch
        fn(false, at: 0.6); fn(true, at: 2)
        XCTAssertEqual(tryout, [.start, .stop])
        XCTAssertEqual(dictation, [])
    }

    func testLeavingLatchedPracticeReleasesTypingAndNextPress() {
        fn(true, at: 0)
        XCTAssertTrue(monitor.keyDown(keyCode: 49, modifiers: [.fn], at: 0.5))
        fn(false, at: 0.6)
        active = false
        practice.reset(monitor)
        XCTAssertFalse(practice.route(.pasteLast))
        XCTAssertFalse(monitor.keyDown(keyCode: 49, at: 1))
        XCTAssertFalse(monitor.keyDown(keyCode: 36, at: 1.1))
        fn(true, at: 2); fn(false, at: 3)
        XCTAssertEqual(dictation, [.down(command: false), .up(short: false)])
    }

    func testOpeningPracticeDuringHandsFreeLeavesStopAndEscapeWithDictation() {
        for cancel in [false, true] {
            active = false; dictation = []
            fn(true, at: 0)
            XCTAssertTrue(monitor.keyDown(keyCode: 49, modifiers: [.fn], at: 0.5))
            fn(false, at: 0.6)
            _ = session.handle(.startDictation(settings: Settings(), cleanupConfigured: false, live: false))
            _ = session.handle(.recorderStarted(gen: session.gen))
            active = true
            practice.reset(monitor)
            if cancel { XCTAssertTrue(monitor.keyDown(keyCode: 53, at: 1)) }
            else { fn(true, at: 1); fn(false, at: 2) }
            XCTAssertEqual(dictation, [.down(command: false), .handsFree, cancel ? .cancel : .up(short: false)])
            XCTAssertTrue(tryout.isEmpty)
            _ = session.handle(.cancelRequested(silent: true))
        }
    }

    func testOtherShortcutsAreHeldBackWhilePracticeIsShown() {
        XCTAssertTrue(practice.route(.pasteLast))
        XCTAssertTrue(practice.route(.openScratchpad))
        active = false
        XCTAssertFalse(practice.route(.pasteLast))
        XCTAssertEqual(tryout, [])
    }
}
