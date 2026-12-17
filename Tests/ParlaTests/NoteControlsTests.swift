import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

/// The controller is faked through lane 02's interface: startNote, stopNote, sourceChoice, model.message.
@MainActor final class NoteControlsTests: XCTestCase {
    typealias Choice = MeetingHubController.SourceChoice
    @MainActor final class Rig {
        var starts: [(Choice, UUID?)] = [], stops = 0, refuseStart = false, busy = false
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
                busy: { [unowned self] in self.busy },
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

    /// Fix round 1: the waiting pill reads "Starting" only, with no time.
    func testWaitingPillShowsStarting() throws {
        let r = Rig(); try r.acknowledged(); r.controls.toggle()
        XCTAssertEqual(r.shown.last, .noteRecording(elapsed: 0, sources: HUD.noteStarting))
        XCTAssertEqual(HUD.noteRecordingText(elapsed: 0, sources: HUD.noteStarting), "Starting")
        XCTAssertEqual(HUD.noteRecordingText(elapsed: 724, sources: "Mic and Zoom"), "12:04  Mic and Zoom")
    }

    /// Fix round 1: a refusal that arrives while the controller still has work defers the mic fallback
    /// until the controller is idle, then tries once.
    func testRefusedAppFallbackWaitsForIdleController() throws {
        let r = Rig(); try r.acknowledged()
        r.busy = true; r.refuseStart = true
        r.controls.handle(.sourceRefused(label: "Zoom"))
        XCTAssertEqual(r.starts.count, 1); XCTAssertNotEqual(r.shown.last, .noteNotice("Parla can't record Zoom's audio. Recording your mic only."))
        r.busy = false; r.refuseStart = false
        r.controls.controllerIdle()
        XCTAssertEqual(r.starts.count, 2); XCTAssertEqual(r.starts[1].0, .microphone)
        XCTAssertEqual(r.shown.last, .noteNotice("Parla can't record Zoom's audio. Recording your mic only."))
        r.controls.controllerIdle()
        XCTAssertEqual(r.starts.count, 2, "one retry only")
    }

    /// Fix round 1, real ordering: the app producer refuses after the store admitted the session, so the
    /// controller still has stop work when `.sourceRefused` arrives. The fallback runs once it retires.
    func testAppRefusalAfterAdmissionFallsBackToMicrophoneAfterRetirement() async throws {
        let r = try HubApplicationRig(); defer { r.release() }; r.notStarted = true
        guard await r.open(self) else { return }
        let hub = r.controller, snapshot = hubApplicationSnapshot(label: "Café")
        let settings = SettingsStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("settings.json"),
                                     credentials: testCredentialStore())
        var s = Settings(); s.notesAcknowledgedAt = Date(); s.notesSource = .application(bundleID: snapshot.bundleID, label: "Café"); try settings.save(s)
        let live = NoteControls.Port.live(hub)
        var micAttempts: [(busy: Bool, previous: UUID?)] = []
        // The app rig has no microphone; a mic start succeeds exactly when the real controller is idle.
        let controls = NoteControls(store: settings, port: .init(
            start: { choice, previous in
                guard choice == .microphone else { return live.start(choice, previous) }
                micAttempts.append((hub.model.busy, previous)); return hub.model.busy ? nil : UUID()
            },
            stop: live.stop, recording: live.recording, busy: live.busy, choice: live.choice, message: live.message,
            applications: { [snapshot] }))
        let done = expectation(description: "fallback notice")
        controls.show = { if $0 == .noteNotice("Parla can't record Café's audio. Recording your mic only.") { done.fulfill() } }
        controls.bind(hub)
        controls.toggle()
        await fulfillment(of: [done], timeout: 4)
        guard await r.drain(self) else { return }
        XCTAssertEqual(r.backends.first?.starts, 1, "the store admitted the session and the producer was asked")
        XCTAssertTrue(micAttempts.first?.busy == true, "the refusal arrived while stop work was outstanding")
        XCTAssertEqual(micAttempts.last?.busy, false); XCTAssertEqual(micAttempts.filter { !$0.busy }.count, 1)
        XCTAssertNil(micAttempts.last?.previous)
    }

    /// Fix round 1: a chunk refused for space during a recording stops it and reports `.headroom`, through the
    /// real owner and controller. The store cannot seal on a full disk, so startup recovery finishes the note.
    func testDiskFullDuringRecordingStopsWithHeadroom() async throws {
        let r = try MeetingHubRig(); defer { r.release() }
        let stopped = expectation(description: "stopped event")
        var events: [MeetingHubController.NoteEvent] = []
        r.controller.onNoteEvent = { events.append($0); if case .stopped = $0 { stopped.fulfill() } }
        let note = try XCTUnwrap(r.controller.startNote(source: .microphone, continuing: nil))
        guard await hubComplete({ await r.controller.drainActions() }), await hubEntered([r.engine.started]) else { return }
        r.bottom.space = 0
        for _ in 0..<70 { r.engine.emit([Float](repeating: 0.5, count: 8_000)) } // past one chunk: a write happens while recording
        await fulfillment(of: [stopped], timeout: 4)
        XCTAssertEqual(events.last, .stopped(note, reason: .headroom))
        XCTAssertNil(r.controller.activeNote)
        XCTAssertNoThrow(try r.library.load(note), "the note and what was written stay for recovery")
        await settle(r)
    }

    /// Fix round 2: an explicit Stop, or any new recording, cancels a deferred mic fallback.
    func testExplicitStopCancelsDeferredFallback() throws {
        let r = Rig(); try r.acknowledged()
        r.busy = true; r.refuseStart = true
        r.controls.handle(.sourceRefused(label: "Zoom"))
        r.controls.stop()
        XCTAssertEqual(r.stops, 1)
        r.busy = false; r.refuseStart = false; r.controls.controllerIdle()
        XCTAssertEqual(r.starts.count, 1, "no mic start after an explicit Stop")
        // A recording started elsewhere (the Notes page) also cancels it.
        let s = Rig(); try s.acknowledged()
        s.busy = true; s.refuseStart = true
        s.controls.handle(.sourceRefused(label: "Zoom"))
        s.controls.handle(.started(UUID(), sources: "Microphone"))
        s.busy = false; s.refuseStart = false; s.controls.controllerIdle()
        XCTAssertEqual(s.starts.count, 1)
    }

    /// Fix rounds 2–3: a space failure at store admission is a refused start, not a disk-full stop. The store is
    /// cleaned up, no note is left, and the controls leave "Starting" for the refusal.
    func testSpaceFailureAtAdmissionIsARefusedStartWithoutNote() async throws {
        let r = try MeetingHubRig(); defer { r.release() }
        let settings = SettingsStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("settings.json"), credentials: testCredentialStore())
        var saved = Settings(); saved.notesAcknowledgedAt = Date(); try settings.save(saved)
        let controls = NoteControls(store: settings, port: .live(r.controller))
        var shown: [HUDState] = []; controls.show = { shown.append($0) }
        controls.bind(r.controller)
        var events: [MeetingHubController.NoteEvent] = []
        r.controller.onNoteEvent = { [weak controls] in events.append($0); controls?.handle($0) }
        r.bottom.space = 0
        controls.toggle()
        XCTAssertEqual(shown.last, .noteRecording(elapsed: 0, sources: HUD.noteStarting))
        guard await hubComplete({ await r.controller.drainActions() }) else { return }
        XCTAssertFalse(events.contains { if case .stopped = $0 { return true }; return false }, "\(events)")
        XCTAssertNil(r.controller.activeNote)
        XCTAssertTrue(try r.library.list().notes.isEmpty)
        XCTAssertFalse(r.controller.model.stoppingAvailable, "the refused capture is retired")
        XCTAssertEqual(r.controller.model.message, "Recording couldn't start.")
        XCTAssertNil(controls.note)
        XCTAssertEqual(shown.last, .noteNotice("Recording couldn't start."))
        // Nothing is left latched: once there is room, the next start records.
        r.bottom.space = .max
        let next = try XCTUnwrap(r.controller.startNote(source: .microphone, continuing: nil))
        guard await hubComplete({ await r.controller.drainActions() }) else { return }
        XCTAssertEqual(r.controller.activeNote, next)
        XCTAssertTrue(events.contains(.started(next, sources: "Literal microphone")), "\(events)")
        await settle(r)
    }

    /// The rig's store clock is `unowned`: stop and drain before the rig is released, so no store work outlives it.
    private func settle(_ r: MeetingHubRig) async {
        r.controller.stopNote()
        _ = await hubComplete({ await r.controller.drainActions() })
    }
}
