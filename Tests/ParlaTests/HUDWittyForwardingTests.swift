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
    private var time: TimeInterval = 100
    private var secure = false
    private var copies: [String] = []

    override func setUpWithError() throws {
        hud = HUD(now: { [unowned self] in time }, secure: { [unowned self] in secure },
                  copy: { [unowned self] in copies.append($0) })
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

    func testNoteStatesStayOnThePillWhileWittyDraws() {
        var delays: [TimeInterval] = []
        hud.schedule = { delay, _ in delays.append(delay) }
        hud.show(.noteRecording(elapsed: 64, sources: "Mic"))
        XCTAssertTrue(panel.isVisible, "Stop lives only on the pill")
        hud.show(.noteSaved(title: "Standup"))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(delays, [6])
        hud.show(.done)
        XCTAssertFalse(panel.isVisible, "dictation states still go to Witty")
        XCTAssertEqual(sent, [.state("done", text: nil)])
    }

    func testFailedSendDrawsThePill() {
        hud.sendToWitty = { [unowned self] _ in draws = false } // write failed, link dropped
        hud.show(.transcribing)
        XCTAssertTrue(panel.isVisible)
    }

    func testStallNoticeSurvivesAFastPasteAndFitsTheLocalPill() throws {
        let message = "Mic stopped — kept the first part"
        var delays: [TimeInterval] = []
        hud.schedule = { delay, _ in delays.append(delay) }
        hud.show(.transcribing, captureEnd: .stalled)
        XCTAssertEqual(sent, [.state("notice", text: message)])
        XCTAssertTrue(delays.isEmpty)
        draws = false
        hud.wittyReleasedNotch()
        hud.dismiss()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(delays.isEmpty)
        hud.show(.polishing, captureEnd: .stalled)
        XCTAssertTrue(delays.isEmpty)
        hud.show(.done, captureEnd: .stalled)
        XCTAssertEqual(delays, [1.2])
        let pill = try XCTUnwrap(panel.contentView?.subviews.first { $0 is DraggablePill })
        let label = try XCTUnwrap(pill.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == message })
        XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, label.frame.width)
        XCTAssertEqual(HUDState.error("Paste failed").reportingCaptureEnd(.stalled), .error("Paste failed"))
        XCTAssertEqual(HUDState.done.reportingCaptureEnd(nil), .done)
    }

    func testStalledCopyReportsWhereThePrefixLandedAndKeepsTheActionLocal() throws {
        for state in [HUDState.notice("No text field"), .savedToHistory] {
            hud.show(state, copyText: "prefix", captureEnd: .stalled)
            guard case .notice(let message) = hud.shown else { return XCTFail("Missing interruption notice") }
            XCTAssertTrue(message.contains("Mic stopped"))
            XCTAssertTrue(message.localizedCaseInsensitiveContains(state == .savedToHistory ? "history" : "field"))
            let pill = try XCTUnwrap(panel.contentView?.subviews.first { $0 is DraggablePill })
            let label = try XCTUnwrap(pill.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == message })
            XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, label.frame.width)
            try copyButton().performClick(nil)
        }
        XCTAssertEqual(copies, ["prefix", "prefix"])
        XCTAssertFalse(sent.contains { if case .state(_, let text) = $0 { return text != nil }; return false })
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

    private func button(_ title: String) throws -> NSButton {
        let pill = try XCTUnwrap(panel.contentView?.subviews.first { $0 is DraggablePill })
        return try XCTUnwrap(pill.subviews.compactMap { $0 as? NSButton }.first { !$0.isHidden && $0.title == title })
    }

    private func copyButton() throws -> NSButton { try button("Copy") }

    func testSpellingDecisionRequiresANewProposalAndIdleDictationAndHUD() {
        XCTAssertTrue(HUD.shouldOfferSpelling(added: true, dictating: false, hudBusy: false))
        XCTAssertFalse(HUD.shouldOfferSpelling(added: true, dictating: true, hudBusy: false))
        XCTAssertFalse(HUD.shouldOfferSpelling(added: true, dictating: false, hudBusy: true))
        XCTAssertFalse(HUD.shouldOfferSpelling(added: false, dictating: false, hudBusy: false))
    }

    private func spellingStores() throws -> (HubModel, DictionaryLearner.Store) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let proposals = DictionaryLearner.Store(url: dir.appendingPathComponent("proposals.json"))
        let settings = SettingsStore(url: dir.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        var saved = Settings()
        saved.dictionary = ["Parla"]; saved.snippets = ["ty": "Thank you"]
        try settings.save(saved)
        // The user has never opened the Hub. Its editable rows start empty.
        let hub = HubModel(store: settings, history: HistoryStore(url: dir.appendingPathComponent("history.json")),
                           recordings: RecordingStore(directory: dir.appendingPathComponent("recordings")))
        hub.onDictionaryProposalResolved = { [weak hud] in hud?.clearSpelling($0) }
        return (hub, proposals)
    }

    func testSpellingButtonsStayLocalAndResolveThroughTheDictionaryPageModel() throws {
        let (hub, proposals) = try spellingStores()
        let settings = hub.store
        func offer(_ proposal: DictionaryLearner.Proposal) {
            hud.offerSpelling(proposal, added: proposals.add(proposal), dictating: false) { dismissed in
                hub.resolveDictionaryProposal(proposal, dismissed: dismissed, in: proposals)
            }
        }
        let first = DictionaryLearner.Proposal(from: "Shunade", to: "Sinead")
        let second = DictionaryLearner.Proposal(from: "Marina", to: "Mariana")
        offer(first)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(sent, [.state("idle", text: nil)])
        XCTAssertEqual(hud.shown, .notice("Remember “Sinead”?"))
        XCTAssertEqual(settings.load().dictionary, ["Parla"])
        let add = try button("Add")
        add.performClick(nil)
        XCTAssertNil(hud.shown)
        XCTAssertEqual(settings.load().dictionary, ["Parla", "Sinead"])
        XCTAssertEqual(settings.load().snippets, ["ty": "Thank you"])
        XCTAssertTrue(proposals.pending.isEmpty)

        offer(second)
        add.performClick(nil) // a stale click cannot answer the next question
        XCTAssertEqual(proposals.pending, [second])
        try button("Dismiss").performClick(nil)
        XCTAssertTrue(proposals.pending.isEmpty)
        XCTAssertEqual(settings.load().dictionary, ["Parla", "Sinead"])
        offer(.init(from: "marina", to: "MARIANA"))
        XCTAssertNil(hud.shown, "a dismissed correction must not be offered again")
        XCTAssertTrue(proposals.pending.isEmpty)
        XCTAssertTrue(sent.allSatisfy { $0 == .state("idle", text: nil) })
    }

    func testDictionaryPageAnswersCloseOnlyTheMatchingSpellingNotice() throws {
        let (hub, proposals) = try spellingStores()
        let first = DictionaryLearner.Proposal(from: "Shunade", to: "Sinead")
        let second = DictionaryLearner.Proposal(from: "Marina", to: "Mariana")
        hud.offerSpelling(first, added: proposals.add(first), dictating: false) { _ in XCTFail("Already answered") }
        let stale = try button("Add")
        proposals.add(second)
        hub.resolveDictionaryProposal(second, dismissed: false, in: proposals)
        XCTAssertEqual(hub.dictionaryProposals, [first])
        XCTAssertEqual(hud.shown, .notice("Remember “Sinead”?"))
        hub.resolveDictionaryProposal(first, dismissed: true, in: proposals)
        XCTAssertNil(hud.shown)
        stale.performClick(nil)
        hub.resolveDictionaryProposal(first, dismissed: false, in: proposals)
        XCTAssertTrue(hub.dictionaryProposals.isEmpty)
        XCTAssertEqual(hub.store.load().dictionary, ["Parla", "Mariana"])
        XCTAssertFalse(proposals.add(first))
    }

    func testSpellingTimeoutAndPreemptionLeaveProposalsPending() throws {
        draws = false
        hud.showAlways = true
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let proposals = DictionaryLearner.Store(url: dir.appendingPathComponent("proposals.json"))
        var expiry: DispatchWorkItem?
        hud.schedule = { delay, item in XCTAssertEqual(delay, 6); expiry = item }
        func offer(_ p: DictionaryLearner.Proposal) {
            hud.offerSpelling(p, added: proposals.add(p), dictating: false) { _ in XCTFail("Unanswered") }
        }
        let first = DictionaryLearner.Proposal(from: "Shunade", to: "Sinead")
        let second = DictionaryLearner.Proposal(from: "Marina", to: "Mariana")
        offer(first)
        let old = try button("Dismiss")
        offer(second)
        XCTAssertEqual(hud.shown, .notice("Remember “Sinead”?"))
        time += 6
        try XCTUnwrap(expiry).perform()
        old.performClick(nil)
        XCTAssertNil(hud.shown)
        XCTAssertEqual(proposals.pending, [first, second])
        offer(first)
        XCTAssertNil(hud.shown, "pending duplicates stay quiet")

        offer(.init(from: "Kafca", to: "Kafka"))
        let add = try button("Add")
        hud.show(.listening(command: false))
        add.performClick(nil)
        XCTAssertEqual(hud.shown, .listening(command: false))
        XCTAssertEqual(proposals.pending.count, 3)
    }

    func testSpellingDoesNotReplaceOtherHUDStatesOrUndo() throws {
        func offer() {
            hud.offerSpelling(.init(from: "Shunade", to: "Sinead"), added: true, dictating: false) { _ in
                XCTFail("Unexpected answer")
            }
        }
        for state in [HUDState.transcribing, .error("Mic failed"), .notice("Busy"), .done] {
            hud.show(state)
            offer()
            XCTAssertEqual(hud.shown, state)
            XCTAssertFalse(panel.isVisible)
        }
        hud.hide()
        hud.showCanceledCapture(.offer(UUID()))
        offer()
        XCTAssertNil(hud.shown)
        XCTAssertNotNil(try button("Undo"))
    }

    func testUndeliveredCopyStaysLocalAndConsumesOnlyTheLatestTextOnClick() throws {
        hud.show(.transcribing)
        hud.show(.notice("No text field"), copyText: "first")
        let old = try copyButton()
        hud.show(.savedToHistory, copyText: "latest")
        let current = try copyButton()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(sent, [.state("transcribing", text: nil), .state("idle", text: nil), .state("idle", text: nil)])
        old.performClick(nil)
        XCTAssertTrue(copies.isEmpty)
        time += 59.9
        current.performClick(nil)
        current.performClick(nil)
        XCTAssertEqual(copies, ["latest"])
        XCTAssertNil(hud.shown)
    }

    func testUndeliveredCopyExpiresEvenIfTheHideTimerHasNotRun() throws {
        hud.show(.notice("No text field"), copyText: "expired")
        time += 60
        try copyButton().performClick(nil)
        XCTAssertTrue(copies.isEmpty)
        XCTAssertNil(hud.shown)
    }

    func testUndeliveredCopyTimerDropsOfferWithoutAClick() throws {
        var expiry: DispatchWorkItem?
        hud.schedule = { delay, item in XCTAssertEqual(delay, 60); expiry = item }
        hud.show(.notice("No text field"), copyText: "expired")
        let button = try copyButton()
        time += 60
        try XCTUnwrap(expiry).perform()
        XCTAssertNil(hud.shown)
        button.performClick(nil)
        XCTAssertTrue(copies.isEmpty)
    }

    func testSecureCopyFallbackFitsThePillWithoutDisplayingAnAction() throws {
        draws = false; secure = true
        hud.show(.noTextField, copyText: "private", captureEnd: .stalled)
        XCTAssertEqual(hud.shown, .discardedNoField)
        let pill = try XCTUnwrap(panel.contentView?.subviews.first { $0 is DraggablePill })
        let label = try XCTUnwrap(pill.subviews.compactMap { $0 as? NSTextField }.first { !$0.isHidden })
        XCTAssertTrue(label.stringValue.contains("text discarded"))
        XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, label.frame.width)
        XCTAssertFalse(pill.subviews.contains { $0 is NSButton && !$0.isHidden })
        XCTAssertTrue(copies.isEmpty)
        hud.show(.done)
        XCTAssertEqual(pill.frame.width, 260)
    }

    func testUndeliveredCopyClearsForNextCaptureDismissalAndSecureFocus() throws {
        for clear in [{ self.hud.clearActionNotice() }, { self.hud.dismiss() }, { self.secure = true }] {
            hud.show(.notice("No text field"), copyText: "private")
            let button = try copyButton()
            clear()
            button.performClick(nil)
            XCTAssertTrue(copies.isEmpty)
            XCTAssertNil(hud.shown)
        }
        hud.show(.notice("No text field"), copyText: "still secure")
        XCTAssertEqual(hud.shown, .error("No text field and History is off — text discarded"))
        hud.show(.savedToHistory, copyText: "also secure")
        XCTAssertEqual(hud.shown, .savedToHistory)
        XCTAssertTrue(copies.isEmpty)
        XCTAssertFalse(panel.isVisible)
    }

    func testErrorTooLongForThePillWidensItInsteadOfCuttingTheEnd() throws {
        draws = false
        hud.show(.error(AppleSpeechRefusal.deadline.message))
        let label = try XCTUnwrap(Mirror(reflecting: hud!).children.first { $0.label == "label" }?.value as? NSTextField)
        XCTAssertEqual(label.stringValue, "⚠️ Apple Speech took too long. Try again.")
        XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, label.bounds.width)
        // A short error keeps the ordinary pill.
        hud.show(.error("No speech recognized"))
        XCTAssertEqual(label.frame.width, 228)
    }
}
