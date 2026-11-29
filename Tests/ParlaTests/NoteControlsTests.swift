import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

/// The controller is faked through lane 02's interface: startNote, stopNote, sourceChoice, model.message.
@MainActor final class NoteControlsTests: XCTestCase {
    typealias Choice = MeetingHubController.SourceChoice
    @MainActor final class Rig {
        var starts: [(Choice, UUID?)] = [], stops = 0, refuseStart = false
        var choice = Choice.microphone, apps: [MeetingHubController.ApplicationSnapshot] = []
        var shown: [HUDState] = [], asked: [(Bool) -> Void] = []
        var clock: TimeInterval = 100
        let store = SettingsStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("settings.json"),
                                  credentials: testCredentialStore())
        lazy var controls: NoteControls = {
            let c = NoteControls(store: store, port: .init(
                start: { [unowned self] choice, continuing in
                    self.starts.append((choice, continuing))
                    guard !self.refuseStart else { return nil }
                    self.choice = choice; return UUID()
                },
                stop: { [unowned self] in self.stops += 1 },
                recording: { false },
                choice: { [unowned self] in self.choice },
                message: { "Recording can't start right now. Try again in a moment." },
                applications: { [unowned self] in self.apps }))
            c.acknowledge = { [unowned self] in self.asked.append($0) }
            c.show = { [unowned self] in self.shown.append($0) }
            c.now = { [unowned self] in self.clock }
            return c
        }()
        func acknowledged() throws { var s = store.load(); s.notesAcknowledgedAt = Date(); try store.save(s) }
        func remember(_ source: NotesSource) throws { var s = store.load(); s.notesSource = source; try store.save(s) }
        /// Starts a note and lets the controller report it as capturing.
        func recording() throws -> UUID {
            try acknowledged(); controls.toggle()
            let id = try XCTUnwrap(controls.note); controls.handle(.started(id, sources: "Microphone")); return id
        }
    }
    static func zoom() -> MeetingHubController.ApplicationSnapshot {
        .init(selectionID: UUID(), revision: UUID(), pid: 42, launchNanoseconds: 1, bundleID: "us.zoom.xos",
              bundlePath: "/Applications/zoom.us.app", executablePath: "/Applications/zoom.us.app/Contents/MacOS/zoom.us", label: "Zoom")
    }

    func testFirstStartAsksAcknowledgementThenStoresDate() throws {
        let r = Rig()
        r.controls.toggle()
        XCTAssertEqual(r.asked.count, 1); XCTAssertTrue(r.starts.isEmpty)
        r.asked[0](true)
        XCTAssertNotNil(r.store.load().notesAcknowledgedAt)
        XCTAssertEqual(r.starts.count, 1); XCTAssertEqual(r.starts[0].0, .microphone); XCTAssertNil(r.starts[0].1)
    }

    func testLaterStartSkipsAcknowledgement() throws {
        let r = Rig(); try r.acknowledged()
        r.controls.toggle()
        XCTAssertTrue(r.asked.isEmpty); XCTAssertEqual(r.starts.count, 1)
    }

    func testDecliningAcknowledgementStartsNothing() {
        let r = Rig()
        r.controls.toggle(); r.asked[0](false)
        XCTAssertTrue(r.starts.isEmpty); XCTAssertNil(r.store.load().notesAcknowledgedAt); XCTAssertNil(r.controls.note)
    }

    func testRememberedAppNotRunningFallsBackToMicrophoneWithNotice() throws {
        let r = Rig(); try r.acknowledged(); try r.remember(.application(bundleID: "us.zoom.xos", label: "Zoom"))
        r.controls.toggle()
        XCTAssertEqual(r.starts.map(\.0), [.microphone])
        XCTAssertEqual(r.shown.last, .noteNotice("Zoom isn't running. Recording your mic only."))
        XCTAssertEqual(r.store.load().notesSource, .application(bundleID: "us.zoom.xos", label: "Zoom"))
        // Running: the remembered app is recorded with the mic.
        let s = Rig(); try s.acknowledged(); try s.remember(.application(bundleID: "us.zoom.xos", label: "Zoom"))
        let zoom = Self.zoom(); s.apps = [zoom]
        s.controls.toggle()
        XCTAssertEqual(s.starts.map(\.0), [.selectedApplication(zoom)])
    }

    func testToggleWhileRecordingStops() throws {
        let r = Rig(); _ = try r.recording()
        XCTAssertEqual(r.shown.last, .noteRecording(elapsed: 0, sources: "Mic"))
        r.clock += 64; r.controls.tick()
        XCTAssertEqual(r.shown.last, .noteRecording(elapsed: 64, sources: "Mic"))
        r.controls.toggle()
        XCTAssertEqual(r.stops, 1); XCTAssertEqual(r.starts.count, 1)
    }

    func testDictationRefusedWhileNoteRecordingShowsNotice() throws {
        let r = Rig()
        XCTAssertFalse(r.controls.refuseDictation()); XCTAssertTrue(r.shown.isEmpty)
        _ = try r.recording()
        XCTAssertTrue(r.controls.refuseDictation())
        XCTAssertEqual(r.shown.last, .noteNotice("Dictation is off while a note is recording."))
        r.clock += 6; r.controls.tick()
        XCTAssertEqual(r.shown.last, .noteRecording(elapsed: 6, sources: "Mic"))
    }

    func testFrameCeilingStartsContinuationLinkedToPrevious() throws {
        let r = Rig(); let first = try r.recording()
        r.controls.handle(.stopped(first, reason: .frameCeiling))
        XCTAssertEqual(r.starts.count, 2); XCTAssertEqual(r.starts[1].0, .microphone); XCTAssertEqual(r.starts[1].1, first)
        XCTAssertEqual(r.asked.count, 0)
        XCTAssertEqual(r.shown.last, .noteNotice("Recording limit reached. Continuing in a new note."))
        XCTAssertNotNil(r.controls.note); XCTAssertNotEqual(r.controls.note, first)
    }

    func testSlotExhaustionAlsoContinues() throws {
        let r = Rig(); let zoom = Self.zoom(); r.apps = [zoom]
        try r.remember(.application(bundleID: "us.zoom.xos", label: "Zoom"))
        let first = try r.recording()
        r.controls.handle(.stopped(first, reason: .slotExhaustion))
        XCTAssertEqual(r.starts.count, 2); XCTAssertEqual(r.starts[1].0, .selectedApplication(zoom)); XCTAssertEqual(r.starts[1].1, first)
    }

    func testContinuationFailureShowsStoppedNotice() throws {
        let r = Rig(); let first = try r.recording()
        r.refuseStart = true
        r.controls.handle(.stopped(first, reason: .frameCeiling))
        XCTAssertEqual(r.shown.last, .noteNotice("Recording stopped at its limit. Saved."))
        XCTAssertNil(r.controls.note)
        // An ordinary stop offers the saved note.
        let s = Rig(); let note = try s.recording()
        s.controls.handle(.stopped(note, reason: .normalStop))
        XCTAssertEqual(s.shown.last, .noteSaved(title: "")); XCTAssertEqual(s.controls.lastSaved, note); XCTAssertEqual(s.starts.count, 1)
    }

    func testSourceLostContinuesWithMicrophoneOnlyAndKeepsSetting() throws {
        let r = Rig(); let zoom = Self.zoom(); r.apps = [zoom]
        try r.remember(.application(bundleID: "us.zoom.xos", label: "Zoom"))
        let first = try r.recording()
        XCTAssertEqual(r.shown.last, .noteRecording(elapsed: 0, sources: "Mic and Zoom"))
        r.controls.handle(.stopped(first, reason: .normalStop))
        r.controls.handle(.sourceLost(first, label: "Zoom"))
        XCTAssertEqual(r.starts.count, 2); XCTAssertEqual(r.starts[1].0, .microphone); XCTAssertEqual(r.starts[1].1, first)
        XCTAssertEqual(r.shown.last, .noteNotice("Zoom audio stopped. Continuing with your mic in a new note."))
        XCTAssertEqual(r.store.load().notesSource, .application(bundleID: "us.zoom.xos", label: "Zoom"))
    }

    func testClearingAcknowledgementAsksAgain() throws {
        let r = Rig()
        r.controls.toggle(); r.asked[0](true)
        var s = r.store.load(); s.notesAcknowledgedAt = nil; try r.store.save(s)
        r.controls.ended(); r.controls.toggle()
        XCTAssertEqual(r.asked.count, 2)
    }
}
