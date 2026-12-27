import XCTest
import ParlaCore
@testable import Parla

@MainActor final class WithdrawalTests: XCTestCase {
    func testWithdrawalThenDiscardNotifiesOnceOutsideTheLockAndPreservesDispatch() {
        for dispatched in [false, true] {
            let op = PendingOperation(name: "Dictation")
            if dispatched { XCTAssertTrue(op.authorizeDispatch()) }
            var calls = 0
            let token = op.observePreparationRevocation {
                calls += 1
                // A reentrant getter must not deadlock even if a future implementation holds the lock.
                let read = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    XCTAssertTrue(op.isWithdrawn && op.shouldAbort)
                    read.signal()
                }
                XCTAssertEqual(read.wait(timeout: .now() + 2), .success)
            }
            defer { op.removePreparationRevocation(token) }
            let outcome: PendingOperation.Discard = dispatched ? .deliveryAttempted : .discarded
            XCTAssertFalse(op.isWithdrawn)
            XCTAssertEqual(op.revoke(withdrawing: true), outcome)
            XCTAssertEqual(op.stage, .discarded)
            XCTAssertEqual(op.revoke(withdrawing: true), .unchanged)
            XCTAssertTrue(op.isWithdrawn)
            XCTAssertFalse(op.claimFinalResult())
            XCTAssertFalse(op.authorizeDispatch())
            XCTAssertEqual(op.revoke(), outcome)
            XCTAssertFalse(op.isWithdrawn)
            XCTAssertEqual(op.revoke(), .unchanged)
            XCTAssertEqual(op.revoke(withdrawing: true), .unchanged)
            XCTAssertTrue(op.shouldAbort && !op.isWithdrawn)
            XCTAssertEqual(calls, 1)
        }
        let completed = PendingOperation(name: "Delivered")
        completed.finish()
        XCTAssertEqual(completed.revoke(withdrawing: true), .unchanged)
        XCTAssertFalse(completed.shouldAbort || completed.isWithdrawn)
    }

    func testRestartWithdrawsBeforeAskingAppleSpeechAndLocalCleanupToStop() async throws {
        let apple = AppleOwnerRig(), local = LocalCleanupAdmission()
        apple.nilRequest = true; apple.configure(); await apple.wait(); await apple.prepare()
        for speech in [true, false] {
            let op = PendingOperation(name: "Dictation")
            var aborts = 0
            op.installAbort {
                aborts += 1
                XCTAssertTrue(op.isWithdrawn && op.shouldAbort)
            }
            defer { op.requestExited() }
            if speech {
                let lease = try await apple.owner.installedUse("en-US", operation: op)
                XCTAssertTrue(apple.owner.reserveRestart())
                lease.release(); apple.owner.releaseRestart()
            } else {
                XCTAssertTrue(local.admitOrdinaryFailover(op))
                XCTAssertTrue(local.reserveRestart())
                local.exited(op); local.releaseRestart()
                XCTAssertFalse(local.hasOrdinaryFailover)
            }
            XCTAssertEqual(aborts, 1)
            XCTAssertTrue(op.isWithdrawn)
            XCTAssertFalse(op.authorizeDispatch())
        }
    }

    func testExitOnlyClearsOwnBusyStateOnce() throws {
        for discarded in [false, true] {
            let rig = AutomationRig()
            rig.keyboard(); rig.send(.stopRequested)
            let op = try XCTUnwrap(rig.machine.pendingOperation)
            op.revoke(withdrawing: true)
            if discarded { rig.send(.discardPending(token: op.id)) }
            op.finish()
            let exit = rig.machine.handle(.operationFinished(op))
            XCTAssertEqual(exit, discarded ? [] : [.menuBar(.idle)])
            XCTAssertEqual(rig.machine.state, .idle)
            XCTAssertNil(rig.machine.pendingOperation)
            XCTAssertEqual(rig.machine.handle(.operationFinished(op)), [])
        }
    }

    func testWithdrawnKeyboardCaptureEndsOnceWithoutKeyUp() async throws {
        for reason in [AudioRecorder.EndReason.deviceLost, .sampleLimit, .stalled] {
            let rig = AutomationRig()
            rig.keyboard()
            let s = try XCTUnwrap(rig.accepted)
            s.operation.revoke(withdrawing: true)
            rig.host.captureEnded(generation: s.gen, reason: reason)
            rig.send(.stopRequested)
            XCTAssertEqual(rig.stops, 1)
            XCTAssertEqual(rig.finalizations, 1)
            XCTAssertEqual(rig.machine.pendingOperation, s.operation)
            await rig.run(s).value
            XCTAssertTrue(s.operation.isWithdrawn && s.operation.hasExited)
            XCTAssertTrue(rig.abortions.isEmpty && rig.history.isEmpty && rig.insertions.isEmpty)
            XCTAssertEqual(rig.machine.state, .idle)
        }
    }

    func testRefusedQuitStopsOnlyAWithdrawnRecordingAndKeepsItsAudio() async throws {
        let rig = AutomationRig()
        rig.keyboard()
        let s = try XCTUnwrap(rig.accepted)
        rig.host.quitRefused() // no quit touched it: the person is still dictating
        XCTAssertTrue(rig.machine.isCapturing); XCTAssertEqual(rig.stops, 0)
        s.operation.revoke(withdrawing: true)
        rig.host.quitRefused(); rig.host.quitRefused()
        rig.send(.stopRequested) // the late key-up
        XCTAssertEqual(rig.stops, 1); XCTAssertEqual(rig.finalizations, 1); XCTAssertTrue(rig.abortions.isEmpty)
        await rig.run(s).value
        XCTAssertEqual(rig.machine.state, .idle); XCTAssertTrue(rig.insertions.isEmpty && rig.history.isEmpty)

        rig.keyboard()
        let discarded = try XCTUnwrap(rig.accepted)
        discarded.operation.revoke()
        rig.host.quitRefused()
        XCTAssertEqual(rig.stops, 1) // a person's own discard is not a quit's to finish
    }

    func testWithdrawalInsideTransformInsertionSuppressesRemainingEffects() throws {
        let rig = AutomationRig()
        rig.settings.historyEnabled = true
        rig.send(.startCommand(settings: rig.settings, cleanupConfigured: true, focus: .editable, selection: "Review my draft"))
        let s = try XCTUnwrap(rig.accepted)
        rig.beforeEffect = { [unowned rig] effect in
            if case .transcribeCommand = effect { XCTAssertEqual(rig.machine.effectOperation, s.operation) }
        }
        rig.send(.stopRequested)
        rig.send(.commandHeard(s, instruction: "Shorten"))
        var sent = 0, recorded = 0
        rig.machine.send(.transformReady(s, text: "Review draft", probe: .init(focus: .editable,
            selectionStillMatches: true, destinationStillMatches: true))) { effect in
            if case .insertText = effect {
                XCTAssertTrue(s.operation.authorizeDispatch())
                sent += 1
                XCTAssertEqual(s.operation.revoke(withdrawing: true), .deliveryAttempted)
            }
            if case .appendTransformHistory = effect { recorded += 1 }
        }
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(recorded, 0)
    }

    func testShortcutsCannotReadWithdrawnResultOrLateCompletion() async throws {
        let rig = AutomationRig()
        rig.register()
        let start = try await rig.start(), s = try XCTUnwrap(rig.accepted)
        rig.host.stopAutomation(s)
        let gate = AutomationWorkGate()
        let task = rig.run(s, beforePublication: gate)
        await fulfillment(of: [gate.entered], timeout: 2)
        s.operation.revoke(withdrawing: true); s.operation.requestAbort()
        await gate.release()
        await task.value
        rig.complete(s, raw: "late", text: "late")
        let result = await rig.broker.stop(sessionID: start.sessionID)
        XCTAssertEqual(result, .failure(.unavailable))
        XCTAssertEqual(rig.broker.getLast(), .failure(.unavailable))
        XCTAssertTrue(rig.history.isEmpty && rig.insertions.isEmpty)
        XCTAssertEqual(rig.machine.state, .idle)
        XCTAssertEqual(rig.broker.waiterCount, 0)
    }
}
